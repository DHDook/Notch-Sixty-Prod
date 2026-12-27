import Foundation

/// E9 S7: the headroom assistant's model. It reads the stage list Swift already publishes (`UnifiedGraphSpec`), follows each
/// output lane's signal path through it, and asks the core's design maths (`n60/headroom.h`, E9 S6) for the peak composite
/// gain of every output. Nothing here runs on an audio callback; `HeadroomRecompute` runs it off the main actor.
///
/// An EXTERNAL stage is the Audio Unit rack or the app's own Quiet Zone feed. The feed only writes its own source lanes, so
/// with no rack inside it the programme passes unchanged (`UnifiedGraphStageSpec.externalPassesProgramme`, E38 S42, G167).
///
/// Every stage kind is classified (`HeadroomStageKind`): *modelled* kinds are described to the core, *bounded* kinds add an
/// explicit worst-case gain computed from their parameters, *passive* kinds cannot add level, and *unmodelled* kinds make the
/// affected outputs report an incomplete estimate (the assistant then refuses to Apply to them).
enum HeadroomStageKind: Equatable, Sendable {
    /// Cannot raise the level of a lane (meters, taps, gates, limiters, reductions only, all-passes, source replacement). E38 S14: the
    /// Transients & Contrast stage is here: its ceiling keeps every sample at or below max(-1 dBFS, |r|), r being an all-pass of the input.
    case passive
    /// Described to the core as a gain, PEQ, biquad, delay, FIR, dynamic EQ or compressor stage, or summed as a path.
    case modelled
    /// Adds the explicit worst-case gain the model computes from the stage parameters.
    case bounded
    /// Cannot be bounded here; outputs it reaches are reported incomplete.
    case unmodelled

    /// The class of every kind in `n60_stage_kind`; nil for a kind this table does not know (treated as unmodelled).
    static func classify(_ kind: UInt32) -> HeadroomStageKind? { table[kind] }

    private static let table: [UInt32: HeadroomStageKind] = {
        var t: [UInt32: HeadroomStageKind] = [:]
        func set(_ kinds: [n60_stage_kind], _ value: HeadroomStageKind) { kinds.forEach { t[$0.rawValue] = value } }
        set([N60_STAGE_SANITISE, N60_STAGE_METER_IN, N60_STAGE_METER_OUT, N60_STAGE_FINAL_SANITISE, N60_STAGE_FINAL_METER,
             N60_STAGE_ANALYSER_TAP_EQ, N60_STAGE_ANALYSER_TAP_DYN, N60_STAGE_ANC_CAPTURE,
             N60_STAGE_DENOISER, N60_STAGE_EXPANDER, N60_STAGE_DEESS, N60_STAGE_CLEANUP, N60_STAGE_PAUSE_GATE,
             N60_STAGE_DYN_RESTORE_HPR, N60_STAGE_MUTE, N60_STAGE_THERMAL_LIMIT, N60_STAGE_PROTECTION, N60_STAGE_ANC_GUARD, N60_STAGE_GENERATOR, N60_STAGE_PROBE_FEED, N60_STAGE_DITHER, N60_STAGE_FRAC_DELAY, N60_STAGE_SOURCE_FRAC_DELAY,
             N60_STAGE_CROSSFEED, N60_STAGE_MS_ENCODE, N60_STAGE_MS_DECODE], .passive)
        set([N60_STAGE_GAIN, N60_STAGE_OUTPUT_GAIN, N60_STAGE_PEQ, N60_STAGE_DYN_EQ, N60_STAGE_FIR, N60_STAGE_ROOM_FIR,
             N60_STAGE_SPEAKER_IR, N60_STAGE_DRIVER_FIR, N60_STAGE_COMPRESSOR, N60_STAGE_CORE_DYNAMICS, N60_STAGE_DELAY,
             N60_STAGE_LANE_DELAY, N60_STAGE_SOURCE_DELAY, N60_STAGE_AMBIENT, N60_STAGE_BASS_MGMT, N60_STAGE_ROUTE, N60_STAGE_XOVER,
             N60_STAGE_ROOM_FIR_TWO_BAND, N60_STAGE_DRIVER_FIR_TWO_BAND, N60_STAGE_BINAURAL], .modelled)
        set([N60_STAGE_CROSSTALK, N60_STAGE_HEADPHONE, N60_STAGE_IMAGE, N60_STAGE_LOUDNESS,
             N60_STAGE_MULTIBAND, N60_STAGE_STEREO_CROSSOVER, N60_STAGE_ANC_INJECT, N60_STAGE_MIMO, N60_STAGE_MIMO_ROUTED,
             N60_STAGE_UPMIX], .bounded)
        set([N60_STAGE_EXTERNAL], .unmodelled)
        return t
    }()

    /// A short name for a kind in the "estimate incomplete" note.
    static func name(_ kind: UInt32) -> String {
        switch kind {
        case N60_STAGE_EXTERNAL.rawValue: return "Audio Unit rack"
        default: return "stage \(kind)"
        }
    }
}

/// One output's headroom estimate.
struct OutputHeadroom: Equatable, Sendable {
    var lane: Int
    /// The highest composite gain of everything that reaches this output (dB), this output's own trim taken out, and where it is.
    var peakGainDB: Double
    var peakHz: Double
    /// E38 S46 (G179): the peak is the last point looked at, just below half the sample rate: the gain still rises there (a high
    /// shelf), so the point's frequency says nothing about the sound.
    var peakIsAtBandTop = false
    /// The lowest limiter ceiling on this output (dBFS): the user limiter when on, and the hard limit.
    var ceilingDB: Double
    /// The attenuation that keeps a full-scale input under the ceiling with the true-peak margin; 0 when none is needed.
    var neededDB: Double
    /// The trim already in the graph for this output (dB, 0 or negative).
    var currentTrimDB: Double
    /// Names of stages the model could not bound; non-empty means `neededDB` is not trustworthy and Apply skips the output.
    var incomplete: [String]
    /// E38 S41 (G166): the programme of this output is silent (volume 0, mute, full balance), but something added after the
    /// volume still plays (Quiet Zone, armed room treatment). A trim measured now would be the added signal's, not the programme's.
    var programmeIsSilent = false
    /// The Quiet Zone signal takes so much of the ceiling that no reasonable trim makes room for it (a trim cannot lower
    /// it), and with the present trim the sum can pass the ceiling. `neededDB` then covers the programme alone.
    var injectionOverCeiling = false
    /// `neededDB` covers the programme alone (see above), so Apply may deepen the present trim but never raise it.
    var needIsProgrammeOnly = false
    /// An armed room treatment plays here, made from other outputs too: this output's own trim does not lower that part.
    var includesOtherOutputs = false
    /// False for a routed output (E38 S42, G168): the graph applies the trims to the programme ahead of the crossover, so this
    /// output has none of its own. Its figure counts every programme it takes with that programme's own trim, as played.
    var hasOwnTrim = true

    var isComplete: Bool { incomplete.isEmpty }
    /// Nothing reaches this output (for example volume 0, mute or a full balance): there is no peak to show.
    var isSilent: Bool { peakGainDB <= -200 }
    /// The trim is within 0.05 dB of what the output needs (or above it).
    var isSatisfied: Bool { currentTrimDB <= -neededDB + 0.05 }
    /// With the present trim, a full-scale input would still reach the limiter.
    var limiterPredicted: Bool { neededDB + currentTrimDB > 0.05 || injectionOverCeiling }
    /// Apply may set this output's trim: the estimate is complete and what it measured follows this output's trim.
    var acceptsTrim: Bool { isComplete && hasOwnTrim && !isSilent && !programmeIsSilent && !includesOtherOutputs }
    /// Why Apply leaves this output alone; nil when it may set its trim.
    var applySkipReason: String? {
        if !isComplete { return "the estimate is incomplete" }
        if !hasOwnTrim { return "a crossover output has no trim of its own" }
        if isSilent || programmeIsSilent { return "no programme reaches it now" }
        if includesOtherOutputs { return "part of this comes from other outputs, which its trim cannot lower" }
        return nil
    }
    /// The trim Apply sets: the need rounded up to 0.1 dB, never a boost, never below the settings range.
    var appliedTrimDB: Double {
        let trim = neededDB <= 0.001 ? 0 : max(OutputProtectionSettings.trimRangeDB.lowerBound, -(neededDB * 10).rounded(.up) / 10)
        return needIsProgrammeOnly ? min(trim, currentTrimDB) : trim
    }
}

enum HeadroomAssistant {
    /// Settings with every complete output's trim set from `results`; incomplete outputs and those whose programme is silent
    /// keep their trim, so a trim never comes from an added signal alone.
    static func applying(_ results: [OutputHeadroom], to settings: OutputProtectionSettings) -> OutputProtectionSettings {
        var next = settings
        for result in results where result.acceptsTrim {
            var lane = next.lane(result.lane)
            lane.trimDB = result.appliedTrimDB
            next.set(lane, at: result.lane)
        }
        return next
    }
}

/// Runs the model off the main actor (design note 10: recompute on every published snapshot, never on the UI thread).
enum HeadroomRecompute {
    static func run(
        spec: UnifiedGraphSpec, laneCount: Int, strict: Bool, trimsDB: [Int: Double],
        observe: (@Sendable () -> Void)? = nil
    ) async -> [OutputHeadroom] {
        await Task.detached(priority: .utility) {
            observe?()
            return HeadroomModel(spec: spec, laneCount: laneCount, strict: strict, trimsDB: trimsDB).analyse()
        }.value
    }
}

/// Keeps the headroom rows with what plays: recomputes when the published graph, the trims or the options change (a volume move,
/// Quiet Zone starting, an EQ edit), checked twice a second. Used by the Outputs list and the routed card (E38 S42).
@MainActor
enum HeadroomFollower {
    struct Input: Equatable {
        var spec: UnifiedGraphSpec
        var laneCount: Int
        var strict: Bool
        var trimsDB: [Int: Double] = [:]
    }

    static func run(
        every interval: Duration = .milliseconds(500), read: () -> Input?, publish: ([OutputHeadroom]) -> Void
    ) async {
        // The rows on screen stay until the first figures are in: a changed option starts this anew, and must not blank them (G176).
        var last: Input??
        while !Task.isCancelled {
            let input = read()
            if last != .some(input) {
                last = .some(input)
                var results: [OutputHeadroom] = []
                if let input {
                    results = await HeadroomRecompute.run(
                        spec: input.spec, laneCount: input.laneCount, strict: input.strict, trimsDB: input.trimsDB)
                }
                guard !Task.isCancelled else { return }
                publish(results)
            }
            try? await Task.sleep(for: interval)
        }
    }
}

/// Sample rate: the core evaluates on a 1/48-octave grid from 10 Hz to 0.45 fs, so every device rate to 384 kHz is covered.
/// Follows the published stages lane by lane. Pure and deterministic; allocates freely (control or worker thread only).
struct HeadroomModel {
    let spec: UnifiedGraphSpec
    let laneCount: Int
    let strict: Bool
    /// The assistant trims already applied by the graph, subtracted again so `neededDB` is the total need.
    let trimsDB: [Int: Double]

    // MARK: Internal description

    private struct Stage: Equatable {
        var kind: UInt32
        var params: [Float] = []
        var taps: [Float] = []
    }

    private struct Path: Equatable {
        var combine: UInt32
        var stages: [Stage]
    }

    /// E38 S41 (G166): what is added to a lane after its volume, balance and trim, at its own level. `level` is the amplitude of
    /// an independent source (Quiet Zone). `feeds` are the lanes an armed routed room treatment listens to (nil = silent),
    /// with the core's weights of the source that plays on this lane; `ownFeed` is the feed that is this lane's own programme.
    private struct Injection {
        var level = 0.0
        var feeds: [(paths: [Path], tail: [Stage])?] = []
        var weights: [Double] = []
        var ownFeed: Int?
        var feedMaxHz = 0.0
        /// Stages after the injection (the way crossover, driver FIR and delay).
        var after: [Stage] = []
    }

    /// A lane is a sum of paths plus stages after the sum. `silent` lanes carry no programme (volume 0, or cleared by a bass
    /// manager or route); a silent lane can still have an `injection`.
    private struct Lane {
        var paths: [Path] = [Path(combine: UInt32(N60_HEADROOM_COMBINE_COHERENT), stages: [])]
        var tail: [Stage] = []
        var silent = false
        var incomplete: Set<String> = []
        /// Binaural ears: one complete path set per further orientation set (`paths` is set 0). The ear's peak is the highest of
        /// the sets, because a head-tracking blend of two sets never exceeds the larger of the two at any frequency.
        var alternatives: [[Path]] = []
        var injection: Injection?
        /// Filled by a ROUTE: the trims sit ahead of it, so the lane has none of its own.
        var routed = false
        var playsNothing: Bool { silent && injection == nil }

        mutating func append(_ stage: Stage) {
            injection?.after.append(stage)
            if silent { return }
            if paths.count == 1 && alternatives.isEmpty { paths[0].stages.append(stage) } else { tail.append(stage) }
        }

        /// The paths with this lane's tail folded in (distributive for gain, EQ and delay; a power path stays a power path).
        var flattened: [Path] {
            tail.isEmpty ? paths : paths.map { Path(combine: $0.combine, stages: $0.stages + tail) }
        }
    }

    private static let pairKinds: Set<UInt32> = [
        N60_STAGE_CROSSFEED, N60_STAGE_CROSSTALK, N60_STAGE_HEADPHONE, N60_STAGE_IMAGE,
        N60_STAGE_LOUDNESS, N60_STAGE_MULTIBAND, N60_STAGE_STEREO_CROSSOVER, N60_STAGE_MS_ENCODE, N60_STAGE_MS_DECODE,
        N60_STAGE_CLEANUP, N60_STAGE_DEESS,
    ].reduce(into: Set<UInt32>()) { $0.insert($1.rawValue) }

    private static func gainStage(_ linear: Double) -> Stage {
        Stage(kind: UInt32(N60_HEADROOM_STAGE_GAIN), params: [Float(linear)])
    }

    private static func gainDB(_ db: Double) -> Stage { gainStage(n60_measure_db_to_gain(db)) }

    private static func peqStages(_ sections: [(type: Float, hz: Float, db: Float, q: Float)]) -> [Stage] {
        stride(from: 0, to: sections.count, by: 16).map { start in
            Stage(kind: UInt32(N60_HEADROOM_STAGE_PEQ),
                  params: sections[start..<min(start + 16, sections.count)].flatMap { [$0.type, $0.hz, $0.db, $0.q] })
        }
    }

    private static let butterworthQ: Float = 0.70710678

    // MARK: Walk

    func analyse() -> [OutputHeadroom] {
        let lanes = walk(separateInjections: true)
        return (0..<laneCount).map { index in
            var out = estimate(lanes, index: index)
            out.hasOwnTrim = index >= lanes.count || !lanes[index].routed
            out.peakIsAtBandTop = out.peakHz >= N60_HEADROOM_TOP_FRACTION * spec.sampleRate * (1 - 1e-6)
            return out
        }
    }

    private func estimate(_ lanes: [Lane], index: Int) -> OutputHeadroom {
        let ceiling = ceilingDB(lane: index)
        // A saved trim at a routed output's index belongs to another layout; the graph does not apply it here.
        let trim = index < lanes.count && lanes[index].routed ? 0 : trimsDB[index] ?? 0
        guard index < lanes.count else {
            return OutputHeadroom(lane: index, peakGainDB: -200, peakHz: 0, ceilingDB: ceiling, neededDB: 0,
                                  currentTrimDB: trim, incomplete: ["lane missing from graph"])
        }
        let lane = lanes[index]
        var incomplete = lane.incomplete
        if let injection = lane.injection {
            return injected(lane, injection, index: index, ceiling: ceiling, trim: trim)
        }
        if lane.silent {
            return OutputHeadroom(lane: index, peakGainDB: -200, peakHz: 0, ceilingDB: ceiling, neededDB: 0,
                                  currentTrimDB: trim, incomplete: incomplete.sorted())
        }
        var peak = -200.0, hz = 0.0
        var best: n60_headroom_result?
        var failed = false
        for set in [lane.paths] + lane.alternatives {
            guard let result = evaluate(paths: set, tail: lane.tail, ceiling: ceiling) else { failed = true; break }
            if best == nil || result.peak_gain_db > best!.peak_gain_db { best = result }
        }
        if !failed, let result = best {
            peak = result.peak_gain_db - trim
            hz = result.peak_hz
        } else {
            incomplete.insert("evaluation failed")
        }
        let needed = max(0, peak + N60_HEADROOM_TRUE_PEAK_MARGIN_DB - ceiling)
        return OutputHeadroom(lane: index, peakGainDB: peak, peakHz: hz, ceilingDB: ceiling, neededDB: needed,
                              currentTrimDB: trim, incomplete: incomplete.sorted())
    }

    /// An output with an injection: the core adds it to the programme at its own level (`n60_headroom_evaluate_injected`).
    private func injected(_ lane: Lane, _ injection: Injection, index: Int, ceiling: Double, trim: Double) -> OutputHeadroom {
        var out = OutputHeadroom(lane: index, peakGainDB: -200, peakHz: 0, ceilingDB: ceiling, neededDB: 0,
                                 currentTrimDB: trim, incomplete: lane.incomplete.sorted())
        var worst: n60_headroom_injected_result?
        for set in lane.silent ? [nil] : ([lane.paths] + lane.alternatives).map(Optional.some) {
            guard let result = evaluate(programme: set.map { ($0, lane.tail) }, injection: injection, ceiling: ceiling, trim: trim) else {
                out.incomplete = lane.incomplete.union(["evaluation failed"]).sorted()
                return out
            }
            if worst == nil || result.peak_gain_db > worst!.peak_gain_db { worst = result }
        }
        guard let worst else { return out }
        out.peakGainDB = worst.peak_gain_db
        out.peakHz = worst.peak_hz
        out.neededDB = worst.required_trim_db
        out.programmeIsSilent = lane.silent
        out.injectionOverCeiling = worst.trim_fits == 0 && worst.over_at_trim == 1
        out.needIsProgrammeOnly = worst.trim_fits == 0
        out.includesOtherOutputs = !injection.feeds.isEmpty
        return out
    }

    /// The total weighted level of the graph (E12 S28b2, blind-listening level match). Sums the pink-noise power of every
    /// output lane that carries sound, relative to a flat unity chain on that lane, so a flat two-lane chain reads 2.0
    /// (twice the one-lane power). `incomplete` names stages the model could not describe: the level is then approximate.
    /// Electrical model only: no room, no ear. An injection stays a multiple of the lane here, as before E38 S41: both sides of
    /// a comparison carry it, and the level match follows the programme.
    func analyseLevel() -> (powerRatio: Double, incomplete: [String])? {
        let lanes = walk(separateInjections: false)
        var total = 0.0
        var incomplete = Set<String>()
        for index in 0..<min(laneCount, lanes.count) {
            let lane = lanes[index]
            incomplete.formUnion(lane.incomplete)
            if lane.silent { continue }
            guard let result = evaluateLevel(paths: lane.paths, tail: lane.tail) else { return nil }
            total += result.power_ratio
        }
        guard total > 0, total.isFinite else { return nil }
        return (total, incomplete.sorted())
    }

    /// The lowest ceiling of a limiter stage that covers `lane` (the user limiter when on, and the hard limit).
    private func ceilingDB(lane: Int) -> Double {
        var ceiling = 0.0
        for stage in spec.stages where stage.kind == N60_STAGE_PROTECTION.rawValue && stage.params.count > 1 && stage.params[0] == 1 {
            if lanes(of: stage).contains(lane) { ceiling = min(ceiling, Double(stage.params[1])) }
        }
        return ceiling
    }

    private func lanes(of stage: UnifiedGraphStageSpec) -> [Int] {
        let count = Int(spec.outputChannels)
        if stage.laneMask != 0 { return (0..<min(count, 64)).filter { stage.laneMask & (UInt64(1) << UInt64($0)) != 0 } }
        if stage.laneA == N60_LANE_ALL { return Array(0..<count) }
        if Self.pairKinds.contains(stage.kind) {
            return stage.laneA == stage.laneB ? [Int(stage.laneA)] : [Int(stage.laneA), Int(stage.laneB)]
        }
        return [Int(stage.laneA)]
    }

    /// `separateInjections` keeps what is added after the volume apart from the programme (`Lane.injection`).
    private func walk(separateInjections: Bool) -> [Lane] {
        let count = Int(spec.outputChannels)
        var lanes = [Lane](repeating: Lane(), count: count)
        let ordered = spec.stages.enumerated().sorted {
            let a = UnifiedGraphProgramDSP.position(of: $0.element.kind), b = UnifiedGraphProgramDSP.position(of: $1.element.kind)
            return (a, $0.offset) < (b, $1.offset)
        }.map(\.element)
        for stage in ordered {
            let kind = stage.kind
            guard let cls = HeadroomStageKind.classify(kind) else {
                for index in self.lanes(of: stage) where index < count { lanes[index].incomplete.insert("stage \(kind)") }
                continue
            }
            let p = stage.params
            let selected = self.lanes(of: stage).filter { $0 < count }
            func each(_ add: (Int) -> [Stage]) {
                for index in selected where !lanes[index].playsNothing { for s in add(index) { lanes[index].append(s) } }
            }
            switch cls {
            case .passive: continue
            case .unmodelled:
                // Quiet Zone's own feed passes the programme lanes as they are, for the level match too (E38 S45, G177;
                // the live comparison plans its sides without the feed, so this only keeps the two readings alike).
                if stage.externalPassesProgramme { continue }
                let name = HeadroomStageKind.name(kind)
                let affected = kind == N60_STAGE_BINAURAL.rawValue ? Array(0..<count) : selected
                for index in affected { lanes[index].incomplete.insert(name) }
                continue
            case .modelled, .bounded: break
            }
            switch kind {
            case N60_STAGE_GAIN.rawValue, N60_STAGE_OUTPUT_GAIN.rawValue:
                guard let g = p.first else { continue }
                // Volume 0, mute or a full balance (E38 G165): the lane carries nothing.
                if g == 0 { for index in selected { lanes[index].silent = true; lanes[index].injection = nil } } else { each { _ in [Self.gainStage(Double(g))] } }
            case N60_STAGE_PEQ.rawValue:
                let stages = Self.peqSpecStages(p)
                each { _ in stages }
            case N60_STAGE_DYN_EQ.rawValue:
                each { _ in [Stage(kind: UInt32(N60_HEADROOM_STAGE_DYN_EQ), params: p)] }
            case N60_STAGE_FIR.rawValue, N60_STAGE_ROOM_FIR.rawValue, N60_STAGE_SPEAKER_IR.rawValue, N60_STAGE_DRIVER_FIR.rawValue:
                guard !p.isEmpty else { continue }
                each { _ in [Stage(kind: UInt32(N60_HEADROOM_STAGE_FIR), taps: p)] }
            case N60_STAGE_COMPRESSOR.rawValue, N60_STAGE_CORE_DYNAMICS.rawValue:
                each { _ in [Stage(kind: UInt32(N60_HEADROOM_STAGE_COMPRESSOR), params: p)] }
            case N60_STAGE_DELAY.rawValue, N60_STAGE_LANE_DELAY.rawValue, N60_STAGE_SOURCE_DELAY.rawValue:
                guard let frames = p.first else { continue }
                each { _ in [Stage(kind: UInt32(N60_HEADROOM_STAGE_DELAY), params: [frames])] }
            case N60_STAGE_AMBIENT.rawValue:
                guard p.count >= 10 else { continue }
                var s = [Self.gainDB(Double(p[0]))]
                s += Self.peqStages([(1, p[1], p[2], p[3]), (0, p[4], p[5], p[6]), (2, p[7], p[8], p[9])])
                each { _ in s }
            case N60_STAGE_ROOM_FIR_TWO_BAND.rawValue, N60_STAGE_DRIVER_FIR_TWO_BAND.rawValue:
                if let taps = Self.twoBandEquivalentTaps(p) {
                    each { _ in [Stage(kind: UInt32(N60_HEADROOM_STAGE_FIR), taps: taps)] }
                } else {
                    for index in selected { lanes[index].incomplete.insert("two-band FIR") }
                }
            case N60_STAGE_BINAURAL.rawValue:
                binaural(&lanes, stage: stage, sources: selected)
            case N60_STAGE_BASS_MGMT.rawValue:
                bassManage(&lanes, stage: stage, mask: selected)
            case N60_STAGE_ROUTE.rawValue:
                route(&lanes, stage: stage, destinations: selected)
            case N60_STAGE_XOVER.rawValue:
                guard p.count >= 14 else { continue }
                let n = Int(p[13])
                var s = [Self.gainDB(Double(p[6]))]
                if p[8] == 1 {
                    if let lt = linkwitzTransform(p) { s.append(lt) } else {
                        for index in selected { lanes[index].incomplete.insert("Linkwitz transform") }
                    }
                }
                if n > 0, p.count >= 14 + 4 * n {
                    s += Self.peqStages((0..<n).map { (p[14 + 4 * $0], p[15 + 4 * $0], p[16 + 4 * $0], p[17 + 4 * $0]) })
                }
                each { _ in s }
            default:
                boundedGain(kind: kind, params: p, selected: selected, lanes: &lanes, separateInjections: separateInjections)
            }
        }
        return lanes
    }

    /// PEQ sections of the graph (types 0..8 and the matched 16..24, and 9 plus 10 as one prepared biquad) as core stages, in order.
    private static func peqSpecStages(_ p: [Float]) -> [Stage] {
        var out: [Stage] = []
        var run: [(type: Float, hz: Float, db: Float, q: Float)] = []
        func flush() { out += peqStages(run); run = [] }
        var i = 0
        while i + 3 < p.count {
            let type = p[i]
            if type == 9, i + 7 < p.count, p[i + 4] == 10 {
                flush()
                // Deviation form (E23 S1b): the core rebuilds it in double, which a low corner at a high rate needs.
                let kind = p[i + 7] != 0 ? N60_HEADROOM_STAGE_DEVIATION : N60_HEADROOM_STAGE_BIQUAD
                out.append(Stage(kind: UInt32(kind), params: [p[i + 1], p[i + 2], p[i + 3], p[i + 5], p[i + 6]]))
                i += 8
                continue
            }
            run.append((type, p[i + 1], p[i + 2], p[i + 3]))
            i += 4
        }
        flush()
        return out
    }

    /// Worst-case gains of the bounded kinds, derived from their parameters (see the stage documentation in `n60/graph.h`).
    private func boundedGain(
        kind: UInt32, params p: [Float], selected: [Int], lanes: inout [Lane], separateInjections: Bool
    ) {
        func add(_ linear: Double, to indices: [Int]) {
            guard linear.isFinite, abs(linear - 1) > 1e-9 else { return }
            for index in indices where !lanes[index].playsNothing { lanes[index].append(Self.gainStage(linear)) }
        }
        switch kind {
        case N60_STAGE_CROSSTALK.rawValue:
            // E35 S2 (graph ABI v58): [3] is the designer's headroom_db at strength 1, the larger of the a-priori bound and
            // the realised row gain max_i (|C_i0| + |C_i1|), so a full-scale signal on both inputs at once is covered. A mix
            // (1 - s) I + s C never exceeds max(1, that gain), so the strength-1 figure bounds every strength.
            if p.count > 3 { add(n60_measure_db_to_gain(Double(max(0, p[3]))), to: selected) }
        case N60_STAGE_UPMIX.rawValue:
            // E14 S2: per bin the upmix keeps the input power, so one output lane carries at most the power of both front
            // lanes: +3 dB over a full-scale lane (a centred tone moved wholly to the centre, or anti-phase ambience on one
            // surround). The pass-through is unity. The LFE lane (role in params[2 + k]) is never written.
            let ordered = selected.sorted()
            let lanesUp = ordered.enumerated().filter { k, _ in
                2 + k >= p.count || UInt32(p[2 + k]) != N60_ROLE_LFE.rawValue
            }.map(\.element)
            add(2.0.squareRoot(), to: lanesUp)
        case N60_STAGE_IMAGE.rawValue:
            // A widener scales the side signal by up to the widest band width, so a fully out-of-phase input gains that much.
            if p.count >= 8, p[1] == 1 { add(max(1, Double(max(p[5], p[6], p[7]))), to: selected) }
        case N60_STAGE_LOUDNESS.rawValue:
            guard p.count >= 21 else { return }
            var boost = 0.0
            if p[0] == 1 { boost += Double(p[3]) }
            if p[6] == 1 { boost += Double(p[11]) }
            if p[14] == 1 { boost += Double(p[20]) }
            add(n60_measure_db_to_gain(boost), to: selected)
        case N60_STAGE_MULTIBAND.rawValue:
            if p.count >= 26, p[0] == 1 { add(n60_measure_db_to_gain(Double(max(0, p[23], p[24], p[25]))), to: selected) }
        case N60_STAGE_STEREO_CROSSOVER.rawValue:
            // Mains high-pass plus the sub low-pass at gain g recombine to at most 1 + |g - 1|.
            if p.count > 3 { add(1 + abs(Double(p[3]) - 1), to: selected) }
        case N60_STAGE_ANC_INJECT.rawValue:
            // Only when authorised: the (at most full-scale) source lane is added at gain dB.
            guard p.count > 2, p[1] == 1 else { return }
            let gain = n60_measure_db_to_gain(Double(min(0, p[2])))
            // It is added after the volume, balance and trim, so it has a level of its own (E38 S41, G166).
            if separateInjections {
                for index in selected {
                    // The configuration refuses a treatment and Quiet Zone together; their stages after the injection differ.
                    if lanes[index].injection?.feeds.isEmpty == false { lanes[index].incomplete.insert("Quiet Zone with room treatment") }
                    if lanes[index].injection == nil { lanes[index].injection = Injection() }
                    lanes[index].injection!.level += gain
                }
                return
            }
            add(1 + gain, to: selected)
            // It is injected after the volume, so a lane at volume 0 still plays it, and only it (E38 G165).
            for index in selected where lanes[index].silent {
                var injected = Lane()
                injected.incomplete = lanes[index].incomplete
                injected.append(Self.gainStage(gain))
                lanes[index] = injected
            }
        case N60_STAGE_MIMO.rawValue:
            // Row s of the treatment: the program path plus the realised correction, bounded by the DTFT of the taps
            // (n60_headroom_mimo_term). Source s is the s-th selected lane; an unarmed stage passes the program through.
            for (source, index) in selected.enumerated() where !lanes[index].silent {
                var peakDB = 0.0, hz = 0.0
                let status = p.withUnsafeBufferPointer {
                    n60_headroom_mimo_term(spec.sampleRate, $0.baseAddress, UInt32($0.count), UInt32(source), &peakDB, &hz)
                }
                if status == N60_HEADROOM_OK { add(n60_measure_db_to_gain(peakDB), to: [index]) } else { lanes[index].incomplete.insert("MIMO treatment") }
            }
        case N60_STAGE_MIMO_ROUTED.rawValue:
            // E19 S10 (design note 10, G5): the delta of speaker s lands on each of its in-band way lanes, so every injection lane
            // takes row s's term (the filters are the unrouted layout; the injection table follows them).
            guard p.count > 8 else { return }
            let sources = Int(p[2]), taps = Int(p[1]), core = 8 + sources + sources * sources * taps
            guard sources >= 1, taps >= 1, p.count == core + 5 * sources else { return }
            let filters = Array(p[0..<core])
            // Armed ([4]) and not tripped ([5]) it adds a correction made from other lanes, after volume and balance. Unarmed it
            // adds nothing: the figure then stays the design check's, the programme scaled by the treatment's peak gain.
            if separateInjections, p[4] == 1, p[5] == 0 {
                injectTreatment(&lanes, filters: filters, table: Array(p[core...]), selected: selected)
                return
            }
            for source in 0..<sources {
                var targets: [Int] = []
                for slot in 0..<4 {
                    let position = Int(p[core + 5 * source + 1 + slot])
                    if position >= 0, position < selected.count, !lanes[selected[position]].silent { targets.append(selected[position]) }
                }
                guard !targets.isEmpty else { continue }
                var peakDB = 0.0, hz = 0.0
                let status = filters.withUnsafeBufferPointer {
                    n60_headroom_mimo_term(spec.sampleRate, $0.baseAddress, UInt32($0.count), UInt32(source), &peakDB, &hz)
                }
                if status == N60_HEADROOM_OK { add(n60_measure_db_to_gain(peakDB), to: targets) } else {
                    for lane in targets { lanes[lane].incomplete.insert("MIMO treatment") }
                }
            }
        case N60_STAGE_HEADPHONE.rawValue:
            guard p.count >= 11 else { return }
            let nA = Int(p[9]), nB = Int(p[10])
            guard nA >= 0, nB >= 0, p.count >= 11 + 4 * (nA + nB) else { return }
            let mix = 1 + 0.5 * Double(max(0, p[1]))
            func side(_ gainDB: Float, _ first: Int, _ n: Int) -> [Stage] {
                [Self.gainDB(Double(p[0] + gainDB)), Self.gainStage(mix)]
                    + Self.peqStages((0..<n).map { (p[first + 4 * $0], p[first + 4 * $0 + 1], p[first + 4 * $0 + 2], p[first + 4 * $0 + 3]) })
            }
            if let a = selected.first, !lanes[a].silent { side(p[5], 11, nA).forEach { lanes[a].append($0) } }
            if selected.count > 1, !lanes[selected[1]].silent { side(p[6], 11 + 4 * nA, nB).forEach { lanes[selected[1]].append($0) } }
        default:
            break
        }
    }

    /// E38 S41 (G166): every in-band way lane of speaker s gets the correction made from what each source's lane carries now, so a
    /// side the balance has silenced still counts it. The core supplies the weights (one design per source, shared by its ways).
    private func injectTreatment(_ lanes: inout [Lane], filters: [Float], table: [Float], selected: [Int]) {
        let sources = Int(filters[2]), before = lanes
        let inputs = (0..<sources).map { Int(table[5 * $0]) }
        guard inputs.allSatisfy({ selected.indices.contains($0) }) else {
            for index in selected { lanes[index].incomplete.insert("MIMO treatment") }
            return
        }
        let feedLanes = inputs.map { before[selected[$0]] }
        let feeds = feedLanes.map { $0.silent ? nil : (paths: $0.paths, tail: $0.tail) }
        let incomplete = feedLanes.reduce(into: Set<String>()) { $0.formUnion($1.incomplete) }
        for source in 0..<sources {
            let targets = (0..<4).map { Int(table[5 * source + 1 + $0]) }.filter { selected.indices.contains($0) }.map { selected[$0] }
            guard !targets.isEmpty else { continue }
            var rows: UInt32 = 0, maxHz = 0.0
            var weights = [Double](repeating: 0, count: Int(N60_HEADROOM_MIMO_MAX_ROWS) * (sources + 1))
            let status = n60_headroom_mimo_weights(
                spec.sampleRate, filters, UInt32(filters.count), UInt32(source), &weights, UInt32(weights.count), &rows, &maxHz)
            guard status == N60_HEADROOM_OK else {
                for index in targets { lanes[index].incomplete.insert("MIMO treatment") }
                continue
            }
            weights.removeLast(weights.count - Int(rows) * (sources + 1))
            for index in targets {
                let own = before[index]
                let isFeed = !own.silent && feeds[source].map { $0.paths == own.paths && $0.tail == own.tail } == true
                lanes[index].incomplete.formUnion(incomplete)
                lanes[index].injection = Injection(
                    feeds: feeds, weights: weights, ownFeed: isFeed ? source : nil, feedMaxHz: maxHz)
            }
        }
    }

    // MARK: Linkwitz transform, two-band FIR and binaural

    /// The Linkwitz transform of an XOVER stage; the core designs it in double, as the graph's XOVER stage does.
    private func linkwitzTransform(_ p: [Float]) -> Stage? {
        guard p.count >= 13 else { return nil }
        var cascade = n60_xover_cascade()
        guard n60_xover_linkwitz(Double(p[9]), Double(p[10]), Double(p[11]), Double(p[12]), spec.sampleRate, &cascade) == Int32(N60_XOVER_OK) else { return nil }
        return Stage(kind: UInt32(N60_HEADROOM_STAGE_LINKWITZ), params: [p[9], p[10], p[11], p[12]])
    }

    /// One full-rate FIR with the response of a two-band stage (`n60/graph.h`, "Two-band room FIR"), designed by the core
    /// (`n60_headroom_two_band_taps`, E21 S15 part 3n): the full-rate taps after the pure delay E plus the low taps
    /// zero-stuffed and smoothed by the image-rejection low-pass. Nil when the stage is malformed or the equivalent filter
    /// would exceed the core's tap limit (the output then reports an incomplete estimate).
    static func twoBandEquivalentTaps(_ p: [Float]) -> [Float]? {
        var count: UInt32 = 0
        guard n60_headroom_two_band_taps(p, UInt32(clamping: p.count), nil, 0, &count) == N60_HEADROOM_ERR_ARGUMENT,
              count > 0 else { return nil }
        var out = [Float](repeating: 0, count: Int(count))
        guard n60_headroom_two_band_taps(p, UInt32(clamping: p.count), &out, count, &count) == N60_HEADROOM_OK else { return nil }
        return out
    }

    /// BINAURAL: each ear is the sum, over the source lanes, of the source (as it reaches the stage) through its ear response.
    /// Sources combine as the bass sums do (front pair coherent, the rest as power, everything coherent when Strict). The
    /// equal-ear source uses the mean of its two responses for both ears.
    private func binaural(_ lanes: inout [Lane], stage: UnifiedGraphStageSpec, sources: [Int]) {
        let p = stage.params
        let count = lanes.count
        let ears = [Int(stage.laneA), Int(stage.laneB)]
        let ordered = sources.sorted()
        func fail() {
            for index in Set(ordered + ears) where index >= 0 && index < count { lanes[index].incomplete.insert("binaural rendering") }
        }
        guard p.count >= 12, ears.allSatisfy({ $0 >= 0 && $0 < count }), ears[0] != ears[1], !ordered.isEmpty,
              p[3] >= 1, p[4] >= 1 else { return fail() }
        let taps = Int(p[3]), sets = Int(p[4]), n = ordered.count, equalEar = Int(p[8])
        // ABI v38 (E13 S4): [10] = tail taps T; the late tails (shared by every orientation) follow the early responses.
        // ABI v39 (E13 S5): [11] = elevation sets E; when E >= 1 a pitch start and step and one delay per (set, source, ear)
        // follow the tails. The delays move each response in time without changing its magnitude, and the stage blends
        // the onset-aligned sets with weights that sum to one, so every blend stays within the grid sets' peak: the
        // alternatives below (one per set) already bound it. The extension is therefore skipped, not modelled.
        let tailTaps = Int(p[10])
        let extraCount = p[11] != 0 ? 2 + sets * n * 2 : 0
        guard p[10] >= 0, p[11] >= 0, p[11].isFinite, sets <= Int(N60_GRAPH_BINAURAL_MAX_SETS), taps <= Int(N60_GRAPH_BINAURAL_MAX_TAPS),
              p.count == 12 + sets * n * 2 * taps + n * 2 * tailTaps + extraCount else { return fail() }
        let tailBase = 12 + sets * n * 2 * taps
        let before = lanes
        var incomplete = Set<String>()
        for index in ordered { incomplete.formUnion(before[index].incomplete) }
        let front = Set(ordered.prefix(2))
        func response(set: Int, source: Int, ear: Int) -> [Float] {
            // The full response is the set's early taps followed by the shared tail (tail tap i is response tap taps + i).
            let base = 12 + ((set * n + source) * 2) * taps
            let tb = tailBase + source * 2 * tailTaps
            if source == equalEar {
                return (0..<taps).map { 0.5 * (p[base + $0] + p[base + taps + $0]) }
                    + (0..<tailTaps).map { 0.5 * (p[tb + $0] + p[tb + tailTaps + $0]) }
            }
            return Array(p[(base + ear * taps)..<(base + (ear + 1) * taps)])
                + Array(p[(tb + ear * tailTaps)..<(tb + (ear + 1) * tailTaps)])
        }
        var earLanes = [Lane(), Lane()]
        for ear in 0..<2 {
            var perSet: [[Path]] = []
            for set in 0..<sets {
                var paths: [Path] = []
                for (k, index) in ordered.enumerated() where !before[index].silent {
                    for var path in before[index].flattened {
                        path.stages.append(Stage(kind: UInt32(N60_HEADROOM_STAGE_FIR), taps: response(set: set, source: k, ear: ear)))
                        path.combine = UInt32(front.contains(index) ? N60_HEADROOM_COMBINE_COHERENT : N60_HEADROOM_COMBINE_POWER)
                        paths.append(path)
                    }
                }
                perSet.append(paths)
            }
            var lane = Lane()
            lane.paths = perSet[0]
            lane.alternatives = Array(perSet.dropFirst())
            lane.silent = lane.paths.isEmpty
            lane.incomplete = incomplete
            earLanes[ear] = lane
        }
        for index in ordered where !ears.contains(index) {
            lanes[index].silent = true
            lanes[index].paths = []
            lanes[index].tail = []
        }
        lanes[ears[0]] = earLanes[0]
        lanes[ears[1]] = earLanes[1]
    }

    // MARK: Bass management and routing

    private func bassManage(_ lanes: inout [Lane], stage: UnifiedGraphStageSpec, mask: [Int]) {
        let p = stage.params
        guard p.count >= 9 else { for index in mask { lanes[index].incomplete.insert("bass management") }; return }
        let crossover = p[0], redirect = Double(p[1])
        let lfeLane = Int(p[3])
        let count = lanes.count
        // Sub blocks: sub 0 then the extension.
        struct Sub { var lane: Int; var gainDB: Double; var inverted: Bool; var sections: [(type: Float, hz: Float, db: Float, q: Float)] }
        func sections(at start: Int, count n: Int) -> [(type: Float, hz: Float, db: Float, q: Float)]? {
            guard n >= 0, p.count >= start + 4 * n else { return nil }
            return (0..<n).map { (p[start + 4 * $0], p[start + 4 * $0 + 1], p[start + 4 * $0 + 2], p[start + 4 * $0 + 3]) }
        }
        let n0 = Int(p[8])
        guard let s0 = sections(at: 9, count: n0) else { for index in mask { lanes[index].incomplete.insert("bass management") }; return }
        var subs = [Sub(lane: Int(p[2]), gainDB: Double(p[6]), inverted: p[7] == 1, sections: s0)]
        var cursor = 9 + 4 * n0
        var hostWeighted = false
        var customSplit = false
        if p.count > cursor {
            let word = Int(p[cursor]); cursor += 1
            hostWeighted = word >= 8
            for _ in 0..<(word % 8) {
                guard p.count >= cursor + 4, let s = sections(at: cursor + 4, count: Int(p[cursor + 3])) else {
                    for index in mask { lanes[index].incomplete.insert("bass management") }; return
                }
                subs.append(Sub(lane: Int(p[cursor]), gainDB: Double(p[cursor + 1]), inverted: p[cursor + 2] == 1, sections: s))
                cursor += 4 + 4 * Int(p[cursor + 3])
            }
            customSplit = p.count >= cursor + 4
        }
        let norm = hostWeighted ? 1.0 : 1.0 / Double(subs.count)
        let lowPass: [Stage] = customSplit ? [] : (0..<2).map { _ in
            Stage(kind: UInt32(N60_HEADROOM_STAGE_PEQ), params: [3, crossover, 0, Self.butterworthQ])
        }
        let highPass: [Stage] = customSplit ? [] : (0..<2).map { _ in
            Stage(kind: UInt32(N60_HEADROOM_STAGE_PEQ), params: [4, crossover, 0, Self.butterworthQ])
        }
        // The front pair is the first two main lanes; the rest add as power unless Strict (owner Q3).
        let front = Set(mask.sorted().prefix(2))
        var sources: [(path: Path, lane: Int)] = []
        for index in mask.sorted() where !lanes[index].silent {
            for var path in lanes[index].flattened {
                path.stages += lowPass + [Self.gainDB(redirect)]
                path.combine = UInt32(front.contains(index) ? N60_HEADROOM_COMBINE_COHERENT : N60_HEADROOM_COMBINE_POWER)
                sources.append((path, index))
            }
        }
        if lfeLane >= 0, lfeLane < count, !lanes[lfeLane].silent, !subs.contains(where: { $0.lane == lfeLane }) {
            for var path in lanes[lfeLane].flattened {
                path.stages += [Stage(kind: UInt32(N60_HEADROOM_STAGE_PEQ), params: [3, p[4], 0, Self.butterworthQ]), Self.gainDB(Double(p[5]))]
                path.combine = UInt32(N60_HEADROOM_COMBINE_POWER)
                sources.append((path, lfeLane))
            }
        }
        var incomplete = Set<String>()
        for index in mask {
            incomplete.formUnion(lanes[index].incomplete)
            if !lanes[index].alternatives.isEmpty { incomplete.insert("binaural rendering") }
        }
        let lfeIncomplete = (lfeLane >= 0 && lfeLane < count) ? lanes[lfeLane].incomplete : []
        incomplete.formUnion(lfeIncomplete)
        // Sub lanes are replaced; the LFE lane is cleared unless it is a sub lane.
        if lfeLane >= 0, lfeLane < count, !subs.contains(where: { $0.lane == lfeLane }) {
            lanes[lfeLane].silent = true
            lanes[lfeLane].paths = []
            lanes[lfeLane].tail = []
        }
        for sub in subs where sub.lane >= 0 && sub.lane < count {
            var lane = Lane()
            lane.paths = sources.map(\.path)
            lane.silent = lane.paths.isEmpty
            lane.incomplete = incomplete
            lane.tail = [Self.gainStage(norm * n60_measure_db_to_gain(sub.gainDB) * (sub.inverted ? -1 : 1))]
                + Self.peqStages(sub.sections)
            lanes[sub.lane] = lane
        }
        for index in mask { for s in highPass where !lanes[index].silent { lanes[index].append(s) } }
    }

    private func route(_ lanes: inout [Lane], stage: UnifiedGraphStageSpec, destinations: [Int]) {
        let p = stage.params
        guard p.count >= 16 * destinations.count else {
            for index in destinations { lanes[index].incomplete.insert("route") }
            return
        }
        let before = lanes
        let destinationSet = Set(destinations)
        var sources = Set<Int>()
        for (k, destination) in destinations.sorted().enumerated() {
            var next = Lane()
            next.paths = []
            next.routed = true
            for e in 0..<8 {
                let source = Int(p[16 * k + 2 * e])
                guard source >= 0, source < before.count else { continue }
                sources.insert(source)
                next.incomplete.formUnion(before[source].incomplete)
                if !before[source].alternatives.isEmpty { next.incomplete.insert("binaural rendering") }
                guard !before[source].silent else { continue }
                for var path in before[source].flattened {
                    // ROUTE runs after OUTPUT_GAIN, so each source's own trim is already in its path and stays there: the
                    // output plays that much less of it, whatever the other sources' trims are.
                    path.stages.append(Self.gainStage(Double(p[16 * k + 2 * e + 1])))
                    path.combine = UInt32(N60_HEADROOM_COMBINE_COHERENT)
                    next.paths.append(path)
                }
            }
            next.silent = next.paths.isEmpty
            lanes[destination] = next
        }
        for source in sources where !destinationSet.contains(source) {
            lanes[source].silent = true
            lanes[source].paths = []
            lanes[source].tail = []
        }
    }

    // MARK: Core call

    private func evaluate(paths: [Path], tail: [Stage], ceiling: Double) -> n60_headroom_result? {
        withCOutput(paths: paths, tail: tail, ceiling: ceiling) { output in
            var result = n60_headroom_result()
            result.struct_size = UInt32(MemoryLayout<n60_headroom_result>.size)
            return n60_headroom_evaluate(output, &result) == N60_HEADROOM_OK ? result : nil
        }
    }

    /// One output's K-weighted pink-noise power relative to a flat unity chain (E12 S28b2; the core does the maths).
    private func evaluateLevel(paths: [Path], tail: [Stage]) -> n60_headroom_level_result? {
        withCOutput(paths: paths, tail: tail, ceiling: 0) { output in
            var result = n60_headroom_level_result()
            result.struct_size = UInt32(MemoryLayout<n60_headroom_level_result>.size)
            return n60_headroom_weighted_level(output, &result) == N60_HEADROOM_OK ? result : nil
        }
    }

    /// One output with something added after its volume (E38 S41); `programme` is nil for a lane that carries nothing itself.
    private func evaluate(
        programme: (paths: [Path], tail: [Stage])?, injection: Injection, ceiling: Double, trim: Double
    ) -> n60_headroom_injected_result? {
        let storage = CStorage(sampleRate: spec.sampleRate, strict: strict)
        var own: UnsafePointer<n60_headroom_output>?
        if let programme {
            guard let output = storage.output(paths: programme.paths, tail: programme.tail, ceiling: ceiling) else { return nil }
            own = storage.array([output])
        }
        var feeds: [n60_headroom_output] = []
        for feed in injection.feeds {
            guard let feed else { feeds.append(storage.silentOutput()); continue }
            guard let output = storage.output(paths: feed.paths, tail: feed.tail, ceiling: ceiling) else { return nil }
            feeds.append(output)
        }
        guard injection.after.count <= 64 else { return nil }
        var added = n60_headroom_injection(
            struct_size: UInt32(MemoryLayout<n60_headroom_injection>.size), level: injection.level,
            feed_count: UInt32(feeds.count), feeds: storage.array(feeds), own_feed: Int32(injection.ownFeed ?? -1),
            weight_rows: UInt32(injection.weights.count / (feeds.count + 1)), weights: storage.array(injection.weights),
            feed_max_hz: injection.feedMaxHz, after_stage_count: UInt32(injection.after.count),
            after_stages: storage.stages(injection.after))
        var result = n60_headroom_injected_result()
        result.struct_size = UInt32(MemoryLayout<n60_headroom_injected_result>.size)
        return withExtendedLifetime(storage) {
            n60_headroom_evaluate_injected(spec.sampleRate, own, &added, trim, ceiling, &result) == N60_HEADROOM_OK ? result : nil
        }
    }

    private func withCOutput<T>(
        paths: [Path], tail: [Stage], ceiling: Double, _ body: (UnsafePointer<n60_headroom_output>) -> T?
    ) -> T? {
        let storage = CStorage(sampleRate: spec.sampleRate, strict: strict)
        guard var output = storage.output(paths: paths, tail: tail, ceiling: ceiling) else { return nil }
        return withExtendedLifetime(storage) { withUnsafePointer(to: &output) { body($0) } }
    }

    /// Owns the C copies of a lane description for the length of one core call.
    private final class CStorage {
        private let sampleRate: Double
        private let strict: Bool
        private var owned: [UnsafeMutableRawPointer] = []

        init(sampleRate: Double, strict: Bool) {
            self.sampleRate = sampleRate
            self.strict = strict
        }

        deinit { owned.forEach { $0.deallocate() } }

        /// A copy of trivial values; nil when empty.
        func array<Element>(_ values: [Element]) -> UnsafePointer<Element>? {
            guard !values.isEmpty else { return nil }
            let buffer = UnsafeMutablePointer<Element>.allocate(capacity: values.count)
            buffer.initialize(from: values, count: values.count)
            owned.append(UnsafeMutableRawPointer(buffer))
            return UnsafePointer(buffer)
        }

        func stages(_ stages: [Stage]) -> UnsafePointer<n60_headroom_stage>? {
            array(stages.map {
                n60_headroom_stage(kind: $0.kind, param_count: UInt32($0.params.count), params: array($0.params),
                                   tap_count: UInt32($0.taps.count), taps: array($0.taps))
            })
        }

        func output(paths: [Path], tail: [Stage], ceiling: Double) -> n60_headroom_output? {
            guard (1...64).contains(paths.count), tail.count <= 64 else { return nil }
            let cPaths = array(paths.map {
                n60_headroom_path(combine: $0.combine, stage_count: UInt32($0.stages.count), stages: stages($0.stages))
            })
            return n60_headroom_output(
                struct_size: UInt32(MemoryLayout<n60_headroom_output>.size), sample_rate: sampleRate, strict: strict ? 1 : 0,
                path_count: UInt32(paths.count), paths: cPaths, tail_stage_count: UInt32(tail.count),
                tail_stages: stages(tail), ceiling_db: ceiling)
        }

        func silentOutput() -> n60_headroom_output {
            n60_headroom_output(
                struct_size: UInt32(MemoryLayout<n60_headroom_output>.size), sample_rate: sampleRate, strict: strict ? 1 : 0,
                path_count: 0, paths: nil, tail_stage_count: 0, tail_stages: nil, ceiling_db: 0)
        }
    }
}
