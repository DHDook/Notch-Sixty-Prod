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
        allowsOutputGroups: Bool? = nil, lowerHighPass: HighPassConsent = .ask
    ) throws {
        let (compiled, target) = try target(
            for: arrangement, base: base, topologyPreset: topologyPreset,
            allowsOutputGroups: allowsOutputGroups ?? FeatureFlags().isEnabled(.multiDAC))
        // E39 S6g (G97): asked before the first write, so an unanswered question leaves everything as it was.
        let routing = groupRouting(compiled, arrangement: arrangement, previous: base.systemArrangement)
        if case .captured(let routing) = routing { try profiles.requireHighPassKept(by: routing, consent: lowerHighPass) }
        // Clearing the profile first keeps each validation true whichever way the bass switch moves. It also refuses before
        // anything is stored while the system's crossover is not loaded (E39 S6d, G68).
        try profiles.replaceSelectedSystemOutputDeviceProfile(nil)
        try profiles.replaceSelectedSystemBassManagement(target.bassManagement)
        if let profile = compiled.outputDeviceProfile {
            try profiles.replaceSelectedSystemOutputDeviceProfile(profile)
        }
        try profiles.replaceSelectedSystemArrangement(arrangement)
        try engine.applyStereoAlignment(compiled.stereoAlignment)
        if case .captured(let routing) = routing {
            try profiles.replaceSelectedSystemSpeakerRouting(routing, lowerHighPass: lowerHighPass)
        }
    }

    /// What `arrangement` compiles to and the system state with it, without writing anything. `apply` and the setup
    /// wizard's own setup change (E39 S6g) both start from it.
    static func target(
        for arrangement: SystemArrangement, base: PlaybackSystemState, topologyPreset: SystemSetupTopologyPreset,
        allowsOutputGroups: Bool
    ) throws -> (compiled: CompiledArrangement, state: PlaybackSystemState) {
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
        return (compiled, target)
    }

    /// E39 S4 (G3): an output of more than one device plays as a routed session, so the compiled routing goes to the
    /// engine here, after bass management was written with the switch the routing needs (on when it reads sub lanes), so
    /// the engine's "bass management must be on" refusal cannot fire. Leaving a group clears the routing the group
    /// compiled. A single-device arrangement never touches the routing, exactly as before E39.
    private static func groupRouting(
        _ compiled: CompiledArrangement, arrangement: SystemArrangement, previous: SystemArrangement?
    ) -> SetupPart<SpeakerRoutingConfiguration?> {
        if !arrangement.outputs.group.isSingleDevice { return .captured(compiled.speakerRouting) }
        return previous?.outputs.group.isSingleDevice == false ? .captured(nil) : .notCaptured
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
