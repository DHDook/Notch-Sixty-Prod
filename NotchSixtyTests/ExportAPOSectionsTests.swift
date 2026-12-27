import XCTest
@testable import NotchSixty

/// E17 S2c (G11): the stereo crossover, the per-way XOVER stage and the ROUTE stage that feeds the ways are written as
/// Equalizer APO sections. Behavioural: the APO text is run through a small complex-response model of what APO builds
/// (Preamp, Copy, RBJ biquads) and compared with the impulses the live engine renders for the same spec.
final class ExportAPOSectionsTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private typealias C = (re: Double, im: Double)

    private func stage(_ kind: n60_stage_kind, id: UInt32, laneA: UInt32 = N60_LANE_ALL, laneB: UInt32 = 0, mask: UInt64 = 0,
                       params: [Float] = []) -> UnifiedGraphStageSpec {
        UnifiedGraphStageSpec(kind: kind.rawValue, stageId: id, laneA: laneA, laneB: laneB, laneMask: mask, capacityFrames: 0, params: params)
    }

    private func spec(rate: Double, inputs: Int, outputs: Int, stages: [UnifiedGraphStageSpec]) -> UnifiedGraphSpec {
        UnifiedGraphSpec(sampleRate: rate, maxBlockFrames: 1_024, inputChannels: UInt32(inputs), outputChannels: UInt32(outputs),
                         stages: stages, denoiserPark: nil)
    }

    private func mul(_ a: C, _ b: C) -> C { (a.re * b.re - a.im * b.im, a.re * b.im + a.im * b.re) }
    private func div(_ a: C, _ b: C) -> C { let d = b.re * b.re + b.im * b.im; return ((a.re * b.re + a.im * b.im) / d, (a.im * b.re - a.re * b.im) / d) }

    /// One APO filter line at `f` (RBJ cookbook), complex.
    private func biquad(_ band: EQBand, rate: Double, f: Double) -> C {
        let w0 = 2 * Double.pi * band.frequencyHz / rate, alpha = sin(w0) / (2 * band.q), c = cos(w0)
        let b: [Double], a: [Double]
        switch band.type {
        case .lowPass: b = [(1 - c) / 2, 1 - c, (1 - c) / 2]; a = [1 + alpha, -2 * c, 1 - alpha]
        case .highPass: b = [(1 + c) / 2, -(1 + c), (1 + c) / 2]; a = [1 + alpha, -2 * c, 1 - alpha]
        case .allPass: b = [1 - alpha, -2 * c, 1 + alpha]; a = [1 + alpha, -2 * c, 1 - alpha]
        case .peaking:
            let A = pow(10, band.gainDB / 40)
            b = [1 + alpha * A, -2 * c, 1 - alpha * A]; a = [1 + alpha / A, -2 * c, 1 - alpha / A]
        default: XCTFail("unexpected band type \(band.type)"); return (1, 0)
        }
        let w = 2 * Double.pi * f / rate
        func h(_ k: [Double]) -> C { (k[0] + k[1] * cos(w) + k[2] * cos(2 * w), -(k[1] * sin(w) + k[2] * sin(2 * w))) }
        return div(h(b), h(a))
    }

    /// The APO text's response from each input to each channel at `f`: [channel][input].
    private func apoResponse(text: String, names: [String], inputNames: [String], inputs: Int, rate: Double, f: Double) -> [String: [C]] {
        var state: [String: [C]] = [:]
        for n in names { state[n] = [C](repeating: (0, 0), count: inputs) }
        for (i, n) in inputNames.enumerated() { state[n]?[i] = (1, 0) }
        var current: String?
        func scale(_ v: [C], _ g: Double) -> [C] { v.map { ($0.re * g, $0.im * g) } }
        for line in text.split(separator: "\n").map(String.init) {
            if line.hasPrefix("Channel: ") { current = String(line.dropFirst(9)); continue }
            if line.hasPrefix("Preamp: ") {
                let db = Double(line.dropFirst(8).split(separator: " ")[0]) ?? 0
                let g = pow(10, db / 20)
                if let c = current { state[c] = scale(state[c]!, g) } else { for k in state.keys { state[k] = scale(state[k]!, g) } }
            } else if line.hasPrefix("Copy: ") {
                let before = state
                for item in line.dropFirst(6).split(separator: " ") {
                    let parts = item.split(separator: "=", maxSplits: 1).map(String.init)
                    var sum = [C](repeating: (0, 0), count: inputs)
                    for term in parts[1].split(separator: "+") {
                        let tw = term.split(separator: "*").map(String.init)
                        let src = before[tw[1]] ?? [C](repeating: (0, 0), count: inputs)
                        let s = scale(src, Double(tw[0]) ?? 0)
                        for i in 0..<inputs { sum[i] = (sum[i].re + s[i].re, sum[i].im + s[i].im) }
                    }
                    state[parts[0]] = sum
                }
            } else if line.contains(": ON "), let band = EqualizerAPOCodec.parse(line).bands.first, let c = current {
                let h = biquad(band, rate: rate, f: f)
                state[c] = state[c]!.map { mul($0, h) }
            }
        }
        return state
    }

    private func liveResponse(_ h: [Float], rate: Double, f: Double) -> C {
        var re = 0.0, im = 0.0
        let w = 2 * Double.pi * f / rate
        for (n, v) in h.enumerated() { re += Double(v) * cos(w * Double(n)); im -= Double(v) * sin(w * Double(n)) }
        return (re, im)
    }

    private func compare(_ s: UnifiedGraphSpec, rate: Double, label: String, expectParametric: [String],
                         file: StaticString = #filePath, line: UInt = #line) throws {
        let plan = FilterExportPlan(spec: s)
        let set = try ExportImpulseRenderer.render(plan: plan)
        let headroom = ExportHeadroom.measure(set)
        let result = try APOExportWriter.build(set: set, plan: plan, headroom: headroom, options: .init(rate: rate))
        let text = try XCTUnwrap(result.files.text(APOExportWriter.mainFile))
        XCTAssertEqual(result.parametricChannels, expectParametric, "\(label) at \(rate)\n\(text)", file: file, line: line)
        XCTAssertTrue(result.convolutionChannels.isEmpty, "\(label) at \(rate)\n\(text)", file: file, line: line)
        let names = ExportChannelNames.names(count: set.outputCount)
        let inNames = plan.staticContext.names(inputs: set.inputCount)
        var f = 20.0
        while f <= min(20_000, 0.45 * rate) {
            let model = apoResponse(text: text, names: names, inputNames: inNames, inputs: set.inputCount, rate: rate, f: f)
            for o in 0..<set.outputCount {
                for i in 0..<set.inputCount where !set.isSilent(input: i, output: o) {
                    let live = liveResponse(set.impulses[i][o], rate: rate, f: f)
                    let liveDB = 10 * log10(max(live.re * live.re + live.im * live.im, 1e-300)) + headroom.gainDB
                    guard liveDB > -40 else { continue }
                    let m = model[names[o]]![i]
                    let modelDB = 10 * log10(max(m.re * m.re + m.im * m.im, 1e-300))
                    XCTAssertEqual(modelDB, liveDB, accuracy: 0.1, "\(label) \(inNames[i])->\(names[o]) \(f) Hz at \(rate)\n\(text)", file: file, line: line)
                }
            }
            f *= 1.35
        }
    }

    // MARK: Stereo crossover

    func testStereoCrossoverModesAreWrittenAsSectionsAtEveryRate() throws {
        let lr = Float(N60_GRAPH_FILTER_LINKWITZ_RILEY), bw = Float(N60_GRAPH_FILTER_BUTTERWORTH)
        let variants: [(String, [Float])] = [
            ("recombined LR4", [80, 0, 0, 1, 0, 0, 80, 0.7]),
            ("recombined LR8", [120, 1, 0, 1, 0, 0, 80, 0.7]),
            ("recombined trailer LR8", [100, 0, 0, 1, 0, 0, 80, 0.7, lr, 8, lr, 8]),
            ("mains only", [80, 0, 1, 1, 0, 0, 80, 0.7]),
            ("sub only inverted aligned", [80, 0, 2, 0.7, 1, 1, 60, 0.9]),
            ("sub only Butterworth 4", [90, 0, 2, 1, 0, 0, 80, 0.7, bw, 4, bw, 4]),
        ]
        for rate in Self.rates {
            for (name, params) in variants {
                let s = spec(rate: rate, inputs: 2, outputs: 2, stages: [
                    stage(N60_STAGE_PEQ, id: 1, params: [0, 1_000, 4, 1.2]),
                    stage(N60_STAGE_STEREO_CROSSOVER, id: 2, laneA: 0, laneB: 1, params: params),
                    stage(N60_STAGE_OUTPUT_GAIN, id: 3, params: [0.8])])
                try compare(s, rate: rate, label: name, expectParametric: ["L", "R"])
            }
        }
    }

    func testStereoCrossoverNotDescribedStaysAConvolution() throws {
        // Recombined with a sub gain other than 1 is not an all-pass, so it is not written as sections.
        let s = spec(rate: 48_000, inputs: 2, outputs: 2, stages: [stage(N60_STAGE_STEREO_CROSSOVER, id: 2, laneA: 0, laneB: 1, params: [80, 0, 0, 0.5, 0, 0, 80, 0.7])])
        XCTAssertNil(APOMergePlan.parse(s))
        // The two lanes get different filtering ahead of the crossover: not alike, so not described either.
        let s2 = spec(rate: 48_000, inputs: 2, outputs: 2, stages: [
            stage(N60_STAGE_PEQ, id: 1, laneA: 0, params: [0, 1_000, 4, 1.2]),
            stage(N60_STAGE_STEREO_CROSSOVER, id: 2, laneA: 0, laneB: 1, params: [80, 0, 0, 1, 0, 0, 80, 0.7])])
        XCTAssertNil(APOExportWriter.laneChain(spec: s2, lane: 0, merge: APOMergePlan.parse(s2)))
        // Equalizer APO has no first-order section (E33 G119): a 6 dB one is exported as convolution, not as a line it
        // could read as 12 dB. A second-order section (here a peak) is still written as one.
        for (type, written) in [(Float(0), true), (11, false), (12, false), (13, false), (14, false)] {
            let s = spec(rate: 48_000, inputs: 2, outputs: 2, stages: [stage(N60_STAGE_PEQ, id: 1, params: [type, 1_000, 4, 0.7])])
            XCTAssertEqual(APOExportWriter.laneChain(spec: s, lane: 0, merge: APOMergePlan.parse(s)) != nil, written, "type \(type)")
        }
        let plan = FilterExportPlan(spec: s)
        let set = try ExportImpulseRenderer.render(plan: plan)
        XCTAssertThrowsError(try APOExportWriter.build(set: set, plan: plan, headroom: ExportHeadroom.measure(set), options: .init(rate: 48_000)))
    }

    // MARK: Routed ways with XOVER

    func testRoutedWaysWithXoverAreWrittenAsSectionsAtEveryRate() throws {
        let off = Float(N60_GRAPH_FILTER_OFF)
        for rate in Self.rates {
            let unused: [Float] = Array(repeating: [-1, 0], count: 6).flatMap { $0 }
            let route: [Float] = [0, 1, 1, 0] + unused + [0, 0.5, 1, 0.5] + unused
            let hp: [Float] = [Float(N60_GRAPH_FILTER_LINKWITZ_RILEY), 4, 100, off, 0, 20_000, 0, 0, 0, 30, 0.9, 20, 0.5, 1, 0, 3_000, 2, 1.1]
            let lp: [Float] = [off, 0, 20, Float(N60_GRAPH_FILTER_BUTTERWORTH), 4, 100, -3, 1, 0, 30, 0.9, 20, 0.5, 0]
            let s = spec(rate: rate, inputs: 2, outputs: 4, stages: [
                stage(N60_STAGE_PEQ, id: 1, params: [0, 500, 3, 1]),
                stage(N60_STAGE_ROUTE, id: 2, laneA: 0, mask: 0b1100, params: route),
                stage(N60_STAGE_XOVER, id: 3, laneA: 2, params: hp),
                stage(N60_STAGE_XOVER, id: 4, laneA: 3, params: lp)])
            try compare(s, rate: rate, label: "routed ways", expectParametric: ["RL", "RR"])
        }
    }

    func testXoverWithBesselOrOddOrderIsNotDescribedAsSections() throws {
        let bessel: [Float] = [Float(N60_GRAPH_FILTER_BESSEL), 4, 100, Float(N60_GRAPH_FILTER_OFF), 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        XCTAssertNil(APOExportWriter.xoverChain(bessel))
        let odd: [Float] = [Float(N60_GRAPH_FILTER_BUTTERWORTH), 3, 100, Float(N60_GRAPH_FILTER_OFF), 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        XCTAssertNil(APOExportWriter.xoverChain(odd))
        let fine: [Float] = [Float(N60_GRAPH_FILTER_LINKWITZ_RILEY), 4, 100, Float(N60_GRAPH_FILTER_OFF), 0, 0, 6, 1, 0, 0, 0, 0, 0, 0]
        let x = try XCTUnwrap(APOExportWriter.xoverChain(fine))
        XCTAssertEqual(x.bands.count, 2)
        XCTAssertEqual(x.gain, -pow(10, 6.0 / 20), accuracy: 1e-9)
    }
}
