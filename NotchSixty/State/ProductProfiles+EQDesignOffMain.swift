import Foundation

// E38 I9 S29 (G124): the profile switches that apply a stored EQ (a content preset, a Playback System with its Bypass
// state, a configuration snapshot) design the EQ FIR off the main actor first, then run the unchanged synchronous apply,
// which hits the engine's caches. Same three steps as S24: gather (main actor), compute (`prepareEQFIRForApplyOffMain`,
// a detached core-backed design), commit (the synchronous apply, refused here when a newer request superseded this one).
//
// The sync `ProductProfileController.selectContentPreset` has no production caller (the toolbar, menu bar, remote and
// automation use `ProductController.selectContentPreset`, off main since S24); it stays for tests.
//
// The launch restore (`restoreSelectedLayers`) and the Safe Launch recovery apply with no session, where nothing is
// designed (`applyStereoEQConfiguration` designs only for a running session), so they stay synchronous; the first start
// designs at the output's rate off main (`prepareEQFIRForNextStartOffMain`).
//
// Realtime impact: none (control plane, main actor; the design is a pure function on a detached task). Allocation: the
// tap arrays. Sample rates: the design key carries the session rate. Reset: a superseded request applies nothing.
extension ProductProfileController {
    /// Designs, off the main actor, the FIRs that applying `content` and `system` would design on it. Either may be nil
    /// (what is running stays). A failed design is left to the synchronous apply, which reports it.
    func prepareEQDesignOffMain(content: ContentPresetState? = nil, system: PlaybackSystemState? = nil) async {
        let playback = system.map { $0.playback.applying(to: engine.playbackControlConfiguration) }
        await engine.prepareEQFIRForStateApplyOffMain(content: content?.stereoEQ, playback: playback)
    }

    /// `selectSystemProfile` with the FIR the switch needs (leaving Bypass designs the live EQ) designed off the main
    /// actor. A newer system switch made meanwhile supersedes this one.
    func selectSystemProfileOffMain(_ id: UUID) async {
        guard let profile = systemProfiles.first(where: { $0.id == id }) else { return }
        guard hardwareMappingRequirement(for: id) == nil else {
            selectSystemProfile(id)  // refused or safe-selected without an engine apply: nothing to design
            return
        }
        systemSwitchRevision &+= 1
        let revision = systemSwitchRevision
        await prepareEQDesignOffMain(system: profile.state)
        guard revision == systemSwitchRevision else { return }
        selectSystemProfile(id)
    }
}
