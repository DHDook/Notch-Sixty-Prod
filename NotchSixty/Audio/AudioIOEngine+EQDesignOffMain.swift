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

    /// The live EQ's FIR the next session build at the selected output's rate would design on the main actor, or nil
    /// when it needs none or it is cached. `refreshing` re-reads the device list first (the rate may have changed).
    func eqFIRDesignPendingForNextBuild(refreshing: Bool) -> (rendered: StereoEQConfiguration, sampleRate: Double)? {
        let rendered = renderStereoEQConfiguration
        guard FIRUpdatePolicy.shouldPrepareEQFIR(stereoEQ: rendered, playback: playbackControlConfiguration) else { return nil }
        if refreshing { _ = try? refreshOutputDevices() }
        guard let rate = selectedOutputDevice?.nominalSampleRate, rate > 0,
              !eqFIRCache.hasDesign(EQFIRProgramKey(rendered, sampleRate: rate)) else { return nil }
        return (rendered, rate)
    }

    /// Before a user start (`ProductController`): designs the live EQ's FIR at the selected output's rate off the main
    /// actor, so the synchronous start hits the cache. A failed design is left to the start, which reports it.
    func prepareEQFIRForNextStartOffMain() async {
        guard let pending = eqFIRDesignPendingForNextBuild(refreshing: false) else { return }
        try? await prepareEQFIRDesignOffMain(pending.rendered, sampleRate: pending.sampleRate)
    }

    /// Runs `rebuild` (a session build on the main actor: a rate change, an output recovery) after the live EQ's FIR at
    /// the selected output's rate was designed off the main actor. With nothing to design it runs at once, as before, and
    /// returns nil. Otherwise it returns the task; `stillWanted` is checked after the design, and false drops the
    /// rebuild (a stop or a newer request took over). The device list is read first (`refreshOutputDevices`, which the
    /// rebuild itself repeats; it changes no selection). If the rate or the EQ changes again during the design, the
    /// rebuild misses the cache and designs on the main actor, as it did before this slice: correct, only not off main.
    @discardableResult
    func rebuildAfterEQFIRDesignOffMain(
        stillWanted: @escaping @MainActor () -> Bool, _ rebuild: @escaping @MainActor () -> Void
    ) -> Task<Void, Never>? {
        guard let pending = eqFIRDesignPendingForNextBuild(refreshing: true) else {
            rebuild()
            return nil
        }
        return Task { @MainActor [weak self] in
            try? await self?.prepareEQFIRDesignOffMain(pending.rendered, sampleRate: pending.sampleRate)
            guard self != nil, stillWanted() else { return }
            rebuild()
        }
    }

    /// The settled rate-change rebuild (`scheduleSampleRateReconfiguration`'s work item) with the design off main.
    func performSampleRateReconfigurationAfterEQDesign(countsAsSampleRateChange: Bool) {
        guard lifecycle.state == .reconfiguring else { return }
        let item = recovery.reconfigurationWorkItem
        rebuildAfterEQFIRDesignOffMain(stillWanted: { [weak self] in
            guard let self, let item, !item.isCancelled else { return false }
            return self.lifecycle.state == .reconfiguring && self.recovery.reconfigurationWorkItem === item
        }) { [weak self] in
            self?.performSampleRateReconfiguration(countsAsSampleRateChange: countsAsSampleRateChange)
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
}
