import Foundation

// E25 S1: the system arrangement model. Output channels (what the DAC exposes) and the speaker arrangement (what the
// listener has) are separate concepts, so a 5.1 system on one two-channel DAC is expressible. Pure value types: no Core
// Audio, no engine access, safe off the realtime thread, and rate-free (delays are never stored here).

/// The devices the arrangement plays through, and how many of each one's output channels are used. E39 S1: backed by an
/// `OutputGroup`; a single device is a group of one. `deviceUID`, `detectedChannelCount` and `channelsInUse` read and
/// write the leader, so every single-device caller is unchanged. Stored JSON keeps the pre-E39 keys for the leader and
/// adds `members` and `leaderUID` only for a group of more than one device, so a single-device arrangement round-trips
/// byte-identical and an older build still reads the leader.
struct SystemOutputs: Codable, Equatable, Sendable {
    var group: OutputGroup

    init(deviceUID: String, detectedChannelCount: Int, channelsInUse: Int) {
        group = OutputGroup(single: OutputGroupMember(
            deviceUID: deviceUID, detectedChannelCount: detectedChannelCount, channelsInUse: channelsInUse))
    }

    init(group: OutputGroup) {
        self.group = group
    }

    /// The leader's UID (the only device of a group of one).
    var deviceUID: String {
        get { group.leaderUID }
        set {
            if let index = leaderIndex { group.members[index].deviceUID = newValue }
            group.leaderUID = newValue
        }
    }

    /// What the leader reports (0 when unknown). Editable down by the user, never up.
    var detectedChannelCount: Int {
        get { group.leader?.detectedChannelCount ?? 0 }
        set { if let index = leaderIndex { group.members[index].detectedChannelCount = newValue } }
    }

    /// The leader's channels in use.
    var channelsInUse: Int {
        get { group.leader?.channelsInUse ?? 0 }
        set { if let index = leaderIndex { group.members[index].channelsInUse = newValue } }
    }

    private var leaderIndex: Int? { group.members.firstIndex { $0.deviceUID == group.leaderUID } }

    private enum CodingKeys: String, CodingKey { case deviceUID, detectedChannelCount, channelsInUse, members, leaderUID }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let members = try c.decodeIfPresent([OutputGroupMember].self, forKey: .members) {
            group = OutputGroup(members: members, leaderUID: try c.decode(String.self, forKey: .leaderUID))
        } else {
            group = OutputGroup(single: OutputGroupMember(
                deviceUID: try c.decode(String.self, forKey: .deviceUID),
                detectedChannelCount: try c.decode(Int.self, forKey: .detectedChannelCount),
                channelsInUse: try c.decode(Int.self, forKey: .channelsInUse)))
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(deviceUID, forKey: .deviceUID)
        try c.encode(detectedChannelCount, forKey: .detectedChannelCount)
        try c.encode(channelsInUse, forKey: .channelsInUse)
        if !group.isSingleDevice {
            try c.encode(group.members, forKey: .members)
            try c.encode(group.leaderUID, forKey: .leaderUID)
        }
    }
}

/// How low frequencies reach the subwoofer or the mains.
enum BassHandling: String, Codable, CaseIterable, Sendable {
    /// No bass management: every speaker plays full range.
    case fullRange
    /// DSP crossover to one to eight physical sub outputs (needs a third output or more).
    case dspToSubOutputs
    /// Mono bass on the pair: the low band of L+R is shared by both mains. Runs on the stereo session.
    case dspMonoToMains
    /// A receiver sets the sub's level, delay and crossover; the app sees only the feeds.
    case downstreamReceiver
    /// A powered sub's own crossover sits downstream of the two feeds.
    case downstreamSubCrossover

    var isDownstream: Bool { self == .downstreamReceiver || self == .downstreamSubCrossover }
}

/// Where a speaker's signal comes from.
enum SpeakerFeedMapping: Codable, Equatable, Sendable {
    /// One physical output per speaker.
    case direct(PhysicalOutputEndpoint)
    /// The speaker is driven by a receiver from these feeds (zero-based output channels of the device).
    case viaDownstream([Int])

    private enum CodingKeys: String, CodingKey { case kind, endpoint, feeds }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "direct":
            self = .direct(try c.decode(PhysicalOutputEndpoint.self, forKey: .endpoint))
        case "viaDownstream":
            self = .viaDownstream(try c.decode([Int].self, forKey: .feeds))
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .kind, in: c, debugDescription: "unknown speaker feed mapping")
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .direct(let endpoint):
            try c.encode("direct", forKey: .kind)
            try c.encode(endpoint, forKey: .endpoint)
        case .viaDownstream(let feeds):
            try c.encode("viaDownstream", forKey: .kind)
            try c.encode(feeds, forKey: .feeds)
        }
    }
}

struct ArrangedSpeaker: Codable, Equatable, Sendable {
    var role: OutputProgramRole
    var feed: SpeakerFeedMapping
}

/// Which existing configuration realises a multi-output arrangement.
enum ArrangementRealisation: String, Codable, Sendable {
    /// An enabled Output Device Profile (the default, and what the wizard writes).
    case profile
    /// A speaker routing configuration (migrated profiles that already use one).
    case routing
}

struct SystemArrangement: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1
    static let maxSubwoofers = 8

    var schemaVersion: Int = SystemArrangement.currentSchemaVersion
    var outputs: SystemOutputs
    var layout: OutputProgramLayout
    var bass: BassHandling
    /// Physical sub count, including subs a receiver drives (downstream). 0 to 8.
    var subwooferCount: Int
    /// Physical outputs fed by the DSP, one per sub. Non-empty only for `.dspToSubOutputs`.
    var subOutputs: [PhysicalOutputEndpoint] = []
    var speakers: [ArrangedSpeaker]
    var realisation: ArrangementRealisation = .profile
    /// E25 S2: the mono-bass filter and per-speaker feed calibration of the two-channel session. nil keeps the
    /// standard Linkwitz-Riley 24 crossover and an identity feed.
    var stereoAlignment: StereoBassAlignment?
    /// E25 S7: fold a wider program (5.1, 7.1) to the two feeds. nil keeps today's behaviour (the player folds).
    var foldDown: ProgramFoldDown?
    /// E26 S1: how a receiver or powered sub handles bass downstream of the two feeds. Meaningful for classes D and E
    /// only; `.undeclared` refuses live Quiet Zone through a downstream sub. Additive: older files decode as undeclared.
    var receiverBass: ReceiverBass = .undeclared
    /// E35 S3: "3D sound from two speakers" (the crosstalk canceller). nil is off. Additive: older files decode as nil.
    var speaker3D: Speaker3DSettings?

    init(
        outputs: SystemOutputs,
        layout: OutputProgramLayout = .stereo,
        bass: BassHandling = .fullRange,
        subwooferCount: Int = 0,
        subOutputs: [PhysicalOutputEndpoint] = [],
        speakers: [ArrangedSpeaker] = [],
        realisation: ArrangementRealisation = .profile,
        stereoAlignment: StereoBassAlignment? = nil,
        foldDown: ProgramFoldDown? = nil,
        receiverBass: ReceiverBass = .undeclared,
        speaker3D: Speaker3DSettings? = nil
    ) {
        self.outputs = outputs
        self.layout = layout
        self.bass = bass
        self.subwooferCount = subwooferCount
        self.subOutputs = subOutputs
        self.speakers = speakers
        self.realisation = realisation
        self.stereoAlignment = stereoAlignment
        self.foldDown = foldDown
        self.receiverBass = receiverBass
        self.speaker3D = speaker3D
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let version = try c.decode(Int.self, forKey: .schemaVersion)
        guard version >= 1, version <= Self.currentSchemaVersion else {
            throw DecodingError.dataCorruptedError(
                forKey: .schemaVersion, in: c, debugDescription: "unsupported arrangement schema \(version)")
        }
        schemaVersion = version
        outputs = try c.decode(SystemOutputs.self, forKey: .outputs)
        layout = try c.decode(OutputProgramLayout.self, forKey: .layout)
        bass = try c.decode(BassHandling.self, forKey: .bass)
        subwooferCount = try c.decode(Int.self, forKey: .subwooferCount)
        subOutputs = try c.decodeIfPresent([PhysicalOutputEndpoint].self, forKey: .subOutputs) ?? []
        speakers = try c.decode([ArrangedSpeaker].self, forKey: .speakers)
        realisation = try c.decodeIfPresent(ArrangementRealisation.self, forKey: .realisation) ?? .profile
        stereoAlignment = try c.decodeIfPresent(StereoBassAlignment.self, forKey: .stereoAlignment)
        foldDown = try c.decodeIfPresent(ProgramFoldDown.self, forKey: .foldDown)
        receiverBass = try c.decodeIfPresent(ReceiverBass.self, forKey: .receiverBass) ?? .undeclared
        speaker3D = try c.decodeIfPresent(Speaker3DSettings.self, forKey: .speaker3D)
    }

    /// The five classes the capability matrix and the wizard speak in.
    enum Class: String, CaseIterable, Sendable {
        /// Direct multi-output: one output per speaker.
        case a
        /// Two channels, full range.
        case b
        /// Two channels, mono bass on the pair.
        case c
        /// Two channels plus downstream bass (a powered sub's crossover, or a receiver at 2.1).
        case d
        /// Two channels into a receiver driving a 5.x or 7.x arrangement.
        case e
    }

    var arrangementClass: Class {
        if outputs.group.totalChannelsInUse >= 3 { return .a }
        switch bass {
        case .dspMonoToMains: return .c
        case .downstreamReceiver, .downstreamSubCrossover:
            return layout.roles.filter { $0 != .lowFrequencyEffects }.count > 2 ? .e : .d
        case .fullRange, .dspToSubOutputs: return .b
        }
    }
}
// rules that turn them into core parameters; the stereo translator and the arrangement compiler consume them.

/// The crossover used when the DSP sends mono bass to the pair (`BassHandling.dspMonoToMains`). Any family at
/// 12, 24, 36 or 48 dB per octave. The default (Linkwitz-Riley 24) is what the legacy kernel runs.
struct MonoBassFilter: Codable, Equatable, Sendable {
    enum Family: String, Codable, CaseIterable, Sendable {
        case butterworth, bessel, linkwitzRiley

        /// The core's `N60_GRAPH_FILTER_*` value.
        var coreValue: Float {
            switch self {
            case .butterworth: return 0
            case .bessel: return 1
            case .linkwitzRiley: return 2
            }
        }
    }

    static let slopes = [12, 24, 36, 48]
    static let standard = MonoBassFilter()

    var family: Family = .linkwitzRiley
    var slopeDBPerOctave: Int = 24

    var order: Int { slopeDBPerOctave / 6 }
    var isValid: Bool { Self.slopes.contains(slopeDBPerOctave) }

    /// Linkwitz-Riley 24 or 48: the filter a stereo session uses when no mono-bass filter is set.
    var isStandardFilter: Bool { family == .linkwitzRiley && (slopeDBPerOctave == 24 || slopeDBPerOctave == 48) }

    /// Linkwitz-Riley orders 2 and 6 (12 and 36 dB per octave) sum flat only when the low-pass path is inverted.
    /// Butterworth and Bessel are not flat at the corner by design, and need no correction.
    var sumNeedsInversion: Bool { family == .linkwitzRiley && order % 4 == 2 }

    /// The `STEREO_CROSSOVER` trailer `[hp family, hp order, lp family, lp order]` (ABI v19).
    var trailer: [Float] { [family.coreValue, Float(order), family.coreValue, Float(order)] }
}

/// Trim, absolute delay and polarity for one speaker's feed, applied after all other processing.
struct SpeakerFeedCalibration: Codable, Equatable, Sendable {
    static let trimRangeDB = -20.0...20.0
    static let delayRangeMs = 0.0...50.0

    var trimDB: Double = 0
    var delayMs: Double = 0
    var polarityInverted = false

    var isIdentity: Bool { trimDB == 0 && delayMs == 0 && !polarityInverted }
    var isValid: Bool {
        trimDB.isFinite && delayMs.isFinite && Self.trimRangeDB.contains(trimDB) && Self.delayRangeMs.contains(delayMs)
    }
    var linearGain: Float { Float(n60_measure_db_to_gain(trimDB)) }
    func delayFrames(sampleRate: Double) -> Double { delayMs * 0.001 * sampleRate }
}

/// Everything E25 S2 adds to the stereo session. `nil` fields leave the session exactly as before.
struct StereoBassAlignment: Codable, Equatable, Sendable {
    var monoBassFilter: MonoBassFilter?
    var left = SpeakerFeedCalibration()
    var right = SpeakerFeedCalibration()

    var isStandard: Bool {
        (monoBassFilter ?? .standard).isStandardFilter && left.isIdentity && right.isIdentity
    }

    /// Why this cannot run, or nil. Checked before the alignment reaches the engine.
    var issue: StereoBassAlignmentIssue? {
        if let monoBassFilter, !monoBassFilter.isValid { return .invalidSlope(monoBassFilter.slopeDBPerOctave) }
        if !left.isValid || !right.isValid { return .calibrationOutOfRange }
        return nil
    }

}

enum StereoBassAlignmentIssue: Error, Equatable, Sendable, LocalizedError {
    case invalidSlope(Int)
    case calibrationOutOfRange

    var errorDescription: String? {
        switch self {
        case .invalidSlope(let slope):
            return "A mono-bass slope of \(slope) dB per octave is not supported; use 12, 24, 36 or 48."
        case .calibrationOutOfRange:
            return "Speaker trim must be within 20 dB and delay within 0 to 50 ms."
        }
    }
}
