import Foundation

// E38 I9 S29 (G124): the profile switches that apply a stored EQ (a content preset, a Playback System with its Bypass
// state, a configuration snapshot) design the EQ FIR off the main actor first, then run the unchanged synchronous apply,
// which hits the engine's caches. Same three steps as S24: gather (main actor), compute (`prepareEQFIRForApplyOffMain`,
// a detached core-backed design), commit (the synchronous apply, refused here when a newer request superseded this one).
//
// `ProductProfileController.selectContentPreset` is async since S30 (G127): it designs off the main actor like
// `ProductController.selectContentPreset`, which the toolbar, menu bar, remote and automation use.
//
// The launch restore (`restoreSelectedLayers`) and the Safe Launch recovery apply with no session, where nothing is
// designed (`applyStereoEQConfiguration` designs only for a running session), so they stay synchronous; the first start
// designs at the output's rate off main (`prepareEQFIRForNextStartOffMain`). The output-follow switch and the paused-output
// start design at the new output's rate before they apply and start (`AudioIOEngine.eqFollowDesignPlan`, S30 G127).
//
// Realtime impact: none (control plane, main actor; the design is a pure function on a detached task). Allocation: the
// tap arrays. Sample rates: the design key carries the session rate. Reset: a superseded request applies nothing.
/// E38 I9 S31 (G132): what a Playback System select did, from the call itself and never from shared state, which a
/// newer switch may already have changed.
enum SystemSwitchOutcome: Equatable, Sendable {
    case applied
    /// A newer switch replaced this one while it designed; nothing was applied by this call.
    case superseded
    case notFound
    /// Nothing the caller asked for was applied (a hardware-mapping safe-select or a failed apply); plain reason.
    case refused(String)
}

extension ProductProfileController {
    /// Designs, off the main actor, the FIRs that applying `content` and `system` would design on it. Either may be nil
    /// (what is running stays). A failed design is left to the synchronous apply, which reports it.
    func prepareEQDesignOffMain(content: ContentPresetState? = nil, system: PlaybackSystemState? = nil) async {
        // E38 S30 (G130): Bypass is what the pending Bypass requests will leave, so a request landing during the design
        // does not leave the design key (the FIR is wanted only when not bypassed) stale.
        var playback = system.map { $0.playback.applying(to: engine.playbackControlConfiguration) }
        if playback != nil { playback?.globalBypassed = engine.globalDSPBypassedAfterPending }
        await engine.prepareEQFIRForStateApplyOffMain(content: content?.stereoEQ, playback: playback)
    }

    /// `selectSystemProfile` with the FIR the switch needs (leaving Bypass designs the live EQ) designed off the main
    /// actor. A newer system switch made meanwhile supersedes this one. E38 S30 (G130): a Bypass request that landed
    /// while it designed can change what the switch will render (leaving Bypass wants the FIR), so the key is checked
    /// again just before the apply and the design repeated (at most `maxRedesigns` times, then the apply designs it).
    static let maxRedesigns = 3

    @discardableResult
    func selectSystemProfileOffMain(_ id: UUID) async -> SystemSwitchOutcome {
        guard let profile = systemProfiles.first(where: { $0.id == id }) else { return .notFound }
        guard hardwareMappingRequirement(for: id) == nil else {
            return selectSystemProfile(id)  // refused or safe-selected without an engine apply: nothing to design
        }
        systemSwitchRevision &+= 1
        let revision = systemSwitchRevision
        for _ in 0..<Self.maxRedesigns {
            await prepareEQDesignOffMain(system: profile.state)
            guard revision == systemSwitchRevision else { return .superseded }
            var landed = profile.state.playback.applying(to: engine.playbackControlConfiguration)
            landed.globalBypassed = engine.globalDSPBypassedAfterPending
            if !engine.eqFIRDesignNeeded(rendering: engine.renderStereoEQConfiguration, playback: landed) { break }
        }
        // E36 G67: with the Mac kept silent, a system saved for another output moves the Mac behind the holding tap.
        do {
            return try await SilentOutputChange.perform(
                to: outputASwitchWouldSelect(profile.state), engine: engine
            ) { selectSystemProfile(id) }
        } catch {
            noteSystemSwitchRefused(error.localizedDescription)
            return .refused(error.localizedDescription)
        }
    }

    /// The output a switch to `state` would select; nil when it keeps the one in use.
    func outputASwitchWouldSelect(_ state: PlaybackSystemState?) -> String? {
        guard let state, !ignoresAssociatedOutput() else { return nil }
        return outputToSelect(state)
    }

    /// The output the delete of the selected system would select, as `deleteSelectedSystemProfile` picks the next one.
    var outputADeleteWouldSelect: String? {
        outputASwitchWouldSelect(systemProfiles.first {
            $0.id != selectedSystemProfileID && hardwareMappingRequirement(for: $0.id) == nil
        }?.state)
    }
}
