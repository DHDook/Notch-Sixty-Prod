import Foundation

/// E38 I15 S35: Swift face of the two-tone IMD and DFD maths (`n60/measure.h` v29). Offline only: every call may
/// allocate and runs on an analysis task, never an audio callback. Tone choice, scaling and the product percentages are
/// all the core's; this file only marshals.
extension MeasurementCore {
    enum TwoToneKind: Sendable {
        case smpte
        case dfd

        var coreValue: UInt32 {
            switch self {
            case .smpte: return N60_MEASURE_TWOTONE_SMPTE
            case .dfd: return N60_MEASURE_TWOTONE_DFD
            }
        }
    }

    /// One two-tone result: the core's percentages, with its upper-bound flags (a product within 3 dB of the noise floor
    /// is never reported as a value).
    struct TwoToneResult: Codable, Equatable, Sendable {
        var d2Percent: Double
        var d3Percent: Double
        var totalPercent: Double
        var totalDB: Double
        /// The total is an upper bound: a product behind it is below the noise floor.
        var totalIsUpperBound: Bool
        /// DFD only: the upper third-order product is above 0.45 fs, so d3 uses the lower product alone.
        var upperProductUnmeasured: Bool

        var isFinite: Bool {
            d2Percent.isFinite && d3Percent.isFinite && totalPercent.isFinite && totalDB.isFinite
        }
    }

    /// `band` is a routed way's pass band (E38 I15 S36); nil is the open full band. The core picks the tones from it.
    static func twoToneParams(
        kind: TwoToneKind, sampleRate: Double, peakDBFS: Double, band: ClosedRange<Double>? = nil
    ) -> n60_measure_twotone_params {
        var p = n60_measure_twotone_params()
        n60_measure_twotone_defaults(kind.coreValue, sampleRate, peakDBFS, &p)
        if let band {
            p.band_low_hz = band.lowerBound
            p.band_high_hz = band.upperBound
        }
        return p
    }

    /// Whether the core can place this pair inside `band` (false: `N60_MEASURE_ERR_BAND_TOO_NARROW`, e.g. SMPTE on a
    /// tweeter way, G138).
    static func twoToneFits(kind: TwoToneKind, sampleRate: Double, band: ClosedRange<Double>?) -> Bool {
        var p = twoToneParams(kind: kind, sampleRate: sampleRate, peakDBFS: -60, band: band)
        var plan = n60_measure_twotone_plan()
        return n60_measure_twotone_tones(&p, &plan) == N60_MEASURE_OK
    }

    /// One period of the pair at `peakDBFS` for this rate (the standard full-band tones, or the band's tones).
    static func makeTwoTonePeriod(
        kind: TwoToneKind, sampleRate: Double, peakDBFS: Double, band: ClosedRange<Double>? = nil
    ) throws -> [Float] {
        var p = twoToneParams(kind: kind, sampleRate: sampleRate, peakDBFS: peakDBFS, band: band)
        guard p.period_frames > 0 else { throw MeasurementAnalysisError.invalidArguments }
        var out = [Float](repeating: 0, count: Int(p.period_frames))
        let status = out.withUnsafeMutableBufferPointer {
            n60_measure_twotone_generate(&p, $0.baseAddress, UInt64($0.count))
        }
        guard status == N60_MEASURE_OK else { throw twoToneError(status) }
        return out
    }

    /// `periods` whole periods of `capture` from `startFrame`.
    static func analyzeTwoTone(
        kind: TwoToneKind, capture: [Float], startFrame: Int, periods: Int, sampleRate: Double, peakDBFS: Double,
        band: ClosedRange<Double>? = nil
    ) throws -> TwoToneResult {
        var p = twoToneParams(kind: kind, sampleRate: sampleRate, peakDBFS: peakDBFS, band: band)
        guard startFrame >= 0, periods > 0 else { throw MeasurementAnalysisError.invalidArguments }
        var out = n60_measure_twotone_result()
        let status = capture.withUnsafeBufferPointer {
            n60_measure_twotone_analyze(&p, $0.baseAddress, UInt64($0.count), UInt64(startFrame), UInt32(periods), &out)
        }
        guard status == N60_MEASURE_OK else { throw twoToneError(status) }
        return TwoToneResult(
            d2Percent: out.d2_percent, d3Percent: out.d3_percent, totalPercent: out.total_percent,
            totalDB: out.total_db, totalIsUpperBound: out.total_upper_bound != 0,
            upperProductUnmeasured: out.upper_unmeasured != 0)
    }

    private static func twoToneError(_ status: Int32) -> MeasurementAnalysisError {
        status == N60_MEASURE_ERR_ALLOC ? .allocationFailed : .invalidArguments
    }
}
