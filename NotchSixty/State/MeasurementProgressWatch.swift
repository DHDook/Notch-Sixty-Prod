import Foundation

// E39 S6c (G48): notices that a running sweep has stopped, so a measurement ends with a reason instead of staying in
// "measuring". Main actor, control plane; it reads device lists and the transport's snapshot, never the audio thread.

enum MeasurementInterruption: Error, Equatable, LocalizedError {
    case outputGone(String)
    case microphoneGone(String)
    /// Every device is still listed, but the audio has stopped moving.
    case stalled

    var errorDescription: String? {
        switch self {
        case .outputGone(let name):
            return "\(name) was disconnected during the measurement, so it stopped. Connect it again, then measure again."
        case .microphoneGone(let name):
            return "The microphone \(name) was disconnected during the measurement, so it stopped. Connect it again, then measure again."
        case .stalled:
            return "The audio devices stopped responding during the measurement, so it stopped. Check their connections, then measure again."
        }
    }
}

struct MeasurementProgressWatch {
    struct Device: Equatable { var uid: String, name: String }

    /// The outputs `route` plays through (`output` alone without one) and the microphone.
    static func watching(
        route: LiveNChannelOutputRoutePlan?, output: AudioOutputDevice, devices: [AudioOutputDevice],
        inputs: [AudioInputDevice], now: Double
    ) -> MeasurementProgressWatch {
        let uids = route?.orderedDeviceUIDs ?? [output.uid]
        return .init(
            outputs: uids.map { uid in Device(uid: uid, name: devices.first { $0.uid == uid }?.name ?? output.name) },
            inputs: inputs.map { Device(uid: $0.uid, name: $0.name) }, now: now)
    }

    /// How long the frame cursor may stand still. The first callback may take longer (an aggregate or Bluetooth start).
    static let stallSeconds = 2.0
    static let startSeconds = 6.0

    var outputs: [Device]
    /// More than one when each seat has its own microphone.
    var inputs: [Device]
    private var cursor: UInt64 = 0
    private var movedAt: Double

    init(outputs: [Device], inputs: [Device], now: Double) {
        self.outputs = outputs
        self.inputs = inputs
        movedAt = now
    }

    /// A new take on the same devices.
    mutating func restart(now: Double) {
        cursor = 0
        movedAt = now
    }

    /// Why the take has ended, or nil while it runs. The two closures ask Core Audio, so they are read only once the cursor
    /// stands still; nil means the list could not be read.
    mutating func check(
        cursor now: UInt64, at time: Double, outputUIDs: Set<String>, freshOutputUIDs: () -> Set<String>?,
        inputUIDs: () -> Set<String>?
    ) -> MeasurementInterruption? {
        if let gone = outputs.first(where: { !outputUIDs.contains($0.uid) }) { return .outputGone(gone.name) }
        if now != cursor {
            cursor = now
            movedAt = time
            return nil
        }
        guard time - movedAt >= (cursor == 0 ? Self.startSeconds : Self.stallSeconds) else { return nil }
        if let present = freshOutputUIDs(), let gone = outputs.first(where: { !present.contains($0.uid) }) {
            return .outputGone(gone.name)
        }
        if let present = inputUIDs(), let gone = inputs.first(where: { !present.contains($0.uid) }) {
            return .microphoneGone(gone.name)
        }
        return .stalled
    }

    /// Seconds on a clock that a change of the date does not move.
    static func uptime() -> Double { ProcessInfo.processInfo.systemUptime }
}

/// E39 S6c (G122): the watch of one sweep with the lists and the clock it reads, for every page that plays a sweep. Main
/// actor; whoever polls the sweep asks it each time the sweep is not complete yet.
@MainActor
final class MeasurementSweepWatch {
    private var watch: MeasurementProgressWatch
    private let clock: () -> Double
    private let engine: AudioIOEngine
    private let inputUIDs: () -> Set<String>?

    init(
        watch: MeasurementProgressWatch, clock: @escaping () -> Double, engine: AudioIOEngine,
        inputUIDs: @escaping () -> Set<String>?
    ) {
        self.watch = watch
        self.clock = clock
        self.engine = engine
        self.inputUIDs = inputUIDs
    }

    /// The same devices, played again.
    func restart() { watch.restart(now: clock()) }

    /// Why the sweep has ended early, or nil while it runs.
    func interruption(cursor: UInt64) -> MeasurementInterruption? {
        watch.check(
            cursor: cursor, at: clock(), outputUIDs: Set(engine.outputDevices.map(\.uid)),
            freshOutputUIDs: { [engine] in (try? engine.refreshOutputDevices()).map { Set($0.map(\.uid)) } },
            inputUIDs: inputUIDs)
    }
}

extension RoomCorrectionCalibrationController {
    /// Watches a sweep that has just started: the outputs `route` plays through (`output` alone without a route, none for
    /// a recording that plays nothing) and its microphones.
    func watchSweep(
        route: LiveNChannelOutputRoutePlan?, output: AudioOutputDevice?, inputs: [AudioInputDevice]
    ) -> MeasurementSweepWatch {
        let now = measurementClock()
        let watch = output.map {
            MeasurementProgressWatch.watching(
                route: route, output: $0, devices: engine.outputDevices, inputs: inputs, now: now)
        } ?? MeasurementProgressWatch(outputs: [], inputs: inputs.map { .init(uid: $0.uid, name: $0.name) }, now: now)
        return MeasurementSweepWatch(watch: watch, clock: measurementClock, engine: engine) { [weak self] in
            self?.connectedInputUIDs()
        }
    }
}
