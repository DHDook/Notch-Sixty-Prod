import Foundation

// E30 S5: each Playback System remembers its volume (Settings, off by default). Only a switch to another system restores
// one: launch, relaunch after a crash, undo, a snapshot or backup restore, Start and output changes never do. The volume is
// kept outside the profile, so exporting, copying or restoring a profile never carries a level. The limit and the crash
// gate apply through the ordinary volume path.
extension ProductProfileController {
    private var volumeSafety: VolumeSafetyState { engine.volumeSafety }

    /// Stores the volume playing now for the selected system. Runs before a switch touches the engine or its output.
    func rememberSystemVolume() {
        guard volumeSafety.isEnabled else { return }
        volumeSafety.switchToUndo = nil
        guard volumeSafety.remembersVolumePerSystem, let id = selectedSystemProfileID, let now = engine.currentSystemVolume else { return }
        let existing = Set(systemProfileIDs.map(\.uuidString))
        var volumes = volumeSafety.systemVolumes.filter { existing.contains($0.key) }
        if let undone = volumeSafety.undoneSystem, undone.id == id, undone.playing == now {} else { volumes[id.uuidString] = now }
        volumeSafety.setSystemVolumes(volumes)
    }

    /// After a switch from `previous` has applied. Choosing the same system again keeps the volume, and so does a switch
    /// whose crossover cannot run. The switch itself stands if the volume cannot be set; the engine shows the reason.
    func restoreSystemVolume(switchingFrom previous: UUID?) {
        guard volumeSafety.isEnabled, volumeSafety.remembersVolumePerSystem,
              let id = selectedSystemProfileID, id != previous, storedCrossoverBlock == nil,
              let record = volumeSafety.systemVolumes[id.uuidString], let before = engine.currentSystemVolume else { return }
        do {
            guard try engine.restoreSystemVolume(record) else { return }
        } catch {
            engine.setLastError(error.localizedDescription)
            return
        }
        // Stopped: whatever starts playback next may be refused, and then the volume must be as it was.
        if engine.lifecycleState == .idle, let restored = engine.currentSystemVolume {
            volumeSafety.switchToUndo = (before, restored)
        }
    }

    /// Playback did not start after the switch: a louder volume it restored goes back, unless it has been changed since. A
    /// quieter one stays: this never raises the level.
    func undoSystemVolumeAfterRefusedStart() {
        guard let change = volumeSafety.switchToUndo else { return }
        volumeSafety.switchToUndo = nil
        guard change.before.level < change.restored.level, engine.currentSystemVolume == change.restored else { return }
        _ = try? engine.restoreSystemVolume(change.before)
        if let id = selectedSystemProfileID, let playing = engine.currentSystemVolume {
            volumeSafety.undoneSystem = (id, playing)
        }
    }

    func systemVolumeSwitchStarted() { volumeSafety.switchToUndo = nil }
}
