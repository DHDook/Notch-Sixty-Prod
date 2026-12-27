import CoreAudio
import Foundation

// E23 S8: the selected output taken in exclusive (hog) mode by another app. See `ExclusiveOutputAccess` for the finding.
// Main thread only; the transport is torn down before waiting, so nothing here touches a running audio callback.
extension AudioIOEngine {
    /// Installs the selected-output listeners: the nominal rate, then the exclusive-access watch (in that order, because
    /// `monitorSampleRate` clears both first).
    func monitorSelectedOutput(_ output: AudioOutputDevice) throws {
        try eventMonitor.monitorSampleRate(of: output.deviceID)
        try monitorOutputGroupMembers()  // E39 S5: after the leader, which clears every watch first
        try watchExclusiveAccess(of: output)
        // One hop later, so the caller has reached `.running` (the only state a rate change is acted on in).
        DispatchQueue.main.async { [weak self] in self?.reconfigureIfRateMovedDuringBuild() }
    }

    /// E40 S3: records what `buildTransport` is about to build at, for the leader and every other member of a group.
    func noteBuiltRates(leader: AudioOutputDevice) {
        let members = activeOutputGroup.map { group in outputDevices.filter { group.deviceUIDs.contains($0.uid) } } ?? []
        recovery.noteBuiltRates(Dictionary(
            (members.map(\.deviceID) + [leader.deviceID]).map { ($0, leader.nominalSampleRate) }, uniquingKeysWith: { $1 }))
    }

    /// E40 S3: the rate listeners are off from the teardown to the end of a rebuild. A device whose rate moved in that time
    /// sends nothing more, so its rate is read once the listeners are back; a difference is handled as the missed change.
    /// A change early enough to make the build itself fail is retried by `performSampleRateReconfiguration` (E40 G8).
    private func reconfigureIfRateMovedDuringBuild() {
        guard lifecycle.state == .running, builtRateHasMoved() else { return }
        scheduleSampleRateReconfiguration()
    }

    /// True when a device of the latest build is now at another rate than that build used. An unreadable rate does not count.
    func builtRateHasMoved() -> Bool {
        recovery.builtRates.contains { deviceID, built in
            guard let now = eventMonitor.nominalSampleRate(of: deviceID), now > 0 else { return false }
            return abs(now - built) > 0.5
        }
    }

    /// The other app holding `output` exclusively, or nil when the device is free, held by this process, or held by a
    /// process that has exited (G76).
    func exclusiveHolder(of output: AudioOutputDevice) -> ExclusiveOutputHolder? {
        guard let pid = ExclusiveOutputAccess.otherHolderPID(
            hogOwner: eventMonitor.exclusiveAccessOwner(of: output.deviceID), ownPID: getpid()) else { return nil }
        return ExclusiveOutputHolder(pid: pid, name: ExclusiveOutputAccess.appName(pid: pid))
    }

    /// Listener callback: the watched device's exclusive owner changed. Idle after Stop with a restore pending (G88),
    /// it puts the device back as soon as the other app lets go.
    func handleSelectedOutputExclusiveAccessChanged() {
        if lifecycle.state == .idle {
            retryPendingExclusiveRestore()
            return
        }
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
        let held = enterExclusiveHold(output: output, holder: holder)
        if held { volumeSafety.switchToUndo = nil }  // E30 S5: the start waits, it was not refused
        return held
    }

    /// After a failed build: true (and the engine now waits) when Core Audio refused the device and another process
    /// holds the selected output. A refusal while the owner reads free or unreadable (another device of the build is
    /// held, or the property is missing) is an ordinary build failure with counted backoff: only a watched owner can
    /// end the hold, so the hold is never entered without one.
    func holdIfExclusiveAccessRefused(_ error: Error, output: AudioOutputDevice) -> Bool {
        guard ExclusiveOutputAccess.isExclusiveAccessRefusal(error) else { return false }
        return holdIfOutputHeldByAnotherApp(output)
    }

    /// G74: the message for a '!hog' refusal from a device of the build other than the selected output (a fold or
    /// spatial program source, or a routed output on another device), naming its holder. Nil for any other failure.
    func exclusiveSourceRefusalMessage(_ error: Error, output: AudioOutputDevice) -> String? {
        guard ExclusiveOutputAccess.isExclusiveAccessRefusal(error) else { return nil }
        var uids = Set<String>()
        if let plan = programFoldPlan, !plan.foldDown.usesDriverSource { uids.insert(plan.sourceUID) }
        if let headphone = headphoneDeviceProfileConfiguration, headphone.enabled,
           headphone.spatialMode == .virtualSpeakers, let source = headphone.programSourceDeviceUID {
            uids.insert(source)
        }
        if let routing = speakerRoutingConfiguration, routing.enabled {
            uids.formUnion(routing.outputEndpoints.map(\.deviceUID))
        }
        if let routing = multiOutputRoutingConfiguration, routing.enabled { uids.formUnion(routing.requiredDeviceUIDs) }
        uids.remove(output.uid)
        for uid in uids.sorted() {
            guard let device = outputDevices.first(where: { $0.uid == uid }),
                  let holder = exclusiveHolder(of: device) else { continue }
            return ExclusiveOutputAccess.sourceHeldMessage(
                holderName: holder.name, deviceName: device.name, outputName: output.name)
        }
        return nil
    }

    /// G92: a start-up state refused by Core Audio settles in idle, through `stopping` only where that step is allowed
    /// (`requestingPermission` goes straight to idle).
    func settleIdleAfterStartRefusal() {
        guard lifecycle.state != .running, lifecycle.state != .idle else { return }
        if AudioLifecycleStateMachine.canTransition(from: lifecycle.state, to: .stopping) { try? setLifecycle(.stopping) }
        try? setLifecycle(.idle)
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
        // The volume monitor is off while held, so the engine's own mute (G73) is never mirrored into the user's master
        // volume; the exit from the hold restarts it (G87).
        masterVolumeController.stopMonitoring()
        setLastError(ExclusiveOutputAccess.message(
            holderName: holder?.name, outputName: output.name, protection: protectHeldOutput(output)))
        // G76: an owner that exits without Core Audio clearing it is noticed by a periodic liveness check.
        scheduleExclusiveHoldLivenessCheck(generation: recovery.advanceExclusiveHoldWatch())
        return true
    }

    /// While held: watch the selected output again (it may have re-enumerated with a new AudioDeviceID, G76), resume if
    /// it is free, and otherwise protect it again and refresh the message (a routing change may have made it a
    /// crossover device, G90; a re-enumerated device may have come back unmuted).
    func refreshExclusiveHold() {
        guard lifecycle.state == .outputHeldByAnotherApp, let output = selectedOutputDevice else { return }
        do {
            try watchExclusiveAccess(of: output)
        } catch {
            forceFailedState(error)
            return
        }
        guard let holder = exclusiveHolder(of: output) else {
            resumeAfterExclusiveHold()
            return
        }
        setLastError(ExclusiveOutputAccess.message(
            holderName: holder.name, outputName: output.name, protection: protectHeldOutput(output)))
    }

    /// G73 (owner, option B): mutes the held device when it feeds drivers through the routing crossover, best effort,
    /// and keeps what to put back. Nil when the device feeds no crossover (a record from earlier stays pending, so a
    /// device the engine muted stays muted until the other app lets go).
    private func protectHeldOutput(_ output: AudioOutputDevice) -> ExclusiveOutputAccess.Protection? {
        guard exclusiveHoldProtectsSelectedOutput else { return nil }
        let (outcome, restore) = ExclusiveOutputAccess.protect(
            deviceID: output.deviceID, uid: output.uid, controller: masterVolumeController, keepsLateWrites: true)
        var protection = outcome
        recovery.crossoverGap.active = false  // the hold keeps this device muted now, for the other app (G61)
        // A restore still pending from an earlier hold on this device (refused, unplugged, or stopped while held) keeps
        // the original state, so the engine's own earlier mute is never mistaken for the user's.
        if let pending = recovery.exclusiveHoldRestores[output.uid] {
            recovery.setExclusiveHoldRestore(pending.merged(with: restore), for: output.uid)
            if restore != nil { recovery.endMuteChecks(of: output.uid) }  // G98: muted by this run now
            if outcome == .alreadyMuted, pending.unmute { protection = .muted }
            if outcome == .refused, pending.volume != nil,
               let level = (try? masterVolumeController.inspect(deviceID: output.deviceID))?.level,
               level <= ExclusiveOutputAccess.silentLevel {
                protection = .volumeLowered
            }
        } else if let restore {
            recovery.setExclusiveHoldRestore(restore, for: output.uid)
        }
        return protection
    }

    /// True while held on a selected output that feeds drivers through the routing crossover (E9): the engine keeps
    /// its protective mute, and the app's volume and mute controls do not write the device.
    var exclusiveHoldProtectsSelectedOutput: Bool {
        guard lifecycle.state == .outputHeldByAnotherApp, let uid = selectedOutputDevice?.uid else { return false }
        return speakerRoutingConfiguration.map { ActiveSpeakerFailsafe.crossoverDeviceUIDs($0).contains(uid) } ?? false
    }

    /// True while the selected output still carries a mute or volume the engine set for a hold (G91).
    var exclusiveRestorePendingForSelectedOutput: Bool {
        guard let uid = selectedOutputDevice?.uid else { return false }
        return recovery.exclusiveHoldRestores[uid] != nil && !isMutedForCrossoverGap(uid)
    }

    /// G86: an in-app volume or mute change while another app holds a protected device (held, or idle after Stop with
    /// the engine's mute still on it) goes into the pending restore instead of the device, and is written on release.
    /// Only the fields that changed are folded, so a change made outside the app while held is not overwritten.
    /// Returns true when the change must not be written to the device now.
    func foldMasterVolumeIntoPendingRestore(_ configuration: MasterVolumeConfiguration) -> Bool {
        guard let output = selectedOutputDevice else { return false }
        let pending = recovery.exclusiveHoldRestores[output.uid]
        guard exclusiveHoldProtectsSelectedOutput || isMutedForCrossoverGap(output.uid)
            || (pending != nil && exclusiveHolder(of: output) != nil) else {
            return false
        }
        let current = masterVolumeConfiguration
        let level = masterVolumeCapabilities.controlMode == .device && configuration.level != current.level
            ? configuration.level : nil
        let muted = masterVolumeCapabilities.usesDeviceMute && configuration.muted != current.muted
            ? configuration.muted : nil
        guard level != nil || muted != nil else { return true }
        let record = pending ?? ExclusiveOutputAccess.ProtectionRestore(uid: output.uid, unmute: false, volume: nil)
        recovery.setExclusiveHoldRestore(record.folding(level: level, muted: muted), for: output.uid)
        return true
    }

    /// G89: setters clear the last error on success, except while held: the hold message (and its "quit it now"
    /// instruction when Core Audio refused the mute) stays until the hold ends.
    func clearLastErrorUnlessHeld() {
        if lifecycle.state != .outputHeldByAnotherApp { setLastError(refusedReturnMessage) }
    }

    /// Puts back the device mute or volume each hold set, per device UID. A record stays pending (and this returns
    /// false) while the device is absent, still held by another app (owner: restore on release, so Stop and Quit
    /// while held leave it muted), or Core Audio refuses; a later rebuild, device-list change or hold retries it.
    @discardableResult
    func restoreExclusiveHoldProtection() -> Bool {
        let checked = checkMutesFromLastRun()  // E39 G98: the user may have changed the device since
        var allRestored = true
        for (uid, record) in recovery.exclusiveHoldRestores.sorted(by: { $0.key < $1.key })
        where !isMutedForCrossoverGap(uid) {
            guard let device = outputDevices.first(where: { $0.uid == uid }),
                  exclusiveHolder(of: device) == nil,
                  recovery.uncheckedMutes[uid] == nil || checked.contains(uid) else {
                allRestored = false
                continue
            }
            recovery.setRestoring(true, for: uid)
            guard ExclusiveOutputAccess.restore(
                limitingVolume(of: loweringHeldVolume(record, output: device), output: device), deviceID: device.deviceID, controller: masterVolumeController)
            else {
                recovery.setRestoring(false, for: uid)
                allRestored = false
                continue
            }
            recovery.setExclusiveHoldRestore(nil, for: uid)
        }
        return allRestored
    }

    /// `setLifecycle` calls this on every exit from the held state (release, Stop, Quit, unplug, failure).
    func exclusiveHoldEnded(next: AudioLifecycleState) {
        _ = recovery.advanceExclusiveHoldWatch()  // ends the liveness checks of this hold (G76)
        let restored = restoreExclusiveHoldProtection()
        // G87, G91: follow outside volume changes again on every exit (a recovery that backs off or fails would
        // otherwise leave the monitor off), unless the selected output still carries the engine's own mute, which
        // must not be mirrored into the master volume; the restore restarts the monitor.
        if !exclusiveRestorePendingForSelectedOutput { try? syncMasterVolumeMonitorToSelectedOutput() }
        // G88: Stop while the other app still holds the device: keep watching it, so its release restores at once,
        // and keep the liveness check (G76) for a holder that exits without Core Audio clearing the owner.
        if next == .stopping, exclusiveRestorePendingForSelectedOutput, let output = selectedOutputDevice,
           exclusiveHolder(of: output) != nil {
            try? watchExclusiveAccess(of: output)
            scheduleExclusiveHoldLivenessCheck(generation: recovery.advanceExclusiveHoldWatch())
        }
        // A failure keeps its own reason; the pending restore is retried and reported on the next rebuild.
        if next != .failed, let message = pendingRestoreMessage(restored: restored) { setLastError(message) }
    }

    /// The message after a successful build: nil normally, or why a pending restore still has not happened.
    func exclusiveRestoreMessageAfterRebuild() -> String? {
        // E39 G94: the caller replaces the error line with what is returned, so the gap's note goes in it.
        let unmuted = takeUnmutedGapNote() ?? recovery.crossoverGap.carriedNote
        recovery.crossoverGap.carriedNote = nil
        endCrossoverGap()  // E39 S6f (G61): the new session keeps other apps off the device now
        recovery.crossoverGap.built = crossoverFedDeviceUIDs  // E39 G94: what the next teardown must still mute
        defer { recovery.leftMutedUID = nil }  // G98
        let restored = restoreExclusiveHoldProtection()
        restoreTurnedDownGroupDevices()  // E39 S8 (G148): the start succeeded and every mute between sessions is off
        let message = pendingRestoreMessage(restored: restored)
            ?? volumeRefusalMessage  // E30 S5
            ?? leftMutedMessage
        let parts = [message, unmuted].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// Quit: a last try at pending restores (a holder that let go while the engine was idle and whose release was not
    /// seen), then the volume monitor stops. Records still pending (held, refused, absent) are lost with the session
    /// (G84), except those of a setup change, which the next launch tries again (E39 G98).
    func stopMasterVolumeForTermination() {
        recovery.crossoverGap.active = false
        restoreExclusiveHoldProtection()
        masterVolumeController.stopMonitoring()
    }

    /// A device-list change, or the release of a device watched while idle (G88): retry pending restores (a replugged
    /// device, a holder gone after Stop) unless a hold is active. It never replaces a recovery or failure reason; idle,
    /// a restore of the selected output clears the "still holds" message and the watch ends once nothing is pending.
    func retryPendingExclusiveRestore() {
        guard lifecycle.state != .outputHeldByAnotherApp, !recovery.exclusiveHoldRestores.isEmpty else { return }
        let selectedWasPending = exclusiveRestorePendingForSelectedOutput
        restoreExclusiveHoldProtection()
        let selectedRestored = selectedWasPending && !exclusiveRestorePendingForSelectedOutput
        // G91: the device no longer carries the engine's mute, so the monitor may follow it again.
        if selectedRestored { try? syncMasterVolumeMonitorToSelectedOutput() }
        // Idle: the watch and the "still holds" message end with the selected output's restore, or once nothing is
        // pending (the output was switched after Stop and the old device's holder let go). Another pending device
        // (unplugged) keeps its record for its replug without a message.
        guard lifecycle.state == .idle, selectedRestored || recovery.exclusiveHoldRestores.isEmpty else { return }
        eventMonitor.removeSelectedOutputSampleRateMonitor()
        clearLastErrorUnlessHeld()
    }

    /// Why a present device is still muted: another app still holds it, or Core Audio refused the unmute. An absent
    /// device waits for its replug without a message.
    func pendingRestoreMessage(restored: Bool) -> String? {
        guard !restored else { return nil }
        for uid in recovery.exclusiveHoldRestores.keys.sorted() {
            guard let device = outputDevices.first(where: { $0.uid == uid }) else { continue }
            if let holder = exclusiveHolder(of: device) {
                return ExclusiveOutputAccess.stillHeldMessage(holderName: holder.name, outputName: device.name)
            }
            if recovery.exclusiveHoldRestores[uid]?.forSetupChange == true {
                return ExclusiveOutputAccess.restoreAfterChangeFailedMessage(outputName: device.name)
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

    /// G76: while held, check every few seconds that the holder still exists. An owner whose process has exited reads
    /// as free (`exclusiveHolder`), so the engine resumes and the rebuild either succeeds or fails with counted backoff.
    /// Idle after Stop while held (G88), the same check retries the pending restore of the selected output.
    func checkExclusiveHoldLiveness(generation: UInt64) {
        guard generation == recovery.exclusiveHoldWatchGeneration else { return }
        switch lifecycle.state {
        case .outputHeldByAnotherApp:
            handleSelectedOutputExclusiveAccessChanged()
            if lifecycle.state == .outputHeldByAnotherApp { scheduleExclusiveHoldLivenessCheck(generation: generation) }
        case .idle where exclusiveRestorePendingForSelectedOutput:
            retryPendingExclusiveRestore()
            if exclusiveRestorePendingForSelectedOutput { scheduleExclusiveHoldLivenessCheck(generation: generation) }
        default:
            return
        }
    }

    private func scheduleExclusiveHoldLivenessCheck(generation: UInt64) {
        DispatchQueue.main.asyncAfter(deadline: .now() + ExclusiveOutputAccess.holderLivenessInterval) { [weak self] in
            self?.checkExclusiveHoldLiveness(generation: generation)
        }
    }

    private func watchExclusiveAccess(of output: AudioOutputDevice) throws {
        try eventMonitor.monitorExclusiveAccess(of: output.deviceID) { [weak self] in
            self?.handleSelectedOutputExclusiveAccessChanged()
        }
    }
}
