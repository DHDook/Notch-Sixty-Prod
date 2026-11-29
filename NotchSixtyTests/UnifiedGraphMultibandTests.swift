import XCTest
@testable import NotchSixty

/// E6 S12d: the multiband compressor reaches the unified graph through the production translator (it no longer keeps
/// the kernel path), reduces a loud tone, and its settings translate to the core parameter layout at the eight rates.
@MainActor
final class UnifiedGraphMultibandTests: XCTestCase {
    private func engine(rate: Double) throws -> AudioIOEngine {
        let output = AudioOutputDevice(
            deviceID: 9_415, uid: "multiband-out", name: "Out", nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: 2)
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: [output]))
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: "multiband-out")
        return engine
    }

    private func render(_ engine: AudioIOEngine, rate: Double, input: [Float]) throws -> (UnifiedGraphConfiguration, [[Float]]) {
        var snapshot = try engine.stereoTransportStartGraph(sampleRate: rate)
        let configuration = try XCTUnwrap(
            UnifiedGraphTranslator.stereoConfiguration(snapshot: &snapshot, sampleRate: rate),
            "the multiband compressor must not keep the kernel path")
        let host = try UnifiedGraphHost(spec: try configuration.makeSpec())
        var out: [[Float]] = [[], []]
        var position = 0
        while position < input.count {
            let count = min(512, input.count - position)
            let block = Array(input[position..<position + count])
            let result = try host.processOffline(input: [block, block], frames: count)
            out[0] += result[0]; out[1] += result[1]
            position += count
        }
        return (configuration, out)
    }

    private func tone(_ rate: Double, _ hz: Double, _ amplitude: Double) -> [Float] {
        (0..<Int(rate * 0.6)).map { Float(amplitude * sin(2 * Double.pi * hz * Double($0) / rate)) }
    }

    private func rms(_ x: [Float]) -> Double {
        let tail = x[(x.count / 2)...]
        return (tail.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(tail.count)).squareRoot()
    }

    func testDisabledLeavesTheStageOut() throws {
        let engine = try engine(rate: 48_000)
        var snapshot = try engine.stereoTransportStartGraph(sampleRate: 48_000)
        let configuration = try XCTUnwrap(UnifiedGraphTranslator.stereoConfiguration(snapshot: &snapshot, sampleRate: 48_000))
        XCTAssertNil(configuration.stereoStages.multiband)
    }

    func testEnabledAttachesTheGraphAndReducesALoudToneAtEveryRate() throws {
        for rate in EQRenderHarness.rates {
            let engine = try engine(rate: rate)
            var configuration = DynamicsConfiguration()
            configuration.multibandCompressor.enabled = true
            configuration.multibandCompressor.lowThresholdDB = -30
            configuration.multibandCompressor.midThresholdDB = -30
            configuration.multibandCompressor.highThresholdDB = -30
            configuration.multibandCompressor.midRatio = 8
            try engine.replaceDynamicsConfiguration(configuration)
            let input = tone(rate, 1_000, 0.5)
            let (graph, out) = try render(engine, rate: rate, input: input)
            let params = try XCTUnwrap(graph.stereoStages.multiband, "multiband at \(rate)")
            XCTAssertEqual(params.count, 29)
            XCTAssertEqual(params[0], 1)
            XCTAssertEqual(params[3], 0, "gentle slope")
            XCTAssertEqual(params[26], 0, "no auto release from the kernel settings")
            XCTAssertLessThan(rms(out[0]) / rms(input), 0.7, "1 kHz tone reduced at \(rate)")
        }
    }

    func testSteepSlopeAndSidechainHighPassTranslate() throws {
        let engine = try engine(rate: 96_000)
        var configuration = DynamicsConfiguration()
        configuration.multibandCompressor.enabled = true
        configuration.multibandCompressor.lowMidSlope = .steep
        configuration.multibandCompressor.midHighSlope = .steep
        configuration.multibandCompressor.lowSidechainHighPassHz = 80
        configuration.multibandCompressor.highMakeupGainDB = 3
        try engine.replaceDynamicsConfiguration(configuration)
        let (graph, _) = try render(engine, rate: 96_000, input: tone(96_000, 1_000, 0.1))
        let params = try XCTUnwrap(graph.stereoStages.multiband)
        XCTAssertEqual(params[3], 1)
        XCTAssertEqual(params[4], 1)
        XCTAssertEqual(params[20], 80, accuracy: 0.01)
        XCTAssertEqual(params[25], 3, accuracy: 0.001)
    }

    /// E23 K2b (G8): three-band compression, the graph against a double-precision reference (the same derivation as
    /// `core/tests/ref_multiband_double.h`: LR4 or LR8 split, residual mid, soft-knee compressor, exact log and pow) on a
    /// low, mid and high programme signal. The compressed level of each tone must match within 0.01 dB at the eight rates.
    func testThreeBandCompressionLevelMatchesDoubleReferenceAtEveryRate() throws {
        for rate in EQRenderHarness.rates {
            let engine = try engine(rate: rate)
            var configuration = DynamicsConfiguration()
            configuration.multibandCompressor.enabled = true
            configuration.multibandCompressor.lowThresholdDB = -28
            configuration.multibandCompressor.midThresholdDB = -30
            configuration.multibandCompressor.highThresholdDB = -32
            configuration.multibandCompressor.midRatio = 4
            try engine.replaceDynamicsConfiguration(configuration)
            var snapshot = try engine.stereoTransportStartGraph(sampleRate: rate)
            let graphConfiguration = try XCTUnwrap(UnifiedGraphTranslator.stereoConfiguration(snapshot: &snapshot, sampleRate: rate))
            let params = try XCTUnwrap(graphConfiguration.stereoStages.multiband)
            let host = try UnifiedGraphHost(spec: try graphConfiguration.makeSpec())
            var reference = MultibandReference(rate: rate, parameters: params.prefix(29).map(Double.init))
            for (hz, amplitude) in [(80.0, 0.25), (1_000.0, 0.25), (6_000.0, 0.25)] {
                let input = tone(rate, hz, amplitude)
                let referenceOut = input.map { Float(reference.process(Double($0))) }
                var graphOut: [Float] = []
                var position = 0
                while position < input.count {
                    let count = min(512, input.count - position)
                    let block = Array(input[position..<position + count])
                    graphOut += try host.processOffline(input: [block, block], frames: count)[0]
                    position += count
                }
                let referenceRMS = rms(referenceOut), graphRMS = rms(graphOut)
                XCTAssertGreaterThan(referenceRMS, 0)
                XCTAssertEqual(20 * log10(graphRMS / referenceRMS), 0, accuracy: 0.01, "\(hz) Hz level, graph against reference at \(rate)")
            }
        }
    }
}

/// A double-precision three-band compressor on a mono (linked) signal; parameter layout of the core MULTIBAND stage.
private struct MultibandReference {
    struct Biquad {
        var b0 = 1.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0, z1 = 0.0, z2 = 0.0
        init() {}
        init(highPass: Bool, rate: Double, hz: Double, q: Double) {
            let w = 2 * Double.pi * hz / rate, c = cos(w), a = sin(w) / (2 * q), a0 = 1 + a
            let n0 = highPass ? (1 + c) / 2 : (1 - c) / 2, n1 = highPass ? -(1 + c) : 1 - c
            b0 = n0 / a0; b1 = n1 / a0; b2 = n0 / a0; a1 = -2 * c / a0; a2 = (1 - a) / a0
        }
        mutating func run(_ x: Double) -> Double {
            let y = b0 * x + z1
            z1 = b1 * x - a1 * y + z2
            z2 = b2 * x - a2 * y
            return y
        }
    }

    let rate: Double
    let p: [Double]
    var low: [Biquad] = [], high: [Biquad] = [], sidechain: [Biquad] = []
    var gain = [0.0, 0.0, 0.0]

    init(rate: Double, parameters: [Double]) {
        self.rate = rate
        p = parameters
        func chain(_ highPass: Bool, _ hz: Double, _ lr8: Bool) -> [Biquad] {
            let qs = lr8 ? [0.5411961001461970, 1.3065629648763766, 0.5411961001461970, 1.3065629648763766]
                         : [0.7071067811865476, 0.7071067811865476]
            return qs.map { Biquad(highPass: highPass, rate: rate, hz: hz, q: $0) }
        }
        low = chain(false, p[1], p[3] != 0)
        high = chain(true, p[2], p[4] != 0)
        sidechain = (0..<3).map { band in
            p[20 + band] > 0 ? Biquad(highPass: true, rate: rate, hz: p[20 + band], q: 0.7071067811865476) : Biquad()
        }
    }

    private func pole(_ ms: Double) -> Double { exp(-1 / (rate * min(max(ms, 0.05), 5_000) / 1_000)) }

    mutating func process(_ x: Double) -> Double {
        var lo = x, hi = x
        for i in low.indices { lo = low[i].run(lo) }
        for i in high.indices { hi = high[i].run(hi) }
        let bands = [lo, x - lo - hi, hi]
        var out = 0.0
        for b in 0..<3 {
            let det = abs(sidechain[b].run(bands[b]))
            let detDB = 20 * log10(max(det, 1e-12))
            let over = detDB - p[5 + b], slope = 1 / p[8 + b] - 1, knee = p[17 + b]
            var target = 0.0
            if knee <= 0 { target = over > 0 ? slope * over : 0 }
            else if over >= knee / 2 { target = slope * over }
            else if over > -knee / 2 { target = slope * (over + knee / 2) * (over + knee / 2) / (2 * knee) }
            target += p[23 + b]
            let coef = pole(target < gain[b] ? p[11 + b] : p[14 + b])
            gain[b] = target + coef * (gain[b] - target)
            if abs(gain[b]) <= 1e-5 { gain[b] = 0 }
            out += bands[b] * pow(10, gain[b] / 20)
        }
        return out
    }
}
