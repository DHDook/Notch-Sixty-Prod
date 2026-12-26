import CoreAudio
import Foundation

// E24 S13 (owner decision 3 Dec 2026, E23 G79): a measurement sweep captured while audio dropped out is retaken once
// automatically; if the retake also dropped out it is kept and carries a warning.
//
// Two dropout signals are counted over each take, both control plane:
// - the running graph's late blocks (`n60_graph_load.lateBlocks + lateBlocksInRebuild`, E23 S7a), which count when a sweep
//   plays through the live graph or when playback keeps rendering beside a measurement transport;
// - Core Audio's `kAudioDeviceProcessorOverload` notices on the device the measurement IOProc runs on (the calibration
//   aggregate or the single device), which is where a measurement transport's own missed deadlines show.
// Nothing here runs on the audio thread: the late-block counters are atomics read under the host's control-plane lock, and
// the overload listener is a property listener that counts on a queue of its own (`ProcessorOverloadListener`).

/// Reads the running graph's late-block counters for a measurement take. `AudioIOEngine` is the production reader.
@MainActor
protocol MeasurementLateBlockReading: AnyObject {
    /// The rendering graph's identity and its late-block count (late plus late-in-rebuild, monotonic since the graph was
    /// built); nil while no graph renders.
    func measurementLateBlocks() -> MeasurementLateBlockCount?
}

/// One reading of the rendering graph's late-block count.
///
/// E24 S13b (G6): the count lives on the core graph a `UnifiedGraphHost` builds once and keeps for its whole life, so it is
/// monotonic across every publish and rebuild inside that host (`core/tests/test_shed.cpp`, "rebuild blocks counted apart":
/// late blocks before, during and after a publish add up). A rebuild inside the same host therefore counts in full through
/// the plain difference. The reading holds its host weakly, never by address: a host released during a take can never match
/// a later host allocated at the same address, whose count then belongs to the take in full.
struct MeasurementLateBlockCount {
    private(set) weak var graph: AnyObject?
    let count: UInt64

    init(graph: AnyObject, count: UInt64) {
        self.graph = graph
        self.count = count
    }

    /// True only while both readings come from one live host.
    func isSameGraph(as other: MeasurementLateBlockCount) -> Bool {
        guard let graph, let otherGraph = other.graph else { return false }
        return graph === otherGraph
    }
}

/// What happens to one finished take.
enum MeasurementTakeDecision: Equatable, Sendable {
    case keep
    /// Dropouts in the first take: discard it and play the sweep again.
    case retake(dropouts: UInt64)
    /// Dropouts in the retake as well: keep it and warn.
    case keepWithWarning(dropouts: UInt64)
}

enum MeasurementTakePolicy {
    /// One automatic retake (owner, 3 Dec 2026).
    static let maximumRetakes = 1

    /// `attempt` is 0 for the first take of a sweep, 1 for its retake.
    static func decide(attempt: Int, dropouts: UInt64) -> MeasurementTakeDecision {
        guard dropouts > 0 else { return .keep }
        return attempt < maximumRetakes ? .retake(dropouts: dropouts) : .keepWithWarning(dropouts: dropouts)
    }

    /// Stored with a kept result (quality warnings) and shown beside it.
    static func warning(dropouts: UInt64) -> String {
        "Audio dropped out during this sweep and during its automatic retake (\(dropouts) dropout\(dropouts == 1 ? "" : "s") "
            + "in the retake). The result was kept but may be wrong; close other apps or lower the processing load and measure again."
    }

    /// Shown while the retake plays.
    static func retakeNotice(dropouts: UInt64) -> String {
        "Audio dropped out during the sweep (\(dropouts) dropout\(dropouts == 1 ? "" : "s")); measuring it again."
    }
}

/// One take being watched. Ends when `MeasurementDropoutWatcher.finish` reads it; dropping it stops its listener.
@MainActor
final class MeasurementTakeWatch {
    fileprivate let baseline: MeasurementLateBlockCount?
    fileprivate let overloads: ProcessorOverloadListener
    fileprivate var finished = false

    fileprivate init(baseline: MeasurementLateBlockCount?, overloads: ProcessorOverloadListener) {
        self.baseline = baseline
        self.overloads = overloads
    }
}

/// Counts dropouts over a take, decides keep / retake / keep with a warning, and publishes the notice the measure pages show.
/// Shared by every capture path of one app session (room, multichannel, multi-microphone, way and BRIR passes): it is
/// reached through `RoomCorrectionCalibrationController.dropoutWatcher`. Main actor only.
@MainActor
final class MeasurementDropoutWatcher: ObservableObject {
    /// "Measuring it again" during a retake, the warning after a kept take with dropouts, nil otherwise.
    @Published private(set) var notice: String?

    private weak var lateBlocks: (any MeasurementLateBlockReading)?
    private let registration: ProcessorOverloadListener.Registration

    init(lateBlocks: (any MeasurementLateBlockReading)?, registration: ProcessorOverloadListener.Registration = .coreAudio) {
        self.lateBlocks = lateBlocks
        self.registration = registration
    }

    /// A new measurement starts: the previous notice no longer applies.
    func clearNotice() { notice = nil }

    /// Starts watching a take whose IOProc runs on `ioDevice` (nil when unknown, for example a test transport).
    /// E24 S13b (G7): callers begin before they start the take's IOProc (every measurement transport knows its device once
    /// it is built), so dropouts while the IOProc starts up count too.
    func begin(ioDevice: AudioObjectID?) -> MeasurementTakeWatch {
        let listener = ProcessorOverloadListener(registration: registration)
        listener.attach(ioDevice)
        return MeasurementTakeWatch(baseline: lateBlocks?.measurementLateBlocks(), overloads: listener)
    }

    /// The dropouts counted since `begin`. Stops the take's listener; a second call returns 0.
    func finish(_ watch: MeasurementTakeWatch) -> UInt64 {
        guard !watch.finished else { return 0 }
        watch.finished = true
        let overloads = watch.overloads.count
        watch.overloads.stop()
        return Self.lateBlocks(from: watch.baseline, to: lateBlocks?.measurementLateBlocks()) &+ overloads
    }

    /// E38 S2: the dropouts counted since `begin` so far, leaving the watch running (a moving-mic take checks between
    /// frames). 0 once the watch finished.
    func count(_ watch: MeasurementTakeWatch) -> UInt64 {
        guard !watch.finished else { return 0 }
        return Self.lateBlocks(from: watch.baseline, to: lateBlocks?.measurementLateBlocks()) &+ watch.overloads.count
    }

    /// The decision for a finished take, with the notice it implies.
    func decide(attempt: Int, dropouts: UInt64) -> MeasurementTakeDecision {
        let decision = MeasurementTakePolicy.decide(attempt: attempt, dropouts: dropouts)
        switch decision {
        case .keep: notice = nil
        case .retake(let count): notice = MeasurementTakePolicy.retakeNotice(dropouts: count)
        case .keepWithWarning(let count): notice = MeasurementTakePolicy.warning(dropouts: count)
        }
        return decision
    }

    /// Late blocks between two readings. Within one host the count only grows, rebuilds included, so the difference is exact
    /// (G6). A different host, or a baseline whose host was released (even if a new host took its address), means the whole
    /// current count belongs to the take; late blocks the replaced host counted after the baseline are not read, because that
    /// host no longer renders. A graph that stopped during the take leaves nothing to read (the stop is not a dropout of the
    /// capture). A count below the baseline cannot happen within one host; it is read as a new count to be safe.
    nonisolated static func lateBlocks(from baseline: MeasurementLateBlockCount?, to current: MeasurementLateBlockCount?) -> UInt64 {
        guard let current else { return 0 }
        guard let baseline, baseline.isSameGraph(as: current) else { return current.count }
        return current.count >= baseline.count ? current.count - baseline.count : current.count
    }
}

extension MeasurementDropoutWatcher {
    /// Production: the engine's running graph plus Core Audio overload notices.
    static func engine(_ engine: AudioIOEngine) -> MeasurementDropoutWatcher {
        MeasurementDropoutWatcher(lateBlocks: engine)
    }
}
