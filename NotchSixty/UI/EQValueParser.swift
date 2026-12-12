import Foundation

/// E27 S1: unit-aware text entry for the Equalizer page number fields. Plain Swift, no
/// UI and no engine access, so every form can be tested without an audio device.
///
/// Forms: frequency `2k`, `2kHz`, `250hz`, `1.5 kHz`, `1,5k`; gain `+3`, `-3 dB`, `3db`;
/// Q a number or a bandwidth in octaves (`1 oct`, Q = 2^(N/2) / (2^N - 1), the RBJ
/// cookbook relation between Q and bandwidth N for a band-pass or peaking filter).
/// Unparseable text is rejected (nil) and the caller keeps the old value; out-of-range
/// values clamp to the band type's range.
enum EQValueParser {
    enum Field: Equatable, Sendable {
        case frequency
        case gain
        case q
        case linkwitzTargetFrequency
        case linkwitzTargetQ
    }

    // MARK: Parsing

    static func parseFrequency(_ text: String, locale: Locale = .current) -> Double? {
        guard let hertz = ValueParser.parse(text, unit: .hertz, locale: locale), hertz > 0 else { return nil }
        return hertz
    }

    static func parseGain(_ text: String, locale: Locale = .current) -> Double? {
        ValueParser.parse(text, unit: .decibels, locale: locale)
    }

    static func parseQ(_ text: String, locale: Locale = .current) -> Double? {
        guard let (number, unit) = split(text, locale: locale) else { return nil }
        switch unit {
        case "", "q":
            return number > 0 ? number : nil
        case "oct", "oct.", "octave", "octaves":
            return q(forOctaves: number)
        default:
            return nil
        }
    }

    /// Q of a filter whose bandwidth is `octaves` wide: Q = 2^(N/2) / (2^N - 1).
    static func q(forOctaves octaves: Double) -> Double? {
        guard octaves.isFinite, octaves > 0, octaves <= 16 else { return nil }
        let q = n60_measure_bandwidth_to_q(octaves) // core RBJ relation (E21 S15 part 3k, G116)
        return q.isNaN ? nil : q
    }

    /// Parses `text` for `field`; nil when it is not a valid entry for that field.
    static func parse(_ text: String, field: Field, locale: Locale = .current) -> Double? {
        switch field {
        case .frequency, .linkwitzTargetFrequency: return parseFrequency(text, locale: locale)
        case .gain: return parseGain(text, locale: locale)
        case .q, .linkwitzTargetQ: return parseQ(text, locale: locale)
        }
    }

    // MARK: Ranges

    /// The range a typed or stepped value clamps to for `band`. `maximumFrequency` is the
    /// engine's 0.49 * sample rate ceiling (`EQBandRules.maximumFrequency`).
    static func range(for field: Field, band: EQBand, maximumFrequency: Double) -> ClosedRange<Double> {
        let ceiling = max(maximumFrequency, EQNudge.minimumFrequency)
        let floor = EQBandRules.editFloor(for: band.type)
        switch field {
        case .frequency:
            if band.dynamic.enabled {
                let limits = DynamicEQBandConfiguration.frequencyRange
                return limits.lowerBound...min(limits.upperBound, ceiling)
            }
            return floor...ceiling
        case .gain:
            return EQBandRules.gainRange
        case .q:
            return band.dynamic.enabled ? DynamicEQBandConfiguration.qRange : EQNudge.qRange
        case .linkwitzTargetFrequency:
            return EQBandRules.linkwitzTargetMinimum...ceiling
        case .linkwitzTargetQ:
            return EQNudge.qRange
        }
    }

    /// Parses and clamps in one step; nil means "reject, keep the old value".
    static func value(
        from text: String,
        field: Field,
        band: EQBand,
        maximumFrequency: Double,
        locale: Locale = .current
    ) -> Double? {
        guard let parsed = parse(text, field: field, locale: locale), parsed.isFinite else { return nil }
        let limits = range(for: field, band: band, maximumFrequency: maximumFrequency)
        return min(max(parsed, limits.lowerBound), limits.upperBound)
    }

    // MARK: Display

    /// Text for a field at rest: frequency to 0.1 Hz, gain to 0.1 dB, Q to 3 places, in the
    /// user's decimal separator, without grouping so it parses back to the same value.
    static func displayText(_ value: Double, field: Field, locale: Locale = .current) -> String {
        switch field {
        case .frequency, .linkwitzTargetFrequency:
            return ValueParser.displayText(value, digits: 1, minimumDigits: 0, locale: locale)
        case .gain:
            return ValueParser.displayText(value, digits: 1, locale: locale)
        case .q, .linkwitzTargetQ:
            return ValueParser.displayText(value, digits: 3, minimumDigits: 2, locale: locale)
        }
    }

    // MARK: Number scanning

    /// Splits "-3.5 dB" into (-3.5, "db"). G17: the scanner lives in `ValueParser`.
    static func split(_ text: String, locale: Locale) -> (Double, String)? {
        ValueParser.split(text, locale: locale)
    }
}

// MARK: - Dynamic EQ metric fields (G4)

/// E27 S4: the Band editor's dynamic-EQ metric fields (threshold, ratio, max cut, attack, release,
/// RMS window, boost threshold, boost ratio, max boost) take units, clamp to the engine's ranges and
/// step with the arrows, like the frequency, gain and Q fields. Plain Swift; the view only binds it.
enum EQDynamicMetric: CaseIterable, Equatable, Sendable {
    case threshold, ratio, maxCut, attack, release, rmsWindow, boostThreshold, boostRatio, maxBoost

    enum Unit { case decibels, ratio, milliseconds }

    var unit: Unit {
        switch self {
        case .threshold, .maxCut, .boostThreshold, .maxBoost: return .decibels
        case .ratio, .boostRatio: return .ratio
        case .attack, .release, .rmsWindow: return .milliseconds
        }
    }

    var range: ClosedRange<Double> {
        typealias C = DynamicEQBandConfiguration
        switch self {
        case .threshold: return C.thresholdRange
        case .ratio: return C.ratioRange
        case .maxCut: return C.rangeRange
        case .attack: return C.attackRange
        case .release: return C.releaseRange
        case .rmsWindow: return C.rmsWindowRange
        case .boostThreshold: return C.boostThresholdRange
        case .boostRatio: return C.boostRatioRange
        case .maxBoost: return C.maxBoostRange
        }
    }

    /// Accepts "-24", "-24 dB", "2", "2:1", "10 ms", "0.1 s". Unparseable text is nil (keep the old value).
    static func parse(_ text: String, metric: EQDynamicMetric, locale: Locale = .current) -> Double? {
        switch metric.unit {
        case .decibels: return ValueParser.parse(text, unit: .decibels, locale: locale)
        case .ratio: return ValueParser.parse(text, unit: .ratio, locale: locale)
        case .milliseconds: return ValueParser.parse(text, unit: .milliseconds, locale: locale)
        }
    }

    /// Parses and clamps; nil means reject.
    static func value(from text: String, metric: EQDynamicMetric, locale: Locale = .current) -> Double? {
        guard let parsed = parse(text, metric: metric, locale: locale), parsed.isFinite else { return nil }
        return min(max(parsed, metric.range.lowerBound), metric.range.upperBound)
    }

    static func displayText(_ value: Double, metric: EQDynamicMetric, locale: Locale = .current) -> String {
        ValueParser.displayText(
            value, digits: metric.unit == .milliseconds ? 1 : 2,
            minimumDigits: metric.unit == .milliseconds ? 0 : 1, locale: locale)
    }

    /// Arrow step: decibels 0.5 / 3 / 0.1 dB; ratio and times scale by the Q ratios 1.1 / 1.5 / 1.02.
    static func nudged(_ value: Double, metric: EQDynamicMetric, direction: EQNudge.Direction, step: EQNudge.Step) -> Double {
        let limits = metric.range
        return ValueNudge.nudged(
            value, kind: metric.unit == .decibels ? .decibels : .ratio, direction: direction, step: step,
            range: limits, floor: limits.lowerBound)
    }
}
