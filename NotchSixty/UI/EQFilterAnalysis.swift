import Foundation

/// E27 S2: what the Equalizer's filters do beyond magnitude, as plain value types that read
/// the same compiled sections the engine is given. Nothing here touches the audio path.
///
/// - Minimum phase: the cascade of `EQBand.compiledSections` (the graph's own source).
/// - Mixed phase: the same cascade plus the all-pass correction `N60MixedPhaseDesign` returns,
///   exactly as `StereoEQConfiguration.makeGraphSnapshot` appends it.
/// - Linear phase: the taps `EQLinearPhaseDesigner` (the core) produces from `linearPhaseBands`; the phase
///   view shows the residual after the constant (N - 1) / 2 sample delay.
///
/// Phase and group delay follow the standard definitions for a rational H(e^jw): phase is the
/// sum of each section's arg(num) - arg(den), unwrapped section by section along the grid, and
/// group delay is tau(w) = -dphi/dw = Re[sum k c_k e^-jwk / sum c_k e^-jwk] for the numerator
/// minus the same for the denominator (Oppenheim and Schafer, "Discrete-Time Signal
/// Processing", group delay of a rational system). E21 S15 part 3b (G95): the maths runs in the core
/// (`n60_eq_response_*`, `n60_eq_fir_*` in n60/graph.h); this gathers the sections and draws.

// MARK: Views

enum EQGraphView: String, CaseIterable, Identifiable, Sendable {
    case magnitude
    case phase
    case groupDelay
    case impulse
    case step

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .magnitude: return "Magnitude"
        case .phase: return "Phase"
        case .groupDelay: return "Group delay"
        case .impulse: return "Impulse"
        case .step: return "Step"
        }
    }

    /// Frequency-axis views honour the x zoom; impulse and step run on a time axis.
    var isFrequencyDomain: Bool {
        switch self {
        case .magnitude, .phase, .groupDelay: return true
        case .impulse, .step: return false
        }
    }
}

/// One curve ready to draw: x is hertz (frequency views) or milliseconds (time views).
struct EQAnalysisSeries: Equatable, Sendable {
    let view: EQGraphView
    let xs: [Double]
    let ys: [Double]
    let unit: String
    /// Shown under the graph, for example the constant delay of a linear-phase design.
    let note: String?

    /// The y range that shows the whole curve, padded and rounded to a readable step.
    var autoRange: ClosedRange<Double> {
        EQAxisScale.niceRange(minimum: ys.min() ?? 0, maximum: ys.max() ?? 1)
    }
}

enum EQAxisScale {
    /// 1, 2 or 5 times a power of ten at or above `raw`.
    static func niceStep(_ raw: Double) -> Double {
        guard raw.isFinite, raw > 0 else { return 1 }
        let exponent = floor(log10(raw))
        let fraction = raw / pow(10, exponent)
        let nice: Double = fraction <= 1 ? 1 : fraction <= 2 ? 2 : fraction <= 5 ? 5 : 10
        return nice * pow(10, exponent)
    }

    /// A padded range that always has non-zero height and includes zero when the data is
    /// within a factor of ten of it (a flat line then sits mid-graph, not on the edge).
    static func niceRange(minimum: Double, maximum: Double) -> ClosedRange<Double> {
        guard minimum.isFinite, maximum.isFinite else { return -1...1 }
        var low = min(minimum, maximum)
        var high = max(minimum, maximum)
        if low > 0, low < high * 0.1 || high - low < abs(high) * 0.02 { low = min(low, 0) }
        if high < 0, high > low * 0.1 || high - low < abs(low) * 0.02 { high = max(high, 0) }
        var span = high - low
        if span < 1.0e-12 {
            let pad = max(abs(high) * 0.1, 1.0e-9)
            low -= pad
            high += pad
            span = high - low
        }
        let step = niceStep(span / 4)
        low = floor((low - span * 0.05) / step) * step
        high = ceil((high + span * 0.05) / step) * step
        return low...high
    }

    /// Tick values inside `range`, about `target` of them, on a 1-2-5 step.
    static func ticks(in range: ClosedRange<Double>, target: Int = 5) -> [Double] {
        let span = range.upperBound - range.lowerBound
        guard span > 0, target > 0 else { return [] }
        let step = niceStep(span / Double(target))
        var value = ceil(range.lowerBound / step) * step
        var result: [Double] = []
        while value <= range.upperBound + step * 1.0e-9, result.count < 64 {
            result.append(abs(value) < step * 1.0e-9 ? 0 : value)
            value += step
        }
        return result
    }
}

// MARK: Analysis

struct EQFilterAnalysis: Sendable {
    enum Realisation: Equatable, Sendable {
        case minimum
        case mixed
        case linear
    }

    let sampleRate: Double
    let realisation: Realisation
    /// The minimum-phase cascade; for mixed phase it includes the all-pass correction.
    let sections: [N60BiquadCoefficients]
    /// The same cascade in double precision, for the drawn magnitude (E33 G16).
    let responseSections: [EQResponseSection]
    /// The linear-phase FIR taps; empty unless `realisation == .linear`.
    let linearTaps: [Float]
    /// Why the requested phase mode could not be shown exactly (the cascade is shown instead).
    let fallbackNote: String?

    init(bands: [EQBand], phaseMode: EQPhaseMode, sampleRate: Double, linearPhaseLength: EQLinearPhaseLength = .default) {
        self.sampleRate = sampleRate
        let eligible = bands.filter { $0.type != .fir }
        let cascade = ProductionEQResponseMath.compile(bands: eligible, sampleRate: sampleRate)
        var chosenSections = cascade.map { N60BiquadCoefficients(b0: Float($0.b0), b1: Float($0.b1), b2: Float($0.b2), a1: Float($0.a1), a2: Float($0.a2)) }
        var responseSections = cascade
        var chosenTaps: [Float] = []
        var chosenRealisation = Realisation.minimum
        var note: String?

        let valid = sampleRate.isFinite && sampleRate > 0
        switch phaseMode {
        case .minimumPhase:
            break
        case .mixedPhase where valid:
            var source: [N60BiquadBandSnapshot] = []
            var hasAllPass = false
            for band in eligible where band.enabled {
                guard let compiled = try? band.compiledSections(sampleRate: sampleRate) else { continue }
                if band.type == .allPass { hasAllPass = true }
                source.append(contentsOf: compiled)
            }
            var design = N60MixedPhaseDesignInfo()
            let designed = !hasAllPass && source.withUnsafeBufferPointer { buffer in
                N60MixedPhaseDesign(sampleRate, buffer.baseAddress, UInt32(buffer.count), &design)
            }
            if designed {
                for index in 0..<design.sectionCount {
                    let added = N60MixedPhaseDesignSectionAt(&design, index).coefficients
                    chosenSections.append(added)
                    responseSections.append(EQResponseSection(added))
                }
                chosenRealisation = .mixed
            } else {
                note = hasAllPass ? "All-pass bands need minimum phase; showing minimum phase." : "Mixed phase could not be designed; showing minimum phase."
            }
        case .linearPhase where valid:
            let configuration = StereoEQConfiguration(
                channelMode: .linked, editChannel: .linked, phaseMode: .linearPhase, linkedBands: eligible
            )
            if let cBands = try? configuration.linearPhaseBands(for: .linked, sampleRate: sampleRate) {
                // The curve is drawn from the length the EQ uses (this runs off the main actor, see the page).
                if let design = try? EQLinearPhaseDesigner.design(bands: cBands, sampleRate: sampleRate, length: linearPhaseLength) {
                    chosenTaps = design.taps
                    chosenRealisation = .linear
                } else {
                    note = "The linear-phase filter could not be designed; showing minimum phase."
                }
            } else {
                note = "All-pass bands need minimum phase; showing minimum phase."
            }
        default:
            break
        }
        sections = chosenSections
        self.responseSections = responseSections
        linearTaps = chosenTaps
        realisation = chosenRealisation
        fallbackNote = note
    }

    /// The constant delay of a linear-phase design in samples, (N - 1) / 2; zero otherwise.
    var linearDelaySamples: Double {
        realisation == .linear ? Double(linearTaps.count - 1) / 2 : 0
    }

    // MARK: Magnitude

    /// The same math the graph draws today (`ProductionEQResponseMath`).
    func magnitudeDB(at frequencyHz: Double) -> Double {
        ProductionEQResponseMath.responseDB(program: responseSections, sampleRate: sampleRate, frequencyHz: frequencyHz)
    }

    /// The float cascade the phase, delay and time views read, as the core's double sections.
    private var cascadeSections: [EQResponseSection] { sections.map(EQResponseSection.init) }

    /// Gain at DC as a linear factor.
    var dcGain: Double {
        if realisation == .linear { return n60_eq_fir_dc_gain(linearTaps, UInt32(linearTaps.count)) }
        return cascadeSections.withCoreSections { n60_eq_response_dc_gain($0, $1) }
    }

    // MARK: Phase

    /// Phase in radians along `frequencies` (ascending). Unwrapped from the first point;
    /// linear phase returns the residual after removing the constant delay.
    func phaseRadians(frequencies: [Double]) -> [Double] {
        guard !frequencies.isEmpty, sampleRate > 0 else { return [] }
        var result = [Double](repeating: 0, count: frequencies.count)
        let count = UInt32(frequencies.count)
        if realisation == .linear {
            _ = n60_eq_fir_residual_phase(linearTaps, UInt32(linearTaps.count), sampleRate, frequencies, count, &result)
        } else {
            cascadeSections.withCoreSections { _ = n60_eq_response_phase($0, $1, sampleRate, frequencies, count, &result) }
        }
        return result
    }

    // MARK: Group delay

    /// Group delay in seconds along `frequencies`. Linear phase is the constant (N - 1) / 2.
    func groupDelaySeconds(frequencies: [Double]) -> [Double] {
        guard sampleRate > 0 else { return [] }
        if realisation == .linear {
            return [Double](repeating: linearDelaySamples / sampleRate, count: frequencies.count)
        }
        var samples = [Double](repeating: 0, count: frequencies.count)
        cascadeSections.withCoreSections {
            _ = n60_eq_response_group_delay($0, $1, sampleRate, frequencies, UInt32(frequencies.count), &samples)
        }
        return samples.map { $0 / sampleRate }
    }

    // MARK: Time domain

    /// The response to a unit impulse, `length` samples, in double precision (the cascade) or
    /// the FIR taps (linear phase).
    func impulse(length: Int) -> [Double] { timeResponse(length: length, cumulative: false) }

    /// The running sum of the impulse response.
    func step(length: Int) -> [Double] { timeResponse(length: length, cumulative: true) }

    private func timeResponse(length: Int, cumulative: Bool) -> [Double] {
        guard length > 0 else { return [] }
        var result = [Double](repeating: 0, count: length)
        let flag: Int32 = cumulative ? 1 : 0
        if realisation == .linear {
            _ = n60_eq_fir_response(linearTaps, UInt32(linearTaps.count), UInt32(length), flag, &result)
        } else {
            cascadeSections.withCoreSections { _ = n60_eq_response_impulse($0, $1, UInt32(length), flag, &result) }
        }
        return result
    }

    /// How long the time views run: 100 ms for the cascade; the whole filter plus 10 percent
    /// for linear phase.
    var timeWindowSeconds: Double {
        if realisation == .linear, sampleRate > 0 { return Double(linearTaps.count) * 1.1 / sampleRate }
        return 0.1
    }

    // MARK: Series

    /// Log-spaced frequencies from `lower` to `upper` (`n60_eq_display_log_grid`, E21 S15 part 3c); `[lower]` for a
    /// count under 2 or an empty range.
    static func frequencyGrid(lower: Double, upper: Double, count: Int) -> [Double] {
        let wanted = max(1, min(count, Int(UInt32.max)))
        var grid = [Double](repeating: lower, count: wanted)
        let written = n60_eq_display_log_grid(lower, upper, UInt32(wanted), &grid)
        return Array(grid.prefix(max(1, Int(written))))
    }

    /// The curve for `view`. Magnitude uses the frequency grid; phase and group delay too;
    /// impulse and step ignore it and use `timePoints` samples spread over the time window,
    /// decimated for display (the first sample of each group of peak magnitude is kept).
    func series(for view: EQGraphView, frequencies: [Double], timePoints: Int = 400) -> EQAnalysisSeries {
        switch view {
        case .magnitude:
            return EQAnalysisSeries(
                view: view, xs: frequencies, ys: frequencies.map(magnitudeDB(at:)), unit: "dB", note: fallbackNote
            )
        case .phase:
            let degrees = phaseRadians(frequencies: frequencies).map { $0 * 180 / Double.pi }
            var note = fallbackNote
            if realisation == .linear {
                let milliseconds = linearDelaySamples / sampleRate * 1_000
                note = String(format: "Linear phase: constant delay %.2f ms plus the residual phase shown.", milliseconds)
            }
            return EQAnalysisSeries(view: view, xs: frequencies, ys: degrees, unit: "deg", note: note)
        case .groupDelay:
            let milliseconds = groupDelaySeconds(frequencies: frequencies).map { $0 * 1_000 }
            var note = fallbackNote
            if realisation == .linear {
                note = String(format: "Linear phase: constant %.0f samples (%.2f ms).", linearDelaySamples, linearDelaySamples / sampleRate * 1_000)
            }
            return EQAnalysisSeries(view: view, xs: frequencies, ys: milliseconds, unit: "ms", note: note)
        case .impulse, .step:
            let length = max(2, Int((timeWindowSeconds * sampleRate).rounded()))
            let samples = view == .impulse ? impulse(length: length) : step(length: length)
            // E21 S15 part 3c (G102): the peak-keeping decimation runs in the core.
            let points = min(max(timePoints, 2), length)
            var ys = [Double](repeating: 0, count: points)
            var first = [UInt64](repeating: 0, count: points)
            let written = Int(n60_eq_display_peak_decimate(samples, UInt64(samples.count), UInt32(points), &ys, &first))
            ys.removeLast(points - written)
            let xs = first.prefix(written).map { Double($0) / sampleRate * 1_000 }
            return EQAnalysisSeries(view: view, xs: xs, ys: ys, unit: "", note: fallbackNote)
        }
    }
}
