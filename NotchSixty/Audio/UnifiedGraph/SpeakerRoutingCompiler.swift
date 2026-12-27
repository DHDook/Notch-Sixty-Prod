import Foundation

// E8 S3: compiles a `SpeakerRoutingConfiguration` onto a program graph. Pure and deterministic. Not wired to the live
// session yet (E8 S4). The graph this describes has lanes [program][sub][output], where each output lane is one
// physical output (a way, or a matrix-only output); see `n60/graph.h`, "Speaker routing".

struct UnifiedGraphRouteEntry: Equatable, Sendable {
    var source: Int
    var gain: Float
}

/// One output lane of a routed graph.
struct UnifiedGraphOutputLane: Equatable, Sendable {
    /// Absolute graph lane (after the program and sub lanes).
    var lane: Int
    /// At most `N60_ROUTE_MAX_ENTRIES` entries, summed into this lane.
    var entries: [UnifiedGraphRouteEntry]
    /// nil leaves the lane without an XOVER stage (a matrix-only output).
    var crossover: UnifiedGraphCrossover?
    /// Total delay in frames: the driver's own delay plus the latency alignment.
    var delayFrames: Double
    var protection: UnifiedGraphProtection?
    /// E8 S7: the way's high-pass and low-pass realised as a linear-phase FIR (the crossover then carries trim, polarity
    /// and EQ only). nil for IIR ways.
    var driverFIR: UnifiedGraphDriverFIR?
    /// E8 S13: the way's long-term power limit (a THERMAL_LIMIT stage before the lane's PROTECTION). nil means none.
    var thermalLimit: RoutingPowerLimit?
}

/// A DRIVER_FIR or DRIVER_FIR_TWO_BAND stage's content, designed for the graph's sample rate.
struct UnifiedGraphDriverFIR: Equatable, Sendable {
    var kind: UInt32
    var groupDelayFrames: UInt32
    var latencyFrames: UInt32
    var params: [Float]
}

/// An XOVER stage's content.
struct UnifiedGraphCrossover: Equatable, Sendable {
    var highPass: CrossoverCore.FilterSpec?
    var lowPass: CrossoverCore.FilterSpec?
    var trimDB: Double = 0
    var polarityInverted = false
    var eq: [UnifiedGraphPEQSection] = []
    /// E8 S16: the Linkwitz transform (XOVER parameters 8 to 12); nil means off.
    var linkwitz: RoutingLinkwitz?
}

struct UnifiedGraphRouting: Equatable, Sendable {
    var outputs: [UnifiedGraphOutputLane]
    /// Compile-time notes (for example a linearisation left out); the validation warnings come from `validate`.
    var warnings: [SpeakerRoutingWarning] = []
    /// E38 S10: phase-compensation designs the compile wanted but the policy had not cached yet (minimum phase plays).
    var pendingPhaseDesigns: [RoutedPhaseDesignKey] = []
    var outputLaneCount: Int { outputs.count }
}

enum SpeakerRoutingCompileError: Error, Equatable {
    case invalid([SpeakerRoutingError])
}

extension UnifiedGraphProtection {
    /// The PROTECTION stage's latency in frames, as the core computes it (half-band plus look-ahead).
    func latencyFrames(sampleRate: Double, soundFixes: Bool = DynamicsSoundFixes.isEnabled) -> UInt32 {
        let clipperOn = clipper?.enabled ?? false
        guard limiterEnabled || clipperOn else { return 0 }
        // E32 S5: with `e32.dynamics-sound` the guard's factor follows the rate (the core applies the same rule).
        let guardFactor: UInt32 = soundFixes ? DynamicsSoundFixes.truePeakFactor(sampleRate: sampleRate) : 4
        let factor: UInt32 = (limiterEnabled && truePeakGuard) ? guardFactor : UInt32(max(1, oversampling))
        return DynamicsSoundFixes.limiterLatencyFrames(
            factor: factor, lookAheadMilliseconds: lookAheadMilliseconds, limiterEnabled: limiterEnabled, sampleRate: sampleRate)
    }
}

enum SpeakerRoutingCompiler {
    /// Minimum-phase (or linear-phase) driver linearisation adds latency to every output, because the alignment pads the
    /// others up to the largest. Beyond this the correction is left out and a warning says so (owner decision 26 Oct 2026).
    static let maxLinearisationLatencyMilliseconds = 50.0
    /// The deploy gate: the realised FIR may differ from the design by at most this many dB over the passband.
    static let linearisationVerifierToleranceDB = 0.5

    /// `enforceDriverRoles` is the `e8.active-commissioning` rule set (Swift decides, the compiler stays flag-free): the
    /// role defaults (a per-way limiter) are applied to a stored profile and the role and boost rules refuse one that
    /// breaks them (E8 S16, G12 and G13).
    ///
    /// `deviceLatencySeconds` (E37 S4a, G10): each output device's path latency by device UID (reported HAL latency, the
    /// satellite path and the measured residual). Added to every output of that device before the latency alignment, so
    /// the earlier device's outputs are delayed to match the later one. Empty (the default, and always with
    /// `e37.clock-sync` off) leaves the output bit-identical. Throws `latencyAlignment` over the graph's delay limit.
    ///
    /// `phase` (E38 S10, I4) realises phase-compensated speakers from cached designs: each filtered way's DRIVER_FIR
    /// carries the speaker's C (merged with its minimum-phase linearisation). nil (the default, and with
    /// `e38.crossover-phase-modes` off) compiles them minimum phase with a note, so the output is what `.iir` gives.
    static func compile(
        _ stored: SpeakerRoutingConfiguration,
        onto base: UnifiedGraphConfiguration,
        preferLowLatency: Bool = false,
        enforceDriverRoles: Bool = false,
        deviceLatencySeconds: [String: Double] = [:],
        phase: RoutedPhasePolicy? = nil
    ) throws -> UnifiedGraphConfiguration {
        let routing = enforceDriverRoles ? stored.applyingProtectionDefaults() : stored
        let context = SpeakerRoutingContext(
            programLanes: base.lanes.count, subwoofers: base.subwooferCount, sampleRate: base.sampleRate,
            enforceDriverRoles: enforceDriverRoles, lowLatency: preferLowLatency)
        let validation = routing.validate(in: context)
        guard validation.isValid else { throw SpeakerRoutingCompileError.invalid(validation.errors) }

        let firstOutputLane = base.lanes.count + base.subwooferCount
        func lane(_ source: RoutingSource) -> Int {
            source.kind == .program ? source.index : base.lanes.count + source.index
        }
        let endpoints = routing.outputEndpoints
        // E8 S7: a speaker's linear-phase ways share one group delay (the largest automatic choice) so their windows match
        // and their sum stays a pure delay. Low-latency mode (video) realises every way as IIR instead.
        var speakerDelay: [Int: Int] = [:]
        if !preferLowLatency {
            for (index, speaker) in routing.speakers.enumerated() {
                var delay = 0
                for way in speaker.ways where way.realisation == .fir && (way.highPass != nil || way.lowPass != nil) {
                    let plan = try? CrossoverCore.linearPhasePlan(
                        highPass: way.highPass, lowPass: way.lowPass, sampleRate: base.sampleRate)
                    delay = max(delay, plan?.groupDelayFrames ?? 0)
                    // A linearised linear-phase way needs the longer window its correction asks for (automatic choice).
                    if let lin = way.linearisation,
                       let design = try? CrossoverCore.linearise(
                        nearField: lin.nearField, farField: lin.farField, mergeHz: lin.mergeHz, highPass: way.highPass,
                        lowPass: way.lowPass, sampleRate: base.sampleRate, linearPhase: true),
                       let fir = try? CrossoverCore.linearisedDriverFIR(
                        design, highPass: way.highPass, lowPass: way.lowPass, sampleRate: base.sampleRate) {
                        delay = max(delay, fir.plan.groupDelayFrames)
                    }
                }
                speakerDelay[index] = delay
            }
        }
        var outputs: [UnifiedGraphOutputLane] = []
        var latencies: [UInt32] = []
        var notes: [SpeakerRoutingWarning] = []
        var pendingPhase: [RoutedPhaseDesignKey] = []
        let compensations = Self.phaseCompensations(
            routing, sampleRate: base.sampleRate, preferLowLatency: preferLowLatency, policy: phase, notes: &notes,
            pending: &pendingPhase)
        // Outputs that took a speaker's C, with the FIR they have without it, so a speaker whose C does not fit one of
        // its ways drops C from all of them (a partial C would break the sum).
        var compensatedOutputs: [(output: Int, speaker: Int, withoutC: UnifiedGraphDriverFIR?)] = []
        var failedSpeakers: [Int: PhaseCompensationSkipReason] = [:]
        for (position, endpoint) in endpoints.enumerated() {
            var entries: [UnifiedGraphRouteEntry] = []
            var owner: RoutedWay?
            var ownerSpeaker = -1
            var ownerDelay = 0
            for (speakerIndex, speaker) in routing.speakers.enumerated() {
                for way in speaker.ways where way.endpoint == endpoint {
                    entries.append(UnifiedGraphRouteEntry(source: lane(speaker.source), gain: 1))
                    owner = way
                    ownerSpeaker = speakerIndex
                    ownerDelay = speakerDelay[speakerIndex] ?? 0
                }
            }
            for entry in routing.matrix where entry.output == endpoint {
                entries.append(UnifiedGraphRouteEntry(source: lane(entry.source), gain: Float(entry.gain)))
            }
            var protection = base.protection
            var crossover: UnifiedGraphCrossover?
            var userDelayMilliseconds = 0.0
            var driverFIR: UnifiedGraphDriverFIR?
            var thermalLimit: RoutingPowerLimit?
            if let way = owner {
                var highPass = way.highPass, lowPass = way.lowPass
                let wayName = way.name.isEmpty ? way.id.uuidString : way.name
                let isFIR = way.realisation == .fir && ownerDelay > 0 && (highPass != nil || lowPass != nil)
                if let imported = way.importedFIR {
                    // One user FIR per way (validation refuses it beside a linear-phase crossover or a linearisation).
                    if preferLowLatency {
                        notes.append(.importedFIRSkipped(way: wayName))
                    } else {
                        driverFIR = UnifiedGraphDriverFIR(
                            kind: N60_STAGE_DRIVER_FIR.rawValue, groupDelayFrames: UInt32(imported.groupDelayFrames),
                            latencyFrames: UInt32(imported.latencyFrames), params: imported.taps)
                    }
                } else if let lin = way.linearisation {
                    if preferLowLatency {
                        notes.append(.linearisationSkipped(way: wayName, reason: .lowLatencyMode))
                    } else if let designed = Self.linearisedFIR(
                        lin, way: way, linearPhase: isFIR, groupDelayFrames: isFIR ? ownerDelay : 0,
                        sampleRate: base.sampleRate, name: wayName, notes: &notes) {
                        driverFIR = designed
                        if isFIR { highPass = nil; lowPass = nil }
                    }
                } else if isFIR {
                    let design = try CrossoverCore.linearPhaseDesign(
                        highPass: highPass, lowPass: lowPass, sampleRate: base.sampleRate, groupDelayFrames: ownerDelay)
                    driverFIR = UnifiedGraphDriverFIR(
                        kind: design.stageKind, groupDelayFrames: UInt32(design.plan.groupDelayFrames),
                        latencyFrames: UInt32(design.plan.latencyFrames), params: design.stageParameters)
                    highPass = nil
                    lowPass = nil
                }
                if way.realisation == .phaseCompensated, way.highPass != nil || way.lowPass != nil,
                   let c = compensations[ownerSpeaker] {
                    if let merged = Self.compensatedDriverFIR(c, linearisation: driverFIR, firScheme: base.firScheme) {
                        // G54: the budget covers C and the way's linearisation together (the group delays add).
                        if let policy = phase, Int(merged.latencyFrames) > policy.budget.frames(sampleRate: base.sampleRate, restoreFrames: policy.restoreFrames) {
                            let ms = Double(merged.latencyFrames) / base.sampleRate * 1_000
                            failedSpeakers[ownerSpeaker] = .overBudget(milliseconds: ms)
                        } else {
                            compensatedOutputs.append((position, ownerSpeaker, driverFIR))
                            driverFIR = merged
                        }
                    } else {
                        failedSpeakers[ownerSpeaker] = .tooLong
                    }
                }
                crossover = UnifiedGraphCrossover(
                    highPass: highPass, lowPass: lowPass, trimDB: way.trimDB,
                    polarityInverted: way.polarityInverted,
                    eq: way.eq.map { UnifiedGraphPEQSection(type: $0.type, frequencyHz: $0.frequencyHz, gainDB: $0.gainDB, q: $0.q) },
                    linkwitz: way.linkwitz)
                userDelayMilliseconds = way.delayMilliseconds
                if let l = way.limiter {
                    protection = l.graphProtection
                }
                if let p = way.powerLimit, p.isValid { thermalLimit = p }
            }
            outputs.append(UnifiedGraphOutputLane(
                lane: firstOutputLane + position, entries: entries, crossover: crossover,
                delayFrames: userDelayMilliseconds * 0.001 * base.sampleRate, protection: protection,
                driverFIR: driverFIR, thermalLimit: thermalLimit))
            latencies.append((protection?.latencyFrames(sampleRate: base.sampleRate) ?? 0) + (driverFIR?.latencyFrames ?? 0))
        }
        for (output, speaker, withoutC) in compensatedOutputs where failedSpeakers[speaker] != nil {
            outputs[output].driverFIR = withoutC
            latencies[output] = (outputs[output].protection?.latencyFrames(sampleRate: base.sampleRate) ?? 0)
                + (withoutC?.latencyFrames ?? 0)
        }
        for (speaker, reason) in failedSpeakers.sorted(by: { $0.key < $1.key }) {
            let s = routing.speakers[speaker]
            notes.append(.phaseCompensationSkipped(speaker: s.name.isEmpty ? s.id.uuidString : s.name, reason: reason))
        }
        // Alignment: every physical output ends up with the same total latency (the largest limiter latency, plus, E37 S4a,
        // the latest device's path latency). With no device latencies this is the integer alignment it always was.
        if deviceLatencySeconds.isEmpty {
            let target = latencies.max() ?? 0
            for index in outputs.indices { outputs[index].delayFrames += Double(target - latencies[index]) }
        } else {
            let totals = endpoints.indices.map { index in
                Double(latencies[index]) + (deviceLatencySeconds[endpoints[index].deviceUID] ?? 0) * base.sampleRate
            }
            guard totals.allSatisfy(\.isFinite) else { throw UnifiedGraphFallbackReason.latencyAlignment }
            let target = totals.max() ?? 0
            for index in outputs.indices {
                outputs[index].delayFrames += target - totals[index]
                guard outputs[index].delayFrames <= Double(N60_GRAPH_MAX_DELAY_FRAMES) else {
                    throw UnifiedGraphFallbackReason.latencyAlignment
                }
            }
        }

        var config = base
        config.protection = nil          // replaced by the per-output protection above
        config.routing = UnifiedGraphRouting(outputs: outputs, warnings: notes, pendingPhaseDesigns: pendingPhase)
        return config
    }

    /// Designs the way's driver FIR from its capture: minimum phase carries the correction alone (the crossover stays IIR);
    /// linear phase folds the crossover in. Returns nil, with a note, when the correction is over the latency cap or fails.
    private static func linearisedFIR(
        _ lin: RoutedWayLinearisation, way: RoutedWay, linearPhase: Bool, groupDelayFrames: Int, sampleRate: Double,
        name: String, notes: inout [SpeakerRoutingWarning]
    ) -> UnifiedGraphDriverFIR? {
        do {
            let design = try CrossoverCore.linearise(
                nearField: lin.nearField, farField: lin.farField, mergeHz: lin.mergeHz,
                highPass: way.highPass, lowPass: way.lowPass, sampleRate: sampleRate, linearPhase: linearPhase)
            let fir = try CrossoverCore.linearisedDriverFIR(
                design, highPass: way.highPass, lowPass: way.lowPass, sampleRate: sampleRate, groupDelayFrames: groupDelayFrames)
            let milliseconds = Double(fir.plan.latencyFrames) / sampleRate * 1_000
            guard milliseconds <= maxLinearisationLatencyMilliseconds else {
                notes.append(.linearisationSkipped(way: name, reason: .latencyCap(milliseconds: milliseconds)))
                return nil
            }
            let error = try CrossoverCore.verifyLinearisation(
                design, fir: fir, highPass: way.highPass, lowPass: way.lowPass, sampleRate: sampleRate)
            guard error <= linearisationVerifierToleranceDB else {
                notes.append(.linearisationSkipped(way: name, reason: .designFailed))
                return nil
            }
            return UnifiedGraphDriverFIR(
                kind: fir.stageKind, groupDelayFrames: UInt32(fir.plan.groupDelayFrames),
                latencyFrames: UInt32(fir.plan.latencyFrames), params: fir.stageParameters)
        } catch {
            notes.append(.linearisationSkipped(way: name, reason: .designFailed))
            return nil
        }
    }
}

extension UnifiedGraphConfiguration {
    static let routeStageId: UInt32 = 3_000
    static let xoverStageBase: UInt32 = 3_100
    static let outputProtectionStageBase: UInt32 = 3_200
    static let driverFIRStageBase: UInt32 = 3_300
    /// E8 S13: the long-term power limit of a way's lane.
    static let thermalLimitStageBase: UInt32 = 3_700
    /// E7 S1: the DELAY half of a fractional way delay longer than the FRAC_DELAY ring.
    static let wayWholeDelayBase: UInt32 = 3_400

    /// ROUTE, XOVER, per-output DELAY or FRAC_DELAY and PROTECTION stages, appended in the core's order by `makeSpec`.
    func routeStages(programLanes: Int) throws -> (route: [UnifiedGraphStageSpec], rest: [UnifiedGraphStageSpec]) {
        guard let routing, !routing.outputs.isEmpty else { return ([], []) }
        let firstLane = programLanes + subwooferCount
        var mask: UInt64 = 0
        var params: [Float] = []
        for (position, output) in routing.outputs.enumerated() {
            guard output.lane == firstLane + position, output.entries.count <= Int(N60_ROUTE_MAX_ENTRIES),
                  !output.entries.isEmpty else {
                throw UnifiedGraphError.invalidConfiguration("route destination")
            }
            mask |= UInt64(1) << UInt64(output.lane)
            for entry in output.entries {
                guard entry.source >= 0, entry.source < firstLane, entry.gain.isFinite, abs(entry.gain) <= 100 else {
                    throw UnifiedGraphError.invalidConfiguration("route entry")
                }
                params += [Float(entry.source), entry.gain]
            }
            for _ in output.entries.count..<Int(N60_ROUTE_MAX_ENTRIES) { params += [-1, 0] }
        }
        let route = UnifiedGraphStageSpec(
            kind: N60_STAGE_ROUTE.rawValue, stageId: Self.routeStageId, laneA: 0, laneMask: mask, params: params)

        var rest: [UnifiedGraphStageSpec] = []
        func off() -> [Float] { [Float(N60_GRAPH_FILTER_OFF), 0, 0] }
        func filter(_ spec: CrossoverCore.FilterSpec?) -> [Float] {
            spec.map { [Float($0.family.rawValue), Float($0.order), Float($0.cornerHz)] } ?? off()
        }
        for output in routing.outputs {
            let id = UInt32(output.lane)
            if let x = output.crossover {
                guard RoutedWay.trimRangeDB.contains(x.trimDB) else { throw UnifiedGraphError.invalidConfiguration("way trim") }
                let eq = try Self.peqParameters(x.eq)
                let p: [Float] = filter(x.highPass) + filter(x.lowPass)
                    + [Float(x.trimDB), x.polarityInverted ? 1 : 0,
                       x.linkwitz == nil ? 0 : 1, Float(x.linkwitz?.f0Hz ?? 0), Float(x.linkwitz?.q0 ?? 0),
                       Float(x.linkwitz?.fpHz ?? 0), Float(x.linkwitz?.qp ?? 0), Float(x.eq.count)] + eq
                rest.append(UnifiedGraphStageSpec(
                    kind: N60_STAGE_XOVER.rawValue, stageId: Self.xoverStageBase + id, laneA: id, params: p))
            }
        }
        for output in routing.outputs {
            guard let fir = output.driverFIR else { continue }
            let id = UInt32(output.lane)
            rest.append(UnifiedGraphStageSpec(
                kind: fir.kind, stageId: Self.driverFIRStageBase + id, laneA: id,
                capacityFrames: fir.groupDelayFrames, params: fir.params))
        }
        for output in routing.outputs {
            let id = UInt32(output.lane)
            let total = output.delayFrames
            guard total.isFinite, total >= 0, total <= Double(N60_GRAPH_MAX_DELAY_FRAMES) else {
                throw UnifiedGraphError.invalidConfiguration("way delay")
            }
            let whole = total.rounded(.down)
            if total - whole > 1e-6, let split = RateCapacity.splitFractionalDelay(totalFrames: total) {
                // E7 S1: a fractional way delay longer than the FRAC_DELAY ring keeps its fraction; whole frames go to DELAY.
                if split.wholeFrames >= 1 {
                    rest.append(UnifiedGraphStageSpec(
                        kind: N60_STAGE_DELAY.rawValue, stageId: Self.wayWholeDelayBase + id, laneA: id,
                        capacityFrames: split.wholeFrames, params: [Float(split.wholeFrames)]))
                }
                rest.append(UnifiedGraphStageSpec(
                    kind: N60_STAGE_FRAC_DELAY.rawValue, stageId: Self.delayStageBase + id, laneA: id,
                    params: [Float(split.stageWhole), Float(split.fraction)]))
            } else {
                let frames = UInt32(total.rounded())
                if frames >= 1 {
                    rest.append(UnifiedGraphStageSpec(
                        kind: N60_STAGE_DELAY.rawValue, stageId: Self.delayStageBase + id, laneA: id,
                        capacityFrames: frames, params: [Float(frames)]))
                }
            }
        }
        for output in routing.outputs {
            if let limit = output.thermalLimit {
                let id = UInt32(output.lane)
                rest.append(UnifiedGraphStageSpec(
                    kind: N60_STAGE_THERMAL_LIMIT.rawValue, stageId: Self.thermalLimitStageBase + id, laneA: id,
                    params: [Float(limit.levelDB), Float(limit.timeConstantMilliseconds)]))
            }
        }
        // A second pass: the core refuses stages out of position, so every lane's power limit comes before any limiter.
        for output in routing.outputs {
            guard let protection = output.protection else { continue }
            let id = UInt32(output.lane)
            // E9 S5c (G16): a routed output keeps its own limiter, but with output protection on its ceiling never exceeds the
            // hard ceiling (the always-on hard limit sits behind it either way).
            var params = Self.protectionParameters(protection)
            if outputProtection != nil { params = UnifiedGraphOutputProtection.clampedUserParameters(params) }
            rest.append(UnifiedGraphStageSpec(
                kind: N60_STAGE_PROTECTION.rawValue, stageId: Self.outputProtectionStageBase + id,
                laneA: 0, laneMask: UInt64(1) << UInt64(id), params: params))
        }
        return ([route], rest)
    }
}

// MARK: - E38 S54: delays on the source lanes of a routed graph

extension UnifiedGraphSpec {
    /// The first output lane of a routed graph, the source lanes being those below it; nil without a ROUTE stage.
    var firstRoutedOutputLane: Int? {
        stages.first { $0.kind == N60_STAGE_ROUTE.rawValue }.map { $0.laneMask.trailingZeroBitCount }
    }

    /// ROUTE sums the program and sub lanes into the output lanes and clears them, so a delay on one of them has to run
    /// ahead of it. After it the delay is not heard, and behind the outputs' limiter or power limit the core refuses the
    /// whole graph (G233). Their DELAY and FRAC_DELAY stages move there as the SOURCE kinds; output-lane delays stay.
    mutating func delaySourceLanesBeforeRoute() {
        guard let firstOutput = firstRoutedOutputLane else { return }
        let sourceKinds = [
            N60_STAGE_DELAY.rawValue: N60_STAGE_SOURCE_DELAY.rawValue,
            N60_STAGE_FRAC_DELAY.rawValue: N60_STAGE_SOURCE_FRAC_DELAY.rawValue,
        ]
        var moved: [UnifiedGraphStageSpec] = []
        stages.removeAll { stage in
            guard let kind = sourceKinds[stage.kind], stage.laneMask == 0, stage.laneA < firstOutput else { return false }
            var source = stage
            source.kind = kind
            moved.append(source)
            return true
        }
        guard let route = stages.firstIndex(where: { $0.kind == N60_STAGE_ROUTE.rawValue }) else { return }
        stages.insert(contentsOf: moved, at: route)
    }
}
