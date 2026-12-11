import Foundation

// E38 S10 part 2 (I4, G42, G52): the routed sessions' phase-compensated speakers. Every routed graph build (session start,
// a rate change's rebuild, a live republish) compiles through `compileRoutedAttachingTreatment`, which passes
// `routedPhasePolicy`; the compiler realises each compensated speaker's C from the design cache and reports the designs it
// found missing. Those are made off the main actor, the running device's other rates after the current one, and the
// running graph is republished when the current rate's designs are ready (minimum phase plays until then). Control plane
// only (main actor): the render path sees only the published snapshot.
//
// G42: a routed graph has no BASS_MGMT stage (the routing's own crossovers split the program), so the routed "trailer" is
// each speaker's C in its ways' DRIVER_FIR, chosen per speaker in the routing editor. The Speakers page's bass picker
// therefore keeps its minimum-phase line on a routed session (`crossoverPhaseUnsupportedPath`).
extension AudioIOEngine {
    /// What the compiler needs to realise compensated speakers, or nil with `e38.crossover-phase-modes` off (the speakers
    /// then compile as minimum phase with a note, as before). Video mode (Q17) and the low-latency output profile play every
    /// crossover minimum phase and keep the choice; the budget is the Speakers page's (Q16).
    /// E38 S20 (G77): a build passes the rate, dynamics and lane count of the graph it builds (the first routed build has no
    /// applied graph or session yet, and an audition side has its own dynamics); without them the live graph's are used.
    func routedPhasePolicy(
        bass: BassManagementConfiguration, sampleRate: Double? = nil, dynamics: DynamicsConfiguration? = nil, restoreLanes: Int? = nil
    ) -> RoutedPhasePolicy? {
        guard CrossoverPhaseResolver.flagEnabled else { return nil }
        // E38 S19 (Q31): the Music-only budget is 250 ms less the Transients & Contrast separation engine's latency while it plays.
        let rate = sampleRate ?? overloadLiveGraphHost?.appliedSpec.sampleRate ?? 0
        let restore = rate > 0
            ? restoreBudgetFrames(
                dynamics: dynamics ?? dynamicsConfiguration, bass: bass, sampleRate: rate, laneCount: restoreLanes ?? restoreLaneCount)
            : 0
        return .cached(
            .shared, budget: CrossoverPhaseResolver.budget(bass),
            videoMode: bass.videoMode == true || lowLatencyOutputProfileActive, restoreFrames: restore)
    }

    /// Whether the routing would play at least one speaker's C right now (a design is cached, fits, and no low-latency rule
    /// applies).
    func routedPhaseCompensationPlays(
        _ routing: SpeakerRoutingConfiguration, sampleRate: Double, bass: BassManagementConfiguration,
        dynamics: DynamicsConfiguration? = nil, restoreLanes: Int? = nil
    ) -> Bool {
        guard let policy = routedPhasePolicy(bass: bass, sampleRate: sampleRate, dynamics: dynamics, restoreLanes: restoreLanes)
        else { return false }
        var notes: [SpeakerRoutingWarning] = []
        var pending: [RoutedPhaseDesignKey] = []
        return !SpeakerRoutingCompiler.phaseCompensations(
            routing, sampleRate: sampleRate, preferLowLatency: false, policy: policy, notes: &notes, pending: &pending).isEmpty
    }

    /// Designs the missing keys off the main actor, the current rate first and then every rate the device offers (a later
    /// rate change finds them ready), and republishes the running routed graph once the current rate's are ready.
    func requestRoutedPhaseDesigns(_ pending: [RoutedPhaseDesignKey]) {
        guard !pending.isEmpty else { return }
        let device = nChannelTransportSession?.selectedOutput ?? selectedOutputDevice
        let rates = device?.correctionSampleRates ?? []
        let current = pending
        let cache = RoutedPhaseDesignCache.shared
        let others = rates.flatMap { rate in current.filter { $0.sampleRate != rate }.map { $0.at(sampleRate: rate) } }
        let rate = current[0].sampleRate
        cache.prepare(current + others) { [weak self] done in
            guard current.contains(done), current.allSatisfy({ cache.cached($0) != nil }) else { return }
            Task { @MainActor in self?.routedPhaseDesignsReady(rate: rate) }
        }
    }

    /// Republishes the running routed graph when the designs it waited for are ready and the session still plays that
    /// rate. A refused republish leaves minimum phase playing and is not the user's error: the next edit tries again.
    private func routedPhaseDesignsReady(rate: Double) {
        guard lifecycle.state == .running, let session = nChannelTransportSession, session.routePlan.isRouted,
              liveGraphEditsAvailable, abs(session.outputFormat.sampleRate - rate) < 0.5 else { return }
        try? republishLiveGraph(currentLiveGraphInputs)
    }
}
