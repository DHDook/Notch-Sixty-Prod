import Foundation

// E38 S9 (I4): the bass-management crossover phase for the N-channel graph. Every N-channel graph build (session start,
// a rate change's rebuild, a live republish) passes its configuration through `applyCrossoverPhase`, which adds the
// BASS_MGMT phase trailer when the flag is on, the chosen mode may play (not Video mode, not the low-latency profile)
// and a design within the budget is cached for the rate. A design that is not cached yet is made off the main actor for
// the current rate first and then every rate the device offers, and the running graph is republished when the current
// one is ready (minimum phase plays until then). Control plane only (main actor); the render path only sees the
// published snapshot.
extension AudioIOEngine {
    /// Adds the phase trailer to `configuration`'s bass management, or asks for its design.
    ///
    /// `requestDesigns` false (E38 S10, G44: a comparison side being analysed, not played) uses only cached designs: it
    /// neither records, pins nor queues anything, so analysing sides cannot flood the design queue or evict the live
    /// design.
    ///
    /// E38 S20 (G77): `dynamics` and `restoreLanes` are the graph's own (an audition side's dynamics, or a first build's route plan
    /// before the session exists), so the Music-only budget gives up exactly what the restore stage in this graph takes.
    func applyCrossoverPhase(
        to configuration: inout UnifiedGraphConfiguration, bass: BassManagementConfiguration, sampleRate: Double,
        requestDesigns: Bool = true, dynamics: DynamicsConfiguration? = nil, restoreLanes: Int? = nil
    ) {
        if requestDesigns {
            CrossoverPhaseLiveSplit.record(bass: bass, graphBass: configuration.bassManagement, sampleRate: sampleRate)
        }
        let resolution = CrossoverPhaseResolver.resolve(
            graphBass: configuration.bassManagement, bass: bass, sampleRate: sampleRate,
            lowLatency: lowLatencyOutputProfileActive, flagEnabled: CrossoverPhaseResolver.flagEnabled, cache: .shared,
            restoreFrames: restoreBudgetFrames(
                dynamics: dynamics ?? dynamicsConfiguration, bass: bass, sampleRate: sampleRate,
                laneCount: restoreLanes ?? restoreLaneCount))
        switch resolution {
        case .designed(let phase):
            configuration.bassManagement?.phase = phase
            if requestDesigns, let graphBass = configuration.bassManagement {
                BassPhaseDesignCache.shared.pin(
                    CrossoverPhaseResolver.key(graphBass: graphBass, bass: bass, sampleRate: sampleRate))
            }
        case .pending(let key):
            guard requestDesigns else { break }
            BassPhaseDesignCache.shared.pin(key)
            prepareCrossoverPhaseDesigns(for: key)
        case .minimum, .overBudget:
            break
        }
    }

    /// The device's rates, the current one first, so a later rate change finds its design ready.
    private func prepareCrossoverPhaseDesigns(for key: BassPhaseDesignKey) {
        // The running session's device (the one rendering), else the selected one.
        let device = nChannelTransportSession?.selectedOutput ?? selectedOutputDevice
        let rates = device?.correctionSampleRates ?? []
        let keys = [key] + rates.filter { $0 != key.sampleRate }.map { key.at(sampleRate: $0) }
        BassPhaseDesignCache.shared.prepare(keys) { [weak self] done in
            guard done == key else { return }
            Task { @MainActor in self?.crossoverPhaseDesignReady(key) }
        }
    }

    /// Republishes the running N-channel graph once the design it asked for is ready, if it still wants it (same mode
    /// and rate). A refused republish leaves minimum phase playing and is not reported as the user's error: nothing the
    /// user did failed, and the next edit or session start tries again.
    private func crossoverPhaseDesignReady(_ key: BassPhaseDesignKey) {
        guard lifecycle.state == .running, let session = nChannelTransportSession, liveGraphEditsAvailable,
              abs(session.outputFormat.sampleRate - key.sampleRate) < 0.5,
              CrossoverPhaseResolver.requestedMode(bassManagementConfiguration) == key.mode else { return }
        try? republishLiveGraph(currentLiveGraphInputs)
    }

    /// E38 S9: whether the running session cannot play a phase mode, so the picker says minimum plays. Routed sessions
    /// wait for S10 part 2 (G52). The two-channel stereo transport has no subwoofer lanes and no `BASS_MGMT` stage, so
    /// the trailer has nothing to act on there: it keeps this line (E38 S10, G42 decision).
    var crossoverPhaseUnsupportedPath: Bool {
        if let session = nChannelTransportSession { return session.routePlan.isRouted }
        return transportSession != nil
    }
}
