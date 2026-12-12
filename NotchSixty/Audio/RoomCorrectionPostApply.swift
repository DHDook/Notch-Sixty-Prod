import Foundation

// E10 S8 (design note 9): the post-apply check of a room-correction design and the `canDeploy` gate.
// Pure value types and math here; the controller is in `RoomCorrectionDeployController.swift`.

/// Acceptance limits of design note 9.
struct RoomCorrectionPostApplyCriteria: Equatable, Codable, Sendable {
    /// 1/6-octave magnitude, measured against the prediction, after removing the mean level difference.
    var magnitudeToleranceDB = 1.5
    /// Excess group delay may exceed the prediction by this much.
    var groupDelayMarginSeconds = 0.002
    var lowHz = 30.0
    var highHz = 16_000.0
    var bandsPerOctave = 6
    /// Seconds of deconvolved impulse response analysed after the direct arrival.
    var analysisSeconds = 0.3

    /// 1/6-octave centres on the 1 kHz base inside the range, limited to 0.4 of the sample rate (the core's
    /// `n60_measure_postapply_centres`, E21 S15 part 3j).
    func centres(sampleRate: Double) -> [Double] {
        let per = UInt32(max(0, bandsPerOctave))
        let count = n60_measure_postapply_centres(lowHz, highHz, per, sampleRate, nil, 0)
        guard count > 0 else { return [] }
        var result = [Double](repeating: 0, count: Int(count))
        _ = n60_measure_postapply_centres(lowHz, highHz, per, sampleRate, &result, count)
        return result
    }
}

extension RoomCorrectionPostApplyCriteria {
    /// Saved criteria come from disk: bands per octave is clamped to `bandsPerOctaveRange` so a corrupt value can neither
    /// trap in `UInt32(...)` nor give an empty band set (E21 S15 part 3k, G121). Every other field decodes as before.
    static let bandsPerOctaveRange = 1...48

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init()
        magnitudeToleranceDB = try container.decode(Double.self, forKey: .magnitudeToleranceDB)
        groupDelayMarginSeconds = try container.decode(Double.self, forKey: .groupDelayMarginSeconds)
        lowHz = try container.decode(Double.self, forKey: .lowHz)
        highHz = try container.decode(Double.self, forKey: .highHz)
        let bands = try container.decode(Int.self, forKey: .bandsPerOctave)
        bandsPerOctave = min(max(bands, Self.bandsPerOctaveRange.lowerBound), Self.bandsPerOctaveRange.upperBound)
        analysisSeconds = try container.decode(Double.self, forKey: .analysisSeconds)
    }
}

/// A response on the verifier's centres: smoothed magnitude and group delay (seconds).
struct RoomCorrectionBandedResponse: Equatable, Codable, Sendable {
    var centres: [Double]
    var magnitudeDB: [Double]
    var groupDelaySeconds: [Double]

    /// Largest deviation of the group delay from its median over the range (the core's `n60_measure_excess_group_delay`).
    var excessGroupDelaySeconds: Double {
        n60_measure_excess_group_delay(groupDelaySeconds, UInt64(groupDelaySeconds.count))
    }
}

enum RoomCorrectionPostApplyOutcome: String, Codable, Sendable {
    case passed, magnitudeMismatch, groupDelayMismatch, timedOut, cancelled, captureFailed, analysisFailed
}

/// The stored evidence of a post-apply check.
struct RoomCorrectionPostApplyReport: Equatable, Codable, Sendable {
    var designID: String
    var sampleRate: Double
    var outcome: RoomCorrectionPostApplyOutcome
    var detail: String
    var centres: [Double]
    var predictedDB: [Double]
    var measuredDB: [Double]
    var maxMagnitudeErrorDB: Double
    var predictedExcessGroupDelaySeconds: Double
    var measuredExcessGroupDelaySeconds: Double
    var criteria: RoomCorrectionPostApplyCriteria
    var date: Date
    /// E24 S13c (G10): the dropout warning of a check whose sweep dropped out in its automatic retake as well and was kept
    /// (`MeasurementTakePolicy.warning`). Optional, so reports stored before it still decode.
    var captureWarning: String? = nil

    var passed: Bool { outcome == .passed }
}

enum RoomCorrectionPostApplyError: Error, Equatable {
    case invalidImpulse
}

enum RoomCorrectionPostApplyVerifier {
    /// The banded response of an impulse response. `originFrame` is the direct arrival (sub-sample); the analysis window
    /// starts `preFrames` before it. Group delay is `Re{DFT[n h] / DFT[h]}` about the origin, so it needs no unwrapping.
    static func bandedResponse(
        impulse: [Float], originFrame: Double, preFrames: Int, sampleRate: Double,
        criteria: RoomCorrectionPostApplyCriteria
    ) throws -> RoomCorrectionBandedResponse {
        // E21 S15 part 3j (G115): the banded DFT and group delay run in the core.
        let centres = criteria.centres(sampleRate: sampleRate)
        var magnitude = [Double](repeating: 0, count: centres.count)
        var delay = [Double](repeating: 0, count: centres.count)
        let status = n60_measure_postapply_banded(
            impulse, UInt64(impulse.count), originFrame, Int64(preFrames), criteria.analysisSeconds, sampleRate,
            UInt32(max(0, criteria.bandsPerOctave)), centres, UInt64(centres.count), &magnitude, &delay)
        guard status == N60_MEASURE_OK else { throw RoomCorrectionPostApplyError.invalidImpulse }
        return RoomCorrectionBandedResponse(centres: centres, magnitudeDB: magnitude, groupDelaySeconds: delay)
    }

    /// The prediction at the main seat: the room (its impulse response) through the published stage.
    static func prediction(
        roomImpulse: [Float], roomArrivalFrames: Double, stage: RoomCorrectionLaneStage, declaredLatencyFrames: UInt32,
        sampleRate: Double, criteria: RoomCorrectionPostApplyCriteria
    ) throws -> RoomCorrectionBandedResponse {
        let room = try bandedResponse(
            impulse: roomImpulse, originFrame: roomArrivalFrames, preFrames: Int(0.005 * sampleRate), sampleRate: sampleRate, criteria: criteria)
        let centres = room.centres
        let eps = N60_MEASURE_POSTAPPLY_EPS
        let lower = centres.map { $0 * (1 - eps) }, upper = centres.map { $0 * (1 + eps) }
        let both = try RoomCorrectionCore.filterResponse(
            sampleRate: sampleRate, taps: stage.taps, twoBand: stage.twoBand, declaredLatencyFrames: declaredLatencyFrames,
            frequencies: centres + lower + upper)
        let n = centres.count
        var magnitude = [Double](repeating: 0, count: n), delay = [Double](repeating: 0, count: n)
        guard both.magnitudeDB.count >= n, both.phaseRadians.count >= 3 * n,
              n60_measure_postapply_combine(
                  room.magnitudeDB, room.groupDelaySeconds, both.magnitudeDB, both.phaseRadians, centres, UInt64(n),
                  &magnitude, &delay) == N60_MEASURE_OK
        else { throw RoomCorrectionPostApplyError.invalidImpulse }
        return RoomCorrectionBandedResponse(centres: centres, magnitudeDB: magnitude, groupDelaySeconds: delay)
    }

    /// The deconvolved impulse response of a capture of the generator's sweep (synchronised ESS, level 0 dBFS peak) and the
    /// sub-sample position of its direct arrival.
    static func impulseResponse(
        capture: [Float], sweepStartHz: Double, sweepEndHz: Double, sweepFrames: Int, sampleRate: Double
    ) throws -> (impulse: [Float], arrivalFrames: Double) {
        let sweep = try MeasurementCore.makeSweep(
            sampleRate: sampleRate, startFrequencyHz: sweepStartHz, endFrequencyHz: sweepEndHz,
            durationSeconds: Double(sweepFrames) / sampleRate, levelDBFS: 0, fadeSeconds: 0.05, synchronised: true)
        let ir = try MeasurementCore.deconvolve(excitation: sweep.samples, observed: capture, regularizationRatio: 1e-6)
        // The linear impulse is the largest peak in the first half; harmonic impulses sit at negative (circular) time.
        let half = max(2, ir.count / 2)
        let best = Int(n60_measure_abs_argmax(ir, UInt64(min(half, ir.count))))
        let arrival = try MeasurementCore.peakPosition(in: ir, range: max(0, best - 4)..<min(ir.count, best + 5))
        return (ir, arrival)
    }

    /// Design note 9 acceptance: measured against predicted at the main seat.
    static func evaluate(
        designID: String, sampleRate: Double, predicted: RoomCorrectionBandedResponse, measured: RoomCorrectionBandedResponse,
        criteria: RoomCorrectionPostApplyCriteria, date: Date = Date()
    ) -> RoomCorrectionPostApplyReport {
        guard predicted.centres == measured.centres, !predicted.centres.isEmpty else {
            return failure(designID, sampleRate, .analysisFailed, "bands differ", criteria, date)
        }
        let n = predicted.centres.count
        // The generator level is not known to the verifier: compare shapes about the mean level (in the core).
        var offset = 0.0, worst = 0.0
        guard predicted.magnitudeDB.count == n, measured.magnitudeDB.count == n,
              n60_measure_postapply_shape_error(
                  predicted.magnitudeDB, measured.magnitudeDB, UInt64(n), &offset, &worst) == N60_MEASURE_OK
        else { return failure(designID, sampleRate, .analysisFailed, "bands differ", criteria, date) }
        let predictedExcess = predicted.excessGroupDelaySeconds
        let measuredExcess = measured.excessGroupDelaySeconds
        var outcome = RoomCorrectionPostApplyOutcome.passed
        var detail = "Worst 1/6-octave error \(String(format: "%.2f", worst)) dB."
        guard predictedExcess.isFinite, measuredExcess.isFinite else {
            return failure(designID, sampleRate, .analysisFailed, "group delay is not finite", criteria, date)
        }
        if worst > criteria.magnitudeToleranceDB {
            outcome = .magnitudeMismatch
        } else if measuredExcess > predictedExcess + criteria.groupDelayMarginSeconds {
            outcome = .groupDelayMismatch
            detail = "Excess group delay \(String(format: "%.2f", measuredExcess * 1_000)) ms against a predicted "
                + "\(String(format: "%.2f", predictedExcess * 1_000)) ms."
        }
        return RoomCorrectionPostApplyReport(
            designID: designID, sampleRate: sampleRate, outcome: outcome, detail: detail, centres: predicted.centres,
            predictedDB: predicted.magnitudeDB, measuredDB: measured.magnitudeDB.map { $0 - offset },
            maxMagnitudeErrorDB: worst, predictedExcessGroupDelaySeconds: predictedExcess,
            measuredExcessGroupDelaySeconds: measuredExcess, criteria: criteria, date: date)
    }

    static func failure(
        _ designID: String, _ sampleRate: Double, _ outcome: RoomCorrectionPostApplyOutcome, _ detail: String,
        _ criteria: RoomCorrectionPostApplyCriteria, _ date: Date = Date()
    ) -> RoomCorrectionPostApplyReport {
        RoomCorrectionPostApplyReport(
            designID: designID, sampleRate: sampleRate, outcome: outcome, detail: detail, centres: [], predictedDB: [],
            measuredDB: [], maxMagnitudeErrorDB: 0, predictedExcessGroupDelaySeconds: 0, measuredExcessGroupDelaySeconds: 0,
            criteria: criteria, date: date)
    }
}

/// Part (a) of design note 9: the checks on the published filter before anything is played.
struct RoomCorrectionPredictionCheck: Equatable, Codable, Sendable {
    var passed: Bool
    var rmsErrorDB: Double
    var reasons: [String]

    static let maximumRMSErrorDB = 2.5

    /// The stage against the design's grid: magnitude agreement over the correction range, finite taps, and a declared
    /// latency that covers the filter's main tap (no pre-ringing beyond the budget).
    static func check(
        stage: RoomCorrectionLaneStage, grid: RoomCorrectionGridDesign, sampleRate: Double,
        declaredLatencyFrames: UInt32, latencyMode: RoomCorrectionLatencyMode, criteria: RoomCorrectionPostApplyCriteria,
        kind: RoomCorrectionCorrectionKind = .levelAndTiming
    ) throws -> RoomCorrectionPredictionCheck {
        // E38 S4 (note 7): a timing-only lane's zero-dB grid is checked as an all-pass (`rmsErrorDB` then holds the
        // largest level change in dB).
        if kind.synthesisKind(for: grid) == .timingOnly {
            return try RoomCorrectionTimingOnlyCheck.check(
                stage: stage, sampleRate: sampleRate, declaredLatencyFrames: declaredLatencyFrames, latencyMode: latencyMode)
        }
        var reasons: [String] = []
        if !stage.taps.allSatisfy({ $0.isFinite }) || !(stage.twoBand?.lowTaps.allSatisfy { $0.isFinite } ?? true) {
            reasons.append("The filter contains non-finite taps.")
        }
        let budgetFrames = latencyMode.budgetSeconds * sampleRate
        if Double(declaredLatencyFrames) > budgetFrames + 1 {
            reasons.append("The declared latency exceeds the \(latencyMode) budget.")
        }
        if stage.twoBand == nil, !stage.taps.isEmpty,
           Double(n60_measure_abs_argmax(stage.taps, UInt64(stage.taps.count))) > Double(declaredLatencyFrames) + 1 {
            reasons.append("The main tap sits after the declared latency.")
        }
        let all = try RoomCorrectionCore.gridFrequencies()
        let top = n60_measure_postapply_top_hz(criteria.highHz, sampleRate)
        let indices = all.indices.filter { all[$0] >= criteria.lowHz && all[$0] <= top }
        let measured = try RoomCorrectionCore.filterResponse(
            sampleRate: sampleRate, taps: stage.taps, twoBand: stage.twoBand, declaredLatencyFrames: declaredLatencyFrames,
            frequencies: indices.map { all[$0] })
        let designed = indices.map { grid.correctionDB[$0] }
        let rms = n60_measure_rms_difference(measured.magnitudeDB, designed, UInt64(min(designed.count, measured.magnitudeDB.count)))
        if rms > maximumRMSErrorDB { reasons.append("The filter departs from the design by \(String(format: "%.2f", rms)) dB RMS.") }
        return RoomCorrectionPredictionCheck(passed: reasons.isEmpty, rmsErrorDB: rms, reasons: reasons)
    }
}
