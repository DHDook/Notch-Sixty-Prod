import Foundation

/// One PEQ section for the core stage: types 0 to 8 of `N60BiquadFilterType`, or type 9 (the Linkwitz transform) as the
/// kernel's prepared coefficients (E6 S12e, ABI v26: two core slots, a numerator and a denominator).
struct UnifiedGraphPEQSection: Equatable, Sendable {
    var type: Int
    var frequencyHz: Double
    var gainDB: Double
    var q: Double
    /// b0, b1, b2, a1, a2 of the prepared biquad; required for type 9, ignored otherwise.
    var coefficients: [Float]?
    /// E23 S1b (E6 G31): the same biquad in double deviation form (n0, n1, n2, d0, d1; see graph.h), which the core reads
    /// when set so poles near z = 1 are not quantised to float. Type 9 only.
    var linkwitzDeviation: [Double]?

    init(type: Int, frequencyHz: Double, gainDB: Double, q: Double, coefficients: [Float]? = nil,
         linkwitzDeviation: [Double]? = nil) {
        self.type = type
        self.frequencyHz = frequencyHz
        self.gainDB = gainDB
        self.q = q
        self.coefficients = coefficients
        self.linkwitzDeviation = linkwitzDeviation
    }

    /// The graph section of one compiled `EQBand` section (b0, b1, b2, a1, a2). A first-order pass or shelf section
    /// (b2 and a2 are zero) takes the core's first-order type (E33 G119); it would otherwise be redesigned as second order.
    static func compiled(type: Int, frequencyHz: Double, gainDB: Double, q: Double, coefficients: [Float],
                         linkwitzDeviation: [Double]? = nil) -> UnifiedGraphPEQSection {
        let firstOrder = (1...4).contains(type) && coefficients.count == 5 && coefficients[2] == 0 && coefficients[4] == 0
        return UnifiedGraphPEQSection(
            type: firstOrder ? type + Int(N60_PEQ_SECTION_FIRST_ORDER_BASE) : type, frequencyHz: frequencyHz, gainDB: gainDB,
            q: firstOrder ? 0.5.squareRoot() : q, coefficients: type == 9 ? coefficients : nil,
            linkwitzDeviation: type == 9 ? linkwitzDeviation : nil)
    }

    /// Core PEQ slots this section takes.
    var slotCount: Int { type == 9 ? 2 : 1 }
}

/// One program lane of a speaker graph.
struct UnifiedGraphLane: Equatable, Sendable {
    /// Linear gain applied before the lane's EQ (calibration trim, LFE in-band gain).
    var preGain: Float = 1
    /// Linear gain applied after bass management (output, balance, master).
    var outputGain: Float = 1
    var delayMilliseconds: Double = 0
    /// Whole frames of delay added to `delayMilliseconds` (the kernel's integer inter-channel taps).
    var delayFrames: UInt32 = 0
    /// Total fractional (Thiran) delay in frames from the kernel's inter-channel delay; replaces `delayFrames`
    /// with a FRAC_DELAY stage when set.
    var fractionalDelayFrames: Double?
    /// E25 S2: speaker feed calibration. Polarity flips the sign of the output gain; the delay is added after the
    /// ordinary lane delay and is real latency (not an inter-channel tap the kernel path also applies).
    var polarityInverted = false
    var calibrationDelayFrames: Double = 0
    /// E6 S12g2: the N-channel path's lane delay, which the legacy render core applies before the crossover so the
    /// bass sum carries it. With bass management it becomes a LANE_DELAY stage ahead of BASS_MGMT; without bass
    /// management the translator uses `delayMilliseconds` and this stays zero.
    var preBassDelayMilliseconds: Double = 0
    var eq: [UnifiedGraphPEQSection] = []
}

extension UnifiedGraphLane {
    /// The kernel's integer inter-channel taps. The kernel applies them per lane without adding
    /// them to its snapshot latency, so they are not a path difference to align across a fade.
    var interChannelTapFrames: UInt32 {
        let fractional = fractionalDelayFrames ?? 0
        guard fractional.isFinite, fractional >= 0, fractional < 8190 else { return delayFrames }
        return delayFrames + UInt32(fractional.rounded(.down))
    }
}

/// E6 S8d: the taps of a kernel convolver program (program FIR, room correction or speaker IR), as the control plane
/// prepared them. `right == nil` means the kernel uses `left` on both channels.
struct UnifiedGraphFIRProgram: Equatable, Sendable {
    var generation: UInt64
    var left: [Float]
    var right: [Float]?
    /// The filter's own group delay, reported in the snapshot latency but never applied.
    var declaredLatencyFrames: UInt32
}

/// Stereo-only stages the kernel runs between the EQ and the output gain, as raw core
/// parameter lists (see `n60/graph.h`). Every list was verified against the kernel's own
/// snapshot setters by `N60UnifiedGraphEligibility.h` before it gets here.
struct UnifiedGraphStereoStages: Equatable, Sendable {
    /// Mid/Side EQ: the EQ sections run on (mid, side) instead of (left, right).
    var midSideEQ = false
    /// Spectral denoiser (runs before the EQ, as in the kernel).
    var denoiser: [Float]?
    /// The denoiser's own reported latency (its snapshot's `latencyFrames`), which the lane alignment uses.
    var denoiserLatencyFrames: UInt32 = 0
    /// Dynamic EQ (runs after the EQ sections).
    var dynamicEQ: [Float]?
    var compressor: [Float]?
    var expander: [Float]?
    var ambient: [Float]?
    var crossfeedAmount: Float?
    /// E35 S2 (graph ABI v58): the CROSSTALK list from `CrosstalkCancellerDesign.parameters`; nil until E35 S3 wires the page.
    var crosstalk: [Float]?
    var pauseGate: [Float]?
    /// E6 S12a: DC offset, infrasonic, mains notch and hum detector (the CLEANUP stage's 26 parameters); nil when all are off.
    var cleanup: [Float]?
    /// E6 S12b: stereo mode and widener (IMAGE, 8 parameters) and de-harsh and de-esser (DEESS, 12); nil when all off.
    var image: [Float]?
    var deess: [Float]?
    /// E6 S12c: loudness match, contour and dialogue leveler (LOUDNESS, 32 parameters); nil when all off.
    var loudness: [Float]?
    /// E6 S12d: the three-band multiband compressor (MULTIBAND, 29 parameters; 43 with the E28 S7c extras); nil when off.
    var multiband: [Float]?
    /// E38 S19 (graph ABI v64): Transients & Contrast, the HPR engine (`N60_STAGE_DYN_RESTORE_HPR`, 11 parameters); nil when off.
    /// E38 S20 (graph ABI v65): the 14-parameter gain engine is retired; `UnifiedGraphRestoreEngine.kind(paramCount:)` refuses its count.
    var restore: [Float]?
    /// Program convolution (kernel: after the EQ, before the compressor).
    var programFIR: UnifiedGraphFIRProgram?
    /// Room correction and speaker IR (kernel: after bass management's slot, before ambient and the core dynamics).
    var roomFIR: UnifiedGraphFIRProgram?
    var speakerIR: UnifiedGraphFIRProgram?
    /// Stereo crossover and bass management of the kernel's snapshot (core stage parameters, 8 values; E6 S8d group 4).
    var crossover: [Float]?

    var isEmpty: Bool { self == UnifiedGraphStereoStages() }
}

struct UnifiedGraphSubwoofer: Equatable, Sendable {
    /// Bass-management sub gain plus the sub's own calibration gain.
    var gainDB: Double = 0
    var polarityInverted = false
    var delayMilliseconds: Double = 0
    var eq: [UnifiedGraphPEQSection] = []
}

struct UnifiedGraphBassManagement: Equatable, Sendable {
    var crossoverHz: Double = 80
    var redirectDB: Double = 0
    /// E26 G38: the stereo bus splitter's sub is the mean of the two main low-passes (0.5 * (L + R)); `BASS_MGMT` sums
    /// them. A two-main layout without an LFE lane sets this redirect so its sub plays the programme at the stereo level.
    static let twoMainMeanRedirectDB = -20 * log10(2.0)
    /// Program lane of the LFE channel, or nil when the layout has none.
    var lfeLane: Int?
    var lfeLowPassHz: Double = 120
    var lfeGainDB: Double = 10
    /// E6 S12g: the Linkwitz-Riley 8 (48 dB per octave) split in place of the default Linkwitz-Riley 4.
    var steepSplit = false
    /// E8 S11: the split's filter spec `[hp family, hp order, lp family, lp order]` (the stereo crossover's own filters
    /// when the crossover feeds the sub lanes). Takes the place of `steepSplit` when set.
    var filterSpec: [Float]?
    var subwoofers: [UnifiedGraphSubwoofer]
    /// E38 S9: the phase-mode trailer (graph ABI 61); nil is minimum phase and leaves the parameters as before.
    var phase: UnifiedGraphBassPhase?
}

struct UnifiedGraphProtection: Equatable, Sendable {
    var limiterEnabled = true
    var ceilingDB: Double
    var attackMilliseconds: Double
    var releaseMilliseconds: Double
    var lookAheadMilliseconds: Double
    var truePeakGuard: Bool
    var oversampling: Int
    /// ABI v12 extension: the soft clipper and the gain rider (nil leaves the stage at its seven-parameter form).
    var clipper: UnifiedGraphSoftClipper?
    var rider: UnifiedGraphGainRider?
    /// E33 S14 (graph ABI v46): programme-dependent release; the fixed release value is ignored while it is on.
    var autoRelease = false
}

struct UnifiedGraphSoftClipper: Equatable, Sendable {
    var enabled: Bool
    var driveDB: Double
    var thresholdDB: Double
    var knee: Double
    var curve: Int
    var autoCompensate: Bool
    var asymmetryDB: Double
}

struct UnifiedGraphGainRider: Equatable, Sendable {
    var enabled: Bool
    var targetDB: Double
    var maxDB: Double
    var speed: Int
}

/// E27 S2c: the Equalizer analyser's two taps (design note 16). Present when the stereo graph carries them; the
/// demand flags are live parameters, so toggling a tap never rebuilds the graph.
struct UnifiedGraphAnalyserTaps: Equatable, Sendable {
    /// Ring length per lane; covers the largest analysis transform (32,768 frames at 384 kHz) with headroom.
    static let capacityFrames: UInt32 = RateCapacity.fixedRingFrames
    var eqDemand = false
    var dynDemand = false
}

/// E6 S12g4: the speaker optimizer's per-role linear-phase FIR on an N-channel graph. Corrected lanes run their own
/// taps; every other program lane (the LFE included) gets a delay-only delta FIR, so all lanes reach bass management with
/// the same latency (`firPartitionFrames + declaredLatencyFrames`), the legacy render core's coherence rule.
struct UnifiedGraphOptimizerFIR: Equatable, Sendable {
    static let stageBase: UInt32 = 5_000
    static let deltaStageId: UInt32 = 5_100
    static let partitionFrames: UInt32 = 256
    /// Linear-phase group delay of every tap set, (taps - 1) / 2.
    var declaredLatencyFrames: UInt32
    /// Program lane index to its taps (all the same length).
    var taps: [Int: [Float]]
}

/// What the engine wants rendered: program lanes (and optional sub lanes) in the shipping
/// engine's terms. `UnifiedGraphConfiguration.makeSpec()` is the single place that decides the
/// stage list, so the stereo hook, the multichannel path and the tests all agree.
struct UnifiedGraphConfiguration: Equatable, Sendable {
    var sampleRate: Double
    var maxBlockFrames: UInt32 = RateCapacity.fixedRingFrames
    var lanes: [UnifiedGraphLane]
    var inputGain: Float = 1
    /// E11 S7: measurement source stage params (11 floats, or 13 for the cued sweep of ABI v48, from `SignalGeneratorSettings.stageParams`), placed after the
    /// input gain so protection still guards it. nil for normal playback.
    var generatorParams: [Float]?
    /// E12 S4a: program lanes the generator plays on (bit n = lane n); nil means every program lane. The core mutes the
    /// other lanes while the generator is active, so one lane at a time can be level-set.
    var generatorLaneMask: UInt64?
    /// E19 S12c-sub (graph ABI v51): the probe's 13-value cued sweep block. Emitted as `N60_STAGE_PROBE_FEED` directly before
    /// the MIMO stage (after bass management and routing), so the sweep enters the stage's own input. Needs `mimo`.
    var probeFeedParams: [Float]?
    var bassManagement: UnifiedGraphBassManagement?
    /// E8 S11: lanes (bit n = lane n, sub lanes after the program lanes) a MUTE stage silences, for the stereo
    /// crossover's monitor audition when it feeds sub lanes. 0 adds no stage.
    var mutedLanes: UInt64 = 0
    var protection: UnifiedGraphProtection?
    /// Two-lane configurations only.
    var stereoStages = UnifiedGraphStereoStages()
    /// The kernel denoiser's view while it is off (ignored when the denoiser stage is present).
    var denoiserPark: UnifiedGraphDenoiserPark?
    /// E6 S9a/S11: `.canonical` (the default since S11, stereo included) orders stages as the core does and lifts four
    /// kernel-order guards. `.kernelParity` is kept only so tests can still exercise those guards.
    var orderPolicy: UnifiedGraphOrderPolicy = .canonical
    /// E6 S9a: program DSP mapped onto the lane sets of this layout (N-channel graphs). Needs empty `stereoStages`.
    var programDSP: UnifiedGraphProgramDSP?
    /// E9 S3: the core's FIR engine for this graph (`UnifiedGraphFIRScheme`); it sets every FIR tap limit below.
    var firScheme: UInt32 = UnifiedGraphFIRScheme.current()
    /// E9 S5: protection on every output (`e9.output-protection`): sub lanes protected, the independent switch and the
    /// always-on hard limit. nil (the flag off) leaves the graph exactly as before.
    var outputProtection: UnifiedGraphOutputProtection? = UnifiedGraphOutputProtection.current()
    /// E8 S3: speaker routing (ROUTE, XOVER and per-output delay and protection). nil leaves the graph exactly as before.
    var routing: UnifiedGraphRouting?
    /// E26 S6a: ANC guard, inject and capture stages with the sub lane as an actuator. nil leaves the graph as before.
    /// The anti-noise source and error lanes are appended after every other lane (see `ancLaneBase`).
    var ancActuators: UnifiedGraphAncActuators?
    /// E27 S2c: analyser taps at the EQ output and after dynamics (two program lanes only). nil leaves the graph as before.
    var analyserTaps: UnifiedGraphAnalyserTaps?
    /// E6 S12g4: speaker optimizer FIR (N-channel graphs). nil leaves the graph as before.
    var optimizerFIR: UnifiedGraphOptimizerFIR?
    /// E19 S6: MIMO room treatment (`N60_STAGE_MIMO`, behind `e19.mimo-treatment`; the flag is read in Swift by the arm
    /// controller, never here). nil leaves the graph bit-identical. A routed graph takes only a routed design (E19 S10).
    var mimo: UnifiedGraphMIMOStage?

    var subwooferCount: Int { bassManagement?.subwoofers.count ?? 0 }
    /// First appended ANC lane: the lanes the graph had before the actuators were added.
    var ancLaneBase: Int { lanes.count + subwooferCount + (routing?.outputLaneCount ?? 0) }
    var channelCount: Int { ancLaneBase + (ancActuators?.appendedLaneCount ?? 0) }

    static let maxSubwoofers = 8

    func makeSpec() throws -> UnifiedGraphSpec {
        guard sampleRate >= N60_GRAPH_MIN_SAMPLE_RATE, sampleRate <= N60_GRAPH_MAX_SAMPLE_RATE else {
            throw UnifiedGraphError.invalidConfiguration("sample rate")
        }
        let programLanes = lanes.count
        guard programLanes >= 1, channelCount <= Int(N60_GRAPH_MAX_CHANNELS),
              subwooferCount <= Self.maxSubwoofers else {
            throw UnifiedGraphError.invalidConfiguration("channel count")
        }
        guard inputGain > 0, inputGain <= 10_000 else {
            throw UnifiedGraphError.invalidConfiguration("input gain")
        }
        let all = N60_LANE_ALL
        let stereo = stereoStages
        if !stereo.isEmpty, programLanes != 2 {
            throw UnifiedGraphError.unsupportedConfiguration("stereo stages need two lanes")
        }
        // Owner decision of 24 Oct 2026: ambient compensation runs after the compressor and expander and before
        // protection on every path, so the ambient boost never feeds the dynamics' detectors. The kernel runs it
        // before them; that difference is the recorded S11 parity exception (the kernel is now the frozen fallback).
        let canonical = orderPolicy == .canonical
        if let programDSP {
            guard stereo.isEmpty, programDSP.shape.laneCount == programLanes else {
                throw UnifiedGraphError.invalidConfiguration("program DSP lanes")
            }
        }
        if !canonical, stereo.programFIR != nil, stereo.dynamicEQ != nil || stereo.midSideEQ {
            // The kernel runs the convolution inside the mid/side pair and before the dynamic EQ.
            throw UnifiedGraphError.unsupportedConfiguration("program FIR with mid/side or dynamic EQ")
        }
        let hasPostConvolver = stereo.roomFIR != nil || stereo.speakerIR != nil
        if !canonical, hasPostConvolver, stereo.expander != nil {
            throw UnifiedGraphError.unsupportedConfiguration("expander with room or speaker IR")
        }
        if !canonical, hasPostConvolver, !(bassManagement?.subwoofers.isEmpty ?? true) {
            // Where the kernel feeds the sub relative to the room and speaker convolvers is not reproduced.
            throw UnifiedGraphError.unsupportedConfiguration("room or speaker IR with subwoofers")
        }
        let programMask: UInt64 = (UInt64(1) << UInt64(programLanes)) - 1
        var stages: [UnifiedGraphStageSpec] = []
        func add(_ kind: n60_stage_kind, _ id: UInt32, lane: UInt32 = 0, mask: UInt64 = 0,
                 capacity: UInt32 = 0, params: [Float] = []) {
            stages.append(UnifiedGraphStageSpec(
                kind: kind.rawValue, stageId: id, laneA: lane, laneMask: mask,
                capacityFrames: capacity, params: params
            ))
        }
        /// One FIR stage when both channels share taps, else one per lane (the core applies identical taps to every
        /// lane a stage selects).
        func addFIR(_ kind: n60_stage_kind, _ program: UnifiedGraphFIRProgram, baseId: UInt32) throws {
            guard !program.left.isEmpty, program.left.count <= UnifiedGraphFIRScheme.maxTaps(firScheme),
                  program.right == nil || program.right?.count == program.left.count,
                  program.declaredLatencyFrames <= N60_GRAPH_MAX_DELAY_FRAMES else {
                throw UnifiedGraphError.unsupportedConfiguration("FIR taps")
            }
            if let right = program.right {
                add(kind, baseId, lane: 0, capacity: program.declaredLatencyFrames, params: program.left)
                add(kind, baseId + 1, lane: 1, capacity: program.declaredLatencyFrames, params: right)
            } else {
                add(kind, baseId, mask: programMask, capacity: program.declaredLatencyFrames, params: program.left)
            }
        }
        add(N60_STAGE_SANITISE, N60_LSTAGE_SANITISE, lane: all)
        // E33 S10 (graph ABI v44): detect and generation, both 0; the host publishes them live (UnifiedGraphHost).
        add(N60_STAGE_METER_IN, N60_LSTAGE_METER_IN, lane: all, params: FeatureFlags.isEnabledProcessWide(.eqPageEnhancements) ? [0, 0] : [])
        add(N60_STAGE_GAIN, N60_LSTAGE_INPUT_GAIN, lane: all, params: [inputGain])
        for (index, lane) in lanes.enumerated() {
            // The output gain holds the volume, mute and balance, so it may be 0 (E38 G165).
            guard lane.preGain > 0, lane.preGain <= 10_000, lane.outputGain >= 0,
                  lane.outputGain <= 10_000 else {
                throw UnifiedGraphError.invalidConfiguration("lane gain")
            }
            add(N60_STAGE_GAIN, Self.preGainStageBase + UInt32(index), lane: UInt32(index),
                params: [lane.preGain])
        }
        // The core ranks the generator after every GAIN stage (rank 3.5), so it follows the lane pre-gains.
        if let generatorParams {
            guard generatorParams.count == 11 || generatorParams.count == 13 else { throw UnifiedGraphError.invalidConfiguration("generator") }
            let mask = generatorLaneMask ?? programMask
            guard mask != 0, mask & ~programMask == 0 else { throw UnifiedGraphError.invalidConfiguration("generator lanes") }
            add(N60_STAGE_GENERATOR, Self.generatorStageId, mask: mask, params: generatorParams)
        }
        if !canonical, stereo.dynamicEQ != nil, stereo.midSideEQ {
            // The kernel runs the dynamic EQ after the mid/side decode; the core runs it before.
            throw UnifiedGraphError.unsupportedConfiguration("dynamic EQ with mid/side EQ")
        }
        if let params = stereo.cleanup {
            guard params.count == 26 else { throw UnifiedGraphError.invalidConfiguration("cleanup") }
            guard programLanes == 2 else { throw UnifiedGraphError.unsupportedConfiguration("cleanup needs two lanes") }
            stages.append(UnifiedGraphStageSpec(
                kind: N60_STAGE_CLEANUP.rawValue, stageId: Self.cleanupStageId, laneA: 0, laneB: 1, params: params))
        }
        if let params = stereo.denoiser {
            add(N60_STAGE_DENOISER, Self.denoiserStageId, mask: programMask, params: params)
        }
        let msActive = stereo.midSideEQ && lanes.contains(where: { !$0.eq.isEmpty })
        if msActive {
            stages.append(UnifiedGraphStageSpec(
                kind: N60_STAGE_MS_ENCODE.rawValue, stageId: N60_LSTAGE_MS_ENCODE, laneA: 0, laneB: 1))
        }
        for (index, lane) in lanes.enumerated() where !lane.eq.isEmpty {
            // E6 S12e: more than 16 slots chain PEQ stages in order (the chain is the cascade); the first keeps the
            // ordinary id so a configuration within one stage is unchanged.
            let chunks = try Self.peqChunks(lane.eq)
            for (chunk, params) in chunks.enumerated() {
                let id = chunk == 0 ? N60_LSTAGE_PEQ_LANE + UInt32(index) : Self.wideEQStageId + UInt32(index) * 64 + UInt32(chunk)
                add(N60_STAGE_PEQ, id, lane: UInt32(index), params: params)
            }
        }
        if let params = stereo.dynamicEQ {
            add(N60_STAGE_DYN_EQ, Self.dynamicEQStageId, mask: programMask, params: params)
        }
        if msActive {
            stages.append(UnifiedGraphStageSpec(
                kind: N60_STAGE_MS_DECODE.rawValue, stageId: N60_LSTAGE_MS_DECODE, laneA: 0, laneB: 1))
        }
        if let program = stereo.programFIR {
            try addFIR(N60_STAGE_FIR, program, baseId: Self.programFIRStageId)
        }
        if let optimizer = optimizerFIR {
            let lengths = Set(optimizer.taps.values.map(\.count))
            // A program FIR or denoiser composes with the optimizer FIR: both are linear per lane and each stage set
            // carries its own delta alignment, so every lane's latency is the sum.
            guard !optimizer.taps.isEmpty,
                  lengths.count == 1, let length = lengths.first, length >= 1,
                  length <= UnifiedGraphFIRScheme.maxTaps(firScheme),
                  optimizer.declaredLatencyFrames == UInt32((length - 1) / 2),
                  optimizer.declaredLatencyFrames <= N60_GRAPH_MAX_DELAY_FRAMES,
                  optimizer.taps.keys.allSatisfy({ $0 >= 0 && $0 < programLanes }) else {
                throw UnifiedGraphError.unsupportedConfiguration("optimizer FIR")
            }
            var corrected: UInt64 = 0
            for (lane, taps) in optimizer.taps.sorted(by: { $0.key < $1.key }) {
                corrected |= UInt64(1) << UInt64(lane)
                add(N60_STAGE_FIR, UnifiedGraphOptimizerFIR.stageBase + UInt32(lane), lane: UInt32(lane),
                    capacity: optimizer.declaredLatencyFrames, params: taps)
            }
            let rest = programMask & ~corrected
            if rest != 0 {
                var delta = [Float](repeating: 0, count: Int(optimizer.declaredLatencyFrames))
                delta.append(1)
                add(N60_STAGE_FIR, UnifiedGraphOptimizerFIR.deltaStageId, mask: rest,
                    capacity: optimizer.declaredLatencyFrames, params: delta)
            }
        }
        // With ambient on, the compressor takes its ordinary slot even after a room or speaker convolver, because the
        // core ranks CORE_DYNAMICS after AMBIENT (see the decision above).
        let compressorBeforeAmbient = !hasPostConvolver || canonical || stereo.ambient != nil
        if let taps = analyserTaps {
            guard programLanes == 2 else { throw UnifiedGraphError.unsupportedConfiguration("analyzer taps need two lanes") }
            add(N60_STAGE_ANALYSER_TAP_EQ, Self.analyserTapEQStageId, mask: programMask,
                capacity: UnifiedGraphAnalyserTaps.capacityFrames, params: [taps.eqDemand ? 1 : 0])
        }
        // E6 S12b: the kernel runs stereo mode, widener, de-harsh and de-esser after the room and speaker convolvers; the
        // core ranks them before the compressor, so the frozen kernel-parity order cannot place them.
        if !canonical, hasPostConvolver, stereo.image != nil || stereo.deess != nil || stereo.loudness != nil || stereo.multiband != nil {
            throw UnifiedGraphError.unsupportedConfiguration("image, loudness, multiband or de-ess with a post convolver in kernel-parity order")
        }
        if let params = stereo.image {
            guard params.count == 8 else { throw UnifiedGraphError.invalidConfiguration("image") }
            guard programLanes == 2 else { throw UnifiedGraphError.unsupportedConfiguration("image needs two lanes") }
            stages.append(UnifiedGraphStageSpec(
                kind: N60_STAGE_IMAGE.rawValue, stageId: Self.imageStageId, laneA: 0, laneB: 1, params: params))
        }
        if let params = stereo.loudness {
            guard params.count == 32 || params.count == 34 else { throw UnifiedGraphError.invalidConfiguration("loudness") }
            guard programLanes == 2 else { throw UnifiedGraphError.unsupportedConfiguration("loudness needs two lanes") }
            stages.append(UnifiedGraphStageSpec(
                kind: N60_STAGE_LOUDNESS.rawValue, stageId: Self.loudnessStageId, laneA: 0, laneB: 1, params: params))
        }
        if let params = stereo.deess {
            guard params.count == 12 else { throw UnifiedGraphError.invalidConfiguration("de-ess") }
            guard programLanes == 2 else { throw UnifiedGraphError.unsupportedConfiguration("de-ess needs two lanes") }
            stages.append(UnifiedGraphStageSpec(
                kind: N60_STAGE_DEESS.rawValue, stageId: Self.deessStageId, laneA: 0, laneB: 1, params: params))
        }
        if let params = stereo.multiband {
            guard params.count == 29 || params.count == 43 || params.count == 44 || params.count == Self.multibandBandsParamCount else { throw UnifiedGraphError.invalidConfiguration("multiband") }
            guard programLanes == 2 else { throw UnifiedGraphError.unsupportedConfiguration("multiband needs two lanes") }
            stages.append(UnifiedGraphStageSpec(
                kind: N60_STAGE_MULTIBAND.rawValue, stageId: Self.multibandStageId, laneA: 0, laneB: 1, params: params))
        }
        if let params = stereo.compressor, compressorBeforeAmbient {
            add(N60_STAGE_COMPRESSOR, Self.compressorStageId, mask: programMask, params: params)
        }
        if let params = stereo.expander {
            add(N60_STAGE_EXPANDER, Self.expanderStageId, mask: programMask, params: params)
        }
        if let params = stereo.restore {
            guard let kind = UnifiedGraphRestoreEngine.kind(paramCount: params.count) else { throw UnifiedGraphError.invalidConfiguration("restore") }
            add(kind, Self.restoreStageId, mask: programMask, params: params)
        }
        // Kernel-parity order only: the compressor then runs after the room and speaker convolvers (CORE_DYNAMICS),
        // past this point, so a tap here would not hold it. No tap is added; readers see it unavailable.
        if let taps = analyserTaps, compressorBeforeAmbient || stereo.compressor == nil {
            add(N60_STAGE_ANALYSER_TAP_DYN, Self.analyserTapDynStageId, mask: programMask,
                capacity: UnifiedGraphAnalyserTaps.capacityFrames, params: [taps.dynDemand ? 1 : 0])
        }
        add(N60_STAGE_METER_OUT, N60_LSTAGE_METER_OUT, lane: all)

        if bassManagement != nil {
            for (index, lane) in lanes.enumerated() {
                if let frames = try Self.delayFrames(lane.preBassDelayMilliseconds, sampleRate: sampleRate) {
                    add(N60_STAGE_LANE_DELAY, Self.preBassDelayStageBase + UInt32(index), lane: UInt32(index),
                        capacity: frames, params: [Float(frames)])
                }
            }
        } else if lanes.contains(where: { $0.preBassDelayMilliseconds != 0 }) {
            throw UnifiedGraphError.invalidConfiguration("lane delay ahead of bass management without bass management")
        }
        if let params = stereo.crossover {
            stages.append(UnifiedGraphStageSpec(
                kind: N60_STAGE_STEREO_CROSSOVER.rawValue, stageId: Self.crossoverStageId, laneA: 0, laneB: 1,
                params: params))
        }
        if let bass = bassManagement {
            let lfe = bass.lfeLane
            var mainMask: UInt64 = 0
            for index in 0..<programLanes where index != lfe { mainMask |= UInt64(1) << UInt64(index) }
            add(N60_STAGE_BASS_MGMT, Self.bassStageId, mask: mainMask,
                params: try Self.bassParameters(bass, firstSubLane: programLanes))
            // E38 S10 (G44): the phase trailer, and the crossover [0] with it, are topology (graph.h, ABI 61).
            stages[stages.count - 1].topologyTailCount = bass.phase?.trailer.count ?? 0
        }
        if probeFeedParams != nil, mimo == nil { throw UnifiedGraphError.invalidConfiguration("probe feed without a MIMO stage") }
        let mimoSpecs = { (mimo: UnifiedGraphMIMOStage) throws -> [UnifiedGraphStageSpec] in
            var specs = try mimo.stageSpecs(
                sampleRate: self.sampleRate, graphLaneCount: programLanes + self.subwooferCount + (self.routing?.outputLaneCount ?? 0),
                routing: self.routing, hasAncActuators: self.ancActuators != nil, hasHardLimit: self.outputProtection != nil)
            if let sweep = self.probeFeedParams {
                guard sweep.count == 13 else { throw UnifiedGraphError.invalidConfiguration("probe feed") }
                specs.insert(mimo.probeFeedSpec(sweepParams: sweep), at: 0)
            }
            return specs
        }
        // The alignment delays of the lanes outside the mask (rank 24) cannot sit beside the stage (rank 13.5): the output gains
        // (rank 21) come between. They are emitted after the pause gate instead (a delay and a gain on one lane commute).
        var alignDelays: [UnifiedGraphStageSpec] = []
        if let mimo, mimo.routed == nil {
            let specs = try mimoSpecs(mimo)
            stages += specs.filter { $0.kind != N60_STAGE_DELAY.rawValue }
            alignDelays = specs.filter { $0.kind == N60_STAGE_DELAY.rawValue }
        }
        if let room = stereo.roomFIR {
            try addFIR(N60_STAGE_ROOM_FIR, room, baseId: Self.roomFIRStageId)
        }
        if let speaker = stereo.speakerIR {
            try addFIR(N60_STAGE_SPEAKER_IR, speaker, baseId: Self.speakerIRStageId)
        }
        if let params = stereo.ambient {
            add(N60_STAGE_AMBIENT, Self.ambientStageId, mask: programMask, params: params)
        }
        if let params = stereo.compressor, !compressorBeforeAmbient {
            // The kernel runs its core dynamics after the room and speaker convolvers.
            add(N60_STAGE_CORE_DYNAMICS, Self.compressorStageId, mask: programMask, params: params)
        }
        if let amount = stereo.crossfeedAmount {
            stages.append(UnifiedGraphStageSpec(
                kind: N60_STAGE_CROSSFEED.rawValue, stageId: Self.crossfeedStageId, laneA: 0, laneB: 1,
                params: [amount]))
        }
        if let params = stereo.crosstalk {
            stages.append(UnifiedGraphStageSpec(
                kind: N60_STAGE_CROSSTALK.rawValue, stageId: Self.crosstalkStageId, laneA: 0, laneB: 1,
                params: params))
        }
        // E26 S7b2: with a host-fed ANC the user's volume lives here (programme and sub lanes), ahead of ANC_INJECT.
        let userGain = ancActuators?.hostFed == true ? (ancActuators?.userOutputGain ?? 1) : 1
        for (index, lane) in lanes.enumerated() {
            let gain = lane.outputGain * userGain * (outputProtection?.trimGain(lane: index) ?? 1)
            add(N60_STAGE_OUTPUT_GAIN, N60_LSTAGE_OUTPUT_GAIN + UInt32(index), lane: UInt32(index),
                params: [lane.polarityInverted ? -gain : gain])
        }
        // E9 S7: with output protection on, sub lanes always carry an output gain stage so the headroom assistant's trim is a
        // live parameter edit.
        if ancActuators?.hostFed == true || outputProtection != nil {
            for sub in 0..<subwooferCount {
                let index = lanes.count + sub
                add(N60_STAGE_OUTPUT_GAIN, N60_LSTAGE_OUTPUT_GAIN + UInt32(index), lane: UInt32(index),
                    params: [userGain * (outputProtection?.trimGain(lane: index) ?? 1)])
            }
        }
        if let params = stereo.pauseGate {
            add(N60_STAGE_PAUSE_GATE, Self.pauseGateStageId, mask: programMask, params: params)
        }
        stages += alignDelays
        let routed = try routeStages(programLanes: programLanes)
        stages += routed.route
        if let mimo, mimo.routed != nil { stages += try mimoSpecs(mimo) }
        stages += routed.rest
        for (index, lane) in lanes.enumerated() {
            if lane.calibrationDelayFrames > 0 {
                // E25 S2: the speaker feed delay (up to 50 ms, 19,200 frames at 384 kHz) exceeds the fractional stage's
                // 8,190-frame range, so whole frames go to a DELAY stage and the last 16 plus the fraction to FRAC_DELAY.
                let base = lane.fractionalDelayFrames
                    ?? (lane.delayMilliseconds * 0.001 * sampleRate).rounded() + Double(lane.delayFrames)
                let total = base + lane.calibrationDelayFrames
                guard total.isFinite, total >= 0, total <= Double(N60_GRAPH_MAX_DELAY_FRAMES) else {
                    throw UnifiedGraphError.invalidConfiguration("calibration delay")
                }
                let whole = total.rounded(.down)
                let split = max(0, whole - 16)
                if split >= 1 {
                    add(N60_STAGE_DELAY, Self.calibrationDelayStageBase + UInt32(index), lane: UInt32(index),
                        capacity: UInt32(split), params: [Float(split)])
                }
                add(N60_STAGE_FRAC_DELAY, Self.delayStageBase + UInt32(index), lane: UInt32(index),
                    params: [Float(whole - split), Float(total - whole)])
            } else if let total = lane.fractionalDelayFrames {
                // E7 S1: a fractional delay longer than the FRAC_DELAY ring puts its whole frames in a DELAY stage
                // (the calibration branch above is the other user of this id, so the two never both exist).
                guard let split = RateCapacity.splitFractionalDelay(totalFrames: total) else {
                    throw UnifiedGraphError.invalidConfiguration("fractional delay")
                }
                if split.wholeFrames >= 1 {
                    add(N60_STAGE_DELAY, Self.calibrationDelayStageBase + UInt32(index), lane: UInt32(index),
                        capacity: split.wholeFrames, params: [Float(split.wholeFrames)])
                }
                add(N60_STAGE_FRAC_DELAY, Self.delayStageBase + UInt32(index), lane: UInt32(index),
                    params: [Float(split.stageWhole), Float(split.fraction)])
            } else if let frames = try Self.delayFrames(lane.delayMilliseconds, extraFrames: lane.delayFrames,
                                                 sampleRate: sampleRate) {
                add(N60_STAGE_DELAY, Self.delayStageBase + UInt32(index), lane: UInt32(index),
                    capacity: frames, params: [Float(frames)])
            }
        }
        for (index, sub) in (bassManagement?.subwoofers ?? []).enumerated() {
            let laneIndex = programLanes + index
            if let frames = try Self.delayFrames(sub.delayMilliseconds, sampleRate: sampleRate) {
                add(N60_STAGE_DELAY, Self.delayStageBase + UInt32(laneIndex), lane: UInt32(laneIndex),
                    capacity: frames, params: [Float(frames)])
            }
        }
        if let protection, routing == nil {
            var mask: UInt64 = 0
            for index in 0..<programLanes { mask |= UInt64(1) << UInt64(index) }
            if let policy = outputProtection {
                // E9 S5: sub lanes get their own stage with the program settings (so every lane has the same look-ahead
                // and oversampling latency); independent mode gives every program lane one too.
                let base = Self.protectionParameters(protection)
                if policy.independent {
                    for lane in 0..<programLanes {
                        add(N60_STAGE_PROTECTION, UnifiedGraphOutputProtection.userLaneStageBase + UInt32(lane),
                            mask: UInt64(1) << UInt64(lane), params: policy.laneParameters(base, lane: lane))
                    }
                } else {
                    add(N60_STAGE_PROTECTION, N60_LSTAGE_PROTECTION, mask: mask,
                        params: UnifiedGraphOutputProtection.clampedUserParameters(base))
                }
                for lane in programLanes..<(programLanes + subwooferCount) {
                    add(N60_STAGE_PROTECTION, UnifiedGraphOutputProtection.userLaneStageBase + UInt32(lane),
                        mask: UInt64(1) << UInt64(lane), params: policy.laneParameters(base, lane: lane))
                }
            } else {
                let params = Self.protectionParameters(protection)
                add(N60_STAGE_PROTECTION, N60_LSTAGE_PROTECTION, mask: mask, params: params)
            }
        }
        if mutedLanes != 0 {
            // The MUTE rank is after ANC_INJECT, so a muted lane would also silence anti-noise on it.
            guard ancActuators == nil else { throw UnifiedGraphError.unsupportedConfiguration("monitor mute with ANC actuators") }
            // E8 S11: the stereo crossover's mains-only and sub-only audition mutes the other side (ramped by the core).
            add(N60_STAGE_MUTE, Self.monitorMuteStageId, mask: mutedLanes, params: [1])
        }
        add(N60_STAGE_FINAL_SANITISE, N60_LSTAGE_FINAL_SANITISE, lane: all)
        add(N60_STAGE_FINAL_METER, N60_LSTAGE_FINAL_METER, lane: all)
        var spec = UnifiedGraphSpec(
            sampleRate: sampleRate, maxBlockFrames: maxBlockFrames,
            inputChannels: UInt32(channelCount), outputChannels: UInt32(channelCount),
            stages: stages,
            denoiserPark: stereo.denoiser == nil ? denoiserPark : nil,
            firScheme: firScheme
        )
        if var dsp = programDSP, let policy = outputProtection {
            dsp.outputProtection = policy
            dsp.protectedSubLanes = routing == nil ? subwooferCount : 0
            try dsp.apply(to: &spec)
        } else {
            try programDSP?.apply(to: &spec)
        }
        try ancActuators?.apply(to: &spec, existingLanes: ancLaneBase)
        if let policy = outputProtection, programDSP?.virtualSpeakers != true {
            policy.addHardLimits(to: &spec, lanes: channelCount)
        }
        if routing != nil { spec.delaySourceLanesBeforeRoute() }  // E38 S54 (G233)
        if spec.stages.count > UnifiedGraphProgramDSP.maxStages { throw UnifiedGraphFallbackReason.stageBudget }
        return spec
    }

    static let preGainStageBase: UInt32 = 400
    static let delayStageBase: UInt32 = 500
    static let calibrationDelayStageBase: UInt32 = 520
    /// E6 S12g2: LANE_DELAY stages ahead of BASS_MGMT (+ lane).
    static let preBassDelayStageBase: UInt32 = 540
    static let bassStageId: UInt32 = 90
    /// E6 S12e: PEQ stages after the first on a lane carrying more than 16 slots (+ lane * 64 + chunk).
    static let wideEQStageId: UInt32 = 2000
    static let maxPEQSlotsPerLane = 512
    static let compressorStageId: UInt32 = 600
    static let expanderStageId: UInt32 = 601
    static let ambientStageId: UInt32 = 602
    static let crossfeedStageId: UInt32 = 604
    static let crosstalkStageId: UInt32 = 605
    static let pauseGateStageId: UInt32 = 606
    static let denoiserStageId: UInt32 = 607
    static let dynamicEQStageId: UInt32 = 608
    static let crossoverStageId: UInt32 = 616
    static let generatorStageId: UInt32 = 618
    static let cleanupStageId: UInt32 = 622
    static let imageStageId: UInt32 = 623
    static let deessStageId: UInt32 = 624
    static let loudnessStageId: UInt32 = 625
    static let multibandStageId: UInt32 = 626
    /// E38 S14: the Transients & Contrast stage.
    static let restoreStageId: UInt32 = 642
    /// E33 S5b: the multiband block with 2 to 5 bands (graph ABI 42).
    static let multibandBandsParamCount = 73
    static let monitorMuteStageId: UInt32 = 629
    static let analyserTapEQStageId: UInt32 = 620
    static let analyserTapDynStageId: UInt32 = 621
    /// FIR stages take two consecutive ids (left, right) when the channels differ.
    static let programFIRStageId: UInt32 = 610
    static let roomFIRStageId: UInt32 = 612
    static let speakerIRStageId: UInt32 = 614

    /// PROTECTION stage parameters: 7 for limiter and true-peak guard, 18 with the soft clipper's and the gain rider's (the user's
    /// protection always carries them, E38 S47); one more (the sound-fixes word) with `e32.dynamics-sound`.
    static func protectionParameters(_ protection: UnifiedGraphProtection, soundFixes: Bool = DynamicsSoundFixes.isEnabled) -> [Float] {
        var params: [Float] = [
            protection.limiterEnabled ? 1 : 0, Float(protection.ceilingDB), Float(protection.attackMilliseconds),
            Float(protection.releaseMilliseconds), Float(protection.lookAheadMilliseconds),
            protection.truePeakGuard ? 1 : 0, Float(protection.oversampling),
        ]
        if protection.clipper != nil || protection.rider != nil {
            let c = protection.clipper ?? UnifiedGraphSoftClipper(
                enabled: false, driveDB: 0, thresholdDB: 0, knee: 0, curve: 0, autoCompensate: false, asymmetryDB: 0)
            let r = protection.rider ?? UnifiedGraphGainRider(enabled: false, targetDB: 2, maxDB: 6, speed: 1)
            params += [
                c.enabled ? 1 : 0, Float(c.driveDB), Float(c.thresholdDB), Float(c.knee), Float(c.curve),
                c.autoCompensate ? 1 : 0, Float(c.asymmetryDB),
                r.enabled ? 1 : 0, Float(r.targetDB), Float(r.maxDB), Float(r.speed),
            ]
        }
        // E32 S5 (graph ABI v43): the sound-fixes word, the last value, only with `e32.dynamics-sound` on.
        // E33 S14 (graph ABI v46): the same word carries auto release (bit 2), so it is published whenever either is on.
        if soundFixes || protection.autoRelease {
            params.append((soundFixes ? DynamicsSoundFixes.protectionWord : 0) + (protection.autoRelease ? LimiterAutoRelease.wordBit : 0))
        }
        return params
    }

    static func delayFrames(
        _ milliseconds: Double, extraFrames: UInt32 = 0, sampleRate: Double
    ) throws -> UInt32? {
        guard milliseconds.isFinite, milliseconds >= 0 else {
            throw UnifiedGraphError.invalidConfiguration("delay")
        }
        let frames = (milliseconds * 0.001 * sampleRate).rounded() + Double(extraFrames)
        guard frames <= Double(N60_GRAPH_MAX_DELAY_FRAMES) else {
            throw UnifiedGraphError.invalidConfiguration("delay")
        }
        return frames >= 1 ? UInt32(frames) : nil
    }

    /// A lane's sections as PEQ stage parameter lists of at most 16 slots each. A type 9 section's two slots stay together.
    static func peqChunks(_ sections: [UnifiedGraphPEQSection]) throws -> [[Float]] {
        guard sections.reduce(0, { $0 + $1.slotCount }) <= maxPEQSlotsPerLane else {
            throw UnifiedGraphError.unsupportedConfiguration("more than \(maxPEQSlotsPerLane) EQ slots on a lane")
        }
        var chunks: [[Float]] = []
        var current: [Float] = []
        for section in sections {
            let slots = try peqSlots(section)
            if current.count + slots.count > Int(N60_PEQ_MAX_SECTIONS) * 4 {
                chunks.append(current)
                current = []
            }
            current += slots
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }

    /// E33 G119: the core's first-order section types (graph.h N60_PEQ_SECTION_FIRST_ORDER_BASE): 11 to 14.
    static func isFirstOrderPEQType(_ type: Int) -> Bool { (11...14).contains(type) }

    /// E33 S26: the matched EQ section types (graph.h N60_PEQ_SECTION_MATCHED_BASE): 16 to 20, 23 and 24.
    static func isMatchedPEQType(_ type: Int) -> Bool { (16...20).contains(type) || type == 23 || type == 24 }

    private static func peqSlots(_ section: UnifiedGraphPEQSection) throws -> [Float] {
        if section.type == 9, let v = section.linkwitzDeviation {
            guard v.count == 5, v.allSatisfy(\.isFinite) else {
                throw UnifiedGraphError.unsupportedConfiguration("Linkwitz transform coefficients")
            }
            // Deviation form: the type 10 fourth slot is 1 (graph.h, ABI v26 note).
            return [9, Float(v[0]), Float(v[1]), Float(v[2]), 10, Float(v[3]), Float(v[4]), 1]
        }
        if section.type == 9 {
            guard let c = section.coefficients, c.count == 5, c.allSatisfy(\.isFinite) else {
                throw UnifiedGraphError.unsupportedConfiguration("Linkwitz transform coefficients")
            }
            return [9, c[0], c[1], c[2], 10, c[3], c[4], 0]
        }
        guard (0...8).contains(section.type) || Self.isFirstOrderPEQType(section.type) || Self.isMatchedPEQType(section.type), (-24.0...24.0).contains(section.gainDB) else {
            throw UnifiedGraphError.unsupportedConfiguration("EQ section type or gain")
        }
        return [Float(section.type), Float(section.frequencyHz), Float(section.gainDB), Float(section.q)]
    }

    /// One stage's parameters (at most 16 slots, types 0 to 7), as the sub EQ, routing and program-curve stages use them.
    static func peqParameters(_ sections: [UnifiedGraphPEQSection]) throws -> [Float] {
        guard sections.count <= Int(N60_PEQ_MAX_SECTIONS), sections.allSatisfy({ (0...7).contains($0.type) }) else {
            throw UnifiedGraphError.unsupportedConfiguration("more than 16 EQ sections")
        }
        return try sections.flatMap(peqSlots)
    }

    /// E33 S20: one PEQ stage's parameters for the sections compiled from EQ bands (program curves and group lists), which
    /// add the constant-Q peaking (8), first-order (E33 G119) and matched types. At most 16 sections.
    static func groupPEQParameters(_ sections: [UnifiedGraphPEQSection]) throws -> [Float] {
        guard sections.count <= Int(N60_PEQ_MAX_SECTIONS), sections.allSatisfy({
                  (0...8).contains($0.type) || Self.isFirstOrderPEQType($0.type) || Self.isMatchedPEQType($0.type) }) else {
            throw UnifiedGraphError.unsupportedConfiguration("more than 16 EQ sections")
        }
        return try sections.flatMap(peqSlots)
    }

    private static func bassParameters(
        _ bass: UnifiedGraphBassManagement,
        firstSubLane: Int
    ) throws -> [Float] {
        let subs = bass.subwoofers
        guard (1...maxSubwoofers).contains(subs.count) else {
            throw UnifiedGraphError.invalidConfiguration("subwoofer count")
        }
        for sub in subs {
            guard sub.eq.count <= 8, (-60.0...24.0).contains(sub.gainDB) else {
                throw UnifiedGraphError.unsupportedConfiguration("sub gain or EQ section count")
            }
        }
        var p: [Float] = [
            Float(bass.crossoverHz), Float(bass.redirectDB), Float(firstSubLane),
            Float(bass.lfeLane ?? -1), Float(bass.lfeLowPassHz), Float(bass.lfeGainDB),
            Float(subs[0].gainDB), subs[0].polarityInverted ? 1 : 0, Float(subs[0].eq.count),
        ]
        p += try peqParameters(subs[0].eq)
        if subs.count > 1 {
            // Default mode (w < 8): each sub is scaled by 1/N, matching the shipping redirect route.
            p.append(Float(subs.count - 1))
            for index in 1..<subs.count {
                p += [Float(firstSubLane + index), Float(subs[index].gainDB),
                      subs[index].polarityInverted ? 1 : 0, Float(subs[index].eq.count)]
                p += try peqParameters(subs[index].eq)
            }
        } else if bass.steepSplit || bass.filterSpec != nil || bass.phase != nil {
            p.append(0) // the filter-spec trailer needs the extension word (plain one-sub list)
        }
        let family = Float(N60_GRAPH_FILTER_LINKWITZ_RILEY)
        if let spec = bass.filterSpec, spec.count == 4 {
            p += spec
        } else if bass.steepSplit {
            p += [family, 8, family, 8]
        } else if bass.phase != nil {
            p += [family, 4, family, 4] // the phase trailer needs the filter-spec trailer; this is the default split
        }
        // E38 S9: the phase trailer after the filter spec (G25: the resolver only sets it within the latency budget).
        if let phase = bass.phase {
            guard phase.mode != .minimum, (0...Int(N60_BASS_PHASE_MAX_LATENCY_FRAMES)).contains(phase.latencyFrames),
                  (1...Int(N60_FIR_MAX_TAPS_LONG)).contains(phase.mainTaps.count),
                  (1...Int(N60_FIR_MAX_TAPS_LONG)).contains(phase.bassTaps.count) else {
                throw UnifiedGraphError.unsupportedConfiguration("crossover phase taps")
            }
            p += phase.trailer
        }
        return p
    }
}
