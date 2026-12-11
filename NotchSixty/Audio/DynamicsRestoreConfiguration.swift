import Foundation

/// E38 S14 (I7, behind `e38.dynamics-restore`): the "Transients & Contrast" module. It enlarges the short level rises at
/// note onsets (Attacks, Punch above 0, Soften below 0) and the slower contrast against the running level (Contrast),
/// the two controls the owner chose on 8 Dec 2026. Everything else lives behind the page's Advanced toggle and is shared
/// by both. Off by default; no built-in preset turns it on. Stored on `DynamicsConfiguration` as an optional that is nil
/// while it equals the defaults, so old profiles and backups decode with the module off and encode unchanged.
///
/// E38 S19 (I7b): with `e38.restore-separation` on as well, the same card drives the HPR engine (`N60_STAGE_DYN_RESTORE_HPR`). That engine
/// reads Attacks, Contrast, Range, the Contrast reference, link, the band amounts and the corners; the gain engine's Punch attack and release,
/// Contrast window and detector high-pass stay stored (so a profile round-trips) but the page hides them while HPR plays (Q34).
struct DynamicsRestoreConfiguration: Equatable, Codable, Sendable {
    static let attacksRange = -100.0...100.0
    static let contrastRange = 0.0...100.0
    static let rangeRange = 3.0...12.0
    static let punchAttackRange = 5.0...50.0
    static let punchReleaseRange = 20.0...200.0
    static let contrastWindowRange = 0.5...5.0
    /// E38 S19 (Q29): the HPR engine's Contrast reference, the gated integrated loudness of the harmonic part over this many seconds.
    static let contrastReferenceRange = 5.0...30.0
    static let detectorHighPassRange = 0.0...300.0
    static let linkRange = 0.0...100.0
    static let bandAmountRange = 0.0...150.0
    static let cornerRange = 40.0...7_000.0
    /// The corners stay at least half an octave apart (the core refuses less).
    static let minCornerRatio = 2.0.squareRoot()

    var enabled = false
    /// -100 % (Soften) ... +100 % (Punch). 0 leaves the onsets alone.
    var attacksPercent = 25.0
    var contrastPercent = 25.0
    var rangeDB = 6.0
    var punchAttackMs = 25.0
    var punchReleaseMs = 60.0
    var contrastWindowS = 1.5
    /// 0 is off, otherwise 20...300 Hz.
    var detectorHighPassHz = 100.0
    var linkPercent = 100.0
    /// E38 S19 (Q29): seconds, 5...30; absent in an older profile decodes as 10.
    var contrastReferenceSeconds = 10.0
    var lowBandPercent = 100.0
    var midBandPercent = 100.0
    var highBandPercent = 100.0
    var lowCornerHz = 120.0
    var highCornerHz = 3_500.0

    init(enabled: Bool = false) { self.enabled = enabled }

    private enum CodingKeys: String, CodingKey {
        case enabled, attacksPercent, contrastPercent, rangeDB, punchAttackMs, punchReleaseMs, contrastWindowS, detectorHighPassHz
        case linkPercent, contrastReferenceSeconds, lowBandPercent, midBandPercent, highBandPercent, lowCornerHz, highCornerHz
    }

    /// Every key is optional on decode, so a profile written before S19 (no `contrastReferenceSeconds`) reads with the default.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func value<T: Decodable>(_ key: CodingKeys, _ fallback: T) throws -> T { try c.decodeIfPresent(T.self, forKey: key) ?? fallback }
        enabled = try value(.enabled, false)
        attacksPercent = try value(.attacksPercent, 25.0)
        contrastPercent = try value(.contrastPercent, 25.0)
        rangeDB = try value(.rangeDB, 6.0)
        punchAttackMs = try value(.punchAttackMs, 25.0)
        punchReleaseMs = try value(.punchReleaseMs, 60.0)
        contrastWindowS = try value(.contrastWindowS, 1.5)
        detectorHighPassHz = try value(.detectorHighPassHz, 100.0)
        linkPercent = try value(.linkPercent, 100.0)
        contrastReferenceSeconds = try value(.contrastReferenceSeconds, 10.0)
        lowBandPercent = try value(.lowBandPercent, 100.0)
        midBandPercent = try value(.midBandPercent, 100.0)
        highBandPercent = try value(.highBandPercent, 100.0)
        lowCornerHz = try value(.lowCornerHz, 120.0)
        highCornerHz = try value(.highCornerHz, 3_500.0)
    }

    func validate(sampleRate: Double = 48_000) throws {
        let pairs: [(Double, ClosedRange<Double>)] = [
            (attacksPercent, Self.attacksRange), (contrastPercent, Self.contrastRange), (rangeDB, Self.rangeRange),
            (punchAttackMs, Self.punchAttackRange), (punchReleaseMs, Self.punchReleaseRange),
            (contrastWindowS, Self.contrastWindowRange), (linkPercent, Self.linkRange),
            (contrastReferenceSeconds, Self.contrastReferenceRange),
            (lowBandPercent, Self.bandAmountRange), (midBandPercent, Self.bandAmountRange), (highBandPercent, Self.bandAmountRange),
            (lowCornerHz, Self.cornerRange), (highCornerHz, Self.cornerRange),
        ]
        for (value, range) in pairs where !(value.isFinite && range.contains(value)) {
            throw DynamicsConfigurationError.invalidRestore
        }
        guard detectorHighPassHz.isFinite,
              detectorHighPassHz == 0 || (20.0...300.0).contains(detectorHighPassHz),
              detectorHighPassHz < sampleRate * 0.45,
              lowCornerHz < sampleRate * 0.45, highCornerHz < sampleRate * 0.45,
              highCornerHz >= lowCornerHz * Self.minCornerRatio * (1 - 1e-6) else {
            throw DynamicsConfigurationError.invalidRestore
        }
    }

    /// The core's 14-value block (`n60_restore_build_params`). `excludedLane` is the output lane left out of the detector
    /// (an LFE lane; it takes the group's gain), or nil. nil result when the core refuses the values.
    func coreParams(sampleRate: Double, excludedLane: Int? = nil) -> [Float]? {
        var settings = n60_restore_settings()
        n60_restore_default_settings(&settings)
        settings.attacks = Float(attacksPercent / 100)
        settings.contrast = Float(contrastPercent / 100)
        settings.rangeDb = Float(rangeDB)
        settings.punchAttackMs = Float(punchAttackMs)
        settings.punchReleaseMs = Float(punchReleaseMs)
        settings.contrastWindowS = Float(contrastWindowS)
        settings.detectorHighPassHz = Float(detectorHighPassHz)
        settings.linkPercent = Float(linkPercent)
        settings.bandAmountPercent = (Float(lowBandPercent), Float(midBandPercent), Float(highBandPercent))
        settings.cornerHz = (Float(lowCornerHz), Float(highCornerHz))
        settings.excludedLanePlusOne = excludedLane.map { UInt32($0 + 1) } ?? 0
        var out = [Float](repeating: 0, count: Int(N60_RESTORE_PARAM_COUNT))
        guard n60_restore_build_params(&settings, sampleRate, &out, N60_RESTORE_PARAM_COUNT, nil) == N60_STATUS_OK else { return nil }
        return out
    }

    /// The HPR engine's 11-value block (`n60_restore_hpr_build_params`). `excludedLane` is the output lane (an LFE) that is not separated
    /// and takes the mains' Contrast gain (Q35), or nil. nil result when the core refuses the values.
    func coreParamsHPR(sampleRate: Double, excludedLane: Int? = nil) -> [Float]? {
        var settings = n60_restore_hpr_settings()
        n60_restore_hpr_default_settings(&settings)
        settings.attacks = Float(attacksPercent / 100)
        settings.contrast = Float(contrastPercent / 100)
        settings.rangeDb = Float(rangeDB)
        settings.referenceWindowS = Float(contrastReferenceSeconds)
        settings.linkPercent = Float(linkPercent)
        settings.bandAmountPercent = (Float(lowBandPercent), Float(midBandPercent), Float(highBandPercent))
        settings.cornerHz = (Float(lowCornerHz), Float(highCornerHz))
        settings.excludedLanePlusOne = excludedLane.map { UInt32($0 + 1) } ?? 0
        var out = [Float](repeating: 0, count: Int(N60_RESTORE_HPR_PARAM_COUNT))
        guard n60_restore_hpr_build_params(&settings, sampleRate, &out, N60_RESTORE_HPR_PARAM_COUNT, nil) == N60_STATUS_OK else { return nil }
        return out
    }

    /// Whether `e38.dynamics-restore` is on for this process (Swift only).
    static var flagIsOn: Bool { FeatureFlags.isEnabledProcessWide(.dynamicsRestore) }

    /// E38 S19: whether `e38.restore-separation` is on for this process (Swift only).
    static var separationFlagIsOn: Bool { FeatureFlags.isEnabledProcessWide(.restoreSeparation) }

    /// Whether the stage is wanted in the graph: the flag is on (Swift only; the engine never reads it) and the module is on.
    static func isWanted(_ configuration: DynamicsConfiguration, flagOn: Bool = DynamicsRestoreConfiguration.flagIsOn) -> Bool {
        flagOn && configuration.dynamicsRestore.enabled
    }

    /// Which engine plays: the separation engine needs both flags (`e38.restore-separation` only selects the engine of a module that
    /// `e38.dynamics-restore` already shows).
    static func usesSeparation(flagOn: Bool = DynamicsRestoreConfiguration.flagIsOn,
                               separationOn: Bool = DynamicsRestoreConfiguration.separationFlagIsOn) -> Bool {
        flagOn && separationOn
    }

    /// The stage's parameters for a graph at `sampleRate`, nil when the stage is not wanted (flag off or module off), the separation
    /// engine cannot play in `context` (`unavailableReason`) or the values are refused. `excludedLane` as in `coreParams`.
    static func stageParameters(
        _ configuration: DynamicsConfiguration, sampleRate: Double, excludedLane: Int? = nil,
        flagOn: Bool = DynamicsRestoreConfiguration.flagIsOn,
        separationOn: Bool = DynamicsRestoreConfiguration.separationFlagIsOn,
        context: RestoreEngineContext = RestoreEngineContext()
    ) -> [Float]? {
        guard isWanted(configuration, flagOn: flagOn) else { return nil }
        guard usesSeparation(flagOn: flagOn, separationOn: separationOn) else {
            return configuration.dynamicsRestore.coreParams(sampleRate: sampleRate, excludedLane: excludedLane)
        }
        guard unavailableReason(context: context, sampleRate: sampleRate) == nil else { return nil }
        return configuration.dynamicsRestore.coreParamsHPR(sampleRate: sampleRate, excludedLane: excludedLane)
    }

    /// Why the separation engine does not play (music only, Q31 and Q32), or nil when it may.
    static func unavailableReason(context: RestoreEngineContext, sampleRate: Double) -> RestoreUnavailableReason? {
        if context.videoMode { return .videoMode }
        if context.lowLatency { return .lowLatency }
        if n60_restore_hpr_lanes_fit(UInt32(clamping: max(context.laneCount, 1)), sampleRate) == 0 { return .laneCap }
        return nil
    }

    /// The latency the separation engine adds at `sampleRate` (frames), what the crossover's Music-only budget gives up (Q31).
    static func separationLatencyFrames(sampleRate: Double) -> Int { Int(n60_restore_hpr_latency_frames(sampleRate)) }

    /// The frames the crossover phase budget gives up to the restore stage: its latency while the separation engine is wanted and plays
    /// in `context`, else 0.
    static func budgetFrames(
        _ configuration: DynamicsConfiguration, sampleRate: Double, context: RestoreEngineContext,
        flagOn: Bool = DynamicsRestoreConfiguration.flagIsOn,
        separationOn: Bool = DynamicsRestoreConfiguration.separationFlagIsOn
    ) -> Int {
        guard isWanted(configuration, flagOn: flagOn), usesSeparation(flagOn: flagOn, separationOn: separationOn),
              unavailableReason(context: context, sampleRate: sampleRate) == nil else { return 0 }
        return separationLatencyFrames(sampleRate: sampleRate)
    }

    /// The lowest frequency the low band's Attacks amount resolves at `sampleRate` (G66): not below a stage-B bin and a third.
    func effectiveLowCornerHz(sampleRate: Double) -> Double {
        n60_restore_hpr_effective_low_corner_hz(sampleRate, lowCornerHz)
    }

    /// The other Dynamics modules whose action reduces what Transients & Contrast adds (the page notice).
    static func conflictingModules(in configuration: DynamicsConfiguration) -> [String] {
        var names: [String] = []
        if configuration.compressor.enabled { names.append("Compressor") }
        if configuration.multibandCompressor.enabled { names.append("Multiband Compressor") }
        if configuration.dialogueRelativeLeveler.enabled { names.append("Dialogue Leveler") }
        if configuration.gainRider.enabled { names.append("Dynamic Gain Rider") }
        return names
    }
}

extension DynamicsConfiguration {
    /// The Transients & Contrast settings (the defaults, off, when none are stored).
    var dynamicsRestore: DynamicsRestoreConfiguration {
        get { dynamicsRestoreStored ?? DynamicsRestoreConfiguration() }
        set { dynamicsRestoreStored = newValue == DynamicsRestoreConfiguration() ? nil : newValue }
    }
}

/// E38 S19: what decides whether the separation engine may play, read by the caller from the live session (Video mode and the
/// low-latency output profile make it music only, Q31; lanes x rate is capped, Q32).
struct RestoreEngineContext: Equatable, Sendable {
    var videoMode = false
    var lowLatency = false
    var laneCount = 2
}

/// E38 S19: why the Transients & Contrast card is not playing the separation engine (the card says it).
enum RestoreUnavailableReason: Equatable, Sendable {
    case videoMode
    case lowLatency
    case laneCap

    var message: String {
        switch self {
        case .videoMode: return "Video mode is on. Transients & Contrast adds about 120 ms of delay, so it is off until Video mode is off."
        case .lowLatency: return "The low-latency output profile is on. Transients & Contrast adds about 120 ms of delay, so it is off until that profile is off."
        case .laneCap: return "Too many output channels at this sample rate for Transients & Contrast. It is available up to 8 channels at 384 kHz (64 at 48 kHz)."
        }
    }
}

/// E38 S19: which graph stage kind a parameter block belongs to (the two engines differ in length).
enum UnifiedGraphRestoreEngine {
    static func kind(paramCount: Int) -> n60_stage_kind? {
        if paramCount == Int(N60_RESTORE_PARAM_COUNT) { return N60_STAGE_DYN_RESTORE }
        if paramCount == Int(N60_RESTORE_HPR_PARAM_COUNT) { return N60_STAGE_DYN_RESTORE_HPR }
        return nil
    }

    /// The index of the "excluded lane + 1" parameter (the LFE; Q35 for the separation engine).
    static func excludedLaneIndex(kind: n60_stage_kind) -> Int { kind == N60_STAGE_DYN_RESTORE_HPR ? 10 : 13 }
}

/// E38 S14: the stage's readback for the page meter.
struct UnifiedGraphRestoreReading: Equatable, Sendable {
    /// Per band (low, mid, high): the gain change now (dB; negative while Soften turns onsets down) and the largest lift since the previous read.
    var liftNowDB: [Float]
    var liftMaxDB: [Float]
    var ceilingNowDB: Float
    var averageLiftDB: Float
    var latencyFrames: UInt32
    /// E38 S19 (graph ABI v64): 1 for the separation engine, 0 for the gain engine.
    var engineKind: UInt32 = 0
    /// The separation engine's Contrast gain now (dB) and the harmonic, percussive and residual shares over 3 s (dB of their sum).
    var contrastGainDB: Float = 0
    var shareDB: [Float] = [0, 0, 0]
}
