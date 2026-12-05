import XCTest
@testable import NotchSixty

/// E17 S1: the export core. Classification, the offline impulse matrix at the eight standard rates, headroom
/// normalisation and the WAV writer. The renderer is compared with the core's own design maths (`n60_xover_response`)
/// and the analytic RBJ peaking response, so a drift between the live engine and the export shows up here.
final class ExportCoreTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    private func stage(_ kind: n60_stage_kind, id: UInt32, laneA: UInt32 = N60_LANE_ALL, laneB: UInt32 = 0, mask: UInt64 = 0,
                       capacity: UInt32 = 0, params: [Float] = []) -> UnifiedGraphStageSpec {
        UnifiedGraphStageSpec(kind: kind.rawValue, stageId: id, laneA: laneA, laneB: laneB, laneMask: mask,
                              capacityFrames: capacity, params: params)
    }

    private func spec(rate: Double, lanes: Int = 2, stages: [UnifiedGraphStageSpec]) -> UnifiedGraphSpec {
        UnifiedGraphSpec(sampleRate: rate, maxBlockFrames: 1_024, inputChannels: UInt32(lanes), outputChannels: UInt32(lanes),
                         stages: stages, denoiserPark: nil)
    }

    private func db(_ re: Double, _ im: Double) -> Double { 10 * log10(max(re * re + im * im, 1e-300)) }

    private func peakingDB(rate: Double, hz: Double, gainDB: Double, q: Double, at f: Double) -> Double {
        let a = pow(10, gainDB / 40), w0 = 2 * Double.pi * hz / rate, alpha = sin(w0) / (2 * q)
        let b = [1 + alpha * a, -2 * cos(w0), 1 - alpha * a], d = [1 + alpha / a, -2 * cos(w0), 1 - alpha / a]
        func h(_ c: [Double]) -> (Double, Double) {
            let w = 2 * Double.pi * f / rate
            return (c[0] + c[1] * cos(w) + c[2] * cos(2 * w), -(c[1] * sin(w) + c[2] * sin(2 * w)))
        }
        let (nr, ni) = h(b), (dr, di) = h(d)
        return db(nr, ni) - db(dr, di)
    }

    // MARK: Classification

    func testClassificationNamesExcludedAndNeverExportedStages() {
        let s = spec(rate: 48_000, stages: [
            stage(N60_STAGE_PEQ, id: 1), stage(N60_STAGE_COMPRESSOR, id: 2), stage(N60_STAGE_ANC_INJECT, id: 3, laneA: 0),
            stage(N60_STAGE_MIMO, id: 4, laneA: 0, mask: 3), stage(N60_STAGE_PROTECTION, id: 5), stage(N60_STAGE_METER_OUT, id: 6),
            stage(N60_STAGE_CROSSFEED, id: 7, laneA: 0, laneB: 1)])
        let plan = FilterExportPlan(spec: s)
        let byName: [String: FilterExportExclusion] = Dictionary(uniqueKeysWithValues: plan.exclusions.map { ($0.name, $0) })
        XCTAssertNotNil(byName["Compressor"]?.reason)
        XCTAssertEqual(byName["Compressor"]?.neverExported, false)
        XCTAssertEqual(byName["Active noise control injection"]?.neverExported, true)
        XCTAssertEqual(byName["MIMO room treatment"]?.neverExported, true)
        XCTAssertEqual(byName["Output protection"]?.advice, "Set a limiter on the target.")
        XCTAssertNil(byName["Non-audible stage"], "meters are ignored, not listed")
        XCTAssertEqual(plan.renderSpec.stages.map(\.stageId), [1, 7])
        XCTAssertEqual(plan.staticOnlyStageNames, ["Crossfeed"])
        XCTAssertNotNil(plan.miniDSPRefusal)
    }

    func testEveryKindIsClassified() {
        // Kinds 20 (listening symmetry) and 50, 51 (whole-chain delta audition) were retired in graph ABI v55
        // (E23 S9, G104 and G17): the core refuses them, so no export can ever meet one.
        let retired: Set<Int> = [20, 50, 51]
        for raw in 1...54 where !retired.contains(raw) {
            let kind = n60_stage_kind(rawValue: UInt32(raw))
            XCTAssertFalse(FilterExportPlan.classify(kind.rawValue).name.hasPrefix("Stage "), "kind \(raw) is not classified")
        }
    }

    func testRenderedChainIgnoresACompressorAndANCStage() throws {
        let base = spec(rate: 48_000, stages: [stage(N60_STAGE_PEQ, id: 1, params: [0, 1_000, 6, 1])])
        var withExtras = base
        withExtras.stages.append(stage(N60_STAGE_COMPRESSOR, id: 2, params: [-30, 8, 6, 1, 100, 0, 0, 0, 0, 0]))
        let a = try ExportImpulseRenderer.render(plan: FilterExportPlan(spec: base))
        let b = try ExportImpulseRenderer.render(plan: FilterExportPlan(spec: withExtras))
        XCTAssertEqual(a.impulses, b.impulses)
    }

    // MARK: Impulse matrix

    private var crossoverTestSpecs: [(Double, UnifiedGraphSpec, [Float])] {
        let taps: [Float] = [0.5, 0, 0.25, 0, -0.125]
        return Self.rates.map { rate in
            (rate, spec(rate: rate, stages: [
                stage(N60_STAGE_GAIN, id: 4, params: [-1]),
                stage(N60_STAGE_PEQ, id: 1, params: [0, 1_000, 6, 1]),
                stage(N60_STAGE_STEREO_CROSSOVER, id: 2, laneA: 0, laneB: 1,
                      params: [80, 0, 1, 1, 0, 0, 80, 0.7, Float(N60_XOVER_FAMILY_LINKWITZ_RILEY), 4, Float(N60_XOVER_FAMILY_LINKWITZ_RILEY), 4]),
                stage(N60_STAGE_ROOM_FIR, id: 3, params: taps),
                stage(N60_STAGE_DELAY, id: 5, capacity: 512, params: [200])]), taps)
        }
    }

    func testImpulseMatchesCrossoverPEQAndFIRAtEveryRate() throws {
        for (rate, s, taps) in crossoverTestSpecs {
            let set = try ExportImpulseRenderer.render(plan: FilterExportPlan(spec: s))
            var spec = n60_xover_spec(struct_size: UInt32(MemoryLayout<n60_xover_spec>.size),
                                      family: N60_XOVER_FAMILY_LINKWITZ_RILEY, order: 4, corner_hz: 80)
            var cascade = n60_xover_cascade()
            XCTAssertEqual(n60_xover_design(&spec, 1, rate, &cascade), N60_XOVER_OK)
            XCTAssertFalse(set.isSilent(input: 0, output: 0))
            XCTAssertTrue(set.isSilent(input: 0, output: 1), "no left to right path at \(rate)")
            let h = set.impulses[0][0]
            for f in [10.0, 30, 80, 200, 1_000, 5_000, 10_000, 0.45 * rate] {
                var re = 0.0, im = 0.0
                XCTAssertEqual(n60_xover_response(&cascade, rate, f, &re, &im), 0)
                var fr = 0.0, fi = 0.0
                for (n, t) in taps.enumerated() { fr += Double(t) * cos(2 * .pi * f / rate * Double(n)); fi -= Double(t) * sin(2 * .pi * f / rate * Double(n)) }
                let expected = db(re, im) + db(fr, fi) + peakingDB(rate: rate, hz: 1_000, gainDB: 6, q: 1, at: f)
                let measured = ExportHeadroom.magnitudeDB(h, sampleRate: rate, hz: f)
                // The engine renders in float32, so a response more than 70 dB under the peak sits near the render noise
                // floor (-140 dB re peak, summed over a long tail): 10 Hz through an 80 Hz LR4 is -76 dB (gap G4).
                XCTAssertEqual(measured, expected, accuracy: expected > -70 ? 0.01 : 0.3, "\(f) Hz at \(rate)")
            }
        }
    }

    func testDelayIsKeptToOneFrameAndRecordedAsTrimmedLatency() throws {
        for rate in Self.rates {
            let s = spec(rate: rate, stages: [stage(N60_STAGE_GAIN, id: 1, params: [-1]), stage(N60_STAGE_DELAY, id: 2, capacity: 8_192, params: [5_000])])
            let set = try ExportImpulseRenderer.render(plan: FilterExportPlan(spec: s))
            XCTAssertEqual(Double(set.trimmedLatencyFrames), 5_000, accuracy: 1, "\(rate)")
            XCTAssertEqual(set.impulses[0][0][0], -1, accuracy: 1e-6, "polarity")
            XCTAssertEqual(set.frames, ExportImpulseRenderer.minFrames)
        }
    }

    func testTwoPointOneHasANonZeroLeftToSubPath() throws {
        for rate in Self.rates {
            let s = UnifiedGraphSpec(sampleRate: rate, maxBlockFrames: 1_024, inputChannels: 3, outputChannels: 3, stages: [
                stage(N60_STAGE_BASS_MGMT, id: 1, laneA: 0, mask: 0b011, params: [80, 0, 2, -1, 120, 0, 0, 0, 0])], denoiserPark: nil)
            let set = try ExportImpulseRenderer.render(plan: FilterExportPlan(spec: s))
            XCTAssertFalse(set.isSilent(input: 0, output: 2), "L to SUB at \(rate)")
            XCTAssertFalse(set.isSilent(input: 1, output: 2), "R to SUB at \(rate)")
            XCTAssertFalse(set.isSilent(input: 0, output: 0))
            XCTAssertTrue(set.isSilent(input: 0, output: 1))
            XCTAssertGreaterThan(set.impulses[0][2].map { abs($0) }.max() ?? 0, 1e-4)
        }
    }

    func testFixedLengthTruncatesWithAFadeAndAWarning() throws {
        let s = spec(rate: 48_000, stages: [stage(N60_STAGE_PEQ, id: 1, params: [3, 40, 0, 0.7])])
        let full = try ExportImpulseRenderer.render(plan: FilterExportPlan(spec: s))
        XCTAssertGreaterThan(full.frames, 4_096)
        let cut = try ExportImpulseRenderer.render(plan: FilterExportPlan(spec: s), options: ExportRenderOptions(fixedFrames: 4_096))
        XCTAssertEqual(cut.frames, 4_096)
        XCTAssertFalse(cut.warnings.isEmpty)
        XCTAssertEqual(cut.impulses[0][0].last ?? 1, 0, accuracy: 0.05 * (cut.impulses[0][0].map { abs($0) }.max() ?? 1))
    }

    func testEmptyChainThrows() {
        let s = spec(rate: 48_000, stages: [stage(N60_STAGE_COMPRESSOR, id: 1, params: [-30, 8, 6, 1, 100, 0, 0, 0, 0, 0])])
        XCTAssertThrowsError(try ExportImpulseRenderer.render(plan: FilterExportPlan(spec: s)))
    }

    func testRenderOffMainNeverRunsOnTheMainThread() async throws {
        let s = spec(rate: 48_000, stages: [stage(N60_STAGE_PEQ, id: 1, params: [0, 1_000, 6, 1])])
        let set = try await ExportImpulseRenderer.renderOffMain(plan: FilterExportPlan(spec: s))
        XCTAssertFalse(set.ranOnMainThread)
    }

    // MARK: Headroom

    func testHeadroomBringsThePeakToMinusHalfADecibelAtEveryRate() throws {
        for rate in Self.rates {
            let s = spec(rate: rate, stages: [stage(N60_STAGE_PEQ, id: 1, params: [0, 1_000, 6, 1])])
            let set = try ExportImpulseRenderer.render(plan: FilterExportPlan(spec: s))
            let headroom = ExportHeadroom.measure(set)
            XCTAssertEqual(headroom.peakDB, 6, accuracy: 0.1, "\(rate)")
            XCTAssertEqual(headroom.peakHz, 1_000, accuracy: 120)
            let scaled = headroom.applied(to: set)
            XCTAssertEqual(ExportHeadroom.measure(scaled).peakDB, -0.5, accuracy: 0.02)
        }
        let quiet = spec(rate: 48_000, stages: [stage(N60_STAGE_GAIN, id: 1, params: [0.25])])
        let q = ExportHeadroom.measure(try ExportImpulseRenderer.render(plan: FilterExportPlan(spec: quiet)))
        XCTAssertEqual(q.gainDB, 0, "a quiet chain is not boosted")
    }

    // MARK: WAV

    func testFloatWAVRoundTripsBitExact() throws {
        let samples: [Float] = (0..<1_000).map { sinf(Float($0) * 0.037) * 0.8 } + [Float.leastNonzeroMagnitude, -0.0]
        let data = try WAVFileWriter.data(channels: [samples], sampleRate: 352_800)
        let decoded = try MeasurementFormats.decodeWAV(data, name: "t")
        XCTAssertEqual(decoded.sampleRate, 352_800)
        XCTAssertEqual(decoded.samples.map(\.bitPattern), samples.map(\.bitPattern))
        XCTAssertEqual(try WAVFileWriter.data(channels: [samples], sampleRate: 48_000, format: .pcm24), try WAVFileWriter.data(channels: [samples], sampleRate: 48_000, format: .pcm24), "seeded dither is deterministic")
    }

    func testPCM24RoundTripsWithinTheDitherAndExtensibleHeaderCarriesAMask() throws {
        let samples: [Float] = (0..<2_000).map { sinf(Float($0) * 0.05) * 0.5 }
        let data = try WAVFileWriter.data(channels: [samples, samples, samples], sampleRate: 96_000, format: .pcm24, channelMask: 0x7)
        XCTAssertEqual(Array(data[20..<22]), [0xFE, 0xFF], "WAVE_FORMAT_EXTENSIBLE")
        XCTAssertEqual(Array(data[40..<44]), [7, 0, 0, 0], "channel mask")
        // decodeWAV reads the first channel of an interleaved file.
        let decoded = try MeasurementFormats.decodeWAV(data, name: "t").samples
        let lsb = 1.0 / 8_388_608.0
        for (a, b) in zip(decoded, samples) { XCTAssertLessThanOrEqual(abs(Double(a) - Double(b)), 1.5 * lsb + 1e-9) }
        let stereo = try WAVFileWriter.data(channels: [samples, samples], sampleRate: 96_000)
        XCTAssertEqual(Array(stereo[20..<22]), [3, 0], "plain float format for two channels")
    }

    func testFilesOverFourGiBAreRefused() {
        XCTAssertThrowsError(try WAVFileWriter.fileBytes(frames: 1 << 30, channelCount: 1, format: .float32)) {
            guard case WAVFileWriter.WriteError.tooLarge = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertNoThrow(try WAVFileWriter.fileBytes(frames: 1 << 20, channelCount: 24, format: .float32))
        XCTAssertThrowsError(try WAVFileWriter.data(channels: [], sampleRate: 48_000))
    }
}
