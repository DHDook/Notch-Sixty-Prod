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
    func applyCrossoverPhase(
        to configuration: inout UnifiedGraphConfiguration, bass: BassManagementConfiguration, sampleRate: Double
    ) {
        let resolution = CrossoverPhaseResolver.resolve(
            graphBass: configuration.bassManagement, bass: bass, sampleRate: sampleRate,
            lowLatency: lowLatencyOutputProfileActive,
            flagEnabled: FeatureFlags().isEnabled(.crossoverPhaseModes), cache: .shared)
        switch resolution {
        case .designed(let phase):
            configuration.bassManagement?.phase = phase
        case .pending(let key):
            prepareCrossoverPhaseDesigns(for: key)
        case .minimum, .overBudget:
            break
        }
    }

    /// The device's rates, the current one first, so a later rate change finds its design ready.
    private func prepareCrossoverPhaseDesigns(for key: BassPhaseDesignKey) {
        let rates = selectedOutputDevice?.correctionSampleRates ?? []
        let keys = [key] + rates.filter { $0 != key.sampleRate }.map { key.at(sampleRate: $0) }
        BassPhaseDesignCache.shared.prepare(keys) { [weak self] done in
            guard done == key else { return }
            Task { @MainActor in self?.crossoverPhaseDesignReady(key) }
        }
    }

    /// Republishes the running N-channel graph once the design it asked for is ready, if it still wants it.
    private func crossoverPhaseDesignReady(_ key: BassPhaseDesignKey) {
        guard lifecycle.state == .running, nChannelTransportSession != nil else { return }
        do {
            try republishLiveGraph(currentLiveGraphInputs)
        } catch {
            setLastError(error.localizedDescription)
        }
    }
}
