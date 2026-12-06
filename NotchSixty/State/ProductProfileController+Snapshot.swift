import Foundation

// E31 S6: the apply half of a configuration snapshot restore. Control plane, main actor. This repeats the engine setter
// order of `ProductProfileController.applySystemState` (private, in ProductProfiles.swift, which another open PR is
// editing); G18 folds the two back into one when that PR has merged. Every setter is the validated one the profile
// switch uses, so each publish takes the normal rebuild-with-fade path. Nothing here reads or sets an arm.

extension ProductProfileController {
    /// System first, then content; both are put back if either refuses. Never changes the stored profiles.
    func applyConfigurationSnapshot(content: ContentPresetState, system: PlaybackSystemState) throws {
        let previousSystem = captureSystemState()
        let previousContent = captureContentState()
        do {
            try applySnapshotSystem(system)
            try applySnapshotContent(content)
            clearError()
        } catch {
            try? applySnapshotSystem(previousSystem)
            try? applySnapshotContent(previousContent)
            throw error
        }
    }

    private func applySnapshotContent(_ state: ContentPresetState) throws {
        let previous = captureContentState()
        do {
            try applyContentStateWithoutAudioUnitRack(state)
            try audioUnitHost.replaceRackConfiguration(state.audioUnitRack)
        } catch {
            try? applyContentStateWithoutAudioUnitRack(previous)
            try? audioUnitHost.replaceRackConfiguration(previous.audioUnitRack)
            throw error
        }
    }

    private func applySnapshotSystem(_ state: PlaybackSystemState) throws {
        if state.outputRouting?.enabled == true, state.outputDeviceProfile?.enabled == true {
            throw OutputDeviceProfileError.legacyPhysicalRoutingConflict
        }
        if state.headphoneDeviceProfile?.enabled == true {
            if state.outputRouting?.enabled == true { throw HeadphoneDeviceProfileError.legacyPhysicalRoutingConflict }
            if state.outputDeviceProfile?.enabled == true { throw HeadphoneDeviceProfileError.speakerProfileConflict }
        }
        if let outputDeviceProfile = state.outputDeviceProfile, outputDeviceProfile.enabled {
            try outputDeviceProfile.validateStructure(bassManagementEnabled: state.bassManagement.enabled)
        }
        let playback = state.playback.applying(to: engine.playbackControlConfiguration)
        let gain = state.composingGain(over: engine.gainConfiguration)
        try engine.replaceHeadphoneDeviceProfileConfiguration(nil)
        try engine.replaceOutputDeviceProfileConfiguration(nil)
        try engine.replaceMultiOutputRoutingConfiguration(state.outputRouting)
        try engine.replaceSpeakerDriverProcessingConfiguration(
            state.speakerDriverProcessing ?? SpeakerDriverProcessingConfiguration())
        try engine.replacePlaybackControlConfiguration(playback)
        try engine.replaceBassManagementConfiguration(state.bassManagement)
        try engine.replaceOutputDeviceProfileConfiguration(state.outputDeviceProfile)
        try engine.replaceGainConfiguration(gain)
        try engine.replaceRoomCorrectionConfiguration(state.roomCorrection)
        try engine.replaceSpeakerIRConfiguration(state.speakerIR)
        try engine.replaceHeadphoneDeviceProfileConfiguration(state.headphoneDeviceProfile)
        try applySnapshotArrangement(state)
    }

    private func applySnapshotArrangement(_ state: PlaybackSystemState) throws {
        let detected = Int(engine.selectedOutputDevice?.outputChannelCount ?? 0)
        guard let arrangement = SystemArrangementMigration.migrated(state, detectedChannelCount: detected)
            .systemArrangement else {
            try engine.applyStereoAlignment(nil)
            try engine.applyProgramFoldDown(nil)
            return
        }
        let compiled: CompiledArrangement
        switch SystemArrangementCompiler.compile(arrangement, preserving: state.outputDeviceProfile) {
        case .success(let value): compiled = value
        case .failure(let issue): throw issue
        }
        try engine.applyStereoAlignment(compiled.stereoAlignment)
        let plan = arrangement.foldDown.flatMap { ProgramFoldDownPlan(layout: arrangement.layout, foldDown: $0) }
        try engine.applyProgramFoldDown(plan)
    }
}
