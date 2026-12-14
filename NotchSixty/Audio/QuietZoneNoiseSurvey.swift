import Foundation

/// E4 S28: the noise survey before arming. Pure control-plane maths on a third-octave spectrum; it never
/// touches the arm or output path and is not called from an audio callback.
///
/// The annoyance figures are ESTIMATES from public material only (owner, 28 Oct 2026: no licensed
/// standards). They are not ISO 532 or DIN 45680 values and are labelled that way everywhere.
/// - A and C weightings: the closed-form analogue responses of IEC 61672 (published pole frequencies).
/// - Loudness: a stationary Zwicker-style estimate (Zwicker and Fastl, Psychoacoustics): Bark scale,
///   spreading slopes, core loudness N' = 0.08 (E_TQ/E0)^0.23 [(0.5 + 0.5 E/E_TQ)^0.23 - 1], with the
///   threshold in quiet from Terhardt's published approximation.
enum QuietZoneNoiseWeighting {
    // E21 S15 part 3e (G104): the weightings, Bark scale and threshold in quiet run in the core (n60/anc_design.h v3).

    /// A-weighting in dB (0 dB at 1 kHz).
    static func aWeightingDB(_ f: Double) -> Double { n60_aqz_a_weighting_db(f) }

    /// C-weighting in dB (0 dB at 1 kHz).
    static func cWeightingDB(_ f: Double) -> Double { n60_aqz_c_weighting_db(f) }

    /// Bark (critical-band rate) of a frequency (Zwicker and Terhardt).
    static func bark(_ f: Double) -> Double { n60_aqz_bark(f) }

    /// Threshold in quiet, dB SPL (Terhardt).
    static func thresholdInQuietDB(_ f: Double) -> Double { n60_aqz_threshold_in_quiet_db(f) }
}

/// One third-octave band of the survey: its level in dB SPL.
struct QuietZoneSurveyBand: Equatable, Sendable {
    let centerHz: Double
    let levelDB: Double
    /// Temporal standard deviation of the level in dB over the capture (steadiness).
    let spreadDB: Double
    /// The quietest the band gets across the capture, dB (the floor the noise sits on).
    let floorDB: Double
}

struct QuietZoneAnnoyanceEstimate: Equatable, Sendable {
    /// Estimated stationary loudness in sone (a Zwicker-style estimate, NOT an ISO 532 value).
    let loudnessSone: Double
    let dBA: Double
    let dBC: Double
    /// dB(C) - dB(A): large values mean the noise is dominated by low frequencies.
    var lowFrequencyIndicatorDB: Double { dBC - dBA }
    var isLowFrequencyDominated: Bool { lowFrequencyIndicatorDB >= QuietZoneNoiseSurvey.lowFrequencyIndicatorThresholdDB }
    /// Always true; the label the UI shows beside the figures.
    var isEstimate: Bool { true }
}

enum QuietZoneNoiseClass: String, Codable, Equatable, Sendable {
    /// Steady 20-150 Hz tone well above the floor: the tonal canceller handles it without a head start.
    case cancellableTonal
    /// 20-150 Hz but not steady: needs a reference microphone ahead of the seat (S24).
    case needsReference
    /// Above the physical envelope: not cancelled; offered to ambient compensation masking.
    case aboveEnvelope
    /// Within 6 dB of the floor, or below 20 Hz: nothing to gain.
    case negligible
}

struct QuietZoneNoiseFinding: Equatable, Sendable {
    let centerHz: Double
    let noiseClass: QuietZoneNoiseClass
    let levelDB: Double
    /// Predicted reduction in dB (0 when not cancellable).
    let predictedReductionDB: Double
}

struct QuietZoneNoiseSurveyReport: Equatable, Sendable {
    let findings: [QuietZoneNoiseFinding]
    let before: QuietZoneAnnoyanceEstimate
    /// Annoyance with the predicted reductions applied (the remainder is what stays audible).
    let predictedAfter: QuietZoneAnnoyanceEstimate
    /// Frequencies above the envelope that masking could help with; the user chooses.
    let maskingSuggestionHz: [Double]
    /// Plain-language statements for the card, including the physical envelope.
    let statements: [String]
}

enum QuietZoneNoiseSurvey {
    /// Tonal prediction cap, dB (the offline solve plus real-room limits). The envelope limits live in the core
    /// (`N60_AQZ_NOISE_*` in anc_design.h, E21 S15 part 3j G114); `n60_aqz_noise_band` applies them.
    static let maximumTonalReductionDB = N60_AQZ_NOISE_MAX_TONAL_REDUCTION_DB
    static let lowFrequencyIndicatorThresholdDB = 10.0
    /// Plain text of docs/ANC_QUALIFICATION.md section 1.
    static let envelopeStatement =
        "Quiet Zone cancels steady low-frequency noise (about 20-150 Hz) such as fans and hum. "
        + "It cannot cancel speech, random sounds or anything above about 150 Hz."

    /// The core's class and predicted reduction for one band (E21 S15 part 3e).
    private static func coreBand(_ band: QuietZoneSurveyBand, coherence: Double?) -> n60_aqz_noise_band_result {
        var result = n60_aqz_noise_band_result()
        n60_aqz_noise_band(
            band.centerHz, band.levelDB, band.spreadDB, band.floorDB,
            coherence == nil ? 0 : 1, coherence ?? 0, &result)
        return result
    }

    private static func noiseClass(_ value: Int32) -> QuietZoneNoiseClass {
        switch value {
        case N60_AQZ_NOISE_CANCELLABLE_TONAL: return .cancellableTonal
        case N60_AQZ_NOISE_NEEDS_REFERENCE: return .needsReference
        case N60_AQZ_NOISE_ABOVE_ENVELOPE: return .aboveEnvelope
        default: return .negligible
        }
    }

    static func classify(_ band: QuietZoneSurveyBand) -> QuietZoneNoiseClass {
        noiseClass(coreBand(band, coherence: nil).noiseClass)
    }

    /// Said when the band statistics could not be computed (E21 S15 part 3p): the survey is unusable, so the card must
    /// not read it as a room with nothing to cancel.
    static let unusableStatement =
        "The noise survey could not be worked out this time, so it says nothing about the noise here. Run it again."

    /// The report for the accumulated bands; nil bands (the core could not compute the floors) give the unusable report.
    static func report(bands: [QuietZoneSurveyBand]?, coherence: Double?) -> QuietZoneNoiseSurveyReport {
        guard let bands else { return unusable() }
        return survey(bands: bands, coherence: coherence)
    }

    /// No findings and no predictions, only the envelope and the unusable statement.
    static func unusable() -> QuietZoneNoiseSurveyReport {
        let none = annoyance(bands: [])
        return QuietZoneNoiseSurveyReport(
            findings: [], before: none, predictedAfter: none, maskingSuggestionHz: [],
            statements: [envelopeStatement, unusableStatement])
    }

    /// `coherence` is the S24 broadband coherence in [0, 1], or nil when no reference was surveyed.
    static func survey(bands: [QuietZoneSurveyBand], coherence: Double?) -> QuietZoneNoiseSurveyReport {
        var findings: [QuietZoneNoiseFinding] = []
        var masking: [Double] = []
        for band in bands.sorted(by: { $0.centerHz < $1.centerHz }) {
            let result = coreBand(band, coherence: coherence)
            if result.suggestMasking != 0 {
                masking.append(band.centerHz)
            }
            findings.append(QuietZoneNoiseFinding(
                centerHz: band.centerHz, noiseClass: noiseClass(result.noiseClass), levelDB: band.levelDB,
                predictedReductionDB: result.predictedReductionDB))
        }
        let before = annoyance(bands: bands.map { ($0.centerHz, $0.levelDB) })
        let reducedByHz = Dictionary(uniqueKeysWithValues: findings.map { ($0.centerHz, $0.predictedReductionDB) })
        let after = annoyance(bands: bands.map { ($0.centerHz, $0.levelDB - (reducedByHz[$0.centerHz] ?? 0)) })
        var statements = [envelopeStatement]
        let tonal = findings.filter { $0.noiseClass == .cancellableTonal }
        let ref = findings.filter { $0.noiseClass == .needsReference }
        if tonal.isEmpty && ref.isEmpty {
            statements.append("No steady low-frequency noise stands out here, so there is little for Quiet Zone to cancel.")
        }
        if !tonal.isEmpty {
            statements.append("Steady tones found at \(list(tonal.map(\.centerHz))) Hz can be canceled without a reference microphone.")
        }
        if !ref.isEmpty {
            statements.append(coherence == nil
                ? "Low-frequency noise at \(list(ref.map(\.centerHz))) Hz is not steady; it needs a reference microphone nearer the source."
                : "Low-frequency noise at \(list(ref.map(\.centerHz))) Hz is limited by how well the reference microphone hears it.")
        }
        if !masking.isEmpty {
            statements.append("Noise above 150 Hz cannot be canceled. Ambient compensation masking can help; you choose.")
        }
        statements.append("Loudness figures are estimates, not ISO 532 or DIN 45680 values.")
        return QuietZoneNoiseSurveyReport(
            findings: findings, before: before, predictedAfter: after,
            maskingSuggestionHz: masking, statements: statements)
    }

    /// Predicted reduction against the achieved one (S16 readout), in dB. Positive: achieved less than predicted.
    static func shortfallDB(predicted: Double, achieved: Double) -> Double { predicted - achieved }

    /// Setup guidance for near-field placement.
    static let nearFieldGuidance = [
        "Put a speaker close to the listening position (bedside or behind the headrest). Near-field speakers are the strongest actuators for a small quiet zone.",
        "Place the seat microphone where the head will be, and keep the head within a few centimeters of it.",
        "Keep the reference microphone between the noise source and the seat, as far ahead as practical."
    ]

    private static func list(_ values: [Double]) -> String {
        values.map { String(Int($0.rounded())) }.joined(separator: ", ")
    }

    // MARK: Annoyance

    static func annoyance(bands: [(Double, Double)]) -> QuietZoneAnnoyanceEstimate {
        let centers = bands.map(\.0)
        let levels = bands.map(\.1)
        let count = UInt32(bands.count)
        return QuietZoneAnnoyanceEstimate(
            loudnessSone: n60_aqz_loudness_sone(centers, levels, count),
            dBA: n60_aqz_weighted_level_db(centers, levels, count, 0),
            dBC: n60_aqz_weighted_level_db(centers, levels, count, 1))
    }

    /// Stationary loudness estimate in sone from third-octave levels in dB SPL (core).
    static func loudness(bands: [(Double, Double)]) -> Double {
        n60_aqz_loudness_sone(bands.map(\.0), bands.map(\.1), UInt32(bands.count))
    }

    static func barkToHz(_ z: Double) -> Double { n60_aqz_bark_to_hz(z) }
}
