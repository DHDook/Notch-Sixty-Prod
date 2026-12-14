import Foundation

/// A matched-filter front end for controlled external-source calibration.
/// It does NOT establish a shared clock: upstream callers must supply actual
/// input-sample/launch timing from synchronized or cross-calibrated hardware.
struct QuietZoneFeedForwardProbeCapture: Sendable {
    var position: QuietZoneFeedForwardPosition
    var emittedProbe: [Float]
    var recordedSamples: [Float]
    var sampleRate: Double
    var firstInputFrameAfterTriggerSeconds: Double
    var triggerClockUncertaintySeconds: Double
    var sourceTriggerID: String
    var synchronizedClockID: String
    var microphoneDeviceID: String
    var microphoneChannel: Int
    var routeFingerprint: String
}

struct QuietZoneFeedForwardProbeDetector: Sendable {
    static let maximumFrames = 65_536
    static let minimumCorrelation = 0.80
    static let minimumRecoveredSNRDB = 24.0

    func detect(
        _ capture: QuietZoneFeedForwardProbeCapture
    ) throws -> QuietZoneFeedForwardArrival {
        let probe = capture.emittedProbe
        let recorded = capture.recordedSamples
        guard probe.count >= 64, probe.count <= 2_048,
              recorded.count >= probe.count + 64,
              recorded.count <= Self.maximumFrames,
              capture.sampleRate.isFinite, capture.sampleRate >= 8_000,
              capture.firstInputFrameAfterTriggerSeconds.isFinite,
              abs(capture.firstInputFrameAfterTriggerSeconds) < 1,
              capture.triggerClockUncertaintySeconds.isFinite,
              capture.triggerClockUncertaintySeconds >= 0,
              capture.triggerClockUncertaintySeconds < 0.00075,
              !capture.sourceTriggerID.isEmpty,
              !capture.synchronizedClockID.isEmpty,
              !capture.microphoneDeviceID.isEmpty,
              !capture.routeFingerprint.isEmpty,
              capture.microphoneChannel >= 0,
              probe.allSatisfy({ $0.isFinite }),
              recorded.allSatisfy({ $0.isFinite && abs($0) < 0.99 })
        else { throw QuietZoneFeedForwardError.poorQuality }

        // E21 S15 part 3l: the correlation scan, first strong onset (0.9 of the best, at least 64 pre-event frames)
        // and the event-to-noise ratio run in the core.
        var probeResult = n60_anc_probe_result()
        guard n60_anc_probe_onset(
            probe, UInt32(probe.count), recorded, UInt32(recorded.count), Self.minimumCorrelation, &probeResult
        ) == N60_ANC_DESIGN_OK
        else { throw QuietZoneFeedForwardError.poorQuality }
        let onset = Int(probeResult.onset)
        let snr = probeResult.snrDB
        guard snr.isFinite, snr >= Self.minimumRecoveredSNRDB
        else { throw QuietZoneFeedForwardError.poorQuality }

        let relativeArrival = capture.firstInputFrameAfterTriggerSeconds
            + Double(onset) / capture.sampleRate
        guard relativeArrival >= 0, relativeArrival <= 2
        else { throw QuietZoneFeedForwardError.incompatibleClock }

        return QuietZoneFeedForwardArrival(
            position: capture.position,
            sourceTriggerID: capture.sourceTriggerID,
            synchronizedClockID: capture.synchronizedClockID,
            microphoneDeviceID: capture.microphoneDeviceID,
            microphoneChannel: capture.microphoneChannel,
            routeFingerprint: capture.routeFingerprint,
            sampleRate: capture.sampleRate,
            arrivalAfterTriggerSeconds: relativeArrival,
            oneSigmaTimingUncertaintySeconds:
                capture.triggerClockUncertaintySeconds
                + 0.5 / capture.sampleRate,
            snrDB: snr
        )
    }
}
