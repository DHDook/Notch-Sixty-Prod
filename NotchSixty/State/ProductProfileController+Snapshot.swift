import Foundation

// E31 S6: the apply half of a configuration snapshot restore. Control plane, main actor. E31 S7 (G18): it uses the
// profile switch's own setter order (`applySystemEngineState`, `applyContentState` in ProductProfiles.swift), so a
// restore and a Playback System switch can never drift apart (the E35 3D sound settings, for example, follow both).
// Every setter is the validated one; S7 part 2b (G28) batches their publishes into one faded publish. Nothing here reads
// or sets an arm.

extension ProductProfileController {
    /// System first, then content; both are put back if either refuses. Never changes the stored profiles.
    /// E31 S7 part 2b (G28): the whole restore, and a refusal's rollback, is one batch, so the graph moves once, as a
    /// crossfade from the running configuration to the restored one. A batch whose publish fails leaves the old graph
    /// rendering; the previous state is then put back, which publishes nothing.
    func applyConfigurationSnapshot(content: ContentPresetState, system: PlaybackSystemState) throws {
        let previousSystem = captureSystemState()
        let previousContent = captureContentState()
        func rollBack() {
            _ = try? applySystemEngineState(previousSystem, bestEffort: true)
            try? applyContentState(previousContent)
        }
        do {
            try engine.batchingGraphPublishes {
                do {
                    try applySystemEngineState(system)
                    try applyContentState(content)
                } catch {
                    rollBack()
                    throw error
                }
            }
            clearError()
        } catch let failure as GraphPublishBatchFailure {
            try? engine.batchingGraphPublishes { rollBack() }
            throw failure
        }
    }
}
