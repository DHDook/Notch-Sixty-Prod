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
        let groups = allowsOutputGroups ?? FeatureFlags().isEnabled(.multiDAC)
        let (compiled, target) = try target(
            for: arrangement, base: base, topologyPreset: topologyPreset, allowsOutputGroups: groups)
        // E39 S6g (G97): refused before the first write. An arrangement never lowers a kept high-pass, it only removes one,
        // and that is confirmed in the routing editor alone.
        let routing = groupRouting(compiled, arrangement: arrangement, previous: base.systemArrangement)
        if groups, case .captured(let routing) = routing { try profiles.requireHighPassKept(by: routing, consent: .ask) }
        // E38 S52 (G203): the writes are one graph publish and one roll back, so a later refusal leaves neither a new
        // crossover with the earlier arrangement nor the reverse.
        let earlier = profiles.captureSystemState()
        let alignment = engine.appliedStereoAlignment
        func rollBack() {
            putBack(earlier, alignment: alignment, routingWritten: routing.isCaptured, profiles: profiles, engine: engine)
        }
        do {
            try engine.batchingGraphPublishes {
                do {
                    try write(compiled, target: target, arrangement: arrangement, routing: routing,
                              profiles: profiles, engine: engine)
                } catch {
                    rollBack()  // in the same batch, so the partial change is never heard
                    throw error
                }
            }
        } catch {
            try? engine.batchingGraphPublishes { rollBack() }  // the publish at the end was refused
            throw error
        }
    }

    private static func write(
        _ compiled: CompiledArrangement, target: PlaybackSystemState, arrangement: SystemArrangement,
        routing: SetupPart<SpeakerRoutingConfiguration?>, profiles: ProductProfileController, engine: AudioIOEngine
    ) throws {
        // Clearing the profile first keeps each validation true whichever way the bass switch moves. It also refuses before
        // anything is stored while the system's crossover is not loaded (E39 S6d, G68).
        // E38 S51: the layout that plays stays in place; at most its speakers' trims change, live.
        if !engine.takesLiveSpeakerTrims(from: compiled.outputDeviceProfile) {
            try profiles.replaceSelectedSystemOutputDeviceProfile(nil)
        }
        try profiles.replaceSelectedSystemBassManagement(target.bassManagement)
        if let profile = compiled.outputDeviceProfile {
            try profiles.replaceSelectedSystemOutputDeviceProfile(profile)
        }
        try profiles.replaceSelectedSystemArrangement(arrangement)
        try engine.applyStereoAlignment(compiled.stereoAlignment)
        if case .captured(let routing) = routing {
            try profiles.replaceSelectedSystemSpeakerRouting(routing)
        }
    }

    /// Puts back what `write` changed, part by part; a part that did not change is not written again.
    private static func putBack(
        _ earlier: PlaybackSystemState, alignment: StereoBassAlignment?, routingWritten: Bool,
        profiles: ProductProfileController, engine: AudioIOEngine
    ) {
        let now = profiles.captureSystemState()
        let profileMoved = now.outputDeviceProfile != earlier.outputDeviceProfile
        let bassMoved = now.bassManagement != earlier.bassManagement
        if (profileMoved || bassMoved), !engine.takesLiveSpeakerTrims(from: earlier.outputDeviceProfile) {
            try? profiles.replaceSelectedSystemOutputDeviceProfile(nil)
        }
        if bassMoved { try? profiles.replaceSelectedSystemBassManagement(earlier.bassManagement) }
        if profileMoved { try? profiles.replaceSelectedSystemOutputDeviceProfile(earlier.outputDeviceProfile) }
        if now.systemArrangement != earlier.systemArrangement {
            try? profiles.replaceSelectedSystemArrangement(earlier.systemArrangement)
        }
        if engine.appliedStereoAlignment != alignment { try? engine.applyStereoAlignment(alignment) }
        if routingWritten, now.speakerRouting != earlier.speakerRouting {
            try? profiles.replaceSelectedSystemSpeakerRouting(earlier.speakerRouting, lowerHighPass: .goingBack)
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
            topologyPreset.writeCrossover(to: &target.bassManagement)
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
