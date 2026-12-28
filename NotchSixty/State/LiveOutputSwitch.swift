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
    /// How often the user has asked for Stop.
    var userStopCount: Int { get }
    /// Waits, for a bounded time and without blocking, until the started session runs.
    func waitUntilRunning() async -> Bool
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
    /// The tap path's holding tap and Mac-output move; nil where the Mac's output is not this switch's business.
    private let protection: (any OutputSwitchProtecting)?
    private(set) var isSwitching = false

    init(transport: OutputSwitchTransport, protection: (any OutputSwitchProtecting)? = nil) {
        self.transport = transport
        self.protection = protection
    }

    private struct Step: LocalizedError {
        let errorDescription: String?
        static let move = Step(errorDescription: "macOS did not move the sound output to it.")
        static let notRunning = Step(errorDescription: "Processing did not start on it.")
        static let changed = Step(errorDescription: "The output or the setup changed while it was being switched.")
    }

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
            protection?.notePick(nil)
            return .cleared
        }
        guard outputs.contains(where: { $0.uid == uid }) else {
            return .refused(reason: "That output is not available, so the output was not changed.")
        }

        guard transport.isProcessing else {
            do { try transport.selectOutput(uid: uid) } catch { return .refused(reason: error.localizedDescription) }
            protection?.notePick(uid)
            return .selected(name: name(uid))
        }

        let mustStayStopped = transport.mustStayStopped
        let stops = transport.userStopCount
        /// Stop or Quit since the switch began: nothing more is started.
        func abandoned() -> Bool { transport.userStopCount != stops || protection?.isShutDown == true }
        if !mustStayStopped, let protection, !(await protection.raise()) {
            return .refused(reason: "Notch Sixty could not silence other apps first, so the output was not changed.")
        }
        if abandoned() {
            protection?.releaseNow()
            return .refused(reason: "Processing was stopped, so the output was not changed.")
        }

        transport.stopProcessing()
        do {
            try transport.selectOutput(uid: uid)
            if mustStayStopped || abandoned() { return stoppedSelected(uid, name: name(uid)) }
            if let protection, !(await protection.move(to: uid)) { throw Step.move }
            if abandoned() { return stoppedSelected(uid, name: name(uid)) }
            try await transport.startProcessing()
            if let protection {
                if abandoned() { return stoppedSelected(uid, name: name(uid)) }
                guard await transport.waitUntilRunning() else { throw Step.notRunning }
                guard await protection.release(onto: uid) else { throw Step.changed }
            }
            return .switched(name: name(uid))
        } catch {
            let reason = "Could not play on \(name(uid)): \(error.localizedDescription)"
            if abandoned() {
                protection?.releaseNow()
                return .stoppedAfterFailure(reason: reason)
            }
            return await restore(previous, reason: reason, abandoned: abandoned)
        }
    }

    private func stoppedSelected(_ uid: String, name: String) -> OutputSwitchOutcome {
        protection?.releaseNow()
        protection?.notePick(uid)
        return .selected(name: name)
    }

    /// Back to the previous output, the Mac's output first. Whatever cannot be undone leaves the hold up.
    private func restore(_ previous: String?, reason: String, abandoned: () -> Bool) async -> OutputSwitchOutcome {
        transport.stopProcessing()
        func kept(_ text: String) -> OutputSwitchOutcome {
            // A Stop asked for on the way back releases, as it does everywhere.
            if abandoned() { protection?.releaseNow() } else { protection?.keep() }
            return .stoppedAfterFailure(reason: text)
        }
        let movedBack = await protection?.moveBack() ?? true
        // Picked while waiting for an unplugged output (or it was unplugged mid-switch): the wait cannot be taken up again.
        if let previous, !transport.availableOutputs.contains(where: { $0.uid == previous }) {
            return kept(reason + " The previous output is disconnected, so processing is stopped and "
                + "plugging it back in will not resume it. Choose an output or press Start.")
        }
        if !movedBack {
            return kept(reason + " macOS would not move the sound output back, so processing is stopped.")
        }
        do {
            try transport.selectOutput(uid: previous)
            guard previous != nil, !abandoned() else {
                protection?.releaseNow()
                return .stoppedAfterFailure(reason: reason)
            }
            try await transport.startProcessing()
            if let protection {
                if abandoned() {
                    protection.releaseNow()
                    return .stoppedAfterFailure(reason: reason)
                }
                guard await transport.waitUntilRunning() else { throw Step.notRunning }
                guard await protection.release(onto: previous ?? "") else { throw Step.changed }
            }
            return .rolledBack(reason: reason + " Back on the previous output.")
        } catch {
            transport.stopProcessing()
            return kept(reason + " The previous output would not start either, so processing is stopped.")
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

    var userStopCount: Int { engine.transport.userStops }
    func waitUntilRunning() async -> Bool {
        let end = ContinuousClock.now + (engine.transport.macOutputHold?.timing.running ?? .seconds(5))
        while engine.lifecycleState != .running {
            // A Stop or a Quit ends the wait: nothing more is going to reach running.
            if ContinuousClock.now >= end || engine.transport.userStops != userStops
                || engine.transport.macOutputHold?.isShutDown == true { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }
    var isProcessing: Bool {
        // A Mac kept silent after a failed change is still mid-change: the next pick runs the protected switch.
        if engine.transport.macOutputHold?.isKeeping == true { return true }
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
        return engine.transport.macOutputHold?.blocker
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
        let hold = engine.transport.macOutputHold
        let movesMac = hold.map { !$0.driverHoldsMacOutput } ?? false
        // Mid-switch the session is stopped, so without this a second pick would take the stopped path below.
        if engine.transport.outputSwitchInProgress {
            finished("An output switch is already in progress.")
            return
        }
        let group = profiles != nil && engine.activeOutputGroup != nil
        // A group cannot be left inside the protected order, so on the tap path it is changed while stopped.
        if group, transport.isProcessing, movesMac {
            finished(Self.groupRefusal)
            return
        }
        if group || !transport.isProcessing {
            do {
                if let profiles { leaveGroup(try profiles.chooseOutput(uid)) } else { try engine.selectOutput(uid: uid) }
                // Only what was applied: a group may still be asking.
                if engine.routeConfiguration.selectedOutputUID == uid { hold?.notePick(uid) }
                finished(nil)
            } catch { finished(error.localizedDescription) }
            return
        }
        Task { @MainActor in
            // A kept hold goes into the switch whatever the path now is, so that the switch can release it.
            let protection = movesMac || hold?.isKeeping == true ? hold : nil
            let outcome = await LiveOutputSwitch(transport: transport, protection: protection).switchOutput(to: uid)
            // With the driver on, only the output the Mac gets back changes.
            if !movesMac, let uid {
                switch outcome {
                case .switched, .selected: hold?.notePick(uid)
                default: break
                }
            }
            finished(outcome.errorMessage)
        }
    }

    static let groupRefusal = "A group of DACs is playing. Stop processing, then choose the output."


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
