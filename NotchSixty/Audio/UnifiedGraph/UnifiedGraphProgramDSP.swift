import Foundation

/// E6 S9a: how the graph orders the program DSP (EQ, dynamics, FIR, room, image) against the rest.
enum UnifiedGraphOrderPolicy: Equatable, Sendable {
    /// The kernel's stage order, frozen for tests (E6 S11 moved every path to `.canonical`). Every guard of `UnifiedGraphConfiguration.makeSpec` stays.
    case kernelParity
    /// The core's own stage order, used by every graph since E6 S11. Four kernel-order guards are lifted
    /// (program FIR with dynamic EQ, expander with room or IR, room or IR with subs, dynamic EQ with M/S).
    /// Ambient runs after the compressor and expander in every mode (owner decision of 24 Oct 2026).
    case canonical
}

struct UnifiedGraphLanePair: Equatable, Sendable {
    var a: Int
    var b: Int
}

/// Which lanes of a program layout pair up, and where the centre, LFE and front pair sit (from
/// `n60_layout_describe`, so Swift and the core agree on pairing).
struct UnifiedGraphLayoutShape: Equatable, Sendable {
    var laneCount: Int
    var pairs: [UnifiedGraphLanePair]
    var centerLane: Int?
    var lfeLane: Int?
    var frontLeft: Int?
    var frontRight: Int?
    /// E33 S20: the core role code (`n60_channel_role`) of every lane, which decides the lane's speaker group.
    var roleCodes: [UInt32] = []

    init?(layout: n60_layout) {
        var layout = layout
        var info = n60_layout_info()
        info.structSize = UInt32(MemoryLayout<n60_layout_info>.size)
        guard n60_layout_describe(&layout, &info) == N60_STATUS_OK else { return nil }
        laneCount = Int(layout.channelCount)
        var pairA = info.pairLaneA
        var pairB = info.pairLaneB
        var found: [UnifiedGraphLanePair] = []
        withUnsafeBytes(of: &pairA) { rawA in
            withUnsafeBytes(of: &pairB) { rawB in
                let a = rawA.bindMemory(to: UInt32.self)
                let b = rawB.bindMemory(to: UInt32.self)
                for index in 0..<Int(info.pairCount) {
                    found.append(UnifiedGraphLanePair(a: Int(a[index]), b: Int(b[index])))
                }
            }
        }
        pairs = found
        centerLane = info.centerLane >= 0 ? Int(info.centerLane) : nil
        lfeLane = info.lfeLane >= 0 ? Int(info.lfeLane) : nil
        frontLeft = info.frontLeftLane >= 0 ? Int(info.frontLeftLane) : nil
        frontRight = info.frontRightLane >= 0 ? Int(info.frontRightLane) : nil
        var roles = layout.roles
        roleCodes = withUnsafeBytes(of: &roles) { Array($0.bindMemory(to: UInt32.self).prefix(laneCount)) }
    }

    init?(roles: [OutputProgramRole]) {
        guard !roles.isEmpty, roles.count <= Int(N60_LAYOUT_MAX_CHANNELS) else { return nil }
        var layout = n60_layout()
        layout.structSize = UInt32(MemoryLayout<n60_layout>.size)
        layout.identifier = UInt32(N60_LAYOUT_CUSTOM.rawValue)
        layout.channelCount = UInt32(roles.count)
        withUnsafeMutableBytes(of: &layout.roles) { raw in
            let slots = raw.bindMemory(to: UInt32.self)
            for (index, role) in roles.enumerated() { slots[index] = UInt32(role.realtimeCType.rawValue) }
        }
        self.init(layout: layout)
    }

    var leftMembers: [Int] { pairs.map(\.a) }
    var rightMembers: [Int] { pairs.map(\.b) }
}

/// E8 S11b: bass management produced by folding the stereo crossover (`UnifiedGraphTranslator.stereoEligibility` with
/// sub lanes), and the lanes the monitor mode mutes.
struct UnifiedGraphFoldedBass: Equatable, Sendable {
    var bass: UnifiedGraphBassManagement
    var mutedLanes: UInt64
}

/// E6 S9a: the program DSP the stereo engine would apply (EQ, dynamics, FIR, denoiser, balance, headroom, image,
/// inter-channel delay, room correction, speaker IR), as the verified two-lane stage lists, ready to be mapped onto
/// the lane sets of an N-channel or binaural layout (decision D2 in `docs/epics/E6.md`).
///
/// Lane sets: linked EQ covers every non-LFE lane; independent EQ covers pair members only (centre and LFE get none);
/// M/S encodes and decodes per layout pair and applies the mid curve to unpaired non-LFE lanes unencoded.
/// Latency: a program FIR adds `firPartitionFrames` plus its declared latency, a denoiser adds its FFT size, and
/// delta or delay stages align the lanes they do not cover. Everything is built off the realtime thread; the
/// stage list is immutable once swapped in, and a rate or layout change rebuilds it (reset). Rates 44.1 to 384 kHz.
struct UnifiedGraphProgramDSP: Equatable, Sendable {
    enum EQMode: Equatable, Sendable { case linked, independent, midSide }

    var shape: UnifiedGraphLayoutShape
    var eqMode: EQMode
    /// The stereo lanes: `eq` curves (left/right, or mid/side), `outputGain` = balance, inter-channel delays.
    var left: UnifiedGraphLane
    var right: UnifiedGraphLane
    /// Automatic headroom (input gain stays with the engine's own gain path).
    var inputGain: Float
    /// E30 S4: emit the headroom GAIN stage at unity too, so a reserve that comes and goes with the volume stays a post.
    var keepsHeadroomStage = false
    var stages: UnifiedGraphStereoStages
    /// Soft clipper, gain rider, limiter and true-peak guard of the stereo engine.
    var protection: UnifiedGraphProtection?
    /// Binaural: the layout lanes are virtual speakers, so only pre-binaural stages, balance on the ears and the
    /// pause gate apply.
    var virtualSpeakers: Bool
    /// E33 S13 (`e33.page-enhancements`, read when the program is built): the LFE leaves the compressor and expander detector and
    /// the dialogue leveller follows a centre lane that carries signal. Off, and on a stereo or LFE-less session, nothing changes.
    var surroundDetector = SurroundDetectorParams.isOn()
    /// E10 S4: per-lane room correction synthesised for this rate (one ROOM_FIR stage per distinct tap set,
    /// sub lanes included). Mutually exclusive with `stages.roomFIR`.
    var roomLanes: RoomCorrectionLanePlan?
    /// E10 S7: extra per-lane delay in frames (joint bass alignment of the mains), one DELAY stage per lane.
    var laneDelayFrames: [Int: UInt32] = [:]
    /// E24 S3c: the subwoofer source lanes after the program lanes (`count ..< count + subLaneCount`). A lane plan may
    /// cover them (joint bass grids); on a routed graph the routed output lanes after them are outside the plan.
    var subLaneCount = 0
    /// E9 S5: protection on every output. Sub lanes `count ..< count + protectedSubLanes` get their own stage with the
    /// program settings; independent mode gives every program lane one. nil leaves the graph as before.
    var outputProtection: UnifiedGraphOutputProtection?
    var protectedSubLanes = 0
    /// E8 S11b: the stereo crossover folded into bass management (stereo plus sub lanes), with the monitor mute mask.
    /// `UnifiedGraphTranslator.nChannelEligibility` takes the crossover, filter spec, sub gain, polarity and
    /// phase-alignment all-pass from it in place of rebuilding them. Not program DSP: `isNeutral` ignores it.
    var foldedBass: UnifiedGraphFoldedBass?
    /// E33 S20 (G39): per-group EQ curves, one entry per group lane (`StereoEQConfiguration.groupCurves`). Empty on stereo.
    var groupEQ: [UnifiedGraphGroupEQ] = []
    /// E14 S2 (`e14.upmixer`): the UPMIX stage on every program lane, decided by `UnifiedGraphUpmix.plan`. nil: none.
    var upmix: UnifiedGraphUpmix?
    /// E14 S4 (G7): the UPMIX stage the N-channel session held back at its buffer floor (`upmix` is then nil). Set only by
    /// `UnifiedGraphUpmix.applyingBufferFloor`, so a republish built from the stored configuration (Quiet Zone, MIMO,
    /// probe) keeps the refusal and its reason; a configuration the engine builds never carries it. A caller editing a
    /// stored configuration must not clear `upmix` itself (a held-back stage would return once the floor is met).
    var upmixHeldBack: UnifiedGraphUpmix?

    init(
        stereo: UnifiedGraphConfiguration,
        shape: UnifiedGraphLayoutShape,
        eqMode: EQMode,
        virtualSpeakers: Bool = false,
        groupEQ: [UnifiedGraphGroupEQ] = []
    ) {
        self.groupEQ = groupEQ
        self.shape = shape
        self.eqMode = eqMode
        left = stereo.lanes[0]
        right = stereo.lanes[1]
        inputGain = stereo.inputGain
        stages = stereo.stereoStages
        protection = stereo.protection
        foldedBass = stereo.bassManagement.map { UnifiedGraphFoldedBass(bass: $0, mutedLanes: stereo.mutedLanes) }
        self.virtualSpeakers = virtualSpeakers
    }

    /// Nothing for the graph to add: the spec stays exactly the calibration, bass management and system stages.
    var isNeutral: Bool {
        var rest = stages
        rest.midSideEQ = false
        func plain(_ lane: UnifiedGraphLane) -> Bool {
            guard lane.eq.isEmpty, lane.preGain == 1, lane.outputGain == 1 else { return false }
            guard lane.delayMilliseconds == 0, lane.delayFrames == 0 else { return false }
            return lane.fractionalDelayFrames == nil
        }
        guard rest.isEmpty, groupEQ.isEmpty, upmix == nil, roomLanes == nil, laneDelayFrames.isEmpty, plain(left), plain(right), inputGain == 1 else { return false }
        return protection == nil
    }

    /// True when the program DSP adds latency ahead of bass management (a program FIR or a denoiser), which an optimizer
    /// FIR on the same graph could not align.
    var hasProgramLatency: Bool { stages.programFIR != nil || stages.denoiser != nil }

    static let cleanupStageBase: UInt32 = 3_500
    static let firStageBase: UInt32 = 2_000
    static let roomStageBase: UInt32 = 2_100
    static let speakerStageBase: UInt32 = 2_200
    static let headroomStageId: UInt32 = 898
    static let deltaFIRStageId: UInt32 = 899
    static let alignmentDelayBase: UInt32 = 900
    static let programPEQBase: UInt32 = 800
    /// E33 S20: group EQ stages, one per group lane, `+ 32 * chunk` when a lane's list needs more than 16 sections.
    static let groupPEQBase: UInt32 = 1_300
    /// E33 S20 part 3: a group lane's linear-phase FIR (session curve times group curve), `+ lane`.
    static let groupFIRBase: UInt32 = 3_600
    static let interChannelDelayBase: UInt32 = 1_000
    static let laneDelayBase: UInt32 = 1_100
    /// E7 S1: the DELAY half of a fractional inter-channel delay longer than the FRAC_DELAY ring.
    static let interChannelWholeDelayBase: UInt32 = 1_200
    static let firPartitionFrames: UInt32 = 256
    static let maxStages = 256
    /// The user's protection on the ears of a binaural graph, ahead of the layout's own safety limiter.
    static let userProtectionStageId: UInt32 = 2_300

    private static func mask(_ lanes: [Int]) -> UInt64 {
        lanes.reduce(into: UInt64(0)) { $0 |= UInt64(1) << UInt64($1) }
    }

    /// Adds this program DSP to `spec` (a graph of calibration, bass management, system stages, or the binaural
    /// layout graph). Throws a `UnifiedGraphFallbackReason` when a lane-set mapping is not reproducible.
    func apply(to spec: inout UnifiedGraphSpec) throws {
        guard !isNeutral else { return }
        let count = shape.laneCount
        guard count >= 1, count <= Int(N60_LAYOUT_MAX_CHANNELS), Int(spec.outputChannels) >= count else {
            throw UnifiedGraphFallbackReason.laneCountMismatch
        }
        let st = stages
        // E9 S3: the FIR tap limit follows the spec's scheme; two-band stages keep the uniform limit (no designer emits
        // them with `e9.long-fir` on).
        let maxFIRTaps = UnifiedGraphFIRScheme.maxTaps(spec.firScheme)
        guard inputGain.isFinite, inputGain > 0, inputGain <= 10_000 else {
            throw UnifiedGraphFallbackReason.gainOutOfRange
        }
        if eqMode == .midSide, st.programFIR != nil {
            throw UnifiedGraphFallbackReason.midSideProgramFIR
        }
        let hasPostConvolver = st.roomFIR != nil || st.speakerIR != nil
        let hasDelay = [left, right].contains {
            $0.delayMilliseconds != 0 || $0.delayFrames != 0 || $0.fractionalDelayFrames != nil
        }
        let needsFront = st.crossfeedAmount != nil || st.crosstalk != nil
            || hasPostConvolver || hasDelay
        if needsFront {
            if virtualSpeakers { throw UnifiedGraphFallbackReason.virtualSpeakersSpeakerStage }
            guard shape.frontLeft != nil, shape.frontRight != nil else {
                throw UnifiedGraphFallbackReason.noFrontPair
            }
        }

        let leftMembers = shape.leftMembers
        let rightMembers = shape.rightMembers
        let pairedLanes = (leftMembers + rightMembers).sorted()
        let programMask = Self.mask(Array(0..<count))

        // D2: which lanes carry the EQ-like stages, and which curve each gets.
        let reach = EQSessionReach.reach(shape: shape, mode: eqMode)
        let covered = reach.covered
        // First curve (left, mid, or the one linked curve) and second curve (right, side) per the reach table.
        var curves: [(lane: Int, sections: [UnifiedGraphPEQSection])] =
            reach.firstCurveLanes.map { ($0, left.eq) } + reach.secondCurveLanes.map { ($0, right.eq) }
        curves = curves.filter { !$0.sections.isEmpty }.sorted { $0.lane < $1.lane }
        let midSideActive = eqMode == .midSide && !curves.isEmpty
        if midSideActive {
            let calibrated = spec.stages.contains { stage in
                stage.kind == N60_STAGE_PEQ.rawValue && pairedLanes.contains(Int(stage.laneA))
            }
            if calibrated { throw UnifiedGraphFallbackReason.midSideWithPairCalibration }
        }
        let coveredMask = Self.mask(covered)

        var added: [UnifiedGraphStageSpec] = []
        func add(_ kind: n60_stage_kind, _ id: UInt32, lane: UInt32 = 0, laneB: UInt32 = 0, mask: UInt64 = 0,
                 capacity: UInt32 = 0, params: [Float] = []) {
            added.append(UnifiedGraphStageSpec(
                kind: kind.rawValue, stageId: id, laneA: lane, laneB: laneB, laneMask: mask,
                capacityFrames: capacity, params: params))
        }
        if let upmix {
            // E14 S2: one UPMIX stage over the program lanes, merged at position 2.5 below.
            guard !virtualSpeakers, upmix.roleCodes.count == count else { throw UnifiedGraphFallbackReason.specRejected }
            add(N60_STAGE_UPMIX, UnifiedGraphUpmix.stageId, mask: upmix.laneMask, params: upmix.params)
        }
        func addFIR(_ kind: n60_stage_kind, _ program: UnifiedGraphFIRProgram, base: UInt32,
                    sharedMask: UInt64, leftLanes: [Int], rightLanes: [Int]) throws {
            guard !program.left.isEmpty, program.left.count <= maxFIRTaps,
                  program.right == nil || program.right?.count == program.left.count,
                  program.declaredLatencyFrames <= N60_GRAPH_MAX_DELAY_FRAMES else {
                throw UnifiedGraphFallbackReason.convolutionProgramUnavailable
            }
            if let right = program.right {
                for lane in leftLanes {
                    add(kind, base + 1 + UInt32(lane), lane: UInt32(lane),
                        capacity: program.declaredLatencyFrames, params: program.left)
                }
                for lane in rightLanes {
                    add(kind, base + 1 + UInt32(lane), lane: UInt32(lane),
                        capacity: program.declaredLatencyFrames, params: right)
                }
            } else {
                add(kind, base, mask: sharedMask, capacity: program.declaredLatencyFrames, params: program.left)
            }
        }

        if inputGain != 1 || keepsHeadroomStage {
            add(N60_STAGE_GAIN, Self.headroomStageId, lane: N60_LANE_ALL, params: [inputGain])
        }
        // Latency of what the covered lanes run through before bass management.
        var coveredLatency: UInt32 = 0
        var groupFIRLanes = Set<Int>()
        var groupFIRs: [UnifiedGraphGroupEQ] = []
        if !covered.isEmpty {
            if let params = st.denoiser {
                guard st.denoiserLatencyFrames > 0 else { throw UnifiedGraphFallbackReason.specRejected }
                add(N60_STAGE_DENOISER, UnifiedGraphConfiguration.denoiserStageId, mask: coveredMask, params: params)
                coveredLatency += st.denoiserLatencyFrames
            }
            if midSideActive {
                for (index, pair) in shape.pairs.enumerated() {
                    add(N60_STAGE_MS_ENCODE, N60_LSTAGE_MS_ENCODE + UInt32(index),
                        lane: UInt32(pair.a), laneB: UInt32(pair.b))
                }
            }
            for curve in curves {
                add(N60_STAGE_PEQ, Self.programPEQBase + UInt32(curve.lane), lane: UInt32(curve.lane),
                    params: try UnifiedGraphConfiguration.groupPEQParameters(curve.sections))
            }
            // E33 S20 (G39): each group's list runs on its lanes only, after the session's own curves and ahead of the
            // dynamic EQ. A paired lane inside Mid/Side would see the encoded signal, so that is refused by name.
            // Linear phase (G75): a group lane runs one FIR of session times group, aligned with the program FIR, in
            // place of the program FIR and the group biquads. Only when the program FIR exists with the same latency.
            groupFIRs = groupEQ.filter { entry in
                guard let taps = entry.taps, let program = st.programFIR, eqMode != .midSide else { return false }
                return entry.lane < count && taps.count <= maxFIRTaps && entry.declaredLatencyFrames == program.declaredLatencyFrames
            }
            groupFIRLanes = Set(groupFIRs.map(\.lane))
            for entry in groupEQ where !groupFIRLanes.contains(entry.lane) {
                if eqMode == .midSide, shape.pairs.contains(where: { $0.a == entry.lane || $0.b == entry.lane }) {
                    throw UnifiedGraphFallbackReason.midSideGroupEQ
                }
                guard entry.lane < count, entry.sections.reduce(0, { $0 + $1.slotCount }) <= 3 * Int(N60_PEQ_MAX_SECTIONS) else {
                    throw UnifiedGraphFallbackReason.stageBudget
                }
                for (chunk, start) in stride(from: 0, to: entry.sections.count, by: Int(N60_PEQ_MAX_SECTIONS)).enumerated() {
                    let part = Array(entry.sections[start..<min(start + Int(N60_PEQ_MAX_SECTIONS), entry.sections.count)])
                    add(N60_STAGE_PEQ, Self.groupPEQBase + UInt32(entry.lane) + 32 * UInt32(chunk), lane: UInt32(entry.lane),
                        params: try UnifiedGraphConfiguration.groupPEQParameters(part))
                }
            }
            if let params = st.dynamicEQ {
                add(N60_STAGE_DYN_EQ, UnifiedGraphConfiguration.dynamicEQStageId, mask: coveredMask, params: params)
            }
            if midSideActive {
                for (index, pair) in shape.pairs.enumerated() {
                    add(N60_STAGE_MS_DECODE, N60_LSTAGE_MS_DECODE + UInt32(index),
                        lane: UInt32(pair.a), laneB: UInt32(pair.b))
                }
            }
            if let program = st.programFIR {
                let sharedMask = coveredMask & ~Self.mask(Array(groupFIRLanes))
                if program.right != nil || sharedMask != 0 {
                    try addFIR(N60_STAGE_FIR, program, base: Self.firStageBase, sharedMask: sharedMask,
                               leftLanes: leftMembers.filter { !groupFIRLanes.contains($0) },
                               rightLanes: rightMembers.filter { !groupFIRLanes.contains($0) })
                }
                for entry in groupFIRs {
                    add(N60_STAGE_FIR, Self.groupFIRBase + UInt32(entry.lane), lane: UInt32(entry.lane),
                        capacity: program.declaredLatencyFrames, params: entry.taps ?? [])
                }
                coveredLatency += Self.firPartitionFrames + program.declaredLatencyFrames
            }
        }
        // The core does not align latency across lanes: lanes the FIR / denoiser do not cover get a delta FIR so
        // every program lane reaches bass management with the same delay.
        let uncovered = (0..<count).filter { !covered.contains($0) && !groupFIRLanes.contains($0) }
        if coveredLatency > 0, !uncovered.isEmpty {
            let delta = Int(coveredLatency) - Int(Self.firPartitionFrames)
            guard delta >= 0, delta + 1 <= maxFIRTaps else { throw UnifiedGraphFallbackReason.latencyAlignment }
            var taps = [Float](repeating: 0, count: delta)
            taps.append(1)
            add(N60_STAGE_FIR, Self.deltaFIRStageId, mask: Self.mask(uncovered), capacity: UInt32(delta), params: taps)
        }
        // E6 S12g4 (G8, G12, G17): cleanup runs on every layout pair (it is per-channel linear); the stereo image, loudness,
        // de-esser and multiband stages run on the front pair. The core ranks all of them ahead of the compressor and the
        // room and speaker convolvers, so the frozen kernel order (after the convolvers) is recorded exception P6.
        if let params = st.cleanup {
            guard params.count == 26 else { throw UnifiedGraphFallbackReason.specRejected }
            // Every program lane the pairs do not cover (centre, LFE, back centre, odd lanes) gets a single-lane instance
            // (ABI v29, laneB == laneA): the filters are per-channel, so each lane is filtered like a pair member.
            let pairLanes = Set(shape.pairs.flatMap { [$0.a, $0.b] })
            let singles = (0..<count).filter { !pairLanes.contains($0) }
            guard !shape.pairs.isEmpty || !singles.isEmpty else { throw UnifiedGraphFallbackReason.noFrontPair }
            for (index, pair) in shape.pairs.enumerated() {
                add(N60_STAGE_CLEANUP, Self.cleanupStageBase + UInt32(index), lane: UInt32(pair.a), laneB: UInt32(pair.b),
                    params: params)
            }
            for lane in singles {
                add(N60_STAGE_CLEANUP, Self.cleanupStageBase + 100 + UInt32(lane), lane: UInt32(lane), laneB: UInt32(lane),
                    params: params)
            }
        }
        // E33 S12 (G22): the lane sets below come from `DynamicsSessionMapping`, the table the Dynamics page also prints.
        func mapped(_ module: ProductionDynamicsModule) -> DynamicsSessionMapping.Mapping {
            DynamicsSessionMapping.mapping(for: module, shape: shape, virtualSpeakers: virtualSpeakers, eqMode: eqMode,
                                           surroundDetector: surroundDetector)
        }
        let pairStages: [(n60_stage_kind, UInt32, [Float]?, Int, ProductionDynamicsModule)] = [
            (N60_STAGE_IMAGE, UnifiedGraphConfiguration.imageStageId, st.image, 8, .stereoMode),
            (N60_STAGE_LOUDNESS, UnifiedGraphConfiguration.loudnessStageId, st.loudness, 32, .loudnessMatch),
            (N60_STAGE_DEESS, UnifiedGraphConfiguration.deessStageId, st.deess, 12, .deEsser),
            (N60_STAGE_MULTIBAND, UnifiedGraphConfiguration.multibandStageId, st.multiband, 29, .multiband),
        ]
        for (kind, id, params, size, module) in pairStages {
            guard let params else { continue }
            guard params.count == size || (kind == N60_STAGE_MULTIBAND && (params.count == 43 || params.count == 44))
                || (kind == N60_STAGE_LOUDNESS && params.count == 34) else { throw UnifiedGraphFallbackReason.specRejected }
            let target = mapped(module)
            if let refusal = target.refusal { throw refusal }
            // E33 S13: with the flag on, the leveller follows a centre lane (the table's detector lanes name it).
            let stageParams = kind == N60_STAGE_LOUDNESS && surroundDetector
                ? SurroundDetectorParams.loudness(params, centre: shape.centerLane, pair: target.lanes) : params
            add(kind, id, lane: UInt32(target.lanes[0]), laneB: UInt32(target.lanes[1]), params: stageParams)
        }
        // E33 S13: with the flag on, the LFE takes the linked group's gain without entering its detector (the mapping table).
        let excludedLFE = surroundDetector ? shape.lfeLane : nil
        if let params = st.compressor {
            add(N60_STAGE_COMPRESSOR, UnifiedGraphConfiguration.compressorStageId, mask: mapped(.compressor).laneMask,
                params: SurroundDetectorParams.compressor(params, excluding: excludedLFE))
        }
        if let params = st.expander {
            add(N60_STAGE_EXPANDER, UnifiedGraphConfiguration.expanderStageId, mask: mapped(.expander).laneMask,
                params: SurroundDetectorParams.expander(params, excluding: excludedLFE))
        }
        if var params = st.restore, let restoreKind = UnifiedGraphRestoreEngine.kind(paramCount: params.count) {
            // E38 S14: the LFE takes the group's gain without entering the detector (parameter 13 is the lane + 1; E38 S19, Q35: the
            // HPR engine's parameter 10, where the LFE is delayed and takes the mains' Contrast gain).
            let target = mapped(.transientsContrast)
            if let lfe = shape.lfeLane, target.laneMask.nonzeroBitCount > 1, target.laneMask & (1 << UInt64(lfe)) != 0 {
                params[UnifiedGraphRestoreEngine.excludedLaneIndex(kind: restoreKind)] = Float(lfe + 1)
            }
            add(restoreKind, UnifiedGraphConfiguration.restoreStageId, mask: target.laneMask, params: params)
        }
        var postLatency: UInt32 = 0
        var lanePlanCovered: UInt64 = 0
        var planLatency: UInt32 = 0
        if let plan = roomLanes {
            let sourceLanes = count + subLaneCount
            guard !hasPostConvolver, sourceLanes <= Int(spec.outputChannels), plan.laneCount == sourceLanes,
                  !plan.stages.isEmpty, plan.stages.count <= sourceLanes,
                  plan.declaredLatencyFrames <= N60_GRAPH_MAX_DELAY_FRAMES,
                  plan.coveredMask < (UInt64(1) << UInt64(sourceLanes)) else {
                throw UnifiedGraphFallbackReason.specRejected
            }
            for (index, stage) in plan.stages.enumerated() {
                guard !stage.taps.isEmpty, stage.taps.count <= (stage.twoBand == nil ? maxFIRTaps : UnifiedGraphFIRScheme.uniformMaxTaps),
                      (stage.twoBand?.lowTaps.count ?? 1) <= UnifiedGraphFIRScheme.uniformMaxTaps,
                      !(stage.twoBand?.lowTaps.isEmpty ?? false), stage.laneMask != 0,
                      stage.laneMask & lanePlanCovered == 0 else {
                    throw UnifiedGraphFallbackReason.convolutionProgramUnavailable
                }
                lanePlanCovered |= stage.laneMask
                add(stage.graphKind, RoomCorrectionRateCache.stageIDBase + UInt32(index), mask: stage.laneMask,
                    capacity: plan.declaredLatencyFrames, params: stage.graphParams)
                // The two-band stage aligns both paths to 72 (D - 1) + 256 D frames.
                let stageLatency = stage.twoBand.map { 72 * ($0.decimation - 1) + Self.firPartitionFrames * $0.decimation }
                    ?? Self.firPartitionFrames
                planLatency = max(planLatency, stageLatency)
            }
            postLatency = planLatency + plan.declaredLatencyFrames
        }
        if hasPostConvolver, let fl = shape.frontLeft, let fr = shape.frontRight {
            let frontMask = Self.mask([fl, fr])
            if let room = st.roomFIR {
                try addFIR(N60_STAGE_ROOM_FIR, room, base: Self.roomStageBase, sharedMask: frontMask,
                           leftLanes: [fl], rightLanes: [fr])
                postLatency += Self.firPartitionFrames + room.declaredLatencyFrames
            }
            if let speaker = st.speakerIR {
                try addFIR(N60_STAGE_SPEAKER_IR, speaker, base: Self.speakerStageBase, sharedMask: frontMask,
                           leftLanes: [fl], rightLanes: [fr])
                postLatency += Self.firPartitionFrames + speaker.declaredLatencyFrames
            }
        }
        if let params = st.ambient {
            add(N60_STAGE_AMBIENT, UnifiedGraphConfiguration.ambientStageId, mask: programMask, params: params)
        }
        if let fl = shape.frontLeft, let fr = shape.frontRight, !virtualSpeakers {
            if let amount = st.crossfeedAmount {
                add(N60_STAGE_CROSSFEED, UnifiedGraphConfiguration.crossfeedStageId,
                    lane: UInt32(fl), laneB: UInt32(fr), params: [amount])
            }
            if let params = st.crosstalk {
                add(N60_STAGE_CROSSTALK, UnifiedGraphConfiguration.crosstalkStageId,
                    lane: UInt32(fl), laneB: UInt32(fr), params: params)
            }
            for (stereoLane, lane) in [(left, fl), (right, fr)] {
                if let total = stereoLane.fractionalDelayFrames {
                    guard let split = RateCapacity.splitFractionalDelay(totalFrames: total) else {
                        throw UnifiedGraphFallbackReason.specRejected
                    }
                    if split.wholeFrames >= 1 {
                        add(N60_STAGE_DELAY, Self.interChannelWholeDelayBase + UInt32(lane), lane: UInt32(lane),
                            capacity: split.wholeFrames, params: [Float(split.wholeFrames)])
                    }
                    add(N60_STAGE_FRAC_DELAY, Self.interChannelDelayBase + UInt32(lane), lane: UInt32(lane),
                        params: [Float(split.stageWhole), Float(split.fraction)])
                } else if let frames = try UnifiedGraphConfiguration.delayFrames(
                    stereoLane.delayMilliseconds, extraFrames: stereoLane.delayFrames, sampleRate: spec.sampleRate) {
                    add(N60_STAGE_DELAY, Self.interChannelDelayBase + UInt32(lane), lane: UInt32(lane),
                        capacity: frames, params: [Float(frames)])
                }
            }
        }
        for (lane, frames) in laneDelayFrames.sorted(by: { $0.key < $1.key }) {
            // A lane plan's sub lanes follow the program lanes (the ABX override delays them with the mains).
            let limit = roomLanes == nil ? count : count + subLaneCount
            guard lane >= 0, lane < limit, frames <= N60_GRAPH_MAX_DELAY_FRAMES else {
                throw UnifiedGraphFallbackReason.latencyAlignment
            }
            add(N60_STAGE_DELAY, Self.laneDelayBase + UInt32(lane), lane: UInt32(lane),
                capacity: frames, params: [Float(frames)])
        }
        if let params = st.pauseGate {
            add(N60_STAGE_PAUSE_GATE, UnifiedGraphConfiguration.pauseGateStageId, mask: mapped(.pauseGate).laneMask, params: params)
        }
        // Room and IR convolvers delay the front pair only; every other lane (subs included) catches up. A lane plan
        // aligns the source lanes only: routed output lanes after them are aligned by the routing compiler.
        if postLatency > 0, roomLanes != nil {
            guard postLatency <= N60_GRAPH_MAX_DELAY_FRAMES else { throw UnifiedGraphFallbackReason.latencyAlignment }
            for lane in 0..<(count + subLaneCount) where lanePlanCovered & (UInt64(1) << UInt64(lane)) == 0 {
                add(N60_STAGE_DELAY, Self.alignmentDelayBase + UInt32(lane), lane: UInt32(lane),
                    capacity: postLatency, params: [Float(postLatency)])
            }
        } else if postLatency > 0, let fl = shape.frontLeft, let fr = shape.frontRight {
            guard postLatency <= N60_GRAPH_MAX_DELAY_FRAMES else { throw UnifiedGraphFallbackReason.latencyAlignment }
            // E38 S54: on a routed graph only the source lanes catch up; the output lanes are fed from them.
            for lane in 0..<(spec.firstRoutedOutputLane ?? Int(spec.outputChannels)) where lane != fl && lane != fr {
                add(N60_STAGE_DELAY, Self.alignmentDelayBase + UInt32(lane), lane: UInt32(lane),
                    capacity: postLatency, params: [Float(postLatency)])
            }
        }

        if let protection {
            let params = UnifiedGraphConfiguration.protectionParameters(protection)
            if spec.stages.contains(where: { $0.stageId == N60_LSTAGE_PROTECTION }) {
                // Binaural: the layout's safety limiter on the ears is never replaced. The user's protection is a
                // second stage on the ears that runs ahead of it.
                guard virtualSpeakers else { throw UnifiedGraphFallbackReason.specRejected }
                add(N60_STAGE_PROTECTION, Self.userProtectionStageId, mask: 0b11, params: params)
            } else if let policy = outputProtection {
                if policy.independent {
                    for lane in 0..<count {
                        add(N60_STAGE_PROTECTION, UnifiedGraphOutputProtection.userLaneStageBase + UInt32(lane),
                            mask: UInt64(1) << UInt64(lane), params: policy.laneParameters(params, lane: lane))
                    }
                } else {
                    add(N60_STAGE_PROTECTION, N60_LSTAGE_PROTECTION, mask: Self.mask(Array(0..<count)),
                        params: UnifiedGraphOutputProtection.clampedUserParameters(params))
                }
                guard count + protectedSubLanes <= Int(spec.outputChannels) else {
                    throw UnifiedGraphFallbackReason.laneCountMismatch
                }
                for lane in count..<(count + protectedSubLanes) {
                    add(N60_STAGE_PROTECTION, UnifiedGraphOutputProtection.userLaneStageBase + UInt32(lane),
                        mask: UInt64(1) << UInt64(lane), params: policy.laneParameters(params, lane: lane))
                }
            } else {
                add(N60_STAGE_PROTECTION, N60_LSTAGE_PROTECTION, mask: Self.mask(Array(0..<count)), params: params)
            }
        }

        // Balance multiplies the output gain of the left and right members (the ears when binaural).
        let balance: [(lane: Int, gain: Float)] = virtualSpeakers
            ? [(0, left.outputGain), (1, right.outputGain)]
            : leftMembers.map { ($0, left.outputGain) } + rightMembers.map { ($0, right.outputGain) }
        for item in balance where item.gain != 1 {
            let id = N60_LSTAGE_OUTPUT_GAIN + UInt32(item.lane)
            guard let index = spec.stages.firstIndex(where: { $0.stageId == id }),
                  let current = spec.stages[index].params.first else {
                throw UnifiedGraphFallbackReason.specRejected
            }
            // A full balance is 0, and a lane with inverted polarity has a negative output gain (E38 G165).
            let product = current * item.gain
            guard item.gain >= 0, product.isFinite, abs(product) <= 10_000 else {
                throw UnifiedGraphFallbackReason.gainOutOfRange
            }
            spec.stages[index].params[0] = product
        }

        // Merge by the core's stage position; an existing stage stays ahead of a program stage at the same position.
        var merged: [(position: Double, origin: Int, index: Int, stage: UnifiedGraphStageSpec)] = []
        for (index, stage) in spec.stages.enumerated() {
            // The probe feed (ABI v51) takes the position of the MIMO stage after it, so it stays directly in front of it.
            let follower = stage.kind == N60_STAGE_PROBE_FEED.rawValue && index + 1 < spec.stages.count ? spec.stages[index + 1].kind : stage.kind
            merged.append((Self.position(of: follower), 0, index, stage))
        }
        for (index, stage) in added.enumerated() {
            merged.append((Self.position(of: stage.kind), 1, index, stage))
        }
        merged.sort { ($0.position, $0.origin, $0.index) < ($1.position, $1.origin, $1.index) }
        guard merged.count <= Self.maxStages else { throw UnifiedGraphFallbackReason.stageBudget }
        spec.stages = merged.map(\.stage)
        // The safety limiter stays the last protection stage.
        if let user = spec.stages.firstIndex(where: { $0.stageId == Self.userProtectionStageId }),
           let safety = spec.stages.firstIndex(where: { $0.stageId == N60_LSTAGE_PROTECTION }), safety < user {
            spec.stages.insert(spec.stages.remove(at: safety), at: user)
        }
    }

    /// The core's processing position of each stage kind (`n60/graph.h`).
    static func position(of kind: UInt32) -> Double {
        positions[kind] ?? 100
    }

    private static let positions: [UInt32: Double] = [
        N60_STAGE_SANITISE.rawValue: 1, N60_STAGE_METER_IN.rawValue: 2, N60_STAGE_UPMIX.rawValue: 2.5, N60_STAGE_GAIN.rawValue: 3,
        N60_STAGE_DENOISER.rawValue: 4, N60_STAGE_MS_ENCODE.rawValue: 5, N60_STAGE_PEQ.rawValue: 6,
        N60_STAGE_DYN_EQ.rawValue: 7, N60_STAGE_MS_DECODE.rawValue: 8, N60_STAGE_FIR.rawValue: 9,
        N60_STAGE_ANALYSER_TAP_EQ.rawValue: 9.5, N60_STAGE_ANALYSER_TAP_DYN.rawValue: 11.5,
        N60_STAGE_COMPRESSOR.rawValue: 10, N60_STAGE_EXPANDER.rawValue: 11, N60_STAGE_METER_OUT.rawValue: 12,
        N60_STAGE_GENERATOR.rawValue: 3.5, N60_STAGE_EXTERNAL.rawValue: 12.5, N60_STAGE_LANE_DELAY.rawValue: 12.6, N60_STAGE_BASS_MGMT.rawValue: 13,
        N60_STAGE_STEREO_CROSSOVER.rawValue: 13, N60_STAGE_ROOM_FIR.rawValue: 14, N60_STAGE_ROOM_FIR_TWO_BAND.rawValue: 14,
        N60_STAGE_SPEAKER_IR.rawValue: 15, N60_STAGE_AMBIENT.rawValue: 16, N60_STAGE_CORE_DYNAMICS.rawValue: 17,
        N60_STAGE_BINAURAL.rawValue: 17.5, N60_STAGE_CROSSFEED.rawValue: 19,
        N60_STAGE_CROSSTALK.rawValue: 20, N60_STAGE_OUTPUT_GAIN.rawValue: 21, N60_STAGE_HEADPHONE.rawValue: 22,
        N60_STAGE_PAUSE_GATE.rawValue: 23, N60_STAGE_DELAY.rawValue: 24, N60_STAGE_FRAC_DELAY.rawValue: 24,
        N60_STAGE_SOURCE_DELAY.rawValue: 23.4, N60_STAGE_SOURCE_FRAC_DELAY.rawValue: 23.4,
        N60_STAGE_ANC_GUARD.rawValue: 25, N60_STAGE_ANC_INJECT.rawValue: 26, N60_STAGE_PROTECTION.rawValue: 27,
        N60_STAGE_THERMAL_LIMIT.rawValue: 26.5, N60_STAGE_MUTE.rawValue: 28, N60_STAGE_ANC_CAPTURE.rawValue: 29, N60_STAGE_FINAL_SANITISE.rawValue: 30,
        N60_STAGE_FINAL_METER.rawValue: 31, N60_STAGE_DITHER.rawValue: 30.5,
        N60_STAGE_CLEANUP.rawValue: 3.7, N60_STAGE_IMAGE.rawValue: 9.6, N60_STAGE_LOUDNESS.rawValue: 9.7,
        N60_STAGE_DEESS.rawValue: 9.8, N60_STAGE_MULTIBAND.rawValue: 9.9, N60_STAGE_DYN_RESTORE_HPR.rawValue: 11.2,
        N60_STAGE_MIMO.rawValue: 13.5, N60_STAGE_MIMO_ROUTED.rawValue: 23.55,
        N60_STAGE_ROUTE.rawValue: 23.5, N60_STAGE_XOVER.rawValue: 23.6,
        N60_STAGE_DRIVER_FIR.rawValue: 23.7, N60_STAGE_DRIVER_FIR_TWO_BAND.rawValue: 23.7,
    ]
}
