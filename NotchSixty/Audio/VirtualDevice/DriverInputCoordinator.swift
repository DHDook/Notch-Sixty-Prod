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
// release the lease. A missing, refused or unknown-version driver enters `waitingForInputDevice`. If the user or macOS
// moves the default output off the virtual device, the driver path turns off and leaves the picked output alone (owner,
// 27 Dec 2026).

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
    /// A plain message for the main window and menu panel.
    var announce: (String) -> Void = { _ in }
}

@MainActor
final class DriverInputCoordinator {
    private(set) var lifecycle = AudioLifecycleStateMachine(initialState: .running)
    private(set) var path: AudioInputPath = .processTap
    private(set) var statusMessage: String?
    static let outputChangedMessage = "The virtual audio driver was turned off because the Mac's sound output changed."
    private static let vanishedMessage = "The virtual audio device disappeared. Waiting for it to return."
    /// This run has chosen the driver path, so a stored previous output is its own and not a crashed run's.
    private var choseDriverPath = false
    /// The engine has not been moved to the driver's ring: its session, if it runs, is still the tap's.
    private var onTapSession = true
    /// The default output has been read as the virtual device since it was taken over.
    private var holdsOutput = false
    /// Switched away from the driver, but the tap session has not started yet.
    private var tapStartPending = false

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
         latency: DriverLatencyReporter? = nil, latencySource: @escaping () -> DriverLatencyInputs? = { nil }) {
        self.latency = latency
        self.latencySource = latencySource
        self.driver = driver
        self.output = output
        self.store = store
        self.hooks = hooks
        self.virtualDeviceUID = virtualDeviceUID
    }

    var status: DriverStatus { driver.refresh() }

    /// The switch. Returns the path now in effect (`.virtualDriver` while waiting for the driver: the choice stands).
    @discardableResult
    func switchTo(_ target: AudioInputPath) -> AudioInputPath {
        guard target != path else { return path }
        move(to: .switchingInput)
        switch target {
        case .virtualDriver:
            choseDriverPath = true
            // From a tap session still waiting to start, the engine never left: no fade, so its retry survives.
            onTapSession = !tapStartPending
            tapStartPending = false
            engageDriver()
        case .processTap: releaseDriver()
        }
        return path
    }

    /// Control-plane poll: a driver that vanished or went stale puts the path in `waitingForInputDevice`; one that comes
    /// back is re-engaged; an output moved away turns the path off. On the tap path it only finishes a pending switch back.
    func reconcile() {
        guard path == .virtualDriver else {
            if tapStartPending { retryTapStart() }
            return
        }
        confirmOutput()
        if turnOffIfOutputMovedAway() { return }
        switch lifecycle.state {
        case .running:
            if !driver.refresh().isUsable {
                holdsOutput = false
                enterWaiting(for: driver.status)
            } else if holdsOutput, !output.isDevicePresent(uid: virtualDeviceUID) {
                holdsOutput = false
                enterWaiting(message: Self.vanishedMessage)
            } else {
                publishLatency()
            }
        case .waitingForInputDevice:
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
            return
        }
        confirmOutput()
        _ = turnOffIfOutputMovedAway()
    }

    /// Writes the current total delay to the driver when it changed. Control plane only; called by the poll and on engage.
    func publishLatency() {
        guard path == .virtualDriver, let latency, let plugIn = driver.plugIn, let inputs = latencySource() else { return }
        latency.report(plugIn: plugIn, inputs: inputs)
    }

    /// Normal Quit: restore the output first, then release the lease at once.
    func shutdownForTermination() {
        releaseOutput()
    }

    /// First launch after a crash: gives the output back if the crashed run left the virtual device as the default. Runs
    /// again on every `prepareForUse`, so it does nothing once this run has chosen the driver path.
    func recoverAfterCrash() {
        guard !choseDriverPath, store.previousOutputUID != nil else { return }
        restoreOutput()
    }

    // MARK: Steps

    private func engageDriver() {
        path = .virtualDriver
        let leased = driver.acquireLease()
        guard leased.isUsable, case .inUse = leased else { enterWaiting(for: leased); return }
        if onTapSession, let failure = hooks.preflight() {
            driver.releaseLease()
            enterWaiting(message: "\(failure) Audio keeps using the default capture path.")
            return
        }
        let current = output.defaultOutputUID()
        if current != virtualDeviceUID {
            let recorded = store.previousOutputUID == nil
            if recorded { store.previousOutputUID = current }
            guard output.setDefaultOutput(uid: virtualDeviceUID) else {
                if recorded { store.previousOutputUID = nil }
                driver.releaseLease()
                enterWaiting(message: "macOS would not make the virtual device the output. Check again.")
                return
            }
        }
        holdsOutput = false
        confirmOutput()
        if onTapSession {
            hooks.fadeOut()
            onTapSession = false
        }
        hooks.applySource(.virtualDriver)
        if let failure = hooks.applyFailure() {
            // No silent fallback to the tap: wait, and `reconcile` retries.
            enterWaiting(message: "The virtual audio driver could not start: \(failure). Waiting; audio does not fall back to the default capture path.")
            return
        }
        hooks.fadeIn()
        publishLatency()
        statusMessage = nil
        move(to: .running)
    }

    private func releaseDriver() {
        path = .processTap
        holdsOutput = false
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
            tapStartPending = true
            var message = "Processing could not start on the default capture path: \(failure)."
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
        statusMessage = nil
        move(to: .running)
    }

    /// Restores the output (when the virtual device still is the default), then releases the lease.
    private func releaseOutput() {
        restoreOutput()
        driver.releaseLease()
        latency?.reset()
    }

    private func confirmOutput() {
        if output.defaultOutputUID() == virtualDeviceUID { holdsOutput = true }
    }

    /// False for an output that cannot be read.
    private func outputMovedOffVirtualDevice() -> Bool {
        guard let current = output.defaultOutputUID() else { return false }
        return current != virtualDeviceUID
    }

    /// The user or macOS picked another output: turn the driver off and leave that output alone. A virtual device that
    /// vanished (driver gone, or not listed) is not that: macOS moved the output by itself and the path waits. The vanish
    /// is remembered, so a device listed again before the next poll is not then read as the user's change.
    /// True when the move was dealt with, either way.
    private func turnOffIfOutputMovedAway() -> Bool {
        guard holdsOutput, outputMovedOffVirtualDevice() else { return false }
        guard driver.refresh().isUsable, output.isDevicePresent(uid: virtualDeviceUID) else {
            holdsOutput = false
            if driver.status.isUsable {
                enterWaiting(message: Self.vanishedMessage)
            } else {
                enterWaiting(for: driver.status)
            }
            return true
        }
        store.previousOutputUID = nil
        move(to: .switchingInput)
        releaseDriver()
        statusMessage = [Self.outputChangedMessage, statusMessage].compactMap { $0 }.joined(separator: " ")
        hooks.announce(statusMessage ?? Self.outputChangedMessage)
        return true
    }

    private func restoreOutput() {
        guard let previous = store.previousOutputUID else { return }
        let current = output.defaultOutputUID()
        if current == nil || current == virtualDeviceUID {
            // A previous output that is gone stays unrestored: macOS already chose a real output.
            _ = output.setDefaultOutput(uid: previous)
        }
        store.previousOutputUID = nil
    }

    private func enterWaiting(for status: DriverStatus) {
        let tail = onTapSession
            ? "audio keeps using the default capture path until it is ready."
            : "audio does not fall back to the default capture path."
        enterWaiting(message: AudioInputPathPresentation(status: status).headline + ". Waiting for the driver; " + tail)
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
