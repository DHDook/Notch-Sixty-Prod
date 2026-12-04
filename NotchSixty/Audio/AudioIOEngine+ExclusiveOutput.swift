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
        do {
            try watchExclusiveAccess(of: output)
        } catch {
            // Without the listener the release is never seen: fail with the reason instead of waiting forever.
            forceFailedState(error)
            return true
        }
        // The owner may have let go between the read and the listener install.
        if exclusiveHolder(of: output) == nil {
            resumeAfterExclusiveHold()
            return true
        }
        var protection: ExclusiveOutputAccess.Protection?
        if exclusiveHoldProtectsSelectedOutput {
            // G73 (owner, option B): mute the crossover-fed device while held. The volume monitor stops first so the
            // engine's own mute is not mirrored into the user's master volume (the rebuild reinstalls it).
            masterVolumeController.stopMonitoring()
            let (outcome, restore) = ExclusiveOutputAccess.protect(
                deviceID: output.deviceID, uid: output.uid, controller: masterVolumeController)
            protection = outcome
            // A restore still pending from an earlier hold on this device (refused, unplugged, or stopped while held)
            // keeps the original state, so the engine's own earlier mute is never mistaken for the user's.
            if let pending = recovery.exclusiveHoldRestores[output.uid] {
                recovery.setExclusiveHoldRestore(pending.merged(with: restore), for: output.uid)
                if outcome == .alreadyMuted, pending.unmute { protection = .muted }
                if outcome == .refused, pending.volume != nil,
                   let level = (try? masterVolumeController.inspect(deviceID: output.deviceID))?.level,
                   level <= ExclusiveOutputAccess.silentLevel {
                    protection = .volumeLowered
                }
            } else if let restore {
                recovery.setExclusiveHoldRestore(restore, for: output.uid)
            }
        }
        setLastError(ExclusiveOutputAccess.message(
            holderName: holder?.name, outputName: output.name, protection: protection))
        return true
    }

    /// True while held on a selected output that feeds drivers through the routing crossover (E9): the engine keeps
    /// its protective mute, and the app's volume and mute controls do not write the device.
    var exclusiveHoldProtectsSelectedOutput: Bool {
        guard lifecycle.state == .outputHeldByAnotherApp, let uid = selectedOutputDevice?.uid else { return false }
        return speakerRoutingConfiguration.map { ActiveSpeakerFailsafe.crossoverDeviceUIDs($0).contains(uid) } ?? false
    }

    /// Puts back the device mute or volume each hold set, per device UID. A record stays pending (and this returns
    /// false) while the device is absent, still held by another app (owner: restore on release, so Stop and Quit
    /// while held leave it muted), or Core Audio refuses; a later rebuild, device-list change or hold retries it.
    @discardableResult
    func restoreExclusiveHoldProtection() -> Bool {
        var allRestored = true
        for (uid, record) in recovery.exclusiveHoldRestores.sorted(by: { $0.key < $1.key }) {
            guard let device = outputDevices.first(where: { $0.uid == uid }),
                  exclusiveHolder(of: device) == nil,
                  ExclusiveOutputAccess.restore(record, deviceID: device.deviceID, controller: masterVolumeController)
            else {
                allRestored = false
                continue
            }
            recovery.setExclusiveHoldRestore(nil, for: uid)
        }
        return allRestored
    }

    /// `setLifecycle` calls this on every exit from the held state (release, Stop, Quit, unplug, failure).
    func exclusiveHoldEnded(next: AudioLifecycleState) {
        let restored = restoreExclusiveHoldProtection()
        // A rebuild reinstalls the volume monitor; Stop and Failed do not, so follow outside changes again here.
        if next != .recoveringOutput { try? syncMasterVolumeMonitorToSelectedOutput() }
        // A failure keeps its own reason; the pending restore is retried and reported on the next rebuild.
        if next != .failed, let message = pendingRestoreMessage(restored: restored) { setLastError(message) }
    }

    /// The message after a successful build: nil normally, or why a pending restore still has not happened.
    func exclusiveRestoreMessageAfterRebuild() -> String? {
        pendingRestoreMessage(restored: restoreExclusiveHoldProtection())
    }

    /// Quit: a last try at pending restores (a holder that let go while the engine was idle has no listener), then the
    /// volume monitor stops. Records still pending (held, refused, absent) are lost with the session (G79).
    func stopMasterVolumeForTermination() {
        restoreExclusiveHoldProtection()
        masterVolumeController.stopMonitoring()
    }

    /// A device-list change: retry pending restores (a replugged device, a holder gone after Stop) unless a hold is
    /// active. Silent: it never replaces a recovery or failure reason; Stop and the next rebuild report.
    func retryPendingExclusiveRestore() {
        guard lifecycle.state != .outputHeldByAnotherApp, !recovery.exclusiveHoldRestores.isEmpty else { return }
        restoreExclusiveHoldProtection()
    }

    /// Why a present device is still muted: another app still holds it, or Core Audio refused the unmute. An absent
    /// device waits for its replug without a message.
    private func pendingRestoreMessage(restored: Bool) -> String? {
        guard !restored else { return nil }
        for uid in recovery.exclusiveHoldRestores.keys.sorted() {
            guard let device = outputDevices.first(where: { $0.uid == uid }) else { continue }
            if let holder = exclusiveHolder(of: device) {
                return ExclusiveOutputAccess.stillHeldMessage(holderName: holder.name, outputName: device.name)
            }
            return ExclusiveOutputAccess.restoreFailedMessage(outputName: device.name)
        }
        return nil
    }

    /// The device is free again: rebuild through the recovery loop, which waits for the same UID and backs off.
    func resumeAfterExclusiveHold() {
        guard lifecycle.state == .outputHeldByAnotherApp else { return }
        eventMonitor.removeSelectedOutputSampleRateMonitor()
        let generation = recovery.beginRecoveryGeneration()
        setLastError(nil)
        try? setLifecycle(.recoveringOutput)  // restores the device; says so if Core Audio refused
        scheduleRecoveryAttempt(generation: generation, delay: 0)
    }

    private func watchExclusiveAccess(of output: AudioOutputDevice) throws {
        try eventMonitor.monitorExclusiveAccess(of: output.deviceID) { [weak self] in
            self?.handleSelectedOutputExclusiveAccessChanged()
        }
    }
}
