import Foundation

/// E22 S0b (`e22.bench-kit`): offline analysis of a loopback capture (a cable from an output to an input). Pure,
/// deterministic and off the audio thread: the capture callback only fills a ring, and these functions run on the
/// samples afterwards. Nothing here touches the engine, routing or arming.
///
/// Method: delay by cross-correlation of a reference segment against the capture with a parabolic peak refinement
/// (sub-sample); sample and true peak (4x oversampling with a Hann-windowed sinc, as in ITU-R BS.1770-4 annex 2);
/// null depth as the residual-to-reference energy ratio after alignment; steps as jumps of the aligned residual above
/// a dBFS threshold; clock drift as the change of delay between a start window and an end window.
enum LoopbackProbe {
    /// Deterministic white-noise probe at -12 dBFS peak with 5 ms fades, so every run and every rate sees the same
    /// signal shape (SplitMix64; no system randomness).
    static func stimulus(sampleRate: Double, seconds: Double, seed: UInt64 = 0x9E37_79B9_7F4A_7C15) -> [Float] {
        let count = max(0, Int((sampleRate * seconds).rounded()))
        var state = seed
        let fade = max(1, Int(sampleRate * 0.005))
        let peak = Float(0.251_188_64)  // -12 dBFS
        var out = [Float](repeating: 0, count: count)
        for i in 0..<count {
            // SplitMix64: streams from different seeds are uncorrelated (a bare LCG's are not).
            state = state &+ 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            z ^= z >> 31
            let unit = Float(Int32(truncatingIfNeeded: z >> 32)) / Float(Int32.max)
            var gain: Float = 1
            if i < fade { gain = Float(i) / Float(fade) }
            if count - 1 - i < fade { gain = min(gain, Float(count - 1 - i) / Float(fade)) }
            out[i] = unit * peak * gain
        }
        return out
    }

    struct DelayEstimate: Equatable {
        /// Lag of the capture behind the reference, in samples (fractional).
        var samples: Double
        var seconds: Double
        /// Normalised correlation at the peak, 0...1. Below 0.3 no delay is reported.
        var correlation: Double
    }

    /// Delay of `captured` behind `reference`, searched over `lags` (delays in samples, at least 0). The reference
    /// segment `referenceStart ..< referenceStart + length` is slid over the capture. Returns nil when the peak is weak.
    static func delay(
        reference: [Float], referenceStart: Int = 0, length: Int = 16_384, captured: [Float],
        lags: ClosedRange<Int>, sampleRate: Double
    ) -> DelayEstimate? {
        guard sampleRate > 0, lags.lowerBound >= 0, referenceStart >= 0, referenceStart < reference.count else { return nil }
        let m = min(length, reference.count - referenceStart)
        guard m >= 16 else { return nil }
        let lagCount = lags.count
        let base = referenceStart + lags.lowerBound
        let needed = referenceStart + lags.upperBound + m
        guard captured.count >= needed else { return nil }
        let segment = Array(reference[referenceStart..<(referenceStart + m)])
        let window = Array(captured[base..<needed])
        // Cross-correlation corr[k] = sum_j window[k + j] segment[j], as the full convolution with the reversed
        // segment read from index m - 1 (libn60core, E21 S14 part 2 G78).
        let full = MeasurementCore.convolve(window, Array(segment.reversed()))
        guard full.count >= m - 1 + lagCount else { return nil }
        let corr = Array(full[(m - 1)..<(m - 1 + lagCount)])

        var segmentEnergy = 0.0
        for s in segment { segmentEnergy += Double(s) * Double(s) }
        guard segmentEnergy > 0 else { return nil }
        // Running window energy of the capture for normalisation.
        var prefix = [Double](repeating: 0, count: window.count + 1)
        for i in 0..<window.count { prefix[i + 1] = prefix[i] + Double(window[i]) * Double(window[i]) }
        var bestIndex = -1
        var bestScore = 0.0
        for k in 0..<lagCount {
            let e = prefix[k + m] - prefix[k]
            guard e > 0 else { continue }
            let score = Double(corr[k]) / (segmentEnergy * e).squareRoot()
            if score > bestScore { bestScore = score; bestIndex = k }
        }
        guard bestIndex >= 0, bestScore >= 0.3 else { return nil }
        var fractional = 0.0
        if bestIndex > 0, bestIndex < lagCount - 1 {
            let a = Double(corr[bestIndex - 1]), b = Double(corr[bestIndex]), c = Double(corr[bestIndex + 1])
            let denominator = a - 2 * b + c
            if denominator < 0 { fractional = 0.5 * (a - c) / denominator }
        }
        let samples = Double(lags.lowerBound + bestIndex) + fractional  // delay, not capture index
        return DelayEstimate(samples: samples, seconds: samples / sampleRate, correlation: bestScore)
    }

    static func samplePeakDBFS(_ x: [Float]) -> Double {
        var peak: Float = 0
        for v in x { peak = max(peak, abs(v)) }
        return toDB(Double(peak))
    }

    /// True peak by 4x oversampling (32-tap Hann-windowed sinc per phase). Never below the sample peak.
    static func truePeakDBFS(_ x: [Float]) -> Double {
        let half = 16
        var phases: [[Double]] = []
        for phase in 1...3 {
            let offset = Double(phase) / 4
            var taps = [Double](repeating: 0, count: 2 * half)
            for j in 0..<(2 * half) {
                let t = Double(j - half + 1) - offset  // distance from the interpolated point
                let sinc = t == 0 ? 1 : sin(Double.pi * t) / (Double.pi * t)
                let hann = 0.5 * (1 + cos(Double.pi * t / Double(half)))
                taps[j] = sinc * hann
            }
            phases.append(taps)
        }
        var peak = 0.0
        for v in x { peak = max(peak, abs(Double(v))) }
        guard x.count > 2 * half else { return toDB(peak) }
        for n in (half - 1)..<(x.count - half) {
            for taps in phases {
                var acc = 0.0
                for j in 0..<(2 * half) { acc += taps[j] * Double(x[n - half + 1 + j]) }
                peak = max(peak, abs(acc))
            }
        }
        return toDB(peak)
    }

    /// Residual energy over reference energy, in dB, after aligning `captured` `delay` samples behind `reference`.
    /// With `fitGain` the capture is scaled by the least-squares gain first (a level offset is not a null failure).
    /// Floored at -200 dB so identical signals report a finite number.
    static func nullDepthDB(reference: [Float], captured: [Float], delay: Int, fitGain: Bool = false) -> Double? {
        guard delay >= 0, captured.count > delay else { return nil }
        let n = min(reference.count, captured.count - delay)
        guard n > 0 else { return nil }
        var cross = 0.0, capEnergy = 0.0, refEnergy = 0.0
        for i in 0..<n {
            let r = Double(reference[i]), c = Double(captured[i + delay])
            cross += r * c; capEnergy += c * c; refEnergy += r * r
        }
        guard refEnergy > 0 else { return nil }
        let gain = fitGain && capEnergy > 0 ? cross / capEnergy : 1
        var residual = 0.0
        for i in 0..<n {
            let d = Double(reference[i]) - gain * Double(captured[i + delay])
            residual += d * d
        }
        return max(-200, 10 * log10(max(residual / refEnergy, 1e-30)))
    }

    /// Indices where the aligned, gain-fitted residual jumps by more than `thresholdDBFS` between neighbouring
    /// samples (a click or a step from an edit, a switch or an arm). Adjacent indices collapse into one event.
    static func stepEvents(reference: [Float], captured: [Float], delay: Int, thresholdDBFS: Double = -60) -> [Int] {
        guard delay >= 0, captured.count > delay else { return [] }
        let n = min(reference.count, captured.count - delay)
        guard n > 1 else { return [] }
        var cross = 0.0, capEnergy = 0.0
        for i in 0..<n { cross += Double(reference[i]) * Double(captured[i + delay]); capEnergy += Double(captured[i + delay]) * Double(captured[i + delay]) }
        let gain = capEnergy > 0 ? cross / capEnergy : 1
        let limit = pow(10, thresholdDBFS / 20)
        var events: [Int] = []
        var previous = Double(reference[0]) - gain * Double(captured[delay])
        var last = -2
        for i in 1..<n {
            let r = Double(reference[i]) - gain * Double(captured[i + delay])
            if abs(r - previous) > limit {
                if i != last + 1 { events.append(i) }
                last = i
            }
            previous = r
        }
        return events
    }

    /// Clock drift of the capture against the reference in parts per million: the change of delay between a window at
    /// the start and one at the end of the run, divided by the run length. Positive: the capture clock runs slow, so
    /// the delay grows.
    static func driftPPM(
        reference: [Float], captured: [Float], sampleRate: Double, window: Int = 8_192, searchSeconds: Double = 0.25
    ) -> Double? {
        guard reference.count >= 4 * window, captured.count >= 4 * window else { return nil }
        let search = Int(sampleRate * searchSeconds)
        guard let first = delay(reference: reference, referenceStart: window, length: window, captured: captured,
                                lags: 0...search, sampleRate: sampleRate) else { return nil }
        let endStart = reference.count - 2 * window
        let expected = Int(first.samples.rounded())
        let slack = max(64, Int(sampleRate * 0.01))
        let lower = max(0, expected - slack)
        let upper = min(captured.count - window - endStart, expected + slack)  // delay: endStart + d + window <= count
        guard upper >= lower, let last = delay(reference: reference, referenceStart: endStart, length: window,
                                               captured: captured, lags: lower...upper, sampleRate: sampleRate)
        else { return nil }
        let span = Double(endStart - window)
        return (last.samples - first.samples) / span * 1_000_000
    }

    static func toDB(_ linear: Double) -> Double { linear > 0 ? max(-200, 20 * log10(linear)) : -200 }
}

/// One loopback run, as recorded next to a bench result.
struct LoopbackProbeReport: Codable, Equatable {
    var sampleRate: Double
    var frames: Int
    var latencyMs: Double?
    /// Reported latency to compare against, when the owner supplies it (device reading plus processing latency).
    var expectedLatencyMs: Double?
    var latencyErrorMs: Double?
    var samplePeakDBFS: Double
    var truePeakDBFS: Double
    var nullDepthDB: Double?
    var stepCount: Int
    var firstStepSeconds: Double?
    var driftPPM: Double?
    var overrunFrames: UInt64

    var summary: String {
        var parts = ["\(frames) frames at \(sampleRate / 1_000) kHz"]
        if let latencyMs { parts.append(String(format: "latency %.3f ms", latencyMs)) }
        if let latencyErrorMs { parts.append(String(format: "vs reported %+.3f ms", latencyErrorMs)) }
        parts.append(String(format: "peak %.1f dBFS, true peak %.1f dBFS", samplePeakDBFS, truePeakDBFS))
        if let nullDepthDB { parts.append(String(format: "null %.1f dB", nullDepthDB)) }
        parts.append("\(stepCount) steps")
        if let driftPPM { parts.append(String(format: "drift %+.2f ppm", driftPPM)) }
        if overrunFrames > 0 { parts.append("\(overrunFrames) frames overrun: capture is not trustworthy") }
        return parts.joined(separator: "; ")
    }

    /// Analyses `captured` against `reference`. The delay is searched in `0...searchSeconds`; null depth, steps and
    /// drift use that delay. Nothing is hidden: a missing correlation leaves the delay-based fields nil.
    static func analyse(
        reference: [Float], captured: [Float], sampleRate: Double, expectedLatencySeconds: Double? = nil,
        searchSeconds: Double = 0.25, fitGain: Bool = false, overrunFrames: UInt64 = 0
    ) -> LoopbackProbeReport {
        let skip = min(reference.count / 4, Int(sampleRate * 0.01))
        let length = min(16_384, reference.count - skip)
        let search = min(Int(sampleRate * searchSeconds), captured.count - skip - length)
        let estimate = search >= 0
            ? LoopbackProbe.delay(reference: reference, referenceStart: skip, length: length, captured: captured,
                                  lags: 0...search, sampleRate: sampleRate)
            : nil
        let lag = estimate?.samples
        var report = LoopbackProbeReport(
            sampleRate: sampleRate, frames: captured.count, latencyMs: lag.map { $0 / sampleRate * 1_000 },
            expectedLatencyMs: expectedLatencySeconds.map { $0 * 1_000 }, latencyErrorMs: nil,
            samplePeakDBFS: LoopbackProbe.samplePeakDBFS(captured), truePeakDBFS: LoopbackProbe.truePeakDBFS(captured),
            nullDepthDB: nil, stepCount: 0, firstStepSeconds: nil, driftPPM: nil, overrunFrames: overrunFrames)
        if let latency = report.latencyMs, let expected = report.expectedLatencyMs { report.latencyErrorMs = latency - expected }
        if let lag {
            let d = max(0, Int(lag.rounded()))
            report.nullDepthDB = LoopbackProbe.nullDepthDB(reference: reference, captured: captured, delay: d, fitGain: fitGain)
            let steps = LoopbackProbe.stepEvents(reference: reference, captured: captured, delay: d)
            report.stepCount = steps.count
            report.firstStepSeconds = steps.first.map { Double($0) / sampleRate }
            report.driftPPM = LoopbackProbe.driftPPM(reference: reference, captured: captured, sampleRate: sampleRate)
        }
        return report
    }
}
