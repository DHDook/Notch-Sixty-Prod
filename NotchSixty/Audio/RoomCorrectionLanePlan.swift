import Foundation

// E10 S4: rate-independent room-correction designs on any layout (design note 6).
//
// A design is stored as grid designs (one per lane, independent of sample rate). When a design is
// activated, and whenever the device rate changes, taps are synthesised for that rate here, on a
// control or worker thread, cached per rate, and handed to the graph as an immutable plan that is
// published through the normal snapshot path. Nothing here runs on an audio thread and the engine
// never reads a feature flag.
//
// Allocation: every call allocates (offline). Synchronisation: the cache holds one lock around
// dictionary access only; synthesis runs outside it. Latency: every lane of a plan reports one
// declared latency (the plan refuses mixed latencies). Sample rate: any rate the core supports,
// 44.1 to 384 kHz. Channels: up to N60_LAYOUT_MAX_CHANNELS lanes, sub lanes included (ROOM_FIR
// sits after bass management in the graph).

/// One lane's correction on the rate-independent grid.
struct RoomCorrectionLaneDesign: Equatable, Codable, Sendable {
    var lane: Int
    var grid: RoomCorrectionGridDesign
}

/// A design for a whole layout: one grid design per corrected lane.
struct RoomCorrectionMultiLaneDesign: Equatable, Codable, Sendable {
    var id: UUID
    var latencyMode: RoomCorrectionLatencyMode
    var laneCount: Int
    var lanes: [RoomCorrectionLaneDesign]
    /// E38 S4: what the design corrects. Records stored before it decode as `.levelAndTiming`, and a level-and-timing
    /// design encodes without the key, so its stored JSON is unchanged.
    var correctionKind: RoomCorrectionCorrectionKind

    init(
        id: UUID = UUID(), latencyMode: RoomCorrectionLatencyMode, laneCount: Int, lanes: [RoomCorrectionLaneDesign],
        correctionKind: RoomCorrectionCorrectionKind = .levelAndTiming
    ) {
        self.id = id
        self.latencyMode = latencyMode
        self.laneCount = laneCount
        self.lanes = lanes
        self.correctionKind = correctionKind
    }

    private enum CodingKeys: String, CodingKey {
        case id, latencyMode, laneCount, lanes, correctionKind
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        latencyMode = try container.decode(RoomCorrectionLatencyMode.self, forKey: .latencyMode)
        laneCount = try container.decode(Int.self, forKey: .laneCount)
        lanes = try container.decode([RoomCorrectionLaneDesign].self, forKey: .lanes)
        correctionKind = try container.decodeIfPresent(RoomCorrectionCorrectionKind.self, forKey: .correctionKind) ?? .levelAndTiming
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(latencyMode, forKey: .latencyMode)
        try container.encode(laneCount, forKey: .laneCount)
        try container.encode(lanes, forKey: .lanes)
        if correctionKind != .levelAndTiming { try container.encode(correctionKind, forKey: .correctionKind) }
    }
}

/// The low band of a two-band stage (E10 S8): the taps at fs / decimation and the pure delay of the full-rate path.
struct RoomCorrectionTwoBandPart: Equatable, Sendable {
    var decimation: UInt32
    var extraDelayFrames: UInt32
    var lowTaps: [Float]
}

/// One ROOM_FIR stage: the lanes that share one tap set. `twoBand` is set when the design does not fit the
/// single-band stage; `taps` are then the full-rate taps of an `N60_STAGE_ROOM_FIR_TWO_BAND`.
struct RoomCorrectionLaneStage: Equatable, Sendable {
    var laneMask: UInt64
    var taps: [Float]
    var twoBand: RoomCorrectionTwoBandPart?

    init(laneMask: UInt64, taps: [Float], twoBand: RoomCorrectionTwoBandPart? = nil) {
        self.laneMask = laneMask
        self.taps = taps
        self.twoBand = twoBand
    }

    /// The stage kind and parameter list for the graph.
    var graphKind: n60_stage_kind { twoBand == nil ? N60_STAGE_ROOM_FIR : N60_STAGE_ROOM_FIR_TWO_BAND }
    var graphParams: [Float] {
        guard let part = twoBand else { return taps }
        return [Float(part.decimation), Float(taps.count), Float(part.lowTaps.count), Float(part.extraDelayFrames)]
            + taps + part.lowTaps
    }
}

/// The taps of a design at one sample rate, grouped into one stage per distinct tap set.
struct RoomCorrectionLanePlan: Equatable, Sendable {
    var designID: UUID
    var sampleRate: Double
    var stages: [RoomCorrectionLaneStage]
    /// The declared group delay shared by every stage (reported by the graph, never applied).
    var declaredLatencyFrames: UInt32
    var laneCount: Int

    /// Every lane a stage corrects.
    var coveredMask: UInt64 { stages.reduce(0) { $0 | $1.laneMask } }
}

enum RoomCorrectionLanePlanError: Error, Equatable, LocalizedError {
    case noLanes
    case laneOutOfRange(Int)
    case duplicateLane(Int)
    case synthesis(Int32)

    var errorDescription: String? {
        switch self {
        case .noLanes:
            return "The design has no corrected lanes."
        case .laneOutOfRange(let lane):
            return "Lane \(lane) is outside the layout."
        case .duplicateLane(let lane):
            return "Lane \(lane) appears twice in the design."
        case .synthesis(let status):
            return "Filter synthesis failed: \(String(cString: n60_correct_status_name(status))) (status \(status))."
        }
    }
}

/// Synthesises a rate-independent design for a device rate and caches the result per rate.
/// `@unchecked Sendable`: `lock` guards the plans and the count.
final class RoomCorrectionRateCache: @unchecked Sendable {
    /// The longest single-band ROOM_FIR (graph limit).
    static let maximumSingleBandTaps = 32_768
    /// Stage ids of the plan's stages in the graph: base + stage index.
    static let stageIDBase: UInt32 = 2_400

    private struct Key: Hashable {
        var id: UUID
        var mode: RoomCorrectionLatencyMode
        var kind: RoomCorrectionCorrectionKind
        var rate: Int
        var scheme: UInt32
    }

    private let lock = NSLock()
    private var plans: [Key: RoomCorrectionLanePlan] = [:]
    var synthesisCount: Int { lock.lock(); defer { lock.unlock() }; return synthesised }
    private var synthesised = 0

    init() {}

    private static func rateKey(_ rate: Double) -> Int { Int((rate * 10).rounded()) }

    /// The plan for `rate`, from the cache when this design has been synthesised at that rate before.
    func plan(
        for design: RoomCorrectionMultiLaneDesign, sampleRate: Double,
        firScheme: UInt32 = UnifiedGraphFIRScheme.current()
    ) throws -> RoomCorrectionLanePlan {
        guard !design.lanes.isEmpty else { throw RoomCorrectionLanePlanError.noLanes }
        var seen = Set<Int>()
        for item in design.lanes {
            guard item.lane >= 0, item.lane < design.laneCount, item.lane < Int(N60_LAYOUT_MAX_CHANNELS) else {
                throw RoomCorrectionLanePlanError.laneOutOfRange(item.lane)
            }
            guard seen.insert(item.lane).inserted else { throw RoomCorrectionLanePlanError.duplicateLane(item.lane) }
        }
        let key = Key(
            id: design.id, mode: design.latencyMode, kind: design.correctionKind, rate: Self.rateKey(sampleRate), scheme: firScheme)
        lock.lock()
        let cached = plans[key]
        lock.unlock()
        if let cached { return cached }

        // A design longer than the single-band stage holds is carried by the two-band stage (E10 S8); with the long scheme
        // (E9 S4, `e9.long-fir`) it is single band up to 262,144 taps and longer ones are refused by name.
        let required = Int(n60_correct_latency_mode_tap_count(design.latencyMode.rawValue, sampleRate))
        let stagePlan = try Self.stagePlan(span: required, scheme: firScheme)
        let twoBand = stagePlan.two_band != 0

        // Lanes with the same grid share one synthesis and one stage.
        var groups: [(grid: RoomCorrectionGridDesign, lanes: [Int])] = []
        for item in design.lanes.sorted(by: { $0.lane < $1.lane }) {
            if let index = groups.firstIndex(where: { $0.grid == item.grid }) {
                groups[index].lanes.append(item.lane)
            } else {
                groups.append((item.grid, [item.lane]))
            }
        }
        var stages: [RoomCorrectionLaneStage] = []
        var latency: UInt32?
        for group in groups {
            let mask = group.lanes.reduce(UInt64(0)) { $0 | (UInt64(1) << UInt64($1)) }
            // E38 S4: a timing-only design resynthesises its zero-dB lanes as all-passes at every rate; lanes composed
            // with the Bass step's magnitude stay level-and-timing lanes.
            let kind = design.correctionKind.synthesisKind(for: group.grid)
            do {
                if twoBand {
                    let result = try RoomCorrectionCore.synthesizeTwoBand(
                        group.grid, sampleRate: sampleRate, mode: design.latencyMode, kind: kind)
                    latency = latency ?? result.declaredLatencyFrames
                    stages.append(RoomCorrectionLaneStage(
                        laneMask: mask, taps: result.fullTaps,
                        twoBand: RoomCorrectionTwoBandPart(
                            decimation: result.decimation, extraDelayFrames: result.extraDelayFrames, lowTaps: result.lowTaps)))
                } else {
                    let result = try RoomCorrectionCore.synthesize(
                        group.grid, sampleRate: sampleRate, mode: design.latencyMode, kind: kind)
                    // The latency is a function of the mode and rate, so it is equal across groups.
                    latency = latency ?? result.declaredLatencyFrames
                    stages.append(RoomCorrectionLaneStage(laneMask: mask, taps: result.taps))
                }
            } catch RoomCorrectionCore.CoreError.status(let status) {
                throw RoomCorrectionLanePlanError.synthesis(status)
            }
        }
        let plan = RoomCorrectionLanePlan(
            designID: design.id, sampleRate: sampleRate, stages: stages,
            declaredLatencyFrames: latency ?? 0, laneCount: design.laneCount)
        lock.lock()
        plans[key] = plan
        synthesised += groups.count
        lock.unlock()
        return plan
    }

    /// Which stage carries a design of `span` taps (`n60_correct_plan_stage`); throws `.synthesis(N60_CORRECT_ERR_TOO_LONG)`
    /// when no stage of the scheme can.
    static func stagePlan(span: Int, scheme: UInt32) throws -> n60_correct_stage_plan {
        var plan = n60_correct_stage_plan()
        let status = n60_correct_plan_stage(UInt64(max(0, span)), UnifiedGraphFIRScheme.designerSingleBandCap(scheme), &plan)
        guard status == N60_CORRECT_OK else { throw RoomCorrectionLanePlanError.synthesis(status) }
        return plan
    }

    /// The Room Correction tap picker's note for a `taps`-long design under `scheme` (E9 S4): nil with the uniform scheme
    /// (the picker is unchanged), otherwise the stage `n60_correct_plan_stage` chooses or the named refusal.
    static func stageNote(taps: Int, scheme: UInt32) -> String? {
        guard scheme == UnifiedGraphFIRScheme.nonUniform, taps > maximumSingleBandTaps else { return nil }
        do {
            return try stagePlan(span: taps, scheme: scheme).two_band != 0 ? "two-band" : "single band"
        } catch RoomCorrectionLanePlanError.synthesis(let status) {
            return String(cString: n60_correct_status_name(status))
        } catch {
            return nil
        }
    }

    /// Synthesises on a background task, for the rate-change path (never on the main actor or an audio thread).
    func planAsync(
        for design: RoomCorrectionMultiLaneDesign, sampleRate: Double,
        firScheme: UInt32 = UnifiedGraphFIRScheme.current()
    ) async throws -> RoomCorrectionLanePlan {
        try await Task.detached(priority: .userInitiated) { [self] in
            try plan(for: design, sampleRate: sampleRate, firScheme: firScheme)
        }.value
    }

    func invalidate(designID: UUID) {
        lock.lock()
        plans = plans.filter { $0.key.id != designID }
        lock.unlock()
    }
}
