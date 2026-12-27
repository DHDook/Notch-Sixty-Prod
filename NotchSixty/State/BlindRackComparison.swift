import Foundation

// E33 S24 (G80, G46; behind `e12.blind-listening` and `e33.page-enhancements`): the Plug-ins rack "Compare blind..." entry.
// The two sides are the rack on and the whole rack bypassed. A bypassed slot keeps its latency, so timing does not change
// between sides. Control plane, main actor; nothing here runs on an audio thread. Every switch is the normal rack
// transaction (`mutateAudioUnitRack`, live exchange with a crossfade), never a second graph. Allocation: allocates
// (offline). Synchronisation: one in-flight switch at a time. Latency: unchanged. Sample rate: any rate to 384 kHz (no
// rate-dependent maths here). Reset: `restoreApplied` puts the rack back as it was at the start, on close, stop, output
// change or any failed switch.
// E33 G118: before the test the rack's level change is measured on the programme that is playing (the core's tap,
// `n60/rack_level.h`), and the louder side is turned down by a trim on the live exchange. Without a measurement there is
// no test.

/// The rack as the comparison sees it. Production is `ProductRackComparing`; tests inject a fake.
@MainActor
protocol RackComparing: AnyObject {
    /// True when at least one slot holds a plug-in.
    var hasPlugins: Bool { get }
    /// True when every occupied slot is bypassed (the page's "Bypass rack").
    var isBypassed: Bool { get }
    var slots: [AudioUnitRackSlotState] { get }
    /// The live exchange of the running session, which measures and trims; nil when nothing is running.
    var levelSwitchboard: AudioUnitLiveRackSwitchboard? { get }
    func setBypassed(_ bypassed: Bool) async throws
}

/// Production: switches the rack through the product's rack mutation, remembering each slot's earlier flag like the
/// page's "Bypass rack" switch does.
@MainActor
final class ProductRackComparing: RackComparing {
    private let product: ProductController

    init(product: ProductController) { self.product = product }

    var hasPlugins: Bool { product.audioUnitHost.rackConfiguration.occupiedSlotCount > 0 }
    var isBypassed: Bool { AudioUnitRackBypass.isBypassed(product.audioUnitHost.rackConfiguration) }
    var slots: [AudioUnitRackSlotState] { product.audioUnitHost.rackConfiguration.slots }
    var levelSwitchboard: AudioUnitLiveRackSwitchboard? { product.audioEngine.stagedAudioUnitRack }

    func setBypassed(_ bypassed: Bool) async throws {
        let host = product.audioUnitHost
        if bypassed {
            let result = AudioUnitRackBypass.bypassing(host.rackConfiguration)
            _ = try await product.mutateAudioUnitRack(.replaceConfiguration(result.configuration))
            host.rememberRackBypass(saved: result.saved)
        } else {
            let restored = AudioUnitRackBypass.restoring(host.rackConfiguration, saved: host.rackBypassSaved)
            _ = try await product.mutateAudioUnitRack(.replaceConfiguration(restored))
        }
    }
}

/// The settings of the rack that a comparison depends on. Bypass flags are compared apart (switching sides changes them).
private func rackSettings(_ slots: [AudioUnitRackSlotState]) -> [AudioUnitRackSlotState] {
    slots.map { slot in
        var copy = slot
        copy.bypassed = false
        copy.opaqueFullState = nil
        copy.lastKnownLatencyFrames = nil
        copy.lastKnownTailFrames = nil
        return copy
    }
}

/// Runs the rack switches for a comparison. `ComparisonSide.activate` is synchronous, so a switch starts a task and the
/// service waits on `isSwitching`; a failure ends the test through `unavailableReason`, which restores the rack.
@MainActor
final class RackSideSwitcher: ComparisonEngine {
    private let rack: RackComparing
    private let startedBypassed: Bool
    private let playback: () -> String?
    private let match: ComparisonLevelMatch
    private let switchboard: AudioUnitLiveRackSwitchboard?
    private let startSlots: [AudioUnitRackSlotState]
    private var task: Task<Void, Never>?
    private(set) var failure: String?
    private(set) var busy = false
    private(set) var targetBypassed: Bool

    /// `match`: side A (`gainA`) is the rack on, side B the bypassed rack. The rack-on trim is applied at once.
    init(rack: RackComparing, match: ComparisonLevelMatch, playbackUnavailableReason: @escaping () -> String?) {
        self.rack = rack
        self.match = match
        playback = playbackUnavailableReason
        startedBypassed = rack.isBypassed
        targetBypassed = rack.isBypassed
        switchboard = rack.levelSwitchboard
        startSlots = rack.slots
        switchboard?.setActiveLevelTrim(match.gainA)
    }

    var unavailableReason: String? {
        failure ?? playback()
            ?? (changedOutside ? "The plug-in rack changed, so the measured level no longer holds. The test ended." : nil)
    }
    var isSwitching: Bool { busy }

    /// A new session, another plug-in or setting, or a bypass flag that is not the side being played.
    private var changedOutside: Bool {
        guard !busy else { return false }
        let slots = rack.slots
        if rack.levelSwitchboard !== switchboard || rackSettings(slots) != rackSettings(startSlots) { return true }
        return targetBypassed ? !rack.isBypassed : slots.map(\.bypassed) != startSlots.map(\.bypassed)
    }

    /// Moves the rack to on (`false`) or bypassed (`true`). Refused while an earlier switch is still running.
    func switchTo(bypassed: Bool) throws {
        guard !busy else { throw RackComparisonError.switching }
        guard bypassed != targetBypassed else { return }
        start(bypassed: bypassed)
    }

    func restoreApplied() throws {
        // A switch back to the starting side that is still running publishes its trim, so it needs a restore after it.
        guard busy || targetBypassed != startedBypassed else {
            switchboard?.setActiveLevelTrim(1)
            return
        }
        start(bypassed: startedBypassed, restoring: true)
    }

    /// Awaits the running switch (tests and callers that need the rack settled).
    func settle() async { await task?.value }

    private func start(bypassed: Bool, restoring: Bool = false) {
        busy = true
        targetBypassed = bypassed
        let previous = task
        // Strong on purpose: a restore started by `close()` must finish even after the page drops the service.
        task = Task { @MainActor in
            await previous?.value
            // The new generation starts with its side's trim, so the crossfade never plays it unmatched.
            self.switchboard?.setNextLevelTrim(restoring ? 1 : bypassed ? self.match.gainB : self.match.gainA)
            do {
                // A restore leaves a rack the user has already switched back on alone.
                if !restoring || self.rack.isBypassed != bypassed { try await self.rack.setBypassed(bypassed) }
            } catch {
                if !restoring {
                    self.failure = "The plug-in rack could not be switched (\(error.localizedDescription)), so the test ended and your rack is back."
                }
            }
            self.switchboard?.setNextLevelTrim(1)
            if restoring { self.switchboard?.setActiveLevelTrim(1) }
            self.busy = false
        }
    }
}

enum RackComparisonError: Error, Equatable, LocalizedError {
    case switching
    case noPlugins
    case alreadyBypassed
    case mixedSides
    case notPlaying
    case playbackLost(String)
    case changedDuringMeasurement
    case tooQuiet
    case notFinite
    case implausible
    case interrupted

    var errorDescription: String? {
        switch self {
        case .switching: return "Wait for the switch to finish."
        case .noPlugins: return "The plug-in rack is empty, so there is nothing to compare."
        case .alreadyBypassed: return "Switch Bypass rack off on the Plug-ins page first, then start the test."
        case .mixedSides: return "Plug-in rack sides can only be compared with each other. Choose both rack sides, or neither."
        case .notPlaying: return "Start playback with music before comparing the plug-in rack: its level is measured on what is playing."
        case .playbackLost(let reason): return reason
        case .changedDuringMeasurement: return "The plug-in rack changed while its level was being measured. Press Start again."
        case .tooQuiet: return "The levels could not be matched: there was silence or too little sound. Play steady music and press Start again."
        case .notFinite: return "The levels could not be matched: the plug-in rack produced invalid audio."
        case .implausible: return "The levels could not be matched: the rack mutes the sound or changes its level by more than 24 dB, so no test was started."
        case .interrupted: return "The level measurement was interrupted. Press Start again."
        }
    }
}

extension ComparisonCandidates {
    static let rackOnID = "rack-on"
    static let rackBypassedID = "rack-bypassed"

    /// The two plug-in rack sides; the content settings stay as they are on both.
    static func rackSides(current: ContentABAuditionState) -> [ComparisonCandidate] {
        [ComparisonCandidate(kind: .rackOn, name: "Plug-in rack on", state: current),
         ComparisonCandidate(kind: .rackBypassed, name: "Plug-in rack bypassed", state: current)]
    }
}

extension ComparisonLevelMatch {
    /// E33 G118: the match from the rack's measured input and output powers. Side A is the rack on (the output), side B
    /// the bypassed rack (the input). Only the louder side is turned down.
    static func measuredRack(inputPower: Double, outputPower: Double) throws -> ComparisonLevelMatch {
        var match = try make(lanePowersA: [outputPower], lanePowersB: [inputPower], hasActiveDynamicsA: true)
        match.isRackMeasured = true
        return match
    }
}

extension BlindLiveComparison {
    static let rackMeasurePolls = 120

    /// Measures the rack on the programme that is playing. Throws when there is no usable reading.
    static func measureRackMatch(
        rack: RackComparing, playbackUnavailableReason: () -> String?, poll: @MainActor () async -> Void
    ) async throws -> ComparisonLevelMatch {
        guard let switchboard = rack.levelSwitchboard else { throw RackComparisonError.notPlaying }
        let slots = rack.slots
        switchboard.armLevelMeasurement()
        for _ in 0..<rackMeasurePolls {
            await poll()
            try Task.checkCancellation()
            if let reason = playbackUnavailableReason() { throw RackComparisonError.playbackLost(reason) }
            guard rack.levelSwitchboard === switchboard, rack.slots == slots else {
                throw RackComparisonError.changedDuringMeasurement
            }
            let reading = switchboard.levelReading()
            switch reading.status {
            case N60_RACK_LEVEL_MEASURING: continue
            case N60_RACK_LEVEL_READY:
                return try ComparisonLevelMatch.measuredRack(inputPower: reading.input, outputPower: reading.output)
            case N60_RACK_LEVEL_TOO_QUIET: throw RackComparisonError.tooQuiet
            case N60_RACK_LEVEL_NOT_FINITE: throw RackComparisonError.notFinite
            case N60_RACK_LEVEL_IMPLAUSIBLE: throw RackComparisonError.implausible
            default: throw RackComparisonError.interrupted
            }
        }
        // The render thread never finished: no audio is passing through the rack.
        throw RackComparisonError.tooQuiet
    }

    /// Rack on against the whole rack bypassed. Side A is the rack on, side B the bypassed rack.
    static func makeRackService(
        rack: RackComparing, match: ComparisonLevelMatch, kind: BlindComparisonService.Kind, trialCount: Int,
        playbackUnavailableReason: @escaping () -> String?,
        initialAssignment: Bool = Bool.random(), nextAssignment: @escaping () -> Bool = { Bool.random() },
        switchHold: TimeInterval = ComparisonSwitchTiming.fixedSeconds, clock: @escaping () -> Date = { Date() }
    ) throws -> BlindComparisonService {
        guard rack.hasPlugins else { throw RackComparisonError.noPlugins }
        guard !rack.isBypassed else { throw RackComparisonError.alreadyBypassed }
        let switcher = RackSideSwitcher(rack: rack, match: match, playbackUnavailableReason: playbackUnavailableReason)
        return try BlindComparisonService(
            engine: switcher,
            a: ComparisonSide(name: "Plug-in rack on") { try switcher.switchTo(bypassed: false) },
            b: ComparisonSide(name: "Plug-in rack bypassed") { try switcher.switchTo(bypassed: true) },
            match: match, kind: kind, trialCount: trialCount, initialAssignment: initialAssignment,
            nextAssignment: nextAssignment, switchHold: switchHold, clock: clock)
    }
}
