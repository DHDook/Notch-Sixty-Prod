import Foundation

enum DynamicsConfigurationError: Error, LocalizedError, Equatable {
    case invalidStereoWidener
    case invalidDCOffsetFilter
    case invalidInfrasonicFilter
    case invalidMainsNotch
    case invalidMainsHumDetector
    case invalidSpectralDenoiser
    case invalidLoudnessMatch
    case invalidLoudnessContour
    case invalidDeHarsh
    case invalidDialogueLeveler
    case invalidDynamicEQ
    case invalidDeEsser
    case invalidMultibandCompressor
    case invalidCompressor
    case invalidExpander
    case invalidRestore
    case invalidPauseGate
    case invalidSoftClipper
    case invalidLimiter
    case invalidGainRider
    case invalidAutomaticHeadroom
    case invalidOversampling

    var errorDescription: String? {
        switch self {
        case .invalidStereoWidener:
            return "Stereo Widener parameters are outside the supported production range."
        case .invalidDCOffsetFilter:
            return "DC Offset Filter configuration is invalid."
        case .invalidInfrasonicFilter:
            return "Infrasonic Filter parameters are outside the supported production range."
        case .invalidMainsNotch:
            return "Mains Hum Notch parameters are outside the supported production range."
        case .invalidMainsHumDetector:
            return "Mains Hum detector parameters are outside the supported production range."
        case .invalidSpectralDenoiser:
            return "Spectral Denoiser parameters are outside the supported production range."
        case .invalidLoudnessMatch:
            return "LUFS Loudness Match parameters are outside the supported production range."
        case .invalidLoudnessContour:
            return "Per-Band Loudness parameters are outside the supported production range."
        case .invalidDeHarsh:
            return "De-Harsh parameters are outside the supported production range."
        case .invalidDialogueLeveler:
            return "Dialogue Relative Leveler parameters are outside the supported production range."
        case .invalidDynamicEQ:
            return "Dynamic EQ parameters are outside the supported production range."
        case .invalidDeEsser:
            return "De-Esser parameters are outside the supported production range."
        case .invalidMultibandCompressor:
            return "Multiband Compressor parameters are outside the supported production range."
        case .invalidCompressor:
            return "Compressor parameters are outside the supported production range."
        case .invalidExpander:
            return "Expander parameters are outside the supported production range."
        case .invalidRestore:
            return "Transients & Contrast parameters are outside the supported production range."
        case .invalidPauseGate:
            return "Pause Gate parameters are outside the supported production range."
        case .invalidSoftClipper:
            return "Soft Clipper parameters are outside the supported production range."
        case .invalidLimiter:
            return "Limiter parameters are outside the supported production range."
        case .invalidGainRider:
            return "Dynamic Gain Rider parameters are outside the supported production range."
        case .invalidAutomaticHeadroom:
            return "Automatic Headroom parameters are outside the supported production range."
        case .invalidOversampling:
            return "Oversampling configuration is invalid."
        }
    }
}


enum StereoProcessingMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case stereo
    case wideMono
    case trueMono

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .stereo: return "Stereo"
        case .wideMono: return "Wide Mono"
        case .trueMono: return "True Mono"
        }
    }
    var cType: N60StereoMode {
        switch self {
        case .stereo: return N60StereoModeStereo
        case .wideMono: return N60StereoModeWideMono
        case .trueMono: return N60StereoModeTrueMono
        }
    }
}

struct StereoWidenerConfiguration: Equatable, Codable, Sendable {
    static let lowWidthRange = 0.0...1.0
    static let midWidthRange = 1.0...2.0
    static let highWidthRange = 1.0...2.0
    static let lowMidFrequencyRange = 80.0...500.0
    static let midHighFrequencyRange = 1_500.0...8_000.0

    var enabled = false
    var monoLowBand = true
    var lowWidth = 0.0
    var midWidth = 1.0
    var highWidth = 1.0
    var lowMidFrequencyHz = 200.0
    var midHighFrequencyHz = 4_000.0

    func validate() throws {
        guard lowWidth.isFinite, Self.lowWidthRange.contains(lowWidth),
              midWidth.isFinite, Self.midWidthRange.contains(midWidth),
              highWidth.isFinite, Self.highWidthRange.contains(highWidth),
              lowMidFrequencyHz.isFinite, Self.lowMidFrequencyRange.contains(lowMidFrequencyHz),
              midHighFrequencyHz.isFinite, Self.midHighFrequencyRange.contains(midHighFrequencyHz),
              lowMidFrequencyHz < midHighFrequencyHz else {
            throw DynamicsConfigurationError.invalidStereoWidener
        }
    }
}

struct DCOffsetFilterConfiguration: Equatable, Codable, Sendable {
    var enabled = false
}

enum InfrasonicSlope: String, CaseIterable, Identifiable, Codable, Sendable {
    case db24
    case db48
    case db96

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .db24: return "24 dB/oct"
        case .db48: return "48 dB/oct"
        case .db96: return "96 dB/oct"
        }
    }
    var cType: N60InfrasonicSlope {
        switch self {
        case .db24: return N60InfrasonicSlope24DBPerOctave
        case .db48: return N60InfrasonicSlope48DBPerOctave
        case .db96: return N60InfrasonicSlope96DBPerOctave
        }
    }
}

struct InfrasonicFilterConfiguration: Equatable, Codable, Sendable {
    static let cutoffRange = 10.0...30.0
    var enabled = false
    var cutoffHz = 18.0
    var slope: InfrasonicSlope = .db48

    func validate() throws {
        guard cutoffHz.isFinite, Self.cutoffRange.contains(cutoffHz) else {
            throw DynamicsConfigurationError.invalidInfrasonicFilter
        }
    }
}

enum MainsRegion: Int, CaseIterable, Identifiable, Codable, Sendable {
    case hz50 = 50
    case hz60 = 60

    var id: Int { rawValue }
    var displayName: String { "\(rawValue) Hz" }
    var fundamentalHz: Double { Double(rawValue) }
}

struct MainsNotchConfiguration: Equatable, Codable, Sendable {
    static let harmonicCountRange = 1...16
    static let qRange = 5.0...60.0
    static let depthRange = -40.0...0.0
    static let detectedFrequencyRange = 40.0...70.0
    static let maximumHarmonics = 16

    var enabled = false
    var region: MainsRegion = .hz60
    /// What Detect found: a setting like any other, so it is an undo step and an edit of the preset (E38 S50, G197).
    var detectedFundamentalHz: Double? = nil
    /// Where Continuous Tracking has moved the notch since: not an edit. Detect and a new region end it.
    var trackedFundamentalHz: Double? = nil
    var continuousTracking = false
    var harmonicCount = 8
    var q = 30.0
    var harmonicDepthsDB: [Double] = [
        -24, -18, -15, -12, -10, -8, -6, -6,
        0, 0, 0, 0, 0, 0, 0, 0,
    ]

    var fundamentalHz: Double { trackedFundamentalHz ?? detectedFundamentalHz ?? region.fundamentalHz }

    mutating func selectRegion(_ newRegion: MainsRegion) {
        region = newRegion
        detectedFundamentalHz = nil
        trackedFundamentalHz = nil
    }

    mutating func applyDetected(_ hz: Double) {
        detectedFundamentalHz = hz
        trackedFundamentalHz = nil
    }

    func validate() throws {
        guard Self.harmonicCountRange.contains(harmonicCount),
              q.isFinite, Self.qRange.contains(q),
              [detectedFundamentalHz, trackedFundamentalHz].allSatisfy({ $0.map(Self.detectedFrequencyRange.contains) ?? true }),
              harmonicDepthsDB.count == Self.maximumHarmonics,
              harmonicDepthsDB.allSatisfy({ $0.isFinite && Self.depthRange.contains($0) }) else {
            throw DynamicsConfigurationError.invalidMainsNotch
        }
    }
}

enum SpectralDenoiserPreset: String, CaseIterable, Identifiable, Codable, Sendable {
    case natural
    case standard
    case aggressive
    case dehiss
    case custom

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .natural: return "Natural"
        case .standard: return "Standard"
        case .aggressive: return "Aggressive"
        case .dehiss: return "Dehiss"
        case .custom: return "Custom"
        }
    }

    var cType: N60DenoiserTuning {
        switch self {
        case .natural: return N60DenoiserTuningNatural
        case .aggressive: return N60DenoiserTuningAggressive
        case .dehiss: return N60DenoiserTuningDehiss
        case .custom: return N60DenoiserTuningCustom
        case .standard: return N60DenoiserTuningStandard
        }
    }
}

enum SpectralDenoiserQuality: String, CaseIterable, Identifiable, Codable, Sendable {
    case quality
    case high
    case ultra

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .quality: return "Quality"
        case .high: return "High"
        case .ultra: return "Ultra"
        }
    }
    var cType: N60DenoiserQuality {
        switch self {
        case .quality: return N60DenoiserQualityQuality
        case .high: return N60DenoiserQualityHigh
        case .ultra: return N60DenoiserQualityUltra
        }
    }
}

enum SpectralDenoiserProfileCommand: Equatable, Codable, Sendable {
    case none
    case capture
    case reset

    var cType: N60DenoiserProfileCommand {
        switch self {
        case .capture: return N60DenoiserProfileCommandCapture
        case .reset: return N60DenoiserProfileCommandReset
        case .none: return N60DenoiserProfileCommandNone
        }
    }
}

struct SpectralDenoiserConfiguration: Equatable, Codable, Sendable {
    static let reductionRange = 0.0...1.0
    static let thresholdRange = -96.0 ... -30.0
    static let protectedFrequencyRange = 0.0...20_000.0
    static let minimumGainRange = 0.001...0.5
    static let attackRange = 1.0...100.0
    static let releaseRange = 5.0...500.0

    var enabled = false
    var preset: SpectralDenoiserPreset = .natural
    // Custom means visible user values have been edited. Preserve the last
    // named algorithm tuning so a tiny manual edit does not silently change
    // artifact-management behavior (especially Dehiss).
    var customBasePreset: SpectralDenoiserPreset = .natural
    var reductionAmount = 0.50
    var thresholdDBFS = -72.0
    var quality: SpectralDenoiserQuality = .high
    var protectedRangeEnabled = false
    var protectedLowHz = 0.0
    var protectedHighHz = 150.0
    var profileRevision: UInt32 = 0
    var profileCommand: SpectralDenoiserProfileCommand = .none
    // Legacy-parity expert controls. Named tuning presets continue to own
    // the accepted suppression behavior until this explicit override is enabled.
    var advancedTuningEnabled = false
    var minimumGain = 0.01
    // Legacy semantics: Attack is gain recovery toward unity; Release is
    // gain fall into suppression. The C compatibility setter preserves this.
    var attackMs = 11.0
    var releaseMs = 21.0

    var algorithmPreset: SpectralDenoiserPreset {
        preset == .custom ? customBasePreset : preset
    }

    mutating func applyPreset(_ value: SpectralDenoiserPreset) {
        guard value != .custom else {
            markCustom()
            return
        }
        preset = value
        customBasePreset = value
        quality = .high
        // Preserve named-preset sound exactly. Advanced values remain stored
        // for later custom use, but are ignored until explicitly enabled.
        advancedTuningEnabled = false
        protectedLowHz = 0
        protectedHighHz = 150
        switch value {
        case .natural:
            thresholdDBFS = -72
            reductionAmount = 0.50
            protectedRangeEnabled = false
        case .standard:
            thresholdDBFS = -60
            reductionAmount = 0.50
            protectedRangeEnabled = false
        case .aggressive:
            thresholdDBFS = -48
            reductionAmount = 0.50
            protectedRangeEnabled = false
        case .dehiss:
            thresholdDBFS = -58
            reductionAmount = 0.40
            protectedRangeEnabled = true
        case .custom:
            break
        }
    }

    mutating func markCustom() {
        if preset != .custom {
            customBasePreset = preset
            preset = .custom
        }
    }

    mutating func requestProfileCapture() {
        profileRevision &+= 1
        profileCommand = .capture
    }

    mutating func resetProfile() {
        profileRevision &+= 1
        profileCommand = .reset
    }

    func validate(sampleRate: Double) throws {
        let nyquist = sampleRate * 0.5
        guard sampleRate.isFinite, sampleRate >= 8_000, sampleRate <= 384_000,
              reductionAmount.isFinite, Self.reductionRange.contains(reductionAmount),
              thresholdDBFS.isFinite, Self.thresholdRange.contains(thresholdDBFS),
              protectedLowHz.isFinite, Self.protectedFrequencyRange.contains(protectedLowHz),
              protectedHighHz.isFinite, Self.protectedFrequencyRange.contains(protectedHighHz),
              protectedLowHz <= protectedHighHz,
              protectedHighHz < nyquist,
              minimumGain.isFinite, Self.minimumGainRange.contains(minimumGain),
              attackMs.isFinite, Self.attackRange.contains(attackMs),
              releaseMs.isFinite, Self.releaseRange.contains(releaseMs) else {
            throw DynamicsConfigurationError.invalidSpectralDenoiser
        }
    }
}

struct LoudnessMatchConfiguration: Equatable, Codable, Sendable {
    static let targetRange = -24.0 ... -10.0
    static let maxCorrectionRange = 3.0...20.0
    static let attackRange = 0.3...5.0
    static let releaseRange = 1.0...10.0

    var enabled = false
    var dialogueGateEnabled = false
    var targetLUFS = -16.0
    var maxCorrectionDB = 12.0
    var attackSeconds = 1.0
    var releaseSeconds = 3.0

    func validate() throws {
        guard targetLUFS.isFinite, Self.targetRange.contains(targetLUFS),
              maxCorrectionDB.isFinite, Self.maxCorrectionRange.contains(maxCorrectionDB),
              attackSeconds.isFinite, Self.attackRange.contains(attackSeconds),
              releaseSeconds.isFinite, Self.releaseRange.contains(releaseSeconds) else {
            throw DynamicsConfigurationError.invalidLoudnessMatch
        }
    }
}

enum LoudnessLevelSource: String, CaseIterable, Identifiable, Codable, Sendable {
    case systemVolume
    case integrated
    /// E30 S4: the seat level from the Level step's calibration. Plays as System Volume while the current output has no
    /// valid calibration (`LoudnessContourConfiguration.calibratedSeatLevelDB` is nil).
    case calibrated
    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .systemVolume: "System Volume"
        case .integrated: "Integrated"
        case .calibrated: "Calibrated Level"
        }
    }
    var cType: N60LoudnessLevelSource {
        switch self {
        case .systemVolume: N60LoudnessLevelSourceSystemVolume
        case .integrated: N60LoudnessLevelSourceIntegrated
        case .calibrated: N60LoudnessLevelSourceCalibrated
        }
    }
}

struct LoudnessContourConfiguration: Equatable, Codable, Sendable {
    static let strengthRange = 0.0...1.0
    static let referencePhonsRange = 60.0...95.0
    static let maxBoostRange = 6.0...20.0
    static let maxCutRange = 0.0...6.0

    var enabled = false
    var strength = 1.0
    var referencePhons = 85.0
    var maxBoostDB = 12.0
    var maxCutDB = 6.0
    var levelSource: LoudnessLevelSource = .systemVolume
    /// E30 S4: what an ordinary programme measures at the seat right now, without the software volume the stage adds
    /// itself. Filled by the engine for one render (`AudioIOEngine.resolvingSeatLevel`); never stored.
    var calibratedSeatLevelDB: Double?
    /// E30 S5 (G8): the volume applied after the graph, which System Volume then follows too; nil when there is none or the
    /// device does not report it. Filled like `calibratedSeatLevelDB`; never stored.
    var laterVolumeDB: Double?
    /// E30 S5 (G7): Automatic Headroom reserves the Integrated Loudness boost. Filled like `calibratedSeatLevelDB`.
    var reservesIntegratedBoost = false

    private enum CodingKeys: String, CodingKey {
        case enabled, strength, referencePhons, maxBoostDB, maxCutDB, levelSource
    }

    /// The source the render uses: Calibrated Level without a seat level plays as System Volume.
    var renderedLevelSource: LoudnessLevelSource {
        levelSource == .calibrated && calibratedSeatLevelDB == nil ? .systemVolume : levelSource
    }

    /// E30 S7 (G14): `calibratedSeatLevelDB` with the static gain the graph applies around the stage counted: `gainDB`, less
    /// what Automatic Headroom reserves (`otherReserveDB` for the EQ, at most `maxReserveDB`; both 0 when it is off).
    mutating func countGraphGain(_ gainDB: Double, masterGainLinear: Float, otherReserveDB: Double, maxReserveDB: Double) {
        guard let seat = calibratedSeatLevelDB else { return }
        let level = n60_measure_seat_level_at_stage_db(
            seat, gainDB, Double(masterGainLinear), referencePhons, strength, maxBoostDB, otherReserveDB, maxReserveDB)
        if level.isFinite { calibratedSeatLevelDB = level }
    }

    /// What Automatic Headroom reserves for the contour's boost, which can be positive at full digital level: Calibrated Level
    /// (E30 S4), System Volume once it follows a volume after the graph, and Integrated Loudness (E30 S5).
    func contourHeadroomDB(masterGainLinear: Float) -> Double {
        guard enabled else { return 0 }
        let master = Double(masterGainLinear), headroom: Double
        switch renderedLevelSource {
        case .calibrated:
            guard let calibratedSeatLevelDB else { return 0 }
            headroom = n60_measure_seat_contour_headroom_db(
                calibratedSeatLevelDB, master, referencePhons, strength, maxBoostDB)
        case .systemVolume:
            guard let laterVolumeDB else { return 0 }
            headroom = n60_measure_system_contour_headroom_db(laterVolumeDB, master, strength, maxBoostDB)
        case .integrated:
            guard reservesIntegratedBoost else { return 0 }
            headroom = n60_measure_integrated_contour_headroom_db(master, strength, maxBoostDB)
        }
        return headroom.isFinite ? headroom : 0
    }

    func validate() throws {
        guard strength.isFinite, Self.strengthRange.contains(strength),
              referencePhons.isFinite, Self.referencePhonsRange.contains(referencePhons),
              maxBoostDB.isFinite, Self.maxBoostRange.contains(maxBoostDB),
              maxCutDB.isFinite, Self.maxCutRange.contains(maxCutDB) else {
            throw DynamicsConfigurationError.invalidLoudnessContour
        }
    }
}

struct DeHarshConfiguration: Equatable, Codable, Sendable {
    static let amountRange = -6.0...0.0
    static let frequencyRange = 1_500.0...10_000.0
    var enabled = false
    var amountDB = -1.5
    var frequencyHz = 3_500.0

    func validate(sampleRate: Double) throws {
        guard amountDB.isFinite, Self.amountRange.contains(amountDB),
              frequencyHz.isFinite, Self.frequencyRange.contains(frequencyHz),
              frequencyHz < sampleRate * 0.45 else {
            throw DynamicsConfigurationError.invalidDeHarsh
        }
    }
}

struct DialogueVoiceGateConfiguration: Equatable, Codable, Sendable {
    static let centerRange = 2.0...10.0
    static let bandwidthRange = 2.0...8.0
    static let envelopeWindowRange = 5.0...30.0
    static let measurementWindowRange = 300.0...1_500.0
    static let confidenceRange = 0.0...1.0

    var enabled = false
    var modulationCenterHz = 5.0
    var modulationBandwidthHz = 5.0
    var envelopeWindowMs = 15.0
    var measurementWindowMs = 700.0
    var confidenceFloorIndex = 0.15
    var confidenceCeilingIndex = 0.45
    var minConfidence = 0.2

    func validate() throws {
        guard modulationCenterHz.isFinite, Self.centerRange.contains(modulationCenterHz),
              modulationBandwidthHz.isFinite, Self.bandwidthRange.contains(modulationBandwidthHz),
              envelopeWindowMs.isFinite, Self.envelopeWindowRange.contains(envelopeWindowMs),
              measurementWindowMs.isFinite, Self.measurementWindowRange.contains(measurementWindowMs),
              confidenceFloorIndex.isFinite, Self.confidenceRange.contains(confidenceFloorIndex),
              confidenceCeilingIndex.isFinite, Self.confidenceRange.contains(confidenceCeilingIndex),
              confidenceCeilingIndex > confidenceFloorIndex,
              minConfidence.isFinite, Self.confidenceRange.contains(minConfidence) else {
            throw DynamicsConfigurationError.invalidDialogueLeveler
        }
    }
}

struct DialogueRelativeLevelerConfiguration: Equatable, Codable, Sendable {
    static let bandRange = 100.0...8_000.0
    static let targetGapRange = 3.0...20.0
    static let boostRatioRange = 1.0...6.0
    static let maxBoostRange = 0.0...15.0
    static let detectorWindowRange = 50.0...500.0
    static let attackRange = 10.0...1_000.0
    static let releaseRange = 50.0...3_000.0
    static let programGateRange = -70.0 ... -30.0

    var enabled = false
    var bandLowHz = 300.0
    var bandHighHz = 3_500.0
    var targetGapDB = 10.0
    var boostRatio = 2.0
    var maxBoostDB = 8.0
    var detectorWindowMs = 300.0
    var attackMs = 150.0
    var releaseMs = 900.0
    var programGateThresholdDB = -50.0
    var voiceGate = DialogueVoiceGateConfiguration()

    func validate(sampleRate: Double) throws {
        try voiceGate.validate()
        guard sampleRate.isFinite, sampleRate > 0,
              bandLowHz.isFinite, Self.bandRange.contains(bandLowHz),
              bandHighHz.isFinite, Self.bandRange.contains(bandHighHz),
              bandLowHz < bandHighHz, bandHighHz < sampleRate * 0.45,
              targetGapDB.isFinite, Self.targetGapRange.contains(targetGapDB),
              boostRatio.isFinite, Self.boostRatioRange.contains(boostRatio),
              maxBoostDB.isFinite, Self.maxBoostRange.contains(maxBoostDB),
              detectorWindowMs.isFinite, Self.detectorWindowRange.contains(detectorWindowMs),
              attackMs.isFinite, Self.attackRange.contains(attackMs),
              releaseMs.isFinite, Self.releaseRange.contains(releaseMs),
              programGateThresholdDB.isFinite, Self.programGateRange.contains(programGateThresholdDB) else {
            throw DynamicsConfigurationError.invalidDialogueLeveler
        }
    }
}

enum DynamicEQDirection: String, CaseIterable, Identifiable, Codable, Sendable {
    case cutOnly
    case boostOnly
    case both

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .cutOnly: return "Cut Only"
        case .boostOnly: return "Boost Only"
        case .both: return "Both"
        }
    }
    var cType: N60DynamicEQDirection {
        switch self {
        case .cutOnly: return N60DynamicEQDirectionCutOnly
        case .boostOnly: return N60DynamicEQDirectionBoostOnly
        case .both: return N60DynamicEQDirectionBoth
        }
    }
}

enum DynamicEQDetectorMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case peak
    case rms

    var id: String { rawValue }
    var displayName: String { self == .peak ? "Peak" : "RMS" }
    var cType: N60DynamicEQDetectorMode {
        self == .peak ? N60DynamicEQDetectorPeak : N60DynamicEQDetectorRMS
    }
}

struct DynamicEQBandConfiguration: Equatable, Codable, Sendable {
    static let frequencyRange = 20.0...20_000.0
    static let qRange = 0.4...8.0
    static let staticGainRange = -18.0...6.0
    static let thresholdRange = -60.0...0.0
    static let ratioRange = 1.0...10.0
    static let rangeRange = -24.0...0.0
    static let attackRange = 1.0...100.0
    static let releaseRange = 10.0...1_000.0
    static let boostThresholdRange = -60.0...0.0
    static let boostRatioRange = 1.0...10.0
    static let maxBoostRange = 0.0...12.0
    static let rmsWindowRange = 5.0...200.0

    var enabled = true
    var frequencyHz = 1_000.0
    var q = 1.0
    var staticGainDB = 0.0
    var thresholdDB = -24.0
    var ratio = 2.0
    var rangeDB = -24.0
    var attackMs = 10.0
    var releaseMs = 100.0
    var direction: DynamicEQDirection = .cutOnly
    var boostThresholdDB = -40.0
    var boostRatio = 2.0
    var maxBoostDB = 6.0
    var detectorMode: DynamicEQDetectorMode = .peak
    var rmsWindowMs = 50.0

    func validate(sampleRate: Double) throws {
        guard frequencyHz.isFinite, Self.frequencyRange.contains(frequencyHz), frequencyHz < sampleRate * 0.5,
              q.isFinite, Self.qRange.contains(q),
              staticGainDB.isFinite, Self.staticGainRange.contains(staticGainDB),
              thresholdDB.isFinite, Self.thresholdRange.contains(thresholdDB),
              ratio.isFinite, Self.ratioRange.contains(ratio),
              rangeDB.isFinite, Self.rangeRange.contains(rangeDB),
              attackMs.isFinite, Self.attackRange.contains(attackMs),
              releaseMs.isFinite, Self.releaseRange.contains(releaseMs),
              boostThresholdDB.isFinite, Self.boostThresholdRange.contains(boostThresholdDB),
              boostRatio.isFinite, Self.boostRatioRange.contains(boostRatio),
              maxBoostDB.isFinite, Self.maxBoostRange.contains(maxBoostDB),
              rmsWindowMs.isFinite, Self.rmsWindowRange.contains(rmsWindowMs) else {
            throw DynamicsConfigurationError.invalidDynamicEQ
        }
    }
}

struct DynamicEQConfiguration: Equatable, Codable, Sendable {
    static let maximumBandCount = Int(N60_DYNAMIC_EQ_MAX_BANDS)
    var enabled = false
    var bands: [DynamicEQBandConfiguration] = []

    func validate(sampleRate: Double) throws {
        guard sampleRate.isFinite, sampleRate > 0, bands.count <= Self.maximumBandCount else {
            throw DynamicsConfigurationError.invalidDynamicEQ
        }
        try bands.forEach { try $0.validate(sampleRate: sampleRate) }
    }
}

struct DeEsserConfiguration: Equatable, Codable, Sendable {
    static let frequencyRange = 2_000.0...10_000.0
    static let thresholdRange = -60.0...0.0
    static let ratioRange = 1.0...20.0
    static let rangeRange = -24.0...0.0
    static let detectionQRange = 0.5...8.0
    static let attackRange = 0.1...100.0
    static let releaseRange = 10.0...1_000.0

    var enabled = false
    var frequencyHz = 6_500.0
    var thresholdDB = -24.0
    var ratio = 4.0
    var rangeDB = -24.0
    var detectionQ = 2.0
    var attackMs = 1.0
    var releaseMs = 50.0
    var dynamicEQMode = true

    func validate() throws {
        guard frequencyHz.isFinite, Self.frequencyRange.contains(frequencyHz),
              thresholdDB.isFinite, Self.thresholdRange.contains(thresholdDB),
              ratio.isFinite, Self.ratioRange.contains(ratio),
              rangeDB.isFinite, Self.rangeRange.contains(rangeDB),
              detectionQ.isFinite, Self.detectionQRange.contains(detectionQ),
              attackMs.isFinite, Self.attackRange.contains(attackMs),
              releaseMs.isFinite, Self.releaseRange.contains(releaseMs) else {
            throw DynamicsConfigurationError.invalidDeEsser
        }
    }
}

enum MultibandSlope: String, CaseIterable, Identifiable, Codable, Sendable {
    case gentle
    case steep

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .gentle: return "Gentle (LR4)"
        case .steep: return "Steep (LR8)"
        }
    }

    var cType: N60CrossoverTopology {
        switch self {
        case .gentle: return N60CrossoverTopologyLinkwitzRiley24
        case .steep: return N60CrossoverTopologyLinkwitzRiley48
        }
    }
}

/// E33 S5b: the settings of multiband bands 4 and 5 (bands 0 to 2 keep their named fields so older profiles decode unchanged).
struct MultibandExtraBandConfiguration: Equatable, Codable, Sendable {
    var thresholdDB = -18.0
    var ratio = 3.0
    var attackMs = 10.0
    var releaseMs = 150.0
    var kneeDB = 6.0
    var sidechainHighPassHz = 0.0
    var makeupGainDB = 0.0
}

struct MultibandCompressorConfiguration: Equatable, Codable, Sendable {
    // E33 S5b (design 13): the wideband compressor's limits; corners follow the core's 40 Hz to 16 kHz.
    static let cornerRange = 40.0...16_000.0
    static let lowMidFrequencyRange = cornerRange
    static let midHighFrequencyRange = cornerRange
    static let thresholdRange = -96.0...0.0
    static let ratioRange = 1.0...100.0
    static let attackRange = 0.05...1_000.0
    static let releaseRange = 1.0...5_000.0
    static let kneeRange = 0.0...24.0
    static let sidechainRange = 0.0...300.0
    static let makeupRange = -24.0...24.0
    /// The limits the frozen kernel's setter accepts (it keeps the old three-band ranges).
    static let kernelCornerRanges = (low: 40.0...250.0, high: 1_000.0...8_000.0)
    static let bandCountRange = 2...5
    static let defaultBandCount = 3

    var enabled = false
    var lowMidFrequencyHz = 120.0
    var midHighFrequencyHz = 3_500.0
    var lowMidSlope: MultibandSlope = .gentle
    var midHighSlope: MultibandSlope = .gentle
    var lowThresholdDB = -18.0
    var midThresholdDB = -18.0
    var highThresholdDB = -18.0
    var lowRatio = 3.0
    var midRatio = 3.0
    var highRatio = 3.0
    var lowAttackMs = 10.0
    var midAttackMs = 10.0
    var highAttackMs = 10.0
    var lowReleaseMs = 150.0
    var midReleaseMs = 150.0
    var highReleaseMs = 150.0
    var lowKneeDB = 6.0
    var midKneeDB = 6.0
    var highKneeDB = 6.0
    var lowSidechainHighPassHz = 0.0
    var midSidechainHighPassHz = 0.0
    var highSidechainHighPassHz = 0.0
    var lowMakeupGainDB = 0.0
    var midMakeupGainDB = 0.0
    var highMakeupGainDB = 0.0
    /// E28 S4: bands (0 low, 1 mid, 2 high) whose makeup the Dynamics page keeps automatic (nil decodes as none).
    var autoMakeupBands: Set<Int>?
    /// E28 S7c: extras behind `e28.dynamics-extras`; all optional so older profiles decode as the defaults (no band on
    /// program-dependent release, none bypassed, peak detectors, 50 ms RMS window, lookahead off). Bands are 0 low, 1 mid,
    /// 2 high. Solo and listen are session state and never part of this configuration.
    var autoReleaseBands: Set<Int>?
    var bypassedBands: Set<Int>?
    var rmsDetectorBands: Set<Int>?
    var rmsWindowMs: Double?
    var lookaheadMs: Double?
    /// E33 S5b: 2 to 5 bands (nil is 3). Corners 0 and 1 are the two fields above; corners 2 and 3 and their slopes, and
    /// the settings of bands 4 and 5, are optional so older profiles decode as three bands. Behind `e33.page-enhancements`.
    var bandCount: Int?
    var corner2Hz: Double?
    var corner3Hz: Double?
    var slope2: MultibandSlope?
    var slope3: MultibandSlope?
    var extraBands: [MultibandExtraBandConfiguration]?

    static let rmsWindowRange = 5.0...200.0
    static let lookaheadRange = 0.0...20.0

    var bandCountValue: Int {
        get { bandCount ?? Self.defaultBandCount }
        set { bandCount = newValue == Self.defaultBandCount ? nil : newValue }
    }

    /// Settings of band 3 or 4 (zero based); the defaults when none are stored.
    subscript(extraBand band: Int) -> MultibandExtraBandConfiguration {
        get {
            let i = band - 3
            guard let e = extraBands, e.indices.contains(i) else { return MultibandExtraBandConfiguration() }
            return e[i]
        }
        set {
            var e = extraBands ?? [MultibandExtraBandConfiguration(), MultibandExtraBandConfiguration()]
            if e.count < 2 { e += Array(repeating: MultibandExtraBandConfiguration(), count: 2 - e.count) }
            e[band - 3] = newValue
            extraBands = e.allSatisfy({ $0 == MultibandExtraBandConfiguration() }) ? nil : e
        }
    }

    var corner2Value: Double { get { corner2Hz ?? 1_600 } set { corner2Hz = newValue } }
    var corner3Value: Double { get { corner3Hz ?? 6_400 } set { corner3Hz = newValue } }
    var slope2Value: MultibandSlope { get { slope2 ?? .gentle } set { slope2 = newValue } }
    var slope3Value: MultibandSlope { get { slope3 ?? .gentle } set { slope3 = newValue } }

    /// Crossover corners in Hz for the current band count (count - 1 values, lowest first).
    var corners: [Double] {
        Array([lowMidFrequencyHz, midHighFrequencyHz, corner2Value, corner3Value].prefix(bandCountValue - 1))
    }

    /// Sensible corners for `count` bands, applied when the band count changes so the corners stay in order.
    mutating func setBandCount(_ count: Int) {
        let n = min(max(count, Self.bandCountRange.lowerBound), Self.bandCountRange.upperBound)
        bandCountValue = n
        // Per-band sets drop the bands that no longer exist so the profile stays valid.
        func pruned(_ set: Set<Int>?) -> Set<Int>? { let r = (set ?? []).filter { $0 < n }; return r.isEmpty ? nil : r }
        autoReleaseBands = pruned(autoReleaseBands); bypassedBands = pruned(bypassedBands)
        rmsDetectorBands = pruned(rmsDetectorBands); autoMakeupBands = pruned(autoMakeupBands)
        let preset: [Double]
        switch n {
        case 2: preset = [800, 3_500, 1_600, 6_400]
        case 3: preset = [120, 3_500, 1_600, 6_400]
        case 4: preset = [120, 800, 3_500, 6_400]
        default: preset = [100, 400, 1_600, 6_400]
        }
        lowMidFrequencyHz = preset[0]
        midHighFrequencyHz = preset[1]
        corner2Hz = n >= 4 ? preset[2] : nil
        corner3Hz = n >= 5 ? preset[3] : nil
    }

    /// Per band: threshold, ratio, attack, release, knee, sidechain, make-up (bands 0 to 4).
    private func bandSettings(_ band: Int) -> [Double] {
        switch band {
        case 0: return [lowThresholdDB, lowRatio, lowAttackMs, lowReleaseMs, lowKneeDB, lowSidechainHighPassHz, lowMakeupGainDB]
        case 1: return [midThresholdDB, midRatio, midAttackMs, midReleaseMs, midKneeDB, midSidechainHighPassHz, midMakeupGainDB]
        case 2: return [highThresholdDB, highRatio, highAttackMs, highReleaseMs, highKneeDB, highSidechainHighPassHz, highMakeupGainDB]
        default:
            let e = self[extraBand: band]
            return [e.thresholdDB, e.ratio, e.attackMs, e.releaseMs, e.kneeDB, e.sidechainHighPassHz, e.makeupGainDB]
        }
    }

    /// The whole 73-value core block for 2 to 5 bands (graph ABI 42; layout in `n60/graph.h`). Solo and listen are 0: they
    /// are live posts from the session. Used by the translator when `bandCount` is not 3.
    func coreBlock(sampleRate: Double) -> [Float] {
        var block = [Float](repeating: 0, count: UnifiedGraphConfiguration.multibandBandsParamCount)
        block[0] = enabled ? 1 : 0
        block[1] = Float(lowMidFrequencyHz)
        block[2] = Float(midHighFrequencyHz)
        block[3] = lowMidSlope == .steep ? 1 : 0
        block[4] = midHighSlope == .steep ? 1 : 0
        func flag(_ set: Set<Int>?, _ band: Int) -> Float { (set ?? []).contains(band) ? 1 : 0 }
        for band in 0..<5 {
            let v = bandSettings(band)
            let extra = band >= 3
            func at(_ kind: Int) -> Int { extra ? 49 + 2 * kind + (band - 3) : 5 + 3 * kind + band }
            for kind in 0..<7 { block[at(kind)] = Float(v[kind]) }
            block[at(7)] = flag(autoReleaseBands, band)
            block[at(8)] = flag(bypassedBands, band)
            block[at(11)] = flag(rmsDetectorBands, band)
        }
        block[41] = Float(min(max(rmsWindowMs ?? 50, Self.rmsWindowRange.lowerBound), Self.rmsWindowRange.upperBound))
        block[42] = Float(CompressorConfiguration.lookaheadFrames(ms: lookaheadMs ?? 0, sampleRate: sampleRate))
        block[43] = 1
        block[44] = Float(bandCountValue)
        block[45] = Float(corner2Value)
        block[46] = Float(corner3Value)
        block[47] = slope2Value == .steep ? 1 : 0
        block[48] = slope3Value == .steep ? 1 : 0
        return block
    }

    /// What the translator appends or substitutes: the 17 extras for three bands, the full block otherwise.
    func translatorBlock(sampleRate: Double, bands: Bool) -> [Float] {
        bands && bandCountValue != Self.defaultBandCount ? coreBlock(sampleRate: sampleRate) : coreExtras(sampleRate: sampleRate)
    }

    /// The 17 extra core parameters (auto release x3, bypass x3, solo x3 = 0, listen x3 = 0, detector x3, RMS window,
    /// lookahead frames). With `e28.dynamics-extras` on the 43-value block is always used, so solo and listen are live posts.
    func coreExtras(sampleRate: Double) -> [Float] {
        func flags(_ set: Set<Int>?) -> [Float] { (0..<3).map { (set ?? []).contains($0) ? 1 : 0 } }
        let window = min(max(rmsWindowMs ?? 50, Self.rmsWindowRange.lowerBound), Self.rmsWindowRange.upperBound)
        return flags(autoReleaseBands) + flags(bypassedBands) + [0, 0, 0] + [0, 0, 0] + flags(rmsDetectorBands)
            + [Float(window), Float(CompressorConfiguration.lookaheadFrames(ms: lookaheadMs ?? 0, sampleRate: sampleRate))]
    }

    /// The configuration the frozen kernel renders: a bypassed band is ratio 1 with no make-up, which passes it at unity
    /// (the kernel has no bypass flag; the core stage reads the flag itself).
    func kernelMapped() -> MultibandCompressorConfiguration {
        var m = self
        let bands = bypassedBands ?? []
        if bands.contains(0) { m.lowRatio = 1; m.lowMakeupGainDB = 0 }
        if bands.contains(1) { m.midRatio = 1; m.midMakeupGainDB = 0 }
        if bands.contains(2) { m.highRatio = 1; m.highMakeupGainDB = 0 }
        // E33 S5b: the kernel setter keeps the old ranges; values the widened limits allow are clamped for it (the unified
        // graph renders the real ones). Only three bands, split by the first two corners.
        func c(_ v: Double, _ r: ClosedRange<Double>) -> Double { min(max(v, r.lowerBound), r.upperBound) }
        m.lowMidFrequencyHz = c(m.lowMidFrequencyHz, Self.kernelCornerRanges.low)
        m.midHighFrequencyHz = c(m.midHighFrequencyHz, Self.kernelCornerRanges.high)
        m.lowThresholdDB = c(m.lowThresholdDB, -60...0); m.midThresholdDB = c(m.midThresholdDB, -60...0); m.highThresholdDB = c(m.highThresholdDB, -60...0)
        m.lowRatio = c(m.lowRatio, 1...20); m.midRatio = c(m.midRatio, 1...20); m.highRatio = c(m.highRatio, 1...20)
        m.lowAttackMs = c(m.lowAttackMs, 1...200); m.midAttackMs = c(m.midAttackMs, 1...200); m.highAttackMs = c(m.highAttackMs, 1...200)
        m.lowReleaseMs = c(m.lowReleaseMs, 10...1_000); m.midReleaseMs = c(m.midReleaseMs, 10...1_000); m.highReleaseMs = c(m.highReleaseMs, 10...1_000)
        m.lowKneeDB = c(m.lowKneeDB, 0...20); m.midKneeDB = c(m.midKneeDB, 0...20); m.highKneeDB = c(m.highKneeDB, 0...20)
        m.lowMakeupGainDB = c(m.lowMakeupGainDB, -12...12); m.midMakeupGainDB = c(m.midMakeupGainDB, -12...12); m.highMakeupGainDB = c(m.highMakeupGainDB, -12...12)
        return m
    }

    // Compatibility convenience for the previous shared slope control.
    var slope: MultibandSlope {
        get { lowMidSlope }
        set { lowMidSlope = newValue; midHighSlope = newValue }
    }

    func validate() throws {
        for bands in [autoReleaseBands, bypassedBands, rmsDetectorBands] where !(bands ?? []).isSubset(of: Set(0..<bandCountValue)) {
            throw DynamicsConfigurationError.invalidMultibandCompressor
        }
        if !(autoMakeupBands ?? []).isSubset(of: Set(0..<bandCountValue)) { throw DynamicsConfigurationError.invalidMultibandCompressor }
        if let n = bandCount, !Self.bandCountRange.contains(n) { throw DynamicsConfigurationError.invalidMultibandCompressor }
        if let e = extraBands {
            guard e.count == 2 else { throw DynamicsConfigurationError.invalidMultibandCompressor }
            let ok = e.allSatisfy {
                $0.thresholdDB.isFinite && Self.thresholdRange.contains($0.thresholdDB) && $0.ratio.isFinite && Self.ratioRange.contains($0.ratio)
                    && $0.attackMs.isFinite && Self.attackRange.contains($0.attackMs) && $0.releaseMs.isFinite && Self.releaseRange.contains($0.releaseMs)
                    && $0.kneeDB.isFinite && Self.kneeRange.contains($0.kneeDB) && $0.sidechainHighPassHz.isFinite && Self.sidechainRange.contains($0.sidechainHighPassHz)
                    && $0.makeupGainDB.isFinite && Self.makeupRange.contains($0.makeupGainDB)
            }
            guard ok else { throw DynamicsConfigurationError.invalidMultibandCompressor }
        }
        // Corners rise in order, each in range, for the corners the band count uses.
        let used = corners
        guard used.allSatisfy({ $0.isFinite && Self.cornerRange.contains($0) }), zip(used, used.dropFirst()).allSatisfy({ $0 < $1 }) else {
            throw DynamicsConfigurationError.invalidMultibandCompressor
        }
        if let v = rmsWindowMs, !(v.isFinite && Self.rmsWindowRange.contains(v)) { throw DynamicsConfigurationError.invalidMultibandCompressor }
        if let v = lookaheadMs, !(v.isFinite && Self.lookaheadRange.contains(v)) { throw DynamicsConfigurationError.invalidMultibandCompressor }
        let thresholds = [lowThresholdDB, midThresholdDB, highThresholdDB]
        let ratios = [lowRatio, midRatio, highRatio]
        let attacks = [lowAttackMs, midAttackMs, highAttackMs]
        let releases = [lowReleaseMs, midReleaseMs, highReleaseMs]
        let knees = [lowKneeDB, midKneeDB, highKneeDB]
        let sidechains = [lowSidechainHighPassHz, midSidechainHighPassHz, highSidechainHighPassHz]
        let makeups = [lowMakeupGainDB, midMakeupGainDB, highMakeupGainDB]
        guard lowMidFrequencyHz.isFinite, midHighFrequencyHz.isFinite,
              thresholds.allSatisfy({ $0.isFinite && Self.thresholdRange.contains($0) }),
              ratios.allSatisfy({ $0.isFinite && Self.ratioRange.contains($0) }),
              attacks.allSatisfy({ $0.isFinite && Self.attackRange.contains($0) }),
              releases.allSatisfy({ $0.isFinite && Self.releaseRange.contains($0) }),
              knees.allSatisfy({ $0.isFinite && Self.kneeRange.contains($0) }),
              sidechains.allSatisfy({ $0.isFinite && Self.sidechainRange.contains($0) }),
              makeups.allSatisfy({ $0.isFinite && Self.makeupRange.contains($0) }) else {
            throw DynamicsConfigurationError.invalidMultibandCompressor
        }
    }
}

enum CompressorTopology: String, CaseIterable, Identifiable, Codable, Sendable {
    case feedForward
    case feedBack
    var id: String { rawValue }
    var displayName: String { self == .feedForward ? "Feed-Forward" : "Feed-Back" }
    var cType: N60CompressorTopology { self == .feedForward ? N60CompressorTopologyFeedForward : N60CompressorTopologyFeedBack }
}

/// E38 S33 (I10): the compressor's law. Downward reduces what is above the threshold; upward lifts what is below it (core
/// `N60_STAGE_COMPRESSOR` parameter 17, graph ABI v66).
enum CompressorMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case downward
    case upward
    var id: String { rawValue }
    var displayName: String { self == .downward ? "Downward" : "Upward" }
    /// The core's mode value (parameter 17).
    var coreValue: Float { self == .downward ? 0 : 1 }
}

/// E38 S33 (Q41): the settings each mode keeps for itself. Switching mode stores the leaving mode's set and loads the arriving one's.
struct CompressorModeSettings: Equatable, Codable, Sendable {
    var thresholdDB: Double
    var ratio: Double
    var kneeWidthDB: Double
    var attackMs: Double
    var releaseMs: Double
    var makeupGainDB: Double
    var rmsDetector: Bool?
    var rmsWindowMs: Double?
    var autoMakeupGain: Bool?

    /// The first switch to upward loads these (design note 6): T -30 dBFS, 2:1, 6 dB knee, Attack 1 ms, Release 200 ms, RMS detector
    /// with a 20 ms window, makeup 0 dB.
    static let upwardStart = CompressorModeSettings(
        thresholdDB: -30, ratio: 2, kneeWidthDB: 6, attackMs: 1, releaseMs: 200, makeupGainDB: 0,
        rmsDetector: true, rmsWindowMs: 20, autoMakeupGain: nil)
}

struct CompressorConfiguration: Equatable, Codable, Sendable {
    static let thresholdRange = -96.0...0.0
    static let ratioRange = 1.0...100.0
    static let kneeRange = 0.0...24.0
    static let attackRange = 0.05...1_000.0
    static let releaseRange = 1.0...5_000.0
    static let makeupRange = -24.0...24.0
    static let sidechainHighPassRange = 0.0...300.0

    var enabled = false
    var thresholdDB = -16.0
    var ratio = 3.5
    var kneeWidthDB = 6.0
    var attackMs = 25.0
    var releaseMs = 150.0
    var makeupGainDB = 0.0
    var topology: CompressorTopology = .feedForward
    var programDependentRelease = false
    var sidechainHighPassHz = 0.0
    /// E28 S4: when true the Dynamics page keeps `makeupGainDB` at the automatic value (nil decodes as off).
    var autoMakeupGain: Bool?
    /// E28 S7: extras behind `e28.dynamics-extras`. All optional so older profiles decode as the defaults
    /// (mix 100 %, link 100 %, peak detector, 50 ms RMS window, lookahead off).
    var mixPercent: Double?
    var linkPercent: Double?
    var rmsDetector: Bool?
    var rmsWindowMs: Double?
    var lookaheadMs: Double?
    /// E38 S33 (behind `e38.dynamics-modes`): nil decodes as downward, 10 dB maximum boost and a -60 dBFS floor. `otherModeSettings`
    /// holds the settings of the mode that is not active (nil until the first switch).
    var mode: CompressorMode?
    var maxBoostDB: Double?
    var floorDB: Double?
    var otherModeSettings: CompressorModeSettings?

    static let mixRange = 0.0...100.0
    static let linkRange = 0.0...100.0
    static let rmsWindowRange = 5.0...200.0
    static let lookaheadRange = 0.0...20.0
    static let maxBoostRange = 0.0...24.0
    static let floorRange = -96.0...(-30.0)
    static let defaultMaxBoostDB = 10.0
    static let defaultFloorDB = -60.0

    /// The six extra core parameters (mix, link, detector, RMS window, lookahead frames, listen = 0) at `sampleRate`. With
    /// `e28.dynamics-extras` on the 16-value block is always used (E28 S7b), so a listen switch is a live post and never a
    /// rebuild; with the flag off the caller passes nothing and the 10-value block (bit-identical to ABI v32) stays.
    ///
    /// E38 S33: with `modes` (`e38.dynamics-modes`) four more values make it the 20-value block: the detector-excluded lane (0, the
    /// surround path fills it in), the mode, the maximum boost and the floor. A mode edit is then a live post and never a rebuild.
    func coreExtras(sampleRate: Double, modes: Bool = false) -> [Float] {
        let mix = mixPercent ?? 100, link = linkPercent ?? 100, rms = rmsDetector ?? false
        let window = rmsWindowMs ?? 50, look = lookaheadMs ?? 0
        let frames = Self.lookaheadFrames(ms: look, sampleRate: sampleRate)
        let modeValues: [Float] = modes ? [
            0, modeValue.coreValue,
            Float(min(max(maxBoostValue, Self.maxBoostRange.lowerBound), Self.maxBoostRange.upperBound)),
            Float(min(max(floorValue, Self.floorRange.lowerBound), Self.floorRange.upperBound)),
        ] : []
        return [
            Float(min(max(mix, Self.mixRange.lowerBound), Self.mixRange.upperBound)),
            Float(min(max(link, Self.linkRange.lowerBound), Self.linkRange.upperBound)),
            rms ? 1 : 0,
            Float(min(max(window, Self.rmsWindowRange.lowerBound), Self.rmsWindowRange.upperBound)),
            Float(frames),
            0,
        ] + modeValues
    }

    /// The active mode (nil decodes as downward).
    var modeValue: CompressorMode { mode ?? .downward }
    var maxBoostValue: Double {
        get { maxBoostDB ?? Self.defaultMaxBoostDB }
        set { maxBoostDB = newValue == Self.defaultMaxBoostDB ? nil : newValue }
    }
    var floorValue: Double {
        get { floorDB ?? Self.defaultFloorDB }
        set { floorDB = newValue == Self.defaultFloorDB ? nil : newValue }
    }

    /// The settings of the active mode, as `CompressorModeSettings` stores them.
    var activeModeSettings: CompressorModeSettings {
        CompressorModeSettings(
            thresholdDB: thresholdDB, ratio: ratio, kneeWidthDB: kneeWidthDB, attackMs: attackMs, releaseMs: releaseMs,
            makeupGainDB: makeupGainDB, rmsDetector: rmsDetector, rmsWindowMs: rmsWindowMs, autoMakeupGain: autoMakeupGain)
    }

    /// Switches mode (E38 S33, Q41): the leaving mode's settings are stored and the arriving mode's are loaded. The first switch to
    /// upward loads `CompressorModeSettings.upwardStart`; a first switch back to downward (a profile that began in upward) loads the
    /// downward defaults. Mix, link, lookahead, topology, sidechain filter and program-dependent release belong to both modes.
    /// Upward leaves Auto Makeup off. Switching to the active mode changes nothing.
    mutating func switchMode(to target: CompressorMode) {
        guard target != modeValue else { return }
        let leaving = activeModeSettings
        let defaults = CompressorConfiguration()
        let arriving = otherModeSettings ?? (target == .upward ? .upwardStart : defaults.activeModeSettings)
        thresholdDB = arriving.thresholdDB
        ratio = arriving.ratio
        kneeWidthDB = arriving.kneeWidthDB
        attackMs = arriving.attackMs
        releaseMs = arriving.releaseMs
        makeupGainDB = arriving.makeupGainDB
        rmsDetector = arriving.rmsDetector
        rmsWindowMs = arriving.rmsWindowMs
        autoMakeupGain = target == .upward ? nil : arriving.autoMakeupGain
        otherModeSettings = leaving
        mode = target == .upward ? .upward : nil
    }

    /// Lookahead in frames at `sampleRate`, clamped to the core's 8192-frame ring.
    static func lookaheadFrames(ms: Double, sampleRate: Double) -> Int {
        guard ms.isFinite, sampleRate.isFinite, ms > 0, sampleRate > 0 else { return 0 }
        return min(8192, Int((ms * sampleRate / 1000).rounded()))
    }

    func validate() throws {
        if let v = mixPercent, !(v.isFinite && Self.mixRange.contains(v)) { throw DynamicsConfigurationError.invalidCompressor }
        if let v = linkPercent, !(v.isFinite && Self.linkRange.contains(v)) { throw DynamicsConfigurationError.invalidCompressor }
        if let v = rmsWindowMs, !(v.isFinite && Self.rmsWindowRange.contains(v)) { throw DynamicsConfigurationError.invalidCompressor }
        if let v = lookaheadMs, !(v.isFinite && Self.lookaheadRange.contains(v)) { throw DynamicsConfigurationError.invalidCompressor }
        if let v = maxBoostDB, !(v.isFinite && Self.maxBoostRange.contains(v)) { throw DynamicsConfigurationError.invalidCompressor }
        if let v = floorDB, !(v.isFinite && Self.floorRange.contains(v)) { throw DynamicsConfigurationError.invalidCompressor }
        guard thresholdDB.isFinite, Self.thresholdRange.contains(thresholdDB),
              ratio.isFinite, Self.ratioRange.contains(ratio),
              kneeWidthDB.isFinite, Self.kneeRange.contains(kneeWidthDB),
              attackMs.isFinite, Self.attackRange.contains(attackMs),
              releaseMs.isFinite, Self.releaseRange.contains(releaseMs),
              makeupGainDB.isFinite, Self.makeupRange.contains(makeupGainDB),
              sidechainHighPassHz.isFinite, Self.sidechainHighPassRange.contains(sidechainHighPassHz) else {
            throw DynamicsConfigurationError.invalidCompressor
        }
    }
}

/// E38 S33 (I10, Q42): the Expander's presets. Each writes the values in `parameters`; it never touches link, lookahead or enabled,
/// so the stage's latency does not change. Editing any value a preset writes sets Custom.
enum ExpanderPreset: String, CaseIterable, Identifiable, Codable, Sendable {
    case noiseGate
    case gentleExpansion
    case hissReduction
    case custom

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .noiseGate: return "Noise Gate"
        case .gentleExpansion: return "Gentle Expansion"
        case .hissReduction: return "Hiss Reduction"
        case .custom: return "Custom"
        }
    }

    /// One line for the menu's help text.
    var summary: String {
        switch self {
        case .noiseGate: return "Noise gate: closes hard below -50 dB with a short hold, for a source with a silent floor."
        case .gentleExpansion: return "Gentle expansion: lowers quiet passages by up to 10 dB at 1.5:1, subtle and transparent."
        case .hissReduction: return "Hiss reduction: lowers hiss and noise between notes by up to 12 dB with a slow close."
        case .custom: return "Custom: the values you set."
        }
    }

    /// The values a preset writes; nil for Custom. Opening and closing times map to Attack and Release by the timing convention in
    /// force (`swapTiming`, `e32.dynamics-sound`: Attack opens, Release closes; otherwise the other way round).
    func parameters(swapTiming: Bool) -> ExpanderPresetParameters? {
        let p: ExpanderPresetParameters
        switch self {
        case .noiseGate:
            p = .init(thresholdDB: -50, ratio: 10, rangeDB: -60, openMs: 0.5, closeMs: 80, holdMs: 50, kneeDB: 0,
                      rms: false, rmsWindowMs: 50, sidechainHighPassHz: 60)
        case .gentleExpansion:
            p = .init(thresholdDB: -40, ratio: 1.5, rangeDB: -10, openMs: 5, closeMs: 250, holdMs: 0, kneeDB: 6,
                      rms: true, rmsWindowMs: 20, sidechainHighPassHz: 0)
        case .hissReduction:
            p = .init(thresholdDB: -55, ratio: 2, rangeDB: -12, openMs: 2, closeMs: 300, holdMs: 30, kneeDB: 6,
                      rms: true, rmsWindowMs: 20, sidechainHighPassHz: 60)
        case .custom:
            return nil
        }
        var out = p
        // Without the timing swap an opening time becomes the Release, which the engine accepts from 1 ms (Noise Gate opens in 0.5 ms).
        func attack(_ ms: Double) -> Double { min(max(ms, ExpanderConfiguration.attackRange.lowerBound), ExpanderConfiguration.attackRange.upperBound) }
        func release(_ ms: Double) -> Double { min(max(ms, ExpanderConfiguration.releaseRange.lowerBound), ExpanderConfiguration.releaseRange.upperBound) }
        out.attackMs = attack(swapTiming ? p.openMs : p.closeMs)
        out.releaseMs = release(swapTiming ? p.closeMs : p.openMs)
        return out
    }
}

struct ExpanderPresetParameters: Equatable, Sendable {
    var thresholdDB: Double
    var ratio: Double
    var rangeDB: Double
    var openMs: Double
    var closeMs: Double
    var holdMs: Double
    var kneeDB: Double
    var rms: Bool
    var rmsWindowMs: Double
    var sidechainHighPassHz: Double
    var attackMs = 0.0
    var releaseMs = 0.0
}

struct ExpanderConfiguration: Equatable, Codable, Sendable {
    static let thresholdRange = -120.0...0.0
    static let ratioRange = 1.0...20.0
    static let rangeRange = -96.0...0.0
    static let attackRange = 0.05...1_000.0
    static let releaseRange = 1.0...5_000.0

    var enabled = false
    var thresholdDB = -35.0
    var ratio = 1.5
    var rangeDB = -12.0
    var attackMs = 5.0
    var releaseMs = 200.0
    /// E28 S7: extras behind `e28.dynamics-extras`; nil decodes as the defaults (hold 0 ms, hard knee, peak detector,
    /// 50 ms RMS window, sidechain filter off, link 100 %).
    var holdMs: Double?
    var kneeDB: Double?
    var rmsDetector: Bool?
    var rmsWindowMs: Double?
    var sidechainHighPassHz: Double?
    var linkPercent: Double?
    /// E33 S5a (behind `e33.page-enhancements`): lookahead in ms; nil decodes as off. The detector reads the undelayed signal
    /// and the audio is delayed by this much, so the stage adds the same latency.
    var lookaheadMs: Double?
    /// E38 S33 (behind `e38.dynamics-modes`): the preset last applied; nil decodes as Custom.
    var preset: ExpanderPreset?

    /// The preset the page shows (Custom when none applies).
    var presetValue: ExpanderPreset { preset ?? .custom }

    /// Writes a preset's values (E38 S33, Q42). Link, lookahead and enabled are untouched. Custom changes nothing but the label.
    mutating func applyPreset(_ value: ExpanderPreset, swapTiming: Bool = DynamicsSoundFixes.isEnabled) {
        guard let p = value.parameters(swapTiming: swapTiming) else {
            preset = nil
            return
        }
        thresholdDB = p.thresholdDB
        ratio = p.ratio
        rangeDB = p.rangeDB
        attackMs = p.attackMs
        releaseMs = p.releaseMs
        holdMs = p.holdMs == 0 ? nil : p.holdMs
        kneeDB = p.kneeDB == 0 ? nil : p.kneeDB
        rmsDetector = p.rms ? true : nil
        rmsWindowMs = p.rmsWindowMs == 50 ? nil : p.rmsWindowMs
        sidechainHighPassHz = p.sidechainHighPassHz == 0 ? nil : p.sidechainHighPassHz
        preset = value
    }

    /// Sets Custom when an edit left the applied preset's values (any field a preset writes).
    mutating func markCustomIfNeeded(swapTiming: Bool = DynamicsSoundFixes.isEnabled) {
        guard let applied = preset, let p = applied.parameters(swapTiming: swapTiming) else { return }
        if thresholdDB != p.thresholdDB || ratio != p.ratio || rangeDB != p.rangeDB || attackMs != p.attackMs
            || releaseMs != p.releaseMs || holdMsValue != p.holdMs || kneeDBValue != p.kneeDB || rmsDetectorOn != p.rms
            || rmsWindowMsValue != p.rmsWindowMs || sidechainHighPassHzValue != p.sidechainHighPassHz {
            preset = nil
        }
    }

    static let holdRange = 0.0...500.0
    static let kneeRange = 0.0...24.0
    static let rmsWindowRange = 5.0...200.0
    static let sidechainHighPassRange = 0.0...300.0
    static let linkRange = 0.0...100.0
    static let lookaheadRange = 0.0...10.0
    /// The shortest and longest lookahead the page offers.
    static let lookaheadPageRange = 1.0...10.0

    /// The seven extra core parameters (hold, knee, detector, RMS window, sidechain filter, link, listen = 0) for the
    /// 13-value block. Always returned when the flag is on: the listen slot has to exist for a switch to be a live post.
    /// The hold is in milliseconds; the core converts it per rate.
    /// With `lookahead` (the page flag is on; E33 S5a) an eighth value, the lookahead in frames at `sampleRate`, makes it the
    /// 14-value block; without it the block is the 13-value one, so flags-off renders as before. `swapTiming` (E32 S5) makes it
    /// the 15-value block (the lookahead is 0 frames when `lookahead` is off).
    func coreExtras(sampleRate: Double = 48_000, lookahead: Bool = false, swapTiming: Bool = false) -> [Float] {
        func clamp(_ v: Double, _ r: ClosedRange<Double>) -> Float { Float(min(max(v, r.lowerBound), r.upperBound)) }
        let base: [Float] = [
            clamp(holdMs ?? 0, Self.holdRange), clamp(kneeDB ?? 0, Self.kneeRange), (rmsDetector ?? false) ? 1 : 0,
            clamp(rmsWindowMs ?? 50, Self.rmsWindowRange), clamp(sidechainHighPassHz ?? 0, Self.sidechainHighPassRange),
            clamp(linkPercent ?? 100, Self.linkRange), 0,
        ]
        guard lookahead || swapTiming else { return base }
        let ms = min(max(lookaheadMs ?? 0, Self.lookaheadRange.lowerBound), Self.lookaheadRange.upperBound)
        let frames = lookahead ? CompressorConfiguration.lookaheadFrames(ms: ms, sampleRate: sampleRate) : 0
        // E32 S5 (behind `e32.dynamics-sound`): a ninth value, 1, makes Attack the opening speed and Release the closing speed.
        return base + [Float(frames)] + (swapTiming ? [1] : [])
    }

    func validate() throws {
        for (value, range) in [(holdMs, Self.holdRange), (kneeDB, Self.kneeRange), (rmsWindowMs, Self.rmsWindowRange),
                               (sidechainHighPassHz, Self.sidechainHighPassRange), (linkPercent, Self.linkRange), (lookaheadMs, Self.lookaheadRange)] {
            if let value, !(value.isFinite && range.contains(value)) { throw DynamicsConfigurationError.invalidExpander }
        }
        guard thresholdDB.isFinite, Self.thresholdRange.contains(thresholdDB),
              ratio.isFinite, Self.ratioRange.contains(ratio),
              rangeDB.isFinite, Self.rangeRange.contains(rangeDB),
              attackMs.isFinite, Self.attackRange.contains(attackMs),
              releaseMs.isFinite, Self.releaseRange.contains(releaseMs) else {
            throw DynamicsConfigurationError.invalidExpander
        }
    }
}

struct PauseGatePresetParameters: Equatable, Codable, Sendable {
    var thresholdDBFS: Double
    var holdMs: Double
    var attackMs: Double
    var releaseMs: Double
    var hysteresisDB: Double
}

enum PauseGatePreset: String, CaseIterable, Identifiable, Codable, Sendable {
    case amplifierHiss
    case sensitive
    case relaxed
    case broadcast
    case custom

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .amplifierHiss: return "Amplifier Hiss"
        case .sensitive: return "Sensitive"
        case .relaxed: return "Relaxed"
        case .broadcast: return "Broadcast"
        case .custom: return "Custom"
        }
    }

    var parameters: PauseGatePresetParameters? {
        switch self {
        case .amplifierHiss: return .init(thresholdDBFS: -60, holdMs: 500, attackMs: 10, releaseMs: 200, hysteresisDB: 3)
        case .sensitive: return .init(thresholdDBFS: -50, holdMs: 300, attackMs: 5, releaseMs: 150, hysteresisDB: 2)
        case .relaxed: return .init(thresholdDBFS: -70, holdMs: 1000, attackMs: 20, releaseMs: 400, hysteresisDB: 4)
        case .broadcast: return .init(thresholdDBFS: -55, holdMs: 200, attackMs: 2, releaseMs: 300, hysteresisDB: 6)
        case .custom: return nil
        }
    }
}

struct PauseGateConfiguration: Equatable, Codable, Sendable {
    static let thresholdRange = -80.0 ... -40.0
    static let holdRange = 100.0...2_000.0
    static let attackRange = 1.0...100.0
    static let releaseRange = 10.0...500.0
    static let hysteresisRange = 0.0...6.0

    var enabled = false
    var preset: PauseGatePreset = .amplifierHiss
    var thresholdDBFS = -60.0
    var holdMs = 500.0
    /// Product convention: Attack is the fade-out/close time.
    var attackMs = 10.0
    /// Product convention: Release is the fade-in/open time.
    var releaseMs = 200.0
    var hysteresisDB = 3.0

    mutating func applyPreset(_ value: PauseGatePreset) {
        preset = value
        guard let p = value.parameters else { return }
        thresholdDBFS = p.thresholdDBFS
        holdMs = p.holdMs
        attackMs = p.attackMs
        releaseMs = p.releaseMs
        hysteresisDB = p.hysteresisDB
    }

    mutating func markCustomIfNeeded() {
        guard let p = preset.parameters else { return }
        if thresholdDBFS != p.thresholdDBFS || holdMs != p.holdMs ||
            attackMs != p.attackMs || releaseMs != p.releaseMs || hysteresisDB != p.hysteresisDB {
            preset = .custom
        }
    }

    func validate() throws {
        guard thresholdDBFS.isFinite, Self.thresholdRange.contains(thresholdDBFS),
              holdMs.isFinite, Self.holdRange.contains(holdMs),
              attackMs.isFinite, Self.attackRange.contains(attackMs),
              releaseMs.isFinite, Self.releaseRange.contains(releaseMs),
              hysteresisDB.isFinite, Self.hysteresisRange.contains(hysteresisDB) else {
            throw DynamicsConfigurationError.invalidPauseGate
        }
    }
}

enum OversamplingFactor: Int, CaseIterable, Identifiable, Codable, Sendable {
    case one = 1
    case two = 2
    case four = 4

    var id: Int { rawValue }
    var displayName: String { "\(rawValue)×" }

    var cType: N60OversamplingFactor {
        switch self {
        case .one: return N60OversamplingFactor1x
        case .two: return N60OversamplingFactor2x
        case .four: return N60OversamplingFactor4x
        }
    }
}

enum SoftClipperCurve: String, CaseIterable, Identifiable, Codable, Sendable {
    case quadratic
    case cubic
    case sine
    case asymmetricTube

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .quadratic: return "Quadratic"
        case .cubic: return "Cubic"
        case .sine: return "Sine"
        case .asymmetricTube: return "Asymmetric Tube"
        }
    }

    var cType: N60ClipperCurveType {
        switch self {
        case .quadratic: return N60ClipperCurveQuadratic
        case .cubic: return N60ClipperCurveCubic
        case .sine: return N60ClipperCurveSine
        case .asymmetricTube: return N60ClipperCurveAsymmetricTube
        }
    }
}

struct SoftClipperConfiguration: Equatable, Codable, Sendable {
    static let driveRange = 0.0...12.0
    static let thresholdRange = -6.0...0.0
    static let kneeRange = 0.0...1.0
    static let asymmetryTrimRange = -3.0...3.0

    var enabled = false
    var driveDB = 0.0
    var thresholdDB = -1.5
    var kneeSmooth = 0.5
    var curve: SoftClipperCurve = .quadratic
    var autoCompensateGain = true
    var asymmetryTrimDB = 0.0

    func validate() throws {
        guard driveDB.isFinite, Self.driveRange.contains(driveDB),
              thresholdDB.isFinite, Self.thresholdRange.contains(thresholdDB),
              kneeSmooth.isFinite, Self.kneeRange.contains(kneeSmooth),
              asymmetryTrimDB.isFinite, Self.asymmetryTrimRange.contains(asymmetryTrimDB) else {
            throw DynamicsConfigurationError.invalidSoftClipper
        }
    }
}

struct LimiterConfiguration: Equatable, Codable, Sendable {
    static let ceilingRange = -20.0...0.0
    static let attackRange = 0.1...50.0
    static let releaseRange = 5.0...500.0
    static let lookAheadRange = 0.0...20.0

    // Deliberately disabled by default during the commercial rewrite. Presets can
    // opt in explicitly rather than introducing hidden limiting at first launch.
    var enabled = false
    var ceilingDB = -0.2
    var attackMs = 0.1
    var releaseMs = 20.0
    var lookAheadMs = 2.0
    // True preserves the accepted PR27 behavior: limiter reconstruction is 4x.
    var truePeakGuardEnabled = true
    /// E33 S14 (behind `e33.page-enhancements`): programme-dependent release. nil (absent in an older profile) and false are
    /// off, which keeps the fixed `releaseMs`. On, the core ignores `releaseMs` and follows how long gain reduction has been held.
    var autoRelease: Bool?

    var isAutoRelease: Bool { autoRelease == true }

    func validate() throws {
        guard ceilingDB.isFinite, Self.ceilingRange.contains(ceilingDB),
              attackMs.isFinite, Self.attackRange.contains(attackMs),
              releaseMs.isFinite, Self.releaseRange.contains(releaseMs),
              lookAheadMs.isFinite, Self.lookAheadRange.contains(lookAheadMs) else {
            throw DynamicsConfigurationError.invalidLimiter
        }
    }
}

enum GainRiderSpeed: String, CaseIterable, Identifiable, Codable, Sendable {
    case fast
    case medium
    case slow
    var id: String { rawValue }
    var displayName: String { rawValue.capitalized }
    var cType: N60GainRiderSpeed {
        switch self {
        case .fast: return N60GainRiderSpeedFast
        case .medium: return N60GainRiderSpeedMedium
        case .slow: return N60GainRiderSpeedSlow
        }
    }
}

struct GainRiderConfiguration: Equatable, Codable, Sendable {
    static let targetRange = 0.5...6.0
    static let maxReductionRange = 3.0...12.0
    var enabled = false
    var targetGainReductionDB = 3.0
    var maxReductionDB = 6.0
    var speed: GainRiderSpeed = .medium

    func validate() throws {
        guard targetGainReductionDB.isFinite, Self.targetRange.contains(targetGainReductionDB),
              maxReductionDB.isFinite, Self.maxReductionRange.contains(maxReductionDB) else {
            throw DynamicsConfigurationError.invalidGainRider
        }
    }
}

struct AutomaticHeadroomConfiguration: Equatable, Codable, Sendable {
    static let maxAttenuationRange = 3.0...24.0
    // Disabled by default in the commercial validation build so accepted PR25–32
    // listening baselines are not silently attenuated; production presets can opt in.
    var enabled = false
    var maxAttenuationDB = 12.0

    func validate() throws {
        guard maxAttenuationDB.isFinite, Self.maxAttenuationRange.contains(maxAttenuationDB) else {
            throw DynamicsConfigurationError.invalidAutomaticHeadroom
        }
    }
}

extension DynamicsConfiguration {
    /// True when any dynamics/protection stage would change the signal.
    /// Oversampling only affects enabled stages, so it is not checked alone.
    var hasActiveProcessing: Bool {
        stereoMode != .stereo
            || stereoWidener.enabled
            || dcOffsetFilter.enabled
            || infrasonicFilter.enabled
            || mainsNotch.enabled
            || spectralDenoiser.enabled
            || loudnessMatch.enabled
            || loudnessContour.enabled
            || deHarsh.enabled
            || dialogueRelativeLeveler.enabled
            || dynamicEQ.enabled
            || deEsser.enabled
            || multibandCompressor.enabled
            || compressor.enabled
            || expander.enabled
            || softClipper.enabled
            || limiter.enabled
            || gainRider.enabled
            || automaticHeadroom.enabled
            || pauseGate.enabled
            || DynamicsRestoreConfiguration.isWanted(self)
    }
}

struct DynamicsConfiguration: Equatable, Codable, Sendable {
    var stereoMode: StereoProcessingMode = .stereo
    var stereoWidener = StereoWidenerConfiguration()
    var dcOffsetFilter = DCOffsetFilterConfiguration()
    var infrasonicFilter = InfrasonicFilterConfiguration()
    var mainsNotch = MainsNotchConfiguration()
    var spectralDenoiser = SpectralDenoiserConfiguration()
    var loudnessMatch = LoudnessMatchConfiguration()
    var loudnessContour = LoudnessContourConfiguration()
    var deHarsh = DeHarshConfiguration()
    var dialogueRelativeLeveler = DialogueRelativeLevelerConfiguration()
    var dynamicEQ = DynamicEQConfiguration()
    var deEsser = DeEsserConfiguration()
    var multibandCompressor = MultibandCompressorConfiguration()
    var compressor = CompressorConfiguration()
    var expander = ExpanderConfiguration()
    var softClipper = SoftClipperConfiguration()
    var limiter = LimiterConfiguration()
    var gainRider = GainRiderConfiguration()
    var automaticHeadroom = AutomaticHeadroomConfiguration()
    var oversampling: OversamplingFactor = .one
    var pauseGate = PauseGateConfiguration()
    /// E9 S5b: the "Independent per output" switch and the per-output ceiling and on/off overrides. nil is the defaults (and
    /// an old saved configuration without the key). Only used with `e9.output-protection`; it never reaches the DSP snapshot.
    var outputProtection: OutputProtectionSettings?
    /// E38 S14: Transients & Contrast (`e38.dynamics-restore`). nil is the defaults, off (and an old saved configuration without
    /// the key); use `dynamicsRestore`. Swift only: it never reaches the DSP snapshot, the translator adds its stage.
    var dynamicsRestoreStored: DynamicsRestoreConfiguration?

    /// Builds the dynamics snapshot in place (E23 G114: the graph publish fills the heap snapshot's field directly, so
    /// no copy of this struct sits on a worker stack). On a throw `snapshot` is partly written; discard it.
    func makeSnapshot(sampleRate: Double, into snapshot: inout N60DynamicsSnapshot) throws {
        try stereoWidener.validate()
        try infrasonicFilter.validate()
        try mainsNotch.validate()
        try spectralDenoiser.validate(sampleRate: sampleRate)
        try loudnessMatch.validate()
        try loudnessContour.validate()
        try deHarsh.validate(sampleRate: sampleRate)
        try dialogueRelativeLeveler.validate(sampleRate: sampleRate)
        try dynamicEQ.validate(sampleRate: sampleRate)
        try deEsser.validate()
        try multibandCompressor.validate()
        try compressor.validate()
        try expander.validate()
        try pauseGate.validate()
        try dynamicsRestoreStored?.validate(sampleRate: sampleRate)

        N60DynamicsSnapshotInitBypassed(&snapshot, sampleRate)
        guard N60DynamicsSnapshotSetStereoMode(&snapshot, stereoMode.cType) else { throw DynamicsConfigurationError.invalidStereoWidener }
        guard N60DynamicsSnapshotSetStereoWidener(
            &snapshot,
            sampleRate,
            stereoWidener.enabled,
            stereoWidener.monoLowBand,
            stereoWidener.lowMidFrequencyHz,
            stereoWidener.midHighFrequencyHz,
            Float(stereoWidener.lowWidth),
            Float(stereoWidener.midWidth),
            Float(stereoWidener.highWidth)
        ) else { throw DynamicsConfigurationError.invalidStereoWidener }
        guard N60DynamicsSnapshotSetDCOffsetFilter(&snapshot, sampleRate, dcOffsetFilter.enabled) else { throw DynamicsConfigurationError.invalidDCOffsetFilter }
        guard N60DynamicsSnapshotSetInfrasonicFilter(&snapshot, sampleRate, infrasonicFilter.enabled, infrasonicFilter.cutoffHz, infrasonicFilter.slope.cType) else { throw DynamicsConfigurationError.invalidInfrasonicFilter }
        let mainsDepths = mainsNotch.harmonicDepthsDB.map(Float.init)
        let mainsConfigured = mainsDepths.withUnsafeBufferPointer { depths in
            N60DynamicsSnapshotSetMainsNotch(
                &snapshot,
                sampleRate,
                mainsNotch.enabled,
                mainsNotch.fundamentalHz,
                UInt32(mainsNotch.harmonicCount),
                Float(mainsNotch.q),
                depths.baseAddress!,
                UInt32(depths.count)
            )
        }
        guard mainsConfigured else { throw DynamicsConfigurationError.invalidMainsNotch }
        guard N60DynamicsSnapshotSetMainsHumDetector(
            &snapshot,
            sampleRate,
            mainsNotch.continuousTracking,
            mainsNotch.region.fundamentalHz
        ) else { throw DynamicsConfigurationError.invalidMainsHumDetector }
        guard N60DynamicsSnapshotSetSpectralDenoiserLegacyAdvanced(
    &snapshot,
    sampleRate,
    spectralDenoiser.enabled,
    spectralDenoiser.algorithmPreset.cType,
    spectralDenoiser.quality.cType,
    Float(spectralDenoiser.reductionAmount),
    Float(spectralDenoiser.thresholdDBFS),
    spectralDenoiser.protectedRangeEnabled,
    Float(spectralDenoiser.protectedLowHz),
    Float(spectralDenoiser.protectedHighHz),
    spectralDenoiser.profileRevision,
    spectralDenoiser.profileCommand.cType,
    spectralDenoiser.advancedTuningEnabled,
    Float(spectralDenoiser.minimumGain),
    Float(spectralDenoiser.attackMs),
    Float(spectralDenoiser.releaseMs)
) else { throw DynamicsConfigurationError.invalidSpectralDenoiser }
        guard N60DynamicsSnapshotSetLoudnessMatch(
            &snapshot,
            sampleRate,
            loudnessMatch.enabled,
            loudnessMatch.dialogueGateEnabled,
            Float(loudnessMatch.targetLUFS),
            Float(loudnessMatch.maxCorrectionDB),
            Float(loudnessMatch.attackSeconds),
            Float(loudnessMatch.releaseSeconds)
        ) else { throw DynamicsConfigurationError.invalidLoudnessMatch }
        guard N60DynamicsSnapshotSetPerBandLoudness(
            &snapshot, sampleRate, loudnessContour.enabled, Float(loudnessContour.strength),
            Float(loudnessContour.referencePhons), Float(loudnessContour.maxBoostDB),
            Float(loudnessContour.maxCutDB), loudnessContour.renderedLevelSource.cType
        ) else { throw DynamicsConfigurationError.invalidLoudnessContour }
        if loudnessContour.renderedLevelSource == .calibrated, let seatLevel = loudnessContour.calibratedSeatLevelDB {
            guard N60DynamicsSnapshotSetCalibratedLoudnessLevel(&snapshot, Float(seatLevel)) else {
                throw DynamicsConfigurationError.invalidLoudnessContour
            }
        }
        if loudnessContour.renderedLevelSource == .systemVolume, let later = loudnessContour.laterVolumeDB {
            guard N60DynamicsSnapshotSetLaterVolume(&snapshot, Float(n60_measure_volume_contour_gain(1, later))) else {
                throw DynamicsConfigurationError.invalidLoudnessContour
            }
        }
        guard N60DynamicsSnapshotSetDeHarsh(
            &snapshot, sampleRate, deHarsh.enabled, Float(deHarsh.amountDB), deHarsh.frequencyHz
        ) else { throw DynamicsConfigurationError.invalidDeHarsh }
        guard N60DynamicsSnapshotSetDialogueLeveler(
            &snapshot,
            sampleRate,
            dialogueRelativeLeveler.enabled,
            dialogueRelativeLeveler.bandLowHz,
            dialogueRelativeLeveler.bandHighHz,
            Float(dialogueRelativeLeveler.targetGapDB),
            Float(dialogueRelativeLeveler.boostRatio),
            Float(dialogueRelativeLeveler.maxBoostDB),
            Float(dialogueRelativeLeveler.detectorWindowMs),
            Float(dialogueRelativeLeveler.attackMs),
            Float(dialogueRelativeLeveler.releaseMs),
            Float(dialogueRelativeLeveler.programGateThresholdDB),
            dialogueRelativeLeveler.voiceGate.enabled,
            Float(dialogueRelativeLeveler.voiceGate.modulationCenterHz),
            Float(dialogueRelativeLeveler.voiceGate.modulationBandwidthHz),
            Float(dialogueRelativeLeveler.voiceGate.envelopeWindowMs),
            Float(dialogueRelativeLeveler.voiceGate.measurementWindowMs),
            Float(dialogueRelativeLeveler.voiceGate.confidenceFloorIndex),
            Float(dialogueRelativeLeveler.voiceGate.confidenceCeilingIndex),
            Float(dialogueRelativeLeveler.voiceGate.minConfidence)
        ) else { throw DynamicsConfigurationError.invalidDialogueLeveler }
        guard N60DynamicsSnapshotSetDynamicEQEnabled(&snapshot, dynamicEQ.enabled) else {
            throw DynamicsConfigurationError.invalidDynamicEQ
        }
        for (index, band) in dynamicEQ.bands.enumerated() {
            guard N60DynamicsSnapshotSetDynamicEQBand(
                &snapshot,
                sampleRate,
                UInt32(index),
                band.enabled,
                band.frequencyHz,
                Float(band.q),
                Float(band.staticGainDB),
                Float(band.thresholdDB),
                Float(band.ratio),
                Float(band.rangeDB),
                Float(band.attackMs),
                Float(band.releaseMs),
                band.direction.cType,
                Float(band.boostThresholdDB),
                Float(band.boostRatio),
                Float(band.maxBoostDB),
                band.detectorMode.cType,
                Float(band.rmsWindowMs)
            ) else { throw DynamicsConfigurationError.invalidDynamicEQ }
        }
        guard N60DynamicsSnapshotSetDeEsserAdvanced(
            &snapshot,
            sampleRate,
            deEsser.enabled,
            deEsser.frequencyHz,
            Float(deEsser.thresholdDB),
            Float(deEsser.ratio),
            Float(deEsser.rangeDB),
            Float(deEsser.detectionQ),
            Float(deEsser.attackMs),
            Float(deEsser.releaseMs),
            deEsser.dynamicEQMode
        ) else { throw DynamicsConfigurationError.invalidDeEsser }
        let mapped = multibandCompressor.kernelMapped()
        guard N60DynamicsSnapshotSetMultibandCompressorAdvanced(
            &snapshot,
            sampleRate,
            mapped.enabled,
            mapped.lowMidFrequencyHz,
            mapped.midHighFrequencyHz,
            mapped.lowMidSlope.cType,
            mapped.midHighSlope.cType,
            Float(mapped.lowThresholdDB), Float(mapped.midThresholdDB), Float(mapped.highThresholdDB),
            Float(mapped.lowRatio), Float(mapped.midRatio), Float(mapped.highRatio),
            Float(mapped.lowAttackMs), Float(mapped.midAttackMs), Float(mapped.highAttackMs),
            Float(mapped.lowReleaseMs), Float(mapped.midReleaseMs), Float(mapped.highReleaseMs),
            Float(mapped.lowKneeDB), Float(mapped.midKneeDB), Float(mapped.highKneeDB),
            Float(mapped.lowSidechainHighPassHz), Float(mapped.midSidechainHighPassHz), Float(mapped.highSidechainHighPassHz),
            Float(mapped.lowMakeupGainDB), Float(mapped.midMakeupGainDB), Float(mapped.highMakeupGainDB)
        ) else { throw DynamicsConfigurationError.invalidMultibandCompressor }
        guard N60DynamicsSnapshotSetCompressorAdvanced(
            &snapshot,
            sampleRate,
            compressor.enabled,
            Float(compressor.thresholdDB),
            Float(compressor.ratio),
            Float(compressor.kneeWidthDB),
            Float(compressor.attackMs),
            Float(compressor.releaseMs),
            Float(compressor.makeupGainDB),
            compressor.topology.cType,
            compressor.programDependentRelease,
            Float(compressor.sidechainHighPassHz)
        ) else { throw DynamicsConfigurationError.invalidCompressor }
        guard N60DynamicsSnapshotSetExpander(
            &snapshot,
            sampleRate,
            expander.enabled,
            Float(expander.thresholdDB),
            Float(expander.ratio),
            Float(expander.rangeDB),
            Float(expander.attackMs),
            Float(expander.releaseMs)
        ) else { throw DynamicsConfigurationError.invalidExpander }
        guard N60DynamicsSnapshotSetPauseGate(
            &snapshot,
            sampleRate,
            pauseGate.enabled,
            Float(pauseGate.thresholdDBFS),
            Float(pauseGate.holdMs),
            Float(pauseGate.attackMs),
            Float(pauseGate.releaseMs),
            Float(pauseGate.hysteresisDB)
        ) else { throw DynamicsConfigurationError.invalidPauseGate }
    }

    func makeProtectionSnapshot(sampleRate: Double) throws -> N60ProtectionSnapshot {
        try softClipper.validate()
        try limiter.validate()
        try gainRider.validate()
        try automaticHeadroom.validate()
        guard sampleRate.isFinite, sampleRate > 0, sampleRate <= N60_PROTECTION_MAX_SAMPLE_RATE else {
            throw DynamicsConfigurationError.invalidOversampling
        }

        var snapshot = N60ProtectionSnapshotMakeBypassed(sampleRate)
        guard N60ProtectionSnapshotSetOversamplingFactor(&snapshot, oversampling.cType) else {
            throw DynamicsConfigurationError.invalidOversampling
        }
        guard N60ProtectionSnapshotSetSoftClipperAdvanced(
            &snapshot,
            softClipper.enabled,
            Float(softClipper.driveDB),
            Float(softClipper.thresholdDB),
            Float(softClipper.kneeSmooth),
            softClipper.curve.cType,
            softClipper.autoCompensateGain,
            Float(softClipper.asymmetryTrimDB)
        ) else { throw DynamicsConfigurationError.invalidSoftClipper }
        guard N60ProtectionSnapshotSetLimiterAdvanced(
            &snapshot,
            limiter.enabled,
            Float(limiter.ceilingDB),
            Float(limiter.attackMs),
            Float(limiter.releaseMs),
            Float(limiter.lookAheadMs),
            limiter.truePeakGuardEnabled
        ) else { throw DynamicsConfigurationError.invalidLimiter }
        // E33 S14: the switch only takes effect with `e33.page-enhancements`; a stored value is otherwise ignored.
        guard N60ProtectionSnapshotSetLimiterAutoRelease(
            &snapshot, limiter.isAutoRelease && LimiterAutoRelease.isAvailable
        ) else { throw DynamicsConfigurationError.invalidLimiter }
        guard N60ProtectionSnapshotSetGainRider(
            &snapshot,
            gainRider.enabled,
            Float(gainRider.targetGainReductionDB),
            Float(gainRider.maxReductionDB),
            gainRider.speed.cType
        ) else { throw DynamicsConfigurationError.invalidGainRider }
        return snapshot
    }
}