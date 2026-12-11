import Foundation

// E38 S19 (I7b): what decides whether the Transients & Contrast separation engine may play right now. It adds about 120 ms of delay, so
// it is music only (Q31): Video mode and the low-latency output profile switch it off, and the lane cap (Q32) bounds lanes x rate.
// Control plane only (main actor): the render path sees only the published snapshot. Swift decides; the core never reads a flag.
extension AudioIOEngine {
    /// The context for a graph with `laneCount` output lanes under `bass` (its Video mode flag).
    func restoreEngineContext(bass: BassManagementConfiguration, laneCount: Int) -> RestoreEngineContext {
        RestoreEngineContext(videoMode: bass.videoMode == true, lowLatency: lowLatencyOutputProfileActive, laneCount: laneCount)
    }

    /// The graph's output lane count (two before any graph is applied).
    var restoreLaneCount: Int { max(Int(overloadLiveGraphHost?.appliedSpec.outputChannels ?? 2), 2) }

    /// Why the card's module is not playing now, or nil (the module is off, the flags are off, or the engine plays).
    func restoreUnavailableReason(sampleRate: Double) -> RestoreUnavailableReason? {
        guard DynamicsRestoreConfiguration.isWanted(dynamicsConfiguration),
              DynamicsRestoreConfiguration.usesSeparation() else { return nil }
        return DynamicsRestoreConfiguration.unavailableReason(
            context: restoreEngineContext(bass: bassManagementConfiguration, laneCount: restoreLaneCount), sampleRate: sampleRate)
    }

    /// Frames the crossover's Music-only budget gives up to the restore stage in this graph (0 unless the separation engine plays).
    func restoreBudgetFrames(dynamics: DynamicsConfiguration, bass: BassManagementConfiguration, sampleRate: Double, laneCount: Int) -> Int {
        DynamicsRestoreConfiguration.budgetFrames(
            dynamics, sampleRate: sampleRate, context: restoreEngineContext(bass: bass, laneCount: laneCount))
    }
}
