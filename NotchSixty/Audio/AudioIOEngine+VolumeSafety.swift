import CoreAudio
import Foundation

// E30 S5: volume protection. With `e30.everyday` off every function here returns its input or nil.
//
// Two rules:
//  - The limit. No level above it is ever published or written: slider, keys, remote, restores and profile switches all go
//    through `applyMasterVolumeConfiguration`, and a device volume raised from outside is set back on its change event.
//  - The warning. Software volume exists only while the app runs. On an output macOS also plays to by itself, the app
//    stopping for any reason brings the sound back at full level, so the app says so (owner, 27 Dec 2026). Nothing is
//    locked: the level moves as on any output, and it never moves by itself.
extension AudioIOEngine {
    var volumeSafety: VolumeSafetyState { masterVolume.volumeSafety }

    // MARK: - Full-level warning

    /// Every device the software volume attenuates: the selected output and whatever routing or a group adds to it.
    var softwareVolumeOutputUIDs: Set<String> {
        var uids = Set<String>()
        if let uid = selectedOutputDevice?.uid { uids.insert(uid) }
        if let group = activeOutputGroup { uids.formUnion(group.deviceUIDs) }
        if let routing = speakerRoutingConfiguration, routing.enabled {
            uids.formUnion(routing.outputEndpoints.map(\.deviceUID))
        }
        if let routing = multiOutputRoutingConfiguration, routing.enabled { uids.formUnion(routing.requiredDeviceUIDs) }
        return volumeSafety.includingMembers(uids)
    }

    var softwareVolumeVerdict: ActiveSpeakerFailsafe.Verdict {
        guard volumeSafety.isEnabled, selectedOutputDevice != nil, masterVolumeCapabilities.controlMode == .softwareDSP,
              let uid = softwareVolumeOutputUIDs.intersection(volumeSafety.systemOutputUIDs).sorted().first else { return .safe }
        return .defaultOutputIsSoftwareVolumeDevice(uid: uid, name: outputDevices.first { $0.uid == uid }?.name ?? uid)
    }

    /// What happens to the sound when the app stops, on such an output; nil elsewhere. It locks nothing.
    var softwareVolumeWarning: String? { ActiveSpeakerFailsafe.message(softwareVolumeVerdict, launch: false) }

    /// The output that warning is about: a dismissed warning comes back for another one.
    var softwareVolumeWarningUID: String? {
        guard case .defaultOutputIsSoftwareVolumeDevice(let uid, _) = softwareVolumeVerdict else { return nil }
        return uid
    }

    /// True while the software volume is turning the sound down: what the Quit question asks about.
    var quitEndsAttenuation: Bool {
        guard volumeSafety.isEnabled, transportSessionBuilt else { return false }
        return masterVolumeConfiguration.softwareGain(for: masterVolumeCapabilities) < 1
    }

    // MARK: - Limit

    /// The highest slider level the limit allows on `output`; nil without a limit. On a device with its own volume the limit
    /// is in the device's decibels, or, where it reports none, the same position as on the software taper.
    /// Without an output (it is unplugged, or none is chosen) the taper's position holds too.
    func volumeLimitLevel(output: AudioOutputDevice?, controlMode: MasterVolumeControlMode) -> Double? {
        guard volumeSafety.isEnabled, let limit = volumeSafety.limitDB else { return nil }
        if controlMode == .device, let output,
           let level = masterVolumeController.volumeLevel(forDecibels: limit, deviceID: output.deviceID), level.isFinite {
            return min(max(level, 0), 1)
        }
        return n60_measure_volume_limit_level(1, limit)
    }

    /// The configuration that may be applied for a request: held under the maximum level.
    func applyingVolumeSafety(to requested: MasterVolumeConfiguration) -> MasterVolumeConfiguration {
        guard volumeSafety.isEnabled,
              let cap = volumeLimitLevel(output: selectedOutputDevice, controlMode: masterVolumeCapabilities.controlMode)
        else { return requested }
        var allowed = requested
        allowed.level = min(allowed.level, cap)
        return allowed
    }

    /// Stores the limit (nil turns it off). A lower one takes effect at once; a higher one or none never moves the level.
    func setVolumeLimit(_ dB: Double?) throws {
        guard volumeSafety.isEnabled else { return }
        if let dB, !(dB.isFinite && VolumeSafetyState.limitRange.contains(dB)) { throw VolumeSafetyError.invalidLimit }
        connectVolumeSafetyStore()
        let tighter = dB.map { $0 < (volumeSafety.limitDB ?? .infinity) } ?? false
        volumeSafety.setLimit(dB)
        guard tighter else { return }
        askReturnAgain(of: selectedOutputDevice?.uid)
        if masterVolumeCapabilities.controlMode == .device, !exclusiveRestorePendingForSelectedOutput {
            try synchronizeMasterVolumeFromSelectedDevice()
        } else if let cap = volumeLimitLevel(output: selectedOutputDevice, controlMode: masterVolumeCapabilities.controlMode),
                  masterVolumeConfiguration.level > cap {
            try applyMasterVolumeConfiguration(masterVolumeConfiguration, writeDevice: true)
        }
    }

    /// A device volume above the limit (raised from outside, or found that way at launch or after a device switch) is set
    /// back; returns the device as it then reads. Only the channels above the limit are written. A device whose steps round
    /// up is tried a little lower, at most `attempts` times. One that will not come down is reported once and left until its level changes. A level the engine
    /// holds for another app (E23 S8) is not touched: its restore is limited instead. While a restored volume still has to
    /// come down, `takingBackReturnedVolume` is the only one that writes: it goes at least as low as the limit.
    func enforcingVolumeLimit(_ snapshot: MasterVolumeDeviceSnapshot, output: AudioOutputDevice) -> MasterVolumeDeviceSnapshot {
        guard snapshot.capabilities.controlMode == .device, let level = snapshot.level,
              let cap = volumeLimitLevel(output: output, controlMode: .device) else { return snapshot }
        guard volumeSafety.returnsToUndo[output.uid] == nil else {
            volumeSafety.refusedDeviceLevel = nil
            return snapshot
        }
        let highest = cap + VolumeSafetyState.deviceTolerance
        let loudest = snapshot.loudestLevel ?? level
        guard loudest > highest else {
            volumeSafety.refusedDeviceLevel = nil
            clearVolumeSafetyMessage()
            return snapshot
        }
        guard recovery.exclusiveHoldRestores[output.uid] == nil, !exclusiveHoldProtectsSelectedOutput else { return snapshot }
        if let refused = volumeSafety.refusedDeviceLevel, refused.outputUID == output.uid, refused.level == loudest { return snapshot }
        volumeSafety.refusedDeviceLevel = (output.uid, loudest)  // before the writes: a device may report them at once
        let latest = bringingDown(snapshot, to: cap, output: output)
        if (latest.loudestLevel ?? latest.level ?? 1) <= highest {
            volumeSafety.refusedDeviceLevel = nil
            clearVolumeSafetyMessage()
            return latest
        }
        volumeSafety.refusedDeviceLevel = (output.uid, latest.loudestLevel ?? latest.level ?? loudest)
        let message = "\(output.name) is louder than your maximum level and did not accept a lower volume. Turn it down on the device."
        volumeSafety.shownMessage = message
        setLastError(message)
        return latest
    }

    /// Writes `cap` to the channels above it, a little lower each time while the device still reads louder; returns the last
    /// reading. `onlyIfNear` (E30 G56): only a reading just above `cap` can be a device that rounds up; one further away has
    /// not followed yet, or is on its way, and lower writes would only end it below `cap`.
    func bringingDown(
        _ snapshot: MasterVolumeDeviceSnapshot, to cap: Double, output: AudioOutputDevice, onlyIfNear: Bool = false
    ) -> MasterVolumeDeviceSnapshot {
        let highest = cap + VolumeSafetyState.deviceTolerance
        var target = cap, latest = snapshot
        for attempt in 1...4 {
            try? masterVolumeController.lowerVolume(above: highest, to: target, deviceID: output.deviceID)
            guard let after = try? masterVolumeController.inspect(deviceID: output.deviceID) else { break }
            latest = after
            let loudest = after.loudestLevel ?? after.level ?? 1
            if loudest <= highest || (onlyIfNear && loudest > highest + VolumeSafetyState.roundingStep) { break }
            target = max(0, target - Double(attempt) / 64)
        }
        return latest
    }

    /// What an exclusive hold puts back, limited: a level kept from before the limit was set must not come back above it.
    func limitingVolume(
        of record: ExclusiveOutputAccess.ProtectionRestore, output: AudioOutputDevice
    ) -> ExclusiveOutputAccess.ProtectionRestore {
        guard let cap = volumeLimitLevel(output: output, controlMode: .device) else { return record }
        return ExclusiveOutputAccess.ProtectionRestore(
            uid: record.uid, unmute: record.unmute, volume: record.volume.map { min($0, cap) },
            userLevel: record.userLevel.map { min($0, cap) }, userMuted: record.userMuted)
    }

    /// The selected output is gone: see `awaitedOutputUID`. A device that refused the limit is tried again on its return.
    func volumeSafetyOutputLeft() {
        guard volumeSafety.isEnabled else { return }
        if let uid = masterVolumeSynchronizedOutputUID { volumeSafety.awaitedOutputUID = uid }
        masterVolume.setSynchronizedOutputUID(nil)
        volumeSafety.refusedDeviceLevel = nil
        for uid in volumeSafety.returnsToUndo.keys { volumeSafety.returnsToUndo[uid]?.asksAgain = true }
    }

    /// Before a session is built: a device turned up while it was not watched is brought under the limit first, and the graph
    /// starts at the level that is allowed now.
    func applyVolumeSafetyBeforeBuild() {
        guard volumeSafety.isEnabled else { return }
        for uid in volumeSafety.returnsToUndo.keys { askReturnAgain(of: uid) }
        takeBackOtherReturns()  // E30 G54
        guard !exclusiveRestorePendingForSelectedOutput, !exclusiveHoldProtectsSelectedOutput else { return }
        volumeSafety.refusedDeviceLevel = nil
        prepareVolumeSafety()
        try? synchronizeMasterVolumeFromSelectedDevice()
    }

    /// An output whose volume cannot be read for the first time: the level carried over from another output may belong to a
    /// device volume, where software gain is 1. Until a read works, software volume at the output's stored level applies.
    func holdStoredVolumeWhileUnreadable(_ output: AudioOutputDevice) {
        // E39 S8: a group is already on app volume, at its own level; another leader's stored one must not replace it.
        guard volumeSafety.isEnabled, masterVolumeSynchronizedOutputUID != output.uid, !usesAppVolumeForGroup else { return }
        masterVolume.setCapabilities(.softwareOnly)
        var held = masterVolumeConfiguration
        if let stored = masterVolumeStore?.restoredSoftwareVolume(forOutputUID: output.uid) {
            held = returningVolume(stored, outputUID: output.uid)
        }
        volumeSafety.awaitedOutputUID = output.uid
        masterVolume.setSynchronizedOutputUID(nil)
        if let cap = volumeLimitLevel(output: output, controlMode: .softwareDSP) { held.level = min(held.level, cap) }
        masterVolume.setConfiguration(held)
    }

    /// The stored volume an output starts at, lowered or muted by what the user did while that output was away.
    func returningVolume(_ stored: MasterVolumeConfiguration, outputUID: String) -> MasterVolumeConfiguration {
        guard volumeSafety.isEnabled, volumeSafety.awaitedOutputUID == outputUID else { return stored }
        var volume = stored
        volume.level = min(stored.level, masterVolumeConfiguration.level)
        volume.muted = stored.muted || masterVolumeConfiguration.muted
        return volume
    }

    // MARK: - Messages and wiring

    /// This feature's message is on screen, so a success elsewhere must not clear it.
    var volumeSafetyMessageShown: Bool { volumeSafety.shownMessage != nil && lastErrorDescription == volumeSafety.shownMessage }

    func clearVolumeSafetyMessage() {
        if volumeSafetyMessageShown { clearLastErrorUnlessHeld() }
        volumeSafety.shownMessage = refusedReturnMessage
    }

    /// Why the selected device is louder than it should be and does not come down; nil when it is not.
    var volumeRefusalMessage: String? {
        if let message = refusedReturnMessage { return message }
        guard let refused = volumeSafety.refusedDeviceLevel, refused.outputUID == selectedOutputDevice?.uid else { return nil }
        return volumeSafety.shownMessage
    }

    func connectVolumeSafetyStore() {
        if let store = masterVolumeStore as? VolumeSafetyPersisting { volumeSafety.connect(store) }
    }

    /// Before the first volume of an output is read, so the limit holds from the first sync at launch.
    func prepareVolumeSafety() {
        guard volumeSafety.isEnabled else { return }
        connectVolumeSafetyStore()
        volumeSafety.refreshSystemOutputs(playing: softwareVolumeOutputUIDs)
        volumeSafety.followDefaultOutput(playing: { [weak self] in self?.softwareVolumeOutputUIDs ?? [] })
    }

    // MARK: - Volume per Playback System

    /// The volume playing now as a record; nil while it is not the output's own (not read yet, or held for another app).
    var currentSystemVolume: SystemVolumeRecord? {
        guard volumeSafety.isEnabled, let uid = selectedOutputDevice?.uid, uid == masterVolumeSynchronizedOutputUID,
              !exclusiveRestorePendingForSelectedOutput, !exclusiveHoldProtectsSelectedOutput else { return nil }
        return SystemVolumeRecord(
            outputUID: uid, controlMode: masterVolumeCapabilities.controlMode.rawValue, level: masterVolumeConfiguration.level)
    }

    /// The selected device's own volume as it reads now; nil for software volume or an unreadable device.
    var reportedSystemVolume: SystemVolumeRecord? {
        guard masterVolumeCapabilities.controlMode == .device, var record = currentSystemVolume, let output = selectedOutputDevice,
              let level = try? masterVolumeController.inspect(deviceID: output.deviceID).level else { return nil }
        record.level = level
        return record
    }

    /// E30 G24 for a software volume: the level stored for the output goes back, unless it was changed meanwhile.
    func lowerStoredSoftwareVolume(_ change: VolumeSafetyState.VolumeSwitch) -> Bool {
        let uid = change.restored.outputUID
        guard var stored = masterVolumeStore?.restoredSoftwareVolume(forOutputUID: uid) else { return false }
        var now = change.restored
        now.level = stored.level
        guard change.stands(at: now), change.before.level < stored.level else { return false }
        stored.level = change.before.level
        masterVolumeStore?.storeSoftwareVolume(stored, forOutputUID: uid)
        return true
    }

    /// The outputs besides the selected one that the setup plays to. Each has a volume of its own that
    /// neither the maximum level (G17) nor the seat level (G11) follows.
    var otherSetupOutputs: [AudioOutputDevice] {
        var uids = Set(activeOutputGroup?.deviceUIDs ?? [])
        if let routing = speakerRoutingConfiguration, routing.enabled { uids.formUnion(routing.outputEndpoints.map(\.deviceUID)) }
        if let routing = multiOutputRoutingConfiguration, routing.enabled { uids.formUnion(routing.requiredDeviceUIDs) }
        return outputDevices.filter { uids.contains($0.uid) && $0.uid != selectedOutputDevice?.uid }
    }

    /// Plays at a remembered volume through the ordinary volume path (its fade, the limit). Does nothing for
    /// another output or kind of volume control, or for a louder software volume while Follow switches by itself (G58:
    /// a change of output never raises it). Returns true when the level changed.
    func restoreSystemVolume(_ record: SystemVolumeRecord) throws -> Bool {
        guard record.isValid, let now = currentSystemVolume, now.outputUID == record.outputUID,
              now.controlMode == record.controlMode, now.level != record.level,
              !volumeSafety.isFollowingOutput || masterVolumeCapabilities.controlMode != .softwareDSP || record.level < now.level
        else { return false }
        var updated = masterVolumeConfiguration
        updated.level = record.level
        try applyMasterVolumeConfiguration(updated, writeDevice: true)
        return true
    }
}
