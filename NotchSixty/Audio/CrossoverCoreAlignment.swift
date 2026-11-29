import Foundation

/// Swift face of the measured-alignment maths in `n60/xover.h` (ABI v6, E8 S15). Offline only: control and UI threads,
/// never an audio callback. The derivation is in the header.
extension CrossoverCore {
    /// One way's measured response as installed, at one microphone position. Phase is unwrapped along the grid with the
    /// bulk arrival delay removed (as the measurement analysis writes it); `arrivalSeconds` is that delay.
    struct AlignmentResponse: Equatable, Sendable {
        var frequenciesHz: [Double]
        var magnitudeDB: [Double]
        var phaseRadians: [Double]
        var arrivalSeconds: Double

        /// The same response after a correction was installed on the way (what a later pair must be designed against).
        func applying(delaySeconds: Double, trimDB: Double, invert: Bool) -> AlignmentResponse {
            var next = self
            next.arrivalSeconds += delaySeconds
            if trimDB != 0 { next.magnitudeDB = magnitudeDB.map { $0 + trimDB } }
            if invert { next.phaseRadians = phaseRadians.map { $0 + Double.pi } }
            return next
        }

        fileprivate var isConsistent: Bool {
            frequenciesHz.count == magnitudeDB.count && frequenciesHz.count == phaseRadians.count
        }

        fileprivate func withRaw<T>(_ body: (UnsafePointer<n60_xover_align_response>) -> T) -> T {
            frequenciesHz.withUnsafeBufferPointer { f in
                magnitudeDB.withUnsafeBufferPointer { m in
                    phaseRadians.withUnsafeBufferPointer { p in
                        var raw = n60_xover_align_response(
                            count: UInt32(f.count), freq_hz: f.baseAddress, mag_db: m.baseAddress,
                            phase_rad: p.baseAddress, arrival_seconds: arrivalSeconds)
                        return withUnsafePointer(to: &raw) { body($0) }
                    }
                }
            }
        }
    }

    /// Why a pair could not be aligned. Each case names the reason; none is a guess.
    enum AlignmentError: Error, Equatable, LocalizedError {
        case invalidInput
        case bandNotCovered
        case lowCoherence
        case ambiguous

        var errorDescription: String? {
            switch self {
            case .invalidInput:
                return "The measurements were not usable (a response was empty, not rising in frequency or not finite)."
            case .bandNotCovered:
                return "The two measurements do not both cover the crossover. Measure each driver across the crossover region and try again."
            case .lowCoherence:
                return "The two drivers do not add coherently at any delay, which means the measurements are noisy. Repeat them in a quieter room or at a higher level."
            case .ambiguous:
                return "More than one delay fits the two measurements equally well. Repeat the measurements nearer the speaker so the result is clear."
            }
        }

        fileprivate init(status: Int32) {
            switch status {
            case N60_XOVER_ERR_ALIGN_BAND: self = .bandNotCovered
            case N60_XOVER_ERR_ALIGN_COHERENCE: self = .lowCoherence
            case N60_XOVER_ERR_ALIGN_AMBIGUOUS: self = .ambiguous
            default: self = .invalidInput
            }
        }
    }

    struct AlignmentSuggestion: Equatable, Sendable {
        var delayLowerSeconds: Double
        var delayUpperSeconds: Double
        var invertUpper: Bool
        var trimUpperDB: Double
        var trimClamped: Bool
        var coherenceBefore: Double
        var coherenceAfter: Double
        var notchBeforeDB: Double
        var notchAfterDB: Double
    }

    /// Delay, polarity and trim of the upper way (and a delay of the lower way) that make the pair add coherently at
    /// `cornerHz`. Deterministic.
    static func suggestAlignment(
        lower: AlignmentResponse, upper: AlignmentResponse, cornerHz: Double
    ) throws -> AlignmentSuggestion {
        guard lower.isConsistent, upper.isConsistent else { throw AlignmentError.invalidInput }
        var params = n60_xover_align_params()
        params.struct_size = UInt32(MemoryLayout<n60_xover_align_params>.size)
        params.corner_hz = cornerHz
        var result = n60_xover_align_result()
        let status = lower.withRaw { a in upper.withRaw { b in n60_xover_align_design(a, b, &params, &result) } }
        guard status == N60_XOVER_OK else { throw AlignmentError(status: status) }
        return AlignmentSuggestion(
            delayLowerSeconds: result.delay_a_seconds, delayUpperSeconds: result.delay_b_seconds,
            invertUpper: result.invert_b != 0, trimUpperDB: result.trim_b_db, trimClamped: result.trim_clamped != 0,
            coherenceBefore: result.coherence_before, coherenceAfter: result.coherence_after,
            notchBeforeDB: result.notch_before_db, notchAfterDB: result.notch_after_db)
    }

    /// Predicted sum of the pair on `frequenciesHz` (bins outside either measurement read -300 dB).
    static func alignedSum(
        lower: AlignmentResponse, upper: AlignmentResponse, delayLowerSeconds: Double = 0, delayUpperSeconds: Double = 0,
        invertUpper: Bool = false, trimUpperDB: Double = 0, frequenciesHz: [Double]
    ) throws -> (magnitudeDB: [Double], phaseRadians: [Double]) {
        guard lower.isConsistent, upper.isConsistent else { throw AlignmentError.invalidInput }
        var magnitude = [Double](repeating: 0, count: frequenciesHz.count)
        var phase = magnitude
        let status = lower.withRaw { a in
            upper.withRaw { b in
                n60_xover_align_sum(
                    a, b, delayLowerSeconds, delayUpperSeconds, invertUpper ? 1 : 0, trimUpperDB, frequenciesHz,
                    UInt32(frequenciesHz.count), &magnitude, &phase)
            }
        }
        guard status == N60_XOVER_OK else { throw AlignmentError(status: status) }
        return (magnitude, phase)
    }

    /// Depth in dB of the deepest cancellation within one octave of the corner, below the incoherent level.
    static func alignmentNotchDB(
        lower: AlignmentResponse, upper: AlignmentResponse, delayLowerSeconds: Double = 0, delayUpperSeconds: Double = 0,
        invertUpper: Bool = false, trimUpperDB: Double = 0, cornerHz: Double
    ) throws -> Double {
        guard lower.isConsistent, upper.isConsistent else { throw AlignmentError.invalidInput }
        var depth = 0.0
        let status = lower.withRaw { a in
            upper.withRaw { b in
                n60_xover_align_notch_db(
                    a, b, delayLowerSeconds, delayUpperSeconds, invertUpper ? 1 : 0, trimUpperDB, cornerHz, 0, &depth)
            }
        }
        guard status == N60_XOVER_OK else { throw AlignmentError(status: status) }
        return depth
    }

    struct AlignmentCornerVerdict: Equatable, Sendable {
        var cornerHz: Double
        var maxAbsDeviationDB: Double
        /// Measured minus predicted, averaged over the octave: negative means the speaker is quieter than predicted there.
        var meanDeviationDB: Double
        var pass: Bool
    }

    /// Compares the predicted and measured sums over one octave around each corner (tolerance 1.5 dB by default).
    static func verifyAlignment(
        frequenciesHz: [Double], predictedDB: [Double], measuredDB: [Double], cornersHz: [Double], toleranceDB: Double = 1.5
    ) throws -> [AlignmentCornerVerdict] {
        guard frequenciesHz.count == predictedDB.count, frequenciesHz.count == measuredDB.count,
              !cornersHz.isEmpty, cornersHz.count <= Int(N60_XOVER_ALIGN_MAX_CORNERS) else { throw AlignmentError.invalidInput }
        var raw = [n60_xover_align_corner_verdict](repeating: n60_xover_align_corner_verdict(), count: cornersHz.count)
        let status = n60_xover_align_verify(
            frequenciesHz, predictedDB, measuredDB, UInt32(frequenciesHz.count), cornersHz, UInt32(cornersHz.count),
            toleranceDB, 0, &raw)
        guard status == N60_XOVER_OK else { throw AlignmentError(status: status) }
        return raw.map {
            AlignmentCornerVerdict(
                cornerHz: $0.corner_hz, maxAbsDeviationDB: $0.max_abs_deviation_db, meanDeviationDB: $0.mean_deviation_db,
                pass: $0.pass != 0)
        }
    }
}
