import Foundation

/// E38 S14 (I7, behind `e38.dynamics-restore`): the "Transients & Contrast" module. It enlarges the short level rises at
/// note onsets (Attacks, Punch above 0, Soften below 0) and the slower contrast against the running level (Contrast),
/// the two controls the owner chose on 8 Dec 2026. Everything else lives behind the page's Advanced toggle and is shared
/// by both. Off by default; no built-in preset turns it on. Stored on `DynamicsConfiguration` as an optional that is nil
/// while it equals the defaults, so old profiles and backups decode with the module off and encode unchanged.
struct DynamicsRestoreConfiguration: Equatable, Codable, Sendable {
    static let attacksRange = -100.0...100.0
    static let contrastRange = 0.0...100.0
    static let rangeRange = 3.0...12.0
    static let punchAttackRange = 5.0...50.0
    static let punchReleaseRange = 20.0...200.0
    static let contrastWindowRange = 0.5...5.0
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
    var lowBandPercent = 100.0
    var midBandPercent = 100.0
    var highBandPercent = 100.0
    var lowCornerHz = 120.0
    var highCornerHz = 3_500.0

    func validate(sampleRate: Double = 48_000) throws {
        let pairs: [(Double, ClosedRange<Double>)] = [
            (attacksPercent, Self.attacksRange), (contrastPercent, Self.contrastRange), (rangeDB, Self.rangeRange),
            (punchAttackMs, Self.punchAttackRange), (punchReleaseMs, Self.punchReleaseRange),
            (contrastWindowS, Self.contrastWindowRange), (linkPercent, Self.linkRange),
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

    /// Whether `e38.dynamics-restore` is on for this process (Swift only).
    static var flagIsOn: Bool { FeatureFlags.isEnabledProcessWide(.dynamicsRestore) }

    /// Whether the stage is wanted in the graph: the flag is on (Swift only; the engine never reads it) and the module is on.
    static func isWanted(_ configuration: DynamicsConfiguration, flagOn: Bool = DynamicsRestoreConfiguration.flagIsOn) -> Bool {
        flagOn && configuration.dynamicsRestore.enabled
    }

    /// The stage's parameters for a graph at `sampleRate`, nil when the stage is not wanted (flag off or module off) or the values
    /// are refused. `excludedLane` as in `coreParams`.
    static func stageParameters(
        _ configuration: DynamicsConfiguration, sampleRate: Double, excludedLane: Int? = nil,
        flagOn: Bool = DynamicsRestoreConfiguration.flagIsOn
    ) -> [Float]? {
        guard isWanted(configuration, flagOn: flagOn) else { return nil }
        return configuration.dynamicsRestore.coreParams(sampleRate: sampleRate, excludedLane: excludedLane)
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

/// E38 S14: the stage's readback for the page meter.
struct UnifiedGraphRestoreReading: Equatable, Sendable {
    /// Per band (low, mid, high): the gain change now (dB; negative while Soften turns onsets down) and the largest lift since the previous read.
    var liftNowDB: [Float]
    var liftMaxDB: [Float]
    var ceilingNowDB: Float
    var averageLiftDB: Float
    var latencyFrames: UInt32
}
