import Foundation

// E12 S14 (G10), wired to the Dashboard's Output picker by E36 S10: change the output device while audio runs. The switch is an explicit user choice, so AGENTS.md section 3 is unchanged: the engine never follows
// a macOS default-output change and never falls back silently. This type only sequences the existing lifecycle: fade out
// and stop, select the new device, start again through the normal start path. A refused or failed switch returns to the
// previous device with a named reason. Control plane only; it adds nothing to the audio callback.

/// What the switch needs from the engine and the product start path. `OutputSwitchEngineTransport` adapts the real ones.
@MainActor
protocol OutputSwitchTransport: AnyObject {
    var isProcessing: Bool { get }
    var selectedOutputUID: String? { get }
    /// Processing has failed while it was switched off, so a new output must not start it.
    var mustStayStopped: Bool { get }
    /// UID and display name of every output the engine currently lists. Never reads the macOS default output.
    var availableOutputs: [(uid: String, name: String)] { get }
    /// Why no switch may begin now (a switch or a setup or rate change is under way); nil when one may.
    var blocker: String? { get }
    func beginSwitch()
    /// Ends whatever `stopProcessing` left open, after the switch and after its rollback alike.
    func finishSwitch()
    /// Fades out and tears down.
    func stopProcessing()
    func selectOutput(uid: String?) throws
    /// The normal start path, including the active-speaker failsafe and the first-start routing check.
    func startProcessing() async throws
}

enum OutputSwitchOutcome: Equatable {
    /// The chosen output was already selected.
    case unchanged
    /// Selected while stopped; nothing was running.
    case selected(name: String)
    /// Stopped, selected and started again on the new device.
    case switched(name: String)
    /// Cleared the output; processing stopped.
    case cleared
    /// The device is not listed. Nothing changed and audio was not interrupted.
    case refused(reason: String)
    /// The new device would not start; the previous device is running again.
    case rolledBack(reason: String)
    /// The new device would not start and the previous device did not start either; processing is stopped.
    case stoppedAfterFailure(reason: String)

    var errorMessage: String? {
        switch self {
        case .unchanged, .selected, .switched, .cleared: return nil
        case let .refused(reason), let .rolledBack(reason), let .stoppedAfterFailure(reason): return reason
        }
    }
}

@MainActor
final class LiveOutputSwitch {
    private let transport: OutputSwitchTransport
    private(set) var isSwitching = false

    init(transport: OutputSwitchTransport) { self.transport = transport }

    func switchOutput(to uid: String?) async -> OutputSwitchOutcome {
        guard !isSwitching else { return .refused(reason: "An output switch is already in progress.") }
        if uid != transport.selectedOutputUID, let blocker = transport.blocker { return .refused(reason: blocker) }
        isSwitching = true
        transport.beginSwitch()
        defer {
            transport.finishSwitch()
            isSwitching = false
        }

        let previous = transport.selectedOutputUID
        if uid == previous { return .unchanged }
        let outputs = transport.availableOutputs
        func name(_ uid: String?) -> String { outputs.first { $0.uid == uid }?.name ?? "the previous output" }

        guard let uid else {
            if transport.isProcessing { transport.stopProcessing() }
            do { try transport.selectOutput(uid: nil) } catch { return .refused(reason: error.localizedDescription) }
            return .cleared
        }
        guard outputs.contains(where: { $0.uid == uid }) else {
            return .refused(reason: "That output is not available, so the output was not changed.")
        }

        guard transport.isProcessing else {
            do { try transport.selectOutput(uid: uid) } catch { return .refused(reason: error.localizedDescription) }
            return .selected(name: name(uid))
        }

        let mustStayStopped = transport.mustStayStopped
        transport.stopProcessing()
        do {
            try transport.selectOutput(uid: uid)
            if mustStayStopped { return .selected(name: name(uid)) }
            try await transport.startProcessing()
            return .switched(name: name(uid))
        } catch {
            let reason = "Could not play on \(name(uid)): \(error.localizedDescription)"
            return await restore(previous, reason: reason)
        }
    }

    private func restore(_ previous: String?, reason: String) async -> OutputSwitchOutcome {
        transport.stopProcessing()
        // Picked while waiting for an unplugged output (or it was unplugged mid-switch): the wait cannot be taken up again.
        if let previous, !transport.availableOutputs.contains(where: { $0.uid == previous }) {
            return .stoppedAfterFailure(reason: reason + " The previous output is disconnected, so processing is stopped and "
                + "plugging it back in will not resume it. Choose an output and press Start.")
        }
        do {
            try transport.selectOutput(uid: previous)
            guard previous != nil else { return .stoppedAfterFailure(reason: reason) }
            try await transport.startProcessing()
            return .rolledBack(reason: reason + " Back on the previous output.")
        } catch {
            return .stoppedAfterFailure(reason: reason + " The previous output would not start either, so processing is stopped.")
        }
    }
}

/// The real transport: the engine's stop and select, and the product start path.
///
/// The stop is a setup change's, not the user's: an output that feeds drivers through a crossover stays muted until the
/// next session runs (E39 G61, G94), and a Stop the user presses during the switch is final (E39 G70).
@MainActor
final class OutputSwitchEngineTransport: OutputSwitchTransport {
    private let engine: AudioIOEngine
    private let start: (() async throws -> Void)?
    private var userStops = 0
    private var stopped = false

    /// `start` replaces the product start path in tests of the adapter itself.
    init(engine: AudioIOEngine, start: (() async throws -> Void)? = nil) {
        self.engine = engine
        self.start = start
    }

    var isProcessing: Bool {
        switch engine.lifecycleState {
        case .idle, .stopping: return false
        default: return true
        }
    }
    var selectedOutputUID: String? { engine.routeConfiguration.selectedOutputUID }
    var mustStayStopped: Bool { engine.lifecycleState == .failed && engine.transport.failedWhileProcessingOff }
    var availableOutputs: [(uid: String, name: String)] { engine.outputDevices.map { ($0.uid, $0.name) } }
    var blocker: String? {
        if engine.transport.outputSwitchInProgress { return "An output switch is already in progress." }
        if engine.transport.setupChangeRunning || engine.transport.setupRestartsPending > 0 || engine.recovery.userRateChangeInFlight {
            return "A change to the setup is still being applied, so the output was not changed. Try again in a moment."
        }
        return nil
    }
    func beginSwitch() {
        engine.transport.setOutputSwitchInProgress(true)
        userStops = engine.transport.userStops
    }
    func finishSwitch() {
        if stopped { engine.endCrossoverGap() }
        stopped = false
        engine.transport.setOutputSwitchInProgress(false)
    }
    func stopProcessing() {
        stopped = true
        engine.stopForSetupChange(cause: .stop)
    }
    func selectOutput(uid: String?) throws { try engine.selectOutput(uid: uid) }
    func startProcessing() async throws {
        if stopped { engine.extendCrossoverGap() }  // the outputs only the new setup feeds
        if let start { return try await start() }
        // `ProductController`'s start, with its failsafe and first-start routing checks; without a product (previews and
        // engine tests) the engine's own start, which keeps its guards.
        if let start = engine.transport.setupChangeStart { try await start(userStops) } else { try engine.start() }
    }
}

extension MenuBarRemoteModel {
    /// The picker works while processing runs (E12 S14). It is off only during the start-up and tear-down states and
    /// while a switch is already in progress.
    static func outputPickerEnabled(lifecycle: AudioLifecycleState, switching: Bool) -> Bool {
        guard !switching else { return false }
        switch lifecycle {
        case .idle, .running, .recoveringOutput, .outputHeldByAnotherApp, .failed: return true
        default: return false
        }
    }
}

/// E36 S10: what the Dashboard's Output picker does with a choice.
@MainActor
enum DashboardOutputChoice {
    /// Off while following macOS. A group's choice is a setup change that restarts by itself, so it needs no state check.
    static func isEnabled(engine: AudioIOEngine, playsGroup: Bool, followingMacOS: Bool) -> Bool {
        let switching = engine.transport.outputSwitchInProgress
        if followingMacOS { return false }
        return playsGroup ? !switching : MenuBarRemoteModel.outputPickerEnabled(lifecycle: engine.lifecycleState, switching: switching)
    }

    /// Plain selection (and a group's question) happens at once; while processing runs, the fade, stop, select and start of
    /// `LiveOutputSwitch`. `finished` gets the reason when the new output was refused.
    static func choose(
        _ uid: String?, engine: AudioIOEngine, profiles: ProductProfileController?,
        finished: @escaping (_ error: String?) -> Void, leaveGroup: (OutputGroupLeave?) -> Void
    ) {
        let transport = OutputSwitchEngineTransport(engine: engine)
        if (profiles != nil && engine.activeOutputGroup != nil) || !transport.isProcessing {
            do {
                if let profiles { leaveGroup(try profiles.chooseOutput(uid)) } else { try engine.selectOutput(uid: uid) }
                finished(nil)
            } catch { finished(error.localizedDescription) }
            return
        }
        Task { @MainActor in finished(await LiveOutputSwitch(transport: transport).switchOutput(to: uid).errorMessage) }
    }

    /// Correction is part of the Playback System and stays on when the output changes; say so on an output the system was
    /// not saved for. Nil otherwise.
    static func correctionNote(engine: AudioIOEngine, profiles: ProductProfileController?) -> String? {
        guard let profiles, engine.activeOutputGroup == nil, !profiles.selectedSystemOutputMatches,
              let system = profiles.selectedSystemProfile, let saved = system.state.associatedOutputUID,
              let selected = engine.selectedOutputDevice else { return nil }
        var active: [String] = []
        if engine.roomCorrectionConfiguration.enabled { active.append("room correction") }
        if engine.headphoneDeviceProfileConfiguration?.enabled == true { active.append("headphone correction") }
        guard !active.isEmpty else { return nil }
        let savedName = engine.outputDevices.first { $0.uid == saved }?.name ?? "another output"
        return "\u{201C}\(system.name)\u{201D} was saved for \(savedName). Its \(active.joined(separator: " and ")) "
            + "\(active.count > 1 ? "are" : "is") still on for \(selected.name)."
    }
}
