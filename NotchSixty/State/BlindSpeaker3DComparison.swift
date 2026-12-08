import Foundation

// E35 S3 (behind `e35.speaker-3d` and `e12.blind-listening`): "Compare blind…" for 3D sound from two speakers, through
// the E12 S26 comparison service. The two sides are the canceller at the user's strength and the canceller at strength
// 0, which the stage plays as a pure delay of the same length (`n60/xtc.h`: C_a = a C + (1 - a) delay I). So timing and
// the headroom set aside do not change between sides, and a switch is a posted strength plus the normal faded content
// republish that carries the level trim; there is never a second graph.
//
// Control plane, main actor; nothing here runs on an audio thread. Allocation: allocates (offline: the level model
// copies the filters). Synchronisation: none. Latency: unchanged (both sides keep the stage's delay). Sample rate: the
// level model runs at the output rate, any rate from 44.1 to 384 kHz. Channels: the canceller's front pair. Reset:
// `Speaker3DComparisonEngine.restoreApplied` puts the stored 3D sound settings and the captured content settings back
// on close, stop, output change, rate change or any failed switch. The stored System profile is never written.

/// 3D sound as the comparison sees it. Production is `ProductSpeaker3DComparing`; tests inject a fake.
@MainActor
protocol Speaker3DComparing: AnyObject {
    /// The settings the engine runs now.
    var settings: Speaker3DSettings { get }
    var status: Speaker3DStatus { get }
    /// The CROSSTALK stage list (`[T, m, strength, headroom, four filters]`) for the running output at `sampleRate`, or
    /// nil when the canceller cannot run there.
    func stageParameters(sampleRate: Double) -> [Float]?
    /// Moves the engine (never the stored profile) to `settings`.
    func apply(_ settings: Speaker3DSettings) throws
    /// What the selected System profile stores (a restore returns to it), or nil with no profile selected.
    var storedSettings: Speaker3DSettings? { get }
}

/// Production: the engine's canceller, with the selected System profile as the stored side.
@MainActor
final class ProductSpeaker3DComparing: Speaker3DComparing {
    private let engine: AudioIOEngine
    private let profiles: ProductProfileController

    init(engine: AudioIOEngine, profiles: ProductProfileController) {
        self.engine = engine
        self.profiles = profiles
    }

    var settings: Speaker3DSettings { engine.speaker3DSettings }
    var status: Speaker3DStatus { engine.speaker3DStatus }
    func stageParameters(sampleRate: Double) -> [Float]? { engine.speaker3DStereoParameters(sampleRate: sampleRate) }
    func apply(_ settings: Speaker3DSettings) throws { try engine.applySpeaker3D(settings) }
    var storedSettings: Speaker3DSettings? {
        guard let profile = profiles.selectedSystemProfile else { return nil }
        return profile.state.systemArrangement?.speaker3D ?? Speaker3DSettings()
    }
}

/// The level of the canceller at a strength on the K-weighted pink-noise model (`n60_headroom_weighted_level`), summed
/// over both speakers. The two inputs are taken as uncorrelated at equal level, as the system sides' model takes lanes,
/// so each speaker's two filters add as power. A dry pair reads 2.0. Electrical model only: no room, no ear.
enum Speaker3DLevelModel {
    static func powerRatio(parameters p: [Float], strength: Double, sampleRate: Double) -> Double? {
        guard p.count >= 4, strength.isFinite, (0...1).contains(strength) else { return nil }
        let tapCount = Int(p[0]), delay = Int(p[1])
        guard tapCount > 0, tapCount <= Int(N60_HEADROOM_MAX_FIR_TAPS), delay >= 0, delay < tapCount,
              p.count >= 4 + 4 * tapCount else { return nil }
        let a = Float(strength)
        var total = 0.0
        for speaker in 0..<2 {
            var rows: [[Float]] = []
            for input in 0..<2 {
                let offset = 4 + (speaker * 2 + input) * tapCount
                var taps = p[offset..<(offset + tapCount)].map { a * $0 }
                if input == speaker { taps[delay] += 1 - a }
                if taps.contains(where: { $0 != 0 }) { rows.append(taps) }
            }
            guard !rows.isEmpty, let power = weightedPower(rows: rows, sampleRate: sampleRate) else { return nil }
            total += power
        }
        return total.isFinite && total > 0 ? total : nil
    }

    /// One speaker: each row is an FIR path; the paths add as power.
    private static func weightedPower(rows: [[Float]], sampleRate: Double) -> Double? {
        withPointers(rows[...], []) { pointers in
            let stages = zip(pointers, rows).map { pointer, row in
                n60_headroom_stage(
                    kind: UInt32(N60_HEADROOM_STAGE_FIR), param_count: 0, params: nil, tap_count: UInt32(row.count), taps: pointer)
            }
            return stages.withUnsafeBufferPointer { stageBuffer -> Double? in
                guard let base = stageBuffer.baseAddress else { return nil }
                let paths = (0..<stages.count).map {
                    n60_headroom_path(combine: UInt32(N60_HEADROOM_COMBINE_POWER), stage_count: 1, stages: base + $0)
                }
                return paths.withUnsafeBufferPointer { pathBuffer -> Double? in
                    var output = n60_headroom_output()
                    output.struct_size = UInt32(MemoryLayout<n60_headroom_output>.size)
                    output.sample_rate = sampleRate
                    output.strict = 0
                    output.path_count = UInt32(paths.count)
                    output.paths = pathBuffer.baseAddress
                    output.tail_stage_count = 0
                    output.tail_stages = nil
                    output.ceiling_db = 0
                    var result = n60_headroom_level_result()
                    result.struct_size = UInt32(MemoryLayout<n60_headroom_level_result>.size)
                    return n60_headroom_weighted_level(&output, &result) == N60_HEADROOM_OK ? result.power_ratio : nil
                }
            }
        }
    }

    private static func withPointers<R>(
        _ rows: ArraySlice<[Float]>, _ collected: [UnsafePointer<Float>], _ body: ([UnsafePointer<Float>]) -> R?
    ) -> R? {
        guard let first = rows.first else { return body(collected) }
        return first.withUnsafeBufferPointer { buffer -> R? in
            guard let base = buffer.baseAddress else { return nil }
            return withPointers(rows.dropFirst(), collected + [base], body)
        }
    }
}

enum Speaker3DComparisonError: Error, Equatable, LocalizedError {
    case notRunning(String)
    case noStrength
    case levelModel
    case mixedSides

    var errorDescription: String? {
        switch self {
        case .notRunning(let reason): return "3D sound is not running, so there is nothing to compare. \(reason)"
        case .noStrength: return "3D sound strength is 0 %, so both sides would sound the same. Raise the strength first."
        case .levelModel: return "The level of the 3D sound sides could not be worked out, so the test did not start."
        case .mixedSides: return "3D sound sides can only be compared with each other. Choose both 3D sound sides, or neither."
        }
    }
}

/// Runs the switches and the restore. Availability comes from the content player plus the canceller's own state.
@MainActor
final class Speaker3DComparisonEngine: ComparisonEngine {
    private let speaker3D: Speaker3DComparing
    private let player: ContentAuditionPlaying
    private let baseline: ContentABAuditionState
    private let started: Speaker3DSettings
    /// The settings this test last put on the engine; anything else means 3D sound was changed elsewhere.
    private(set) var applied: Speaker3DSettings

    init(speaker3D: Speaker3DComparing, player: ContentAuditionPlaying, baseline: ContentABAuditionState) {
        self.speaker3D = speaker3D
        self.player = player
        self.baseline = baseline
        started = speaker3D.settings
        applied = speaker3D.settings
    }

    var unavailableReason: String? {
        if let reason = player.unavailableReason { return reason }
        if speaker3D.settings != applied { return "3D sound was changed elsewhere, so the comparison ended." }
        switch speaker3D.status {
        case .active: return nil
        case .refused(let reason): return reason
        case .waitingForPlayback: return "Start playback with music to compare by ear."
        case .off: return "3D sound was turned off, so the comparison ended."
        }
    }

    var isSwitching: Bool { player.isSwitching }

    /// The strength first (a posted stage parameter), then the content republish with the side's trim, which builds
    /// with the new strength.
    func switchTo(_ settings: Speaker3DSettings, trimDB: Double) throws {
        if speaker3D.settings != settings { try speaker3D.apply(settings) }
        applied = settings
        try player.apply(baseline, attenuationDB: trimDB)
    }

    /// Back to what the profile stores (the settings the test started from, unless the user changed them meanwhile)
    /// and the captured content settings with no trim. Both are attempted even when the first fails.
    func restoreApplied() throws {
        let target = speaker3D.storedSettings ?? started
        var failure: Error?
        do {
            if speaker3D.settings != target { try speaker3D.apply(target) }
        } catch { failure = error }
        applied = speaker3D.settings
        try player.apply(baseline, attenuationDB: 0)
        if let failure { throw failure }
    }
}

extension ComparisonCandidates {
    static let speaker3DOnID = "speaker3d-on"
    static let speaker3DOffID = "speaker3d-off"
    static let speaker3DOnName = "3D sound on"
    static let speaker3DOffName = "3D sound off (same delay)"

    /// The two 3D sound sides while 3D sound is switched on; greyed with the reason when it cannot be compared now.
    @MainActor
    static func speaker3DSides(current: ContentABAuditionState, speaker3D: Speaker3DComparing) -> [ComparisonCandidate] {
        let settings = speaker3D.settings
        guard settings.enabled else { return [] }
        var reason: String?
        switch speaker3D.status {
        case .off: return []
        case .active: if settings.strength <= 0 { reason = "strength is 0 %" }
        case .waitingForPlayback: reason = "start playback first"
        case .refused(let why): reason = why
        }
        var on = ComparisonCandidate(kind: .speaker3DOn, name: speaker3DOnName, state: current)
        var off = ComparisonCandidate(kind: .speaker3DOff, name: speaker3DOffName, state: current)
        on.unavailableReason = reason
        off.unavailableReason = reason
        return [on, off]
    }
}

extension BlindLiveComparison {
    /// The pair's level match: side A is 3D sound at the running strength, side B strength 0.
    static func speaker3DMatch(
        speaker3D: Speaker3DComparing, content: ContentABAuditionState, sampleRate: Double
    ) throws -> ComparisonLevelMatch {
        let settings = speaker3D.settings
        guard let parameters = speaker3D.stageParameters(sampleRate: sampleRate),
              let on = Speaker3DLevelModel.powerRatio(parameters: parameters, strength: settings.strength, sampleRate: sampleRate),
              let off = Speaker3DLevelModel.powerRatio(parameters: parameters, strength: 0, sampleRate: sampleRate)
        else { throw Speaker3DComparisonError.levelModel }
        let dynamics = content.dynamics.hasActiveProcessing
        var match = try ComparisonLevelMatch.make(
            lanePowersA: [on], lanePowersB: [off], hasActiveDynamicsA: dynamics, hasActiveDynamicsB: dynamics)
        match.isElectricalModel = true
        return match
    }

    /// 3D sound on against off, level matched, with the current content settings on both sides.
    static func makeSpeaker3DService(
        speaker3D: Speaker3DComparing, player: ContentAuditionPlaying, kind: BlindComparisonService.Kind, trialCount: Int,
        initialAssignment: Bool = Bool.random(), nextAssignment: @escaping () -> Bool = { Bool.random() },
        switchHold: TimeInterval = ComparisonSwitchTiming.fixedSeconds, clock: @escaping () -> Date = { Date() }
    ) throws -> BlindComparisonService {
        if let reason = player.unavailableReason { throw Speaker3DComparisonError.notRunning(reason) }
        let settings = speaker3D.settings
        guard settings.enabled else { throw Speaker3DComparisonError.notRunning(Speaker3DStatus.off.text) }
        guard case .active = speaker3D.status else { throw Speaker3DComparisonError.notRunning(speaker3D.status.text) }
        guard settings.strength > 0 else { throw Speaker3DComparisonError.noStrength }
        let content = player.currentContentState()
        let level = try speaker3DMatch(speaker3D: speaker3D, content: content, sampleRate: player.outputSampleRate)
        let trimA = level.trimADB, trimB = level.trimBDB
        let floor = DSPGainConfiguration.inputPreampRange.lowerBound
        guard trimA >= -24, trimB >= -24, content.inputPreampDB + min(trimA, trimB) >= floor else {
            throw BlindLiveComparisonError.levelsTooFarApart
        }
        var offSettings = settings
        offSettings.strength = 0
        player.beginSession()
        let engine = Speaker3DComparisonEngine(speaker3D: speaker3D, player: player, baseline: content)
        return try BlindComparisonService(
            engine: engine,
            a: ComparisonSide(name: ComparisonCandidates.speaker3DOnName) { try engine.switchTo(settings, trimDB: trimA) },
            b: ComparisonSide(name: ComparisonCandidates.speaker3DOffName) { try engine.switchTo(offSettings, trimDB: trimB) },
            match: level, kind: kind, trialCount: trialCount, initialAssignment: initialAssignment,
            nextAssignment: nextAssignment, switchHold: switchHold, clock: clock)
    }
}
