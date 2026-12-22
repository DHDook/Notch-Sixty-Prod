import Foundation

// E25 S4: pure logic behind the adaptive Alignment, Bass and Correction steps. The steps read the arrangement
// class: feeds only on two channels, a mono-bass design for class C, a skipped bass step with the matrix reason for
// the downstream classes. No SwiftUI, no engine; nothing here runs on an audio thread. Delays are in milliseconds
// and every frame count is computed from the measurement's own rate, so the logic is rate-free.

// MARK: - What each step does for an arrangement

enum SystemSetupBassStepMode: Equatable, Sendable {
    /// A DSP-fed subwoofer on its own output: the existing joint design (class A).
    case dspSubwoofers
    /// Class C: the crossover frequency and slope of the pair's mono bass are designed from the feed measurements.
    case monoBass
    /// Nothing to design; the text says why.
    case skipped(reason: String)
}

enum SystemSetupAdaptiveSteps {
    /// Two channels in use means the feeds are measured and aligned; there is no profile and no sub output.
    /// An output group is never one: `channelsInUse` counts its leader only (E39 S6b). With `e39.multi-dac` off a stored
    /// group is not looked at, as before.
    static func isFeedSession(
        _ arrangement: SystemArrangement?, outputGroups: Bool
    ) -> Bool {
        arrangement.map { $0.outputs.channelsInUse == 2 && !(outputGroups && !$0.outputs.group.isSingleDevice) } ?? false
    }

    static func bassMode(_ arrangement: SystemArrangement?) -> SystemSetupBassStepMode? {
        guard let arrangement else { return nil }
        switch arrangement.arrangementClass {
        case .a:
            return arrangement.bass == .dspToSubOutputs && arrangement.subwooferCount > 0
                ? .dspSubwoofers : .skipped(reason: "You have no subwoofer output, so there is nothing to blend.")
        case .b: return .skipped(reason: "All speakers play full range, so there is no bass to blend.")
        case .c: return .monoBass
        case .d, .e: return .skipped(reason: SystemCapabilityMatrix.receiverSetsBass)
        }
    }

    /// Shown on the Alignment step in place of subwoofer controls, nil when the app aligns a subwoofer itself.
    static func alignmentSubNote(_ arrangement: SystemArrangement?) -> String? {
        guard let arrangement else { return nil }
        switch arrangement.arrangementClass {
        case .d, .e: return SystemCapabilityMatrix.receiverSetsBass
        case .b, .c: return "Alignment covers the left and right feeds: level, delay and polarity."
        case .a: return nil
        }
    }

    /// Receiver advice for the Bass and Correction steps (downstream classes only).
    static func receiverAdvice(_ arrangement: SystemArrangement?) -> String? {
        guard let arrangement else { return nil }
        switch arrangement.arrangementClass {
        case .d, .e: return SystemCapabilityMatrix.receiverAdvice
        default: return nil
        }
    }

    /// How the Correction and verification steps describe a downstream sub, nil when none is downstream.
    static func correctionNote(_ arrangement: SystemArrangement?) -> String? {
        guard let arrangement else { return nil }
        switch arrangement.arrangementClass {
        case .d, .e:
            return "Each feed is corrected as the full system through the receiver. The subwoofer is part of that system and is not separable."
        default: return nil
        }
    }

    /// The measurement suite's label for a measured source: a downstream sub cannot be told apart from the feed.
    static func measuredSourceLabel(_ source: MultichannelCalibrationSource, arrangement: SystemArrangement?) -> String {
        guard let arrangement, arrangement.arrangementClass == .d || arrangement.arrangementClass == .e else {
            return source.displayName
        }
        switch source {
        case .speaker(let role) where role == .frontLeft || role == .frontRight:
            return "\(source.displayName) (with the receiver's subwoofer, not separable)"
        default: return source.displayName
        }
    }

    /// Why the compiler would refuse this arrangement, or nil.
    static func compileIssue(_ arrangement: SystemArrangement, allowsOutputGroups: Bool = false) -> String? {
        SystemSetupArrangementPlanner.refusal(
            arrangement, preserving: nil, allowsOutputGroups: allowsOutputGroups)
    }

    // MARK: Alignment on the feeds

    /// The left and right feed calibration the alignment rows describe. Nil when a feed is not among the rows.
    static func feedCalibration(
        from alignment: SystemSetupAlignment
    ) -> (left: SpeakerFeedCalibration, right: SpeakerFeedCalibration)? {
        func calibration(_ role: OutputProgramRole) -> SpeakerFeedCalibration? {
            guard let row = alignment.rows.first(where: { $0.source == .speaker(role) }) else { return nil }
            return SpeakerFeedCalibration(
                trimDB: row.levelDB, delayMs: row.delayMilliseconds, polarityInverted: row.polarityInverted)
        }
        guard let left = calibration(.frontLeft), let right = calibration(.frontRight) else { return nil }
        return (left, right)
    }

    /// The arrangement with the feeds' calibration replaced; the mono-bass filter is untouched.
    static func applying(
        feeds: (left: SpeakerFeedCalibration, right: SpeakerFeedCalibration), to arrangement: SystemArrangement
    ) -> SystemArrangement {
        var result = arrangement
        var alignment = result.stereoAlignment ?? StereoBassAlignment()
        alignment.left = feeds.left
        alignment.right = feeds.right
        result.stereoAlignment = alignment
        return result
    }
}

// MARK: - Mono-bass design

/// The Bass step for class C. The pair's crossover frequency and slope come from how low the weaker feed plays.
///
/// Rule (documented, deterministic): measure each feed's seat-weighted response, smoothed to a third of an octave,
/// against its 250 Hz to 2 kHz mean. The extension point is where the response last falls below -6 dB scanning down
/// from 250 Hz. The crossover sits a half octave above the weaker feed's extension point so the shared band stays
/// inside what both speakers reproduce, in 5 Hz steps within 60 to 120 Hz. Speakers that stop above 90 Hz get the
/// 48 dB per octave slope so the overlap with the rest of the program stays short; otherwise 24 dB per octave.
struct SystemSetupMonoBassDesign: Equatable, Sendable {
    static let crossoverRangeHz = 60.0...120.0
    static let referenceBandHz = 250.0...2_000.0
    static let extensionThresholdDB = -6.0
    static let harmonicHeadroom = 1.5
    static let steepSlopeAboveHz = 90.0
    /// Analysis window after the direct arrival, seconds.
    static let windowSeconds = 0.25

    var crossoverHz: Double
    var filter: MonoBassFilter
    var leftExtensionHz: Double
    var rightExtensionHz: Double
    var sampleRate: Double

    static func make(
        seats: [MultichannelCalibrationSeat],
        measurements: [MultichannelCalibrationMeasurement],
        sampleRate: Double
    ) throws -> SystemSetupMonoBassDesign {
        let included = seats.filter { $0.included && $0.weight > 0 }
        guard !included.isEmpty else { throw SystemSetupBassError.noMainSpeakers }
        func extensionHz(_ role: OutputProgramRole) throws -> Double {
            let source = MultichannelCalibrationSource.speaker(role)
            var power = [Double](repeating: 0, count: analysisGrid.count)
            var totalWeight = 0.0
            for seat in included {
                guard let m = measurements.last(where: { $0.seatID == seat.id && $0.source == source }) else {
                    throw SystemSetupBassError.missingMeasurement(seat: seat.name, source: source.displayName)
                }
                guard let arrival = m.channel.quality.directArrivalSeconds, arrival.isFinite, arrival >= 0 else {
                    throw SystemSetupBassError.missingArrival(source: source.displayName)
                }
                let p = powerSpectrum(m.channel.impulseResponse, arrivalSeconds: arrival, sampleRate: sampleRate)
                for i in p.indices { power[i] += seat.weight * p[i] }
                totalWeight += seat.weight
            }
            return extensionPoint(power: power.map { $0 / max(totalWeight, 1e-12) })
        }
        let left = try extensionHz(.frontLeft)
        let right = try extensionHz(.frontRight)
        return design(leftExtensionHz: left, rightExtensionHz: right, sampleRate: sampleRate)
    }

    /// The crossover and slope for the two feeds' extension points.
    static func design(leftExtensionHz: Double, rightExtensionHz: Double, sampleRate: Double) -> SystemSetupMonoBassDesign {
        let weaker = max(leftExtensionHz, rightExtensionHz)
        let raw = weaker * harmonicHeadroom
        let stepped = (raw / 5).rounded() * 5
        let fc = min(max(stepped, crossoverRangeHz.lowerBound), crossoverRangeHz.upperBound)
        let slope = weaker >= steepSlopeAboveHz ? 48 : 24
        return SystemSetupMonoBassDesign(
            crossoverHz: fc, filter: MonoBassFilter(family: .linkwitzRiley, slopeDBPerOctave: slope),
            leftExtensionHz: leftExtensionHz, rightExtensionHz: rightExtensionHz, sampleRate: sampleRate)
    }

    // MARK: Analysis

    /// 20 to 250 Hz at twelve points per octave, then the reference band at four points per octave.
    private static let lowGrid: [Double] = octaveSteps(lowHz: 20, perOctave: 12, octaves: log2(250.0 / 20.0))
    private static let referenceGrid: [Double] = octaveSteps(
        lowHz: referenceBandHz.lowerBound, perOctave: 4,
        octaves: log2(referenceBandHz.upperBound / referenceBandHz.lowerBound))

    /// `lowHz` times 2^(i / perOctave) for i in 0 ... ceil(perOctave * octaves) (core n60_measure_octave_steps).
    private static func octaveSteps(lowHz: Double, perOctave: Double, octaves: Double) -> [Double] {
        var out = [Double](repeating: 0, count: Int(ceil(perOctave * octaves)) + 1)
        out.withUnsafeMutableBufferPointer { n60_measure_octave_steps(lowHz, perOctave, UInt64($0.count), $0.baseAddress) }
        return out
    }
    private static let analysisGrid: [Double] = lowGrid + referenceGrid

    /// Squared magnitude at each analysis frequency, by a direct sum over the windowed response.
    static func powerSpectrum(_ impulse: [Float], arrivalSeconds: Double, sampleRate: Double) -> [Double] {
        // E21 S15 part 3k (G116): the windowed direct sum lives in the core.
        var out = [Double](repeating: 0, count: analysisGrid.count)
        impulse.withUnsafeBufferPointer { x in
            analysisGrid.withUnsafeBufferPointer { f in
                out.withUnsafeMutableBufferPointer { o in
                    _ = n60_measure_windowed_rotor_power(x.baseAddress, UInt64(x.count), arrivalSeconds, sampleRate,
                                                         windowSeconds, f.baseAddress, UInt64(f.count), o.baseAddress)
                }
            }
        }
        return out
    }

    /// Where the third-octave-smoothed response last falls below the threshold scanning down from 250 Hz; 20 Hz when
    /// it never does.
    static func extensionPoint(power: [Double]) -> Double {
        precondition(power.count >= lowGrid.count, "power must cover the analysis grid")
        return power.withUnsafeBufferPointer { p in
            lowGrid.withUnsafeBufferPointer { g in
                n60_measure_extension_point(p.baseAddress, UInt64(p.count), g.baseAddress, UInt64(g.count),
                                            extensionThresholdDB)
            }
        }
    }
}
