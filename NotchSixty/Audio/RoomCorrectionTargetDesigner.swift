import Foundation

enum RoomCorrectionTargetDesignError: Error, Equatable, LocalizedError {
    case emptyTarget
    case malformedTargetLine(Int)
    case invalidTargetFrequency(Int)
    case invalidTargetGain(Int)
    case insufficientTargetPoints
    case invalidTargetCurve
    case invalidResponse
    case mismatchedResponseGrid
    case invalidSmoothing(Double)
    case invalidCorrectionRange(low: Double, high: Double)
    case invalidMaximumBoost(Double)
    case invalidMaximumCut(Double)
    case invalidTapCount(Int)
    case invalidUsableRange(low: Double, high: Double)
    case noUsableCorrectionRange

    var errorDescription: String? {
        switch self {
        case .emptyTarget:
            return "The target file does not contain any target points."
        case .malformedTargetLine(let line):
            return "Target line \(line) must contain exactly two numeric columns: frequency in Hz and gain in dB."
        case .invalidTargetFrequency(let line):
            return "Target line \(line) contains an invalid frequency."
        case .invalidTargetGain(let line):
            return "Target line \(line) contains an invalid gain value."
        case .insufficientTargetPoints:
            return "A room-correction target requires at least two unique frequency points."
        case .invalidTargetCurve:
            return "The room-correction target must contain finite, strictly increasing frequency/gain points."
        case .invalidResponse:
            return "The aggregate room response is invalid or contains non-finite data."
        case .mismatchedResponseGrid:
            return "Left and right aggregate room responses must use the same frequency grid."
        case .invalidSmoothing(let value):
            return "Room-correction smoothing \(value) octaves is invalid."
        case .invalidCorrectionRange(let low, let high):
            return "Room-correction range \(low)...\(high) Hz is invalid."
        case .invalidMaximumBoost(let value):
            return "Room-correction maximum boost \(value) dB is invalid."
        case .invalidMaximumCut(let value):
            return "Room-correction maximum cut \(value) dB is invalid."
        case .invalidTapCount(let value):
            return "Room-correction FIR tap count \(value) is outside the supported 1...\(Int(N60_CONVOLUTION_MAX_TAPS)) range."
        case .invalidUsableRange(let low, let high):
            return "Measured usable range \(low)...\(high) Hz is invalid."
        case .noUsableCorrectionRange:
            return "The requested correction range does not overlap the measured usable range."
        }
    }
}

enum RoomCorrectionBuiltInTarget: String, CaseIterable, Identifiable, Sendable {
    case flat
    case gentleDownwardTilt
    case bassShelfAndTilt

    var id: String { rawValue }

    /// Read live (E21 G83): `e21.core-designers` takes the built-in points from the core (`n60/correct.h` section 7).
    private static var useCoreMaths: Bool { FeatureFlags.isEnabledProcessWide(.coreDesigners) }

    var curve: RoomCorrectionTargetCurve {
        if Self.useCoreMaths {
            var curve = swiftCurve
            let index = Self.allCases.firstIndex(of: self).map { $0 } ?? 0
            curve.points = RoomCorrectionCore.builtInTargetPoints(index: index)
            return curve
        }
        return swiftCurve
    }

    private var swiftCurve: RoomCorrectionTargetCurve {
        switch self {
        case .flat:
            return RoomCorrectionTargetCurve(
                id: UUID(uuidString: "6A782AB6-492B-46C9-A0A0-000000000101")!,
                name: "Flat",
                points: [
                    RoomCorrectionTargetPoint(frequencyHz: 20, gainDB: 0),
                    RoomCorrectionTargetPoint(frequencyHz: 20_000, gainDB: 0),
                ]
            )
        case .gentleDownwardTilt:
            return RoomCorrectionTargetCurve(
                id: UUID(uuidString: "6A782AB6-492B-46C9-A0A0-000000000102")!,
                name: "Gentle Downward Tilt",
                points: [
                    RoomCorrectionTargetPoint(frequencyHz: 20, gainDB: 1.0),
                    RoomCorrectionTargetPoint(frequencyHz: 1_000, gainDB: 0),
                    RoomCorrectionTargetPoint(frequencyHz: 20_000, gainDB: -2.5),
                ]
            )
        case .bassShelfAndTilt:
            return RoomCorrectionTargetCurve(
                id: UUID(uuidString: "6A782AB6-492B-46C9-A0A0-000000000103")!,
                name: "Bass Shelf + Tilt",
                points: [
                    RoomCorrectionTargetPoint(frequencyHz: 20, gainDB: 4.0),
                    RoomCorrectionTargetPoint(frequencyHz: 80, gainDB: 4.0),
                    RoomCorrectionTargetPoint(frequencyHz: 200, gainDB: 1.0),
                    RoomCorrectionTargetPoint(frequencyHz: 1_000, gainDB: 0),
                    RoomCorrectionTargetPoint(frequencyHz: 20_000, gainDB: -2.5),
                ]
            )
        }
    }
}

struct RoomCorrectionTargetCurveParser: Sendable {
    /// `e21.core-designers` when the parser is made; parity tests set it explicitly.
    var useCoreMaths = FeatureFlags.isEnabledProcessWide(.coreDesigners)

    func parse(
        _ text: String,
        name proposedName: String = "Imported Target",
        id: UUID = UUID()
    ) throws -> RoomCorrectionTargetCurve {
        if useCoreMaths {
            let points = try RoomCorrectionCore.parseTarget(text)
            let trimmedName = proposedName.trimmingCharacters(in: .whitespacesAndNewlines)
            return RoomCorrectionTargetCurve(
                id: id, name: trimmedName.isEmpty ? "Imported Target" : trimmedName, points: points)
        }
        var pointsByFrequency: [Double: (sum: Double, count: Int)] = [:]
        var sawDataLine = false

        for (offset, rawLine) in text.components(separatedBy: .newlines).enumerated() {
            let lineNumber = offset + 1
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            if line.hasPrefix("#") || line.hasPrefix(";") || line.hasPrefix("*") || line.hasPrefix("//") {
                continue
            }
            sawDataLine = true
            let fields = line
                .replacingOccurrences(of: ",", with: " ")
                .split(whereSeparator: { $0.isWhitespace })
            guard fields.count == 2,
                  let frequency = Double(fields[0]),
                  let gain = Double(fields[1]) else {
                throw RoomCorrectionTargetDesignError.malformedTargetLine(lineNumber)
            }
            guard frequency.isFinite, frequency > 0 else {
                throw RoomCorrectionTargetDesignError.invalidTargetFrequency(lineNumber)
            }
            guard gain.isFinite else {
                throw RoomCorrectionTargetDesignError.invalidTargetGain(lineNumber)
            }
            let existing = pointsByFrequency[frequency] ?? (0, 0)
            pointsByFrequency[frequency] = (existing.sum + gain, existing.count + 1)
        }

        guard sawDataLine else { throw RoomCorrectionTargetDesignError.emptyTarget }
        let points = pointsByFrequency
            .map { frequency, accumulation in
                RoomCorrectionTargetPoint(
                    frequencyHz: frequency,
                    gainDB: accumulation.sum / Double(accumulation.count)
                )
            }
            .sorted { $0.frequencyHz < $1.frequencyHz }
        guard points.count >= 2 else {
            throw RoomCorrectionTargetDesignError.insufficientTargetPoints
        }

        let trimmedName = proposedName.trimmingCharacters(in: .whitespacesAndNewlines)
        return RoomCorrectionTargetCurve(
            id: id,
            name: trimmedName.isEmpty ? "Imported Target" : trimmedName,
            points: points
        )
    }
}

extension RoomCorrectionTargetCurve {
    /// Piecewise-linear in log frequency, held outside the curve; the maths is in the core (E21 S16).
    func interpolatedGainDB(at frequencyHz: Double) throws -> Double {
        try RoomCorrectionTargetMath.validateTarget(self)
        guard frequencyHz.isFinite, frequencyHz > 0 else {
            throw RoomCorrectionTargetDesignError.invalidTargetCurve
        }
        return try RoomCorrectionCore.interpolateTarget(points, at: [frequencyHz])[0]
    }
}

struct RoomCorrectionMagnitudeSmoother: Sendable {
    func smooth(
        _ response: RoomCorrectionFrequencyResponse,
        octaves: Double
    ) throws -> RoomCorrectionFrequencyResponse {
        try RoomCorrectionTargetMath.validateResponse(response)
        guard octaves.isFinite, octaves >= 0 else {
            throw RoomCorrectionTargetDesignError.invalidSmoothing(octaves)
        }
        guard octaves > 0 else {
            return RoomCorrectionFrequencyResponse(
                frequenciesHz: response.frequenciesHz,
                magnitudeDB: response.magnitudeDB,
                phaseRadians: nil
            )
        }

        let smoothed = try RoomCorrectionCore.smoothMagnitude(response, octaves: octaves)
        return RoomCorrectionFrequencyResponse(
            frequenciesHz: response.frequenciesHz,
            magnitudeDB: smoothed,
            phaseRadians: nil
        )
    }
}


enum IntelligentTargetPreference: String, CaseIterable, Identifiable, Sendable {
    case neutral
    case warm
    case studio

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .neutral: return "Neutral"
        case .warm: return "Warm"
        case .studio: return "Studio"
        }
    }

    fileprivate var nominalBassShelfDB: Double {
        switch self {
        case .neutral: return 2.0
        case .warm: return 3.0
        case .studio: return 1.0
        }
    }

    fileprivate var nominalTrebleAt20KDB: Double {
        switch self {
        case .neutral: return -2.5
        case .warm: return -3.0
        case .studio: return -1.5
        }
    }

    fileprivate var stableTargetID: UUID {
        switch self {
        case .neutral:
            return UUID(uuidString: "6A782AB6-492B-46C9-A0A0-000000000201")!
        case .warm:
            return UUID(uuidString: "6A782AB6-492B-46C9-A0A0-000000000202")!
        case .studio:
            return UUID(uuidString: "6A782AB6-492B-46C9-A0A0-000000000203")!
        }
    }
}

struct IntelligentTargetEvidenceSample: Sendable {
    var label: String
    var response: RoomCorrectionFrequencyResponse
    var quality: RoomCorrectionMeasurementQuality
    var weight: Double
}

struct IntelligentTargetGenerationReport: Equatable, Sendable {
    var preference: IntelligentTargetPreference
    var target: RoomCorrectionTargetCurve
    var confidence: Double
    var referenceLevelDB: Double
    var estimatedBassExtensionHz: Double
    var generatedBassShelfDB: Double
    var generatedTrebleAt20KDB: Double
    var effectiveLowHz: Double
    var effectiveHighHz: Double
    var meanSpatialDeviationDB: Double
    var maximumRequestedBoostDB: Double
    var maximumRequestedCutDB: Double
    var fallbackUsed: Bool
    var clampDecisions: [String]
    var warnings: [String]
}

enum IntelligentTargetGenerationError: Error, Equatable, LocalizedError {
    case noEvidence
    case invalidEvidence(String)
    case noUsableBand
    case invalidParameters

    var errorDescription: String? {
        switch self {
        case .noEvidence:
            return "Automatic target generation requires measured acoustic evidence."
        case .invalidEvidence(let label):
            return "Automatic target generation found invalid response data for \(label)."
        case .noUsableBand:
            return "Automatic target generation could not find a trustworthy common correction band."
        case .invalidParameters:
            return "Automatic target generation received invalid correction limits."
        }
    }
}

/// Deterministic, explainable target generation from measured acoustic evidence.
///
/// The generator deliberately models only broad tonal trend. It uses heavy
/// smoothing and robust statistics so room modes, combing and narrow nulls do
/// not become target features. The output is an ordinary editable
/// RoomCorrectionTargetCurve and remains subject to PR86 verification.
struct IntelligentRoomTargetGenerator: Sendable {
    static let analysisSmoothingOctaves = 2.0 / 3.0 // N60_CORRECT_TARGET_ANALYSIS_SMOOTHING_OCTAVES (a C expression macro Swift cannot import)
    static let minimumConfidence = N60_CORRECT_TARGET_MIN_CONFIDENCE
    static let maximumBassShelfDB = N60_CORRECT_TARGET_MAX_BASS_SHELF_DB
    static let minimumTrebleAt20KDB = N60_CORRECT_TARGET_MIN_TREBLE_AT_20K_DB
    static let maximumTrebleAt20KDB = N60_CORRECT_TARGET_MAX_TREBLE_AT_20K_DB
    static let bassRollOffThresholdDB = N60_CORRECT_TARGET_BASS_ROLL_OFF_DB
    static let referenceBandLowHz = N60_CORRECT_TARGET_REFERENCE_LOW_HZ
    static let referenceBandHighHz = N60_CORRECT_TARGET_REFERENCE_HIGH_HZ

    /// Averages the left and right aggregate and the listening positions' responses into one target.
    func generate(
        aggregate: RoomCorrectionAggregateResponse,
        positions: [RoomCorrectionMeasurementPosition],
        parameters: RoomCorrectionDesignParameters,
        preference: IntelligentTargetPreference
    ) throws -> IntelligentTargetGenerationReport {
        let samples = positions
            .filter { $0.included && $0.weight.isFinite && $0.weight > 0 }
            .flatMap { position -> [IntelligentTargetEvidenceSample] in
                var result: [IntelligentTargetEvidenceSample] = []
                if let left = position.left.transferFunction {
                    result.append(
                        IntelligentTargetEvidenceSample(
                            label: "\(position.name) Left",
                            response: left,
                            quality: position.left.quality,
                            weight: position.weight * 0.5
                        )
                    )
                }
                if let right = position.right.transferFunction {
                    result.append(
                        IntelligentTargetEvidenceSample(
                            label: "\(position.name) Right",
                            response: right,
                            quality: position.right.quality,
                            weight: position.weight * 0.5
                        )
                    )
                }
                return result
            }
        return try report(
            RoomCorrectionCore.intelligentTarget(
                samples: samples, aggregate: aggregate, parameters: parameters, preference: preference),
            preference: preference
        )
    }

    /// The aggregate is the weighted mean of the samples on the first sample's grid.
    func generate(
        samples: [IntelligentTargetEvidenceSample],
        parameters: RoomCorrectionDesignParameters,
        preference: IntelligentTargetPreference
    ) throws -> IntelligentTargetGenerationReport {
        try report(
            RoomCorrectionCore.intelligentTarget(
                samples: samples, aggregate: nil, parameters: parameters, preference: preference),
            preference: preference
        )
    }

    /// Wording only: every number, flag and decision comes from the core.
    private func report(
        _ result: RoomCorrectionCore.IntelligentTarget,
        preference: IntelligentTargetPreference
    ) throws -> IntelligentTargetGenerationReport {
        let out = result.out
        var warnings: [String] = []
        var decisions: [String] = []
        if out.flags & N60_CORRECT_TARGET_FLAG_LOW_CONFIDENCE != 0 {
            warnings.append("Measurement confidence is below 70%; target aggressiveness was reduced.")
        }
        if out.flags & N60_CORRECT_TARGET_FLAG_HIGH_VARIANCE != 0 {
            warnings.append("Listening-position variance is high; broad target shaping was reduced.")
        }
        if out.flags & N60_CORRECT_TARGET_FLAG_LIMITED_BASS != 0 {
            warnings.append("Measured bass extension is limited; the generated low-frequency shelf was reduced.")
        }
        for anchor in result.anchors where anchor.clamped {
            decisions.append(
                "\(Self.frequencyLabel(anchor.frequencyHz)) target was clamped from \(Self.db(anchor.desiredDB)) to \(Self.db(anchor.feasibleDB)) to respect correction limits."
            )
        }
        if out.low_boundary_moves > 0 {
            decisions.append(
                "Low-frequency target boundary moved upward because the measured response cannot reach a bounded target within configured correction limits."
            )
        }
        if out.high_boundary_moves > 0 {
            decisions.append(
                "High-frequency target boundary moved downward because the measured response cannot reach a bounded target within configured correction limits."
            )
        }
        if out.flags & N60_CORRECT_TARGET_FLAG_SAFETY_CLAMP != 0 {
            warnings.append("Generated target required safety clamping at one or more frequencies.")
        }
        let kept = result.anchors[Int(out.first_kept)...Int(out.last_kept)]
        let target = RoomCorrectionTargetCurve(
            id: preference.stableTargetID,
            name: "Adaptive \(preference.displayName)",
            points: kept.map { RoomCorrectionTargetPoint(frequencyHz: $0.frequencyHz, gainDB: $0.feasibleDB) }
        )
        return IntelligentTargetGenerationReport(
            preference: preference,
            target: target,
            confidence: out.confidence,
            referenceLevelDB: out.reference_level_db,
            estimatedBassExtensionHz: out.bass_extension_hz,
            generatedBassShelfDB: out.bass_shelf_db,
            generatedTrebleAt20KDB: out.treble_at_20k_db,
            effectiveLowHz: out.effective_low_hz,
            effectiveHighHz: out.effective_high_hz,
            meanSpatialDeviationDB: out.mean_spatial_deviation_db,
            maximumRequestedBoostDB: out.maximum_boost_db,
            maximumRequestedCutDB: out.maximum_cut_db,
            fallbackUsed: out.flags & N60_CORRECT_TARGET_FLAG_LOW_CONFIDENCE != 0,
            clampDecisions: Self.unique(decisions),
            warnings: Self.unique(warnings)
        )
    }

    private static func db(_ value: Double) -> String {
        String(format: "%.2f dB", value)
    }

    private static func frequencyLabel(_ value: Double) -> String {
        if value >= 1_000 {
            return String(format: "%.1f kHz", value / 1_000)
        }
        return String(format: "%.0f Hz", value)
    }

    private static func unique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }
}

struct RoomCorrectionCorrectionPreview: Equatable, Sendable {
    var targetResponse: RoomCorrectionFrequencyResponse
    var smoothedLeftResponse: RoomCorrectionFrequencyResponse
    var smoothedRightResponse: RoomCorrectionFrequencyResponse
    var leftCorrectionResponse: RoomCorrectionFrequencyResponse
    var rightCorrectionResponse: RoomCorrectionFrequencyResponse
    var effectiveCorrectionLowHz: Double
    var effectiveCorrectionHighHz: Double
    var maximumPositiveCorrectionDB: Double
    var estimatedHeadroomDB: Double
}

struct RoomCorrectionCorrectionPreviewDesigner: Sendable {
    static let narrowNullProtectionStartDB = 6.0
    static let edgeTaperOctaves = 1.0 / 6.0

    /// `e21.core-designers` when the designer is made; parity tests set it explicitly. On: the core computes the preview.
    var useCoreMaths = FeatureFlags.isEnabledProcessWide(.coreDesigners)

    private let smoother = RoomCorrectionMagnitudeSmoother()

    func preview(
        aggregate: RoomCorrectionAggregateResponse,
        target: RoomCorrectionTargetCurve,
        parameters: RoomCorrectionDesignParameters,
        usableLowHz: Double? = nil,
        usableHighHz: Double? = nil
    ) throws -> RoomCorrectionCorrectionPreview {
        if useCoreMaths {
            return try RoomCorrectionCore.correctionPreview(
                aggregate: aggregate, target: target, parameters: parameters,
                usableLowHz: usableLowHz, usableHighHz: usableHighHz)
        }
        try RoomCorrectionTargetMath.validateResponse(aggregate.leftResponse)
        try RoomCorrectionTargetMath.validateResponse(aggregate.rightResponse)
        guard RoomCorrectionTargetMath.frequencyGridsMatch(
            aggregate.leftResponse.frequenciesHz,
            aggregate.rightResponse.frequenciesHz
        ) else {
            throw RoomCorrectionTargetDesignError.mismatchedResponseGrid
        }
        try RoomCorrectionTargetMath.validateTarget(target)
        try validateParameters(parameters)

        let frequencies = aggregate.leftResponse.frequenciesHz
        guard let firstFrequency = frequencies.first, let lastFrequency = frequencies.last else {
            throw RoomCorrectionTargetDesignError.invalidResponse
        }
        let measuredLow = usableLowHz ?? firstFrequency
        let measuredHigh = usableHighHz ?? lastFrequency
        guard measuredLow.isFinite, measuredLow > 0,
              measuredHigh.isFinite, measuredHigh > measuredLow else {
            throw RoomCorrectionTargetDesignError.invalidUsableRange(
                low: measuredLow,
                high: measuredHigh
            )
        }

        let effectiveLow = max(max(parameters.correctionLowHz, measuredLow), firstFrequency)
        let effectiveHigh = min(min(parameters.correctionHighHz, measuredHigh), lastFrequency)
        guard effectiveHigh > effectiveLow else {
            throw RoomCorrectionTargetDesignError.noUsableCorrectionRange
        }

        let smoothedLeft = try smoother.smooth(
            aggregate.leftResponse,
            octaves: parameters.smoothingOctaves
        )
        let smoothedRight = try smoother.smooth(
            aggregate.rightResponse,
            octaves: parameters.smoothingOctaves
        )
        var targetMagnitudes = [Double](repeating: 0, count: frequencies.count)
        for index in frequencies.indices {
            targetMagnitudes[index] = try target.interpolatedGainDB(at: frequencies[index])
        }
        let targetResponse = RoomCorrectionFrequencyResponse(
            frequenciesHz: frequencies,
            magnitudeDB: targetMagnitudes,
            phaseRadians: nil
        )

        let leftCorrection = makeCorrection(
            raw: aggregate.leftResponse,
            smoothed: smoothedLeft,
            target: targetResponse,
            parameters: parameters,
            effectiveLow: effectiveLow,
            effectiveHigh: effectiveHigh
        )
        let rightCorrection = makeCorrection(
            raw: aggregate.rightResponse,
            smoothed: smoothedRight,
            target: targetResponse,
            parameters: parameters,
            effectiveLow: effectiveLow,
            effectiveHigh: effectiveHigh
        )
        let maximumPositive = max(
            max(
                leftCorrection.magnitudeDB.max() ?? 0,
                rightCorrection.magnitudeDB.max() ?? 0
            ),
            0
        )
        let estimatedHeadroom = maximumPositive > 0
            ? ceil((maximumPositive + 0.25) * 2.0) / 2.0
            : 0

        return RoomCorrectionCorrectionPreview(
            targetResponse: targetResponse,
            smoothedLeftResponse: smoothedLeft,
            smoothedRightResponse: smoothedRight,
            leftCorrectionResponse: leftCorrection,
            rightCorrectionResponse: rightCorrection,
            effectiveCorrectionLowHz: effectiveLow,
            effectiveCorrectionHighHz: effectiveHigh,
            maximumPositiveCorrectionDB: maximumPositive,
            estimatedHeadroomDB: estimatedHeadroom
        )
    }

    private func validateParameters(_ parameters: RoomCorrectionDesignParameters) throws {
        guard parameters.correctionLowHz.isFinite,
              parameters.correctionHighHz.isFinite,
              parameters.correctionLowHz > 0,
              parameters.correctionHighHz > parameters.correctionLowHz else {
            throw RoomCorrectionTargetDesignError.invalidCorrectionRange(
                low: parameters.correctionLowHz,
                high: parameters.correctionHighHz
            )
        }
        guard parameters.smoothingOctaves.isFinite, parameters.smoothingOctaves >= 0 else {
            throw RoomCorrectionTargetDesignError.invalidSmoothing(parameters.smoothingOctaves)
        }
        guard parameters.maximumBoostDB.isFinite, parameters.maximumBoostDB >= 0 else {
            throw RoomCorrectionTargetDesignError.invalidMaximumBoost(parameters.maximumBoostDB)
        }
        guard parameters.maximumCutDB.isFinite, parameters.maximumCutDB >= 0 else {
            throw RoomCorrectionTargetDesignError.invalidMaximumCut(parameters.maximumCutDB)
        }
        guard parameters.requestedTapCount > 0,
              parameters.requestedTapCount <= Int(N60_CONVOLUTION_MAX_TAPS) else {
            throw RoomCorrectionTargetDesignError.invalidTapCount(parameters.requestedTapCount)
        }
    }

    private func makeCorrection(
        raw: RoomCorrectionFrequencyResponse,
        smoothed: RoomCorrectionFrequencyResponse,
        target: RoomCorrectionFrequencyResponse,
        parameters: RoomCorrectionDesignParameters,
        effectiveLow: Double,
        effectiveHigh: Double
    ) -> RoomCorrectionFrequencyResponse {
        var correction = [Double](repeating: 0, count: raw.magnitudeDB.count)
        for index in raw.frequenciesHz.indices {
            let frequency = raw.frequenciesHz[index]
            guard frequency >= effectiveLow, frequency <= effectiveHigh else { continue }

            var requested = target.magnitudeDB[index] - smoothed.magnitudeDB[index]
            requested = min(max(requested, -parameters.maximumCutDB), parameters.maximumBoostDB)

            if requested > 0 {
                let narrowNullDepth = max(
                    0,
                    smoothed.magnitudeDB[index] - raw.magnitudeDB[index]
                )
                if narrowNullDepth > Self.narrowNullProtectionStartDB {
                    let protectedBoost = max(
                        0,
                        parameters.maximumBoostDB
                            - (narrowNullDepth - Self.narrowNullProtectionStartDB)
                    )
                    requested = min(requested, protectedBoost)
                }
            }

            correction[index] = requested * edgeTaper(
                frequency: frequency,
                low: effectiveLow,
                high: effectiveHigh
            ) * parameters.effectiveStrength  // E30 S2: flag-off parity of the core's strength
        }
        return RoomCorrectionFrequencyResponse(
            frequenciesHz: raw.frequenciesHz,
            magnitudeDB: correction,
            phaseRadians: nil
        )
    }

    private func edgeTaper(frequency: Double, low: Double, high: Double) -> Double {
        guard frequency > low, frequency < high else { return 0 }
        let totalOctaves = log2(high / low)
        let taperWidth = min(Self.edgeTaperOctaves, max(totalOctaves * 0.25, 1.0e-9))
        let distance = min(log2(frequency / low), log2(high / frequency))
        guard distance < taperWidth else { return 1 }
        let normalized = min(max(distance / taperWidth, 0), 1)
        return 0.5 - 0.5 * cos(Double.pi * normalized)
    }
}

private enum RoomCorrectionTargetMath {
    static func validateTarget(_ target: RoomCorrectionTargetCurve) throws {
        guard target.points.count >= 2 else {
            throw RoomCorrectionTargetDesignError.insufficientTargetPoints
        }
        var previous = 0.0
        for point in target.points {
            guard point.frequencyHz.isFinite,
                  point.frequencyHz > previous,
                  point.gainDB.isFinite else {
                throw RoomCorrectionTargetDesignError.invalidTargetCurve
            }
            previous = point.frequencyHz
        }
    }

    static func validateResponse(_ response: RoomCorrectionFrequencyResponse) throws {
        guard !response.frequenciesHz.isEmpty,
              response.frequenciesHz.count == response.magnitudeDB.count,
              response.phaseRadians == nil || response.phaseRadians?.count == response.frequenciesHz.count else {
            throw RoomCorrectionTargetDesignError.invalidResponse
        }
        var previous = 0.0
        for index in response.frequenciesHz.indices {
            let frequency = response.frequenciesHz[index]
            guard frequency.isFinite,
                  frequency > previous,
                  response.magnitudeDB[index].isFinite else {
                throw RoomCorrectionTargetDesignError.invalidResponse
            }
            if let phase = response.phaseRadians, !phase[index].isFinite {
                throw RoomCorrectionTargetDesignError.invalidResponse
            }
            previous = frequency
        }
    }

    static func frequencyGridsMatch(_ lhs: [Double], _ rhs: [Double]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for index in lhs.indices {
            let tolerance = max(1.0e-6, abs(lhs[index]) * 1.0e-9)
            if abs(lhs[index] - rhs[index]) > tolerance { return false }
        }
        return true
    }
}
