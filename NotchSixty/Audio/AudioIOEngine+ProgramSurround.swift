import Foundation

// E35 S3 part 5 (G6, flag `e35.speaker-3d`): surround from two speakers on the engine. `buildStereoTransport` asks
// `programSurroundDesign` for the responses when the fold plan chose the virtual-speaker render, the session builds the
// capture-side renderer from them, and `recordProgramSurround` records what ran. Main actor only; the response
// preparation allocates and never runs on an audio callback.
extension AudioIOEngine {
    /// The fixed-head responses for the session about to be built, or nil (the matrix fold runs). Records the reason
    /// when the render was chosen but cannot run here.
    func programSurroundDesign(for plan: ProgramFoldDownPlan?, sampleRate: Double) -> VirtualSpeakerSurroundDesign? {
        guard let plan, plan.foldDown.surround == .virtualSpeakers, FeatureFlags().isEnabled(.speaker3D) else {
            transport.setProgramSurroundStatus(.fold)
            return nil
        }
        let cancellerActive = speaker3DStereoParameters(sampleRate: sampleRate) != nil
        if let reason = ProgramSurroundDecision.refusal(
            foldDown: plan.foldDown, layout: plan.layout, cancellerActive: cancellerActive) {
            transport.setProgramSurroundStatus(.folding(reason))
            return nil
        }
        guard let reference = plan.foldDown.virtualSpeakerProfile else { return nil }
        guard let asset = try? binauralAssetCache.asset(
                for: reference, sampleRate: sampleRate, store: binauralProfileAssetStore),
              let design = VirtualSpeakerSurroundDesign.make(
                asset: asset, layout: plan.layout, sampleRate: sampleRate,
                peakSafe: plan.foldDown.headroom == .peakSafe, profileName: reference.displayName) else {
            transport.setProgramSurroundStatus(
                .folding(ProgramSurroundStatus.profileUnusableReason(reference.displayName, sampleRate: sampleRate)))
            return nil
        }
        return design
    }

    /// What the new session runs. With the render on, the output limiter follows the headroom choice (peak-safe needs
    /// none; otherwise the ears can exceed full scale and the fold's limiter is merged as for the matrix).
    func recordProgramSurround(_ session: CoreAudioTransportSession) {
        if let renderer = session.surroundRenderer, var matrix = foldMatrixInUse {
            matrix.needsLimiter = session.programFoldPlan?.foldDown.headroom != .peakSafe
            transport.setFoldMatrixInUse(matrix)
            let rate = max(session.outputFormat.sampleRate, 1)
            transport.setProgramSurroundStatus(.active(
                profileName: session.programFoldPlan?.foldDown.virtualSpeakerProfile?.displayName ?? "",
                latencyMilliseconds: Double(renderer.latencyFrames) / rate * 1_000,
                gainDB: 20 * log10(Double(max(renderer.gain, .leastNormalMagnitude)))))
        } else if let reason = session.surroundFallbackReason {
            transport.setProgramSurroundStatus(.folding(reason))
        }
    }

    /// `applySpeaker3D` turning the canceller on or off for the stereo session changes whether a chosen surround render
    /// can run, so the session is rebuilt (the same planned reconfiguration a fold edit schedules). Strength and
    /// position edits do not change it and rebuild nothing.
    func rebuildForSurroundIfNeeded(previous: Speaker3DSettings, next: Speaker3DSettings) {
        guard let session = transportSession, programFoldPlan?.foldDown.surround == .virtualSpeakers else { return }
        let rate = session.outputFormat.sampleRate
        let before = speaker3DStereoParameters(previous, sampleRate: rate) != nil
        let after = speaker3DStereoParameters(next, sampleRate: rate) != nil
        guard before != after else { return }
        scheduleSampleRateReconfiguration(countsAsSampleRateChange: false, fadeOut: true, cause: .plannedProfileChange)
    }
}
