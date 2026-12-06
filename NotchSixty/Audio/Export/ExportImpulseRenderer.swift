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

enum ExportImpulseRenderer {
    static let minFrames = 4_096
    static let maxFrames = 1 << 20
    /// The response ends where it falls below this fraction of the peak (-140 dB).
    static let tailFraction: Float = 1e-7
    /// Leading silence ends at the first frame above this fraction of the peak (-100 dB).
    static let leadFraction: Float = 1e-5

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
                    for v in out[o] { blockPeak = max(blockPeak, abs(v)) }
                }
                rendered += block
                peak = max(peak, blockPeak)
                let reference = max(peak, globalPeak)
                // Nothing is judged finished before every delay and FIR in the chain has had time to speak.
                if rendered >= horizon {
                    if peak == 0 {
                        if rendered >= max(longest, minFrames) { break }
                    } else if blockPeak <= reference * tailFraction, rendered >= 2 * block {
                        break
                    }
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
                let h = raw[i][o]
                var pathPeak: Float = 0
                for v in h { pathPeak = max(pathPeak, abs(v)) }
                if pathPeak <= globalPeak * tailFraction { silent.insert(.init(input: i, output: o)); continue }
                if let first = h.firstIndex(where: { abs($0) > globalPeak * leadFraction }) { lead = min(lead, first) }
                if let last = h.lastIndex(where: { abs($0) > globalPeak * tailFraction }) { end = max(end, last + 1) }
            }
        }
        if lead == Int.max { lead = 0 }

        var warnings: [String] = []
        let needed = max(minFrames, nextPowerOfTwo(max(1, end - lead)))
        var frames = min(needed, maxFrames)
        var fade = false
        if let fixed = options.fixedFrames {
            let clamped = max(64, min(fixed, maxFrames))
            if clamped < needed {
                fade = true
                warnings.append("The impulse is cut to \(clamped) frames; the full response needs \(needed).")
            }
            frames = clamped
        } else if needed > maxFrames {
            fade = true
            warnings.append("The response is longer than \(maxFrames) frames and is cut with a fade.")
        }

        var impulses = [[[Float]]](repeating: [[Float]](repeating: [], count: outputs), count: inputs)
        for i in 0..<inputs {
            for o in 0..<outputs {
                if silent.contains(.init(input: i, output: o)) {
                    impulses[i][o] = [Float](repeating: 0, count: frames)
                    continue
                }
                var h = [Float](repeating: 0, count: frames)
                let source = raw[i][o]
                let available = max(0, min(frames, source.count - lead))
                if available > 0 { h.replaceSubrange(0..<available, with: source[lead..<(lead + available)]) }
                if fade { applyTailFade(&h) }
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

    private static func nextPowerOfTwo(_ n: Int) -> Int {
        var p = 1
        while p < n { p <<= 1 }
        return p
    }

    /// Half-Hann fade over the last 1% (at least 8 frames).
    private static func applyTailFade(_ h: inout [Float]) {
        let n = max(8, h.count / 100)
        guard h.count > n else { return }
        let start = h.count - n
        for k in 0..<n {
            h[start + k] *= Float(0.5 * (1 + cos(Double.pi * Double(k + 1) / Double(n))))
        }
    }
}

/// E17 S1 (design note 5): one common gain brings the highest |H(f)| over every path (20 Hz to 20 kHz, below 0.45 fs)
/// to -0.5 dB. It is applied as APO `Preamp:`, miniDSP input gain, or baked into the WAV set. A chain that is already
/// quieter than that is not boosted: the gain is a cut or zero.
struct ExportHeadroom: Equatable, Sendable {
    static let targetPeakDB = -0.5
    /// The highest magnitude over all paths in the band, in dB.
    var peakDB: Double
    /// The frequency of that peak.
    var peakHz: Double
    /// The common gain to apply, in dB (never positive).
    var gainDB: Double
    var gainLinear: Double { pow(10, gainDB / 20) }

    static func measure(_ set: ExportImpulseSet) -> ExportHeadroom {
        let fs = set.sampleRate
        let n = set.frames
        let lo = Int((20 * Double(n) / fs).rounded(.up))
        let hi = min(n / 2, Int((min(20_000, 0.45 * fs) * Double(n) / fs).rounded(.down)))
        var bestPower = 0.0
        var bestBin = lo
        for i in 0..<set.inputCount {
            for o in 0..<set.outputCount where !set.isSilent(input: i, output: o) {
                var re = set.impulses[i][o].map(Double.init)
                var im = [Double](repeating: 0, count: n)
                fft(&re, &im)
                for k in max(1, lo)...max(1, hi) {
                    let p = re[k] * re[k] + im[k] * im[k]
                    if p > bestPower { bestPower = p; bestBin = k }
                }
            }
        }
        let peakDB = bestPower > 0 ? 10 * log10(bestPower) : -.infinity
        let gain = peakDB.isFinite ? min(0, targetPeakDB - peakDB) : 0
        return ExportHeadroom(peakDB: peakDB, peakHz: Double(bestBin) * fs / Double(n), gainDB: gain)
    }

    /// The set scaled by the common gain (what a WAV export writes).
    func applied(to set: ExportImpulseSet) -> ExportImpulseSet {
        var out = set
        let g = Float(gainLinear)
        out.impulses = set.impulses.map { $0.map { $0.map { $0 * g } } }
        return out
    }

    /// Magnitude of an impulse at `hz` in dB, by direct evaluation (tests and small checks).
    static func magnitudeDB(_ h: [Float], sampleRate: Double, hz: Double) -> Double {
        var re = 0.0, im = 0.0
        let w = 2 * Double.pi * hz / sampleRate
        for (n, v) in h.enumerated() {
            let a = w * Double(n)
            re += Double(v) * cos(a); im -= Double(v) * sin(a)
        }
        return 10 * log10(max(re * re + im * im, 1e-300))
    }

    /// In-place iterative radix-2 FFT (`count` a power of two).
    static func fft(_ re: inout [Double], _ im: inout [Double]) {
        let n = re.count
        var j = 0
        for i in 1..<n {
            var bit = n >> 1
            while j & bit != 0 { j ^= bit; bit >>= 1 }
            j ^= bit
            if i < j { re.swapAt(i, j); im.swapAt(i, j) }
        }
        var len = 2
        while len <= n {
            let ang = -2 * Double.pi / Double(len)
            let half = len / 2
            var twr = [Double](repeating: 0, count: half), twi = [Double](repeating: 0, count: half)
            for k in 0..<half { twr[k] = cos(ang * Double(k)); twi[k] = sin(ang * Double(k)) }
            var start = 0
            while start < n {
                for k in 0..<half {
                    let a = start + k, b = a + half
                    let xr = re[b] * twr[k] - im[b] * twi[k]
                    let xi = re[b] * twi[k] + im[b] * twr[k]
                    re[b] = re[a] - xr; im[b] = im[a] - xi
                    re[a] += xr; im[a] += xi
                }
                start += len
            }
            len <<= 1
        }
    }
}
