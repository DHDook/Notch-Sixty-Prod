import Foundation

// E39 S8 (G148): when the same group is formed again, a member's own volume goes back where it was before a handover
// turned it down, if nobody has changed it since.
//
// It is never louder than the group was before: the app level is first held at or below the level the handover took off,
// and the device's volume rises only once the group's session, with that gain, is running. A device that does not end
// up exactly where it was is put back down.
extension AudioIOEngine {
    /// Keeps what a handover took off. `read` is the device just before it; `before` is what it read before the first try.
    func noteTurnedDown(
        before: (level: Double, db: Double), read: (level: Double, db: Double), after: MasterVolumeDeviceSnapshot,
        appLevel: Double, output: AudioOutputDevice
    ) {
        guard let afterLevel = after.level, let afterDB = after.levelDB,
              afterLevel < before.level - VolumeSafetyState.deviceTolerance,
              let group = masterVolume.memory.owed[output.uid]?.group else { return }
        var record = TurnedDownDevice(
            beforeLevel: before.level, beforeDB: before.db, afterLevel: afterLevel, afterDB: afterDB,
            appLevel: appLevel, group: group)
        // Still where the last handover of this group left it: the volume to go back to is the one from before that.
        if let old = masterVolume.turnedDownDevices[output.uid], old.group == group,
           abs(read.level - old.afterLevel) <= VolumeSafetyState.deviceTolerance,
           abs(read.db - old.afterDB) <= Self.sameReadingDB {
            record.beforeLevel = old.beforeLevel
            record.beforeDB = old.beforeDB
            record.appLevel = min(old.appLevel, appLevel)
        }
        masterVolume.setTurnedDown(record, for: output.uid)
    }

    /// Whether the device still reads what the handover left it at.
    private func isUntouched(_ snapshot: MasterVolumeDeviceSnapshot, since record: TurnedDownDevice) -> Bool {
        guard let level = snapshot.level, let readingDB = snapshot.levelDB else { return false }
        return abs(level - record.afterLevel) <= VolumeSafetyState.deviceTolerance
            && (snapshot.loudestLevel ?? level) - level <= VolumeSafetyState.deviceTolerance
            && abs(readingDB - record.afterDB) <= Self.sameReadingDB
    }

    /// Drops the record of a device somebody has changed.
    func forgetTurnedDownIfChanged(_ snapshot: MasterVolumeDeviceSnapshot, outputUID uid: String) {
        guard let record = masterVolume.turnedDownDevices[uid], !isUntouched(snapshot, since: record) else { return }
        masterVolume.setTurnedDown(nil, for: uid)
    }

    /// The highest app level `members` may start at so every volume still waiting for them can go back; nil when none does.
    func turnedDownAppLevelCeiling(for members: Set<String>) -> Double? {
        members.compactMap { uid -> Double? in
            guard let record = masterVolume.turnedDownDevices[uid], record.group == members,
                  let device = outputDevices.first(where: { $0.uid == uid }),
                  let snapshot = try? masterVolumeController.inspect(deviceID: device.deviceID),
                  isUntouched(snapshot, since: record) else { return nil }
            return record.appLevel
        }.min()
    }

    /// Called once a start, rebuild or recovery has succeeded, its gain in place.
    func restoreTurnedDownGroupDevices() {
        guard transportSessionBuilt, let members = masterVolume.groupVolumeUIDs, members == masterVolume.builtGroupUIDs,
              activeOutputGroup.map({ Set($0.deviceUIDs) }) == members else { return }
        for uid in members.sorted() {
            guard let record = masterVolume.turnedDownDevices[uid], record.group == members,
                  recovery.exclusiveHoldRestores[uid] == nil,
                  !(uid == selectedOutputDevice?.uid && exclusiveHoldProtectsSelectedOutput),
                  let device = outputDevices.first(where: { $0.uid == uid }),
                  let snapshot = try? masterVolumeController.inspect(deviceID: device.deviceID) else { continue }
            let limit = volumeLimitLevel(output: device, controlMode: .device) ?? 1
            guard isUntouched(snapshot, since: record), masterVolumeConfiguration.level <= record.appLevel,
                  record.beforeLevel <= limit + VolumeSafetyState.deviceTolerance else {
                masterVolume.setTurnedDown(nil, for: uid)
                continue
            }
            let selected = uid == selectedOutputDevice?.uid
            if selected {
                // E30 S5: the contour's boost comes down for the louder volume before the device gets there.
                var louder = snapshot
                louder.levelDB = record.beforeDB
                recordDeviceVolume(louder, outputUID: uid)
                refreshSeatLevelContour()
            }
            // A contour that could not follow: the device stays down, and the record waits for a later start.
            if !selected || seatLevel.retryTarget == nil {
                masterVolume.setTurnedDown(nil, for: uid)
                putBack(record, on: device)
            }
            if selected {
                recordDeviceVolume(try? masterVolumeController.inspect(deviceID: device.deviceID), outputUID: uid)
                refreshSeatLevelContour()
            }
        }
    }

    private func putBack(_ record: TurnedDownDevice, on device: AudioOutputDevice) {
        let written: Void? = try? masterVolumeController.setVolume(record.beforeLevel, deviceID: device.deviceID)
        let after = try? masterVolumeController.inspect(deviceID: device.deviceID)
        if written != nil, let after, let level = after.level, let readingDB = after.levelDB,
           (after.loudestLevel ?? level) <= record.beforeLevel + VolumeSafetyState.deviceTolerance,
           level >= record.beforeLevel - VolumeSafetyState.deviceTolerance,
           readingDB <= record.beforeDB + Self.sameReadingDB { return }
        // Not where it was: back down, also against a write that is still on its way.
        try? masterVolumeController.setVolume(record.afterLevel, deviceID: device.deviceID)
        if let now = try? masterVolumeController.inspect(deviceID: device.deviceID) {
            _ = bringingDown(now, to: record.afterLevel, output: device)
        }
    }
}
