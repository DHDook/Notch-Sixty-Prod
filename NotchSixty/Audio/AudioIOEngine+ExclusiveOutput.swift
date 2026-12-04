import CoreAudio
import Foundation

// E23 S8: the selected output taken in exclusive (hog) mode by another app. See `ExclusiveOutputAccess` for the finding.
// Main thread only; the transport is torn down before waiting, so nothing here touches a running audio callback.
extension AudioIOEngine {
    /// Installs the selected-output listeners: the nominal rate, then the exclusive-access watch (in that order, because
    /// `monitorSampleRate` clears both first).
    func monitorSelectedOutput(_ output: AudioOutputDevice) throws {
        try eventMonitor.monitorSampleRate(of: output.deviceID)
        try watchExclusiveAccess(of: output)
    }

    /// The other app holding `output` exclusively, or nil when the device is free or held by this process.
    func exclusiveHolder(of output: AudioOutputDevice) -> ExclusiveOutputHolder? {
        guard let pid = ExclusiveOutputAccess.otherHolderPID(
            hogOwner: eventMonitor.exclusiveAccessOwner(of: output.deviceID), ownPID: getpid()) else { return nil }
        return ExclusiveOutputHolder(pid: pid, name: ExclusiveOutputAccess.appName(pid: pid))
    }

    /// Listener callback: the selected output's exclusive owner changed.
    func handleSelectedOutputExclusiveAccessChanged() {
        guard let output = selectedOutputDevice else { return }
        let holder = exclusiveHolder(of: output)
        switch ExclusiveOutputAccess.action(state: lifecycle.state, heldByOther: holder != nil) {
        case .hold: _ = enterExclusiveHold(output: output, holder: holder)
        case .resume: resumeAfterExclusiveHold()
        case .none: break
        }
    }

    /// Before a build: true (and the engine now waits) when another app holds `output`. Start, reconfiguration and
    /// recovery call it so a build never races the other app for the device.
    func holdIfOutputHeldByAnotherApp(_ output: AudioOutputDevice) -> Bool {
        guard let holder = exclusiveHolder(of: output) else { return false }
        return enterExclusiveHold(output: output, holder: holder)
    }

    /// After a failed build: true (and the engine now waits) when Core Audio refused the device and another process
    /// holds the selected output. A refusal while the owner reads free or unreadable (another device of the build is
    /// held, or the property is missing) is an ordinary build failure with counted backoff: only a watched owner can
    /// end the hold, so the hold is never entered without one.
    func holdIfExclusiveAccessRefused(_ error: Error, output: AudioOutputDevice) -> Bool {
        guard ExclusiveOutputAccess.isExclusiveAccessRefusal(error) else { return false }
        return holdIfOutputHeldByAnotherApp(output)
    }

    /// Tears the transport down and waits in `outputHeldByAnotherApp`. Rate changes are ignored while held; the rebuild
    /// after release reads the device's current rate.
    /// Returns false (and changes nothing) when the current state cannot enter the hold.
    @discardableResult
    func enterExclusiveHold(output: AudioOutputDevice, holder: ExclusiveOutputHolder?) -> Bool {
        guard AudioLifecycleStateMachine.canTransition(from: lifecycle.state, to: .outputHeldByAnotherApp) else {
            return false
        }
        recovery.cancelAllPending()
        eventMonitor.removeSelectedOutputSampleRateMonitor()
        try? setLifecycle(.outputHeldByAnotherApp)
        tearDownTransport(fadeOut: false, cause: .outputLost)
        let protected = speakerRoutingConfiguration.map {
            ActiveSpeakerFailsafe.crossoverDeviceUIDs($0).contains(output.uid)
        } ?? false
        setLastError(ExclusiveOutputAccess.message(
            holderName: holder?.name, outputName: output.name, protectedOutput: protected))
        do {
            try watchExclusiveAccess(of: output)
        } catch {
            // Without the listener the release is never seen: fail with the reason instead of waiting forever.
            forceFailedState(error)
            return true
        }
        // The owner may have let go between the read and the listener install.
        if exclusiveHolder(of: output) == nil { resumeAfterExclusiveHold() }
        return true
    }

    /// The device is free again: rebuild through the recovery loop, which waits for the same UID and backs off.
    func resumeAfterExclusiveHold() {
        guard lifecycle.state == .outputHeldByAnotherApp else { return }
        eventMonitor.removeSelectedOutputSampleRateMonitor()
        let generation = recovery.beginRecoveryGeneration()
        try? setLifecycle(.recoveringOutput)
        setLastError(nil)
        scheduleRecoveryAttempt(generation: generation, delay: 0)
    }

    private func watchExclusiveAccess(of output: AudioOutputDevice) throws {
        try eventMonitor.monitorExclusiveAccess(of: output.deviceID) { [weak self] in
            self?.handleSelectedOutputExclusiveAccessChanged()
        }
    }
}
