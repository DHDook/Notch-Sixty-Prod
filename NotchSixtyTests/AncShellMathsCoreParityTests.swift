import XCTest
@testable import NotchSixty

/// E21 S15 part 3l (G117, G123): the Quiet Zone, feed-forward and protection shell maths moved to the core
/// (anc_design ABI v4). Each test keeps the old Swift as a private reference and checks the core against it at the
/// standard rates. Measurement and design maths only: nothing here arms, plays or enables a live ANC path.
final class AncShellMathsCoreParityTests: XCTestCase {
    private let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    private func assertClose(_ a: [Double], _ b: [Double], tolerance: Double = 1e-12, _ message: String,
                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(a.count, b.count, "\(message): count", file: file, line: line)
        for (x, y) in zip(a, b) {
            if x.isNaN || y.isNaN {
                XCTAssertTrue(x.isNaN && y.isNaN, "\(message): \(x) vs \(y)", file: file, line: line)
                continue
            }
            if x == y { continue }
            XCTAssertLessThanOrEqual(abs(x - y), tolerance * max(1, abs(y)), "\(message): \(x) vs \(y)",
                                     file: file, line: line)
        }
    }

    private func assertClose(_ a: [Float], _ b: [Float], tolerance: Double = 1e-6, _ message: String,
                             file: StaticString = #filePath, line: UInt = #line) {
        assertClose(a.map(Double.init), b.map(Double.init), tolerance: tolerance, message, file: file, line: line)
    }

    /// Deterministic noise in [-1, 1).
    private func noise(_ count: Int, seed: UInt32) -> [Float] {
        var state = seed
        return (0..<count).map { _ in
            state = state &* 1_664_525 &+ 1_013_904_223
            return Float(Int32(bitPattern: state) >> 8) / Float(1 << 23)
        }
    }

    /// A decaying two-tone impulse with a direct arrival at `arrival` frames.
    private func impulse(rate: Double, frames: Int, arrival: Int, scale: Double = 1) -> [Float] {
        (0..<frames).map { n in
            guard n >= arrival else { return 0 }
            let t = Double(n - arrival) / rate
            return Float(scale * (exp(-t * 40) * (0.7 * sin(2 * .pi * 60 * t) + 0.3 * sin(2 * .pi * 1_100 * t))
                                  + (n == arrival ? 0.5 : 0)))
        }
    }

    // MARK: Impulse responses and the echo model

    private func referenceResponse(_ impulse: [Float], _ hz: Double, _ sampleRate: Double) -> (Double, Double) {
        let step = -2 * Double.pi * hz / sampleRate
        var re = 0.0, im = 0.0
        var pr = 1.0, pi = 0.0
        let (sr, si) = (cos(step), sin(step))
        for (n, value) in impulse.enumerated() {
            re += Double(value) * pr
            im += Double(value) * pi
            if n % 4_096 == 4_095 {
                let angle = step * Double(n + 1)
                (pr, pi) = (cos(angle), sin(angle))
            } else {
                (pr, pi) = (pr * sr - pi * si, pr * si + pi * sr)
            }
        }
        return (re, im)
    }

    func testImpulseResponseMatchesSwift() {
        for rate in rates {
            let h = impulse(rate: rate, frames: 9_000, arrival: 37)
            for hz in [25.0, 63, 150, 1_000] {
                let ref = referenceResponse(h, hz, rate)
                let core = n60_anc_impulse_response_at(h, UInt32(h.count), hz, rate)
                assertClose([core.re, core.im], [ref.0, ref.1], "response \(rate) \(hz)")
            }
        }
    }

    private struct EchoSide { var bulk: Int; var taps: [Float]; var bound: [Float]; var coherence: Double; var deviation: Double }

    private func referenceSide(_ decimated: [[Float]], fd: Double) -> EchoSide? {
        let length = decimated.map(\.count).min() ?? 0
        guard length > 0 else { return nil }
        let n = Double(decimated.count)
        let mean = (0..<length).map { t in Float(decimated.reduce(0.0) { $0 + Double($1[t]) } / n) }
        let peak = mean.reduce(Float(0)) { max($0, abs($1)) }
        guard peak > 0, let onset = mean.firstIndex(where: { abs($0) >= FeedForwardEchoModel.onsetFraction * peak })
        else { return nil }
        let margin = Int((FeedForwardEchoModel.onsetMarginSeconds * fd).rounded())
        let bulk = max(onset - margin, 0)
        guard bulk <= FeedForwardEchoModel.maximumBulkDelay else { return nil }
        let tail = mean.lastIndex(where: { abs($0) >= FeedForwardEchoModel.tailFraction * peak }) ?? onset
        let end = min(tail + 1, bulk + FeedForwardEchoModel.maximumTaps, length)
        let range = bulk..<max(end, bulk + 1)
        func sigma(_ h: [Float]) -> Double {
            let window = onset >= 8 ? Array(h[0..<(onset - 1)]) : Array(h[(length * 3 / 4)..<length])
            guard !window.isEmpty else { return 0 }
            return (window.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(window.count)).squareRoot()
        }
        let sigmaMax = decimated.count > 1 ? decimated.map(sigma).max() ?? 0 : 0
        var bound = [Float](), taps = [Float]()
        var deviation = 0.0, magnitude = 0.0
        for t in range {
            let m = Double(mean[t])
            let d = decimated.map { abs(Double($0[t]) - m) }.max() ?? 0
            taps.append(mean[t])
            bound.append(decimated.count > 1 ? Float(d + FeedForwardEchoModel.sigmaMultiplier * sigmaMax) : 0)
            deviation += d
            magnitude += abs(m)
        }
        var perBand: [(energy: Double, value: Double)] = []
        for f in QuietZoneFeedForwardSurveyGrid.frequenciesHz {
            let h = decimated.map { referenceResponse($0, f, fd) }
            let sumRe = h.reduce(0.0) { $0 + $1.0 }, sumIm = h.reduce(0.0) { $0 + $1.1 }
            let energy = h.reduce(0.0) { $0 + $1.0 * $1.0 + $1.1 * $1.1 }
            perBand.append((energy, energy > 0 ? (sumRe * sumRe + sumIm * sumIm) / (Double(h.count) * energy) : 0))
        }
        let top = perBand.map(\.energy).max() ?? 0
        let coherence = perBand.filter { $0.energy > 1.0e-6 * top }.map(\.value).min() ?? 0
        return EchoSide(bulk: bulk, taps: taps, bound: bound, coherence: decimated.count > 1 ? coherence : 1,
                        deviation: decimated.count > 1 ? deviation / max(magnitude, 1.0e-9) : 0)
    }

    func testEchoSideMatchesSwift() {
        for (index, rate) in rates.enumerated() {
            let fd = rate / Double(max(1, Int(rate / 2_000)))
            let repeats = (0..<3).map { r -> [Float] in
                let h = impulse(rate: fd, frames: 300 + r, arrival: 20 + index, scale: 1 + 0.03 * Double(r))
                let n = noise(h.count, seed: UInt32(7 * r + index + 1))
                return zip(h, n).map { $0 + 0.002 * $1 }
            }
            guard let ref = referenceSide(repeats, fd: fd) else { return XCTFail("reference silent") }
            let flat = repeats.flatMap { $0 }, lengths = repeats.map { UInt32($0.count) }
            let margin = Int((FeedForwardEchoModel.onsetMarginSeconds * fd).rounded())
            var taps = [Float](repeating: 0, count: 512), bound = [Float](repeating: 0, count: 512)
            var out = n60_anc_echo_side_result()
            XCTAssertEqual(n60_anc_echo_side(flat, lengths, 3, FeedForwardEchoModel.onsetFraction,
                                             FeedForwardEchoModel.tailFraction, Int32(margin), 512, 512,
                                             FeedForwardEchoModel.sigmaMultiplier, &taps, &bound, &out),
                           N60_ANC_DESIGN_OK)
            XCTAssertEqual(Int(out.bulkDelay), ref.bulk, "bulk \(rate)")
            let count = Int(out.tapCount)
            assertClose(Array(taps[0..<count]), ref.taps, tolerance: 0, "taps \(rate)")
            assertClose(Array(bound[0..<count]), ref.bound, tolerance: 0, "bound \(rate)")
            assertClose([out.deviation], [ref.deviation], "deviation \(rate)")
            let grid = QuietZoneFeedForwardSurveyGrid.frequenciesHz
            assertClose([n60_anc_repeat_coherence(flat, lengths, 3, grid, UInt32(grid.count), fd)], [ref.coherence],
                        "coherence \(rate)")
        }
    }

    func testEchoResampleMatchesSwift() {
        for rate in rates {
            let taps = impulse(rate: 2_000, frames: 120, arrival: 3)
            let ratio = 2_000 / (rate / Double(max(1, Int(rate / 1_990))))
            let count = min(FeedForwardEchoModel.maximumTaps, max(1, Int((Double(taps.count) / ratio).rounded())))
            let half = 8.0
            var ref = [Float](repeating: 0, count: count)
            for j in 0..<count {
                let position = Double(j) * ratio
                let lo = max(0, Int((position - half).rounded(.up)))
                let hi = min(taps.count - 1, Int((position + half).rounded(.down)))
                guard lo <= hi else { continue }
                var sum = 0.0
                for k in lo...hi {
                    let x = position - Double(k)
                    let sinc = x == 0 ? 1.0 : sin(Double.pi * x) / (Double.pi * x)
                    let window = 0.5 * (1 + cos(Double.pi * x / half))
                    sum += Double(taps[k]) * sinc * window
                }
                ref[j] = Float(sum * ratio)
            }
            XCTAssertEqual(Int(n60_anc_echo_resample_count(UInt32(taps.count), ratio, 512)), count)
            var out = [Float](repeating: 0, count: count)
            n60_anc_echo_resample(taps, UInt32(taps.count), ratio, &out, UInt32(count))
            assertClose(out, ref, tolerance: 0, "resample \(rate)")
        }
    }

    // MARK: Clock fit, probe and loopback

    func testLineFitAndDriftMatchSwift() {
        for rate in rates {
            let indices = (0..<24).map { 5_000 + Double($0) * 512 }
            let seconds = indices.enumerated().map { 3.25 + ($1 - 5_000) / (rate * 1.00003) + 1e-6 * sin(Double($0)) }
            let i0 = indices[0], t0 = seconds[0], n = Double(indices.count)
            var sx = 0.0, sy = 0.0, sxx = 0.0, sxy = 0.0
            for k in indices.indices {
                let x = indices[k] - i0, y = seconds[k] - t0
                sx += x; sy += y; sxx += x * x; sxy += x * y
            }
            let slope = (n * sxy - sx * sy) / (n * sxx - sx * sx)
            let intercept = (sy - slope * sx) / n
            var worst = 0.0
            for k in indices.indices {
                worst = max(worst, abs(seconds[k] - t0 - (intercept + slope * (indices[k] - i0))))
            }
            var s = 0.0, c = 0.0, w = 0.0
            XCTAssertEqual(n60_anc_line_fit(indices, seconds, UInt32(indices.count), &s, &c, &w), N60_ANC_DESIGN_OK)
            assertClose([s, c, w], [slope, intercept, worst], "line \(rate)")
            let micSlope = 1 / (rate * 0.99998)
            let refDrift = ((1 / slope) / (1 / micSlope) / (rate / rate) - 1) * 1.0e6
            assertClose([n60_anc_clock_drift_ppm(slope, micSlope, rate, rate)], [refDrift], tolerance: 1e-9, "drift")
        }
    }

    func testProbeOnsetMatchesSwift() {
        for (index, rate) in rates.enumerated() {
            let probe = noise(256, seed: 11).map { 0.5 * $0 }
            var recorded = noise(900, seed: UInt32(20 + index)).map { 0.002 * $0 }
            let offset = 200 + index * 7
            for i in probe.indices { recorded[offset + i] += probe[i] * 0.8 }
            for i in probe.indices where offset + 300 + i < recorded.count { recorded[offset + 300 + i] += probe[i] * 0.9 }
            let probeMean = probe.reduce(0.0) { $0 + Double($1) } / Double(probe.count)
            let reference = probe.map { Double($0) - probeMean }
            let referencePower = reference.reduce(0.0) { $0 + $1 * $1 }
            var scores: [Double] = []
            var bestScore = 0.0
            for o in 0...(recorded.count - probe.count) {
                var dot = 0.0, samplePower = 0.0, sampleMean = 0.0
                for i in reference.indices { sampleMean += Double(recorded[o + i]) }
                sampleMean /= Double(reference.count)
                for i in reference.indices {
                    let y = Double(recorded[o + i]) - sampleMean
                    dot += reference[i] * y
                    samplePower += y * y
                }
                let score = abs(dot) / sqrt(max(referencePower * samplePower, 1.0e-20))
                scores.append(score)
                bestScore = max(bestScore, score)
            }
            let threshold = max(0.8, bestScore * 0.90)
            let onset = scores.firstIndex(where: { $0 >= threshold })!
            let eventRMS = sqrt(recorded[onset..<(onset + probe.count)].reduce(0.0) { $0 + Double($1) * Double($1) }
                                / Double(probe.count))
            let before = recorded[0..<onset]
            let preNoise = sqrt(before.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(before.count))
            let snr = 20 * log10(eventRMS / max(preNoise, 1.0e-8))
            var out = n60_anc_probe_result()
            XCTAssertEqual(n60_anc_probe_onset(probe, UInt32(probe.count), recorded, UInt32(recorded.count), 0.8, &out),
                           N60_ANC_DESIGN_OK)
            XCTAssertEqual(Int(out.onset), onset, "onset \(rate)")
            assertClose([out.bestScore, out.snrDB], [bestScore, snr], "probe \(rate)")
        }
    }

    func testLoopbackCorrelationMatchesSwift() {
        for (index, rate) in rates.enumerated() {
            let stimulus = noise(200, seed: 3)
            var recorded = noise(1_000, seed: UInt32(40 + index)).map { 0.003 * $0 }
            let offset = 150 + index * 11
            for i in stimulus.indices { recorded[offset + i] += 0.6 * stimulus[i] }
            for i in stimulus.indices where offset + 450 + i < recorded.count { recorded[offset + 450 + i] += 0.2 * stimulus[i] }
            let x = stimulus.map(Double.init)
            let n = x.count
            let mean = x.reduce(0, +) / Double(n)
            let centered = x.map { $0 - mean }
            let energy = centered.reduce(0) { $0 + $1 * $1 }
            var bestIndex = -1, bestScore = 0.0, secondBest = 0.0
            for o in 0...(recorded.count - n) {
                var yMean = 0.0
                for i in 0..<n { yMean += Double(recorded[o + i]) }
                yMean /= Double(n)
                var dot = 0.0, power = 0.0
                for i in 0..<n {
                    let y = Double(recorded[o + i]) - yMean
                    dot += centered[i] * y
                    power += y * y
                }
                let correlation = abs(dot) / sqrt(max(power * energy, 1.0e-20))
                if correlation > bestScore {
                    if bestIndex >= 0 && abs(o - bestIndex) >= n { secondBest = max(secondBest, bestScore) }
                    bestScore = correlation
                    bestIndex = o
                } else if bestIndex >= 0 && abs(o - bestIndex) >= n {
                    secondBest = max(secondBest, correlation)
                }
            }
            let prefix = recorded[0..<bestIndex]
            let noisePower = prefix.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(prefix.count)
            let signalPower = recorded[bestIndex..<(bestIndex + n)].reduce(0.0) { $0 + Double($1) * Double($1) } / Double(n)
            let snr = 10 * log10(signalPower / max(noisePower, 1.0e-15))
            var out = n60_anc_loopback_result()
            XCTAssertEqual(n60_anc_loopback_correlate(stimulus, UInt32(n), recorded, UInt32(recorded.count), &out),
                           N60_ANC_DESIGN_OK)
            XCTAssertEqual(Int(out.bestIndex), bestIndex, "index \(rate)")
            assertClose([out.bestScore, out.secondScore, out.snrDB], [bestScore, secondBest, snr], "loopback \(rate)")
        }
        var delays = [3.0, 1.0, 2.5, 9.0, 2.0]
        let sorted = delays.sorted(), median = sorted[sorted.count / 2]
        let variation = delays.reduce(0.0) { max($0, abs($1 - median)) }
        var spread = 0.0
        let coreMedian = n60_anc_upper_median_spread(&delays, UInt32(delays.count), &spread)
        assertClose([coreMedian, spread], [median, variation], "median spread")
    }

    // MARK: Combined path bands and the splitter verifier

    private func referenceBands(_ h: [Float], _ sampleRate: Double) -> [(gain: Double, delay: Double?)] {
        let centers = CombinedPathBandAnalyzer.centersHz, per = CombinedPathBandAnalyzer.frequenciesPerBand
        let edge = pow(2.0, 1.0 / 6.0)
        var bands: [(gain: Double, delay: Double?)] = [], energies: [Double] = [], delays: [Double] = []
        for center in centers {
            let low = center / edge, high = center * edge
            var weightSum = 0.0, weightedDelay = 0.0, magSum = 0.0
            for k in 0..<per {
                let f = low + (high - low) * Double(k) / Double(per - 1)
                let w = 2.0 * Double.pi * f / sampleRate
                let cw = cos(w), sw = -sin(w)
                var cr = 1.0, ci = 0.0
                var a = (re: 0.0, im: 0.0), b = (re: 0.0, im: 0.0)
                for n in 0..<h.count {
                    let x = Double(h[n])
                    a.re += x * cr; a.im += x * ci
                    let y = x * Double(n)
                    b.re += y * cr; b.im += y * ci
                    let nr = cr * cw - ci * sw
                    ci = cr * sw + ci * cw
                    cr = nr
                    if n & 0x3FFF == 0x3FFF {
                        let m = (cr * cr + ci * ci).squareRoot()
                        cr /= m; ci /= m
                    }
                }
                let power = a.re * a.re + a.im * a.im
                guard power > 0 else { continue }
                let tau = (b.re * a.re + b.im * a.im) / power / sampleRate
                weightSum += power
                weightedDelay += power * tau
                magSum += power.squareRoot()
            }
            energies.append(weightSum / Double(per))
            delays.append(weightSum > 0 ? weightedDelay / weightSum : 0)
            bands.append((magSum / Double(per), nil))
        }
        guard let peak = energies.max(), peak > 0 else { return bands }
        let floor = peak * pow(10.0, CombinedPathBandAnalyzer.silenceFloorDB / 10.0)
        for i in bands.indices where energies[i] >= floor { bands[i].delay = delays[i] }
        return bands
    }

    func testCombinedPathBandsMatchSwift() {
        for rate in rates {
            let h = impulse(rate: rate, frames: Int(rate * 0.05), arrival: Int(rate * 0.002))
            let ref = referenceBands(h, rate)
            let core = CombinedPathBandAnalyzer.analyze(impulseResponse: h, sampleRate: rate)
            XCTAssertEqual(core.count, ref.count, "count \(rate)")
            assertClose(core.map(\.gain), ref.map(\.gain), tolerance: 1e-10, "gain \(rate)")
            assertClose(core.map { $0.delaySeconds ?? .nan }, ref.map { $0.delay ?? .nan }, tolerance: 1e-10,
                        "delay \(rate)")
        }
    }

    private func hannDFT(_ x: [Float], _ f: Double, _ fs: Double) -> (re: Double, im: Double) {
        var re = 0.0, im = 0.0
        let w0 = 2 * Double.pi * f / fs
        let n = Double(x.count)
        for (i, v) in x.enumerated() where v != 0 {
            let win = 0.5 - 0.5 * cos(2 * Double.pi * (Double(i) + 0.5) / n)
            let ph = w0 * Double(i)
            re += win * Double(v) * cos(ph)
            im -= win * Double(v) * sin(ph)
        }
        return (re, im)
    }

    func testSplitterVerifierMathsMatchSwift() {
        for rate in rates {
            let factor = max(1, Int(rate / 2_000))
            let x = noise(factor * 400 + 3, seed: 5)
            let count = x.count / factor
            var ref = [Float](repeating: 0, count: count)
            for i in 0..<count {
                var sum = 0.0
                for k in 0..<factor { sum += Double(x[i * factor + k]) }
                ref[i] = Float(sum / Double(factor))
            }
            var dec = [Float](repeating: 0, count: count)
            XCTAssertEqual(Int(n60_anc_boxcar_decimate(x, UInt32(x.count), UInt32(factor), &dec)), count)
            assertClose(dec, ref, tolerance: 0, "decimate \(rate)")

            let fs = rate / Double(factor)
            let dry = Array(dec.prefix(400))
            let wet = (0..<dry.count).map { $0 >= 3 ? 0.7 * dry[$0 - 3] - 0.1 * dry[$0 - 2] : 0 }
            let low = 70.0, high = 90.0, per = CombinedPathBandAnalyzer.frequenciesPerBand
            let freqs = (0..<per).map { low + (high - low) * Double($0) / Double(per - 1) }
            var h: [(re: Double, im: Double)] = []
            for f in freqs {
                let a = hannDFT(dry, f, fs), b = hannDFT(wet, f, fs)
                let den = a.re * a.re + a.im * a.im
                h.append(((b.re * a.re + b.im * a.im) / den, (b.im * a.re - b.re * a.im) / den))
            }
            let mean = h.map { ($0.re * $0.re + $0.im * $0.im).squareRoot() }.reduce(0, +) / Double(h.count)
            var weighted = 0.0, weights = 0.0
            for k in 1..<h.count {
                let a = h[k - 1], b = h[k]
                let rel = (re: b.re * a.re + b.im * a.im, im: b.im * a.re - b.re * a.im)
                let dphi = atan2(rel.im, rel.re)
                let power = (a.re * a.re + a.im * a.im) + (b.re * b.re + b.im * b.im)
                weighted += power * (-dphi / (2 * Double.pi * (freqs[k] - freqs[k - 1])))
                weights += power
            }
            var gain = 0.0, delay = 0.0
            XCTAssertEqual(n60_anc_band_transfer(dry, wet, UInt32(dry.count), low, high, fs, &gain, &delay),
                           N60_ANC_DESIGN_OK)
            assertClose([gain, delay], [mean, weighted / weights], tolerance: 1e-10, "transfer \(rate)")
            let d = hannDFT(dry, (low + high) / 2, fs)
            assertClose([n60_anc_hann_power(dry, UInt32(dry.count), (low + high) / 2, fs)], [d.re * d.re + d.im * d.im],
                        tolerance: 1e-10, "hann power \(rate)")
        }
    }

    func testLogSweepMatchesSwift() {
        for rate in rates {
            let sweepSeconds = 0.25, tailSeconds = 0.05, fadeSeconds = 0.01, peak = 0.5, start = 15.0, end = 640.0
            let n = Int(sweepSeconds * rate), total = n + Int(tailSeconds * rate)
            let k = log(end / start)
            var ref = [Float](repeating: 0, count: total)
            for i in 0..<n {
                let t = Double(i) / rate
                let phase = 2 * Double.pi * start * sweepSeconds / k * (exp(t / sweepSeconds * k) - 1)
                let fade = min(1, Double(i) / (fadeSeconds * rate), Double(n - i) / (fadeSeconds * rate))
                ref[i] = Float(peak * fade * sin(phase))
            }
            XCTAssertEqual(Int(n60_anc_log_sweep_length(rate, sweepSeconds, tailSeconds)), total)
            var out = [Float](repeating: 1, count: total)
            n60_anc_log_sweep(rate, start, end, sweepSeconds, fadeSeconds, peak, &out, UInt32(total))
            assertClose(out, ref, tolerance: 0, "sweep \(rate)")
        }
    }

    // MARK: Plant, survey and head position

    func testGramConditionMatchesSwift() {
        for rate in rates {
            let count = 4
            let left = (0..<count).map { ActiveQuietZoneComplex(real: cos(Double($0) + rate / 1e5), imaginary: 0.3 * Double($0)) }
            let right = (0..<count).map { ActiveQuietZoneComplex(real: 0.5 + 0.1 * Double($0), imaginary: sin(Double($0))) }
            var a = 0.0, d = 0.0, b = ActiveQuietZoneComplex.zero
            for i in 0..<count {
                a += left[i].magnitude * left[i].magnitude
                d += right[i].magnitude * right[i].magnitude
                b = b + left[i].conjugate * right[i]
            }
            let trace = a + d, det = a * d - b.magnitude * b.magnitude
            let root = max(trace * trace - 4 * det, 0).squareRoot()
            let largest = (trace + root) / 2
            let ref = 10 * log10(largest / (det / largest))
            let core = n60_anc_bass_condition_gram_db(left.map(\.core), right.map(\.core), UInt32(count))
            assertClose([core], [ref], tolerance: 1e-10, "gram \(rate)")
        }
    }

    func testNoiseFloorsAndHeadWeightsMatchSwift() {
        let f = [25.0, 31.5, 40, 50, 63, 80, 100, 125, 160]
        let means = [-40.0, -38, -45, -20, -41, -44, -39, -50, -47]
        let ref = f.indices.map { e -> Double in
            let neighbours = f.indices.filter { f[$0] != f[e] && f[$0] >= f[e] / 2 && f[$0] <= f[e] * 2 }.map { means[$0] }.sorted()
            let floor = neighbours.isEmpty ? means[e] : neighbours[neighbours.count / 2]
            return min(floor, means[e])
        }
        var floors = [Double](repeating: 0, count: f.count)
        XCTAssertEqual(n60_anc_noise_floors(f, means, UInt32(f.count), &floors), N60_ANC_DESIGN_OK)
        assertClose(floors, ref, tolerance: 0, "floors")

        let positions: [(Double, Double, Double)] = [(0, 0, 0), (0.2, 0, 0), (0, 0.2, 0), (0.2, 0.2, 0.05), (1, 1, 1)]
        let flat = positions.flatMap { [$0.0, $0.1, $0.2] }
        for pose in [(0.05, 0.07, 0.01), (0.1, 0.1, 0.02), (0.0, 0.0, 0.0), (3.0, 3.0, 3.0)] {
            let ranked = positions.enumerated().map { (i, p) -> (Int, Double) in
                let dx = p.0 - pose.0, dy = p.1 - pose.1, dz = p.2 - pose.2
                return (i, (dx * dx + dy * dy + dz * dz).squareRoot())
            }.sorted { $0.1 < $1.1 }
            var expected: [(Int, Double)] = []
            if let nearest = ranked.first, nearest.1 <= 0.5 {
                if nearest.1 < 1.0e-6 {
                    expected = [(nearest.0, 1)]
                } else {
                    let used = ranked.prefix(3).filter { $0.1 <= 0.5 }
                    let raw = used.map { 1 / ($0.1 * $0.1) }
                    let total = raw.reduce(0, +)
                    expected = zip(used, raw).map { ($0.0, $1 / total) }
                }
            }
            var indices = [UInt32](repeating: 0, count: 3), weights = [Double](repeating: 0, count: 3)
            let used = Int(n60_anc_head_weights(flat, UInt32(positions.count), pose.0, pose.1, pose.2, 0.5, 3,
                                                &indices, &weights))
            XCTAssertEqual(used, expected.count, "used \(pose)")
            XCTAssertEqual(indices.prefix(used).map(Int.init), expected.map(\.0), "indices \(pose)")
            assertClose(Array(weights.prefix(used)), expected.map(\.1), "weights \(pose)")
        }
    }

    // MARK: Protection

    func testExcursionLowerLimitMatchesSwift() {
        for (index, rate) in rates.enumerated() {
            let corner = 50 + Double(index) * 9
            let f = (0..<60).map { 10 * pow(2.0, Double($0) / 8) }.filter { $0 < rate / 2 }
            let db = f.map { hz in hz >= corner ? 0.3 * sin(hz) : -18 * log2(corner / hz) + 0.3 * sin(hz) }
            let points = zip(f, db).filter { $0.0.isFinite && $0.0 > 0 && $0.1.isFinite }.sorted { $0.0 < $1.0 }
            let reference = points.filter { $0.0 >= 200 && $0.0 <= 1000 }.map(\.1)
            let target = reference.reduce(0, +) / Double(reference.count) - 10
            var expected: Double?
            var i = points.lastIndex(where: { $0.0 < 200 })!
            while i >= 0 {
                if points[i].1 < target {
                    let (f0, l0) = points[i], (f1, l1) = points[i + 1]
                    expected = l1 > l0 ? exp(log(f0) + (target - l0) / (l1 - l0) * (log(f1) - log(f0))) : f1
                    break
                }
                i -= 1
            }
            var hz = 0.0
            XCTAssertEqual(n60_anc_excursion_lower_limit_hz(f, db, UInt32(f.count), &hz), 1, "found \(rate)")
            assertClose([hz], [expected!], "limit \(rate)")
        }
    }

    func testMicrophoneCheckMatchesSwift() {
        func reference(_ frames: [Float]) -> Int32 {
            var sum = 0.0, clipped = 0
            var low = Float.greatestFiniteMagnitude, high = -Float.greatestFiniteMagnitude
            for sample in frames {
                guard sample.isFinite else { return N60_ANC_MIC_NON_FINITE }
                sum += Double(sample)
                if abs(sample) >= 0.999 { clipped += 1 }
                low = min(low, sample)
                high = max(high, sample)
            }
            if low == high, low != 0 { return N60_ANC_MIC_FROZEN }
            if Double(clipped) / Double(frames.count) >= 0.01 { return N60_ANC_MIC_CLIPPED }
            if abs(sum / Double(frames.count)) >= 0.1 { return N60_ANC_MIC_DC_OFFSET }
            return N60_ANC_MIC_OK
        }
        var blocks: [[Float]] = [noise(512, seed: 1), [Float](repeating: 0, count: 512), [Float](repeating: 0.3, count: 512),
                                 noise(512, seed: 2).map { $0 * 0.1 + 0.2 }]
        var clipped = noise(512, seed: 3)
        for i in stride(from: 0, to: 512, by: 50) { clipped[i] = 1 }
        blocks.append(clipped)
        var bad = noise(512, seed: 4)
        bad[100] = .nan
        blocks.append(bad)
        for block in blocks {
            XCTAssertEqual(n60_anc_microphone_check(block, UInt32(block.count), 0.999, 0.01, 0.1), reference(block))
        }
    }

    // MARK: Tonal worker

    func testTonalSynthAndReseedMatchSwift() {
        for rate in rates {
            let hz = [50.0, 100, 150]
            let weights: [Float] = [0.2, -0.1, 0.05, 0.3, -0.15, 0.02]
            var refPhases = [0.1, 6.2, 3.0], corePhases = refPhases
            var ref = [Float](repeating: 0, count: 300)
            for n in 0..<ref.count {
                var value = 0.0
                for k in hz.indices {
                    value += Double(weights[2 * k]) * cos(refPhases[k]) - Double(weights[2 * k + 1]) * sin(refPhases[k])
                    refPhases[k] += 2 * Double.pi * hz[k] / rate
                    if refPhases[k] > 2 * Double.pi { refPhases[k] -= 2 * Double.pi }
                }
                ref[n] = Float(value)
            }
            var out = [Float](repeating: 0, count: ref.count)
            n60_anc_tonal_synth(weights, hz, UInt32(hz.count), rate, &corePhases, &out, UInt32(out.count))
            assertClose(out, ref, tolerance: 0, "synth \(rate)")
            assertClose(corePhases, refPhases, tolerance: 0, "phases \(rate)")
        }
        let w: [Float] = [0.3, -0.2], s0: [Float] = [0.8, 0.1], s1: [Float] = [0.5, -0.4]
        let mre = w[0] * s0[0] - w[1] * s0[1], mim = w[0] * s0[1] + w[1] * s0[0]
        let d = s1[0] * s1[0] + s1[1] * s1[1]
        let ref: [Float] = [(mre * s1[0] + mim * s1[1]) / d, (mim * s1[0] - mre * s1[1]) / d]
        var out: [Float] = [0, 0]
        XCTAssertEqual(n60_anc_reseed_weight(w, s0, s1, &out), 1)
        assertClose(out, ref, tolerance: 0, "reseed")
    }
}
