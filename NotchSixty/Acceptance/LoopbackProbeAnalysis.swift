import Foundation

/// E22 S0b (`e22.bench-kit`): offline analysis of a loopback capture (a cable from an output to an input). Off the audio
/// thread: the capture callback only fills a ring, and these functions run on the samples afterwards. Nothing here
/// touches the engine, routing or arming.
///
/// The maths live in libn60core (E21 S15 part 3a, G93: `n60_measure_loopback_*` in `n60/measure.h`, which documents the
/// method): delay by normalised cross-correlation with a parabolic sub-sample refinement, sample and true peak (4x
/// oversampling, ITU-R BS.1770-4 annex 2), null depth after alignment, step events and clock drift. This type only
/// passes buffers across and converts the results.
enum LoopbackProbe {
    /// Deterministic white-noise probe at -12 dBFS peak with 5 ms fades (SplitMix64; no system randomness).
    static func stimulus(sampleRate: Double, seconds: Double, seed: UInt64 = N60_MEASURE_LOOPBACK_DEFAULT_SEED) -> [Float] {
        let count = Int(n60_measure_loopback_stimulus_frames(sampleRate, seconds))
        var out = [Float](repeating: 0, count: count)
        let status = out.withUnsafeMutableBufferPointer { n60_measure_loopback_stimulus(sampleRate, seed, $0.baseAddress, UInt64(count)) }
        return status == N60_MEASURE_OK ? out : []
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
        reference: [Float], referenceStart: Int = 0, length: Int = Int(N60_MEASURE_LOOPBACK_DEFAULT_LENGTH), captured: [Float],
        lags: ClosedRange<Int>, sampleRate: Double
    ) -> DelayEstimate? {
        guard lags.lowerBound >= 0, referenceStart >= 0, length > 0 else { return nil }
        var estimate = n60_measure_loopback_delay()
        let found = reference.withUnsafeBufferPointer { r in
            captured.withUnsafeBufferPointer { c in
                n60_measure_loopback_find_delay(
                    r.baseAddress, UInt64(r.count), UInt64(referenceStart), UInt64(length), c.baseAddress, UInt64(c.count),
                    UInt64(lags.lowerBound), UInt64(lags.upperBound), sampleRate, &estimate)
            }
        }
        guard found == 1 else { return nil }
        return DelayEstimate(samples: estimate.samples, seconds: estimate.seconds, correlation: estimate.correlation)
    }

    static func samplePeakDBFS(_ x: [Float]) -> Double {
        x.withUnsafeBufferPointer { n60_measure_loopback_sample_peak_dbfs($0.baseAddress, UInt64($0.count)) }
    }

    /// True peak by 4x oversampling. Never below the sample peak.
    static func truePeakDBFS(_ x: [Float]) -> Double {
        x.withUnsafeBufferPointer { n60_measure_loopback_true_peak_dbfs($0.baseAddress, UInt64($0.count)) }
    }

    /// Residual energy over reference energy, in dB, after aligning `captured` `delay` samples behind `reference`.
    /// With `fitGain` the capture is scaled by the least-squares gain first (a level offset is not a null failure).
    /// Floored at -200 dB so identical signals report a finite number.
    static func nullDepthDB(reference: [Float], captured: [Float], delay: Int, fitGain: Bool = false) -> Double? {
        guard delay >= 0 else { return nil }
        var depth = 0.0
        let ok = reference.withUnsafeBufferPointer { r in
            captured.withUnsafeBufferPointer { c in
                n60_measure_loopback_null_depth_db(
                    r.baseAddress, UInt64(r.count), c.baseAddress, UInt64(c.count), UInt64(delay), fitGain ? 1 : 0, &depth)
            }
        }
        return ok == 1 ? depth : nil
    }

    /// Indices where the aligned, gain-fitted residual jumps by more than `thresholdDBFS` between neighbouring
    /// samples (a click or a step from an edit, a switch or an arm). Adjacent indices collapse into one event.
    static func stepEvents(
        reference: [Float], captured: [Float], delay: Int, thresholdDBFS: Double = N60_MEASURE_LOOPBACK_DEFAULT_STEP_DBFS
    ) -> [Int] {
        guard delay >= 0 else { return [] }
        return reference.withUnsafeBufferPointer { r in
            captured.withUnsafeBufferPointer { c in
                let call = { (events: UnsafeMutablePointer<UInt64>?, capacity: Int) -> Int in
                    Int(n60_measure_loopback_step_events(
                        r.baseAddress, UInt64(r.count), c.baseAddress, UInt64(c.count), UInt64(delay), thresholdDBFS,
                        events, UInt64(capacity)))
                }
                let total = call(nil, 0)
                guard total > 0 else { return [] }
                var events = [UInt64](repeating: 0, count: total)
                _ = events.withUnsafeMutableBufferPointer { call($0.baseAddress, total) }
                return events.map { Int($0) }
            }
        }
    }

    /// Clock drift of the capture against the reference in parts per million (positive: the capture clock runs slow, so
    /// the delay grows).
    static func driftPPM(
        reference: [Float], captured: [Float], sampleRate: Double, window: Int = Int(N60_MEASURE_LOOPBACK_DEFAULT_WINDOW),
        searchSeconds: Double = N60_MEASURE_LOOPBACK_DEFAULT_SEARCH_SECONDS
    ) -> Double? {
        guard window > 0 else { return nil }
        var ppm = 0.0
        let ok = reference.withUnsafeBufferPointer { r in
            captured.withUnsafeBufferPointer { c in
                n60_measure_loopback_drift_ppm(
                    r.baseAddress, UInt64(r.count), c.baseAddress, UInt64(c.count), sampleRate, UInt64(window), searchSeconds, &ppm)
            }
        }
        return ok == 1 ? ppm : nil
    }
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

    /// Analyses `captured` against `reference` in the core (`n60_measure_loopback_analyse`). The delay is searched in
    /// `0...searchSeconds`; null depth, steps and drift use that delay. Nothing is hidden: a missing correlation leaves
    /// the delay-based fields nil.
    static func analyse(
        reference: [Float], captured: [Float], sampleRate: Double, expectedLatencySeconds: Double? = nil,
        searchSeconds: Double = N60_MEASURE_LOOPBACK_DEFAULT_SEARCH_SECONDS, fitGain: Bool = false, overrunFrames: UInt64 = 0
    ) -> LoopbackProbeReport {
        var core = n60_measure_loopback_report()
        let status = reference.withUnsafeBufferPointer { r in
            captured.withUnsafeBufferPointer { c in
                n60_measure_loopback_analyse(
                    r.baseAddress, UInt64(r.count), c.baseAddress, UInt64(c.count), sampleRate, searchSeconds,
                    fitGain ? 1 : 0, &core)
            }
        }
        let ok = status == N60_MEASURE_OK
        let latencyMs: Double? = ok && core.hasLatency != 0 ? core.latencyMs : nil
        let expectedMs = expectedLatencySeconds.map { $0 * 1_000 }
        return LoopbackProbeReport(
            sampleRate: sampleRate, frames: captured.count, latencyMs: latencyMs, expectedLatencyMs: expectedMs,
            latencyErrorMs: latencyMs.flatMap { latency in expectedMs.map { latency - $0 } },
            samplePeakDBFS: ok ? core.samplePeakDbfs : LoopbackProbe.samplePeakDBFS(captured),
            truePeakDBFS: ok ? core.truePeakDbfs : LoopbackProbe.truePeakDBFS(captured),
            nullDepthDB: ok && core.hasNullDepth != 0 ? core.nullDepthDb : nil, stepCount: ok ? Int(core.stepCount) : 0,
            firstStepSeconds: ok && core.hasFirstStep != 0 ? core.firstStepSeconds : nil,
            driftPPM: ok && core.hasDrift != 0 ? core.driftPpm : nil, overrunFrames: overrunFrames)
    }
}
