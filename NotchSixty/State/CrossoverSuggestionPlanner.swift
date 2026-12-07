import Foundation

// E38 S12 (I5, design note 5): the suggested crossover lines. Pure logic over the S11 core (`n60_correct_bass_suggest`,
// `n60_correct_way_suggest`); no SwiftUI, no engine, never on an audio thread. Every call allocates and may take a few
// seconds at high rates (the mains/sub scan runs the joint optimiser once per candidate), so callers run it on a detached
// task. A suggestion is never applied without the user: the lines only offer "Use".

/// One "Suggested: 90 Hz (2.1 dB; now 3.4 dB)" line. With an empty range `suggestedHz` is nil and the text gives the
/// reason, with no Use.
struct CrossoverSuggestionLine: Equatable, Sendable {
    /// The suggestion rounded to a whole hertz (what Use sets), nil when the range is empty.
    var suggestedHz: Double?
    var text: String
    /// True when the suggestion is the crossover already in use.
    var isCurrent: Bool

    var canUse: Bool { suggestedHz != nil && !isCurrent }
}

/// One boundary of a routed multi-way speaker (lower way to upper way), with its suggestion line.
struct WayCrossoverSuggestionLine: Equatable, Sendable, Identifiable {
    var lowerWayID: UUID
    var upperWayID: UUID
    var title: String
    var line: CrossoverSuggestionLine
    var id: UUID { lowerWayID }
}

enum CrossoverSuggestionPlanner {
    /// A suggestion this close to the current crossover (in hertz, after rounding) is the current one.
    static let currentToleranceHz = 0.5

    /// The n60/xover.h family and order of the stereo bass-management split (`BASS_MGMT` uses Linkwitz-Riley).
    static func familyAndOrder(of topology: CrossoverTopology) -> (family: UInt32, order: UInt32) {
        switch topology {
        case .linkwitzRiley24: return (N60_XOVER_FAMILY_LINKWITZ_RILEY, 4)
        case .linkwitzRiley48: return (N60_XOVER_FAMILY_LINKWITZ_RILEY, 8)
        }
    }

    // MARK: Mains and subwoofers (note 1)

    /// The mains/sub suggestion from the guided seat captures, or nil when there is nothing to suggest from (no front
    /// pair, no subwoofer, no included seat, a missing capture or arrival, or captures at different rates): the line is
    /// then hidden. `sampleRate` is the session rate; nil takes the captures' own rate.
    static func bassLine(
        sources: [MultichannelCalibrationSource],
        seats: [MultichannelCalibrationSeat],
        measurements: [MultichannelCalibrationMeasurement],
        sampleRate: Double?,
        bass: BassManagementConfiguration
    ) -> CrossoverSuggestionLine? {
        guard let suggestion = bassSuggestion(
            sources: sources, seats: seats, measurements: measurements, sampleRate: sampleRate, bass: bass)
        else { return nil }
        return line(for: suggestion, currentHz: bass.frequencyHz)
    }

    /// The core suggestion behind `bassLine`; nil in the same cases.
    static func bassSuggestion(
        sources: [MultichannelCalibrationSource],
        seats: [MultichannelCalibrationSeat],
        measurements: [MultichannelCalibrationMeasurement],
        sampleRate: Double?,
        bass: BassManagementConfiguration
    ) -> BassCrossoverSuggestion? {
        let included = seats.filter { $0.included && $0.weight > 0 }
        let mains: [MultichannelCalibrationSource] = [.speaker(.frontLeft), .speaker(.frontRight)].filter { sources.contains($0) }
        let subs = sources.filter { if case .subwoofer = $0 { return true } else { return false } }
        guard !mains.isEmpty, !subs.isEmpty, !included.isEmpty else { return nil }
        let ordered = mains + subs
        let used = measurements.filter { measurement in
            ordered.contains(measurement.source) && included.contains { $0.id == measurement.seatID }
        }
        let rates = Set(used.map(\.sampleRate))
        guard let rate = sampleRate ?? (rates.count == 1 ? rates.first : nil), rate > 0,
              rates.allSatisfy({ $0 == rate }),
              let irs = try? SystemSetupBassDesign.seatImpulseResponses(
                  ordered: ordered, seats: included, measurements: measurements, sampleRate: rate)
        else { return nil }
        let specs = mains.map { _ in BassChannelSpec.defaults(.main) } + subs.map { _ in BassChannelSpec.defaults(.sub) }
        var settings = BassOptimiserSettings(timingTier: .acoustic)
        settings.crossoverHz = bass.frequencyHz
        let split = familyAndOrder(of: bass.topology)
        settings.crossoverFamily = split.family
        settings.crossoverOrder = split.order
        return try? RoomCorrectionCore.suggestBassCrossover(irs: irs, channels: specs, sampleRate: rate, settings: settings)
    }

    static func line(for suggestion: BassCrossoverSuggestion, currentHz: Double) -> CrossoverSuggestionLine {
        guard let hz = suggestion.suggestedHz, suggestion.reason == .ok else {
            return CrossoverSuggestionLine(suggestedHz: nil, text: reasonText(suggestion), isCurrent: false)
        }
        let rounded = hz.rounded()
        let isCurrent = abs(rounded - currentHz.rounded()) < currentToleranceHz
        if isCurrent {
            return CrossoverSuggestionLine(
                suggestedHz: rounded,
                text: String(format: "Suggested: %.0f Hz (%.1f dB), the crossover you have now.", rounded, suggestion.suggestedScoreDB),
                isCurrent: true)
        }
        let now = suggestion.currentScoreDB.map { String(format: "; now %.1f dB", $0) } ?? ""
        return CrossoverSuggestionLine(
            suggestedHz: rounded,
            text: String(format: "Suggested: %.0f Hz (%.1f dB%@).", rounded, suggestion.suggestedScoreDB, now),
            isCurrent: false)
    }

    /// What the score means, for the line's help text.
    static let scoreHelp = "Lower is better: the predicted bass error at the seats plus the seat-to-seat spread, "
        + "20 to 180 Hz, after the subwoofer's level, delay and polarity are set for that crossover."

    private static func reasonText(_ suggestion: BassCrossoverSuggestion) -> String {
        switch suggestion.reason {
        case .mainsTooHigh:
            return String(format: "No suggestion: your main speakers fade out below about %.0f Hz, so they need a "
                + "crossover above 120 Hz.", suggestion.mainsLimitHz)
        case .subTooLow:
            return String(format: "No suggestion: your subwoofer fades out above about %.0f Hz, so it cannot reach a "
                + "40 Hz crossover.", suggestion.subLimitHz)
        case .noOverlap, .ok:
            return String(format: "No suggestion: your main speakers need a crossover above %.0f Hz, but your "
                + "subwoofer only suits one up to %.0f Hz.", suggestion.rangeLowHz, suggestion.rangeHighHz)
        case .noUsableBand, .aboveSafeFloor:
            return "No suggestion from these measurements."
        }
    }

    // MARK: Routed multi-way speakers (notes 3, 4)

    /// The ways of `speaker` from low to high: a way with no high-pass first, then by high-pass corner.
    static func orderedWays(_ speaker: RoutedSpeaker) -> [RoutedWay] {
        speaker.ways.enumerated().sorted { lhs, rhs in
            let left = lhs.element.highPass?.cornerHz ?? 0, right = rhs.element.highPass?.cornerHz ?? 0
            return left == right ? lhs.offset < rhs.offset : left < right
        }.map(\.element)
    }

    /// One line per boundary of a routed two- to four-way speaker from its ways' stored near-field captures (the
    /// linearisation capture, far field merged above `mergeHz` when kept) and lowest safe frequencies. Nil when the
    /// speaker has one way, more than four, or a way without a capture: the lines are then hidden. The lab keeps no
    /// harmonic slices, so every boundary says "no distortion data". `bypassed` holds the captures of ways whose
    /// linearisation is switched off for an A/B (the editor keeps them aside).
    static func wayLines(
        _ speaker: RoutedSpeaker, bypassed: [UUID: RoutedWayLinearisation] = [:]
    ) -> [WayCrossoverSuggestionLine]? {
        let ways = orderedWays(speaker)
        let captures = ways.compactMap { $0.linearisation ?? bypassed[$0.id] }
        guard ways.count >= 2, ways.count <= Int(N60_CORRECT_MAX_WAYS), captures.count == ways.count else { return nil }
        let measurements = zip(ways, captures).map { way, capture -> CrossoverWayMeasurement in
            return CrossoverWayMeasurement(
                frequenciesHz: capture.nearField.frequenciesHz, levelDB: capture.nearField.levelsDB,
                farFrequenciesHz: capture.farField?.frequenciesHz ?? [], farLevelDB: capture.farField?.levelsDB ?? [],
                mergeHz: capture.farField == nil ? 0 : capture.mergeHz,
                lowestSafeHz: way.effectiveLowestSafeHz ?? 0)
        }
        let specs = zip(ways, ways.dropFirst()).map { lower, upper in boundarySpec(lower: lower, upper: upper) }
        guard let suggestion = try? RoomCorrectionCore.suggestWayCrossovers(
            ways: measurements, families: specs.map { $0.family.rawValue }, orders: specs.map { UInt32($0.order) })
        else { return nil }
        return suggestion.boundaries.enumerated().map { index, boundary in
            let lower = ways[index], upper = ways[index + 1]
            let current = lower.lowPass?.cornerHz ?? upper.highPass?.cornerHz
            return WayCrossoverSuggestionLine(
                lowerWayID: lower.id, upperWayID: upper.id,
                title: "\(wayName(lower, index: index)) to \(wayName(upper, index: index + 1))",
                line: wayLine(boundary, currentHz: current))
        }
    }

    /// The boundary's filter: the lower way's low-pass, else the upper way's high-pass, else Linkwitz-Riley 24 dB/oct.
    static func boundarySpec(lower: RoutedWay, upper: RoutedWay) -> CrossoverCore.FilterSpec {
        lower.lowPass ?? upper.highPass ?? CrossoverCore.FilterSpec(family: .linkwitzRiley, order: 4, cornerHz: 1_000)
    }

    private static func wayName(_ way: RoutedWay, index: Int) -> String {
        if !way.name.isEmpty { return way.name }
        if let role = way.role { return role.rawValue.prefix(1).uppercased() + role.rawValue.dropFirst() }
        return "Way \(index + 1)"
    }

    static func wayLine(_ boundary: CrossoverBoundarySuggestion, currentHz: Double?) -> CrossoverSuggestionLine {
        guard let hz = boundary.suggestedHz, boundary.reason == .ok else {
            let text: String
            switch boundary.reason {
            case .noUsableBand: text = "No suggestion: a driver's measurement has no usable band."
            case .aboveSafeFloor:
                text = "No suggestion: the upper driver's lowest safe frequency is above where the lower driver still plays."
            default:
                text = String(format: "No suggestion: the drivers do not overlap enough (%.0f to %.0f Hz).",
                              boundary.rangeLowHz, boundary.rangeHighHz)
            }
            return CrossoverSuggestionLine(suggestedHz: nil, text: text, isCurrent: false)
        }
        let rounded = hz.rounded()
        let distortion = boundary.hasDistortionData ? "" : "; no distortion data"
        if let currentHz, abs(rounded - currentHz.rounded()) < currentToleranceHz {
            return CrossoverSuggestionLine(
                suggestedHz: rounded,
                text: String(format: "Suggested: %.0f Hz (%.1f dB%@), the crossover you have now.",
                             rounded, boundary.suggestedScoreDB, distortion),
                isCurrent: true)
        }
        // "now" is the score of the candidate nearest the current corner, when it sits inside the scanned range.
        var now = ""
        if let currentHz, currentHz >= boundary.rangeLowHz, currentHz <= boundary.rangeHighHz,
           let nearest = boundary.candidates.min(by: { abs(log2($0.crossoverHz / currentHz)) < abs(log2($1.crossoverHz / currentHz)) }),
           abs(log2(nearest.crossoverHz / currentHz)) <= 1.0 / 24 {
            now = String(format: "; now %.1f dB", nearest.scoreDB)
        }
        return CrossoverSuggestionLine(
            suggestedHz: rounded,
            text: String(format: "Suggested: %.0f Hz (%.1f dB%@%@).", rounded, boundary.suggestedScoreDB, now, distortion),
            isCurrent: false)
    }
}

extension SpeakerRoutingEditorModel {
    /// E38 S12: Use on a boundary line moves the lower way's low-pass and the upper way's high-pass to the suggestion,
    /// keeping each filter's family and order (a missing one takes the boundary's). Validation is the editor's own.
    func useSuggestedCrossover(_ suggestion: WayCrossoverSuggestionLine, speaker: RoutedSpeaker) {
        guard let hz = suggestion.line.suggestedHz,
              let lower = speaker.ways.first(where: { $0.id == suggestion.lowerWayID }),
              let upper = speaker.ways.first(where: { $0.id == suggestion.upperWayID }) else { return }
        let spec = CrossoverSuggestionPlanner.boundarySpec(lower: lower, upper: upper)
        var lowPass = lower.lowPass ?? spec
        lowPass.cornerHz = hz
        var highPass = upper.highPass ?? spec
        highPass.cornerHz = hz
        setFilter(lowPass, edge: .lowPass, way: lower.id, speaker: speaker.id)
        setFilter(highPass, edge: .highPass, way: upper.id, speaker: speaker.id)
    }
}
