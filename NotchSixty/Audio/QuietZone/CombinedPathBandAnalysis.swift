import Foundation

// E26 S2: per-band analysis of a measured combined path (feed to microphone, through the app splitter or the
// receiver). Pure control-plane maths: nothing here touches the engine, arms or enables anything. A later slice (S5)
// feeds the results to `SubAwareAncReadiness`.
//
// Method: for the impulse response h[n], the group delay at angular frequency w is
//   tau(w) = Re( DFT{n h[n]}(w) / DFT{h}(w) ) / fs,
// which needs no filter, so a narrow band (20 Hz is about 4.6 Hz wide) has no filter delay to subtract. A band's delay
// is the |H|^2-weighted mean of tau over the band's edge-to-edge frequencies. It includes the sub's low-pass group
// delay, any app all-pass and the receiver's processing, which is the delay the anti-noise really sees. Specified in
// seconds and hertz, so the answer is the same at every device rate.

struct CombinedPathBand: Equatable, Sendable {
    var centerHz: Double
    var lowHz: Double
    var highHz: Double
    /// Mean path magnitude over the band, linear (the impulse response is in feed units per microphone unit).
    var gain: Double
    /// Anti-noise delay for the band, seconds. nil when the sweep put too little energy in the band.
    var delaySeconds: Double?

    var gainDB: Double { n60_anc_amplitude_db_floor(gain, 1e-12) }
}

enum CombinedPathBandAnalyzer {
    /// Third-octave centres 20-500 Hz (design 5), from the grid the core analysis walks (E21 S15 part 3p).
    static let centersHz: [Double] = {
        var out = [Double](repeating: 0, count: Int(N60_ANC_PATH_BAND_CAPACITY))
        let count = Int(n60_anc_path_band_centres(&out, UInt32(out.count)))
        return Array(out.prefix(min(count, out.count)))
    }()
    /// A band more than this far below the strongest band has no usable delay.
    static let silenceFloorDB = N60_ANC_PATH_SILENCE_FLOOR_DB
    static let frequenciesPerBand = Int(N60_ANC_PATH_BAND_FREQUENCIES)

    /// E21 S15 part 3l: the band DFTs, group delays and silence floor run in the core (n60_anc_combined_path_bands).
    static func analyze(impulseResponse h: [Float], sampleRate: Double) -> [CombinedPathBand] {
        var out = [n60_anc_path_band](repeating: n60_anc_path_band(), count: Int(N60_ANC_PATH_BAND_CAPACITY))
        let count = Int(n60_anc_combined_path_bands(h, UInt32(h.count), sampleRate, &out, UInt32(out.count)))
        return out.prefix(count).map { band in
            CombinedPathBand(
                centerHz: band.centerHz, lowHz: band.lowHz, highHz: band.highHz, gain: band.gain,
                delaySeconds: band.delaySeconds.isNaN ? nil : band.delaySeconds
            )
        }
    }
}

/// Per-band feed-forward eligibility (design 5): a band runs feed-forward only where the reference lead covers the
/// band's anti-noise delay plus the required reserve. Bands that fail are left to the tonal canceller, which is
/// predictive and has no latency gate.
struct PerBandAncEligibility: Equatable, Sendable {
    struct Band: Equatable, Sendable {
        var centerHz: Double
        var delaySeconds: Double?
        var result: TwoChannelAncEligibility
        var isEligible: Bool { if case .eligible = result { return true } else { return false } }
    }

    var bands: [Band]
    var feedForwardBandsHz: [Double] { bands.filter(\.isEligible).map(\.centerHz) }
    /// Bands left to the tonal canceller, with the reason each was excluded.
    var tonalOnly: [(centerHz: Double, reason: String)] {
        bands.compactMap { b in
            if case .refused(let reason) = b.result { return (b.centerHz, reason) }
            return nil
        }
    }
    var anyFeedForward: Bool { bands.contains(where: \.isEligible) }

    static func evaluate(
        arrangement: SystemArrangement, bands: [CombinedPathBand], conservativePreviewSeconds: Double?,
        requiredReserveSeconds: Double = QuietZoneFeedForwardBudgetAnalyzer.requiredReserveSeconds,
        allowClassA: Bool = false
    ) -> PerBandAncEligibility {
        PerBandAncEligibility(bands: bands.map { band in
            guard let delay = band.delaySeconds else {
                return Band(
                    centerHz: band.centerHz, delaySeconds: nil,
                    result: .refused(reason: "The sweep put too little energy in this band to measure its delay."))
            }
            // The path's delay is the whole feed's latency for this band.
            let result = TwoChannelAncEligibility.evaluate(
                arrangement: arrangement, feedLatencyUpperBoundSeconds: max(0, delay),
                conservativePreviewSeconds: conservativePreviewSeconds, requiredReserveSeconds: requiredReserveSeconds,
                allowClassA: allowClassA)
            return Band(centerHz: band.centerHz, delaySeconds: delay, result: result)
        })
    }
}

/// The open-preout check (design 10a): the declaration says the receiver adds no crossover or timing, so the measured
/// path must match the path the app's own settings predict. `expected` is the same analysis of the app's own model
/// (its bass management rendered alone); the caller supplies it.
enum OpenPreoutCheck {
    static let refusal = "Your receiver seems to add its own crossover. Choose Calibrated LFE out, or turn its crossover off."
    static let gainToleranceDB = 3.0

    /// nil: the measured path is explained by the app's settings. Otherwise the refusal text. Compared over bands both
    /// analyses could measure; fewer than three shared bands cannot confirm the declaration, so it is refused.
    ///
    /// `removingCommonOffset` (E26 S6b): a measurement at the seat also contains the speakers and the room, which add one
    /// broadband delay and level the app's own model does not have. With it set, the median level and delay difference
    /// over the shared bands is removed first, so only a difference in shape (an extra low-pass, a band-dependent delay)
    /// counts. The tolerances are unchanged. Room modes can still move single bands; E22 checks the margin on the bench.
    static func refusal(
        measured: [CombinedPathBand], expected: [CombinedPathBand], sampleRate: Double,
        removingCommonOffset: Bool = false
    ) -> String? {
        // One fd sample: the drive rate of the E4 analysis, at most 48 kHz.
        let oneSample = sampleRate > 0 ? 1.0 / min(sampleRate, 48_000) : .infinity
        var pairs: [(gain: Double, delay: Double)] = []
        for (m, e) in zip(measured, expected) {
            guard let md = m.delaySeconds, let ed = e.delaySeconds else { continue }
            pairs.append((m.gainDB - e.gainDB, md - ed))
        }
        guard pairs.count >= 3 else { return refusal }
        var gainOffset = 0.0, delayOffset = 0.0
        if removingCommonOffset {
            gainOffset = median(pairs.map(\.gain))
            delayOffset = median(pairs.map(\.delay))
        }
        for pair in pairs where abs(pair.gain - gainOffset) > gainToleranceDB || abs(pair.delay - delayOffset) > oneSample {
            return refusal
        }
        return nil
    }

    private static func median(_ values: [Double]) -> Double {
        var scratch = values
        return n60_measure_median(&scratch, UInt64(scratch.count))
    }
}
