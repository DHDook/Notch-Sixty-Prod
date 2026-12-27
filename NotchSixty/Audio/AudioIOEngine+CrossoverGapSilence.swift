import Foundation

// E39 S6f part 2 (G61): the gap between two sessions on speakers that need a crossover.
//
// A change that builds the session again (a system switch, a setup change, a crossover edit, a rate change) tears the
// process tap down first, and until the next one runs macOS plays other apps straight to the default output. When that
// is a DAC wired one channel per driver, a tweeter gets full-range audio. A tap of our own cannot cover the gap: macOS
// does not apply a tap's mute without a reader (owner bench, 7 Dec 2026; `ProcessingOffSilence.swift`). So the device is
// muted at the device through the gap, with the mechanism of an exclusive hold (E23 S8, G73): the mute control, else the
// device volume, each read back, and the same record that puts it back, limits it (E30 S5) and tries again when refused.
//
//   - The mute goes on after the session has faded out and before its IO stops; it comes off once the next session runs.
//   - The gap also ends when the change gives up: the device is then as a Stop leaves it. `gapLimit` ends a forgotten one.
//   - Through the gap the master volume reads what the record will put back, so the engine's mute never becomes the user's.
//   - The end is when the next session's IO has started, not its first callback (G96).
//   - A device with no mute and no volume, or with different levels on its channels and no mute, is left alone, and the
//     end of the gap says so (G94). The gap covers the outputs the old setup fed as well as those the new one feeds.
//   - A crash in the gap: `AudioIOEngine+MuteRecovery.swift` (G98).
//
// Control plane, main actor; nothing here runs on an audio callback. It reads no flag.
extension AudioIOEngine {
    /// A change that never ends its gap (none is known) must not leave the device muted.
    static let gapLimit: TimeInterval = 15

    /// The devices whose outputs feed drivers through a crossover, in the current settings.
    var crossoverFedDeviceUIDs: Set<String> {
        var uids = speakerRoutingConfiguration.map(ActiveSpeakerFailsafe.crossoverDeviceUIDs) ?? []
        if let selected = selectedOutputDevice?.uid, ProcessingOffCrossoverWarning.isActiveCrossoverMap(
            outputUID: selected, stereoBusRoutingActive: physicalSpeakerBusRoutingActive,
            stereoMode: bassManagementConfiguration.physicalOutputMode, speakerRouting: nil) { uids.insert(selected) }
        return uids
    }

    /// E39 S6h (G95): what a stop that nothing follows leaves open, said where the app stops by itself. nil without a crossover.
    var crossoverExposureWarning: String? {
        let uids = crossoverFedDeviceUIDs
        guard !uids.isEmpty else { return nil }
        let names = outputDevices.filter { uids.contains($0.uid) }.map(\.name)
        return "Until you start again, other apps can play to \(names.isEmpty ? "these speakers" : names.formatted(.list(type: .and)))"
            + " without the crossover. Turn the amplifier down or pause them."
    }

    /// Stops for a change that starts the session again: the gap then lasts until that start has run or
    /// `endCrossoverGap()` says there will be none, whatever fails in between.
    func stopForSetupChange(cause: TransportTeardownCause) {
        recovery.crossoverGap.owned = true
        stop(cause: cause)
        if !recovery.crossoverGap.active { recovery.crossoverGap.owned = false }
    }

    /// For `tearDownTransport`: what a session runs after its fade and before its IO stops. Nil when this teardown is not
    /// the start of a gap; it then ends one that no change owns (a Stop, a loss of the output or a failure during a rebuild).
    func crossoverGapMute(cause: TransportTeardownCause) -> (() -> Void)? {
        let built = recovery.crossoverGap.built
        recovery.crossoverGap.built = []
        guard recovery.crossoverGap.owned || cause == .reconfiguration || cause == .plannedProfileChange
            || (cause == .outputLost && recovery.groupWait != nil) else { return nil }
        let uids = crossoverFedDeviceUIDs.union(built)
        guard !uids.isEmpty else { return nil }
        return { [weak self] in self?.beginCrossoverGap(uids) }
    }

    func endCrossoverGapIfAbandoned(by cause: TransportTeardownCause) {
        guard recovery.crossoverGap.active, !recovery.crossoverGap.owned, recovery.groupWait == nil,
              cause != .reconfiguration, cause != .plannedProfileChange, cause != .quit else { return }
        endCrossoverGap()
    }

    /// G94: before a changed setup starts, the outputs only the new one feeds are muted too. The caller ends the gap.
    func extendCrossoverGap() {
        recovery.crossoverGap.owned = true
        beginCrossoverGap(crossoverFedDeviceUIDs)
    }

    func beginCrossoverGap(_ uids: Set<String>) {
        for device in outputDevices where uids.contains(device.uid) && exclusiveHolder(of: device) == nil {
            // A record from before (an exclusive hold, a refused restore) keeps the original state and its own rules, as
            // long as the device is still silent. One that was unmuted outside the app since is muted again, from the
            // level it has now (G101); what the user chose in the app stays noted.
            let earlier = recovery.exclusiveHoldRestores[device.uid]
            if earlier != nil {
                guard let now = try? masterVolumeController.inspect(deviceID: device.deviceID), !Self.isSilent(now) else { continue }
                recovery.endMuteChecks(of: device.uid)
            }
            let (outcome, restore) = ExclusiveOutputAccess.protect(
                deviceID: device.deviceID, uid: device.uid, controller: masterVolumeController, betweenSessions: true,
                willChange: recovery.willMute)  // G98: on disk first, for a crash in the gap
            if outcome == .refused { recovery.crossoverGap.exposed.insert(device.uid) }
            guard var restore else {
                recovery.setExclusiveHoldRestore(nil, for: device.uid)  // refused: nothing to put back
                continue
            }
            restore.forSetupChange = true
            if earlier?.userMuted == true { restore.userMuted = true }
            if let level = earlier?.userLevel, level < restore.levelWhenMuted ?? restore.volume ?? 1 { restore.userLevel = level }
            recovery.setExclusiveHoldRestore(restore, for: device.uid)
        }
        // A start that fails after it built its session comes here again in the same gap, which keeps its generation: the
        // restart that ends it holds that one.
        guard !recovery.crossoverGap.active,
              recovery.exclusiveHoldRestores.values.contains(where: \.forSetupChange) else { return }
        recovery.crossoverGap.active = true
        recovery.crossoverGap.generation &+= 1
        scheduleCrossoverGapLimit(recovery.crossoverGap.generation)
    }

    /// The next session runs, or there will be none: every device is put back. Returns true when all of them were. A device
    /// that refused keeps its record, which the next build, device-list change or Quit tries again.
    @discardableResult
    func endCrossoverGap() -> Bool {
        guard !recovery.mutesWaitForSafeLaunch else { return false }
        recovery.crossoverGap.owned = false
        recovery.groupWait = nil
        let unmuted = takeUnmutedGapNote()
        defer { if let unmuted { setLastError([lastErrorDescription, unmuted].compactMap { $0 }.joined(separator: " ")) } }
        guard recovery.crossoverGap.active else { return true }
        recovery.crossoverGap.active = false
        let restored = restoreExclusiveHoldProtection()
        // A level the volume limit lowered on the way back is what the app must show.
        if !exclusiveRestorePendingForSelectedOutput, lifecycle.state != .outputHeldByAnotherApp {
            try? synchronizeMasterVolumeFromSelectedDevice()
        }
        if recovery.exclusiveHoldRestores.values.contains(where: \.forSetupChange),
           let message = pendingRestoreMessage(restored: restored) { setLastError(message) }
        return restored
    }

    /// E39 G94: what to say about the devices this gap could not mute, once. nil when there were none.
    func takeUnmutedGapNote() -> String? {
        guard !recovery.mutesWaitForSafeLaunch else { return nil }
        let names = outputDevices.filter { recovery.crossoverGap.exposed.contains($0.uid) }.map(\.name)
        recovery.crossoverGap.exposed = []
        guard !names.isEmpty else { return nil }
        let note = "\(names.formatted(.list(type: .and))) could not be muted while the audio path was rebuilt, so other apps"
            + " may have played there without the crossover. Turn the amplifier down or pause them before the next change."
        recovery.crossoverGap.shownNote = note
        return note
    }

    /// E39 G94: a failure's reason never hides that a device could not be muted, whether that is still to be said or the
    /// teardown of the failed build has just said it.
    func setFailureError(_ message: String) {
        let note = takeUnmutedGapNote() ?? recovery.crossoverGap.carriedNote
            ?? recovery.crossoverGap.shownNote.flatMap { lastErrorDescription?.contains($0) == true ? $0 : nil }
        recovery.crossoverGap.carriedNote = note
        setLastError([message, note].compactMap { $0 }.joined(separator: " "))
    }

    /// `endCrossoverGap()` for a restart that finishes later: it leaves a gap another change has begun since.
    func endCrossoverGap(ifStill generation: UInt64) {
        if recovery.crossoverGap.generation == generation { endCrossoverGap() }
    }

    /// True while `uid` carries the engine's mute for a gap that has not ended.
    func isMutedForCrossoverGap(_ uid: String) -> Bool {
        recovery.crossoverGap.active && recovery.exclusiveHoldRestores[uid]?.forSetupChange == true
    }

    /// The device as the user left it: through the gap, what the record puts back in place of the engine's own mute.
    func withoutCrossoverGapMute(_ snapshot: MasterVolumeDeviceSnapshot, outputUID: String) -> MasterVolumeDeviceSnapshot {
        guard isMutedForCrossoverGap(outputUID), let record = recovery.exclusiveHoldRestores[outputUID] else { return snapshot }
        var snapshot = snapshot
        if let muted = record.userMuted { snapshot.muted = muted } else if record.unmute { snapshot.muted = false }
        if let level = record.userLevel ?? record.volume, snapshot.level != nil {
            snapshot.level = level
            snapshot.loudestLevel = level
            snapshot.levelDB = nil
        }
        return snapshot
    }

    func scheduleCrossoverGapLimit(_ generation: UInt64) {
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.gapLimit) { [weak self] in
            self?.crossoverGapLimitReached(generation)
        }
    }

    func crossoverGapLimitReached(_ generation: UInt64) {
        guard recovery.crossoverGap.active, generation == recovery.crossoverGap.generation else { return }
        // A change that owns its gap always ends it itself, however long its plug-ins take to load.
        // So does the wait for a lost group member (G112), which can last for hours.
        if recovery.crossoverGap.owned || transport.setupChangeRunning || recovery.groupWait != nil
            || recovery.groupRateWritesInFlight > 0 { return scheduleCrossoverGapLimit(generation) }  // G14
        endCrossoverGap()
    }
}
