import Foundation

/// E17 S1 (design note 3): the impulse matrix of the running chain, rendered by the real engine.
///
/// `ExportImpulseRenderer` builds a private core graph from the plan's render spec (the published spec minus every excluded
/// stage), plays a unit impulse into each input in turn and records every output. It never touches the live graph and
/// never runs on the main actor: `renderOffMain` hops to a detached utility task, and `render` is plain synchronous work
/// for that task (and for tests).
struct ExportImpulseSet: Equatable, Sendable {
    var sampleRate: Double
    var inputCount: Int
    var outputCount: Int
    /// Frames per impulse: a power of two from `ExportImpulseRenderer.minFrames` to `maxFrames`.
    var frames: Int
    /// impulses[input][output], `frames` samples each; a path the chain does not carry is all zero (`isSilent`).
    var impulses: [[[Float]]]
    /// Leading frames removed from every path alike, so relative delays survive. The manifest records it.
    var trimmedLatencyFrames: Int
    var silentPaths: Set<PathKey>
    var warnings: [String]
    /// True when the render ran on the main thread (a bug the tests guard against).
    var ranOnMainThread: Bool

    struct PathKey: Hashable, Sendable {
        var input: Int
        var output: Int
    }

    func isSilent(input: Int, output: Int) -> Bool { silentPaths.contains(PathKey(input: input, output: output)) }
}

enum ExportImpulseError: Error, Equatable {
    case emptyChain
    case invalidSpec(String)
}

struct ExportRenderOptions: Equatable, Sendable {
    /// A length the user fixes (frames, truncated with a half-Hann fade over the last 1%); nil lets the response decide.
    var fixedFrames: Int?
    init(fixedFrames: Int? = nil) { self.fixedFrames = fixedFrames }
}

/// The judgements on the samples (stop rule, silent paths, leading latency, length, trim and fade) are made by libn60core
/// (E21 S15 part 3a, G97: `n60/export.h` v2); this type drives the private graph and moves buffers.
enum ExportImpulseRenderer {
    static let minFrames = Int(N60_EXPORT_IMPULSE_MIN_FRAMES)
    static let maxFrames = Int(N60_EXPORT_IMPULSE_MAX_FRAMES)

    static func render(plan: FilterExportPlan, options: ExportRenderOptions = ExportRenderOptions()) throws -> ExportImpulseSet {
        let onMain = Thread.isMainThread
        guard !plan.isEmpty else { throw ExportImpulseError.emptyChain }
        let spec = plan.renderSpec
        let inputs = Int(spec.inputChannels), outputs = Int(spec.outputChannels)
        guard inputs > 0, outputs > 0, spec.sampleRate > 0 else { throw ExportImpulseError.invalidSpec("channel count or rate") }
        let block = max(1, min(Int(spec.maxBlockFrames), 4_096))
        let cap = maxFrames + maxFrames / 4 // room for leading latency beyond the longest kept response
        let horizon = min(cap, try latencyBound(of: spec) + minFrames)

        var raw: [[[Float]]] = []
        var globalPeak: Float = 0
        var longest = 0
        for input in 0..<inputs {
            let host: UnifiedGraphHost
            do { host = try UnifiedGraphHost(spec: spec) } catch { throw ExportImpulseError.invalidSpec("\(error)") }
            defer { host.release() }
            var perOutput = [[Float]](repeating: [], count: outputs)
            var peak: Float = 0
            var rendered = 0
            while rendered < cap {
                var pulse = [[Float]](repeating: [Float](repeating: 0, count: block), count: inputs)
                if rendered == 0 { pulse[input][0] = 1 }
                let out = try host.processOffline(input: pulse, frames: block)
                var blockPeak: Float = 0
                for o in 0..<outputs {
                    perOutput[o].append(contentsOf: out[o])
                    blockPeak = max(blockPeak, out[o].withUnsafeBufferPointer { n60_export_peak($0.baseAddress, UInt64($0.count)) })
                }
                rendered += block
                peak = max(peak, blockPeak)
                // Nothing is judged finished before every delay and FIR in the chain has had time to speak (core rule).
                if n60_export_render_finished(
                    UInt64(rendered), UInt64(horizon), UInt64(block), UInt64(longest), peak, blockPeak, globalPeak) == 1 {
                    break
                }
            }
            globalPeak = max(globalPeak, peak)
            longest = max(longest, rendered)
            raw.append(perOutput)
        }
        guard globalPeak > 0 else { throw ExportImpulseError.emptyChain }

        // Silent paths, the common leading latency and the end of the response, all against the global peak.
        var silent = Set<ExportImpulseSet.PathKey>()
        var lead = Int.max
        var end = 0
        for i in 0..<inputs {
            for o in 0..<outputs {
                var extent = n60_export_path_extent()
                _ = raw[i][o].withUnsafeBufferPointer {
                    n60_export_path_extent_of($0.baseAddress, UInt64($0.count), globalPeak, &extent)
                }
                if extent.silent != 0 { silent.insert(.init(input: i, output: o)); continue }
                if extent.hasLead != 0 { lead = min(lead, Int(extent.lead)) }
                end = max(end, Int(extent.end))
            }
        }
        if lead == Int.max { lead = 0 }

        var warnings: [String] = []
        var length = n60_export_length()
        _ = n60_export_plan_length(
            UInt64(lead), UInt64(end), options.fixedFrames == nil ? 0 : 1, Int64(options.fixedFrames ?? 0), &length)
        let frames = Int(length.frames), needed = Int(length.needed)
        let fade = length.fade != 0
        switch length.reason {
        case 1: warnings.append("The impulse is cut to \(frames) frames; the full response needs \(needed).")
        case 2: warnings.append("The response is longer than \(maxFrames) frames and is cut with a fade.")
        default: break
        }

        var impulses = [[[Float]]](repeating: [[Float]](repeating: [], count: outputs), count: inputs)
        for i in 0..<inputs {
            for o in 0..<outputs {
                if silent.contains(.init(input: i, output: o)) {
                    impulses[i][o] = [Float](repeating: 0, count: frames)
                    continue
                }
                var h = [Float](repeating: 0, count: frames)
                raw[i][o].withUnsafeBufferPointer { source in
                    h.withUnsafeMutableBufferPointer { out in
                        _ = n60_export_trim_path(
                            source.baseAddress, UInt64(source.count), UInt64(lead), fade ? 1 : 0, out.baseAddress, UInt64(frames))
                    }
                }
                impulses[i][o] = h
            }
        }
        return ExportImpulseSet(
            sampleRate: spec.sampleRate, inputCount: inputs, outputCount: outputs, frames: frames, impulses: impulses,
            trimmedLatencyFrames: lead, silentPaths: silent, warnings: warnings, ranOnMainThread: onMain)
    }

    /// Runs `render` on a detached utility task: the control plane never blocks the main actor on the engine.
    static func renderOffMain(plan: FilterExportPlan, options: ExportRenderOptions = ExportRenderOptions()) async throws -> ExportImpulseSet {
        try await Task.detached(priority: .utility) { try render(plan: plan, options: options) }.value
    }

    /// An upper bound on where the response can still be speaking: the core's latency for the chain (E31 S1,
    /// `n60_graph_describe_latency`, the rule `n60_graph_latency_frames` uses, so the per-kind rules live only in the core)
    /// plus how long each FIR can ring after it starts (its taps; a two-band FIR's low band at its decimated length).
    private static func latencyBound(of spec: UnifiedGraphSpec) throws -> Int {
        let latency: UnifiedGraphLatency
        do { latency = try UnifiedGraphLatency.describe(spec) } catch { throw ExportImpulseError.invalidSpec("latency: \(error)") }
        var extent = 0
        for stage in spec.stages {
            switch stage.kind {
            case N60_STAGE_FIR.rawValue, N60_STAGE_ROOM_FIR.rawValue, N60_STAGE_SPEAKER_IR.rawValue, N60_STAGE_DRIVER_FIR.rawValue:
                extent += stage.params.count
            case N60_STAGE_ROOM_FIR_TWO_BAND.rawValue, N60_STAGE_DRIVER_FIR_TWO_BAND.rawValue:
                let p = stage.params
                guard p.count >= 3 else { extent += p.count; break }
                let factor = Int(p[0]), full = Int(p[1]), low = Int(p[2])
                let pureDelay = p.count == 4 + full + low ? Int(p[3]) : 0
                extent += full + pureDelay + low * max(1, factor)
            default: break
            }
        }
        return latency.maxFrames + extent
    }
}

/// E17 S1 (design note 5): one common gain brings the highest |H(f)| over every path (20 Hz to 20 kHz, below 0.45 fs)
/// to -0.5 dB. It is applied as APO `Preamp:`, miniDSP input gain, or baked into the WAV set. A chain that is already
/// quieter than that is not boosted: the gain is a cut or zero.
struct ExportHeadroom: Equatable, Sendable {
    static let targetPeakDB = N60_EXPORT_HEADROOM_TARGET_DB
    /// The highest magnitude over all paths in the band, in dB.
    var peakDB: Double
    /// The frequency of that peak.
    var peakHz: Double
    /// The common gain to apply, in dB (never positive).
    var gainDB: Double
    var gainLinear: Double { n60_export_db_to_gain(gainDB) }

    /// The scan runs in the core (`n60_export_headroom_*`, E21 S15 part 3a); this only feeds it every audible path.
    static func measure(_ set: ExportImpulseSet) -> ExportHeadroom {
        var scan = n60_export_headroom_scan()
        var result = n60_export_headroom()
        guard n60_export_headroom_begin(set.sampleRate, UInt64(max(0, set.frames)), &scan) == 1 else {
            return ExportHeadroom(peakDB: -.infinity, peakHz: 0, gainDB: 0)
        }
        for i in 0..<set.inputCount {
            for o in 0..<set.outputCount where !set.isSilent(input: i, output: o) {
                _ = set.impulses[i][o].withUnsafeBufferPointer { n60_export_headroom_add(&scan, $0.baseAddress, UInt64($0.count)) }
            }
        }
        _ = n60_export_headroom_finish(&scan, &result)
        return ExportHeadroom(peakDB: result.peakDb, peakHz: result.peakHz, gainDB: result.gainDb)
    }

    /// The set scaled by the common gain (what a WAV export writes).
    func applied(to set: ExportImpulseSet) -> ExportImpulseSet {
        var out = set
        let g = gainLinear
        out.impulses = set.impulses.map { paths in
            paths.map { path in
                var scaled = path
                scaled.withUnsafeMutableBufferPointer { _ = n60_export_scale($0.baseAddress, UInt64($0.count), g, $0.baseAddress) }
                return scaled
            }
        }
        return out
    }

    /// Magnitude of an impulse at `hz` in dB, by direct evaluation (tests and small checks).
    static func magnitudeDB(_ h: [Float], sampleRate: Double, hz: Double) -> Double {
        h.withUnsafeBufferPointer { n60_export_magnitude_db($0.baseAddress, UInt64($0.count), sampleRate, hz) }
    }
}
