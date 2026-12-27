import CoreAudio
import Foundation

// E39 S8 (G145): a device group plays at the app's own volume and Mute. Its members' own volumes are left where they are.
// While `groupVolumeUIDs` is set the selected output counts as having no volume of its own, so the slider, the keys, the
// maximum level and the full-level warning (E30) work on the gain every member plays at.
//
// No level may jump up on the way in or out:
//  - In, from a device's own volume: app volume starts at the group's stored level, or 100 %, which changes nothing.
//  - Out, to a device that was covered: its own volume is turned down by the app level first; the gain rises only then.
//    A device that does not take it keeps app volume.
extension AudioIOEngine {
    /// The app's volume and Mute stand in for every member's own.
    var usesAppVolumeForGroup: Bool { masterVolume.groupVolumeUIDs != nil }

    /// The members app volume has to cover now: the published group, or the one the running session was built for (its
    /// satellites play until it is torn down).
    var groupVolumeMembers: Set<String>? {
        activeOutputGroup.map { Set($0.deviceUIDs) } ?? masterVolume.builtGroupUIDs
    }

    /// A session for a group app volume does not cover yet is never built: it would play at the old gain, members
    /// that should be muted among them. Leaving a group is safe without the read, since app volume then stays on.
    func synchronizeGroupVolumeBeforeBuild() throws {
        guard groupVolumeMembers != nil || usesAppVolumeForGroup else { return }
        var failure: Error?
        if !exclusiveRestorePendingForSelectedOutput, !exclusiveHoldProtectsSelectedOutput {
            do { try synchronizeMasterVolumeFromSelectedDevice() } catch { failure = error }
        }
        guard let members = groupVolumeMembers, masterVolume.groupVolumeUIDs != members else { return }
        throw failure ?? OutputDeviceProfileError.groupVolumeNotTaken(selectedOutputDevice?.name ?? "the output")
    }

    /// The group's membership changed: settle the volume before the next build, and show the right controls while stopped.
    func resyncVolumeAfterGroupChange(from before: OutputGroup?) {
        guard activeOutputGroup != before else { return }
        oweLeftGroupMembers()  // the sync below may not be possible now
        guard let output = selectedOutputDevice, outputDevices.contains(where: { $0.uid == output.uid }),
              lifecycle.state != .outputHeldByAnotherApp, !exclusiveRestorePendingForSelectedOutput else { return }
        do { try syncMasterVolumeMonitorToSelectedOutput() } catch { setLastError(error.localizedDescription) }
    }

    /// G149: whoever app volume covers and the group no longer has is owed the level from the change itself.
    func oweLeftGroupMembers() {
        guard let covered = masterVolume.groupVolumeUIDs else { return }
        for uid in covered.subtracting(activeOutputGroup?.deviceUIDs ?? []) {
            masterVolume.owe(masterVolumeConfiguration, to: uid, from: covered)
        }
    }

    /// The volume a group takes on a sync; nil where the ordinary rules apply. `device` is the selected output as read,
    /// before its own controls are set aside.
    func groupEntryVolume(
        entering: Bool, previous: MasterVolumeDeviceCapabilities, device: MasterVolumeDeviceSnapshot, output: AudioOutputDevice
    ) -> MasterVolumeConfiguration? {
        let current = masterVolumeConfiguration
        let synchronized = masterVolumeSynchronizedOutputUID
        let stored = storedSoftwareVolume(of: output)
        let changedOutput = synchronized != nil && synchronized != output.uid
        var volume = current
        let deviceOwnedIt = previous.controlMode == .device
        if entering, deviceOwnedIt || (synchronized == nil && device.capabilities.controlMode == .device) {
            volume.level = stored?.level ?? 1
            volume.muted = (synchronized != nil && current.muted) || stored?.muted == true
        } else if changedOutput || (synchronized == nil && !entering && volumeSafety.awaitedOutputUID.map { $0 != output.uid } == true) {
            volume.level = min(current.level, stored?.level ?? current.level)
            volume.muted = current.muted || stored?.muted == true
        } else if !(entering && synchronized != nil) {
            return nil
        }
        volume.muted = volume.muted || device.muted == true
        return returningVolume(volume, outputUID: output.uid)
    }

    /// G150 (owner, 27 Dec 2026): a device still owed a level that joins a group. The group starts no louder than the
    /// lowest such level, and muted when one of them is owed Mute. nil when no joining member is owed anything.
    func owedByJoiningMembers(_ members: Set<String>?) -> MasterVolumeConfiguration? {
        let owed = masterVolume.owedGroupVolume
        let joining = (members ?? []).subtracting(masterVolume.groupVolumeUIDs ?? []).compactMap { owed[$0] }
        guard let level = joining.map(\.level).min() else { return nil }
        return MasterVolumeConfiguration(level: level, muted: joining.contains(where: \.muted))
    }

    /// The level a former member without a volume of its own starts at.
    func softwareMemberVolume(_ carried: MasterVolumeConfiguration, output: AudioOutputDevice) -> MasterVolumeConfiguration {
        let stored = storedSoftwareVolume(of: output)
        return MasterVolumeConfiguration(
            level: min(carried.level, stored?.level ?? carried.level), muted: carried.muted || stored?.muted == true)
    }

    private func storedSoftwareVolume(of output: AudioOutputDevice) -> MasterVolumeConfiguration? {
        guard let store = masterVolumeStore, store.hasStoredSoftwareVolume(forOutputUID: output.uid) else { return nil }
        return store.restoredSoftwareVolume(forOutputUID: output.uid)
    }

    /// Records which hardware mutes the app's Mute has to take off again, on the way into app volume.
    func noteHardwareMutes(previous: MasterVolumeDeviceCapabilities, device: MasterVolumeDeviceSnapshot, output: AudioOutputDevice) {
        guard let members = masterVolume.groupVolumeUIDs else { return }
        if previous.usesDeviceMute, masterVolumeConfiguration.muted, let uid = masterVolumeSynchronizedOutputUID,
           members.contains(uid) {
            masterVolume.addGroupMutedUID(uid)
        }
        if device.muted == true { masterVolume.addGroupMutedUID(output.uid) }
    }

    /// The user unmuted in the app: the mutes it had written to devices, or taken over, come off too.
    func releaseGroupHardwareMutes() {
        masterVolume.setGroupUnmutePending(masterVolume.groupMutedUIDs)
        releasePendingGroupMutes()
    }

    /// A mute comes off the list only once its device reads unmuted; one that is away, held or refusing is tried again.
    func releasePendingGroupMutes() {
        guard !masterVolumeConfiguration.muted else { return masterVolume.setGroupUnmutePending([]) }
        for uid in masterVolume.groupUnmutePending.sorted() where recovery.exclusiveHoldRestores[uid] == nil {
            guard let device = outputDevices.first(where: { $0.uid == uid }) else { continue }
            try? masterVolumeController.setMuted(false, deviceID: device.deviceID)
            guard let after = try? masterVolumeController.inspect(deviceID: device.deviceID), after.muted != true else { continue }
            masterVolume.removeGroupMutedUID(uid)
        }
    }

    /// Moves `volume`, the app's level and Mute, onto `output`'s own controls. Returns the device as it then reads, or nil
    /// when it is not sure to be as quiet (or is muted for another reason), in which case app volume stays on.
    func handingVolumeToDevice(
        _ volume: MasterVolumeConfiguration, device snapshot: MasterVolumeDeviceSnapshot, output: AudioOutputDevice
    ) -> MasterVolumeDeviceSnapshot? {
        guard recovery.exclusiveHoldRestores[output.uid] == nil, !exclusiveHoldProtectsSelectedOutput else { return nil }
        forgetStaleFailedHandover(snapshot, outputUID: output.uid)
        var latest = snapshot
        if volume.muted, snapshot.capabilities.usesDeviceMute {
            // Noted first: whether it works out or not, the app's Mute has to be able to take it off.
            masterVolume.addGroupMutedUID(output.uid)
            if snapshot.muted != true {
                try? masterVolumeController.setMuted(true, deviceID: output.deviceID)
                guard let after = try? masterVolumeController.inspect(deviceID: output.deviceID), after.muted == true else {
                    return refusedHandover(output)
                }
                latest = after
            }
        }
        guard snapshot.capabilities.controlMode == .device, volume.level < 1 else { return latest }
        // Only a device that says what it does in dB can be shown to end up as quiet: one without, one whose channels
        // differ, or one whose range ends above the level keeps app volume.
        guard let level = latest.level, let readingDB = latest.levelDB,
              (latest.loudestLevel ?? level) - level <= VolumeSafetyState.deviceTolerance,
              let appDB = MasterVolumeConfiguration.softwareTaperDB(forLevel: volume.level) else { return refusedHandover(output) }
        // After a try that did not work, the level is still counted from the earlier reading only while the device reads what
        // that try left it at. Any other reading counts from now: a write that landed late reads like the user turning the
        // device down, so it takes the level off again (quieter) rather than risk a rise.
        let failed = masterVolume.failedHandovers[output.uid].flatMap { failed in
            abs(readingDB - failed.readDB) <= Self.sameReadingDB ? failed : nil
        }
        let deviceDB = failed?.baselineDB ?? readingDB, deviceLevel = failed?.baselineLevel ?? level
        let goalDB = deviceDB + appDB
        guard let target = masterVolumeController.volumeLevel(forDecibels: goalDB, deviceID: output.deviceID), target.isFinite
        else { return refusedHandover(output) }
        let goal = min(max(target, 0), level)
        // One write unless the device rounds up: lower writes to one that has not followed yet would end it too low.
        latest = bringingDown(latest, to: goal, output: output, onlyIfNear: true)
        guard (latest.loudestLevel ?? latest.level ?? 1) <= goal + VolumeSafetyState.deviceTolerance,
              let nowDB = latest.levelDB, nowDB <= goalDB + Self.handoverToleranceDB else {
            if let readDB = latest.levelDB {
                masterVolume.setFailedHandover(
                    FailedHandover(baselineDB: deviceDB, baselineLevel: deviceLevel, readDB: readDB), for: output.uid)
            }
            return refusedHandover(output)
        }
        masterVolume.setFailedHandover(nil, for: output.uid)
        noteTurnedDown(
            before: (deviceLevel, deviceDB), read: (level, readingDB), after: latest, appLevel: volume.level, output: output)
        return latest
    }

    /// A failed try counts only while the device still reads what it left, whatever the next try is refused for.
    private func forgetStaleFailedHandover(_ snapshot: MasterVolumeDeviceSnapshot, outputUID uid: String) {
        guard let failed = masterVolume.failedHandovers[uid] else { return }
        if let readDB = snapshot.levelDB, abs(readDB - failed.readDB) <= Self.sameReadingDB,
           let level = snapshot.level, (snapshot.loudestLevel ?? level) - level <= VolumeSafetyState.deviceTolerance { return }
        masterVolume.setFailedHandover(nil, for: uid)
    }

    /// Coarse device steps: less than anyone hears as a change of level.
    static let handoverToleranceDB = 0.5
    /// A device nobody touched reads the same value again.
    static let sameReadingDB = 0.01

    private func refusedHandover(_ output: AudioOutputDevice) -> MasterVolumeDeviceSnapshot? {
        let message = "Notch Sixty could not turn \(output.name) itself down to the level that was playing, so it keeps using its own volume for it."
        volumeSafety.shownMessage = message  // a later volume reading keeps it on screen
        setLastError(message)
        return nil
    }
}
