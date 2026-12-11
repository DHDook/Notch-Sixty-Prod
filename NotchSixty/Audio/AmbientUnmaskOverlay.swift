import Foundation

/// E4 S30a: the control-plane side of the AMBIENT stage's section trailer (graph ABI v32). The conversation-unmasking
/// planner (`ConversationUnmaskingPlanner`) plans 17 third-octave cuts; this fits 17 live cut-only peaking sections to
/// them, models the realised response for the UI, checks the safety limits, and appends the trailer to the AMBIENT
/// stage's parameter list. Pure maths on numbers: no audio, no file, no engine state. Not called from an audio
/// callback. Nothing in production builds a non-nil cut list until S30c wires the controller (G6, G7).
///
/// Realisation (design note decision 2): peaking sections at the SII centres, Q one third octave, gains from a
/// projected least-squares fit of the realised response (dB, RBJ cookbook peaking) to the planned cuts at the 17
/// centres and the 16 midpoints, three iterations, each gain clamped to -8...0 dB. Cuts only: the overlay never boosts.
/// The fit and the response maths run in the core (`n60_measure_unmask_*`, E21 S15 part 3f); this file gathers the
/// plan, calls the core and builds the stage parameter list.
enum AmbientUnmaskOverlay {
    static let sectionCount = 17
    static let centersHz: [Double] = SpeechIntelligibilityBands.centersHz
    /// One third octave: Q = 1 / (2^(1/6) - 2^(-1/6)).
    static let sectionQ = n60_measure_unmask_section_q()
    /// Planned cut limit per band (dB, positive), the lower bound of a section gain, and the limit on the realised
    /// cut at any frequency (the sections' skirts add).
    static let maximumPlannedCutDB = N60_MEASURE_UNMASK_MAX_PLANNED_CUT_DB
    static let minimumSectionGainDB = N60_MEASURE_UNMASK_MIN_SECTION_GAIN_DB
    static let maximumRealisedCutDB = N60_MEASURE_UNMASK_MAX_REALISED_CUT_DB
    /// The core refuses a section above 0.45 fs; the overlay leaves such a section at 0 dB (it is not sent as a cut).
    static let highestSectionFraction = N60_MEASURE_UNMASK_HIGHEST_SECTION_FRACTION
    static let fitIterations = Int(N60_MEASURE_UNMASK_FIT_ITERATIONS)

    /// The ambient stage's fixed part: level dB, then (Hz, dB, Q) for the low shelf, presence peak and detail shelf.
    static let neutralBase: [Float] = [
        0,
        Float(AmbientCompensationResponseModel.lowShelfFrequencyHz), 0, Float(AmbientCompensationResponseModel.lowShelfQ),
        Float(AmbientCompensationResponseModel.presenceFrequencyHz), 0, Float(AmbientCompensationResponseModel.presenceQ),
        Float(AmbientCompensationResponseModel.detailShelfFrequencyHz), 0, Float(AmbientCompensationResponseModel.detailShelfQ),
    ]

    /// True for 17 finite planned cuts, each 0...6 dB (positive numbers are cuts). The planner's own limits are the
    /// same; this is the re-check before anything reaches the stage.
    static func isValid(plannedCutsDB cuts: [Double]) -> Bool {
        cuts.count == sectionCount
            && cuts.allSatisfy { $0.isFinite && $0 >= 0 && $0 <= maximumPlannedCutDB }
    }

    /// Section gains (dB, each -8...0) realising `plannedCutsDB` (positive cuts) at `sampleRate`, or nil when the
    /// plan is invalid. A section above 0.45 fs (a low device rate) is held at 0 dB and left out of the fit.
    static func sectionGains(plannedCutsDB cuts: [Double], sampleRate: Double) -> [Double]? {
        guard isValid(plannedCutsDB: cuts), sampleRate.isFinite, sampleRate > 0 else { return nil }
        var gains = [Double](repeating: 0, count: sectionCount)
        let status = cuts.withUnsafeBufferPointer { c in
            gains.withUnsafeMutableBufferPointer { n60_measure_unmask_section_gains(c.baseAddress, sampleRate, $0.baseAddress) }
        }
        return status == N60_MEASURE_OK ? gains : nil
    }

    /// Realised response (dB) of the sections alone, log-spaced from 20 Hz to 0.45 fs (or 20 kHz).
    static func response(
        sectionGainsDB gains: [Double], sampleRate: Double, pointCount: Int = 160
    ) -> [AmbientCompensationResponsePoint] {
        guard gains.count == sectionCount, sampleRate.isFinite, sampleRate > 400, pointCount >= 8 else { return [] }
        var frequencies = [Double](repeating: 0, count: pointCount)
        frequencies.withUnsafeMutableBufferPointer {
            n60_measure_log_spaced(20, min(20_000.0, sampleRate * highestSectionFraction), UInt32(pointCount), $0.baseAddress)
        }
        return frequencies.map { f in
            AmbientCompensationResponsePoint(frequencyHz: f, gainDB: response(gainsDB: gains, atHz: f, sampleRate: sampleRate))
        }
    }

    /// Response of the sections for a planned cut list (UI curve); empty when the plan is invalid.
    static func response(plannedCutsDB cuts: [Double], sampleRate: Double, pointCount: Int = 160)
        -> [AmbientCompensationResponsePoint] {
        guard let gains = sectionGains(plannedCutsDB: cuts, sampleRate: sampleRate) else { return [] }
        return response(sectionGainsDB: gains, sampleRate: sampleRate, pointCount: pointCount)
    }

    /// The AMBIENT stage parameter list with the trailer appended: the fixed ten values (`base`, or neutral bands when
    /// the kernel snapshot left ambient off), then n = 17 and (Hz, dB, Q) per section. nil when the plan is invalid,
    /// `base` is not the ten-value form, or the rate cannot hold the sections; the caller then keeps the plain stage.
    static func stageParameters(base: [Float]?, plannedCutsDB cuts: [Double], sampleRate: Double) -> [Float]? {
        let fixed = base ?? neutralBase
        guard fixed.count == 10, let gains = sectionGains(plannedCutsDB: cuts, sampleRate: sampleRate) else { return nil }
        var params = fixed
        params.append(Float(sectionCount))
        for i in 0..<sectionCount {
            // A section the rate cannot hold sits at the last usable centre's neighbour: 0 dB, inside the legal range.
            let hz = min(centersHz[i], sampleRate * highestSectionFraction)
            params.append(Float(hz))
            params.append(Float(max(minimumSectionGainDB, min(0, gains[i]))))
            params.append(Float(sectionQ))
        }
        return params
    }

    // MARK: Response maths (core)

    /// Summed response (dB) of 17 sections at `f`; 0 for any other gain count.
    static func response(gainsDB gains: [Double], atHz f: Double, sampleRate: Double) -> Double {
        guard gains.count == sectionCount else { return 0 }
        return gains.withUnsafeBufferPointer { n60_measure_unmask_response_db($0.baseAddress, f, sampleRate) }
    }

    /// Deepest realised response (dB) of 17 sections over 512 log-spaced points from 20 Hz to 0.45 fs.
    static func minimumResponseDB(gainsDB gains: [Double], sampleRate: Double) -> Double {
        guard gains.count == sectionCount else { return 0 }
        return gains.withUnsafeBufferPointer { n60_measure_unmask_minimum_response_db($0.baseAddress, sampleRate) }
    }

    /// RBJ cookbook peaking magnitude in dB; the core designs the same filter.
    static func peakingDB(centreHz: Double, gainDB: Double, atHz f: Double, sampleRate: Double) -> Double {
        n60_measure_unmask_peaking_db(centreHz, gainDB, f, sampleRate)
    }
}
