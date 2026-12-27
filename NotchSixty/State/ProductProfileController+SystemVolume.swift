import Foundation

// E30 S5: each Playback System remembers its volume (Settings, off by default). Only a switch to another system restores
// one: launch, relaunch after a crash, undo, a snapshot or backup restore, Start and output changes never do. The volume is
// kept outside the profile, so exporting, copying or restoring a profile never carries a level. The limit applies
// through the ordinary volume path.
extension ProductProfileController {
    private var volumeSafety: VolumeSafetyState { engine.volumeSafety }

    /// Stores the volume playing now for the selected system. Runs before a switch touches the engine or its output.
    func rememberSystemVolume() {
        guard volumeSafety.isEnabled else { return }
        if let change = volumeSafety.switchToUndo, engine.currentSystemVolume?.outputUID != change.restored.outputUID {
            takeBackOnReturn(change)
        }
        volumeSafety.switchToUndo = nil
        guard volumeSafety.remembersVolumePerSystem, let id = selectedSystemProfileID, let now = engine.currentSystemVolume,
              volumeSafety.returnsToUndo[now.outputUID] == nil else { return }  // G24: nobody chose the level it is still at
        let existing = Set(systemProfileIDs.map(\.uuidString))
        var volumes = volumeSafety.systemVolumes.filter { existing.contains($0.key) }
        if let undone = volumeSafety.undoneSystems[now.outputUID], undone.id == id, undone.playing.matches(now) {} else { volumes[id.uuidString] = now }
        volumeSafety.setSystemVolumes(volumes)
    }

    /// After a switch from `previous` has applied. Choosing the same system again keeps the volume, and so does a switch
    /// whose crossover cannot run. The switch itself stands if the volume cannot be set; the engine shows the reason.
    func restoreSystemVolume(switchingFrom previous: UUID?) {
        guard volumeSafety.isEnabled, volumeSafety.remembersVolumePerSystem,
              let id = selectedSystemProfileID, id != previous, storedCrossoverBlock == nil,
              let record = volumeSafety.systemVolumes[id.uuidString], var before = engine.currentSystemVolume else { return }
        // A louder volume that still has to come down is not what a refused start goes back to (G24).
        if let owed = volumeSafety.returnsToUndo[before.outputUID]?.target { before.level = min(before.level, owed) }
        do {
            guard try engine.restoreSystemVolume(record) else {
                // G58: Follow left a louder volume unrestored; the quieter one playing is not remembered in its place.
                if volumeSafety.isFollowingOutput, record.outputUID == before.outputUID, record.level > before.level {
                    volumeSafety.undoneSystems[before.outputUID] = (id, before)
                }
                return
            }
        } catch {
            engine.setLastError(error.localizedDescription)
            return
        }
        // Stopped: whatever starts playback next may be refused, and then the volume must be as it was.
        if engine.lifecycleState == .idle, let restored = engine.currentSystemVolume {
            volumeSafety.switchToUndo = .init(before: before, restored: restored, reported: engine.reportedSystemVolume ?? restored)
        }
    }

    /// Playback did not start after the switch: a louder volume it restored goes back, unless it has been changed since. A
    /// quieter one stays: this never raises the level.
    func undoSystemVolumeAfterRefusedStart() {
        guard let change = volumeSafety.switchToUndo else { return }
        volumeSafety.switchToUndo = nil
        guard change.before.level < change.restored.level else { return }
        guard let now = engine.currentSystemVolume, now.outputUID == change.restored.outputUID else { return takeBackOnReturn(change) }
        guard change.stands(at: now), change.before.level < now.level else { return }
        let reason = engine.volumeSafetyMessageShown ? nil : engine.lastErrorDescription
        if change.restored.controlMode == MasterVolumeControlMode.device.rawValue {
            // Written and read back as for an output that returns, so a device that refuses is reported (G24).
            takeBackOnReturn(change)
            try? engine.synchronizeMasterVolumeFromSelectedDevice()
        } else {
            _ = try? engine.restoreSystemVolume(change.before)
        }
        // The volume path clears the message on success; the reason for the refused start stays on show (G27).
        if engine.lastErrorDescription == nil, let reason { engine.setLastError(reason) }
        if volumeSafety.returnsToUndo[now.outputUID] == nil, let id = selectedSystemProfileID, let playing = engine.currentSystemVolume {
            volumeSafety.undoneSystems[playing.outputUID] = (id, playing)
        }
    }

    /// The output of `change` has gone, or another one is selected by now, so its louder volume cannot be put back yet (G24).
    /// A volume of its own is lowered when the output returns; a software volume is lowered where it is stored.
    private func takeBackOnReturn(_ change: VolumeSafetyState.VolumeSwitch) {
        guard change.before.level < change.restored.level, let id = selectedSystemProfileID else { return }
        if change.restored.controlMode == MasterVolumeControlMode.device.rawValue {
            engine.oweReturn(of: change.restored.outputUID, change: change, systemID: id)
        } else if engine.lowerStoredSoftwareVolume(change) {
            volumeSafety.undoneSystems[change.before.outputUID] = (id, change.before)
        }
    }

    func systemVolumeSwitchStarted() { volumeSafety.switchToUndo = nil }
}
