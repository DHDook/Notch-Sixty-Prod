import Foundation

/// E31 S1 (design notes 2 and 3): one row per published stage, for one output lane, built off the main thread from the
/// published spec, the core's latency description (`UnifiedGraphLatency`, `n60_graph_describe_latency`) and `HeadroomModel`
/// run on each stage alone and on each stage prefix. A model, not a second engine: it never renders audio and never touches
/// the live graph. The Signal path page (S2) shows it behind `e31.signal-path`; S1 has no reader of the flag.
///
/// Rows follow the spec's stage order exactly, then one "Output" row for the device's physical format. A stage that does not
/// write the chosen lane keeps its row (so the order is the spec's) with `onLane` false, no latency and no gain.
struct SignalPathRow: Equatable, Sendable {
    enum Source: Equatable, Sendable {
        /// The stage at this index of the published spec.
        case stage(Int)
        /// The output device's physical format, after the last stage.
        case output
    }

    var source: Source
    var stageId: UInt32?
    var kind: UInt32?
    var name: String
    /// The stage writes the chosen lane.
    var onLane: Bool
    /// The device rate the stage runs at.
    var rateHz: Double
    /// The band rate of a decimated path (a two-band FIR's low band, a MIMO stage); nil at the device rate.
    var bandRateHz: Double?
    var bitDepth: String
    /// Frames this stage adds on the lane, and in milliseconds at the device rate.
    var latencyFrames: Int
    var latencyMs: Double
    /// The lane's latency after this stage (the core's path figure).
    var cumulativeLatencyFrames: Int
    /// The stage's own worst-case design gain on the lane (`HeadroomModel` on this stage alone); nil off the lane.
    var designGainDB: Double?
    /// The lane ceiling minus the worst-case gain of every stage up to here (`HeadroomModel` on the prefix); nil when the
    /// model could not bound the prefix (see `incomplete`).
    var cumulativeHeadroomDB: Double?
    var incomplete: [String]
    /// E31 S2: a second line for the row (the rack's declared latency, a satellite's lock state); nil when there is none.
    var detail: String? = nil
}

/// E31 S2 (G5): the Audio Unit rack plan the engine holds (`AudioUnitLiveRackSwitchboard`): its declared latency and the
/// channel count it processes. The model puts the rack in the chain with `UnifiedGraphSpec.insertingExternalRackStage`
/// when the published spec does not carry one yet, so the rack's row, its latency and the totals come from the same core
/// description as every other stage.
struct SignalPathRack: Equatable, Sendable {
    var latencyFrames: Int
    var channelCount: Int
}

struct SignalPathModel: Equatable, Sendable {
    var lane: Int
    var sampleRate: Double
    var rows: [SignalPathRow]
    /// This lane's total graph latency, and the largest over every lane (`n60_graph_latency_frames`).
    var laneLatencyFrames: Int
    var graphLatencyFrames: Int
    /// The lane's lowest ceiling from the full chain (`HeadroomModel`).
    var ceilingDB: Double

    enum Failure: Error, Equatable {
        case laneOutOfRange(Int)
        case latency(UnifiedGraphLatency.Failure)
    }

    /// Builds the model. Allocates and calls the core (snapshot build, headroom evaluation): control or worker thread only,
    /// never the render thread. Deterministic for the same inputs.
    static func build(
        spec published: UnifiedGraphSpec, lane: Int, outputFormat: OutputStreamFormat?, rack: SignalPathRack? = nil
    ) throws -> SignalPathModel {
        let spec = effectiveSpec(published: published, rack: rack)
        let laneCount = Int(spec.outputChannels)
        guard lane >= 0, lane < laneCount else { throw Failure.laneOutOfRange(lane) }
        let latency: UnifiedGraphLatency
        do { latency = try UnifiedGraphLatency.describe(spec) } catch let failure as UnifiedGraphLatency.Failure {
            throw Failure.latency(failure)
        }
        let full = HeadroomModel(spec: spec, laneCount: laneCount, strict: false, trimsDB: [:]).analyse()[lane]
        let ceiling = full.ceilingDB
        var rows: [SignalPathRow] = []
        rows.reserveCapacity(spec.stages.count + 1)
        for (index, stage) in spec.stages.enumerated() {
            let entry = latency.stages[index]
            let onLane = entry.covers(lane: lane)
            var gain: Double?
            var headroom: Double?
            var incomplete: [String] = []
            if onLane {
                let alone = analyse(spec, stages: [stage], lane: lane)
                gain = alone.isComplete && !alone.isSilent ? alone.peakGainDB : nil
                incomplete += alone.incomplete
            }
            let prefix = analyse(spec, stages: Array(spec.stages[0...index]), lane: lane)
            if prefix.isComplete { headroom = prefix.isSilent ? nil : ceiling - prefix.peakGainDB } else { incomplete += prefix.incomplete }
            let frames = onLane ? entry.frames : 0
            rows.append(SignalPathRow(
                source: .stage(index), stageId: stage.stageId, kind: stage.kind, name: SignalPathNames.name(of: stage),
                onLane: onLane, rateHz: spec.sampleRate,
                bandRateHz: entry.rateDivisor > 1 ? spec.sampleRate / Double(entry.rateDivisor) : nil,
                bitDepth: bitDepth(of: stage), latencyFrames: frames, latencyMs: milliseconds(frames, spec.sampleRate),
                cumulativeLatencyFrames: latency.pathFrames[index][lane], designGainDB: gain, cumulativeHeadroomDB: headroom,
                incomplete: Array(Set(incomplete)).sorted(),
                detail: stage.kind == N60_STAGE_EXTERNAL.rawValue ? "Declared latency \(frames) frames" : nil))
        }
        let laneTotal = latency.laneFrames[lane]
        rows.append(SignalPathRow(
            source: .output, stageId: nil, kind: nil, name: "Output", onLane: true,
            rateHz: outputFormat.map { $0.sampleRate > 0 ? $0.sampleRate : spec.sampleRate } ?? spec.sampleRate, bandRateHz: nil,
            bitDepth: outputFormat?.label ?? "Unknown format", latencyFrames: 0, latencyMs: 0,
            cumulativeLatencyFrames: laneTotal, designGainDB: nil,
            cumulativeHeadroomDB: full.isComplete && !full.isSilent ? ceiling - full.peakGainDB : nil, incomplete: full.incomplete))
        return SignalPathModel(lane: lane, sampleRate: spec.sampleRate, rows: rows, laneLatencyFrames: laneTotal,
                               graphLatencyFrames: latency.maxFrames, ceilingDB: ceiling)
    }

    /// E31 S7 part 2 (G23): the one rack rule. While the engine holds a rack plan that the published spec does not carry
    /// yet, the rack goes in on its own lanes (the first `channelCount` outputs), where the switchboard will put it.
    /// In a multichannel session the bridge runs the rack ahead of the graph, so there it is always put in this way, and the
    /// headroom figures of every output it reaches read incomplete (E38 S42).
    static func effectiveSpec(published: UnifiedGraphSpec, rack: SignalPathRack?) -> UnifiedGraphSpec {
        guard let rack else { return published }
        if published.stages.contains(where: { $0.kind == N60_STAGE_EXTERNAL.rawValue }) {
            // E38 S42: a rack staged while the Quiet Zone feed is published runs inside that feed (stereo) or ahead of the graph.
            var shared = published
            for index in shared.stages.indices { shared.stages[index].externalPassesProgramme = false }
            return shared
        }
        return published.insertingExternalRackStage(
            latencyFrames: UInt32(clamping: max(rack.latencyFrames, 0)),
            laneCount: min(max(rack.channelCount, 1), Int(published.outputChannels)))
    }

    /// The graph part of the lip-sync total under the same rule: the running host's lane maximum, plus, while the rack is
    /// staged but not yet in the spec, what the rack on its own lanes adds to the lane maximum (the core's description of
    /// `effectiveSpec` against the published spec, the same numbers the page shows). A rack on lanes that already wait
    /// longer for something else adds nothing. Falls back to the whole rack (over-reports, never under-reports) only when
    /// the core refuses a description. Allocates and calls the core: never the render thread.
    static func graphLatencyFrames(published: UnifiedGraphSpec, hostLatencyFrames: Int, rack: SignalPathRack?) -> Int {
        let spec = effectiveSpec(published: published, rack: rack)
        guard spec != published, let rack else { return hostLatencyFrames }
        guard let with = try? UnifiedGraphLatency.describe(spec), let without = try? UnifiedGraphLatency.describe(published) else {
            return hostLatencyFrames + max(rack.latencyFrames, 0)
        }
        return hostLatencyFrames + max(with.maxFrames - without.maxFrames, 0)
    }

    /// Runs `build` on a detached utility task, so the main actor never waits on the core (design note 2: rebuilt on publish).
    static func buildOffMain(
        spec: UnifiedGraphSpec, lane: Int, outputFormat: OutputStreamFormat?, rack: SignalPathRack? = nil
    ) async throws -> SignalPathModel {
        try await Task.detached(priority: .utility) { try build(spec: spec, lane: lane, outputFormat: outputFormat, rack: rack) }.value
    }

    private static func analyse(_ spec: UnifiedGraphSpec, stages: [UnifiedGraphStageSpec], lane: Int) -> OutputHeadroom {
        var partial = spec
        partial.stages = stages
        return HeadroomModel(spec: partial, laneCount: Int(spec.outputChannels), strict: false, trimsDB: [:]).analyse()[lane]
    }

    private static func milliseconds(_ frames: Int, _ rate: Double) -> Double { rate > 0 ? Double(frames) * 1000 / rate : 0 }

    /// Design note 3: every stage runs in 32-bit float; the parametric EQ computes its sections in double; a dither stage
    /// names the word it shapes for.
    static func bitDepth(of stage: UnifiedGraphStageSpec) -> String {
        switch stage.kind {
        case N60_STAGE_PEQ.rawValue: return "64-bit internal"
        case N60_STAGE_DITHER.rawValue:
            let bits = Int(stage.params.first ?? 0)
            return bits > 0 ? "Dither to \(bits)-bit" : "Dither"
        default: return "32-bit float"
        }
    }
}

/// Short user-facing names of the graph stage kinds for the Signal path rows.
enum SignalPathNames {
    static func name(kind: UInt32) -> String {
        names[kind] ?? "Stage \(kind)"
    }

    /// The app's own Quiet Zone feed uses the same kind of stage as an Audio Unit rack (E38 S42, G167).
    static func name(of stage: UnifiedGraphStageSpec) -> String {
        stage.externalPassesProgramme ? quietZoneFeed : name(kind: stage.kind)
    }

    static let quietZoneFeed = "Quiet Zone feed"

    private static let names: [UInt32: String] = [
        N60_STAGE_SANITISE.rawValue: "Input check",
        N60_STAGE_METER_IN.rawValue: "Input meter",
        N60_STAGE_GAIN.rawValue: "Input gain",
        N60_STAGE_DENOISER.rawValue: "Denoiser",
        N60_STAGE_MS_ENCODE.rawValue: "Mid/side encode",
        N60_STAGE_PEQ.rawValue: "Parametric EQ",
        N60_STAGE_DYN_EQ.rawValue: "Dynamic EQ",
        N60_STAGE_MS_DECODE.rawValue: "Mid/side decode",
        N60_STAGE_FIR.rawValue: "FIR filter",
        N60_STAGE_COMPRESSOR.rawValue: "Compressor",
        N60_STAGE_EXPANDER.rawValue: "Expander",
        N60_STAGE_DYN_RESTORE_HPR.rawValue: "Transients & Contrast",
        N60_STAGE_METER_OUT.rawValue: "Post-EQ meter",
        N60_STAGE_BASS_MGMT.rawValue: "Bass management",
        N60_STAGE_ROOM_FIR.rawValue: "Room correction",
        N60_STAGE_SPEAKER_IR.rawValue: "Speaker IR",
        N60_STAGE_AMBIENT.rawValue: "Ambient compensation",
        N60_STAGE_CORE_DYNAMICS.rawValue: "Dynamics",
        N60_STAGE_CROSSFEED.rawValue: "Speaker crossfeed",
        N60_STAGE_CROSSTALK.rawValue: "Crosstalk cancellation",
        N60_STAGE_OUTPUT_GAIN.rawValue: "Output gain",
        N60_STAGE_HEADPHONE.rawValue: "Headphone",
        N60_STAGE_PAUSE_GATE.rawValue: "Pause gate",
        N60_STAGE_DELAY.rawValue: "Delay",
        N60_STAGE_SOURCE_DELAY.rawValue: "Delay",
        N60_STAGE_ANC_GUARD.rawValue: "ANC guard",
        N60_STAGE_ANC_INJECT.rawValue: "ANC injection",
        N60_STAGE_PROTECTION.rawValue: "Protection",
        N60_STAGE_MUTE.rawValue: "Mute",
        N60_STAGE_ANC_CAPTURE.rawValue: "ANC capture",
        N60_STAGE_FINAL_SANITISE.rawValue: "Output check",
        N60_STAGE_FINAL_METER.rawValue: "Output meter",
        N60_STAGE_BINAURAL.rawValue: "Binaural",
        N60_STAGE_FRAC_DELAY.rawValue: "Fractional delay",
        N60_STAGE_SOURCE_FRAC_DELAY.rawValue: "Fractional delay",
        N60_STAGE_STEREO_CROSSOVER.rawValue: "Crossover",
        N60_STAGE_EXTERNAL.rawValue: "Audio Unit rack",
        N60_STAGE_GENERATOR.rawValue: "Signal generator",
        N60_STAGE_ROOM_FIR_TWO_BAND.rawValue: "Room correction (two-band)",
        N60_STAGE_ROUTE.rawValue: "Routing",
        N60_STAGE_XOVER.rawValue: "Crossover",
        N60_STAGE_DRIVER_FIR.rawValue: "Driver FIR",
        N60_STAGE_DRIVER_FIR_TWO_BAND.rawValue: "Driver FIR (two-band)",
        N60_STAGE_ANALYSER_TAP_EQ.rawValue: "Analyzer (after EQ)",
        N60_STAGE_ANALYSER_TAP_DYN.rawValue: "Analyzer (after dynamics)",
        N60_STAGE_CLEANUP.rawValue: "Cleanup",
        N60_STAGE_IMAGE.rawValue: "Stereo image",
        N60_STAGE_DEESS.rawValue: "De-esser",
        N60_STAGE_LOUDNESS.rawValue: "Loudness",
        N60_STAGE_MULTIBAND.rawValue: "Multiband",
        N60_STAGE_LANE_DELAY.rawValue: "Lane delay",
        N60_STAGE_MIMO.rawValue: "Room treatment",
        N60_STAGE_MIMO_ROUTED.rawValue: "Room treatment",
        N60_STAGE_THERMAL_LIMIT.rawValue: "Thermal limit",
        N60_STAGE_PROBE_FEED.rawValue: "Probe feed",
        N60_STAGE_DITHER.rawValue: "Dither",
        N60_STAGE_UPMIX.rawValue: "Upmix",
    ]
}
