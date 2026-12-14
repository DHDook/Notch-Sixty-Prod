import Foundation

/// PR96 bench-calibration evidence. The playback stimulus and microphone
/// capture MUST be clock-aligned by an instrumented route; array offsets
/// without a shared frame-to-host mapping are not absolute delay evidence.
/// A cable loopback measures an ELECTRICAL round trip, not the propagation
/// delay from a speaker to a listening position.
struct QuietZoneBenchLoopbackCapture: Sendable {
    var routeFingerprint: String
    var inputDeviceID: String
    var outputDeviceID: String
    var nominalSampleRate: Double
    var stimulus: [Float]
    var recorded: [Float]
    var stimulusStartHostSeconds: Double
    var firstRecordedFrameHostSeconds: Double
    var clockUncertaintySeconds: Double
    var captureClipped: Bool
}

struct QuietZoneBenchLoopbackResult: Equatable, Sendable {
    var routeFingerprint: String
    var electricalRoundTripSeconds: Double
    var conservativeUpperBoundSeconds: Double
    var worstRepeatDeviationSeconds: Double
    var measuredSNRDB: Double
    var repetitions: Int
    var validatedForElectricalBench: Bool = true
    var acousticFlightTimeMeasured: Bool { false }
    var antiNoiseLatencyVerified: Bool { false }
    var liveANCQualified: Bool { false }
}

enum QuietZoneBenchLoopbackError: Error, Equatable, LocalizedError {
    case incompatibleRoute
    case untrustedClock
    case unusableCapture
    case unstableDelay
    case insufficientRepetitions

    var errorDescription: String? {
        switch self {
        case .incompatibleRoute: return "All electrical loopback captures must use the same sample rate, clock-qualified device pair and route."
        case .untrustedClock: return "The playback launch and captured microphone frames need a calibrated shared host clock."
        case .unusableCapture: return "Loopback probe is clipped, ambiguous, poorly correlated or too noisy."
        case .unstableDelay: return "Loopback arrival varies too much between repetitions."
        case .insufficientRepetitions: return "At least three independently triggered electrical loopback captures are required."
        }
    }
}

/// Deliberately offline: no control path, no microphone activation, no speaker
/// output, and no deployment permissions.
struct QuietZoneBenchLoopbackAnalyzer: Sendable {
    static let minimumRepetitions = 3
    static let maximumCaptureFrames = 65_536
    static let maximumProbeFrames = 1_024
    static let maximumUncertaintySeconds = 0.0005
    static let maximumRepeatVariationSeconds = 0.00075
    static let minimumCorrelation = 0.90
    static let minimumSNRDB = 25.0

    func analyze(
        _ captures: [QuietZoneBenchLoopbackCapture],
        clock: QuietZoneHALClockTrace
    ) throws -> QuietZoneBenchLoopbackResult {
        guard captures.count >= Self.minimumRepetitions,
              captures.count <= 20 else {
            throw QuietZoneBenchLoopbackError.insufficientRepetitions
        }
        do { _ = try QuietZoneHALClockAnalyzer().analyze(clock) }
        catch { throw QuietZoneBenchLoopbackError.untrustedClock }

        guard let first = captures.first,
              first.inputDeviceID == clock.inputDeviceID,
              first.outputDeviceID == clock.outputDeviceID,
              !first.routeFingerprint.isEmpty,
              abs(first.nominalSampleRate - clock.nominalSampleRate) < 0.5
        else { throw QuietZoneBenchLoopbackError.incompatibleRoute }

        // Require clock observations captured DURING the actual loopback run.
        // Reusing a healthy trace from a different session cannot qualify it.
        let windowStart = max(
            clock.inputObservations[0].hostTimeSeconds,
            clock.outputObservations[0].hostTimeSeconds
        )
        let windowEnd = min(
            clock.inputObservations[clock.inputObservations.count - 1].hostTimeSeconds,
            clock.outputObservations[clock.outputObservations.count - 1].hostTimeSeconds
        )
        var captureWindows: [(start: Double, end: Double)] = []
        var delays: [Double] = []
        var minSNR = Double.infinity
        var worstClockUncertainty = 0.0
        for capture in captures {
            guard capture.inputDeviceID == first.inputDeviceID,
                  capture.outputDeviceID == first.outputDeviceID,
                  capture.routeFingerprint == first.routeFingerprint,
                  capture.nominalSampleRate == first.nominalSampleRate else {
                throw QuietZoneBenchLoopbackError.incompatibleRoute
            }
            guard capture.clockUncertaintySeconds.isFinite,
                  (0...Self.maximumUncertaintySeconds)
                    .contains(capture.clockUncertaintySeconds),
                  capture.firstRecordedFrameHostSeconds.isFinite,
                  capture.stimulusStartHostSeconds.isFinite,
                  capture.stimulusStartHostSeconds > 0,
                  capture.firstRecordedFrameHostSeconds > 0 else {
                throw QuietZoneBenchLoopbackError.untrustedClock
            }
            // Both the launch and the complete captured frame span must fit
            // within the simultaneously observed input/output clock window.
            let capturedEnd = capture.firstRecordedFrameHostSeconds
                + Double(capture.recorded.count) / capture.nominalSampleRate
            let captureStart = min(
                capture.stimulusStartHostSeconds,
                capture.firstRecordedFrameHostSeconds
            )
            guard captureStart >= windowStart,
                  capturedEnd <= windowEnd else {
                throw QuietZoneBenchLoopbackError.untrustedClock
            }
            captureWindows.append((start: captureStart,
                                   end: max(capturedEnd,
                                            capture.stimulusStartHostSeconds)))

            guard !capture.captureClipped,
                  (64...Self.maximumProbeFrames)
                    .contains(capture.stimulus.count),
                  capture.recorded.count >= capture.stimulus.count + 96,
                  capture.recorded.count <= Self.maximumCaptureFrames,
                  capture.stimulus.allSatisfy(\.isFinite),
                  capture.recorded.allSatisfy({ $0.isFinite && abs($0) < 0.99 })
            else { throw QuietZoneBenchLoopbackError.unusableCapture }

            // E21 S15 part 3l: the correlation scan, second-best search and SNR run in the core.
            let n = capture.stimulus.count
            var scan = n60_anc_loopback_result()
            guard n60_anc_loopback_correlate(
                capture.stimulus, UInt32(n), capture.recorded, UInt32(capture.recorded.count), &scan
            ) == N60_ANC_DESIGN_OK else {
                throw QuietZoneBenchLoopbackError.unusableCapture
            }
            let bestIndex = Int(scan.bestIndex), bestScore = scan.bestScore, secondBest = scan.secondScore
            guard bestIndex >= 96,
                  bestScore >= Self.minimumCorrelation,
                  secondBest < bestScore * 0.92 else {
                throw QuietZoneBenchLoopbackError.unusableCapture
            }

            let snr = scan.snrDB
            guard snr.isFinite, snr >= Self.minimumSNRDB else {
                throw QuietZoneBenchLoopbackError.unusableCapture
            }

            let delay = capture.firstRecordedFrameHostSeconds
                + Double(bestIndex) / capture.nominalSampleRate
                - capture.stimulusStartHostSeconds
            guard delay.isFinite, delay > 0, delay < 0.25 else {
                throw QuietZoneBenchLoopbackError.untrustedClock
            }
            delays.append(delay)
            minSNR = min(minSNR, snr)
            worstClockUncertainty = max(
                worstClockUncertainty, capture.clockUncertaintySeconds
            )
        }

        // At least three distinct trigger-and-capture windows are required;
        // passing the same recording three times is not repeatability.
        let orderedWindows = captureWindows.sorted { $0.start < $1.start }
        for i in 1..<orderedWindows.count {
            guard orderedWindows[i].start > orderedWindows[i - 1].end else {
                throw QuietZoneBenchLoopbackError.untrustedClock
            }
        }

        var sorted = delays
        var variation = 0.0
        let median = n60_anc_upper_median_spread(&sorted, UInt32(sorted.count), &variation)
        guard variation <= Self.maximumRepeatVariationSeconds else {
            throw QuietZoneBenchLoopbackError.unstableDelay
        }

        return QuietZoneBenchLoopbackResult(
            routeFingerprint: first.routeFingerprint,
            electricalRoundTripSeconds: median,
            conservativeUpperBoundSeconds: median
                + variation + 3 * worstClockUncertainty
                + 1 / first.nominalSampleRate,
            worstRepeatDeviationSeconds: variation,
            measuredSNRDB: minSNR,
            repetitions: captures.count
        )
    }
}
