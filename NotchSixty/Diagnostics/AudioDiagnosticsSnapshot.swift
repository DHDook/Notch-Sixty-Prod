import Foundation

struct StereoMeterReading: Equatable, Sendable {
    let peakLeft: Float
    let peakRight: Float
    let rmsLeft: Float
    let rmsRight: Float
    let overRangeSamples: UInt64
    /// E28 S6b: per-side over-range counts so the L and R clip latches set independently. A source that counts one
    /// total per stage (the frozen kernel) reports that total for both sides.
    let overRangeLeft: UInt64
    let overRangeRight: UInt64

    init(_ reading: N60StereoMeterReading) {
        peakLeft = reading.peakLeft
        peakRight = reading.peakRight
        rmsLeft = reading.rmsLeft
        rmsRight = reading.rmsRight
        overRangeSamples = reading.overRangeSamples
        overRangeLeft = reading.overRangePaired ? reading.overRangeLeft : reading.overRangeSamples
        overRangeRight = reading.overRangePaired ? reading.overRangeRight : reading.overRangeSamples
    }
}

struct RenderKernelDiagnostics: Equatable, Sendable {
    let renderedFrames: UInt64
    let sanitizedNonFiniteSamples: UInt64
    let flushedDenormalSamples: UInt64
    let snapshotReadMisses: UInt64
    let convolutionProgramMisses: UInt64
    let roomCorrectionProgramMisses: UInt64
    let speakerIRProgramMisses: UInt64
    let publishedGeneration: UInt64
    let latencyFrames: UInt32
    let sampleRate: Double
    let channelCount: UInt32
    let meteringEnabled: Bool
    let bypassed: Bool
    let interChannelDelayMs: Double
    let interChannelAlignmentLatencyFrames: UInt32
    let inputGainLinear: Float
    let headroomGainLinear: Float
    let outputGainLinear: Float
    let balanceGainLeftLinear: Float
    let balanceGainRightLinear: Float
    let eqBypassed: Bool
    let mixedPhaseEnabled: Bool
    let mixedPhaseCorrectionSectionCount: UInt32
    let eqBandCount: UInt32
    let eqLeftBandCount: UInt32
    let eqRightBandCount: UInt32
    let crossoverEnabled: Bool
    let crossoverFrequencyHz: Double
    let crossoverTopology: N60CrossoverTopology
    let crossoverMonitorMode: N60CrossoverMonitorMode
    let crossoverSubGainLinear: Float
    let crossoverSubPolarityInverted: Bool
    let crossoverSectionCount: UInt32
    let mainsDetectedFrequencyHz: Float
    let mainsDetectionConfidence: Float
    let spectralDenoiserEnabled: Bool
    let spectralDenoiserTuning: N60DenoiserTuning
    let spectralDenoiserQuality: N60DenoiserQuality
    let denoiserFFTSize: UInt32
    let denoiserHopSize: UInt32
    let denoiserLatencyFrames: UInt32
    let denoiserProfileReady: Bool
    let denoiserCapturedProfile: Bool
    let denoiserCaptureActive: Bool
    let denoiserCaptureProgress: Float
    let denoiserEstimatedNoiseDBFS: Float
    let denoiserMeanSuppressionDB: Float
    let denoiserMaxSuppressionDB: Float
    let denoiserSpectralFramesProcessed: UInt64
    let deEsserEnabled: Bool
    let deEsserDynamicEQMode: Bool
    let deEsserFrequencyHz: Double
    let multibandCompressorEnabled: Bool
    let multibandLowMidFrequencyHz: Double
    let multibandMidHighFrequencyHz: Double
    let multibandTopology: N60CrossoverTopology
    let deEsserGainReductionDB: Float
    let multibandLowGainReductionDB: Float
    let multibandMidGainReductionDB: Float
    let multibandHighGainReductionDB: Float
    let multibandBand4GainReductionDB: Float
    let multibandBand5GainReductionDB: Float
    let multibandBandCount: UInt32
    let limiterEffectiveReleaseMs: Float
    let loudnessShortTermLUFS: Float
    let loudnessMatchGainDB: Float
    let loudnessContourScale: Float
    let dialogueProgramLevelDBFS: Float
    let dialogueBandLevelDBFS: Float
    let dialogueGapDB: Float
    let dialogueVoiceConfidence: Float
    let dialogueBoostDB: Float
    let compressorEnabled: Bool
    let expanderEnabled: Bool
    let pauseGateEnabled: Bool
    let compressorGainReductionDB: Float
    let expanderAttenuationDB: Float
    let pauseGateGain: Float
    let pauseGateOpen: Bool
    let softClipperEnabled: Bool
    let limiterEnabled: Bool
    let oversamplingFactor: N60OversamplingFactor
    let effectiveOversamplingFactor: N60OversamplingFactor
    let inputTruePeakLinear: Float
    let outputTruePeakLinear: Float
    let limiterGainReductionDB: Float
    let gainRiderAttenuationDB: Float
    let sustainedLimiterGainReductionDB: Float
    let truePeakGuardActive: Bool
    let limiterSafetyClampSamples: UInt64
    let convolutionEnabled: Bool
    let convolutionProgramSlot: UInt32
    let convolutionProgramGeneration: UInt64
    let convolutionTapCount: UInt32
    let convolutionPartitionCount: UInt32
    let convolutionEngineLatencyFrames: UInt32
    let convolutionDeclaredLatencyFrames: UInt32
    let roomCorrectionEnabled: Bool
    let roomCorrectionProgramSlot: UInt32
    let roomCorrectionProgramGeneration: UInt64
    let roomCorrectionTapCount: UInt32
    let roomCorrectionPartitionCount: UInt32
    let roomCorrectionEngineLatencyFrames: UInt32
    let roomCorrectionDeclaredLatencyFrames: UInt32
    let speakerIREnabled: Bool
    let speakerIRProgramSlot: UInt32
    let speakerIRProgramGeneration: UInt64
    let speakerIRTapCount: UInt32
    let speakerIRPartitionCount: UInt32
    let speakerIREngineLatencyFrames: UInt32
    let speakerIRDeclaredLatencyFrames: UInt32
    let inputMeter: StereoMeterReading
    let postEQMeter: StereoMeterReading
    let outputMeter: StereoMeterReading

    init(_ diagnostics: N60StereoBridgeDiagnostics) {
        renderedFrames = diagnostics.renderedFrames
        sanitizedNonFiniteSamples = diagnostics.sanitizedNonFiniteSamples
        flushedDenormalSamples = diagnostics.flushedDenormalSamples
        snapshotReadMisses = diagnostics.snapshotReadMisses
        convolutionProgramMisses = diagnostics.convolutionProgramMisses
        roomCorrectionProgramMisses = diagnostics.roomCorrectionProgramMisses
        speakerIRProgramMisses = diagnostics.speakerIRProgramMisses
        publishedGeneration = diagnostics.publishedGeneration
        latencyFrames = diagnostics.latencyFrames
        sampleRate = diagnostics.sampleRate
        channelCount = diagnostics.channelCount
        meteringEnabled = diagnostics.meteringEnabled
        bypassed = diagnostics.bypassed
        interChannelDelayMs = diagnostics.interChannelDelayMs
        interChannelAlignmentLatencyFrames = diagnostics.interChannelAlignmentLatencyFrames
        inputGainLinear = diagnostics.inputGainLinear
        headroomGainLinear = diagnostics.headroomGainLinear
        outputGainLinear = diagnostics.outputGainLinear
        balanceGainLeftLinear = diagnostics.balanceGainLeftLinear
        balanceGainRightLinear = diagnostics.balanceGainRightLinear
        eqBypassed = diagnostics.eqBypassed
        mixedPhaseEnabled = diagnostics.mixedPhaseEnabled
        mixedPhaseCorrectionSectionCount = diagnostics.mixedPhaseCorrectionSectionCount
        eqBandCount = diagnostics.eqBandCount
        eqLeftBandCount = diagnostics.eqLeftBandCount
        eqRightBandCount = diagnostics.eqRightBandCount
        crossoverEnabled = diagnostics.crossoverEnabled
        crossoverFrequencyHz = diagnostics.crossoverFrequencyHz
        crossoverTopology = diagnostics.crossoverTopology
        crossoverMonitorMode = diagnostics.crossoverMonitorMode
        crossoverSubGainLinear = diagnostics.crossoverSubGainLinear
        crossoverSubPolarityInverted = diagnostics.crossoverSubPolarityInverted
        crossoverSectionCount = diagnostics.crossoverSectionCount
        mainsDetectedFrequencyHz = diagnostics.mainsDetectedFrequencyHz
        mainsDetectionConfidence = diagnostics.mainsDetectionConfidence
        spectralDenoiserEnabled = diagnostics.spectralDenoiserEnabled
        spectralDenoiserTuning = diagnostics.spectralDenoiserTuning
        spectralDenoiserQuality = diagnostics.spectralDenoiserQuality
        denoiserFFTSize = diagnostics.denoiserFFTSize
        denoiserHopSize = diagnostics.denoiserHopSize
        denoiserLatencyFrames = diagnostics.denoiserLatencyFrames
        denoiserProfileReady = diagnostics.denoiserProfileReady
        denoiserCapturedProfile = diagnostics.denoiserCapturedProfile
        denoiserCaptureActive = diagnostics.denoiserCaptureActive
        denoiserCaptureProgress = diagnostics.denoiserCaptureProgress
        denoiserEstimatedNoiseDBFS = diagnostics.denoiserEstimatedNoiseDBFS
        denoiserMeanSuppressionDB = diagnostics.denoiserMeanSuppressionDB
        denoiserMaxSuppressionDB = diagnostics.denoiserMaxSuppressionDB
        denoiserSpectralFramesProcessed = diagnostics.denoiserSpectralFramesProcessed
        deEsserEnabled = diagnostics.deEsserEnabled
        deEsserDynamicEQMode = diagnostics.deEsserDynamicEQMode
        deEsserFrequencyHz = diagnostics.deEsserFrequencyHz
        multibandCompressorEnabled = diagnostics.multibandCompressorEnabled
        multibandLowMidFrequencyHz = diagnostics.multibandLowMidFrequencyHz
        multibandMidHighFrequencyHz = diagnostics.multibandMidHighFrequencyHz
        multibandTopology = diagnostics.multibandTopology
        deEsserGainReductionDB = diagnostics.deEsserGainReductionDB
        multibandLowGainReductionDB = diagnostics.multibandLowGainReductionDB
        multibandMidGainReductionDB = diagnostics.multibandMidGainReductionDB
        multibandHighGainReductionDB = diagnostics.multibandHighGainReductionDB
        multibandBand4GainReductionDB = diagnostics.multibandBand4GainReductionDB
        multibandBand5GainReductionDB = diagnostics.multibandBand5GainReductionDB
        multibandBandCount = diagnostics.multibandBandCount
        limiterEffectiveReleaseMs = diagnostics.limiterEffectiveReleaseMs
        loudnessShortTermLUFS = diagnostics.loudnessShortTermLUFS
        loudnessMatchGainDB = diagnostics.loudnessMatchGainDB
        loudnessContourScale = diagnostics.loudnessContourScale
        dialogueProgramLevelDBFS = diagnostics.dialogueProgramLevelDBFS
        dialogueBandLevelDBFS = diagnostics.dialogueBandLevelDBFS
        dialogueGapDB = diagnostics.dialogueGapDB
        dialogueVoiceConfidence = diagnostics.dialogueVoiceConfidence
        dialogueBoostDB = diagnostics.dialogueBoostDB
        compressorEnabled = diagnostics.compressorEnabled
        expanderEnabled = diagnostics.expanderEnabled
        pauseGateEnabled = diagnostics.pauseGateEnabled
        compressorGainReductionDB = diagnostics.compressorGainReductionDB
        expanderAttenuationDB = diagnostics.expanderAttenuationDB
        pauseGateGain = diagnostics.pauseGateGain
        pauseGateOpen = diagnostics.pauseGateOpen
        softClipperEnabled = diagnostics.softClipperEnabled
        limiterEnabled = diagnostics.limiterEnabled
        oversamplingFactor = diagnostics.oversamplingFactor
        effectiveOversamplingFactor = diagnostics.effectiveOversamplingFactor
        inputTruePeakLinear = diagnostics.inputTruePeakLinear
        outputTruePeakLinear = diagnostics.outputTruePeakLinear
        limiterGainReductionDB = diagnostics.limiterGainReductionDB
        gainRiderAttenuationDB = diagnostics.gainRiderAttenuationDB
        sustainedLimiterGainReductionDB = diagnostics.sustainedLimiterGainReductionDB
        truePeakGuardActive = diagnostics.truePeakGuardActive
        limiterSafetyClampSamples = diagnostics.limiterSafetyClampSamples
        convolutionEnabled = diagnostics.convolutionEnabled
        convolutionProgramSlot = diagnostics.convolutionProgramSlot
        convolutionProgramGeneration = diagnostics.convolutionProgramGeneration
        convolutionTapCount = diagnostics.convolutionTapCount
        convolutionPartitionCount = diagnostics.convolutionPartitionCount
        convolutionEngineLatencyFrames = diagnostics.convolutionEngineLatencyFrames
        convolutionDeclaredLatencyFrames = diagnostics.convolutionDeclaredLatencyFrames
        roomCorrectionEnabled = diagnostics.roomCorrectionEnabled
        roomCorrectionProgramSlot = diagnostics.roomCorrectionProgramSlot
        roomCorrectionProgramGeneration = diagnostics.roomCorrectionProgramGeneration
        roomCorrectionTapCount = diagnostics.roomCorrectionTapCount
        roomCorrectionPartitionCount = diagnostics.roomCorrectionPartitionCount
        roomCorrectionEngineLatencyFrames = diagnostics.roomCorrectionEngineLatencyFrames
        roomCorrectionDeclaredLatencyFrames = diagnostics.roomCorrectionDeclaredLatencyFrames
        speakerIREnabled = diagnostics.speakerIREnabled
        speakerIRProgramSlot = diagnostics.speakerIRProgramSlot
        speakerIRProgramGeneration = diagnostics.speakerIRProgramGeneration
        speakerIRTapCount = diagnostics.speakerIRTapCount
        speakerIRPartitionCount = diagnostics.speakerIRPartitionCount
        speakerIREngineLatencyFrames = diagnostics.speakerIREngineLatencyFrames
        speakerIRDeclaredLatencyFrames = diagnostics.speakerIRDeclaredLatencyFrames
        inputMeter = StereoMeterReading(diagnostics.inputMeter)
        postEQMeter = StereoMeterReading(diagnostics.postEQMeter)
        outputMeter = StereoMeterReading(diagnostics.outputMeter)
    }
}

struct AudioDiagnosticsSnapshot: Equatable, Sendable {
    let lifecycleState: AudioLifecycleState
    let selectedOutputUID: String?
    let selectedOutputName: String?
    let selectedOutputPresent: Bool
    let selectedOutputNominalSampleRate: Double?
    /// E15 S6: how the selected output is connected; nil with no selection.
    var selectedOutputTransport: OutputTransportKind? = nil
    let discoveredOutputCount: Int
    let tapSampleRate: Double?
    let outputSampleRate: Double?
    let sessionTransportCounters: AudioTransportCounters
    let lifetimeTransportCounters: AudioTransportCounters
    let renderKernelDiagnostics: RenderKernelDiagnostics?
    let startupGateOpened: Bool?
    let startupGateTargetFrames: UInt32?
    let startupGateActivationFrames: UInt32?
    let sampleRateChangesHandled: UInt64
    let recoveryAttempts: UInt64
    let recoverySuccesses: UInt64
    let recoveryFailures: UInt64
    let lastErrorDescription: String?
    /// E6 S8b2b: set while libn60core renders the session (stereo or N-channel); nil while the
    /// kernel or the legacy N-channel render core does.
    var unifiedGraph: UnifiedGraphDiagnostics? = nil
    /// E38 S47 (G181): in a session without a stereo record, the dynamics values of its graph; every other field is 0.
    var graphDynamics: RenderKernelDiagnostics? = nil

    /// The live dynamics values of whichever session renders. Read nothing else from it: a multichannel or headphone session
    /// has no level meters or latency in it.
    var dynamicsReadout: RenderKernelDiagnostics? { renderKernelDiagnostics ?? graphDynamics }
}

/// E21 S12 part 2 (G35): the core host's deadline accounting (`n60_host_read_stats`). The backend times each block
/// and the core compares it with the buffer period; `worstLoad` is the largest elapsed / period seen.
struct HostDeadlineReading: Equatable, Sendable {
    var blocks: UInt64 = 0
    var faults: UInt64 = 0
    var deadlineBlocks: UInt64 = 0
    var deadlineOverruns: UInt64 = 0
    var worstLoad: Float = 0

    init() {}

    init(_ stats: n60_host_stats) {
        blocks = stats.blocks
        faults = stats.graphFaults
        deadlineBlocks = stats.deadlineBlocks
        deadlineOverruns = stats.deadlineOverruns
        worstLoad = stats.worstLoad
    }

    var summary: String {
        deadlineBlocks == 0 ? "no deadline data"
            : "\(deadlineOverruns) overruns in \(deadlineBlocks) blocks, worst load \(Int((worstLoad * 100).rounded())) %"
    }
}

/// Readbacks from a live unified graph: its stage-reported latency, rebuild state and
/// post-protection meter per lane (program lanes, then sub lanes).
struct UnifiedGraphDiagnostics: Equatable, Sendable {
    struct LaneMeter: Equatable, Sendable {
        let peakLinear: Float
        let rmsLinear: Float
    }

    let channelCount: Int
    let programChannelCount: Int
    let latencyFrames: UInt32
    /// `n60_rebuild_status.state`: 0 when the live graph is steady.
    let rebuildState: UInt32
    let finalMeters: [LaneMeter]
    /// E6 S8c: gain-reduction, true-peak and guard readings since the previous snapshot; nil when
    /// the graph has no compressor or protection stage (or no graph renders).
    let dynamics: UnifiedGraphDynamicsReading?
    /// E6 S8c: samples beyond full scale at the graph's final output, all lanes, since the previous
    /// snapshot (read-and-reset in the core); 0 when no graph renders.
    let overRangeSamples: UInt64
    /// E20 S10 part 6 (G12): render load over the last completed second; nil when no graph renders.
    let renderLoad: UnifiedGraphRenderLoad?
    /// Set when the graph refused the session and none renders (the start fails with this reason); the other
    /// fields are then empty. nil while the graph renders.
    let fallbackReason: UnifiedGraphFallbackReason?
    /// E23 K1b (G40): the most recent refusal, kept while a graph renders. A refused live edit leaves the running graph
    /// as it was and sets only this, so the diagnostics name the edit that did not apply. nil when nothing was refused.
    var lastRefusal: UnifiedGraphFallbackReason?
    /// E21 S12 part 2 (G35): deadline accounting from the core host; nil when no bridge reports it.
    var hostDeadline: HostDeadlineReading?

    var isActive: Bool { fallbackReason == nil }

    /// A requested graph that is not rendering, with the reason.
    init(fallbackReason: UnifiedGraphFallbackReason) {
        channelCount = 0
        programChannelCount = 0
        latencyFrames = 0
        rebuildState = 0
        finalMeters = []
        dynamics = nil
        overRangeSamples = 0
        renderLoad = nil
        self.fallbackReason = fallbackReason
    }

    /// The live graph's readbacks; or, when there is no host but a recorded `fallbackReason`,
    /// the fallback record; nil when neither applies.
    @MainActor
    init?(
        host: UnifiedGraphHost?,
        programChannelCount: Int,
        fallbackReason: UnifiedGraphFallbackReason? = nil,
        stereoFinalReading: StereoMeterReading? = nil,
        stereoDynamicsReading: UnifiedGraphDynamicsReading? = nil,
        reader: DynamicsReadingShares.Reader = .record,
        meterReader: DynamicsReadingShares.Reader = .meters,
        lastRefusal: UnifiedGraphFallbackReason? = nil,
        hostDeadline: HostDeadlineReading? = nil
    ) {
        self.lastRefusal = lastRefusal
        self.hostDeadline = hostDeadline
        guard let host else {
            guard let fallbackReason else { return nil }
            channelCount = 0
            self.programChannelCount = 0
            latencyFrames = 0
            rebuildState = 0
            finalMeters = []
            dynamics = nil
            overRangeSamples = 0
            renderLoad = nil
            self.fallbackReason = fallbackReason
            return
        }
        self.fallbackReason = nil
        let count = Int(host.outputChannels)
        self.channelCount = count
        self.programChannelCount = programChannelCount
        self.latencyFrames = host.latencyFrames
        self.rebuildState = host.rebuildState
        // Core gain reduction and true peaks are read-and-reset: reuse the stereo overlay's reading
        // of this snapshot rather than read the stages a second time.
        self.dynamics = stereoDynamicsReading ?? host.dynamicsReadings(for: reader)
        var overRange: UInt64 = 0
        if let stereoFinalReading {
            overRange = stereoFinalReading.overRangeSamples
            for lane in 2..<max(2, count) { overRange &+= host.overRangeSamples(stageId: N60_LSTAGE_FINAL_METER, lane: UInt32(lane), for: meterReader) }
        } else {
            for lane in 0..<count { overRange &+= host.overRangeSamples(stageId: N60_LSTAGE_FINAL_METER, lane: UInt32(lane), for: meterReader) }
        }
        self.overRangeSamples = overRange
        self.renderLoad = host.renderLoad()
        self.finalMeters = (0..<count).map { lane in
            // Core peaks are read-and-reset: when the stereo diagnostics overlay already took this
            // snapshot's FINAL_METER reading, reuse it rather than read the stage a second time.
            if let stereo = stereoFinalReading, lane < 2 {
                return LaneMeter(
                    peakLinear: lane == 0 ? stereo.peakLeft : stereo.peakRight,
                    rmsLinear: lane == 0 ? stereo.rmsLeft : stereo.rmsRight
                )
            }
            let reading = host.meter(stageId: N60_LSTAGE_FINAL_METER, lane: UInt32(lane), for: meterReader)
            return LaneMeter(peakLinear: reading?.peak ?? 0, rmsLinear: reading?.rms ?? 0)
        }
    }
}


enum ProductionTransportMeterKind: String, Equatable, Sendable {
    case semanticSpeakers
    case virtualSpeakers

    var displayName: String {
        switch self {
        case .semanticSpeakers: return "Semantic Speakers"
        case .virtualSpeakers: return "Virtual Speakers"
        }
    }
}

struct ProductionTransportChannelMeter: Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    let channelIndex: UInt32
    let peakLinear: Float
    let rmsLinear: Float
    let overRangeSamples: UInt64
}

/// E28 S6: one routed output of a stereo session that drives several DAC channels (same-device routes): the bus
/// feeding it and the maxima the bridge measured since the previous read.
struct ProductionRouteMeter: Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    let physicalChannel: UInt32
    let peakLinear: Float
    let rmsLinear: Float
    let overRangeSamples: UInt64
}

/// Names and ids for the speaker buses a route can carry, so the Meters page labels each output the way the Routing page does.
enum SpeakerRouteMeterNaming {
    static func label(busRawValue: UInt32) -> String {
        switch busRawValue {
        case 0: return "Left"
        case 1: return "Right"
        case 2: return "Left Low"
        case 3: return "Right Low"
        case 4: return "Left Mid"
        case 5: return "Right Mid"
        case 6: return "Left High"
        case 7: return "Right High"
        case 8: return "Sub"
        default: return "Bus \(busRawValue)"
        }
    }

    /// Unique per route: two routes may carry the same bus to different DAC channels.
    static func channelID(busRawValue: UInt32, physicalChannel: UInt32) -> String {
        "route-\(busRawValue)-ch\(physicalChannel)"
    }
}

struct ProductionTransportMeterSnapshot: Equatable, Sendable {
    let kind: ProductionTransportMeterKind
    let displayName: String
    let programLayoutName: String
    let sampleRate: Double
    let latencyFrames: UInt64
    let meteringEnabled: Bool
    let programChannels: [ProductionTransportChannelMeter]
    let physicalOutputs: [ProductionTransportChannelMeter]
    let inputTruePeakLinear: Float?
    let outputTruePeakLinear: Float?
    let renderFailures: UInt64
    let outputWriteFailures: UInt64
    /// E21 S12 part 2 (G35): the core host's deadline accounting for this bridge.
    var hostDeadline: HostDeadlineReading = HostDeadlineReading()
}
