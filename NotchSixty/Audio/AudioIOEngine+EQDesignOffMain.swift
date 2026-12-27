import Foundation

// E38 I9 S24 (G90): the EQ FIR design off the main actor on the engine's apply paths.
//
// Every engine path that publishes the EQ FIR (the stereo kernel's convolver program, or the unified graph's FIR by
// generation) takes its taps from `EQFIRProgramCache`; on a miss the synchronous path designs them on the main actor,
// which at 192-384 kHz or a long linear-phase length stalls the UI. The S22 pattern applies: gather on the main actor
// (what will be rendered, at which rate), compute off it (`prepareEQFIRDesignOffMain`, a detached task running the
// core-backed designer), commit on the main actor (the unchanged synchronous apply, which now hits the cache). A
// request carries a revision (`eqOffMain.token` for anything that replaces the stored EQ, `eqOffMain.playbackToken`
// for Bypass); a newer request made while it designed supersedes it, so a stale design never lands over a newer one.
//
// Realtime impact: none. Nothing here runs on, or is reachable from, an audio callback; the render path sees only the
// immutable snapshot the synchronous apply publishes, exactly as before. Allocation: the tap arrays, on the detached
// task. Synchronisation: none beyond the main actor (the cache is main-actor state; the design is a pure function of
// its inputs). Latency: unchanged (the declared latency rides with the taps). Sample rates: the design key includes the
// rate, so a design at the wrong rate is never used; every standard rate to 384 kHz. Channels: the stereo (or Mid/Side)
// tap pair, and a wide session's group lists through `prepareEQGroupFIRsOffMain`. Reset: a superseded request applies
// nothing; its design may stay cached (keyed by content, so it can never be used for anything else).
extension AudioIOEngine {
    /// The rate the running session designs its EQ FIR at; nil with no session.
    var eqFIRSessionSampleRate: Double? {
        transportSession?.outputFormat.sampleRate
            ?? nChannelTransportSession?.outputFormat.sampleRate
            ?? binauralHeadphoneTransportSession?.outputFormat.sampleRate
    }

    /// Designs run on the main actor by the synchronous apply paths (a cache miss). Tests read it.
    var eqFIRSyncDesignCount: Int { eqFIRCache.syncDesignCount }

    /// Designs, off the main actor, the EQ FIR (and a wide session's group FIRs) that a synchronous apply rendering
    /// `rendered` with `playback` (default: the current playback settings) would design, so that apply hits the caches.
    /// A no-op with no session, with nothing to design, or with the design already cached.
    func prepareEQFIRForApplyOffMain(
        rendering rendered: StereoEQConfiguration, playback: PlaybackControlConfiguration? = nil
    ) async throws {
        guard FIRUpdatePolicy.shouldPrepareEQFIR(stereoEQ: rendered, playback: playback ?? playbackControlConfiguration),
              let rate = eqFIRSessionSampleRate else { return }
        try await prepareEQFIRDesignOffMain(rendered, sampleRate: rate)
        try await prepareEQGroupFIRsOffMain(rendered)
    }

    /// True when a synchronous apply rendering `rendered` would design its FIR on the main actor now: a session runs, the
    /// policy wants a FIR and it is not cached. Callers with a synchronous entry point (Listen, a held key) use it to take
    /// the off-main path only on a miss, so a cache hit still applies at once.
    func eqFIRDesignNeeded(rendering rendered: StereoEQConfiguration, playback: PlaybackControlConfiguration? = nil) -> Bool {
        guard FIRUpdatePolicy.shouldPrepareEQFIR(stereoEQ: rendered, playback: playback ?? playbackControlConfiguration),
              let rate = eqFIRSessionSampleRate else { return false }
        return !eqFIRCache.hasDesign(EQFIRProgramKey(rendered, sampleRate: rate))
    }

    /// E38 S29 (G124): designs, off the main actor, the FIRs the stored EQ will need once a profile switch, a launch or
    /// snapshot restore, or a preset select applies `content` and `system` (either may be nil: what is running stays).
    /// The rendered EQ is the content's (a content apply ends any Listen first) or the live one; the playback settings
    /// are the system's (leaving Bypass needs the live EQ's FIR). A design failure is left to the synchronous apply,
    /// which reports it. A no-op with no session (nothing is designed then).
    func prepareEQFIRForStateApplyOffMain(content: StereoEQConfiguration?, playback: PlaybackControlConfiguration?) async {
        try? await prepareEQFIRForApplyOffMain(rendering: content ?? renderStereoEQConfiguration, playback: playback)
    }

    // MARK: Requests that replace the stored EQ

    /// Starts a request that will replace the stored EQ: supersedes every earlier one. With `editBase`, later off-main
    /// edits build on it (`eqEditBase`); a request that changes more than the EQ (a preset, an import) passes nil, so an
    /// edit made while it designs builds on the stored EQ and wins whole. Returns the request's revision.
    func beginEQOffMainRequest(editBase: StereoEQConfiguration?) -> Int {
        eqOffMain.token &+= 1
        eqOffMain.pending = editBase
        return eqOffMain.token
    }

    /// False once a newer request started: the caller must then apply nothing.
    func isCurrentEQOffMainRequest(_ revision: Int) -> Bool { revision == eqOffMain.token }

    /// Ends a request; the pending base is cleared only by the newest one.
    func endEQOffMainRequest(_ revision: Int) {
        if revision == eqOffMain.token { eqOffMain.pending = nil }
    }

    /// Runs `apply` (a synchronous apply that stores `stored`: an undo step, an A/B slot, a fitted or pasted band set, an
    /// import, a content A/B side) after the FIR it renders (`rendering`, default `stored` through the active audition)
    /// was designed off the main actor. Returns false, having applied nothing, when a newer request superseded this one
    /// while it designed. A design failure throws before anything is applied. `eqOnly` false: `apply` changes more than
    /// the EQ, so later edits do not build on `stored` (see `beginEQOffMainRequest`).
    @discardableResult
    func applyAfterEQDesignOffMain(
        storing stored: StereoEQConfiguration, rendering: StereoEQConfiguration? = nil, eqOnly: Bool = true,
        _ apply: () throws -> Void
    ) async throws -> Bool {
        let revision = beginEQOffMainRequest(editBase: eqOnly ? stored : nil)
        defer { endEQOffMainRequest(revision) }
        try await prepareEQFIRForApplyOffMain(rendering: rendering ?? (eqAudition.map { stored.auditioned($0) } ?? stored))
        guard isCurrentEQOffMainRequest(revision) else { return false }
        try apply()
        return true
    }

    // MARK: Bypass

    /// What Bypass will be once every pending Bypass request lands.
    var globalDSPBypassedAfterPending: Bool { eqOffMain.pendingBypass ?? playbackControlConfiguration.globalBypassed }

    /// `setGlobalDSPBypassed` with the EQ FIR design off the main actor: leaving Bypass designs the live EQ's FIR when
    /// it was changed while bypassed. A newer Bypass request supersedes this one (it then applies nothing).
    func setGlobalDSPBypassedOffMain(_ bypassed: Bool) async throws {
        eqOffMain.playbackToken &+= 1
        let revision = eqOffMain.playbackToken
        eqOffMain.pendingBypass = bypassed
        defer { if revision == eqOffMain.playbackToken { eqOffMain.pendingBypass = nil } }
        var playback = playbackControlConfiguration
        playback.globalBypassed = bypassed
        try await prepareEQFIRForApplyOffMain(rendering: renderStereoEQConfiguration, playback: playback)
        guard revision == eqOffMain.playbackToken else { return }
        try setGlobalDSPBypassed(bypassed)
    }

    /// The Bypass button and menu command: flips what Bypass will be after any pending request.
    func toggleGlobalDSPBypassOffMain() async throws {
        try await setGlobalDSPBypassedOffMain(!globalDSPBypassedAfterPending)
    }

    // MARK: Session start and rebuilds

    /// The wide layout the next session build would run the group FIRs for: the running N-channel session's, else the one
    /// the build would make from the current settings (`eqGroupShapeForBuild`). Nil for a stereo or binaural build
    /// (group lists are ignored there).
    var eqGroupShapeForNextBuild: UnifiedGraphLayoutShape? {
        if let session = nChannelTransportSession {
            let shape = UnifiedGraphLayoutShape(roles: session.routePlan.programLayout.roles)
            return (shape?.laneCount ?? 0) > 2 ? shape : nil
        }
        guard let output = selectedOutputDevice, output.nominalSampleRate > 0 else { return nil }
        return eqGroupShapeForBuild(
            output: output, headphone: headphoneDeviceProfileConfiguration, routing: speakerRoutingConfiguration,
            profile: outputDeviceProfileConfiguration, bassManagementEnabled: bassManagementConfiguration.enabled)
    }

    /// E38 S30 (G128): the wide layout `buildTransport` would run on `output` with these settings, from the same route plan
    /// it builds (the headphone, routed and Output Device Profile branches in that order), not an approximation from the
    /// profile layout. Nil when the build is stereo or binaural, or the plan is refused (the start then reports it).
    func eqGroupShapeForBuild(
        output: AudioOutputDevice, headphone: HeadphoneDeviceProfileConfiguration?, routing: SpeakerRoutingConfiguration?,
        profile: OutputDeviceProfileConfiguration?, bassManagementEnabled: Bool
    ) -> UnifiedGraphLayoutShape? {
        if headphone?.enabled == true { return nil }
        let plan: LiveNChannelOutputRoutePlan?
        if let routing, routing.enabled {
            plan = try? routing.makeLivePlan(
                programLayout: routing.playedLayout(profile: profile), availableDevices: outputDevices,
                sampleRate: output.nominalSampleRate, selectedOutputUID: output.uid,
                bassManagementEnabled: routing.subwooferSourceCount > 0,
                allowsSilentReference: activeOutputGroup != nil)
        } else if let profile, profile.enabled {
            plan = try? profile.makeLivePlan(
                availableDevices: outputDevices, sampleRate: output.nominalSampleRate, selectedOutputUID: output.uid,
                bassManagementEnabled: bassManagementEnabled)
        } else {
            plan = nil
        }
        guard let roles = plan?.programLayout.roles, let shape = UnifiedGraphLayoutShape(roles: roles),
              shape.laneCount > 2 else { return nil }
        return shape
    }

    /// E38 S29 (G125): the wide layout whose group lane FIRs the next build at `rate` would design on the main actor, or
    /// nil when it needs none (stereo build, mixed phase or bypassed EQ, no group lists, Bypass on).
    func eqGroupDesignPendingForNextBuild() -> UnifiedGraphLayoutShape? {
        let rendered = renderStereoEQConfiguration
        guard rendered.phaseMode == .linearPhase, !rendered.bypassed, rendered.hasGroupBandLists,
              !FIRUpdatePolicy.isRawBypassed(playbackControlConfiguration) else { return nil }
        return eqGroupShapeForNextBuild
    }

    /// The rate the next session build runs at: the selected output's. `refreshing` re-reads the device list first.
    private func nextBuildRate(refreshing: Bool) -> Double? {
        if refreshing { _ = try? refreshOutputDevices() }
        guard let rate = selectedOutputDevice?.nominalSampleRate, rate > 0 else { return nil }
        return rate
    }

    /// The live EQ's FIR the next session build at the selected output's rate would design on the main actor, or nil
    /// when it needs none or it is cached. `refreshing` re-reads the device list first (the rate may have changed).
    func eqFIRDesignPendingForNextBuild(refreshing: Bool) -> (rendered: StereoEQConfiguration, sampleRate: Double)? {
        let rendered = renderStereoEQConfiguration
        guard FIRUpdatePolicy.shouldPrepareEQFIR(stereoEQ: rendered, playback: playbackControlConfiguration) else { return nil }
        guard let rate = nextBuildRate(refreshing: refreshing),
              !eqFIRCache.hasDesign(EQFIRProgramKey(rendered, sampleRate: rate)) else { return nil }
        return (rendered, rate)
    }

    /// Before a user start (`ProductController`): designs the live EQ's FIR, and a wide build's group FIRs, at the
    /// selected output's rate off the main actor, so the synchronous start hits the caches. A failed design is left to
    /// the start, which reports it.
    func prepareEQFIRForNextStartOffMain() async {
        if let pending = eqFIRDesignPendingForNextBuild(refreshing: false) {
            try? await prepareEQFIRDesignOffMain(pending.rendered, sampleRate: pending.sampleRate)
        }
        if let shape = eqGroupDesignPendingForNextBuild(), let rate = nextBuildRate(refreshing: false) {
            try? await prepareEQGroupFIRsOffMain(renderStereoEQConfiguration, shape: shape, sampleRate: rate)
        }
    }

    /// Runs `rebuild` (a session build on the main actor: a rate change, an output recovery) after an output group's
    /// member rates were set (E39 G14) and the live EQ's FIR, and a wide build's group FIRs, at the selected output's
    /// rate were designed, both off the main actor. With neither to do it runs at once, as before, and returns nil.
    /// Otherwise it returns the task; `stillWanted` is checked after each step, and false drops the rebuild (a stop or a
    /// newer request took over). The device list is read first (`refreshOutputDevices`, which the rebuild itself
    /// repeats; it changes no selection). If the rate or the EQ changes again during the design, the rebuild misses the
    /// cache and designs on the main actor, as it did before this slice: correct, only not off main.
    @discardableResult
    func rebuildAfterEQFIRDesignOffMain(
        stillWanted: @escaping @MainActor () -> Bool, _ rebuild: @escaping @MainActor () -> Void
    ) -> Task<Void, Never>? {
        var pending = eqFIRDesignPendingForNextBuild(refreshing: true)
        if activeOutputGroup != nil { _ = try? refreshOutputDevices() }
        let rates = pendingOutputGroupRates()
        var group = eqGroupDesignPendingForNextBuild().flatMap { shape in nextBuildRate(refreshing: false).map { (shape, $0) } }
        guard rates != nil || pending != nil || group != nil else {
            rebuild()
            return nil
        }
        let rendered = renderStereoEQConfiguration
        return Task { @MainActor [weak self] in
            if let rates {
                await self?.setOutputGroupRates(rates, stillWanted: stillWanted)
                guard let self, stillWanted() else { return }
                // The design is for the rate the leader has now.
                pending = eqFIRDesignPendingForNextBuild(refreshing: true)
                group = eqGroupDesignPendingForNextBuild().flatMap { shape in
                    nextBuildRate(refreshing: false).map { (shape, $0) }
                }
            }
            if let pending { try? await self?.prepareEQFIRDesignOffMain(pending.rendered, sampleRate: pending.sampleRate) }
            if let group { try? await self?.prepareEQGroupFIRsOffMain(rendered, shape: group.0, sampleRate: group.1) }
            guard self != nil, stillWanted() else { return }
            rebuild()
        }
    }

    /// The settled rate-change rebuild (`scheduleSampleRateReconfiguration`'s work item) with the design off main.
    func performSampleRateReconfigurationAfterEQDesign(countsAsSampleRateChange: Bool, isRetry: Bool = false) {
        guard lifecycle.state == .reconfiguring else { return }
        let item = recovery.reconfigurationWorkItem
        rebuildAfterEQFIRDesignOffMain(stillWanted: { [weak self] in
            guard let self, let item, !item.isCancelled else { return false }
            return self.lifecycle.state == .reconfiguring && self.recovery.reconfigurationWorkItem === item
        }) { [weak self] in
            self?.performSampleRateReconfiguration(countsAsSampleRateChange: countsAsSampleRateChange, isRetry: isRetry)
        }
    }

    /// An output-recovery attempt with the design off main (the returning device may come back at another rate). The
    /// attempt is dropped when its work item was cancelled or replaced while it designed (a newer attempt was scheduled),
    /// so a design never doubles an attempt.
    func performRecoveryAttemptAfterEQDesign(generation: UInt64) {
        guard generation == recoveryGeneration, lifecycle.state == .recoveringOutput else { return }
        let item = recovery.recoveryWorkItem
        rebuildAfterEQFIRDesignOffMain(stillWanted: { [weak self] in
            guard let self, generation == self.recoveryGeneration, self.lifecycle.state == .recoveringOutput else { return false }
            guard let item else { return true }
            return !item.isCancelled && self.recovery.recoveryWorkItem === item
        }) { [weak self] in
            self?.performRecoveryAttempt(generation: generation)
        }
    }

    // MARK: Output follow and paused starts

    /// E38 S30 (G127): what a start on the output `uid` (after the Playback System `system` is applied; nil keeps the
    /// current settings) would design on the main actor: the live EQ's FIR at that device's rate, and a wide build's
    /// group FIRs. Nil when nothing is missing, so the caller keeps its synchronous path. `requiresActive` is the
    /// follow switch's case: an idle engine does not start, so it designs nothing. The device list is re-read first
    /// (the new output's rate is not known before).
    func eqFollowDesignPlan(toUID uid: String, system: PlaybackSystemState?, requiresActive: Bool) -> EQFollowDesignPlan? {
        if requiresActive, lifecycleState == .idle { return nil }
        _ = try? refreshOutputDevices()
        guard let output = outputDevices.first(where: { $0.uid == uid }), output.nominalSampleRate > 0 else { return nil }
        let rate = output.nominalSampleRate
        let rendered = renderStereoEQConfiguration
        let playback = system.map { $0.playback.applying(to: playbackControlConfiguration) } ?? playbackControlConfiguration
        var needsMain = false
        if FIRUpdatePolicy.shouldPrepareEQFIR(stereoEQ: rendered, playback: playback) {
            needsMain = !eqFIRCache.hasDesign(EQFIRProgramKey(rendered, sampleRate: rate))
        }
        var shape: UnifiedGraphLayoutShape?
        if rendered.phaseMode == .linearPhase, !rendered.bypassed, rendered.hasGroupBandLists,
           !FIRUpdatePolicy.isRawBypassed(playback) {
            shape = eqGroupShapeForBuild(
                output: output, headphone: system.map(\.headphoneDeviceProfile) ?? headphoneDeviceProfileConfiguration,
                routing: system.map(\.speakerRouting) ?? speakerRoutingConfiguration,
                profile: system.map(\.outputDeviceProfile) ?? outputDeviceProfileConfiguration,
                bassManagementEnabled: system?.bassManagement.enabled ?? bassManagementConfiguration.enabled)
        }
        guard needsMain || shape != nil else { return nil }
        return EQFollowDesignPlan(rendered: rendered, sampleRate: rate, designsMain: needsMain, groupShape: shape)
    }

    /// Runs a plan off the main actor. A failed design is left to the start, which reports it.
    func prepareEQFollowDesign(_ plan: EQFollowDesignPlan) async {
        if plan.designsMain { try? await prepareEQFIRDesignOffMain(plan.rendered, sampleRate: plan.sampleRate) }
        if let shape = plan.groupShape {
            try? await prepareEQGroupFIRsOffMain(plan.rendered, shape: shape, sampleRate: plan.sampleRate)
        }
    }
}

/// E38 S30 (G127): the designs a start on another output needs (see `AudioIOEngine.eqFollowDesignPlan`).
struct EQFollowDesignPlan: Equatable, Sendable {
    let rendered: StereoEQConfiguration
    let sampleRate: Double
    let designsMain: Bool
    let groupShape: UnifiedGraphLayoutShape?
}
