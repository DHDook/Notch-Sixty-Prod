import Foundation

// E38 S9 (I4, design note I4 2 and 5): crossover phase modes for bass management. The user picks minimum phase (today's
// IIR split), linear phase (FIR high-pass on the mains and FIR low-pass on the bass sum) or phase-compensated (the IIR
// split plus one shared all-pass C). Swift designs the taps off the main actor for each device rate, keeps them in a
// process-wide cache, and the translator appends them as the BASS_MGMT phase trailer (graph ABI 61). Video mode and the
// low-latency profile play minimum phase and keep the choice (Q17); a mode whose latency exceeds the budget (Q16) is not
// published (G25). Control plane only: nothing here runs on an audio thread.

/// The phase of the bass-management crossover. Stored in `BassManagementConfiguration.phaseMode`; nil is minimum.
enum CrossoverPhaseMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case minimum
    case linear
    case compensated

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .minimum: return "Minimum phase"
        case .linear: return "Linear phase"
        case .compensated: return "Phase-compensated"
        }
    }

    /// `N60_BASS_PHASE_*`.
    var coreMode: UInt32 {
        switch self {
        case .minimum: return N60_BASS_PHASE_NONE
        case .linear: return N60_BASS_PHASE_LINEAR
        case .compensated: return N60_BASS_PHASE_COMPENSATED
        }
    }
}

/// Where the phase-compensated correction applies. S9 offers Full only (G23); Above the crossover is for S10's routed ways.
enum CrossoverPhaseCompensation: String, Codable, CaseIterable, Sendable {
    case full
    case aboveCrossover
}

/// The latency a crossover phase mode may add (Q16). Music only is offered only while Video mode is off.
enum CrossoverLatencyBudget: String, Codable, CaseIterable, Identifiable, Sendable {
    case standard
    case musicOnly

    var id: String { rawValue }

    var seconds: Double {
        switch self {
        case .standard: return 0.100
        case .musicOnly: return 0.250
        }
    }

    var displayName: String {
        switch self {
        case .standard: return "Standard (up to 100 ms)"
        case .musicOnly: return "Music only (up to 250 ms)"
        }
    }

    /// The whole frames of `seconds` at `sampleRate`. E38 S19 (Q31): the Music-only budget is shared with the Transients & Contrast
    /// separation engine, so it gives up `restoreFrames` (250 ms less its latency); Standard (100 ms) is unchanged.
    /// E38 S20 (G80): the arithmetic is the core's (`n60_restore_hpr_crossover_budget_frames`).
    func frames(sampleRate: Double, restoreFrames: Int = 0) -> Int {
        let shared = self == .musicOnly ? UInt32(clamping: max(restoreFrames, 0)) : 0
        return Int(n60_restore_hpr_crossover_budget_frames(seconds, sampleRate, shared))
    }
}

/// The BASS_MGMT phase trailer: mode, L, the main lanes' taps and the bass sum's taps (graph.h, ABI 61).
struct UnifiedGraphBassPhase: Equatable, Sendable {
    var mode: CrossoverPhaseMode
    /// L: the FIRs' centre tap; the stage adds `firFrames + L` frames to every lane.
    var latencyFrames: Int
    var mainTaps: [Float]
    var bassTaps: [Float]

    /// The long FIR engine's fixed latency in BASS_MGMT (graph.h: exactly 256 frames).
    static let firFrames = Int(N60_FIR_PARTITION_FRAMES)

    /// Frames the stage adds to every lane.
    var addedFrames: Int { Self.firFrames + latencyFrames }

    var trailer: [Float] {
        [Float(mode.coreMode), Float(latencyFrames), Float(mainTaps.count), Float(bassTaps.count)] + mainTaps + bassTaps
    }
}

/// What a phase design depends on: the mode, the split's filters and the rate. The budget is not part of it: designs are
/// made against the largest budget (Music only) and compared with the chosen one when published.
struct BassPhaseDesignKey: Hashable, Sendable {
    var mode: CrossoverPhaseMode
    var compensation: CrossoverPhaseCompensation
    var highPass: CrossoverCore.FilterSpec
    var lowPass: CrossoverCore.FilterSpec
    var sampleRate: Double

    func at(sampleRate rate: Double) -> BassPhaseDesignKey {
        var key = self
        key.sampleRate = rate
        return key
    }

    /// The split's filters from the graph's bass management: its filter spec, else Linkwitz-Riley 8 when steep, else
    /// Linkwitz-Riley 4 (the stage's default), both at the crossover.
    static func split(of bass: UnifiedGraphBassManagement) -> (highPass: CrossoverCore.FilterSpec, lowPass: CrossoverCore.FilterSpec)? {
        let spec: [Float]
        if let filterSpec = bass.filterSpec, filterSpec.count == 4 {
            spec = filterSpec
        } else {
            let lr = Float(N60_GRAPH_FILTER_LINKWITZ_RILEY), order: Float = bass.steepSplit ? 8 : 4
            spec = [lr, order, lr, order]
        }
        guard let hpFamily = CrossoverCore.Family(rawValue: UInt32(spec[0])),
              let lpFamily = CrossoverCore.Family(rawValue: UInt32(spec[2])) else { return nil }
        return (CrossoverCore.FilterSpec(family: hpFamily, order: Int(spec[1]), cornerHz: bass.crossoverHz),
                CrossoverCore.FilterSpec(family: lpFamily, order: Int(spec[3]), cornerHz: bass.crossoverHz))
    }

    /// The split a crossover setting plays with the default (unfolded) filters: the graph's own rule (`split(of:)`) on
    /// the bass management the translator builds for it (E38 S10, G43: one builder for the picker and the graph).
    static func split(crossoverHz: Double, slope: CrossoverTopology) -> (highPass: CrossoverCore.FilterSpec, lowPass: CrossoverCore.FilterSpec) {
        let unfolded = UnifiedGraphBassManagement(
            crossoverHz: crossoverHz, steepSplit: slope == .linkwitzRiley48, subwoofers: [UnifiedGraphSubwoofer()])
        // `split(of:)` only fails for a filter spec, which the unfolded graph never sets.
        let lr4 = CrossoverCore.FilterSpec(family: .linkwitzRiley, order: 4, cornerHz: crossoverHz)
        return split(of: unfolded) ?? (lr4, lr4)
    }
}

/// E38 S10 (G43): the split the running graph's `BASS_MGMT` plays for the stored crossover setting. A folded stereo
/// crossover (its own family and corner) or a clamped corner differ from the setting's default split, so the engine
/// records the graph's split at every build and the picker builds its key from it while the setting is the one playing.
/// Main actor; the engine writes it in `applyCrossoverPhase`, the picker reads it.
@MainActor
enum CrossoverPhaseLiveSplit {
    struct Setting: Hashable, Sendable {
        var crossoverHz: Double
        var slope: CrossoverTopology
        var sampleRate: Double
    }

    private(set) static var recorded: (setting: Setting, highPass: CrossoverCore.FilterSpec, lowPass: CrossoverCore.FilterSpec)?

    /// Records the split of the graph built for `bass` at `sampleRate`; a graph without bass management forgets it.
    static func record(bass: BassManagementConfiguration, graphBass: UnifiedGraphBassManagement?, sampleRate: Double) {
        let before = recorded
        if let graphBass, let split = BassPhaseDesignKey.split(of: graphBass) {
            recorded = (Setting(crossoverHz: bass.frequencyHz, slope: bass.topology, sampleRate: sampleRate),
                        split.highPass, split.lowPass)
        } else {
            recorded = nil
        }
        // E38 S10 part 2 (G55): the picker refreshes its figure when the split the graph plays changes.
        if before?.setting != recorded?.setting || before?.highPass != recorded?.highPass || before?.lowPass != recorded?.lowPass {
            NotificationCenter.default.post(name: changed, object: nil)
        }
    }

    /// Posted on the main actor when the recorded split changes.
    nonisolated static let changed = Notification.Name("n60.crossoverPhaseLiveSplitChanged")

    /// The split the graph plays (or would play) for a setting: the recorded one when it is the setting playing, else
    /// the default unfolded split.
    static func split(crossoverHz: Double, slope: CrossoverTopology, sampleRate: Double)
        -> (highPass: CrossoverCore.FilterSpec, lowPass: CrossoverCore.FilterSpec) {
        if let recorded, recorded.setting == Setting(crossoverHz: crossoverHz, slope: slope, sampleRate: sampleRate) {
            return (recorded.highPass, recorded.lowPass)
        }
        return BassPhaseDesignKey.split(crossoverHz: crossoverHz, slope: slope)
    }

    static func forget() {
        guard recorded != nil else { return }
        recorded = nil
        NotificationCenter.default.post(name: changed, object: nil)
    }
}

/// The result of designing one key.
enum BassPhaseDesignOutcome: Equatable, Sendable {
    /// Taps and latency (which may still exceed a smaller budget than Music only).
    case designed(UnifiedGraphBassPhase)
    /// No latency within the largest budget meets the design limits (or the trailer would not fit the stage).
    case exceedsLargestBudget
    /// The core refused the design (corner above the rate's limit, an order the family lacks).
    case failed

    var phase: UnifiedGraphBassPhase? {
        if case .designed(let phase) = self { return phase }
        return nil
    }

    /// The latency the stage adds at `sampleRate`, in seconds; nil when there is no design.
    func addedSeconds(sampleRate: Double) -> Double? {
        phase.map { Double($0.addedFrames) / sampleRate }
    }

    /// Whether the design is published under `budget` (G25: the trailer's L is capped by the budget).
    func fits(_ budget: CrossoverLatencyBudget, sampleRate: Double, restoreFrames: Int = 0) -> Bool {
        guard let phase else { return false }
        return phase.addedFrames <= budget.frames(sampleRate: sampleRate, restoreFrames: restoreFrames)
            && phase.latencyFrames <= Int(N60_BASS_PHASE_MAX_LATENCY_FRAMES)
    }
}

/// Designs the taps for a key. Deterministic; allocates; off the main actor only.
enum BassPhaseDesigner {
    /// The largest L any budget allows at `sampleRate` (Music only, less the FIR engine's 256 frames).
    static func largestLatencyFrames(sampleRate: Double) -> Int {
        min(CrossoverLatencyBudget.musicOnly.frames(sampleRate: sampleRate) - UnifiedGraphBassPhase.firFrames,
            Int(N60_BASS_PHASE_MAX_LATENCY_FRAMES))
    }

    static func design(_ key: BassPhaseDesignKey) -> BassPhaseDesignOutcome {
        let cap = largestLatencyFrames(sampleRate: key.sampleRate)
        guard cap > 0 else { return .failed }
        switch key.mode {
        case .minimum:
            return .failed
        case .linear:
            // G24: today's automatic group delay (five periods of the corner); the low-pass uses the high-pass's.
            let longCap = N60_FIR_MAX_TAPS_LONG
            guard let high = try? CrossoverCore.linearPhaseDesign(
                highPass: key.highPass, lowPass: nil, sampleRate: key.sampleRate, maxSingleBandTaps: longCap),
                  !high.plan.twoBand else { return .exceedsLargestBudget }
            let latency = high.plan.groupDelayFrames
            guard latency <= cap else { return .exceedsLargestBudget }
            guard let low = try? CrossoverCore.linearPhaseDesign(
                highPass: nil, lowPass: key.lowPass, sampleRate: key.sampleRate, groupDelayFrames: latency,
                maxSingleBandTaps: longCap),
                  !low.plan.twoBand, low.plan.groupDelayFrames == latency else { return .failed }
            return .designed(UnifiedGraphBassPhase(
                mode: .linear, latencyFrames: latency, mainTaps: high.fullTaps, bassTaps: low.fullTaps))
        case .compensated:
            let branches = [CrossoverCore.PhaseBranch(highPass: key.highPass, lowPass: nil),
                            CrossoverCore.PhaseBranch(highPass: nil, lowPass: key.lowPass)]
            do {
                let c = try CrossoverCore.phaseCompensation(
                    branches: branches, sampleRate: key.sampleRate,
                    aboveHz: key.compensation == .aboveCrossover ? key.highPass.cornerHz : nil,
                    maxLatencyFrames: cap)
                return .designed(UnifiedGraphBassPhase(
                    mode: .compensated, latencyFrames: c.latencyFrames, mainTaps: c.taps, bassTaps: c.taps))
            } catch CrossoverCore.CoreError.status(let status) where status == N60_XOVER_ERR_PHASE_BUDGET {
                return .exceedsLargestBudget
            } catch {
                return .failed
            }
        }
    }
}

/// Process-wide memo of phase designs, filled off the main actor. A compensated design takes up to about two seconds at
/// 384 kHz, so the engine never designs inline: a miss publishes minimum phase and asks for the design here, and the
/// completion republishes. Designs run one at a time on one background worker, newest request first; a queue longer than
/// `queueLimit` drops its oldest requests (a crossover drag leaves only the latest values queued). Entries are kept least
/// recently used, and the key the live graph plays (`pin`) is never evicted. Thread safety: one lock around the
/// collections; designs and callbacks run outside it. Never reached from the render path. E38 S10: generic so the routed
/// ways' shared C (`RoutedPhaseDesignCache`) uses the same queue rules; each key type has its own shared instance.
final class PhaseDesignCache<Key: Hashable & Sendable, Outcome: Sendable>: @unchecked Sendable {
    /// Designs kept before the least recently used is dropped. A Music-only linear design at 384 kHz holds two FIRs of up
    /// to about 191,000 taps (about 1.5 MB), so the worst case is about 36 MB per cache.
    static var capacity: Int { 24 }
    /// Requests waiting to be designed before the oldest is dropped (three crossovers' worth of eight rates).
    static var queueLimit: Int { 24 }

    private let lock = NSLock()
    private var entries: [Key: Outcome] = [:]
    private var order: [Key] = []
    private var queue: [Key] = []
    private var current: Key?
    private var working = false
    private var pinned: Key?
    private var waiters: [Key: [@Sendable (Key) -> Void]] = [:]
    private let designer: @Sendable (Key) -> Outcome

    init(designer: @escaping @Sendable (Key) -> Outcome) {
        self.designer = designer
    }

    /// The cached outcome, which becomes the most recently used.
    func cached(_ key: Key) -> Outcome? {
        lock.lock(); defer { lock.unlock() }
        guard let hit = entries[key] else { return nil }
        if let index = order.firstIndex(of: key) { order.append(order.remove(at: index)) }
        return hit
    }

    /// Keeps `key` (the live graph's design) through eviction; nil releases it.
    func pin(_ key: Key?) {
        lock.lock(); defer { lock.unlock() }
        pinned = key
    }

    /// Designs `key` on the calling thread and keeps the result. Tests and tools only: the product designs through
    /// `prepare`.
    @discardableResult
    func design(_ key: Key) -> Outcome {
        if let hit = cached(key) { return hit }
        let outcome = designer(key)
        store(outcome, for: key)
        return outcome
    }

    /// Queues every key not cached, ahead of older requests, in the order given. `done` is called for every key once its
    /// outcome is cached: at once for a key already cached, after the design otherwise (also when an earlier caller asked
    /// for it first, so a key the picker started still republishes the engine). A key dropped from a full queue is never
    /// called back (a newer request replaced it). Returns the keys newly queued.
    @discardableResult
    func prepare(_ keys: [Key], done: @escaping @Sendable (Key) -> Void = { _ in }) -> [Key] {
        lock.lock()
        var seen = Set<Key>()
        var ready: [Key] = []
        var started: [Key] = []
        var requested: [Key] = []
        for key in keys where seen.insert(key).inserted {
            if entries[key] != nil { ready.append(key); continue }
            waiters[key, default: []].append(done)
            guard key != current else { continue }
            if !queue.contains(key) { started.append(key) }
            requested.append(key)
        }
        queue.removeAll { seen.contains($0) }
        queue.insert(contentsOf: requested, at: 0)
        while queue.count > Self.queueLimit { waiters[queue.removeLast()] = nil }
        let start = !working && !queue.isEmpty
        if start { working = true }
        let queued = started.filter { queue.contains($0) }
        lock.unlock()
        ready.forEach(done)
        if start { Task.detached(priority: .utility) { [self] in drain() } }
        return queued
    }

    /// Whether `key` is queued or being designed.
    func isPending(_ key: Key) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return current == key || queue.contains(key)
    }

    private func drain() {
        while true {
            lock.lock()
            guard !queue.isEmpty else {
                working = false
                lock.unlock()
                return
            }
            let key = queue.removeFirst()
            current = key
            lock.unlock()
            store(designer(key), for: key)
        }
    }

    private func store(_ outcome: Outcome, for key: Key) {
        lock.lock()
        if current == key { current = nil }
        if entries.updateValue(outcome, forKey: key) == nil { order.append(key) }
        while order.count > Self.capacity, let index = order.firstIndex(where: { $0 != pinned }) {
            entries[order.remove(at: index)] = nil
        }
        let notify = waiters.removeValue(forKey: key) ?? []
        lock.unlock()
        notify.forEach { $0(key) }
    }
}

typealias BassPhaseDesignCache = PhaseDesignCache<BassPhaseDesignKey, BassPhaseDesignOutcome>

private let sharedBassPhaseDesignCache = BassPhaseDesignCache(designer: BassPhaseDesigner.design)

extension PhaseDesignCache where Key == BassPhaseDesignKey, Outcome == BassPhaseDesignOutcome {
    /// The bass-management designs (picker and engine share it).
    static var shared: BassPhaseDesignCache { sharedBassPhaseDesignCache }

    convenience init() { self.init(designer: BassPhaseDesigner.design) }
}

enum CrossoverPhaseResolver {
    enum MinimumReason: Equatable, Sendable {
        case flagOff
        case chosen
        case videoMode
        case lowLatency
        case noBassManagement
        case unsupportedSplit
    }

    enum Resolution: Equatable, Sendable {
        /// Minimum phase: no trailer.
        case minimum(MinimumReason)
        /// The trailer to publish.
        case designed(UnifiedGraphBassPhase)
        /// The design is not ready; minimum phase plays until it is.
        case pending(BassPhaseDesignKey)
        /// The design needs more than the budget; minimum phase plays (G25).
        case overBudget(neededSeconds: Double?)
    }

    /// The mode the user chose (nil is minimum).
    static func requestedMode(_ bass: BassManagementConfiguration) -> CrossoverPhaseMode { bass.phaseMode ?? .minimum }

    /// The stored mode while `e38.crossover-phase-modes` is on, else minimum: with the flag off a stored choice changes
    /// nothing (graph, Quiet Zone readiness, ANC fingerprint).
    static func effectiveMode(_ bass: BassManagementConfiguration, flagEnabled: Bool) -> CrossoverPhaseMode {
        flagEnabled ? requestedMode(bass) : .minimum
    }

    static var flagEnabled: Bool { FeatureFlags.isEnabledProcessWide(.crossoverPhaseModes) }

    /// The budget in force: Music only applies only while Video mode is off (Q16).
    static func budget(_ bass: BassManagementConfiguration) -> CrossoverLatencyBudget {
        bass.videoMode == true ? .standard : (bass.phaseLatencyBudget ?? .standard)
    }

    /// Why the graph plays minimum phase whatever the design, or nil when the chosen mode may play.
    static func minimumReason(
        _ bass: BassManagementConfiguration, lowLatency: Bool, flagEnabled: Bool
    ) -> MinimumReason? {
        guard flagEnabled else { return .flagOff }
        guard requestedMode(bass) != .minimum else { return .chosen }
        if bass.videoMode == true { return .videoMode }
        if lowLatency { return .lowLatency }
        return nil
    }

    static func key(graphBass: UnifiedGraphBassManagement, bass: BassManagementConfiguration, sampleRate: Double) -> BassPhaseDesignKey? {
        guard let split = BassPhaseDesignKey.split(of: graphBass) else { return nil }
        return BassPhaseDesignKey(
            mode: requestedMode(bass), compensation: bass.phaseCompensation ?? .full,
            highPass: split.highPass, lowPass: split.lowPass, sampleRate: sampleRate)
    }

    static func resolve(
        graphBass: UnifiedGraphBassManagement?, bass: BassManagementConfiguration, sampleRate: Double,
        lowLatency: Bool, flagEnabled: Bool, cache: BassPhaseDesignCache, restoreFrames: Int = 0
    ) -> Resolution {
        if let reason = minimumReason(bass, lowLatency: lowLatency, flagEnabled: flagEnabled) { return .minimum(reason) }
        guard let graphBass else { return .minimum(.noBassManagement) }
        guard let key = key(graphBass: graphBass, bass: bass, sampleRate: sampleRate) else {
            return .minimum(.unsupportedSplit)
        }
        guard let outcome = cache.cached(key) else { return .pending(key) }
        let budget = budget(bass)
        switch outcome {
        case .designed(let phase):
            return outcome.fits(budget, sampleRate: sampleRate, restoreFrames: restoreFrames)
                ? .designed(phase) : .overBudget(neededSeconds: outcome.addedSeconds(sampleRate: sampleRate))
        case .exceedsLargestBudget: return .overBudget(neededSeconds: nil)
        case .failed: return .minimum(.unsupportedSplit)
        }
    }
}

/// Q18: after a phase change, a room correction designed with timing (mixed phase, or timing only) was measured under
/// the earlier crossover phase. A notice, never a refusal; level-only corrections stay valid (magnitude unchanged).
enum CrossoverPhaseNotice {
    static let message = "Your room correction corrects timing and was measured with the earlier crossover phase. "
        + "It still works; measure again for the best timing."

    static func applies(to room: RoomCorrectionConfiguration) -> Bool {
        guard room.enabled, let design = room.lanes?.design else { return false }
        return design.correctionKind == .timingOnly || design.latencyMode.isMixedPhase
    }
}

/// E38 S9: what the phase picker edits. Written onto bass management with nil for every default, so a profile that
/// never chose a mode encodes (and fingerprints) exactly as before.
struct CrossoverPhaseChoice: Codable, Equatable, Sendable {
    var mode: CrossoverPhaseMode = .minimum
    var budget: CrossoverLatencyBudget = .standard
    var videoMode = false

    init(mode: CrossoverPhaseMode = .minimum, budget: CrossoverLatencyBudget = .standard, videoMode: Bool = false) {
        self.mode = mode
        self.budget = budget
        self.videoMode = videoMode
    }

    init(_ bass: BassManagementConfiguration) {
        self.init(mode: bass.phaseMode ?? .minimum, budget: bass.phaseLatencyBudget ?? .standard,
                  videoMode: bass.videoMode ?? false)
    }

    func write(to bass: inout BassManagementConfiguration) {
        bass.phaseMode = mode == .minimum ? nil : mode
        // S9 offers Full only (G23); Above the crossover is set by S10's routed ways.
        bass.phaseCompensation = nil
        bass.phaseLatencyBudget = budget == .standard ? nil : budget
        bass.videoMode = videoMode ? true : nil
    }
}
