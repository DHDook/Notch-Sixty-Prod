import XCTest
@testable import NotchSixty

/// E8 S16 part 3 (`e8.active-commissioning`): a user FIR per way (G9), plus the compiler's commissioning rules (G12, G13),
/// the low-latency flag reaching the compiler (G26) and the plotted way including driver EQ and Linkwitz (G28).
///
/// The reference for the render test is a direct convolution of an impulse with the taps (an impulse in gives the taps
/// out, delayed by the stage's 256-frame partition latency; graph.h "Program FIR").
@MainActor
final class WayFIRImportTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private let block = 512

    private func ep(_ i: UInt32) -> PhysicalOutputEndpoint { PhysicalOutputEndpoint(deviceUID: "dev", channelIndex: i) }

    /// A deterministic 300-tap response whose largest tap is at index 40.
    private func taps(count: Int = 300) -> [Float] {
        var seed: UInt32 = 12_345
        var out = (0..<count).map { _ -> Float in
            seed = seed &* 1_664_525 &+ 1_013_904_223
            return (Float(seed >> 9) / Float(1 << 23) - 0.5) * 0.02
        }
        out[40] = 0.5
        return out
    }

    private func textFile(_ values: [Float]) -> Data { Data(values.map { "\($0)" }.joined(separator: "\n").utf8) }

    private func fir(rate: Double, count: Int = 300) throws -> RoutingImportedFIR {
        try RoutingFIRImport.parse(textFile(taps(count: count)), fileName: "driver.txt", sessionRate: rate)
    }

    /// G29: the plot draws an imported FIR with its delay removed.
    func testPlottedWayIncludesTheImportedFIRAtEveryRate() throws {
        for rate in Self.rates {
            let m = SpeakerRoutingEditorModel(context: SpeakerRoutingContext(programLanes: 2, subwoofers: 0, sampleRate: rate))
            var way = RoutedWay(name: "W", endpoint: ep(0))
            let plain = try XCTUnwrap(m.wayResponse(way, atHz: 1_000))
            var delta = [Float](repeating: 0, count: 64); delta[12] = 0.5
            way.importedFIR = RoutingImportedFIR(name: "d", sampleRate: rate, taps: delta, gridDB: [])
            let halved = try XCTUnwrap(m.wayResponse(way, atHz: 1_000))
            XCTAssertEqual(halved.re, 0.5 * plain.re, accuracy: 1e-6, "rate \(rate)")
            XCTAssertEqual(halved.im, 0.5 * plain.im, accuracy: 1e-6, "rate \(rate)")
            var comb = [Float](repeating: 0, count: 64); comb[12] = 1; comb[17] = 0.5
            way.importedFIR = RoutingImportedFIR(name: "c", sampleRate: rate, taps: comb, gridDB: [])
            for hz in [200.0, 1_000, 4_000] {
                let r = try XCTUnwrap(m.wayResponse(way, atHz: hz))
                let w = 2 * Double.pi * hz / rate
                XCTAssertEqual(r.re, 1 + 0.5 * cos(5 * w), accuracy: 1e-6, "\(hz) Hz at \(rate)")
                XCTAssertEqual(r.im, -0.5 * sin(5 * w), accuracy: 1e-6, "\(hz) Hz at \(rate)")
            }
        }
    }

    func testImportedFIRPlotFollowsTheFileAndIsSkippedInLowLatencyMode() throws {
        let rate = 48_000.0
        let m = SpeakerRoutingEditorModel(context: SpeakerRoutingContext(programLanes: 2, subwoofers: 0, sampleRate: rate))
        var way = RoutedWay(name: "W", endpoint: ep(0))
        way.importedFIR = try fir(rate: rate, count: 300)
        let before = try XCTUnwrap(m.wayResponse(way, atHz: 1_000))
        var other = try fir(rate: rate, count: 300)
        other.taps[40] += 0.25
        way.importedFIR = other
        let after = try XCTUnwrap(m.wayResponse(way, atHz: 1_000))
        XCTAssertNotEqual(before.re, after.re, "a replaced file is not served from the old cache")
        m.context.lowLatency = true
        let skipped = try XCTUnwrap(m.wayResponse(way, atHz: 1_000))
        XCTAssertEqual(skipped.re, 1, accuracy: 1e-9)
        XCTAssertEqual(skipped.im, 0, accuracy: 1e-9)
    }

    private func routing(_ fir: RoutingImportedFIR?) -> SpeakerRoutingConfiguration {
        var left = RoutedWay(name: "W", endpoint: ep(0))
        left.importedFIR = fir
        return SpeakerRoutingConfiguration(speakers: [
            RoutedSpeaker(name: "L", source: .program(0), ways: [left]),
            RoutedSpeaker(name: "R", source: .program(1), ways: [RoutedWay(name: "W", endpoint: ep(1))])])
    }

    private func base(rate: Double) -> UnifiedGraphConfiguration {
        var base = UnifiedGraphConfiguration(sampleRate: rate, lanes: [UnifiedGraphLane(), UnifiedGraphLane()])
        base.outputProtection = nil
        return base
    }

    // MARK: Import

    func testTextImportReadsTapsAndComments() throws {
        let data = Data("# a comment\n0.5\n\n-0.25, \n0,125\n".utf8)
        XCTAssertThrowsError(try RoutingFIRImport.parse(data, fileName: "x.txt", sessionRate: 48_000)) {
            XCTAssertEqual($0 as? RoutingFIRImportError, .badLine(4))
        }
        let good = try RoutingFIRImport.parse(Data("# c\n0.5\n\n-0.25\n0.125\n".utf8), fileName: "x.txt", sessionRate: 48_000)
        XCTAssertEqual(good.taps, [0.5, -0.25, 0.125])
        XCTAssertEqual(good.sampleRate, 48_000)
        XCTAssertEqual(good.groupDelayFrames, 0)
    }

    func testRefusalsNameTheProblem() throws {
        let rate = 48_000.0
        XCTAssertThrowsError(try RoutingFIRImport.parse(Data("# nothing\n".utf8), fileName: "a.txt", sessionRate: rate)) {
            XCTAssertEqual($0 as? RoutingFIRImportError, .noTaps)
        }
        XCTAssertThrowsError(try RoutingFIRImport.parse(Data("0\n0\n".utf8), fileName: "a.txt", sessionRate: rate)) {
            XCTAssertEqual($0 as? RoutingFIRImportError, .silent)
        }
        XCTAssertThrowsError(try RoutingFIRImport.parse(Data("nan\n1\n".utf8), fileName: "a.txt", sessionRate: rate)) {
            XCTAssertEqual($0 as? RoutingFIRImportError, .notFinite)
        }
        let long = Data((0..<(RoutingImportedFIR.maxTaps + 1)).map { _ in "0.001" }.joined(separator: "\n").utf8)
        XCTAssertThrowsError(try RoutingFIRImport.parse(long, fileName: "a.txt", sessionRate: rate)) {
            XCTAssertEqual($0 as? RoutingFIRImportError, .tooManyTaps(RoutingImportedFIR.maxTaps + 1))
        }
    }

    func testWAVAtAnotherRateIsRefusedByNameAndNeverResampled() throws {
        let wav = MeasurementFormats.encodeWAV(taps(), sampleRate: 44_100)
        let ok = try RoutingFIRImport.parse(wav, fileName: "ir.wav", sessionRate: 44_100)
        XCTAssertEqual(ok.taps.count, 300)
        XCTAssertEqual(ok.taps[40], 0.5, accuracy: 1e-6)
        XCTAssertThrowsError(try RoutingFIRImport.parse(wav, fileName: "ir.wav", sessionRate: 96_000)) { error in
            XCTAssertEqual(error as? RoutingFIRImportError, .rateMismatch(file: "ir.wav", fileRate: 44_100, sessionRate: 96_000))
            XCTAssertTrue((error as? RoutingFIRImportError)?.errorDescription?.contains("ir.wav") == true)
        }
    }

    func testImportMeasuresDelayLatencyAndResponseAtEveryRate() throws {
        for rate in Self.rates {
            let f = try fir(rate: rate)
            XCTAssertEqual(f.groupDelayFrames, 40)
            XCTAssertEqual(f.latencyFrames, 296)
            XCTAssertEqual(f.latencyMilliseconds, 296 / rate * 1_000, accuracy: 1e-9)
            XCTAssertEqual(f.gridDB.count, RoutingBoostGuard.grid(sampleRate: rate).count, "\(rate)")
            // Near DC the response is the tap sum; the grid starts at 20 Hz.
            let dc = Double(f.taps.reduce(0, +))
            XCTAssertEqual(Double(f.gridDB[0]), 20 * log10(abs(dc)), accuracy: 0.3, "\(rate)")
        }
    }

    // MARK: Model, validation, persistence

    func testStoredWayRoundTripsAndOldWayDecodes() throws {
        var way = RoutedWay(name: "W", endpoint: ep(0))
        way.importedFIR = try fir(rate: 48_000)
        let back = try JSONDecoder().decode(RoutedWay.self, from: JSONEncoder().encode(way))
        XCTAssertEqual(back, way)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(way)) as? [String: Any])
        object.removeValue(forKey: "importedFIR")
        XCTAssertNil(try JSONDecoder().decode(RoutedWay.self, from: JSONSerialization.data(withJSONObject: object)).importedFIR)
    }

    func testValidationRefusesWrongRateConflictAndLatency() throws {
        let ctx = SpeakerRoutingContext(programLanes: 2, subwoofers: 0, sampleRate: 96_000)
        let wrongRate = try fir(rate: 48_000)
        XCTAssertTrue(routing(wrongRate).validate(in: ctx).errors.contains { if case .invalidImportedFIR = $0 { return true } else { return false } })

        var withFIRCrossover = routing(try fir(rate: 96_000))
        withFIRCrossover.speakers[0].ways[0].realisation = .fir
        withFIRCrossover.speakers[0].ways[0].highPass = CrossoverCore.FilterSpec(family: .linkwitzRiley, order: 4, cornerHz: 200)
        XCTAssertTrue(withFIRCrossover.validate(in: ctx).errors.contains { if case .importedFIRConflict = $0 { return true } else { return false } })

        var late = try fir(rate: 96_000)
        late.taps = [Float](repeating: 0, count: 6_000) + [1]
        XCTAssertTrue(routing(late).validate(in: ctx).errors.contains { if case .importedFIRLatency = $0 { return true } else { return false } },
                      "6,256 frames at 96 kHz is 65 ms")
        XCTAssertTrue(routing(try fir(rate: 96_000)).validate(in: ctx).isValid)
    }

    func testEditorImportsRefusesAndClears() throws {
        let m = SpeakerRoutingEditorModel(context: SpeakerRoutingContext(programLanes: 2, subwoofers: 0, sampleRate: 48_000))
        m.addSpeaker(name: "L", source: .program(0), endpoint: ep(0))
        let speaker = m.configuration.speakers[0].id, way = m.configuration.speakers[0].ways[0].id
        XCTAssertNil(m.importFIR(textFile(taps()), fileName: "d.txt", way: way, speaker: speaker))
        XCTAssertEqual(m.configuration.speakers[0].ways[0].importedFIR?.taps.count, 300)
        let wav = MeasurementFormats.encodeWAV(taps(), sampleRate: 96_000)
        let refusal = try XCTUnwrap(m.importFIR(wav, fileName: "other.wav", way: way, speaker: speaker))
        XCTAssertTrue(refusal.contains("other.wav"), refusal)
        XCTAssertEqual(m.configuration.speakers[0].ways[0].importedFIR?.name, "d.txt", "a refused file leaves the old one")
        m.clearImportedFIR(way: way, speaker: speaker)
        XCTAssertNil(m.configuration.speakers[0].ways[0].importedFIR)
        // A linear-phase way refuses an import.
        m.editWay(way, speaker: speaker) {
            $0.realisation = .fir
            $0.highPass = CrossoverCore.FilterSpec(family: .linkwitzRiley, order: 4, cornerHz: 200)
        }
        XCTAssertNotNil(m.importFIR(textFile(taps()), fileName: "d.txt", way: way, speaker: speaker))
    }

    func testGuardCountsTheImportedResponseAtEveryRate() throws {
        for rate in Self.rates {
            var hot = try fir(rate: rate)
            hot.taps = taps().map { $0 * 20 }       // about +26 dB
            hot.gridDB = try (CrossoverCore.importedFIRMagnitudeDB(
                taps: hot.taps, sampleRate: rate, atHz: RoutingBoostGuard.grid(sampleRate: rate))).map { Float($0) }
            let ctx = SpeakerRoutingContext(programLanes: 2, subwoofers: 0, sampleRate: rate, enforceDriverRoles: true)
            let errors = routing(hot).validate(in: ctx).errors
            XCTAssertTrue(errors.contains { if case .boostTooHigh = $0 { return true } else { return false } }, "refused at \(rate)")
            XCTAssertFalse(routing(try fir(rate: rate)).validate(in: ctx).errors.contains {
                if case .boostTooHigh = $0 { return true } else { return false } }, "a flat FIR passes at \(rate)")
        }
    }

    // MARK: Compiler and engine

    func testCompiledStageCarriesTheTapsAndAlignsEveryOutputAtEveryRate() throws {
        for rate in Self.rates {
            let f = try fir(rate: rate)
            let config = try SpeakerRoutingCompiler.compile(routing(f), onto: base(rate: rate))
            let spec = try config.makeSpec()
            let stage = try XCTUnwrap(spec.stages.first { $0.kind == N60_STAGE_DRIVER_FIR.rawValue }, "\(rate)")
            XCTAssertEqual(stage.params, f.taps)
            XCTAssertEqual(stage.capacityFrames, UInt32(f.groupDelayFrames))
            // The other output is padded by the FIR's whole latency.
            let outputs = try XCTUnwrap(config.routing).outputs
            XCTAssertEqual(outputs[0].delayFrames, 0)
            XCTAssertEqual(outputs[1].delayFrames, Double(f.latencyFrames), "\(rate)")
            // Low-latency mode leaves it out, with a note.
            let skipped = try SpeakerRoutingCompiler.compile(routing(f), onto: base(rate: rate), preferLowLatency: true)
            XCTAssertNil(skipped.routing?.outputs[0].driverFIR)
            XCTAssertEqual(skipped.routing?.warnings, [.importedFIRSkipped(way: "W")])
        }
    }

    private func impulseOut(_ config: UnifiedGraphConfiguration, lane: Int, frames: Int) throws -> [Float] {
        let host = try UnifiedGraphHost(spec: config.makeSpec())
        var out: [Float] = []
        var position = 0
        while position < frames {
            var input = [[Float]](repeating: [Float](repeating: 0, count: block), count: Int(host.inputChannels))
            if position == 0 { input[0][0] = 1; input[1][0] = 1 }
            out += try host.processOffline(input: input, frames: block)[lane]
            position += block
        }
        return out
    }

    func testRenderedImpulseIsTheImportedTapsAndOutputsAlignAtEveryRate() throws {
        for rate in Self.rates {
            let f = try fir(rate: rate)
            let config = try SpeakerRoutingCompiler.compile(routing(f), onto: base(rate: rate))
            let left = try impulseOut(config, lane: 2, frames: 1_024)
            for (n, tap) in f.taps.enumerated() {
                XCTAssertEqual(left[256 + n], tap, accuracy: 1e-6, "tap \(n) at \(rate)")
            }
            XCTAssertEqual(left[255], 0, accuracy: 1e-9)
            // The un-filtered neighbour is an impulse delayed to the FIR's peak (256 + the declared group delay).
            let right = try impulseOut(config, lane: 3, frames: 1_024)
            let peak = try XCTUnwrap(right.indices.max { abs(right[$0]) < abs(right[$1]) })
            XCTAssertEqual(peak, f.latencyFrames, "at \(rate)")
            let leftPeak = try XCTUnwrap(left.indices.max { abs(left[$0]) < abs(left[$1]) })
            XCTAssertEqual(leftPeak, peak, "the two outputs' peaks coincide at \(rate)")
        }
    }

    // MARK: G12 and G13: the compiler enforces the commissioning rules

    func testCompilerAppliesDefaultLimitersAndRefusesABrokenRoleOnlyWhenEnforced() throws {
        for rate in Self.rates {
            var plain = routing(nil)
            var base = base(rate: rate)
            base.protection = nil
            let off = try SpeakerRoutingCompiler.compile(plain, onto: base)
            XCTAssertNil(off.routing?.outputs[0].protection, "flags off: no way limiter at \(rate)")
            let on = try SpeakerRoutingCompiler.compile(plain, onto: base, enforceDriverRoles: true)
            XCTAssertNotNil(on.routing?.outputs[0].protection, "the role-default limiter at \(rate)")

            plain.speakers[0].ways[0].role = .tweeter           // a tweeter without a high-pass
            XCTAssertNoThrow(try SpeakerRoutingCompiler.compile(plain, onto: base), "flags off still compiles")
            XCTAssertThrowsError(try SpeakerRoutingCompiler.compile(plain, onto: base, enforceDriverRoles: true)) {
                guard case SpeakerRoutingCompileError.invalid(let errors) = $0 else { return XCTFail("\($0)") }
                XCTAssertTrue(errors.contains { if case .driverHighPassMissing = $0 { return true } else { return false } })
            }
        }
    }

    // MARK: G26: low-latency reaches the editor context

    func testLowLatencyContextShowsTheNoticesAndDropsThePipelineLatency() throws {
        let f = try fir(rate: 48_000)
        var config = routing(f)
        config.speakers[1].ways[0].realisation = .fir
        config.speakers[1].ways[0].highPass = CrossoverCore.FilterSpec(family: .linkwitzRiley, order: 4, cornerHz: 200)
        let m = SpeakerRoutingEditorModel(configuration: config, context: SpeakerRoutingContext(programLanes: 2, subwoofers: 0, sampleRate: 48_000))
        m.updateContext(programLanes: 2, profileSubwoofers: 0, sampleRate: 48_000, lowLatency: true)
        XCTAssertTrue(m.context.lowLatency)
        m.context.enforceDriverRoles = true
        let warnings = m.configuration.validate(in: m.context).warnings
        XCTAssertTrue(warnings.contains(.importedFIRSkipped(way: "L / W")) || warnings.contains { if case .importedFIRSkipped = $0 { return true } else { return false } })
        XCTAssertTrue(warnings.contains { if case .firRealisedAsIIR = $0 { return true } else { return false } })
        let rows = SpeakerRoutingPipeline.rows(m.configuration, context: m.context)
        XCTAssertTrue(rows[0].notes.contains { $0.contains("imported FIR") })
        XCTAssertFalse(rows[0].steps.contains { $0.title == "Imported FIR" })
        m.updateContext(programLanes: 2, profileSubwoofers: 0, sampleRate: 48_000, lowLatency: false)
        let normal = SpeakerRoutingPipeline.rows(m.configuration, context: m.context)
        XCTAssertEqual(normal[0].steps.first { $0.title == "Imported FIR" }?.latencyFrames, Double(f.latencyFrames))
    }

    // MARK: G28: the plot draws the driver EQ and the Linkwitz transform

    func testPlottedWayIncludesDriverEQAndLinkwitzAtEveryRate() throws {
        for rate in Self.rates {
            let m = SpeakerRoutingEditorModel(context: SpeakerRoutingContext(programLanes: 2, subwoofers: 0, sampleRate: rate))
            var way = RoutedWay(name: "W", endpoint: ep(0))
            let plain = try XCTUnwrap(m.wayMagnitudeDB(way, atHz: 1_000))
            way.eq = [RoutingEQSection(type: 0, frequencyHz: 1_000, gainDB: 6, q: 1)]
            XCTAssertEqual(try XCTUnwrap(m.wayMagnitudeDB(way, atHz: 1_000)) - plain, 6, accuracy: 0.05, "peaking EQ at \(rate)")
            way.eq = []
            let lt = RoutingLinkwitz(f0Hz: 80, q0: 0.9, fpHz: 40, qp: 0.5)
            way.linkwitz = lt
            for hz in [20.0, 40, 80, 160] {
                let drawn = try XCTUnwrap(m.wayMagnitudeDB(way, atHz: hz))
                XCTAssertEqual(drawn, RoutingBoostGuard.linkwitzDB(lt, atHz: hz, sampleRate: rate), accuracy: 0.05, "\(hz) Hz at \(rate)")
            }
        }
    }
}
