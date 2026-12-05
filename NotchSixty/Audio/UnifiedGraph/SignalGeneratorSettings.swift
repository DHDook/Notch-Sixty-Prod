import Foundation

/// E11 S7: the measurement signal generator's settings and their mapping onto the core GENERATOR stage
/// (`n60/graph.h`, "Generator (ABI v14)"). Pure value type; Swift decides, the core only sees the parameters.
struct SignalGeneratorSettings: Equatable, Sendable {
    enum Kind: Int, CaseIterable, Sendable {
        case white = 0, pink, bandLimitedPink, sine, periodicPink
        /// E10 S8: one synchronised exponential sweep from `lowHz` to `highHz` over `periodFrames` frames (ABI v16).
        case sweep
        /// E38 S1 (graph ABI v56): periodic pink with the band edges `lowHz` and `highHz` (4th-order zero-phase) and period
        /// `periodFrames`. The moving-microphone average's excitation, and what the card's Periodic pink plays.
        case periodicBandPink
        /// E38 S1 / Q8 (graph ABI v56): seeded table white with the same low edge and an 8th-order high edge (G2), at
        /// least 2 s long. What the card's White plays.
        case bandWhite
    }

    /// Safety defaults (design note 8): -20 dBFS RMS, ceiling -6, 10 minute auto-stop.
    static let defaultLevelDB = -20.0
    static let hardCeilingDB = -6.0
    static let maxAutoStopSeconds = 600.0
    static let rampSeconds = 0.1

    var kind: Kind = .pink
    var levelDB = SignalGeneratorSettings.defaultLevelDB
    var ceilingDB = SignalGeneratorSettings.hardCeilingDB
    var sineHz = 1000.0
    var lowHz = 20.0
    var highHz = 20_000.0
    var periodFrames = 65_536
    var seed = 1
    var muteOtherAudio = true
    var autoStopSeconds = SignalGeneratorSettings.maxAutoStopSeconds
    /// The generator never keeps running across an output-device change.
    var stopOnOutputChange = true
    /// E38 S1 (G1): cap `highHz` at 0.45 x the device rate when the stage is built, so a 20 kHz band edge stays valid at
    /// 44.1 kHz. The band kinds of E38 always cap; existing callers of `.bandLimitedPink` keep their exact edges unless
    /// they set this.
    var capsHighEdgeAtRate = false

    /// E38 S1 (G1, Q8): the card's noise band, 10 Hz to 20 kHz (capped at 0.45 fs), so no card noise puts energy above
    /// 20 kHz at any device rate.
    static let cardBandLowHz = 10.0
    static let cardBandHighHz = 20_000.0

    /// IEC 61260 band centres: `bandFraction` 1 is octave, 3 is third-octave. Edges sit at centre / 2^(1/2n), centre * 2^(1/2n).
    static func bandEdges(centerHz: Double, bandFraction: Int) -> (low: Double, high: Double) {
        let half = pow(2.0, 1.0 / (2.0 * Double(max(bandFraction, 1))))
        return (centerHz / half, centerHz * half)
    }

    mutating func selectBand(centerHz: Double, bandFraction: Int) {
        let edges = Self.bandEdges(centerHz: centerHz, bandFraction: bandFraction)
        kind = .bandLimitedPink
        lowHz = edges.low
        highHz = edges.high
    }

    /// Level after the ceiling clamp, never above -6 dBFS.
    var effectiveLevelDB: Double {
        min(levelDB, min(ceilingDB, Self.hardCeilingDB))
    }

    /// E38 S1 (G1, Q8): what the Signal generator card plays for its choice. White becomes the band-limited table white,
    /// Pink the band-limited pink and Periodic pink the periodic band pink, each 10 Hz to 20 kHz with the top capped at
    /// 0.45 fs. Band-limited pink and Sine are unchanged.
    var cardPlayback: SignalGeneratorSettings {
        var played = self
        switch kind {
        case .white: played.kind = .bandWhite
        case .pink: played.kind = .bandLimitedPink
        case .periodicPink: played.kind = .periodicBandPink
        default: return self
        }
        played.lowHz = Self.cardBandLowHz
        played.highHz = Self.cardBandHighHz
        played.capsHighEdgeAtRate = true
        return played
    }

    /// The high edge the stage gets at `sampleRate`: capped at 0.45 fs (rounded down to a whole hertz, which a Float
    /// holds exactly) for the E38 band kinds and when `capsHighEdgeAtRate` is set.
    func stageHighHz(sampleRate: Double) -> Double {
        let caps = capsHighEdgeAtRate || kind == .periodicBandPink || kind == .bandWhite
        return caps ? min(highHz, (0.45 * sampleRate).rounded(.down)) : highHz
    }

    /// The core stage parameters (11 floats), or nil when the settings cannot form a valid stage at `sampleRate`.
    func stageParams(active: Bool, sampleRate: Double) -> [Float]? {
        let nyquistLimit = 0.45 * sampleRate
        let highHz = stageHighHz(sampleRate: sampleRate)
        guard levelDB >= -120, levelDB <= 0, ceilingDB >= -60, ceilingDB <= Self.hardCeilingDB,
              autoStopSeconds >= 0.001, autoStopSeconds <= Self.maxAutoStopSeconds,
              seed >= 0, seed <= 16_777_216 else { return nil }
        switch kind {
        case .sine:
            guard sineHz >= 1, sineHz <= nyquistLimit else { return nil }
        case .bandLimitedPink, .bandWhite:
            guard lowHz >= 10, highHz <= nyquistLimit, highHz >= 1.05 * lowHz else { return nil }
        case .periodicBandPink:
            guard lowHz >= 10, highHz <= nyquistLimit, highHz >= 1.05 * lowHz,
                  periodFrames >= 256, periodFrames <= 1_048_576, periodFrames & (periodFrames - 1) == 0 else { return nil }
        case .periodicPink:
            guard periodFrames >= 256, periodFrames <= 1_048_576,
                  periodFrames & (periodFrames - 1) == 0 else { return nil }
        case .sweep:
            let seconds = Double(periodFrames) / sampleRate
            guard lowHz >= 1, highHz <= nyquistLimit, highHz >= 2 * lowHz, periodFrames <= 16_777_216,
                  seconds >= 0.5, seconds <= 60 else { return nil }
        case .white, .pink:
            break
        }
        return [
            Float(kind.rawValue), Float(levelDB), Float(ceilingDB), Float(sineHz), Float(lowHz), Float(highHz),
            Float(periodFrames), Float(seed), muteOtherAudio ? 1 : 0, active ? 1 : 0, Float(autoStopSeconds),
        ]
    }
}

extension SignalGeneratorSettings {
    /// E19 S12c (graph ABI v48): the 13-value cued sweep block, or nil for any other kind or an unusable block. `solo` is 0
    /// (every mask lane) or the 1-based position of the one mask lane that plays; `cue` is an integer 0...16_777_216 and each
    /// change starts the sweep. With `active` set and no cue change the mask lanes play exact silence (programme replaced).
    func cuedStageParams(active: Bool, sampleRate: Double, solo: Int, cue: Int) -> [Float]? {
        guard kind == .sweep, solo >= 0, solo <= 64, cue >= 0, cue <= 16_777_216,
              var params = stageParams(active: active, sampleRate: sampleRate) else { return nil }
        params.append(Float(solo))
        params.append(Float(cue))
        return params
    }
}

/// E12 S4a: which program lanes a live generator plays on.
enum SignalGeneratorLaneSelection: Equatable, Sendable {
    /// One program lane (an index into the running layout).
    case lane(Int)
    /// Every program lane; the LFE lane only when `includeLFE` is true (never by default).
    case allProgram(includeLFE: Bool)
    /// E19 S12c: an explicit set of program lanes (the probe's source lanes).
    case lanes([Int])

    /// The lane bit mask for a layout of `laneCount` lanes with the LFE at `lfeLane`, or nil when it selects nothing.
    func mask(laneCount: Int, lfeLane: Int?) -> UInt64? {
        guard laneCount > 0, laneCount <= 64 else { return nil }
        switch self {
        case .lane(let index):
            guard index >= 0, index < laneCount else { return nil }
            return UInt64(1) << UInt64(index)
        case .lanes(let indices):
            guard !indices.isEmpty, indices.allSatisfy({ $0 >= 0 && $0 < laneCount }) else { return nil }
            return indices.reduce(UInt64(0)) { $0 | (UInt64(1) << UInt64($1)) }
        case .allProgram(let includeLFE):
            var mask = laneCount == 64 ? UInt64.max : (UInt64(1) << UInt64(laneCount)) - 1
            if !includeLFE, let lfeLane, lfeLane >= 0, lfeLane < laneCount { mask &= ~(UInt64(1) << UInt64(lfeLane)) }
            return mask == 0 ? nil : mask
        }
    }
}
