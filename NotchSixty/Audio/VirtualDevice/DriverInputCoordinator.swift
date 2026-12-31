import Foundation

// E36 S5: the control-plane switch between the process tap and the virtual driver (design notes 4, 6 and 7).
//
// Allocation: none on a realtime path; everything here runs on the main actor. Synchronisation: main actor only; the
// lease timer lives in `DriverLeaseWriter`. Latency: none added. Rates and channels: not touched (S3). Reset: `release`
// paths restore the system output, then the lease.
//
// Order that matters (other apps play straight to the DAC, at full level, whenever the default output is the DAC and no
// tap session mutes them). Switching to the driver: take the lease, move the default output to the virtual device, and
// only then stop the tap session and start on the ring; a driver that cannot be engaged leaves the tap session running.
// Switching away: start the tap session while the virtual device is still the default, then restore the output, then
// release the lease. A missing, refused or unknown-version driver enters `waitingForInputDevice` while the tap session
// keeps running. Once the path has engaged it never waits: if the virtual device stops being the output or vanishes, or
// the ring session cannot start, or playback later fails (G47), the driver turns off and returns to the tap; it never
// re-engages by itself or takes back a picked output (owner, 27 Dec 2026).
//
// Remembered choice (E36 G58, owner, 28 Dec 2026): stored once the driver path engages; cleared by the user's switch off
// or by the user moving the Mac's output away. Quit, a crash, a vanished driver and the app's own fallbacks keep it, and
// the next launch takes the driver path by the same steps as the switch.
//
// Changed while closed (E36 S10, owner, 28 Dec 2026): a normal Quit records the output it handed back to. The next launch
// finding another real output drops the choice and leaves that output alone, whoever moved it. No record (a crash, a
// force quit, an older build) restores the driver.

/// What the engine side does around a source change. Production closures are `DriverEngineSwitcher`'s (E36 S3b);
/// tests record the order.
struct InputSwitchHooks {
    var fadeOut: () -> Void = {}
    var applySource: (AudioInputPath) -> Void = { _ in }
    var fadeIn: () -> Void = {}
    /// E36 S3b: after `applySource`, a message when the engine could not start on the new source (nil: it did).
    var applyFailure: () -> String? = { nil }
    /// Why the driver source cannot be built, asked before anything is moved or stopped (nil: it can).
    var preflight: () -> String? = { nil }
    /// E36 G47: playback has failed for a reason the tap path may get round: not mid-switch or mid-rebuild, and every
    /// output present and free.
    var playbackFailed: () -> Bool = { false }
    /// A plain message for the main window and menu panel.
    var announce: (String) -> Void = { _ in }
    /// E36 S13: a restart that was refused is not tried again; processing stays stopped.
    var dropOwedRestart: () -> Void = {}
}

/// E36 S13 (note 14): what separate drivers change about giving the driver up. With no `uids` every rule is the full-range
/// one (27 and 28 Dec 2026).
struct SeparateDriverHooks {
    /// Outputs that feed separate drivers, in the engine or stored with the selected Playback System.
    var uids: () -> Set<String> = { [] }
    /// Outputs that carry any crossover; none of them is chosen for the Mac in place of an unsafe one.
    var crossoverUIDs: () -> Set<String> = { [] }
    var outputs: () -> [AudioOutputDevice] = { [] }
    /// Silences the Mac with the holding tap while its output feeds separate drivers.
    var holdMac: () -> Void = {}
}

@MainActor
final class DriverInputCoordinator {
    private(set) var lifecycle = AudioLifecycleStateMachine(initialState: .running)
    private(set) var path: AudioInputPath = .processTap
    private(set) var statusMessage: String?
    static let outputChangedMessage = "The virtual audio driver was turned off because the Mac's sound output changed."
    static let playbackFailedMessage = "The virtual audio driver was turned off because processing failed."
    static let movedWhileClosedMessage =
        "The virtual audio driver was not turned back on because the Mac's sound output changed while Notch Sixty was closed."
    /// This run has chosen the driver path, so a stored previous output is its own and not a crashed run's.
    private var choseDriverPath = false
    /// The engine has not been moved to the driver's ring: its session, if it runs, is still the tap's.
    private var onTapSession = true
    /// The default output has been read as the virtual device since it was taken over.
    private var holdsOutput = false
    /// Reads of another output since a takeover that has never been read back.
    private var unconfirmedReads = 0
    /// Switched away from the driver, but the tap session has not started yet.
    private var tapStartPending = false
    /// The default output when the driver was chosen: a different one while still waiting is the user's (or macOS's) pick.
    private var outputAtChoice: String?
    /// Why the app turned the driver off by itself; kept on show until the user next switches.
    private var turnOffNotice: String?
    /// Why the last attempt to engage was refused.
    private var refusal: String?
    /// The output a crashed run's record was just restored to: the next takeover records it even if macOS does not yet
    /// read it back.
    private var recoveredOutput: String?
    private let choice: any DriverChoiceStoring
    var separateDrivers = SeparateDriverHooks()
    /// E36 S13: the driver was given up and no safe Mac output has been read since.
    private var guardsMac = false
    static let noSafeOutputMessage = "No other connected output is safe for your speakers, so macOS will choose one itself "
        + "and could play full-range audio to a tweeter. Turn the amplifier down or off first."

    private let driver: DriverStatusModel
    private let output: any SystemOutputControlling
    private let store: any PreviousOutputStoring
    private let hooks: InputSwitchHooks
    private let virtualDeviceUID: String
    private let latency: DriverLatencyReporter?
    private let latencySource: () -> DriverLatencyInputs?

    /// `latency` and `latencySource` (E36 S6): the delay macOS is told about while the driver path is on. A source that
    /// returns nil (nothing known yet) writes nothing.
    init(driver: DriverStatusModel, output: any SystemOutputControlling, store: any PreviousOutputStoring,
         hooks: InputSwitchHooks = InputSwitchHooks(), virtualDeviceUID: String = N60_VD_DEVICE_UID,
         latency: DriverLatencyReporter? = nil, latencySource: @escaping () -> DriverLatencyInputs? = { nil },
         choice: any DriverChoiceStoring = SessionDriverChoiceStore()) {
        self.choice = choice
        self.latency = latency
        self.latencySource = latencySource
        self.driver = driver
        self.output = output
        self.store = store
        self.hooks = hooks
        self.virtualDeviceUID = virtualDeviceUID
    }

    /// Polls (one every 2 s) a requested takeover may stay unread before the driver is turned off.
    static let takeoverPollLimit = 5
    private var pollsAwaitingTakeover: Int?

    /// The delay the driver currently holds, in seconds (E36 G74); nil until one has been written.
    private(set) var reportedDelaySeconds: Double?

    var status: DriverStatus { driver.refresh() }
    var remembersDriver: Bool { choice.listensThroughDriver }
    /// macOS has been asked for the virtual device and has not yet read it back (G49).
    var isAwaitingTakeover: Bool { path == .virtualDriver && pollsAwaitingTakeover != nil }

    /// Launch only: takes the remembered driver path by the switch's own steps. Nil when it engaged, or waits for macOS to
    /// report the takeover; otherwise why it could not, for `declineRemembered`.
    func restoreRememberedDriver() -> String? {
        let probed = driver.refresh()
        guard probed.isUsable else { return AudioInputPathPresentation(status: probed).headline + "." }
        refusal = nil
        switchTo(.virtualDriver)
        if path == .virtualDriver, lifecycle.state == .running || isAwaitingTakeover { return nil }
        let reason = refusal ?? turnOffNotice ?? "It could not be engaged."
        // Nothing keeps waiting for the driver: a later poll must not take it in the middle of this run.
        if path == .virtualDriver {
            move(to: .switchingInput)
            releaseDriver()
        }
        return reason
    }

    /// The remembered driver path cannot be used in this run: normal capture, with the reason on show. The choice is kept.
    func declineRemembered(_ reason: String) {
        // A tap session still owed keeps the output where it is: giving it back now would play unmuted.
        guard !tapStartPending else { return }
        let now = separateDrivers.uids().isEmpty ? "Notch Sixty is on the normal capture path."
            : "processing is stopped: separate speaker drivers play only through the driver."
        turnOff("The virtual audio driver is not in use, so \(now) \(reason) Your choice is kept for the next launch.")
    }

    /// Safe Launch leaves the remembered driver alone, so a Mac already on separate drivers is kept silent (note 14).
    func guardAfterSafeLaunch() {
        guard remembersDriver, path == .processTap else { return }
        guardsMac = true
        guardMac()
    }

    /// The switch. Returns the path now in effect (`.virtualDriver` while waiting for the driver: the choice stands).
    @discardableResult
    func switchTo(_ target: AudioInputPath) -> AudioInputPath {
        guard target != path else { return path }
        // A tap session still owed may have been started by the user since the last poll: settle that first.
        if target == .virtualDriver, tapStartPending { retryTapStart() }
        turnOffNotice = nil
        move(to: .switchingInput)
        switch target {
        case .virtualDriver:
            choseDriverPath = true
            // From a tap session still waiting to start, the engine is not on the tap: nothing to wait beside.
            onTapSession = !tapStartPending
            tapStartPending = false
            outputAtChoice = output.defaultOutputUID()
            engageDriver()
        case .processTap:
            choice.listensThroughDriver = false
            guardsMac = true
            releaseDriver()
            guardMac()
        }
        return path
    }

    /// Control-plane poll: turns a lost driver path off, and engages one still waiting beside the running tap session.
    /// On the tap path it only finishes a pending switch back.
    func reconcile() {
        guard path == .virtualDriver else {
            if tapStartPending { retryTapStart() }
            guardMac()
            return
        }
        if turnOffIfLost() { return }
        switch lifecycle.state {
        case .running:
            // G47 (owner, 27 Dec 2026): a later failure falls back to the tap; silence is kept only if that fails too.
            if hooks.playbackFailed() { turnOff(Self.playbackFailedMessage) } else { publishLatency() }
        case .waitingForInputDevice:
            if appIsSwitchingOutput() { return }
            // G49: macOS was asked once. Asking again would take back an output picked meanwhile, so only wait for the
            // readback, and give up after `takeoverPollLimit` polls.
            if let waited = pollsAwaitingTakeover, output.defaultOutputUID() != virtualDeviceUID {
                pollsAwaitingTakeover = waited + 1
                if waited + 1 >= Self.takeoverPollLimit {
                    turnOff("The virtual audio driver was turned off because macOS did not switch the output to it.")
                }
                return
            }
            move(to: .switchingInput)
            engageDriver()
        default: break
        }
    }

    /// The macOS default output changed. Called by the listener so the reaction does not wait for the poll; it reads the
    /// output afresh, so the app's own changes (all made before this is delivered) read as what the app left.
    func defaultOutputChanged() {
        guard path == .virtualDriver else {
            if tapStartPending, outputMovedOffVirtualDevice() { releaseOutput() }
            guardMac()
            return
        }
        if turnOffIfLost() { return }
        // G49: a takeover announced after the call that asked for it.
        if onTapSession, !appIsSwitchingOutput(), lifecycle.state == .waitingForInputDevice,
           output.defaultOutputUID() == virtualDeviceUID {
            move(to: .switchingInput)
            engageDriver()
        }
    }

    /// E36 S10: a takeover or a tap session is still on its way; the output must not be moved under it.
    var isChangingPath: Bool { isAwaitingTakeover || tapStartPending }

    /// E36 S10: the user picked this output in Notch Sixty, so it is the one the Mac gets back from the driver.
    func userPickedOutput(_ uid: String) {
        guard uid != virtualDeviceUID else { return }
        if store.previousOutputUID != nil || output.defaultOutputUID() == virtualDeviceUID { store.previousOutputUID = uid }
    }

    /// E36 S10: true while the Dashboard's switch is moving the output; a waiting takeover is put off meanwhile.
    var appIsSwitchingOutput: () -> Bool = { false }
    private var appMovingTo: String?

    /// E36 S10: the app is moving the Mac's output itself. While still waiting for the driver beside the tap session,
    /// that is not the user picking another output.
    func appWillMoveOutput(to uid: String) { appMovingTo = uid }

    /// The move ended; `uid` is nil when macOS did not make it.
    func appMovedOutput(to uid: String?) {
        appMovingTo = nil
        if let uid, path == .virtualDriver, onTapSession { outputAtChoice = uid }
    }

    /// Writes the current total delay to the driver when it changed. Control plane only; called by the poll and on engage.
    func publishLatency() {
        guard path == .virtualDriver, let latency, let plugIn = driver.plugIn, let inputs = latencySource() else { return }
        latency.report(plugIn: plugIn, inputs: inputs)
        if latency.lastWritten == inputs.totalFrames, inputs.sampleRate > 0 {
            reportedDelaySeconds = Double(inputs.totalFrames) / inputs.sampleRate
        }
    }

    /// Normal Quit: restore the output first, then release the lease at once.
    func shutdownForTermination() {
        // A notification still queued must not start a tap session during Quit.
        path = .processTap
        tapStartPending = false
        // Note 14: a Mac kept silent on separate drivers goes to a safe output before the hold is released.
        let separate = separateDrivers.uids()
        var movedTo: String?
        if guardsMac, let current = output.defaultOutputUID(), separate.contains(current),
           let safe = safeOutput(avoiding: separate), output.setDefaultOutput(uid: safe) {
            movedTo = safe
            waitForQuitMove(to: safe)
        }
        guardsMac = false
        // Read before the restore: macOS may announce the new output later (G49).
        let current = output.defaultOutputUID()
        // Our own move is recorded as asked: macOS may still read back the old output.
        let handedBack = movedTo ?? (current == nil || current == virtualDeviceUID ? restoreTarget() : current)
        releaseOutput()
        choice.handedBackOutputUID = choice.listensThroughDriver
            ? handedBack.flatMap { $0 != virtualDeviceUID && output.isDevicePresent(uid: $0) ? $0 : nil } : nil
    }

    /// The holding tap closes right after this, so wait, within a bound, until macOS reads the new output back and apps
    /// have had `MacOutputHold.Timing.appsFollow` to re-route. Blocking is right here: the app is quitting.
    private func waitForQuitMove(to uid: String) {
        let timing = MacOutputHold.Timing()
        let deadline = ContinuousClock.now + .seconds(1)
        while output.defaultOutputUID() != uid, ContinuousClock.now < deadline { Thread.sleep(forTimeInterval: 0.005) }
        Thread.sleep(forTimeInterval: timing.appsFollow / .seconds(1))
    }

    /// First launch after a crash: gives the output back if the crashed run left the virtual device as the default. Runs
    /// again on every `prepareForUse`, so it does nothing once this run has chosen the driver path.
    func recoverAfterCrash() {
        forgetChoiceIfOutputMovedWhileClosed()
        guard !choseDriverPath, let previous = store.previousOutputUID else { return }
        let current = output.defaultOutputUID()
        if current == nil || current == virtualDeviceUID, previous != virtualDeviceUID { recoveredOutput = previous }
        restoreOutput()
    }

    // MARK: Steps

    /// The record is read once and cleared, so it only ever spans one normal Quit and the launch after it.
    private func forgetChoiceIfOutputMovedWhileClosed() {
        guard let handedBack = choice.handedBackOutputUID else { return }
        choice.handedBackOutputUID = nil
        guard choice.listensThroughDriver, outputMovedOffVirtualDevice(), output.defaultOutputUID() != handedBack else { return }
        choice.listensThroughDriver = false
        statusMessage = Self.movedWhileClosedMessage
        hooks.announce(Self.movedWhileClosedMessage)
    }

    private func engageDriver() {
        pollsAwaitingTakeover = nil
        path = .virtualDriver
        let leased = driver.acquireLease()
        guard leased.isUsable, case .inUse = leased else {
            cannotEngage(AudioInputPathPresentation(status: leased).headline + ".", waiting: " Waiting for the driver.")
            return
        }
        if onTapSession, let failure = hooks.preflight() {
            driver.releaseLease()
            cannotEngage(failure)
            return
        }
        let current = output.defaultOutputUID()
        // A recovery's restore may still be on its way: ask for the virtual device again so it lands last.
        if current != virtualDeviceUID || recoveredOutput != nil {
            let recorded = store.previousOutputUID == nil
            if recorded { store.previousOutputUID = current == nil || current == virtualDeviceUID ? recoveredOutput ?? current : current }
            guard output.setDefaultOutput(uid: virtualDeviceUID) else {
                if recorded { store.previousOutputUID = nil }
                driver.releaseLease()
                cannotEngage("macOS would not make the virtual device the output. Check again.")
                return
            }
        }
        recoveredOutput = nil
        guardsMac = false
        holdsOutput = false
        unconfirmedReads = 0
        confirmOutput()
        // G49: the tap session is all that mutes the DAC, so it stays until the virtual device is read back as the
        // output. macOS may announce that later: the listener (or the poll) comes back here, with the lease kept.
        if onTapSession, !holdsOutput {
            pollsAwaitingTakeover = 0
            enterWaiting(message: "Waiting for macOS to switch the output to the virtual device. " + untilThen)
            return
        }
        if onTapSession {
            hooks.fadeOut()
            onTapSession = false
        }
        hooks.applySource(.virtualDriver)
        if let failure = hooks.applyFailure() {
            turnOff("The virtual audio driver was turned off because it could not start: \(failure).")
            return
        }
        hooks.fadeIn()
        publishLatency()
        statusMessage = nil
        choice.listensThroughDriver = true
        move(to: .running)
    }

    private func releaseDriver() {
        pollsAwaitingTakeover = nil
        path = .processTap
        holdsOutput = false
        outputAtChoice = nil
        if !onTapSession {
            hooks.fadeOut()
            onTapSession = true
            startTapSession()
        } else {
            completeRelease()
        }
    }

    /// The tap session starts while the virtual device is still the default. Only once it runs (or is not wanted) do
    /// other apps go back to the real output; until then they stay on the virtual device, silent.
    private func startTapSession() {
        hooks.applySource(.processTap)
        if let failure = hooks.applyFailure() {
            // E36 S13: separate drivers never go on to play on capture, so nothing is owed and the output goes back.
            if !separateDrivers.uids().isEmpty {
                hooks.dropOwedRestart()
                turnOffNotice = [turnOffNotice, "Processing is stopped. \(failure)"].compactMap { $0 }.joined(separator: " ")
                completeRelease()
                return
            }
            tapStartPending = true
            var message = [turnOffNotice, "Processing could not start on the default capture path: \(failure)."]
                .compactMap { $0 }.joined(separator: " ")
            if outputMovedOffVirtualDevice() {
                releaseOutput()
            } else {
                message += " Your Mac's sound stays on the Notch Sixty device, silent, until processing starts, you pick another output or you quit."
            }
            enterWaiting(message: message)
            return
        }
        hooks.fadeIn()
        completeRelease()
    }

    private func retryTapStart() {
        if outputMovedOffVirtualDevice() { releaseOutput() }
        move(to: .switchingInput)
        startTapSession()
    }

    private func completeRelease() {
        tapStartPending = false
        releaseOutput()
        statusMessage = turnOffNotice
        move(to: .running)
    }

    /// Restores the output (when the virtual device still is the default), then releases the lease.
    private func releaseOutput() {
        restoreOutput()
        driver.releaseLease()
        latency?.reset()
        reportedDelaySeconds = nil
    }

    private func confirmOutput() {
        if output.defaultOutputUID() == virtualDeviceUID { holdsOutput = true }
    }

    /// False for an output that cannot be read.
    private func outputMovedOffVirtualDevice() -> Bool {
        guard let current = output.defaultOutputUID() else { return false }
        return current != virtualDeviceUID
    }

    /// Turns the path off if it is lost. Engaged: the virtual device is no longer the output (moved, unlisted, driver
    /// gone); a takeover never read back, with no tap session to keep, gets one more look, then counts as moved. Still
    /// waiting beside the tap: another output was picked, which a later engage must not override. An output that cannot
    /// be read is not by itself a change.
    private func turnOffIfLost() -> Bool {
        if onTapSession {
            guard outputMovedOffVirtualDevice(), let current = output.defaultOutputUID() else { return false }
            guard let chosen = outputAtChoice else { outputAtChoice = current; return false }
            guard current != chosen, current != appMovingTo else { return false }
            // The user picked another output; an unplugged one moves the default by itself and keeps the choice.
            if output.isDevicePresent(uid: chosen) { choice.listensThroughDriver = false }
        } else {
            confirmOutput()
            let moved = outputMovedOffVirtualDevice()
            if moved, !holdsOutput { unconfirmedReads += 1 }
            guard (moved && (holdsOutput || unconfirmedReads > 1)) || !driver.refresh().isUsable
                    || !output.isDevicePresent(uid: virtualDeviceUID) else { return false }
            // Moved while the driver is still there is the user's pick; a driver that vanished takes the output with it.
            if moved, holdsOutput, driver.refresh().isUsable, output.isDevicePresent(uid: virtualDeviceUID) {
                choice.listensThroughDriver = false
            }
        }
        turnOff(Self.outputChangedMessage)
        return true
    }

    /// Back to the tap by the app's own decision. An output already moved elsewhere is left alone.
    private func turnOff(_ reason: String) {
        if outputMovedOffVirtualDevice() { store.previousOutputUID = nil }
        turnOffNotice = reason
        guardsMac = true
        guardMac()  // G79: before the fade and the restart, which take longer
        move(to: .switchingInput)
        releaseDriver()
        guardMac()
        hooks.announce(statusMessage ?? reason)
    }

    /// E36 S13 (note 14): while the Mac plays to an output that feeds separate drivers it is kept silent.
    private func guardMac() {
        guard guardsMac else { return }
        let separate = separateDrivers.uids()
        guard !separate.isEmpty else { guardsMac = false; return }
        guard let current = output.defaultOutputUID(), current != virtualDeviceUID else { return }
        if separate.contains(current) { separateDrivers.holdMac() } else { guardsMac = false }
    }

    /// E36 S13: why Quit, or turning the driver off, would leave the Mac's output to macOS or on separate drivers. Nil
    /// when a safe output is there.
    var noSafeOutputWarning: String? {
        let separate = separateDrivers.uids()
        guard !separate.isEmpty else { return nil }
        let current = output.defaultOutputUID()
        if let current, current != virtualDeviceUID {
            return guardsMac && separate.contains(current) && safeOutput(avoiding: separate) == nil
                ? Self.noSafeOutputMessage : nil
        }
        return path == .virtualDriver && safeOutput(avoiding: separate) == nil ? Self.noSafeOutputMessage : nil
    }

    /// The previous output if it is safe, the built-in speakers, then any other connected output with no crossover.
    private func safeOutput(avoiding separate: Set<String>) -> String? {
        let usable = { (uid: String) in uid != self.virtualDeviceUID && self.output.isDevicePresent(uid: uid) }
        if let previous = store.previousOutputUID, !separate.contains(previous), usable(previous) { return previous }
        let crossover = separate.union(separateDrivers.crossoverUIDs())
        let others = separateDrivers.outputs().filter { !crossover.contains($0.uid) && usable($0.uid) }
        return (others.first { $0.transport == .builtIn } ?? others.first)?.uid
    }

    /// The output the Mac gets back from the driver: the previous one, or with separate drivers only a safe one.
    private func restoreTarget() -> String? {
        let separate = separateDrivers.uids()
        return separate.isEmpty ? store.previousOutputUID : safeOutput(avoiding: separate)
    }

    private var untilThen: String {
        separateDrivers.uids().isEmpty ? "Until then audio keeps using the default capture path."
            : "Until then processing stays stopped: separate speaker drivers play only through the driver."
    }

    /// Beside a running tap session the path waits; with the engine already off the tap it turns off instead.
    private func cannotEngage(_ reason: String, waiting: String = "") {
        refusal = reason
        guard onTapSession else {
            turnOff("The virtual audio driver was turned off. \(reason)")
            return
        }
        // A takeover that landed meanwhile is undone first; the running tap session mutes the DAC (G49).
        restoreOutput()
        driver.releaseLease()
        enterWaiting(message: "\(reason)\(waiting) " + untilThen)
        guardsMac = true
        guardMac()
    }

    private func restoreOutput() {
        // Separate drivers: also with no record, and never back to their DAC.
        guard store.previousOutputUID != nil || !separateDrivers.uids().isEmpty else { return }
        let current = output.defaultOutputUID()
        if current == nil || current == virtualDeviceUID, let target = restoreTarget() {
            // A previous output that is gone stays unrestored: macOS already chose a real output.
            _ = output.setDefaultOutput(uid: target)
        }
        store.previousOutputUID = nil
    }

    private func enterWaiting(message: String) {
        statusMessage = message
        move(to: .waitingForInputDevice)
    }

    private func move(to state: AudioLifecycleState) {
        if lifecycle.state == state { return }
        try? lifecycle.transition(to: state)
    }
}
