import Foundation

/// Why the signal path is not bit-exact (E31 design note 5). Each case names what to change.
enum BitExactReason: Equatable, Sendable {
    /// (a) A stage whose parameters change the signal.
    case stageNotNeutral(stageId: UInt32, name: String)
    /// (b) The offline render of the published spec differs from its input (first differing lane and frame, input order).
    case renderDiffers(lane: Int, frame: Int)
    /// (b) The graph could not be built or rendered offline.
    case renderFailed(String)
    /// (b) Input and output lane counts differ, so the input cannot reach the output unchanged.
    case channelCountChanges
    /// (c) A dither stage adds noise.
    case ditherStage
    /// (c) The output word is shorter than 24 bits (the format's label), or the format is not known.
    case outputFormat(String)
    /// (c) A satellite output runs through a clock-following resampler.
    case satelliteResampling
    /// (d) E31 S2: a dynamics stage or the protection limiter is reducing gain this second.
    case liveGainReduction(String)

    var text: String {
        switch self {
        case .stageNotNeutral(_, let name): return "\(name) changes the signal"
        case .renderDiffers(let lane, let frame): return "Output \(lane + 1) differs from the input at sample \(frame)"
        case .renderFailed(let detail): return "The check could not render the signal path (\(detail))"
        case .channelCountChanges: return "The channel count changes between input and output"
        case .ditherStage: return "Dither is on"
        case .outputFormat(let label): return "The output format is \(label)"
        case .satelliteResampling: return "A satellite output is resampled to follow the clock"
        case .liveGainReduction(let name): return "\(name) is reducing the level right now"
        }
    }
}

struct BitExactVerdict: Equatable, Sendable {
    var reasons: [BitExactReason]
    var isBitExact: Bool { reasons.isEmpty }

    /// E31 S2, part (d): the verdict with this second's live gain reduction folded in. `reductions` names each stage and its
    /// reduction in dB; anything above `threshold` (0.05 dB, the Dashboard's "not needed" line) breaks bit-exactness.
    func withLive(reductions: [(name: String, db: Float)], threshold: Float = 0.05) -> BitExactVerdict {
        var out = self
        for item in reductions where item.db > threshold { out.reasons.append(.liveGainReduction(item.name)) }
        return out
    }
}

/// E31 S1 (design note 5, parts a to c): is the published signal path bit-exact? Part (d), "no live gain reduction this
/// second", needs the live meters: the Signal path view folds it in with `BitExactVerdict.withLive` (S2). The render never touches the live graph: it
/// builds its own `UnifiedGraphHost` from the spec and renders it offline. Allocates (a graph, the noise and output
/// buffers): worker thread only, through `evaluateOffMain` after each publish. Deterministic (seeded noise).
enum BitExactEvaluator {
    /// Frames of noise compared after the latency.
    static let renderFrames = 16_384
    /// The largest 24-bit value at or below -1 dBFS (design note 5: "24-bit noise at -1 dBFS peak").
    static let peakCode: Int32 = Int32((pow(10.0, -1.0 / 20.0) * 8_388_608).rounded(.down))

    static func evaluate(spec: UnifiedGraphSpec, outputFormat: OutputStreamFormat?, satelliteResampling: Bool) -> BitExactVerdict {
        var reasons = formatReasons(spec: spec, outputFormat: outputFormat, satelliteResampling: satelliteResampling)
        let stages = neutralityReasons(spec: spec)
        reasons += stages
        // The render can only confirm a chain the rule table already calls neutral (dither included); skip it otherwise.
        if stages.isEmpty && !reasons.contains(.ditherStage) { reasons += renderReasons(spec: spec) }
        return BitExactVerdict(reasons: reasons)
    }

    static func evaluateOffMain(spec: UnifiedGraphSpec, outputFormat: OutputStreamFormat?, satelliteResampling: Bool) async -> BitExactVerdict {
        await Task.detached(priority: .utility) {
            evaluate(spec: spec, outputFormat: outputFormat, satelliteResampling: satelliteResampling)
        }.value
    }

    // MARK: (c) dither, output word and satellites

    static func formatReasons(spec: UnifiedGraphSpec, outputFormat: OutputStreamFormat?, satelliteResampling: Bool) -> [BitExactReason] {
        var reasons: [BitExactReason] = []
        if spec.stages.contains(where: { $0.kind == N60_STAGE_DITHER.rawValue }) { reasons.append(.ditherStage) }
        if let format = outputFormat {
            if !format.isFloat && format.bitsPerChannel < 24 { reasons.append(.outputFormat(format.label)) }
        } else {
            reasons.append(.outputFormat("unknown"))
        }
        if satelliteResampling { reasons.append(.satelliteResampling) }
        return reasons
    }

    // MARK: (a) rule table per kind

    /// One reason per stage whose parameters are not neutral. Conservative: a kind not listed here is never neutral.
    static func neutralityReasons(spec: UnifiedGraphSpec) -> [BitExactReason] {
        // DITHER is reported once, by part (c).
        spec.stages.compactMap { stage in
            isNeutral(stage) || stage.kind == N60_STAGE_DITHER.rawValue ? nil : .stageNotNeutral(stageId: stage.stageId, name: SignalPathNames.name(kind: stage.kind))
        }
    }

    static func isNeutral(_ stage: UnifiedGraphStageSpec) -> Bool {
        let p = stage.params
        switch stage.kind {
        // Observers and checks that pass finite in-range audio unchanged.
        case N60_STAGE_SANITISE.rawValue, N60_STAGE_FINAL_SANITISE.rawValue, N60_STAGE_METER_IN.rawValue,
             N60_STAGE_METER_OUT.rawValue, N60_STAGE_FINAL_METER.rawValue, N60_STAGE_ANALYSER_TAP_EQ.rawValue,
             N60_STAGE_ANALYSER_TAP_DYN.rawValue, N60_STAGE_PAUSE_GATE.rawValue:
            return true
        case N60_STAGE_GAIN.rawValue, N60_STAGE_OUTPUT_GAIN.rawValue:
            return p.first == 1
        case N60_STAGE_PEQ.rawValue:
            // Four values per section (type, Hz, dB, Q): neutral only when every section is a peak or shelf at exactly 0 dB.
            guard p.count % 4 == 0 else { return false }
            return stride(from: 0, to: p.count, by: 4).allSatisfy { i in [0, 1, 2, 11, 12].contains(p[i]) && p[i + 2] == 0 }
        case N60_STAGE_DELAY.rawValue, N60_STAGE_LANE_DELAY.rawValue, N60_STAGE_SOURCE_DELAY.rawValue:
            return true
        case N60_STAGE_FRAC_DELAY.rawValue, N60_STAGE_SOURCE_FRAC_DELAY.rawValue:
            return p.count >= 2 && p[1] == 0
        case N60_STAGE_MUTE.rawValue:
            return p.first == 0
        case N60_STAGE_EXTERNAL.rawValue:
            return p.first == 0
        case N60_STAGE_PROTECTION.rawValue:
            // The limiter idles below its ceiling (part d covers live reduction); oversampling, the true-peak guard, the
            // clipper and the gain rider always change the samples.
            guard p.count >= 7, p[5] == 0, p[6] == 1 else { return false }
            if p.count >= 18 { return p[7] == 0 && p[14] == 0 }
            return true
        default:
            return false
        }
    }

    // MARK: (b) offline render

    /// Renders seeded 24-bit noise through a graph built from `spec` and compares every output lane, aligned by the core's
    /// lane latency, with the same lane of the input, value for value.
    static func renderReasons(spec: UnifiedGraphSpec) -> [BitExactReason] {
        let lanes = Int(spec.inputChannels)
        guard lanes == Int(spec.outputChannels), lanes > 0 else { return [.channelCountChanges] }
        let latency: UnifiedGraphLatency
        do { latency = try UnifiedGraphLatency.describe(spec) } catch { return [.renderFailed("\(error)")] }
        let total = renderFrames + latency.maxFrames
        let input = noise(lanes: lanes, frames: total)
        var output = [[Float]](repeating: [], count: lanes)
        do {
            let host = try UnifiedGraphHost(spec: spec)
            defer { host.release() }
            let block = max(1, Int(spec.maxBlockFrames))
            var offset = 0
            while offset < total {
                let n = min(block, total - offset)
                let chunk = input.map { Array($0[offset..<offset + n]) }
                let out = try host.processOffline(input: chunk, frames: n)
                for lane in 0..<lanes { output[lane].append(contentsOf: out[lane].prefix(n)) }
                offset += n
            }
        } catch {
            return [.renderFailed("\(error)")]
        }
        for lane in 0..<lanes {
            let delay = latency.laneFrames[lane]
            for frame in 0..<renderFrames where output[lane][frame + delay] != input[lane][frame] {
                return [.renderDiffers(lane: lane, frame: frame)]
            }
        }
        return []
    }

    /// Uniform integer noise in [-peakCode, peakCode] / 2^23, exact in float, from a fixed LCG seed per lane.
    static func noise(lanes: Int, frames: Int) -> [[Float]] {
        (0..<lanes).map { lane in
            var state = UInt64(0x9E37_79B9_7F4A_7C15) &+ UInt64(lane) &* 0x1000_0000_01B3
            let span = UInt64(2 * Int64(peakCode) + 1)
            return (0..<frames).map { _ in
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                let code = Int64((state >> 33) % span) - Int64(peakCode)
                return Float(code) / 8_388_608
            }
        }
    }
}
