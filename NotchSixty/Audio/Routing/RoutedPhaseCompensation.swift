import Foundation

// E38 S10 (I4, design note I4 3 and 4): phase-compensated routed speakers. A speaker whose filtered ways are all
// `.phaseCompensated` keeps its IIR crossovers, and every filtered way's DRIVER_FIR carries the speaker's one shared
// all-pass C (`n60_xover_phase_comp_synthesize`), merged with the way's minimum-phase linearisation when it has one. The
// ways' sum is then linear phase (Full) or linear phase above the crossover (Above the crossover, Q15), and the latency is
// 256 + L frames. C is designed off the main actor per speaker and rate in `RoutedPhaseDesignCache` (the bass path's
// queue rules); the compiler only reads designs through `RoutedPhasePolicy` and never designs C inline. Control plane
// only: nothing here runs on an audio thread.

/// What one speaker's C depends on: its filtered ways' crossovers, trims and polarities, the weighting and the rate.
/// One builder (`make`) serves the compiler and the routing editor's figure (G43 for routed ways).
struct RoutedPhaseDesignKey: Hashable, Sendable {
    var branches: [CrossoverCore.PhaseBranch]
    /// nil is Full; else the Above-the-crossover weighting's f (the speaker's lowest low-pass corner).
    var aboveHz: Double?
    var sampleRate: Double

    func at(sampleRate rate: Double) -> RoutedPhaseDesignKey {
        var key = self
        key.sampleRate = rate
        return key
    }

    /// The key of `speaker` at `sampleRate`, or nil when the speaker is not phase-compensated: some filtered way is not
    /// `.phaseCompensated`, it has no filtered way, or more ways than the core's branch limit.
    static func make(_ speaker: RoutedSpeaker, sampleRate: Double) -> RoutedPhaseDesignKey? {
        let filtered = speaker.ways.filter { $0.highPass != nil || $0.lowPass != nil }
        guard !filtered.isEmpty, filtered.count <= Int(N60_XOVER_PHASE_MAX_BRANCHES),
              filtered.allSatisfy({ $0.realisation == .phaseCompensated }) else { return nil }
        let branches = filtered.map {
            CrossoverCore.PhaseBranch(highPass: $0.highPass, lowPass: $0.lowPass, gainDB: $0.trimDB, inverted: $0.polarityInverted)
        }
        var above: Double?
        if speaker.phaseCompensation == .aboveCrossover {
            above = filtered.compactMap { $0.lowPass?.cornerHz }.min()
        }
        return RoutedPhaseDesignKey(branches: branches, aboveHz: above, sampleRate: sampleRate)
    }
}

/// The result of designing one speaker's C.
enum RoutedPhaseDesignOutcome: Equatable, Sendable {
    case designed(CrossoverCore.PhaseCompensation)
    /// No latency within the largest budget meets the design limits.
    case exceedsLargestBudget
    /// The core refused the design (a corner above the rate's limit, an order the family lacks).
    case failed

    var compensation: CrossoverCore.PhaseCompensation? {
        if case .designed(let c) = self { return c }
        return nil
    }

    /// Frames the DRIVER_FIR stage adds for C alone: the FIR engine's 256 plus L.
    var addedFrames: Int? { compensation.map { UnifiedGraphBassPhase.firFrames + $0.latencyFrames } }

    func addedSeconds(sampleRate: Double) -> Double? { addedFrames.map { Double($0) / sampleRate } }

    /// Whether C plays under `budget` (Q16) at `sampleRate`.
    func fits(_ budget: CrossoverLatencyBudget, sampleRate: Double, restoreFrames: Int = 0) -> Bool {
        guard let frames = addedFrames else { return false }
        return frames <= budget.frames(sampleRate: sampleRate, restoreFrames: restoreFrames)
    }
}

/// Designs a speaker's C. Deterministic; allocates; off the main actor only.
enum RoutedPhaseDesigner {
    static func design(_ key: RoutedPhaseDesignKey) -> RoutedPhaseDesignOutcome {
        let cap = BassPhaseDesigner.largestLatencyFrames(sampleRate: key.sampleRate)
        guard cap > 0 else { return .failed }
        do {
            return .designed(try CrossoverCore.phaseCompensation(
                branches: key.branches, sampleRate: key.sampleRate, aboveHz: key.aboveHz, maxLatencyFrames: cap))
        } catch CrossoverCore.CoreError.status(let status) where status == N60_XOVER_ERR_PHASE_BUDGET {
            return .exceedsLargestBudget
        } catch {
            return .failed
        }
    }
}

typealias RoutedPhaseDesignCache = PhaseDesignCache<RoutedPhaseDesignKey, RoutedPhaseDesignOutcome>

private let sharedRoutedPhaseDesignCache = RoutedPhaseDesignCache(designer: RoutedPhaseDesigner.design)

extension PhaseDesignCache where Key == RoutedPhaseDesignKey, Outcome == RoutedPhaseDesignOutcome {
    /// The routed speakers' designs (routing editor and compiler callers share it).
    static var shared: RoutedPhaseDesignCache { sharedRoutedPhaseDesignCache }

    convenience init() { self.init(designer: RoutedPhaseDesigner.design) }
}

/// What the compiler needs to realise phase-compensated speakers. Swift builds it (flag, Video mode, budget); the compiler
/// stays flag-free. Without a policy, compensated speakers compile as minimum phase with a note.
struct RoutedPhasePolicy {
    /// The budget in force (`CrossoverPhaseResolver.budget`: Music only applies only while Video mode is off).
    var budget: CrossoverLatencyBudget = .standard
    /// E38 S19 (Q31): frames the Transients & Contrast separation engine takes from the Music-only budget (0 while it does not play).
    var restoreFrames = 0
    /// Video mode (Q17): every crossover plays minimum phase and the choice is kept.
    var videoMode = false
    /// The cached design for a key, or nil while it is being designed. Must not design inline.
    var lookup: (RoutedPhaseDesignKey) -> RoutedPhaseDesignOutcome?

    /// Reads `cache` only.
    static func cached(
        _ cache: RoutedPhaseDesignCache = .shared, budget: CrossoverLatencyBudget = .standard, videoMode: Bool = false,
        restoreFrames: Int = 0
    ) -> RoutedPhasePolicy {
        RoutedPhasePolicy(budget: budget, restoreFrames: restoreFrames, videoMode: videoMode, lookup: { cache.cached($0) })
    }
}

enum PhaseCompensationSkipReason: Equatable, Sendable {
    /// No policy: the running session does not realise compensated ways yet (E38 S10 part 2).
    case unavailable
    /// Video mode or the low-latency profile (Q17): minimum phase plays and the choice is kept.
    case lowLatency
    /// The design is being made off the main actor; minimum phase plays until it is ready.
    case designing
    /// C needs more than the budget (nil: more than the largest budget).
    case overBudget(milliseconds: Double?)
    /// C, merged with a way's linearisation, is longer than the FIR engine takes (or the linearisation is two-band).
    case tooLong
    case designFailed
}

extension SpeakerRoutingCompiler {
    /// The speakers' C at `sampleRate`, by speaker index, and the notes for those left minimum phase. Pending keys are
    /// returned so the caller can request them.
    static func phaseCompensations(
        _ routing: SpeakerRoutingConfiguration, sampleRate: Double, preferLowLatency: Bool, policy: RoutedPhasePolicy?,
        notes: inout [SpeakerRoutingWarning], pending: inout [RoutedPhaseDesignKey]
    ) -> [Int: CrossoverCore.PhaseCompensation] {
        var result: [Int: CrossoverCore.PhaseCompensation] = [:]
        for (index, speaker) in routing.speakers.enumerated() {
            guard let key = RoutedPhaseDesignKey.make(speaker, sampleRate: sampleRate) else { continue }
            let name = speaker.name.isEmpty ? speaker.id.uuidString : speaker.name
            guard let policy else {
                notes.append(.phaseCompensationSkipped(speaker: name, reason: .unavailable))
                continue
            }
            if preferLowLatency || policy.videoMode {
                notes.append(.phaseCompensationSkipped(speaker: name, reason: .lowLatency))
                continue
            }
            guard let outcome = policy.lookup(key) else {
                if !pending.contains(key) { pending.append(key) }
                notes.append(.phaseCompensationSkipped(speaker: name, reason: .designing))
                continue
            }
            switch outcome {
            case .designed(let c) where outcome.fits(policy.budget, sampleRate: sampleRate, restoreFrames: policy.restoreFrames):
                result[index] = c
            case .designed:
                notes.append(.phaseCompensationSkipped(
                    speaker: name, reason: .overBudget(milliseconds: outcome.addedSeconds(sampleRate: sampleRate).map { $0 * 1_000 })))
            case .exceedsLargestBudget:
                notes.append(.phaseCompensationSkipped(speaker: name, reason: .overBudget(milliseconds: nil)))
            case .failed:
                notes.append(.phaseCompensationSkipped(speaker: name, reason: .designFailed))
            }
        }
        return result
    }

    /// A filtered way's DRIVER_FIR with C: C alone, or C convolved with the way's single-band minimum-phase
    /// linearisation (their product; the group delays add). nil when the result would not fit the FIR engine.
    static func compensatedDriverFIR(
        _ c: CrossoverCore.PhaseCompensation, linearisation: UnifiedGraphDriverFIR?, firScheme: UInt32
    ) -> UnifiedGraphDriverFIR? {
        let limit = UnifiedGraphFIRScheme.maxTaps(firScheme)
        let partition = UInt32(UnifiedGraphBassPhase.firFrames)
        guard let lin = linearisation else {
            guard c.taps.count <= limit else { return nil }
            let delay = UInt32(c.latencyFrames)
            return UnifiedGraphDriverFIR(
                kind: N60_STAGE_DRIVER_FIR.rawValue, groupDelayFrames: delay, latencyFrames: partition + delay, params: c.taps)
        }
        guard lin.kind == N60_STAGE_DRIVER_FIR.rawValue, c.taps.count + lin.params.count - 1 <= limit else { return nil }
        let taps = MIMOUnroutedPlantModel.convolve(c.taps, lin.params)
        guard taps.count == c.taps.count + lin.params.count - 1 else { return nil }
        let delay = lin.groupDelayFrames + UInt32(c.latencyFrames)
        return UnifiedGraphDriverFIR(
            kind: N60_STAGE_DRIVER_FIR.rawValue, groupDelayFrames: delay, latencyFrames: lin.latencyFrames + UInt32(c.latencyFrames),
            params: taps)
    }
}

/// G54: C convolved with a way's linearisation, kept by content so a republish that changes nothing about the speaker does
/// not repeat the convolution (up to about 191k taps by the linearisation's length). Main actor in practice (the compile
/// runs there); locked so tests off it are safe. Control plane only.
/// `@unchecked Sendable`: `lock` guards the entries and the count.
final class MergedFIRCache: @unchecked Sendable {
    static let shared = MergedFIRCache()
    static var capacity: Int { 8 }

    private struct Key: Hashable {
        var cCount: Int
        var linCount: Int
        var digest: Int
    }

    private let lock = NSLock()
    private var entries: [Key: [Float]] = [:]
    private var order: [Key] = []
    private var hitCount = 0

    /// Merges served from the cache (tests).
    var hits: Int { lock.lock(); defer { lock.unlock() }; return hitCount }

    func merged(_ c: [Float], _ lin: [Float]) -> [Float] {
        var hasher = Hasher()
        for tap in c { hasher.combine(tap.bitPattern) }
        hasher.combine(-1)
        for tap in lin { hasher.combine(tap.bitPattern) }
        let key = Key(cCount: c.count, linCount: lin.count, digest: hasher.finalize())
        lock.lock()
        if let hit = entries[key] {
            hitCount += 1
            if let index = order.firstIndex(of: key) { order.append(order.remove(at: index)) }
            lock.unlock()
            return hit
        }
        lock.unlock()
        let product = MIMOUnroutedPlantModel.convolve(c, lin)
        lock.lock()
        if entries.updateValue(product, forKey: key) == nil { order.append(key) }
        while order.count > Self.capacity { entries[order.removeFirst()] = nil }
        lock.unlock()
        return product
    }
}
