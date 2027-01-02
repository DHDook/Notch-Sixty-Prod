import Foundation

// E8 S3: the speaker routing model. Pure value types: no Core Audio, no engine access, safe off the realtime thread.
// The compiler (`SpeakerRoutingCompiler`) turns this into a `UnifiedGraphConfiguration`; validation lives in
// `SpeakerRoutingValidation.swift`. Nothing here is wired to the live session yet (E8 S4).

/// A graph lane that feeds a speaker: a program lane of the layout, or a bass-managed subwoofer lane.
struct RoutingSource: Codable, Equatable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable { case program, sub }
    var kind: Kind
    var index: Int

    static func program(_ index: Int) -> RoutingSource { RoutingSource(kind: .program, index: index) }
    static func sub(_ index: Int) -> RoutingSource { RoutingSource(kind: .sub, index: index) }
}

/// One driver EQ section (types 0 to 7 of the core PEQ).
struct RoutingEQSection: Codable, Equatable, Sendable {
    var type: Int
    var frequencyHz: Double
    var gainDB: Double
    var q: Double
}

/// A per-way limiter (a PROTECTION stage on that way's lane).
struct RoutingLimiter: Codable, Equatable, Sendable {
    var ceilingDB: Double = -1
    var attackMilliseconds: Double = 1
    var releaseMilliseconds: Double = 100
    var lookAheadMilliseconds: Double = 1
    var truePeakGuard = false
    var oversampling = 1
}

/// E8 S13: a way's long-term power limit, a slow RMS limiter acting as a simple thermal guard (a THERMAL_LIMIT stage on
/// that way's lane). Off by default; suggested on for tweeters.
struct RoutingPowerLimit: Codable, Equatable, Sendable {
    static let levelRangeDB: ClosedRange<Double> = -60...0
    static let timeConstantRangeMilliseconds: ClosedRange<Double> = 100...30_000
    var levelDB: Double = -12
    var timeConstantMilliseconds: Double = 2_000

    var isValid: Bool {
        Self.levelRangeDB.contains(levelDB) && Self.timeConstantRangeMilliseconds.contains(timeConstantMilliseconds)
    }
}

/// How a way's crossover is realised. Linear-phase FIR arrives with E8 S7; until then it compiles as its IIR equivalent
/// and validation says so.
enum RoutingRealisation: String, Codable, Sendable {
    case iir
    case fir
    /// E38 S10 (I4): IIR crossovers plus the speaker's shared all-pass compensation C in each filtered way's DRIVER_FIR
    /// (`RoutedPhaseCompensation.swift`). Applies only when every filtered way of the speaker has it.
    case phaseCompensated
}

/// E8 B1: a way's measured near-field response (and an optional gated far-field capture above `mergeHz`), from which the
/// compiler designs the driver linearisation (minimum phase, or linear phase when the way is FIR). Optional and additive:
/// profiles saved without it decode unchanged, so the schema version stays.
struct RoutedWayLinearisation: Codable, Equatable, Sendable {
    var nearField: CrossoverCore.ResponseCapture
    var farField: CrossoverCore.ResponseCapture?
    var mergeHz: Double = 0
}

/// E8 S12: what a way drives. The role sets the default lowest safe frequency that validation holds the high-pass to
/// (behind `e8.active-commissioning`).
enum DriverRole: String, Codable, CaseIterable, Sendable {
    case subwoofer, woofer, midrange, tweeter, fullRange

    /// The lowest frequency the driver may be asked to play, from the role alone. nil means no limit.
    var defaultLowestSafeHz: Double? {
        switch self {
        case .tweeter: return 1_500
        case .midrange: return 200
        case .subwoofer, .woofer, .fullRange: return nil
        }
    }

    /// E8 S13: the ceiling (dBFS) of the per-way limiter a way with this role starts with. A tweeter has the least headroom.
    var defaultLimiterCeilingDB: Double {
        switch self {
        case .tweeter: return -12
        case .midrange: return -9
        case .woofer, .fullRange: return -6
        case .subwoofer: return -3
        }
    }

    var displayName: String {
        switch self {
        case .subwoofer: return "Subwoofer"
        case .woofer: return "Woofer"
        case .midrange: return "Midrange"
        case .tweeter: return "Tweeter"
        case .fullRange: return "Full range"
        }
    }
}

/// E8 S16 (G9): a way's Linkwitz transform. It cancels the driver's own high-pass pole pair (f0, Q0) and installs a target
/// pair (fp, Qp), for example to extend a sealed woofer's bass. The XOVER stage carries it (graph.h, parameters 8 to 12).
struct RoutingLinkwitz: Codable, Equatable, Sendable {
    static let qRange: ClosedRange<Double> = 0.1...20
    var f0Hz: Double = 60
    var q0: Double = 0.7
    var fpHz: Double = 40
    var qp: Double = 0.5

    /// Frequencies must sit in 1 Hz to 0.49 of the rate (the stage's live range); Q in 0.1 to 20.
    func isValid(sampleRate: Double) -> Bool {
        let top = 0.49 * sampleRate
        return [f0Hz, fpHz].allSatisfy { $0.isFinite && $0 >= 1 && $0 <= top }
            && [q0, qp].allSatisfy { $0.isFinite && Self.qRange.contains($0) }
    }
}

/// One driver: its physical output, its band-limiting filters and its per-driver processing.
struct RoutedWay: Identifiable, Codable, Equatable, Sendable {
    var id: UUID = UUID()
    var name: String = ""
    var endpoint: PhysicalOutputEndpoint
    /// nil means no filter (full range on that edge).
    var highPass: CrossoverCore.FilterSpec?
    var lowPass: CrossoverCore.FilterSpec?
    var realisation: RoutingRealisation = .iir
    var eq: [RoutingEQSection] = []
    var trimDB: Double = 0
    /// What the compiler accepts for `trimDB`.
    static let trimRangeDB: ClosedRange<Double> = -60...24
    var polarityInverted = false
    /// User delay for this driver, on top of the latency alignment the compiler adds.
    var delayMilliseconds: Double = 0
    var limiter: RoutingLimiter?
    /// nil means the driver is not linearised.
    var linearisation: RoutedWayLinearisation?
    /// E8 S12: additive, no schema bump. nil means no role is set and the role rules do not apply.
    var role: DriverRole?
    /// The lowest safe frequency the user chose over the role's default. nil means use the role's default.
    var lowestSafeHz: Double?
    /// True while the role was inferred (migration or load) and the user has not confirmed it yet.
    var roleInferred: Bool?
    /// E8 S13: true once the user switched the per-way limiter off, so the role default is not put back. Additive.
    var limiterDeclined: Bool?
    /// E36 S12: the old physical crossover's corner, where it is below the type's normal limit. It holds only while the
    /// type is unconfirmed, so a converted system keeps playing as before; it is never a limit the user chose.
    /// Additive: a profile saved without it decodes unchanged.
    var inheritedLowestSafeHz: Double?
    /// E36 S14 (G92): the old routing's Low, Mid or High output this lone way was rebuilt from. Its driver type is a
    /// guess the way cannot carry, so it is not taken for full range until the user names it. Additive.
    var rebuiltFromOutput: SpeakerOutputBus?
    /// E36 S14 (G88): the user entered the lowest safe frequency of a converted driver before naming its type, so it is
    /// this driver's figure and picking that type, or one with a looser limit, keeps it. Additive.
    var ownsLowestSafeHz: Bool?
    /// E8 S13: the long-term power limit; nil means none.
    var powerLimit: RoutingPowerLimit?
    /// E8 S16: the optional Linkwitz transform; nil means none. Additive, no schema bump.
    var linkwitz: RoutingLinkwitz?
    /// E8 S16 part 3 (G9): an imported FIR impulse response, played as the way's DRIVER_FIR after its crossover; nil means
    /// none. Cannot be combined with a linear-phase crossover or a linearisation (one FIR stage per way). Additive.
    var importedFIR: RoutingImportedFIR?

    /// The type's normal limit, or the one the user entered: what a suggestion or a confirmed driver goes by.
    var declaredLowestSafeHz: Double? { role == nil ? nil : (lowestSafeHz ?? role?.defaultLowestSafeHz) }

    /// The limit validation holds the high-pass to, nil when there is none.
    var effectiveLowestSafeHz: Double? {
        role != nil && roleInferred == true ? inheritedLowestSafeHz ?? declaredLowestSafeHz : declaredLowestSafeHz
    }

    /// Names the driver's type. A new type drops the old one's safe frequency; where the way still plays an old
    /// crossover's corner, one at least as strict as the new type's is kept, and so is a figure the user entered for a
    /// converted driver. That inherited corner never outlives this.
    mutating func confirmDriverType(as role: DriverRole) {
        let stricter = (lowestSafeHz ?? 0) >= (role.defaultLowestSafeHz ?? 0)
        // A figure entered under another type's guess is kept only if it is no looser than the picked type's limit.
        let keeps = (ownsLowestSafeHz == true && (self.role == role || stricter))
            || (inheritedLowestSafeHz != nil && stricter)
        if self.role != role && !keeps { lowestSafeHz = nil }
        self.role = role
        roleInferred = nil
        inheritedLowestSafeHz = nil
        rebuiltFromOutput = nil
        ownsLowestSafeHz = nil
    }

    /// Why a way still playing an old crossover's corner cannot be confirmed as `role`; nil when it can.
    func confirmationRefusal(as role: DriverRole) -> String? {
        guard inheritedLowestSafeHz != nil else { return nil }
        var way = self
        way.confirmDriverType(as: role)
        guard let safe = way.declaredLowestSafeHz else { return nil }
        let single = SpeakerRoutingConfiguration(
            speakers: [RoutedSpeaker(source: .program(0), ways: [way])])
        let problem: String
        if !SpeakerRoutingConfiguration.driverRoleErrors([way], label: { $0.name }).isEmpty {
            problem = "its crossover does not meet"
        } else if single.boostErrors(sampleRate: 384_000).contains(where: {
            if case .boostBelowSafe = $0 { return true }
            return false
        }) {
            problem = "an EQ boost reaches below"
        } else {
            return nil
        }
        return "Not confirmed: \(problem) the normal limit for a \(role.displayName.lowercased()) driver "
            + "(\(Int(safe.rounded())) Hz). It keeps playing as before. Raise the crossover, or enter the driver's own "
            + "lowest safe frequency from its data sheet in the routing editor on System > Speakers, then confirm."
    }
}

/// One speaker: a source and 1 to 8 ways.
struct RoutedSpeaker: Identifiable, Codable, Equatable, Sendable {
    static let maxWays = 8
    var id: UUID = UUID()
    var name: String = ""
    var source: RoutingSource
    var ways: [RoutedWay]
    /// E38 S10 (I4): the compensation weighting for phase-compensated ways (Q15). nil is Full. Additive, no schema bump.
    var phaseCompensation: CrossoverPhaseCompensation?
}

/// A raw matrix entry added on top of the ways, for sums and splits: `gain` x `source` goes to `output`. An output that
/// no way owns becomes a plain, unfiltered output lane.
struct RoutingMatrixEntry: Codable, Equatable, Sendable {
    var source: RoutingSource
    var output: PhysicalOutputEndpoint
    var gain: Double = 1
}

struct SpeakerRoutingConfiguration: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1
    /// Largest graph: program + sub + output lanes (`N60_GRAPH_MAX_CHANNELS`).
    static let maxGraphLanes = 64

    var schemaVersion: Int
    var enabled: Bool
    var speakers: [RoutedSpeaker]
    var matrix: [RoutingMatrixEntry]
    /// E8 S16 (G27): clock warnings the user has acknowledged, one key per speaker and device set (see
    /// `SpeakerRoutingEditorModel.clockKey`). Additive: a profile saved without it decodes unchanged. Never read by the
    /// compiler or the engine; a changed device set is a new key, so it asks again.
    var acknowledgedClockKeys: [String] = []
    /// E39 S2 (G1): the output group of a routing-only system (no stored arrangement): its members and clock leader, so
    /// the leader can differ from the selected output and a device can be added before any way is wired to it. nil means
    /// the group is implied by the wired endpoints with the selected output as leader. Additive: a profile saved without
    /// it decodes unchanged, and an arrangement keeps its group in `SystemOutputs`. Never read by the compiler.
    var outputGroup: OutputGroup?
    /// E39 S6c (G25): what the group's stored calibration was designed from, as `calibrationSummary` is for one device's
    /// profile. Shown on the Room Treatment page; never read by the compiler, the engine or a route plan. Additive.
    var measuredCalibration: MultichannelCalibrationDeploymentSummary?
    /// E39 S6c (G23): the program layout the lanes of a wide routing belong to: `.program(n)` is `programLayout.roles[n]`,
    /// the LFE counted, as the graph numbers them. nil is stereo or the enabled device profile's layout. Additive; written
    /// only for a layout other than stereo.
    var programLayout: OutputProgramLayout?

    init(
        schemaVersion: Int = SpeakerRoutingConfiguration.currentSchemaVersion,
        enabled: Bool = true,
        speakers: [RoutedSpeaker] = [],
        matrix: [RoutingMatrixEntry] = [],
        acknowledgedClockKeys: [String] = []
    ) {
        self.acknowledgedClockKeys = acknowledgedClockKeys
        self.schemaVersion = schemaVersion
        self.enabled = enabled
        self.speakers = speakers
        self.matrix = matrix
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let version = try c.decode(Int.self, forKey: .schemaVersion)
        guard version >= 1, version <= Self.currentSchemaVersion else {
            throw DecodingError.dataCorruptedError(
                forKey: .schemaVersion, in: c, debugDescription: "unsupported routing schema \(version)")
        }
        schemaVersion = version
        enabled = try c.decode(Bool.self, forKey: .enabled)
        speakers = try c.decode([RoutedSpeaker].self, forKey: .speakers)
        matrix = try c.decodeIfPresent([RoutingMatrixEntry].self, forKey: .matrix) ?? []
        acknowledgedClockKeys = try c.decodeIfPresent([String].self, forKey: .acknowledgedClockKeys) ?? []
        outputGroup = try c.decodeIfPresent(OutputGroup.self, forKey: .outputGroup)
        // Only a label: one this build cannot read is dropped rather than losing the speakers.
        measuredCalibration = try? c.decodeIfPresent(
            MultichannelCalibrationDeploymentSummary.self, forKey: .measuredCalibration)
        programLayout = try c.decodeIfPresent(OutputProgramLayout.self, forKey: .programLayout)
    }

    var wayCount: Int { speakers.reduce(0) { $0 + $1.ways.count } }
}

// E39 S6c (G23): one numbering of the program lanes.
extension SpeakerRoutingConfiguration {
    /// The layout the lanes are played in: the routing's own, else an enabled device profile's, else stereo.
    func playedLayout(profile: OutputDeviceProfileConfiguration?) -> OutputProgramLayout {
        programLayout ?? (profile?.enabled == true ? profile?.programLayout : nil) ?? .stereo
    }

    /// A routing compiled from `layout` before the lanes were numbered with the LFE, in today's numbers. Those had no
    /// layout of their own and could not play, so only a stored one that names lanes past stereo is changed.
    func numberedWithLFE(
        in layout: OutputProgramLayout?, profile: OutputDeviceProfileConfiguration?
    ) -> SpeakerRoutingConfiguration {
        guard let layout, layout != .stereo, programLayout == nil, profile?.enabled != true, matrix.isEmpty else { return self }
        let lanes = layout.roles.indices.filter { layout.roles[$0] != .lowFrequencyEffects }
        let mains = speakers.filter { $0.source.kind == .program }
        guard Set(mains.map(\.source.index)) == Set(lanes.indices) else { return self }
        var next = self
        next.programLayout = layout
        for index in next.speakers.indices where next.speakers[index].source.kind == .program {
            next.speakers[index].source.index = lanes[next.speakers[index].source.index]
        }
        return next
    }
}

extension PlaybackSystemProfile {
    /// The stored routing in today's lane numbers (E39 S6c, G23).
    var numberingLanesWithLFE: PlaybackSystemProfile {
        var next = self
        next.state = state.numberingLanesWithLFE
        return next
    }
}

extension PlaybackSystemState {
    var numberingLanesWithLFE: PlaybackSystemState {
        var next = self
        next.speakerRouting = speakerRouting?.numberedWithLFE(in: systemArrangement?.layout, profile: outputDeviceProfile)
        return next
    }
}

extension SpeakerSetupState {
    var numberingLanesWithLFE: SpeakerSetupState {
        guard case .captured(let stored?) = routing else { return self }
        var next = self
        next.routing = .captured(stored.numberedWithLFE(
            in: (arrangement.value ?? nil)?.layout, profile: outputDeviceProfile.value ?? nil))
        return next
    }
}

/// The common cases. Each builds a configuration from physical endpoints; none reuses a legacy mode type.
enum SpeakerRoutingTemplate: CaseIterable, Identifiable, Sendable {
    /// Each main lane drives one full-range output; each sub lane drives one output.
    case mainsPlusSub
    /// Each main is a low way plus a high way split at one corner (Linkwitz-Riley order 4).
    case twoWay
    /// Each main is low, mid and high ways split at two corners.
    case threeWay
    /// E8 S16 (G11): each main is low, low-mid, high-mid and high ways split at three corners.
    case fourWay

    var id: Self { self }

    struct Main: Sendable {
        var lane: Int
        var name: String
        /// Low to high: one endpoint for mains + sub, two for 2-way, three for 3-way.
        var endpoints: [PhysicalOutputEndpoint]
    }

    var waysPerMain: Int {
        switch self {
        case .mainsPlusSub: return 1
        case .twoWay: return 2
        case .threeWay: return 3
        case .fourWay: return 4
        }
    }

    /// `crossoverHz` holds one corner per crossover (none, one or two), ascending. Returns nil on a mismatch.
    func build(
        mains: [Main],
        subs: [PhysicalOutputEndpoint] = [],
        crossoverHz: [Double] = [],
        family: CrossoverCore.Family = .linkwitzRiley,
        order: Int = 4
    ) -> SpeakerRoutingConfiguration? {
        guard family.orders.contains(order) else { return nil }
        guard crossoverHz.count == waysPerMain - 1,
              mains.allSatisfy({ $0.endpoints.count == waysPerMain }) else { return nil }
        func spec(_ hz: Double) -> CrossoverCore.FilterSpec {
            CrossoverCore.FilterSpec(family: family, order: order, cornerHz: hz)
        }
        var speakers: [RoutedSpeaker] = []
        for main in mains {
            let ways: [RoutedWay] = main.endpoints.enumerated().map { index, endpoint in
                RoutedWay(
                    name: waysPerMain == 1 ? main.name : "\(main.name) \(Self.wayNames(waysPerMain)[index])",
                    endpoint: endpoint,
                    highPass: index == 0 ? nil : spec(crossoverHz[index - 1]),
                    lowPass: index == waysPerMain - 1 ? nil : spec(crossoverHz[index]),
                    role: Self.roles(waysPerMain)[index])
            }
            speakers.append(RoutedSpeaker(name: main.name, source: .program(main.lane), ways: ways))
        }
        for (index, endpoint) in subs.enumerated() {
            speakers.append(RoutedSpeaker(
                name: "Sub \(index + 1)", source: .sub(index),
                ways: [RoutedWay(name: "Sub \(index + 1)", endpoint: endpoint, role: .subwoofer)]))
        }
        return SpeakerRoutingConfiguration(speakers: speakers)
    }

    /// E8 A1: the corners the picker uses for a fresh template (none, one or two, ascending).
    var defaultCrossoverHz: [Double] {
        switch self {
        case .mainsPlusSub: return []
        case .twoWay: return [2_000]
        case .threeWay: return [400, 3_000]
        case .fourWay: return [250, 1_000, 4_000]
        }
    }

    var displayName: String {
        switch self {
        case .mainsPlusSub: return "Mains + Sub"
        case .twoWay: return "2-way"
        case .threeWay: return "3-way"
        case .fourWay: return "4-way"
        }
    }

    /// The template a configuration still has the shape of, or nil for anything customised (a matrix, speakers with
    /// differing way counts, filters off the template layout). Trim, EQ, delay and filter choices do not change the shape.
    static func detect(_ configuration: SpeakerRoutingConfiguration) -> SpeakerRoutingTemplate? {
        guard configuration.matrix.isEmpty else { return nil }
        let mains = configuration.speakers.filter { $0.source.kind == .program }
        let subs = configuration.speakers.filter { $0.source.kind == .sub }
        guard let count = mains.first?.ways.count, (1...4).contains(count),
              mains.allSatisfy({ $0.ways.count == count }),
              subs.allSatisfy({ $0.ways.count == 1 && $0.ways[0].highPass == nil && $0.ways[0].lowPass == nil }),
              mains.count + subs.count == configuration.speakers.count else { return nil }
        for main in mains {
            for (index, way) in main.ways.enumerated() {
                if (way.highPass == nil) != (index == 0) { return nil }
                if (way.lowPass == nil) != (index == count - 1) { return nil }
            }
        }
        switch count {
        case 1: return .mainsPlusSub
        case 2: return .twoWay
        case 3: return .threeWay
        default: return .fourWay
        }
    }

    /// E8 S12: the roles a template gives its ways, low to high.
    private static func roles(_ count: Int) -> [DriverRole] {
        switch count {
        case 1: return [.fullRange]
        case 2: return [.woofer, .tweeter]
        case 3: return [.woofer, .midrange, .tweeter]
        default: return [.woofer, .midrange, .midrange, .tweeter]
        }
    }

    private static func wayNames(_ count: Int) -> [String] {
        switch count {
        case 2: return ["Low", "High"]
        case 3: return ["Low", "Mid", "High"]
        default: return ["Low", "Low mid", "High mid", "High"]
        }
    }
}

// E8 S4: the live plan for a routed session.
extension SpeakerRoutingConfiguration {
    /// Highest sub index used plus one (0 when no way or matrix entry reads a sub lane).
    var subwooferSourceCount: Int {
        let sources = speakers.map(\.source) + matrix.map(\.source)
        return (sources.filter { $0.kind == .sub }.map(\.index).max() ?? -1) + 1
    }

    /// Flattens `outputEndpoints` onto the selected output and any other devices they name: the selected output is
    /// the reference device and comes first, the rest follow in order of first use. Output lane `i` lands on the
    /// physical channel of the `i`-th endpoint. Throws `LiveNChannelTransportError.routingRefused` with the reason.
    func makeLivePlan(
        programLayout: OutputProgramLayout,
        availableDevices: [AudioOutputDevice],
        sampleRate: Double,
        selectedOutputUID: String,
        bassManagementEnabled: Bool,
        allowsSilentReference: Bool = false
    ) throws -> LiveNChannelOutputRoutePlan {
        let endpoints = outputEndpoints
        guard !endpoints.isEmpty else { throw LiveNChannelTransportError.routingRefused("The routing has no outputs.") }
        guard sampleRate.isFinite, sampleRate > 0 else { throw OutputDeviceProfileError.invalidSampleRate(sampleRate) }
        var orderedUIDs = [selectedOutputUID]
        for endpoint in endpoints where !orderedUIDs.contains(endpoint.deviceUID) { orderedUIDs.append(endpoint.deviceUID) }
        // E39 S6c (G26, G119): the clock leader of a group may drive no speaker; it then plays silence and gives the clock.
        // A single device that drives none is still refused.
        guard endpoints.contains(where: { $0.deviceUID == selectedOutputUID })
                || (allowsSilentReference && FeatureFlags.isEnabledProcessWide(.multiDAC)) else {
            throw OutputDeviceProfileError.selectedOutputNotRouted(selectedOutputUID)
        }
        let byUID = Dictionary(availableDevices.map { ($0.uid, $0) }, uniquingKeysWith: { first, _ in first })
        var offsets: [String: UInt32] = [:]
        var total: UInt64 = 0
        for uid in orderedUIDs {
            guard let device = byUID[uid] else { throw OutputDeviceProfileError.outputDeviceUnavailable(uid) }
            guard device.supports(sampleRate: sampleRate) else {
                throw OutputDeviceProfileError.sampleRateUnsupported(deviceUID: uid, sampleRate: sampleRate)
            }
            offsets[uid] = UInt32(total)
            total += UInt64(device.outputChannelCount)
            guard total <= UInt64(N60_LIVE_MAX_PHYSICAL_CHANNELS) else {
                throw OutputDeviceProfileError.physicalChannelCountOverflow
            }
        }
        var physical: [UInt32] = []
        for endpoint in endpoints {
            guard let device = byUID[endpoint.deviceUID], let offset = offsets[endpoint.deviceUID] else {
                throw OutputDeviceProfileError.outputDeviceUnavailable(endpoint.deviceUID)
            }
            guard endpoint.channelIndex < device.outputChannelCount else {
                throw OutputDeviceProfileError.outputChannelUnavailable(
                    deviceUID: endpoint.deviceUID, channelIndex: endpoint.channelIndex,
                    channelCount: device.outputChannelCount)
            }
            physical.append(offset + endpoint.channelIndex)
        }
        let subs = subwooferSourceCount
        // E28 S9: a lane carries a program role when a program-sourced speaker owns its endpoint (the ways of one speaker
        // sum back to that role); sub and matrix-only lanes carry none.
        let laneProgram: [UInt32] = endpoints.map { endpoint in
            for speaker in speakers where speaker.source.kind == .program
                && speaker.source.index >= 0 && speaker.source.index < programLayout.roles.count {
                if speaker.ways.contains(where: { $0.endpoint == endpoint }) { return UInt32(speaker.source.index) }
            }
            return UInt32.max
        }
        // E9 S10b: a lane is a sub feed when a sub-sourced speaker owns its endpoint.
        let laneIsSub: [Bool] = endpoints.map { endpoint in
            speakers.contains { $0.source.kind == .sub && $0.ways.contains { $0.endpoint == endpoint } }
        }
        let plan = LiveNChannelOutputRoutePlan(
            programLayout: programLayout,
            orderedDeviceUIDs: orderedUIDs,
            referenceDeviceUID: selectedOutputUID,
            physicalChannelCount: UInt32(total),
            programPhysicalChannels: [UInt32](repeating: UInt32.max, count: Int(N60_MAX_PROGRAM_CHANNELS)),
            subwooferPhysicalChannels: [UInt32](
                repeating: UInt32.max, count: SubwooferLimit.arrayCount(forSubwooferCount: subs)),
            subwooferCount: UInt32(subs),
            bassManagementEnabled: bassManagementEnabled,
            speakerCalibrations: [:],
            subwooferCalibrations: [PhysicalSubwooferCalibration?](repeating: nil, count: subs),
            routedOutputPhysicalChannels: physical,
            routedLaneProgramChannels: laneProgram,
            routedLaneIsSub: laneIsSub
        )
        _ = try plan.makeRealtimeOutputMap()
        return plan
    }
}
