import Foundation

// E33 S24 (G80, G46; behind `e12.blind-listening` and `e33.page-enhancements`): the Plug-ins rack "Compare blind..." entry.
// The two sides are the rack on and the whole rack bypassed. A bypassed slot keeps its latency, so timing does not change
// between sides. Control plane, main actor; nothing here runs on an audio thread. Every switch is the normal rack
// transaction (`mutateAudioUnitRack`, live exchange with a crossfade), never a second graph. Allocation: allocates
// (offline). Synchronisation: one in-flight switch at a time. Latency: unchanged. Sample rate: any rate to 384 kHz (no
// rate-dependent maths here). Reset: `restoreApplied` puts the rack back as it was at the start, on close, stop, output
// change or any failed switch.

/// The rack as the comparison sees it. Production is `ProductRackComparing`; tests inject a fake.
@MainActor
protocol RackComparing: AnyObject {
    /// True when at least one slot holds a plug-in.
    var hasPlugins: Bool { get }
    /// True when every occupied slot is bypassed (the page's "Bypass rack").
    var isBypassed: Bool { get }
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

/// Runs the rack switches for a comparison. `ComparisonSide.activate` is synchronous, so a switch starts a task and the
/// service waits on `isSwitching`; a failure ends the test through `unavailableReason`, which restores the rack.
@MainActor
final class RackSideSwitcher: ComparisonEngine {
    private let rack: RackComparing
    private let startedBypassed: Bool
    private let playback: () -> String?
    private var task: Task<Void, Never>?
    private(set) var failure: String?
    private(set) var busy = false
    private(set) var targetBypassed: Bool

    init(rack: RackComparing, playbackUnavailableReason: @escaping () -> String?) {
        self.rack = rack
        playback = playbackUnavailableReason
        startedBypassed = rack.isBypassed
        targetBypassed = rack.isBypassed
    }

    var unavailableReason: String? { failure ?? playback() }
    var isSwitching: Bool { busy }

    /// Moves the rack to on (`false`) or bypassed (`true`). Refused while an earlier switch is still running.
    func switchTo(bypassed: Bool) throws {
        guard !busy else { throw RackComparisonError.switching }
        guard bypassed != targetBypassed else { return }
        start(bypassed: bypassed)
    }

    func restoreApplied() throws {
        guard targetBypassed != startedBypassed else { return }
        start(bypassed: startedBypassed, ignoreFailure: true)
    }

    /// Awaits the running switch (tests and callers that need the rack settled).
    func settle() async { await task?.value }

    private func start(bypassed: Bool, ignoreFailure: Bool = false) {
        busy = true
        targetBypassed = bypassed
        let previous = task
        // Strong on purpose: a restore started by `close()` must finish even after the page drops the service.
        task = Task { @MainActor in
            await previous?.value
            do { try await self.rack.setBypassed(bypassed) } catch {
                if !ignoreFailure {
                    self.failure = "The plug-in rack could not be switched (\(error.localizedDescription)), so the test ended and your rack is back."
                }
            }
            self.busy = false
        }
    }
}

enum RackComparisonError: Error, Equatable, LocalizedError {
    case switching
    case noPlugins
    case alreadyBypassed
    case mixedSides

    var errorDescription: String? {
        switch self {
        case .switching: return "Wait for the switch to finish."
        case .noPlugins: return "The plug-in rack is empty, so there is nothing to compare."
        case .alreadyBypassed: return "Switch Bypass rack off on the Plug-ins page first, then start the test."
        case .mixedSides: return "Plug-in rack sides can only be compared with each other. Choose both rack sides, or neither."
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
    /// E33 S24: a plug-in's own gain is not measured, so the two rack sides are not level matched (see the epic's gaps).
    static var unmeasuredRack: ComparisonLevelMatch {
        var match = ComparisonLevelMatch(
            levelADB: 0, levelBDB: 0, gainA: 1, gainB: 1, remainingDifferenceDB: 0, isApproximate: true)
        match.isRackUnmatched = true
        return match
    }
}

extension BlindLiveComparison {
    /// Rack on against the whole rack bypassed. Side A is the rack on, side B the bypassed rack.
    static func makeRackService(
        rack: RackComparing, kind: BlindComparisonService.Kind, trialCount: Int,
        playbackUnavailableReason: @escaping () -> String?,
        initialAssignment: Bool = Bool.random(), nextAssignment: @escaping () -> Bool = { Bool.random() },
        switchHold: TimeInterval = ComparisonSwitchTiming.fixedSeconds, clock: @escaping () -> Date = { Date() }
    ) throws -> BlindComparisonService {
        guard rack.hasPlugins else { throw RackComparisonError.noPlugins }
        guard !rack.isBypassed else { throw RackComparisonError.alreadyBypassed }
        let switcher = RackSideSwitcher(rack: rack, playbackUnavailableReason: playbackUnavailableReason)
        return try BlindComparisonService(
            engine: switcher,
            a: ComparisonSide(name: "Plug-in rack on") { try switcher.switchTo(bypassed: false) },
            b: ComparisonSide(name: "Plug-in rack bypassed") { try switcher.switchTo(bypassed: true) },
            match: .unmeasuredRack, kind: kind, trialCount: trialCount, initialAssignment: initialAssignment,
            nextAssignment: nextAssignment, switchHold: switchHold, clock: clock)
    }
}
