import Foundation

// E31 S6: the apply half of a configuration snapshot restore. Control plane, main actor. E31 S7 (G18): it uses the
// profile switch's own setter order (`applySystemEngineState`, `applyContentState` in ProductProfiles.swift), so a
// restore and a Playback System switch can never drift apart (the E35 3D sound settings, for example, follow both).
// Every setter is the validated one, so each publish takes the normal rebuild-with-fade path. Nothing here reads or
// sets an arm.

extension ProductProfileController {
    /// System first, then content; both are put back if either refuses. Never changes the stored profiles.
    func applyConfigurationSnapshot(content: ContentPresetState, system: PlaybackSystemState) throws {
        let previousSystem = captureSystemState()
        let previousContent = captureContentState()
        do {
            try applySystemEngineState(system)
            try applyContentState(content)
            clearError()
        } catch {
            try? applySystemEngineState(previousSystem, bestEffort: true)
            try? applyContentState(previousContent)
            throw error
        }
    }
}
