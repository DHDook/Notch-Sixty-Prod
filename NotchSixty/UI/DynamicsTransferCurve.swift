import Foundation

/// E28 S5 (design 10): the static gain computer of a dynamics stage, drawn as an input-to-output curve with a
/// live dot. Plain Swift; no UI and no engine access. The compressor law is the soft-knee downward law of
/// Giannoulis, Massberg and Reiss, "Digital Dynamic Range Compressor Design", JAES 60(6), 2012, the same
/// arithmetic as the core stage (`compressor_target_gain_db`), and a test pins it to the core.
///
/// `gainDB(atInput:)` is the stage's gain at a steady input level, makeup included. The engine reports
/// reduction as max(0, -gain), so the live dot is placed by inverting the same law (`inputDB(forReductionDB:)`).
struct DynamicsTransferCurve: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        /// Soft-knee downward compression (compressor, multiband band, de-esser).
        case compressor
        /// Downward expansion below the threshold, floored at `floorDB` (the expander's range).
        case expander
        /// Brick-wall: nothing above `thresholdDB` (the ceiling).
        case limiter
        /// E38 S33: upward compression, a lift below the threshold capped at `maxBoostDB` and faded out below `levelFloorDB`.
        case upward
    }

    var kind: Kind
    var thresholdDB: Double
    var ratio: Double = 1
    var kneeDB: Double = 0
    var makeupDB: Double = 0
    /// The lowest gain the stage applies (negative dB), nil for none. The expander range and the de-esser range.
    var floorDB: Double? = nil
    /// Upward kind only (E38 S33): the largest lift, the level below which the lift fades out, and the lift read back now (for the live point).
    var maxBoostDB: Double = 0
    var levelFloorDB: Double = CompressorConfiguration.defaultFloorDB
    var liveLiftDB: Double = 0

    /// The knee of the de-esser's law (core: soft knee 3 dB).
    static let deEsserKneeDB = 3.0

    // MARK: Factories from the stage configurations

    init(kind: Kind, thresholdDB: Double, ratio: Double = 1, kneeDB: Double = 0, makeupDB: Double = 0, floorDB: Double? = nil) {
        self.kind = kind
        self.thresholdDB = thresholdDB
        self.ratio = ratio
        self.kneeDB = kneeDB
        self.makeupDB = makeupDB
        self.floorDB = floorDB
    }

    /// `modes` is `e38.dynamics-modes`: with it on and the compressor in upward mode the curve is the upward law.
    init(_ compressor: CompressorConfiguration, modes: Bool = FeatureFlags.isEnabledProcessWide(.dynamicsModes), liveLiftDB: Double = 0) {
        self.init(kind: modes && compressor.modeValue == .upward ? .upward : .compressor, thresholdDB: compressor.thresholdDB,
                  ratio: compressor.ratio, kneeDB: compressor.kneeWidthDB, makeupDB: compressor.makeupGainDB)
        if kind == .upward {
            maxBoostDB = compressor.maxBoostValue
            levelFloorDB = compressor.floorValue
            self.liveLiftDB = liveLiftDB
        }
    }

    init(_ expander: ExpanderConfiguration) {
        self.init(kind: .expander, thresholdDB: expander.thresholdDB, ratio: expander.ratio,
                  kneeDB: expander.kneeDB ?? 0, floorDB: expander.rangeDB)
    }

    init(_ limiter: LimiterConfiguration) {
        self.init(kind: .limiter, thresholdDB: limiter.ceilingDB)
    }

    init(_ deEsser: DeEsserConfiguration) {
        self.init(kind: .compressor, thresholdDB: deEsser.thresholdDB, ratio: deEsser.ratio,
                  kneeDB: Self.deEsserKneeDB, floorDB: deEsser.rangeDB)
    }

    /// One band of the multiband compressor: 0 low, 1 mid, 2 high, then 3 and 4 of a 4 or 5 band split (E33 S6, G19).
    init(_ multiband: MultibandCompressorConfiguration, band: Int) {
        switch band {
        case 0:
            self.init(kind: .compressor, thresholdDB: multiband.lowThresholdDB, ratio: multiband.lowRatio,
                      kneeDB: multiband.lowKneeDB, makeupDB: multiband.lowMakeupGainDB)
        case 1:
            self.init(kind: .compressor, thresholdDB: multiband.midThresholdDB, ratio: multiband.midRatio,
                      kneeDB: multiband.midKneeDB, makeupDB: multiband.midMakeupGainDB)
        case 3, 4:
            let extra = multiband[extraBand: band]
            self.init(kind: .compressor, thresholdDB: extra.thresholdDB, ratio: extra.ratio,
                      kneeDB: extra.kneeDB, makeupDB: extra.makeupGainDB)
        default:
            self.init(kind: .compressor, thresholdDB: multiband.highThresholdDB, ratio: multiband.highRatio,
                      kneeDB: multiband.highKneeDB, makeupDB: multiband.highMakeupGainDB)
        }
    }

    // MARK: The law

    /// Gain in dB at a steady input level (negative is reduction), makeup included.
    func gainDB(atInput input: Double) -> Double {
        if kind == .upward {
            return n60_measure_dynamics_upward_gain_db(thresholdDB, ratio, kneeDB, maxBoostDB, levelFloorDB, makeupDB, input)
        }
        // E21 S15 part 3k (G116): the static law lives in the core.
        return n60_measure_dynamics_gain_db(coreKind, thresholdDB, ratio, kneeDB, makeupDB, floorDB ?? -.infinity, input)
    }

    private var coreKind: Int32 {
        switch kind {
        case .limiter: return N60_MEASURE_DYNAMICS_LIMITER
        case .expander: return N60_MEASURE_DYNAMICS_EXPANDER
        case .compressor: return N60_MEASURE_DYNAMICS_COMPRESSOR
        case .upward: return N60_MEASURE_DYNAMICS_UPWARD
        }
    }

    func outputDB(atInput input: Double) -> Double { input + gainDB(atInput: input) }

    /// What the engine reports: max(0, -gain), the compressor's before make-up (E32 S4, R8).
    func reductionDB(atInput input: Double) -> Double {
        if kind == .upward { return 0 }
        guard kind == .compressor, input.isFinite else { return max(0, -gainDB(atInput: input)) }
        return max(0, -(gainDB(atInput: input) - makeupDB))
    }

    // MARK: Inversion for the live dot

    /// The input level at which the curve's reduction equals `reduction` (dB, > 0), or nil when no input
    /// produces it (no reduction, a ratio of 1, or more than the floor allows: the dot is then not drawn
    /// rather than guessed). Exact: the law is monotonic, so each branch inverts in closed form.
    func inputDB(forReductionDB reduction: Double) -> Double? {
        var input = 0.0
        let found = n60_measure_dynamics_input_for_reduction(coreKind, thresholdDB, ratio, kneeDB, floorDB ?? -.infinity,
                                                             reduction, &input)
        return found != 0 ? input : nil
    }

    /// The point to draw the live dot at for a readback of `reduction` dB: (input, output). Nil at 0 dB.
    func livePoint(reductionDB reduction: Double) -> (input: Double, output: Double)? {
        if kind == .upward {
            // The core reads back the lift (make-up excluded), so the dot sits where the law gives that lift.
            var input = 0.0
            guard liveLiftDB > 0,
                  n60_measure_dynamics_input_for_boost(thresholdDB, ratio, kneeDB, maxBoostDB, levelFloorDB, liveLiftDB, &input) != 0
            else { return nil }
            return (input, outputDB(atInput: input))
        }
        guard let input = inputDB(forReductionDB: reduction) else { return nil }
        return (input, outputDB(atInput: input))
    }

    // MARK: Drawing

    /// Samples (input, output) over `range` for the path of the curve.
    func points(over range: ClosedRange<Double>, count: Int = 121) -> [(input: Double, output: Double)] {
        let n = max(count, 2)
        return (0..<n).map { index in
            let input = range.lowerBound + (range.upperBound - range.lowerBound) * Double(index) / Double(n - 1)
            return (input, outputDB(atInput: input))
        }
    }

    /// Text for the accessibility value of the curve.
    var accessibilityDescription: String {
        let threshold = ValueParser.spokenText(thresholdDB, unit: .dbfs, digits: 1)
        switch kind {
        case .limiter: return "Ceiling \(threshold)"
        case .expander:
            let ratioText = ValueParser.spokenText(ratio, unit: .ratio, digits: 1)
            if kneeDB > 0 {
                return "Threshold \(threshold), ratio \(ratioText), knee \(ValueParser.spokenText(kneeDB, unit: .decibels, digits: 1))"
            }
            return "Threshold \(threshold), ratio \(ratioText)"
        case .upward:
            let ratioText = ValueParser.spokenText(ratio, unit: .ratio, digits: 1)
            return "Upward compression, threshold \(threshold), ratio \(ratioText), maximum boost \(ValueParser.spokenText(maxBoostDB, unit: .decibels, digits: 1))"
        case .compressor:
            let ratioText = ValueParser.spokenText(ratio, unit: .ratio, digits: 1)
            return "Threshold \(threshold), ratio \(ratioText), knee \(ValueParser.spokenText(kneeDB, unit: .decibels, digits: 1))"
        }
    }
}
