import Foundation

// E36 S3b: the engine half of the input switch (design note 7, gap G10). The coordinator's `InputSwitchHooks` land here:
// fade out is the engine's own stop (it fades to zero and waits for the callback to report silence), the source change is the
// selection that the next session reads, and the fade in is the new session's output gate. Main actor, control plane.

/// The slice of the engine the switch needs, so tests drive it without Core Audio.
@MainActor
protocol InputSwitchEngine: AnyObject {
    var isRunningForInputSwitch: Bool { get }
    /// True when the last start failed and left the engine in its failed state (it must be stopped before it can start).
    var isFailedForInputSwitch: Bool { get }
    /// E36 G47/G56: failed, or left stopped by a setup change that should be playing, with no rebuild or change under way
    /// and every output present and free. While a DAC is missing or held it stays on the driver path, muted.
    var needsTapFallbackForInputSwitch: Bool { get }
    func stopForInputSwitch()
    func startForInputSwitch() throws
    /// E36 G56: a setup change that failed before the driver was engaged is no reason to start anything now.
    func forgetSetupLeftStoppedForInputSwitch()
    func noteInputSwitch(_ message: String)
    /// Counts the user's Stops, including one pressed while the engine is idle (G48).
    var userStopsForInputSwitch: Int { get }
    /// A Stop keeps a silent session on the output (processing-off silence, E38 I6).
    var silencesWhileOffForInputSwitch: Bool { get }
    /// The next `startForInputSwitch` starts that silent session and never turns processing on.
    func restartSilentForInputSwitch()
}

@MainActor
extension AudioIOEngine: InputSwitchEngine {
    // E38 I6 fix: a silent processing-off session (published `idle`) also restarts on the new input, silent again.
    var isRunningForInputSwitch: Bool { transportActive }
    func stopForInputSwitch() {
        // E38 I6 fix: remember that processing was off, so every restart of this switch (and each retry after a refused
        // one, which clears the hold) starts silent and never turns processing on by itself.
        // G47: a failure clears the hold, so a session that failed while processing was off remembers that here.
        transport.inputSwitchRestartsSilent = transport.processingOffHold
            || (lifecycleState == .failed && transport.failedWhileProcessingOff)
        keepingStagedRack { stop() }
    }
    private var leftStoppedBySetupChange: Bool {
        lifecycleState == .idle && transport.setupLeftStoppedAtStops == transport.userStops
    }
    /// The setup change could not start either way, so the driver path, which it may have failed on, is given up.
    func noteSetupLeftStopped(_ leftStopped: Bool) {
        guard leftStopped, lifecycle.state == .idle else { return }
        transport.setupLeftStoppedAtStops = transport.userStops
        transport.inputSwitchRestartsSilent = false  // it was playing, so processing is on
        transport.owesRackRebuild = true  // the change's own stop dropped the rack
    }
    func forgetSetupLeftStoppedForInputSwitch() {
        transport.setupLeftStoppedAtStops = nil
        transport.owesRackRebuild = false
    }
    /// E36 G55: the switch's own stops keep the staged plug-in rack for the start that follows.
    private func keepingStagedRack<T>(_ body: () throws -> T) rethrows -> T {
        transport.keepsStagedRack = true
        defer { transport.keepsStagedRack = false }
        return try body()
    }
    var isFailedForInputSwitch: Bool { lifecycleState == .failed }
    var needsTapFallbackForInputSwitch: Bool {
        guard lifecycleState == .failed || leftStoppedBySetupChange, !transport.setupChangeRunning, !recovery.userRateChangeInFlight,
              absentGroupMemberUIDs().isEmpty, let output = selectedOutputDevice else { return false }
        let used = Set((activeOutputGroup?.deviceUIDs ?? []) + [output.uid])
        return !outputDevices.contains { used.contains($0.uid) && exclusiveHolder(of: $0) != nil }
    }
    func noteInputSwitch(_ message: String) { setLastError(message) }
    var userStopsForInputSwitch: Int { transport.userStops }
    var silencesWhileOffForInputSwitch: Bool { transport.processingOffHoldAllowed }
    func restartSilentForInputSwitch() { transport.inputSwitchRestartsSilent = true }
    func startForInputSwitch() throws {
        if let output = selectedOutputDevice { detachAudioUnitRackIfIncompatible(with: output) }
        try keepingStagedRack { try startKeepingRackForInputSwitch() }
        requestAudioUnitRackRebuildIfPending()
        // A rack the setup change dropped is built again once playback runs, as after a rate change.
        guard transport.owesRackRebuild, lifecycle.state == .running else { return }
        transport.owesRackRebuild = false
        if stagedAudioUnitRack == nil { onAudioUnitRackRequiresRebuild?() }
    }
    private func startKeepingRackForInputSwitch() throws {
        // `start` does nothing from the failed state, so a retry after a failed start clears it first.
        if lifecycleState == .failed { stop() }
        if transport.inputSwitchRestartsSilent {  // E38 I6 fix: processing stays off, silent
            _ = try startSilentWhileOff()
            return
        }
        try start()
    }
}

@MainActor
final class DriverEngineSwitcher {
    private weak var engine: (any InputSwitchEngine)?
    private let selection: DriverCaptureSelection
    private let request: () -> DriverCaptureSelection.Request?
    private var wasRunning = false
    /// Why the engine is stopped and the poll may start it again (G21).
    private enum Retry { case none, afterFade, afterFailedStart }
    private var retry = Retry.none
    /// The user Stop count when the owed restart was refused.
    private var userStopsAtRefusal = 0
    private(set) var failure: String?

    init(selection: DriverCaptureSelection = .shared, request: @escaping () -> DriverCaptureSelection.Request?) {
        self.selection = selection
        self.request = request
    }

    func attach(_ engine: any InputSwitchEngine) { self.engine = engine }

    /// The same engine as the rate-following port (E36 S6b), when it offers one.
    var rateFollowingEngine: (any RateFollowingEngine)? { engine as? any RateFollowingEngine }

    /// The open driver session offers players every DAC rate, or only the current one.
    func setFollowsPlayerRate(_ follows: Bool) { selection.setFollowsPlayerRate(follows) }

    var hooks: InputSwitchHooks {
        InputSwitchHooks(
            fadeOut: { [weak self] in self?.fadeOut() },
            applySource: { [weak self] path in self?.apply(path) },
            fadeIn: {},
            applyFailure: { [weak self] in self?.failure },
            preflight: { [weak self] in
                guard let self, request() == nil else { return nil }
                return Self.notReadyMessage
            },
            playbackFailed: { [weak self] in self?.engine?.needsTapFallbackForInputSwitch ?? false },
            announce: { [weak self] message in self?.engine?.noteInputSwitch(message) },
            dropOwedRestart: { [weak self] in self?.dropOwedRestart() })
    }

    static let notReadyMessage = "The virtual audio driver is not ready (no app group or driver object)."

    /// G48: a user Stop since the restart was refused. Processing stays off. What is still owed is what that Stop would
    /// have left running: the silent processing-off session (so the output is muted before it returns to the DAC), or
    /// with silence off nothing, and macOS plays the output directly as after any Stop.
    private func honourUserStop() {
        guard retry != .none, let engine, engine.userStopsForInputSwitch != userStopsAtRefusal else { return }
        userStopsAtRefusal = engine.userStopsForInputSwitch
        guard engine.silencesWhileOffForInputSwitch else { retry = .none; wasRunning = false; return }
        engine.restartSilentForInputSwitch()
        retry = .afterFade
    }

    private func oweRestart(_ kind: Retry) {
        retry = kind
        userStopsAtRefusal = engine?.userStopsForInputSwitch ?? 0
    }

    /// E36 S13: a refused restart for separate drivers is not owed to a later try.
    private func dropOwedRestart() {
        retry = .none
        wasRunning = false
    }

    private func fadeOut() {
        guard let engine else { return }
        honourUserStop()
        if selection.current == nil { engine.forgetSetupLeftStoppedForInputSwitch() }  // engaging the driver
        // A failed engine (a Stop leaves it idle), a setup change's failed start (G56) and a restart still owed while
        // idle count as running: otherwise no tap session would start and the output would return to the DAC unmuted.
        let active = engine.isRunningForInputSwitch || engine.isFailedForInputSwitch
        wasRunning = active || engine.needsTapFallbackForInputSwitch || retry == .afterFade
        retry = .none
        if active { engine.stopForInputSwitch() }
    }

    private func apply(_ path: AudioInputPath) {
        honourUserStop()
        failure = nil
        switch path {
        case .processTap: selection.set(nil)
        case .virtualDriver:
            guard var built = request() else {
                selection.set(nil)
                failure = Self.notReadyMessage
                if wasRunning { oweRestart(.afterFade) }
                return
            }
            built.didOpen = { [selection] source in selection.opened(source) }
            selection.set(built)
        }
        guard let engine else { return }
        // A retry from the poll starts the engine only if nobody else has since: a user Start (it is running) ends it (G21),
        // and a user Stop ends it or turns it into the silent restart (G48, above).
        switch retry {
        case .none: guard wasRunning else { return }
        case .afterFade: guard !engine.isRunningForInputSwitch else { retry = .none; return }
        case .afterFailedStart:
            guard engine.isFailedForInputSwitch else { retry = .none; return }
        }
        retry = .none
        do { try engine.startForInputSwitch() } catch {
            // No silent fallback: the engine stays stopped and the coordinator waits and retries.
            failure = error.localizedDescription
            // Failed state: only that state means "still wanted". Refused before any state change (no output device yet):
            // the engine is idle and the poll may start it.
            oweRestart(engine.isFailedForInputSwitch ? .afterFailedStart : .afterFade)
        }
    }
}
