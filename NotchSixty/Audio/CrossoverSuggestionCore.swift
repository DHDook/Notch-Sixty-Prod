import Foundation

/// Swift face of the crossover suggestion (`n60/correct.h` section 10, E38 S11, design note I5).
///
/// Offline only: every call allocates and runs on a design task, never from an audio callback. Built dark: the first
/// caller is E38 S12 (`e38/xover-suggest-ship`), which adds the `e38.crossover-suggest` flag and the UI lines.

/// Why a suggestion range is empty (`N60_CORRECT_SUGGEST_*`).
enum CrossoverSuggestionReason: UInt32, Sendable {
    case ok = 0
    /// The mains roll off so high that f_m x sqrt 2 is above 120 Hz.
    case mainsTooHigh = 1
    /// The subwoofer stops so low that f_s / sqrt 2 is under 40 Hz.
    case subTooLow = 2
    /// Both limits are inside the window but do not overlap.
    case noOverlap = 3
    /// A way has no usable band (multi-way).
    case noUsableBand = 4
    /// The upper way's lowest safe frequency is above every candidate (multi-way, Q21).
    case aboveSafeFloor = 5
}

/// One scored candidate. For mains/sub, `spreadDB` is the seat spread and `flatnessDB` the target RMS; for a
/// multi-way boundary, `flatnessDB` is the power-sum flatness and `spreadDB` the distortion penalty.
struct CrossoverCandidate: Equatable, Sendable {
    var crossoverHz: Double
    var scoreDB: Double
    var flatnessDB: Double
    var spreadDB: Double
}

/// The mains/sub suggestion of note 1.
struct BassCrossoverSuggestion: Equatable, Sendable {
    var reason: CrossoverSuggestionReason
    var mainsLimitHz: Double
    var subLimitHz: Double
    var rangeLowHz: Double
    var rangeHighHz: Double
    /// nil when the range is empty.
    var suggestedHz: Double?
    var suggestedScoreDB: Double
    /// The score of the settings' own crossover, nil when it could not be scored.
    var currentScoreDB: Double?
    var candidates: [CrossoverCandidate]
}

/// One driver of a multi-way speaker: its near-field response, optional far field, lowest safe crossover and
/// optional harmonic curves (H2...H5 in dB relative to the fundamental; `N60_MEASURE_NO_DATA_DB` where absent).
struct CrossoverWayMeasurement: Sendable {
    var frequenciesHz: [Double]
    var levelDB: [Double]
    var farFrequenciesHz: [Double] = []
    var farLevelDB: [Double] = []
    var mergeHz: Double = 0
    var lowestSafeHz: Double = 0
    var harmonicFrequenciesHz: [Double] = []
    /// Up to four curves (H2, H3, H4, H5), each one value per harmonic frequency.
    var harmonicDB: [[Double]] = []
}

/// One boundary between adjacent ways.
struct CrossoverBoundarySuggestion: Equatable, Sendable {
    var reason: CrossoverSuggestionReason
    var hasDistortionData: Bool
    var rangeLowHz: Double
    var rangeHighHz: Double
    var suggestedHz: Double?
    var suggestedScoreDB: Double
    var candidates: [CrossoverCandidate]
}

/// The multi-way suggestion of notes 3 and 4.
struct WayCrossoverSuggestion: Equatable, Sendable {
    /// Per way, nil when the way has no usable band.
    var usableBands: [ClosedRange<Double>?]
    var passbandDB: [Double]
    var boundaries: [CrossoverBoundarySuggestion]
}

extension RoomCorrectionCore {
    /// Scans the mains/sub crossover from guided seat captures (note 1). `settings` carries the system's family,
    /// order and current crossover; the fit band is fixed at 20-180 Hz by the core.
    static func suggestBassCrossover(
        irs: [[SeatImpulseResponse]],
        channels: [BassChannelSpec],
        sampleRate: Double,
        settings: BassOptimiserSettings
    ) throws -> BassCrossoverSuggestion {
        var suggestion = n60_correct_bass_suggestion()
        let status = try withBassProblem(irs: irs, channels: channels, sampleRate: sampleRate, settings: settings) { problem, params in
            n60_correct_bass_suggest(problem, params, &suggestion)
        }
        guard status == 0 else { throw CoreError.status(status) }
        let candidates = withUnsafeBytes(of: &suggestion.candidates) { raw in
            candidateList(raw, count: Int(suggestion.candidate_count))
        }
        return BassCrossoverSuggestion(
            reason: CrossoverSuggestionReason(rawValue: suggestion.reason) ?? .noOverlap,
            mainsLimitHz: suggestion.mains_limit_hz, subLimitHz: suggestion.sub_limit_hz,
            rangeLowHz: suggestion.range_low_hz, rangeHighHz: suggestion.range_high_hz,
            suggestedHz: suggestion.candidate_count > 0 ? suggestion.suggested_hz : nil,
            suggestedScoreDB: suggestion.suggested_score_db,
            currentScoreDB: suggestion.current_scored != 0 ? suggestion.current_score_db : nil,
            candidates: candidates)
    }

    /// Suggests every boundary of a two- to four-way speaker from its ways' measurements, low to high (notes 3, 4).
    /// `families` and `orders` give each boundary's crossover (n60/xover.h); empty means LR4 on every boundary.
    static func suggestWayCrossovers(
        ways: [CrossoverWayMeasurement],
        families: [UInt32] = [],
        orders: [UInt32] = []
    ) throws -> WayCrossoverSuggestion {
        let boundaryCount = ways.count - 1
        guard ways.count >= 2, ways.count <= Int(N60_CORRECT_MAX_WAYS),
              families.isEmpty || families.count == boundaryCount, orders.isEmpty || orders.count == boundaryCount,
              ways.allSatisfy({ way in
                  way.frequenciesHz.count == way.levelDB.count && way.farFrequenciesHz.count == way.farLevelDB.count
                      && way.harmonicDB.count <= 4 && way.harmonicDB.allSatisfy { $0.count == way.harmonicFrequenciesHz.count }
              })
        else { throw CoreError.status(N60_CORRECT_ERR_ARGUMENT) }

        // Copy every curve into storage that outlives the C call.
        var owned: [UnsafeMutablePointer<Double>] = []
        defer { owned.forEach { $0.deallocate() } }
        func copy(_ values: [Double]) -> UnsafePointer<Double>? {
            guard !values.isEmpty else { return nil }
            let pointer = UnsafeMutablePointer<Double>.allocate(capacity: values.count)
            pointer.initialize(from: values, count: values.count)
            owned.append(pointer)
            return UnsafePointer(pointer)
        }
        var responses = ways.map { way -> n60_correct_way_response in
            var response = n60_correct_way_response()
            response.frequencies_hz = copy(way.frequenciesHz)
            response.level_db = copy(way.levelDB)
            response.points = UInt32(way.frequenciesHz.count)
            response.far_frequencies_hz = copy(way.farFrequenciesHz)
            response.far_level_db = copy(way.farLevelDB)
            response.far_points = UInt32(way.farFrequenciesHz.count)
            response.merge_hz = way.mergeHz
            response.lowest_safe_hz = way.lowestSafeHz
            if !way.harmonicDB.isEmpty {
                response.harmonic_frequencies_hz = copy(way.harmonicFrequenciesHz)
                response.harmonic_points = UInt32(way.harmonicFrequenciesHz.count)
                let curves = (0..<4).map { index in index < way.harmonicDB.count ? copy(way.harmonicDB[index]) : nil }
                response.harmonic_db = (curves[0], curves[1], curves[2], curves[3])
            }
            return response
        }

        var suggestion = n60_correct_way_suggestion()
        let status: Int32 = responses.withUnsafeMutableBufferPointer { pointer in
            var params = n60_correct_way_params()
            n60_correct_way_defaults(pointer.baseAddress, UInt32(pointer.count), &params)
            withUnsafeMutableBytes(of: &params.family) { raw in
                let base = raw.baseAddress!.assumingMemoryBound(to: UInt32.self)
                for (index, family) in families.enumerated() { base[index] = family }
            }
            withUnsafeMutableBytes(of: &params.order) { raw in
                let base = raw.baseAddress!.assumingMemoryBound(to: UInt32.self)
                for (index, order) in orders.enumerated() { base[index] = order }
            }
            return n60_correct_way_suggest(&params, &suggestion)
        }
        guard status == 0 else { throw CoreError.status(status) }

        let count = Int(suggestion.way_count)
        let lows = withUnsafeBytes(of: &suggestion.usable_low_hz) { Array($0.bindMemory(to: Double.self).prefix(count)) }
        let highs = withUnsafeBytes(of: &suggestion.usable_high_hz) { Array($0.bindMemory(to: Double.self).prefix(count)) }
        let passband = withUnsafeBytes(of: &suggestion.passband_db) { Array($0.bindMemory(to: Double.self).prefix(count)) }
        let boundaries = withUnsafeBytes(of: &suggestion.boundaries) { raw -> [CrossoverBoundarySuggestion] in
            let base = raw.baseAddress!.assumingMemoryBound(to: n60_correct_way_boundary.self)
            return (0..<max(count - 1, 0)).map { index in
                var boundary = base[index]
                let candidates = withUnsafeBytes(of: &boundary.candidates) { candidateList($0, count: Int(boundary.candidate_count)) }
                return CrossoverBoundarySuggestion(
                    reason: CrossoverSuggestionReason(rawValue: boundary.reason) ?? .noUsableBand,
                    hasDistortionData: boundary.distortion_data != 0,
                    rangeLowHz: boundary.range_low_hz, rangeHighHz: boundary.range_high_hz,
                    suggestedHz: boundary.candidate_count > 0 ? boundary.suggested_hz : nil,
                    suggestedScoreDB: boundary.suggested_score_db, candidates: candidates)
            }
        }
        return WayCrossoverSuggestion(
            usableBands: zip(lows, highs).map { low, high in low > 0 && high > low ? low...high : nil },
            passbandDB: passband, boundaries: boundaries)
    }

    private static func candidateList(_ raw: UnsafeRawBufferPointer, count: Int) -> [CrossoverCandidate] {
        let base = raw.baseAddress!.assumingMemoryBound(to: n60_correct_suggest_candidate.self)
        return (0..<count).map { index in
            let item = base[index]
            return CrossoverCandidate(
                crossoverHz: item.crossover_hz, scoreDB: item.score_db, flatnessDB: item.flatness_db, spreadDB: item.spread_db)
        }
    }
}
