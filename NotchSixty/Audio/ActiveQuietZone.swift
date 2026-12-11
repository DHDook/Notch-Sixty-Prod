import Foundation

enum ActiveQuietZoneStatus: String, Codable, Equatable, Sendable {
    case observe
    case eligible
    case probing
    case cancelling
    case hold
    case fault

    var displayName: String {
        switch self {
        case .observe: return "Observe"
        case .eligible: return "Eligible"
        case .probing: return "Probing"
        case .cancelling: return "Cancelling"
        case .hold: return "Hold"
        case .fault: return "Fault"
        }
    }
}

enum ActiveQuietZoneHoldReason: String, Codable, Equatable, Sendable {
    case disabled
    case ambientEvidenceUnavailable
    case playbackSeparationUntrusted
    case noiseNotStationary
    case noEligibleTone
    case toneNotPersistent
    case acousticModelRequired
    case insufficientOutputHeadroom
    case verificationPending
    case verificationRegression
    case phaseReferenceUnavailable
    case protectionActive
    case unsupportedRoute
}

struct ActiveQuietZoneConfiguration: Codable, Equatable, Sendable {
    static let hardMaximumToneCount = 4
    static let hardMinimumFrequencyHz = 20.0
    static let hardMaximumFrequencyHz = 150.0

    var enabled = false
    var minimumFrequencyHz = 25.0
    var maximumFrequencyHz = 150.0
    var maximumToneCount = 4

    var minimumSeparationConfidence = 0.85
    var minimumStationarity = 0.80
    var minimumTonalProminenceDB = 12.0
    var requiredStableWindows = 4
    var stableFrequencyToleranceHz = 0.75

    var regularization = 0.02
    var probePeakDBFS = -42.0
    var maximumPerSourceTonePeakDBFS = -24.0
    var maximumAggregateSourcePeakDBFS = -18.0

    var minimumProbeImprovementDB = 1.0
    var maximumAllowedRegressionDB = 1.0
    var targetReductionDB = 6.0

    var armRampMilliseconds = 500.0
    var faultFadeMilliseconds = 100.0

    func validated() throws -> ActiveQuietZoneConfiguration {
        guard minimumFrequencyHz.isFinite,
              maximumFrequencyHz.isFinite,
              minimumFrequencyHz
                >= Self.hardMinimumFrequencyHz,
              maximumFrequencyHz
                <= Self.hardMaximumFrequencyHz,
              maximumFrequencyHz > minimumFrequencyHz,
              maximumToneCount > 0,
              maximumToneCount <= Self.hardMaximumToneCount,
              minimumSeparationConfidence.isFinite,
              (0.5...0.99).contains(
                minimumSeparationConfidence
              ),
              minimumStationarity.isFinite,
              (0.5...0.99).contains(minimumStationarity),
              minimumTonalProminenceDB.isFinite,
              (6.0...40.0).contains(
                minimumTonalProminenceDB
              ),
              requiredStableWindows >= 2,
              requiredStableWindows <= 12,
              stableFrequencyToleranceHz.isFinite,
              stableFrequencyToleranceHz > 0,
              stableFrequencyToleranceHz <= 3,
              regularization.isFinite,
              regularization > 0,
              regularization <= 1,
              probePeakDBFS.isFinite,
              probePeakDBFS <= -30,
              probePeakDBFS >= -72,
              maximumPerSourceTonePeakDBFS.isFinite,
              maximumPerSourceTonePeakDBFS <= -12,
              maximumPerSourceTonePeakDBFS >= -48,
              maximumAggregateSourcePeakDBFS.isFinite,
              maximumAggregateSourcePeakDBFS <= -9,
              maximumAggregateSourcePeakDBFS >= -36,
              maximumAggregateSourcePeakDBFS
                >= maximumPerSourceTonePeakDBFS,
              minimumProbeImprovementDB.isFinite,
              (0.25...6).contains(
                minimumProbeImprovementDB
              ),
              maximumAllowedRegressionDB.isFinite,
              (0.25...6).contains(
                maximumAllowedRegressionDB
              ),
              targetReductionDB.isFinite,
              (1...15).contains(targetReductionDB),
              armRampMilliseconds.isFinite,
              (100...5_000).contains(
                armRampMilliseconds
              ),
              faultFadeMilliseconds.isFinite,
              (20...1_000).contains(
                faultFadeMilliseconds
              ) else {
            throw ActiveQuietZoneError.invalidConfiguration
        }
        return self
    }
}

struct ActiveQuietZoneComplex:
    Equatable, Codable, Sendable
{
    var real: Double
    var imaginary: Double

    static let zero = ActiveQuietZoneComplex(
        real: 0,
        imaginary: 0
    )

    // E21 S15 part 3e (G104): the complex maths runs in the core (n60/anc_design.h v3); this type only carries values.
    init(real: Double, imaginary: Double) {
        self.real = real
        self.imaginary = imaginary
    }

    init(_ value: n60_anc_complex) {
        self.init(real: value.re, imaginary: value.im)
    }

    var core: n60_anc_complex {
        n60_anc_complex(re: real, im: imaginary)
    }

    var magnitude: Double {
        n60_anc_complex_abs(core)
    }

    var magnitudeDB: Double {
        n60_anc_complex_db(core)
    }

    var phaseRadians: Double {
        n60_anc_complex_arg(core)
    }

    var conjugate: ActiveQuietZoneComplex {
        ActiveQuietZoneComplex(
            real: real,
            imaginary: -imaginary
        )
    }

    static func + (
        lhs: ActiveQuietZoneComplex,
        rhs: ActiveQuietZoneComplex
    ) -> ActiveQuietZoneComplex {
        ActiveQuietZoneComplex(n60_anc_complex_add(lhs.core, rhs.core))
    }

    static func - (
        lhs: ActiveQuietZoneComplex,
        rhs: ActiveQuietZoneComplex
    ) -> ActiveQuietZoneComplex {
        ActiveQuietZoneComplex(n60_anc_complex_sub(lhs.core, rhs.core))
    }

    static prefix func - (
        value: ActiveQuietZoneComplex
    ) -> ActiveQuietZoneComplex {
        ActiveQuietZoneComplex(
            real: -value.real,
            imaginary: -value.imaginary
        )
    }

    static func * (
        lhs: ActiveQuietZoneComplex,
        rhs: ActiveQuietZoneComplex
    ) -> ActiveQuietZoneComplex {
        ActiveQuietZoneComplex(n60_anc_complex_mul(lhs.core, rhs.core))
    }

    static func * (
        lhs: ActiveQuietZoneComplex,
        rhs: Double
    ) -> ActiveQuietZoneComplex {
        ActiveQuietZoneComplex(n60_anc_complex_scale(lhs.core, rhs))
    }

    static func / (
        lhs: ActiveQuietZoneComplex,
        rhs: Double
    ) -> ActiveQuietZoneComplex {
        ActiveQuietZoneComplex(n60_anc_complex_div_real(lhs.core, rhs))
    }

    static func / (
        lhs: ActiveQuietZoneComplex,
        rhs: ActiveQuietZoneComplex
    ) -> ActiveQuietZoneComplex {
        ActiveQuietZoneComplex(n60_anc_complex_div(lhs.core, rhs.core))
    }

    var unitPhase: ActiveQuietZoneComplex? {
        var unit = n60_anc_complex()
        guard n60_anc_complex_unit(core, &unit) != 0 else {
            return nil
        }
        return ActiveQuietZoneComplex(unit)
    }

    func scaled(toMaximumMagnitude maximum: Double)
        -> ActiveQuietZoneComplex
    {
        ActiveQuietZoneComplex(n60_anc_complex_limit(core, maximum))
    }
}

struct ActiveQuietZoneRuntimeTone:
    Equatable, Sendable, Identifiable
{
    let frequencyHz: Double
    let leftOutput: ActiveQuietZoneComplex
    let rightOutput: ActiveQuietZoneComplex

    var id: Double { frequencyHz }
}

struct ActiveQuietZoneRuntimeTarget: Equatable, Sendable {
    var tones: [ActiveQuietZoneRuntimeTone]
    var transitionMilliseconds: Double
    /// E4 S12 arm token: the engine's `liveTreatmentGeneration` captured when the user armed.
    /// The engine rejects an active target whose token is nil or predates the last transport
    /// teardown or disarm. Inactive (fade-out) targets need no token.
    var armGeneration: UInt64?

    static let bypassed = ActiveQuietZoneRuntimeTarget(
        tones: [],
        transitionMilliseconds: 100
    )

    var active: Bool { !tones.isEmpty }

    func validated(
        configuration:
            ActiveQuietZoneConfiguration =
                ActiveQuietZoneConfiguration()
    ) throws -> ActiveQuietZoneRuntimeTarget {
        let configuration = try configuration.validated()
        guard tones.count <= configuration.maximumToneCount,
              transitionMilliseconds.isFinite,
              transitionMilliseconds >= 20,
              transitionMilliseconds <= 5_000 else {
            throw ActiveQuietZoneError.invalidConfiguration
        }

        var seen: [Double] = []
        for tone in tones {
            guard tone.frequencyHz.isFinite,
                  tone.frequencyHz >= configuration.minimumFrequencyHz,
                  tone.frequencyHz <= configuration.maximumFrequencyHz,
                  tone.leftOutput.real.isFinite,
                  tone.leftOutput.imaginary.isFinite,
                  tone.rightOutput.real.isFinite,
                  tone.rightOutput.imaginary.isFinite,
                  !seen.contains(where: {
                      abs($0 - tone.frequencyHz) < 0.001
                  }) else {
                throw ActiveQuietZoneError.invalidConfiguration
            }
            seen.append(tone.frequencyHz)
        }
        // The per-tone and aggregate peak limits are checked in the core.
        let left = tones.map(\.leftOutput.core)
        let right = tones.map(\.rightOutput.core)
        guard n60_aqz_tones_within_limits(
            left,
            right,
            UInt32(tones.count),
            configuration.maximumPerSourceTonePeakDBFS,
            configuration.maximumAggregateSourcePeakDBFS
        ) != 0 else {
            throw ActiveQuietZoneError.invalidConfiguration
        }
        return self
    }

    var maximumSourceMagnitude: Double {
        n60_aqz_maximum_source_magnitude(
            tones.map(\.leftOutput.core),
            tones.map(\.rightOutput.core),
            UInt32(tones.count)
        )
    }

    /// True when every tone is within `fraction` of the same tone in `other`. E4 S19 allows a
    /// retarget of up to 2 % while armed (a phase-continuous glide in the kernel).
    func frequencies(
        withinFraction fraction: Double,
        of other: ActiveQuietZoneRuntimeTarget
    ) -> Bool {
        guard tones.count == other.tones.count else { return false }
        return zip(tones, other.tones).allSatisfy {
            abs($0.frequencyHz - $1.frequencyHz) <= fraction * $1.frequencyHz + 0.001
        }
    }

    func sameFrequencies(
        as other: ActiveQuietZoneRuntimeTarget
    ) -> Bool {
        guard tones.count == other.tones.count else {
            return false
        }
        return zip(tones, other.tones).allSatisfy {
            abs($0.frequencyHz - $1.frequencyHz) < 0.001
        }
    }
}

struct ActiveQuietZoneCandidateTone:
    Equatable, Sendable, Identifiable
{
    let frequencyHz: Double
    let levelDBFS: Double
    let prominenceDB: Double

    var id: Double { frequencyHz }
}

struct ActiveQuietZoneStereoSolution: Equatable, Sendable {
    let frequencyHz: Double
    let disturbance: ActiveQuietZoneComplex
    let leftSecondaryPath: ActiveQuietZoneComplex
    let rightSecondaryPath: ActiveQuietZoneComplex
    let leftOutput: ActiveQuietZoneComplex
    let rightOutput: ActiveQuietZoneComplex
    let safetyScale: Double
    let predictedResidual: ActiveQuietZoneComplex
    let predictedReductionDB: Double
    let availableInjectionPeak: Double
}

struct ActiveQuietZoneVerification:
    Equatable, Sendable
{
    enum Decision: String, Equatable, Sendable {
        case accept
        case continueProbe
        case faultRegression
        case invalid
    }

    let decision: Decision
    let beforeLevelDBFS: Double
    let afterLevelDBFS: Double
    let measuredReductionDB: Double
}

enum ActiveQuietZoneError:
    Error, Equatable, LocalizedError
{
    case invalidConfiguration
    case invalidSampleRate(Double)
    case invalidFrequency(Double)
    case invalidImpulseResponse
    case invalidDisturbance
    case unusableSecondaryPath
    case insufficientOutputHeadroom
    case runtimeUnsupported
    case frequencyChangeRequiresDisarm
    case nonFiniteSolution
    /// The target was built under an arm that has since been revoked (teardown or disarm).
    case armRevoked

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration:
            return "Active Quiet Zone settings are invalid."
        case .invalidSampleRate(let value):
            return "Active Quiet Zone sample rate \(value) Hz is invalid."
        case .invalidFrequency(let value):
            return "Active Quiet Zone frequency \(value) Hz is outside the supported low-frequency range."
        case .invalidImpulseResponse:
            return "Active Quiet Zone requires finite measured speaker-to-monitor impulse responses."
        case .invalidDisturbance:
            return "Active Quiet Zone disturbance estimate is invalid."
        case .unusableSecondaryPath:
            return "The measured speaker-to-monitor path cannot support a stable cancellation solution at this frequency."
        case .insufficientOutputHeadroom:
            return "The active Content Preset does not reserve enough output headroom for bounded anti-noise injection."
        case .runtimeUnsupported:
            return "Quiet Zone supports two speakers and one subwoofer output, or the direct stereo speaker transport."
        case .frequencyChangeRequiresDisarm:
            return "Active Quiet Zone must fade the current tone to silence before changing cancellation frequency."
        case .nonFiniteSolution:
            return "Active Quiet Zone produced a non-finite cancellation candidate."
        case .armRevoked:
            return "Active Quiet Zone output was refused: the arm switch was released or the audio path was rebuilt since this target was built."
        }
    }
}

struct ActiveQuietZonePlanner: Sendable {
    /// Recover the realtime oscillator phase basis from an anti-noise reference
    /// measured in the microphone analysis window. Positive ramp gain cancels
    /// out because only the unit phase ratio is retained.
    func oscillatorPhaseBasis(
        observedSourcePhasor: ActiveQuietZoneComplex,
        scheduledCoefficient: ActiveQuietZoneComplex
    ) throws -> ActiveQuietZoneComplex {
        var phase = n60_anc_complex()
        guard n60_aqz_phase_basis(
            observedSourcePhasor.core,
            scheduledCoefficient.core,
            &phase
        ) == N60_ANC_DESIGN_OK else {
            throw ActiveQuietZoneError.invalidDisturbance
        }
        return ActiveQuietZoneComplex(phase)
    }

    func runtimeCoefficient(
        sourcePhasorInMicrophoneBasis:
            ActiveQuietZoneComplex,
        oscillatorPhaseBasis:
            ActiveQuietZoneComplex
    ) throws -> ActiveQuietZoneComplex {
        var result = n60_anc_complex()
        switch n60_aqz_runtime_coefficient(
            sourcePhasorInMicrophoneBasis.core,
            oscillatorPhaseBasis.core,
            &result
        ) {
        case N60_ANC_DESIGN_OK:
            return ActiveQuietZoneComplex(result)
        case N60_AQZ_ERR_NONFINITE:
            throw ActiveQuietZoneError.nonFiniteSolution
        default:
            throw ActiveQuietZoneError.invalidDisturbance
        }
    }

    func eligibleTones(
        snapshot: AmbientAnalysisSnapshot,
        allowMicrophoneOnly: Bool,
        configuration rawConfiguration:
            ActiveQuietZoneConfiguration
    ) throws -> [ActiveQuietZoneCandidateTone] {
        let configuration = try rawConfiguration.validated()

        switch snapshot.separationMode {
        case .modeledPlaybackSubtraction:
            guard snapshot.separationConfidence
                    >= configuration
                        .minimumSeparationConfidence else {
                return []
            }
        case .microphoneOnly:
            guard allowMicrophoneOnly else { return [] }
        case .playbackModelUnavailable:
            return []
        }

        guard snapshot.stationarityScore
                >= configuration.minimumStationarity,
              snapshot.character != .nonstationary else {
            return []
        }

        return snapshot.tonalComponents
            .filter {
                $0.frequencyHz
                    >= configuration.minimumFrequencyHz
                    && $0.frequencyHz
                        <= configuration.maximumFrequencyHz
                    && $0.prominenceDB
                        >= configuration
                            .minimumTonalProminenceDB
                    && $0.levelDBFS.isFinite
            }
            .prefix(configuration.maximumToneCount)
            .map {
                ActiveQuietZoneCandidateTone(
                    frequencyHz: $0.frequencyHz,
                    levelDBFS: $0.levelDBFS,
                    prominenceDB: $0.prominenceDB
                )
            }
    }

    /// Complex transfer H(e^jw) from a measured FIR secondary path.
    func secondaryPath(
        impulseResponse: [Float],
        frequencyHz: Double,
        sampleRate: Double
    ) throws -> ActiveQuietZoneComplex {
        guard sampleRate.isFinite, sampleRate > 0 else {
            throw ActiveQuietZoneError.invalidSampleRate(
                sampleRate
            )
        }
        guard frequencyHz.isFinite,
              frequencyHz
                >= ActiveQuietZoneConfiguration
                    .hardMinimumFrequencyHz,
              frequencyHz
                <= ActiveQuietZoneConfiguration
                    .hardMaximumFrequencyHz,
              frequencyHz < sampleRate * 0.5 else {
            throw ActiveQuietZoneError.invalidFrequency(
                frequencyHz
            )
        }
        guard !impulseResponse.isEmpty,
              impulseResponse.count <= 32_768,
              impulseResponse.allSatisfy({
                  $0.isFinite
              }) else {
            throw ActiveQuietZoneError.invalidImpulseResponse
        }

        var result = n60_anc_complex()
        guard n60_aqz_fir_bin(
            impulseResponse,
            UInt32(impulseResponse.count),
            frequencyHz,
            sampleRate,
            &result
        ) == N60_ANC_DESIGN_OK else {
            throw ActiveQuietZoneError.invalidImpulseResponse
        }
        return ActiveQuietZoneComplex(result)
    }

    /// Exact-frequency peak phasor using a Hann-weighted complex projection.
    ///
    /// A real sinusoid A*cos(w*n+phi) returns approximately
    /// A*exp(j*phi). This is control-plane only.
    func tonePhasor(
        samples: [Float],
        frequencyHz: Double,
        sampleRate: Double
    ) throws -> ActiveQuietZoneComplex {
        guard sampleRate.isFinite, sampleRate > 0 else {
            throw ActiveQuietZoneError.invalidSampleRate(
                sampleRate
            )
        }
        guard frequencyHz.isFinite,
              frequencyHz > 0,
              frequencyHz < sampleRate * 0.5 else {
            throw ActiveQuietZoneError.invalidFrequency(
                frequencyHz
            )
        }
        guard samples.count >= 256,
              samples.allSatisfy({ $0.isFinite }) else {
            throw ActiveQuietZoneError.invalidDisturbance
        }

        var result = n60_anc_complex()
        guard n60_aqz_tone_phasor(
            samples,
            UInt32(samples.count),
            frequencyHz,
            sampleRate,
            &result
        ) == N60_ANC_DESIGN_OK else {
            throw ActiveQuietZoneError.invalidDisturbance
        }
        return ActiveQuietZoneComplex(result)
    }

    /// Single-error-point, two-source regularized least-energy inverse.
    ///
    /// Minimize |d + H_L*w_L + H_R*w_R|^2 + lambda*||w||^2.
    func solveStereo(
        frequencyHz: Double,
        disturbance: ActiveQuietZoneComplex,
        leftSecondaryPath: ActiveQuietZoneComplex,
        rightSecondaryPath: ActiveQuietZoneComplex,
        availableInjectionPeak: Double,
        configuration rawConfiguration:
            ActiveQuietZoneConfiguration,
        bassConditioning: BassPlantConditioningMode = .free
    ) throws -> ActiveQuietZoneStereoSolution {
        let configuration = try rawConfiguration.validated()
        guard frequencyHz
                >= configuration.minimumFrequencyHz,
              frequencyHz
                <= configuration.maximumFrequencyHz else {
            throw ActiveQuietZoneError.invalidFrequency(
                frequencyHz
            )
        }
        var bassMode = N60_ANC_BASS_FREE
        var lambdaScale = 1.0
        switch bassConditioning {
        case .free:
            break
        case .tikhonov(let scale):
            bassMode = N60_ANC_BASS_TIKHONOV
            lambdaScale = scale
        case .commonMode:
            bassMode = N60_ANC_BASS_COMMON
        }
        var input = n60_aqz_stereo_input(
            disturbance: disturbance.core,
            leftPath: leftSecondaryPath.core,
            rightPath: rightSecondaryPath.core,
            availableInjectionPeak: availableInjectionPeak,
            perTonePeakDBFS: configuration.maximumPerSourceTonePeakDBFS,
            aggregatePeakDBFS: configuration.maximumAggregateSourcePeakDBFS,
            regularization: configuration.regularization,
            targetReductionDB: configuration.targetReductionDB,
            bassMode: bassMode,
            lambdaScale: lambdaScale
        )
        var result = n60_aqz_stereo_result()
        switch n60_aqz_solve_stereo(&input, &result) {
        case N60_ANC_DESIGN_OK:
            break
        case N60_AQZ_ERR_DISTURBANCE:
            throw ActiveQuietZoneError.invalidDisturbance
        case N60_AQZ_ERR_HEADROOM:
            throw ActiveQuietZoneError.insufficientOutputHeadroom
        case N60_AQZ_ERR_PATH:
            throw ActiveQuietZoneError.unusableSecondaryPath
        default:
            throw ActiveQuietZoneError.nonFiniteSolution
        }

        return ActiveQuietZoneStereoSolution(
            frequencyHz: frequencyHz,
            disturbance: disturbance,
            leftSecondaryPath: leftSecondaryPath,
            rightSecondaryPath: rightSecondaryPath,
            leftOutput: ActiveQuietZoneComplex(result.left),
            rightOutput: ActiveQuietZoneComplex(result.right),
            safetyScale: result.safetyScale,
            predictedResidual: ActiveQuietZoneComplex(result.predictedResidual),
            predictedReductionDB: result.predictedReductionDB,
            availableInjectionPeak: result.availableInjectionPeak
        )
    }

    func availableInjectionPeak(
        headroomAttenuationDB: Double,
        ambientLevelRecoveryDB: Double,
        configuration rawConfiguration:
            ActiveQuietZoneConfiguration
    ) throws -> Double {
        let configuration = try rawConfiguration.validated()
        guard headroomAttenuationDB.isFinite,
              headroomAttenuationDB <= 0,
              ambientLevelRecoveryDB.isFinite,
              ambientLevelRecoveryDB >= 0 else {
            throw ActiveQuietZoneError.invalidConfiguration
        }

        return n60_aqz_available_injection_peak(
            headroomAttenuationDB,
            ambientLevelRecoveryDB,
            configuration.maximumAggregateSourcePeakDBFS
        )
    }

    func verify(
        beforeLevelDBFS: Double,
        afterLevelDBFS: Double,
        configuration rawConfiguration:
            ActiveQuietZoneConfiguration
    ) throws -> ActiveQuietZoneVerification {
        let configuration = try rawConfiguration.validated()
        guard beforeLevelDBFS.isFinite,
              afterLevelDBFS.isFinite else {
            return ActiveQuietZoneVerification(
                decision: .invalid,
                beforeLevelDBFS: beforeLevelDBFS,
                afterLevelDBFS: afterLevelDBFS,
                measuredReductionDB: -.infinity
            )
        }

        let reduction =
            beforeLevelDBFS - afterLevelDBFS
        let decision: ActiveQuietZoneVerification.Decision
        if reduction
            >= configuration.minimumProbeImprovementDB {
            decision = .accept
        } else if reduction
                    <= -configuration
                        .maximumAllowedRegressionDB {
            decision = .faultRegression
        } else {
            decision = .continueProbe
        }

        return ActiveQuietZoneVerification(
            decision: decision,
            beforeLevelDBFS: beforeLevelDBFS,
            afterLevelDBFS: afterLevelDBFS,
            measuredReductionDB: reduction
        )
    }
}
