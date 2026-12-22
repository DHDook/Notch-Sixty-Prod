import Foundation

// E12 S16 (G17): the one place a chosen arrangement is compiled and written. The setup wizard and the Speakers tab
// editor both call it, so there is no second implementation. Control plane only (main actor); nothing runs on an
// audio thread. Throws a user-readable reason when the arrangement cannot be used.

@MainActor
enum SystemArrangementApplier {
    /// Compiles `arrangement` and writes it: the output device profile, bass management, the stored arrangement and
    /// the stereo session's mono-bass and feed calibration. `base` is the system state the compile starts from.
    static func apply(
        _ arrangement: SystemArrangement, base: PlaybackSystemState, topologyPreset: SystemSetupTopologyPreset,
        profiles: ProductProfileController, engine: AudioIOEngine,
        allowsOutputGroups: Bool? = nil
    ) throws {
        let allowsOutputGroups = allowsOutputGroups ?? FeatureFlags().isEnabled(.multiDAC)
        let compiled: CompiledArrangement
        switch SystemArrangementCompiler.compile(
            arrangement, preserving: base.outputDeviceProfile, allowsOutputGroups: allowsOutputGroups) {
        case .success(let value): compiled = value
        case .failure(let issue):
            throw SystemSetupFlowModel.SystemSetupApplyError(issue.errorDescription ?? "This arrangement cannot be used.")
        }
        var target = base
        if compiled.bassManagementEnabled {
            target.bassManagement.frequencyHz = min(
                max(topologyPreset.crossoverHz, SystemSetupTopologyPreset.crossoverRangeHz.lowerBound),
                SystemSetupTopologyPreset.crossoverRangeHz.upperBound)
            target.bassManagement.topology = topologyPreset.slope
            topologyPreset.phase.write(to: &target.bassManagement)
        }
        target = compiled.apply(to: target)
        // Clearing the profile first keeps each validation true whichever way the bass switch moves.
        try profiles.replaceSelectedSystemOutputDeviceProfile(nil)
        try profiles.replaceSelectedSystemBassManagement(target.bassManagement)
        if let profile = compiled.outputDeviceProfile {
            try profiles.replaceSelectedSystemOutputDeviceProfile(profile)
        }
        // The arrangement playing now, not only `base`: a group applied earlier in the same setup is left too (G28).
        let playedGroup = [base.systemArrangement, profiles.selectedSystemProfile?.state.systemArrangement]
            .contains { $0?.outputs.group.isSingleDevice == false }
        try profiles.replaceSelectedSystemArrangement(arrangement)
        try engine.applyStereoAlignment(compiled.stereoAlignment)
        try applyGroupRouting(compiled, group: arrangement.outputs.group, leavesGroup: playedGroup, engine: engine)
    }

    /// E39 S4 (G3): an output of more than one device plays as a routed session, so the compiled routing goes to the
    /// engine here, after bass management was written with the switch the routing needs (on when it reads sub lanes), so
    /// the engine's "bass management must be on" refusal cannot fire. Leaving a group clears the routing the group
    /// compiled. A system whose arrangement never had a group keeps its own routing, exactly as before E39.
    /// The group is published with it (S6b, G28), so the transport and measurement never keep a device that was removed.
    private static func applyGroupRouting(
        _ compiled: CompiledArrangement, group: OutputGroup, leavesGroup: Bool, engine: AudioIOEngine
    ) throws {
        let previousGroup = engine.recovery.publishedOutputGroup
        engine.setOutputGroup(group)
        do {
            if !group.isSingleDevice {
                try engine.replaceSpeakerRoutingConfiguration(compiled.speakerRouting)
            } else if leavesGroup {
                try engine.replaceSpeakerRoutingConfiguration(nil)
            }
        } catch {
            engine.setOutputGroup(previousGroup)
            throw error
        }
    }

    /// The arrangement with `edit` applied to its stereo alignment, validated by the compiler, stored and sent to the
    /// engine. Rolls the stored arrangement back when the compiler or the engine refuses.
    static func editStereoAlignment(
        of arrangement: SystemArrangement, _ edit: (inout StereoBassAlignment) -> Void,
        profiles: ProductProfileController, engine: AudioIOEngine,
        allowsOutputGroups: Bool? = nil
    ) throws -> SystemArrangement {
        let allowsOutputGroups = allowsOutputGroups ?? FeatureFlags().isEnabled(.multiDAC)
        var updated = arrangement
        var alignment = updated.stereoAlignment ?? StereoBassAlignment()
        edit(&alignment)
        updated.stereoAlignment = alignment
        let compiled: CompiledArrangement
        switch SystemArrangementCompiler.compile(updated, preserving: nil, allowsOutputGroups: allowsOutputGroups) {
        case .success(let value): compiled = value
        case .failure(let issue):
            throw SystemSetupFlowModel.SystemSetupApplyError(issue.errorDescription ?? "This arrangement cannot be used.")
        }
        try profiles.replaceSelectedSystemArrangement(updated)
        do { try engine.applyStereoAlignment(compiled.stereoAlignment) } catch {
            try? profiles.replaceSelectedSystemArrangement(arrangement)
            throw error
        }
        return updated
    }
}
