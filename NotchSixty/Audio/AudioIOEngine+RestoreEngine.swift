import Foundation

// E38 S19 (I7b): what decides whether the Transients & Contrast separation engine may play right now. It adds about 120 ms of delay, so
// it is music only (Q31): Video mode and the low-latency output profile switch it off, and the lane cap (Q32) bounds lanes x rate.
// Control plane only (main actor): the render path sees only the published snapshot. Swift decides; the core never reads a flag.
extension AudioIOEngine {
    /// The context for a graph with `laneCount` output lanes under `bass` (its Video mode flag).
    func restoreEngineContext(bass: BassManagementConfiguration, laneCount: Int) -> RestoreEngineContext {
        RestoreEngineContext(videoMode: bass.videoMode == true, lowLatency: lowLatencyOutputProfileActive, laneCount: laneCount)
    }

    /// E38 S20 (G77): the lanes the restore stage runs on in the live graph, from the same source the translator uses (the program
    /// layout's lanes plus the subwoofer lanes): the N-channel session's route plan, the Virtual Speakers session's layout, or the two
    /// stereo lanes. The crossover budget, the card's reason and the translator therefore agree on the lane cap.
    var restoreLaneCount: Int {
        if let plan = nChannelTransportSession?.routePlan { return Self.restoreLaneCount(routePlan: plan) }
        if let session = binauralHeadphoneTransportSession {
            return Self.restoreLaneCount(roles: session.programLayout.roles, subwooferLanes: 0)
        }
        return Self.stereoRestoreLaneCount
    }

    /// The stereo transport's two lanes.
    static let stereoRestoreLaneCount = DynamicsRestoreConfiguration.graphLaneCount(programLanes: 2, subwooferLanes: 0)

    /// The restore stage's lanes for a graph built from `routePlan` (before the session exists, for the first build).
    static func restoreLaneCount(routePlan: LiveNChannelOutputRoutePlan) -> Int {
        restoreLaneCount(roles: routePlan.programLayout.roles, subwooferLanes: Int(routePlan.subwooferCount))
    }

    static func restoreLaneCount(roles: [OutputProgramRole], subwooferLanes: Int) -> Int {
        DynamicsRestoreConfiguration.graphLaneCount(
            programLanes: UnifiedGraphLayoutShape(roles: roles)?.laneCount ?? roles.count, subwooferLanes: subwooferLanes)
    }

    /// Why the card's module is not playing now, or nil (the module is off, the flags are off, or the engine plays).
    func restoreUnavailableReason(sampleRate: Double) -> RestoreUnavailableReason? {
        guard DynamicsRestoreConfiguration.isWanted(dynamicsConfiguration) else { return nil }
        // G82: with the separation flag forced off there is no engine, so the card says why instead of a silent no-op.
        guard DynamicsRestoreConfiguration.usesSeparation() else { return .engineOff }
        return DynamicsRestoreConfiguration.unavailableReason(
            context: restoreEngineContext(bass: bassManagementConfiguration, laneCount: restoreLaneCount), sampleRate: sampleRate)
    }

    /// Frames the crossover's Music-only budget gives up to the restore stage in this graph (0 unless the separation engine plays).
    func restoreBudgetFrames(dynamics: DynamicsConfiguration, bass: BassManagementConfiguration, sampleRate: Double, laneCount: Int) -> Int {
        DynamicsRestoreConfiguration.budgetFrames(
            dynamics, sampleRate: sampleRate, context: restoreEngineContext(bass: bass, laneCount: laneCount))
    }
}
