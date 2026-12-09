import XCTest
@testable import NotchSixty

/// E38 S10 (I4): phase-compensated routed speakers (compiler, validation, editor), and the S9 review follow-ups G43
/// (the picker's key follows the graph's split), G44 (the comparison side does not queue designs; a trailer change is a
/// rebuild) and G45 (old sessions decode).
@MainActor
final class RoutedPhaseCompensationTests: XCTestCase {
    static let standardRates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    override func setUp() {
        super.setUp()
        FeatureFlags().setEnabled(true, for: .crossoverPhaseModes)
    }

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: FeatureFlags.key(for: .crossoverPhaseModes))
        CrossoverPhaseLiveSplit.forget()
        super.tearDown()
    }

    private func ep(_ index: UInt32) -> PhysicalOutputEndpoint { PhysicalOutputEndpoint(deviceUID: "dev", channelIndex: index) }

    private func base(rate: Double, lanes: Int = 1) -> UnifiedGraphConfiguration {
        var c = UnifiedGraphConfiguration(sampleRate: rate, lanes: [UnifiedGraphLane](repeating: UnifiedGraphLane(), count: lanes))
        c.outputProtection = nil
        return c
    }

    private func compensated(_ template: SpeakerRoutingTemplate, crossoverHz: [Double]) -> SpeakerRoutingConfiguration {
        let count = template == .threeWay ? 3 : 2
        var routing = template.build(
            mains: [.init(lane: 0, name: "L", endpoints: (0..<UInt32(count)).map(ep))], crossoverHz: crossoverHz)!
        for i in routing.speakers[0].ways.indices { routing.speakers[0].ways[i].realisation = .phaseCompensated }
        return routing
    }

    /// Designs inline (tests only; the production policy reads the cache).
    private var inlinePolicy: RoutedPhasePolicy {
        RoutedPhasePolicy(budget: .musicOnly, lookup: { RoutedPhaseDesigner.design($0) })
    }

    private func response(_ taps: [Float], hz: Double, rate: Double) -> (re: Double, im: Double) {
        let w = 2 * Double.pi * hz / rate
        var re = 0.0, im = 0.0
        for (n, t) in taps.enumerated() {
            re += Double(t) * cos(w * Double(n))
            im -= Double(t) * sin(w * Double(n))
        }
        return (re, im)
    }

    /// The compiled speaker's summed response (IIR crossovers, trim, polarity, then each way's DRIVER_FIR), with the
    /// common delay `delayFrames` removed: its phase is the residual from linear phase.
    private func residualPhaseDegrees(_ outputs: [UnifiedGraphOutputLane], ways: [RoutedWay], hz: Double, rate: Double,
                                      delayFrames: Int) throws -> (phase: Double, magnitude: Double) {
        var sumRe = 0.0, sumIm = 0.0
        for (output, way) in zip(outputs, ways) {
            var re = pow(10, way.trimDB / 20) * (way.polarityInverted ? -1 : 1), im = 0.0
            for (spec, high) in [(way.highPass, true), (way.lowPass, false)] {
                guard let spec else { continue }
                let r = try CrossoverCore.design(spec, highPass: high, sampleRate: rate).response(atHz: hz)
                (re, im) = (re * r.re - im * r.im, re * r.im + im * r.re)
            }
            if let fir = output.driverFIR {
                let r = response(fir.params, hz: hz, rate: rate)
                (re, im) = (re * r.re - im * r.im, re * r.im + im * r.re)
            }
            sumRe += re
            sumIm += im
        }
        let w = 2 * Double.pi * hz / rate * Double(delayFrames)
        let (re, im) = (sumRe * cos(w) - sumIm * sin(w), sumRe * sin(w) + sumIm * cos(w))
        return (atan2(im, re) * 180 / .pi, hypot(re, im))
    }

    // MARK: Compiler

    func testTwoWayCompensationIsLinearPhaseAndAlignedAtTheStandardRates() throws {
        for rate in Self.standardRates {
            let routing = compensated(.twoWay, crossoverHz: [2_000])
            let config = try SpeakerRoutingCompiler.compile(routing, onto: base(rate: rate), phase: inlinePolicy)
            let compiled = try XCTUnwrap(config.routing, "\(rate)")
            XCTAssertEqual(compiled.warnings, [], "\(rate)")
            XCTAssertEqual(compiled.pendingPhaseDesigns, [])
            let key = try XCTUnwrap(RoutedPhaseDesignKey.make(routing.speakers[0], sampleRate: rate))
            let c = try XCTUnwrap(RoutedPhaseDesigner.design(key).compensation, "\(rate)")
            for output in compiled.outputs {
                let fir = try XCTUnwrap(output.driverFIR, "\(rate): every filtered way carries C")
                XCTAssertEqual(fir.params, c.taps, "\(rate): the speaker's one C")
                XCTAssertEqual(Int(fir.groupDelayFrames), c.latencyFrames)
                XCTAssertEqual(Int(fir.latencyFrames), UnifiedGraphBassPhase.firFrames + c.latencyFrames)
                XCTAssertNotNil(output.crossover?.highPass ?? output.crossover?.lowPass, "\(rate): the crossover stays IIR")
                XCTAssertEqual(output.delayFrames, 0, accuracy: 1e-9, "\(rate): equal latency, nothing to align")
            }
            XCTAssertEqual(try config.makeSpec().stages.filter { $0.kind == N60_STAGE_DRIVER_FIR.rawValue }.count, 2)
            for hz in [200.0, 1_000, 2_000, 4_000, 10_000] {
                let r = try residualPhaseDegrees(
                    compiled.outputs, ways: routing.speakers[0].ways, hz: hz, rate: rate, delayFrames: c.latencyFrames)
                XCTAssertLessThan(abs(r.phase), 10, "\(rate) Hz at \(hz) Hz: the sum is linear phase")
                XCTAssertEqual(r.magnitude, 1, accuracy: 0.12, "\(rate) Hz at \(hz) Hz: the sum stays flat")
            }
        }
    }

    func testThreeWayCompensationIsLinearPhase() throws {
        for rate in [48_000.0, 192_000] {
            var routing = compensated(.threeWay, crossoverHz: [300, 3_000])
            routing.speakers[0].ways[1].polarityInverted = true
            routing.speakers[0].ways[1].trimDB = -1
            let config = try SpeakerRoutingCompiler.compile(routing, onto: base(rate: rate), phase: inlinePolicy)
            let compiled = try XCTUnwrap(config.routing)
            XCTAssertEqual(compiled.warnings, [], "\(rate)")
            let key = try XCTUnwrap(RoutedPhaseDesignKey.make(routing.speakers[0], sampleRate: rate))
            XCTAssertEqual(key.branches.count, 3)
            XCTAssertEqual(key.branches[1].inverted, true, "polarity is part of the design")
            let c = try XCTUnwrap(RoutedPhaseDesigner.design(key).compensation)
            XCTAssertEqual(compiled.outputs.compactMap(\.driverFIR).count, 3)
            for hz in [500.0, 1_000, 5_000] {
                let r = try residualPhaseDegrees(
                    compiled.outputs, ways: routing.speakers[0].ways, hz: hz, rate: rate, delayFrames: c.latencyFrames)
                XCTAssertLessThan(abs(r.phase), 10, "\(rate) Hz at \(hz) Hz")
            }
        }
    }

    func testAboveTheCrossoverWeightsFromTheLowestLowPass() throws {
        var routing = compensated(.threeWay, crossoverHz: [300, 3_000])
        XCTAssertNil(RoutedPhaseDesignKey.make(routing.speakers[0], sampleRate: 48_000)?.aboveHz, "Full by default")
        routing.speakers[0].phaseCompensation = .aboveCrossover
        XCTAssertEqual(RoutedPhaseDesignKey.make(routing.speakers[0], sampleRate: 48_000)?.aboveHz, 300)
    }

    func testWithoutAPolicyOrInLowLatencyCompensatedWaysCompileAsMinimumPhase() throws {
        let routing = compensated(.twoWay, crossoverHz: [2_000])
        var iir = routing
        for i in iir.speakers[0].ways.indices { iir.speakers[0].ways[i].realisation = .iir }
        let reference = try SpeakerRoutingCompiler.compile(iir, onto: base(rate: 48_000))
        let cases: [(RoutedPhasePolicy?, Bool, PhaseCompensationSkipReason)] = [
            (nil, false, .unavailable),
            (inlinePolicy, true, .lowLatency),
            (RoutedPhasePolicy(videoMode: true, lookup: { RoutedPhaseDesigner.design($0) }), false, .lowLatency),
        ]
        for (policy, lowLatency, reason) in cases {
            let config = try SpeakerRoutingCompiler.compile(
                routing, onto: base(rate: 48_000), preferLowLatency: lowLatency, phase: policy)
            XCTAssertEqual(config.routing?.outputs, reference.routing?.outputs, "\(reason): the graph is the IIR one")
            XCTAssertEqual(config.routing?.warnings, [.phaseCompensationSkipped(speaker: "L", reason: reason)])
        }
    }

    func testAPendingDesignIsReportedAndOverBudgetPlaysMinimum() throws {
        let routing = compensated(.twoWay, crossoverHz: [2_000])
        let pending = try SpeakerRoutingCompiler.compile(
            routing, onto: base(rate: 48_000), phase: RoutedPhasePolicy(lookup: { _ in nil }))
        let key = try XCTUnwrap(RoutedPhaseDesignKey.make(routing.speakers[0], sampleRate: 48_000))
        XCTAssertEqual(pending.routing?.pendingPhaseDesigns, [key])
        XCTAssertEqual(pending.routing?.warnings, [.phaseCompensationSkipped(speaker: "L", reason: .designing)])
        XCTAssertTrue(pending.routing?.outputs.allSatisfy { $0.driverFIR == nil } ?? false)

        let huge = CrossoverCore.PhaseCompensation(
            latencyFrames: 48_000, taps: [Float](repeating: 0, count: 96_001), allpassDeviationDB: 0, groupDelayErrorMS: 0)
        let over = try SpeakerRoutingCompiler.compile(
            routing, onto: base(rate: 48_000), phase: RoutedPhasePolicy(budget: .standard, lookup: { _ in .designed(huge) }))
        guard case .phaseCompensationSkipped(_, .overBudget(let ms?))? = over.routing?.warnings.first else {
            return XCTFail("over budget: \(String(describing: over.routing?.warnings))")
        }
        XCTAssertGreaterThan(ms, 1_000)
        XCTAssertTrue(over.routing?.outputs.allSatisfy { $0.driverFIR == nil } ?? false)
        let failed = try SpeakerRoutingCompiler.compile(
            routing, onto: base(rate: 48_000), phase: RoutedPhasePolicy(lookup: { _ in .failed }))
        XCTAssertEqual(failed.routing?.warnings, [.phaseCompensationSkipped(speaker: "L", reason: .designFailed)])
    }

    func testAMixedSpeakerIsNotCompensated() throws {
        var routing = compensated(.twoWay, crossoverHz: [2_000])
        routing.speakers[0].ways[0].realisation = .iir
        XCTAssertNil(RoutedPhaseDesignKey.make(routing.speakers[0], sampleRate: 48_000))
        let config = try SpeakerRoutingCompiler.compile(routing, onto: base(rate: 48_000), phase: inlinePolicy)
        XCTAssertTrue(config.routing?.outputs.allSatisfy { $0.driverFIR == nil } ?? false, "a partial C would break the sum")
    }

    private func driverCapture() -> CrossoverCore.ResponseCapture {
        var hz: [Double] = [], db: [Double] = []
        var f = 20.0
        while f <= 20_000 {
            hz.append(f)
            db.append(88 + 4 * exp(-pow(log2(f / 1_200), 2) * 4))
            f *= pow(2, 1.0 / 48)
        }
        return .init(frequenciesHz: hz, levelsDB: db)
    }

    func testALinearisedWayMergesCWithItsMinimumPhaseFIR() throws {
        let rate = 48_000.0
        var routing = compensated(.twoWay, crossoverHz: [3_000])
        routing.speakers[0].ways[1].linearisation = RoutedWayLinearisation(nearField: driverCapture())
        var iir = routing
        for i in iir.speakers[0].ways.indices { iir.speakers[0].ways[i].realisation = .iir }
        let minimum = try SpeakerRoutingCompiler.compile(iir, onto: base(rate: rate))
        let lin = try XCTUnwrap(minimum.routing?.outputs[1].driverFIR)
        let config = try SpeakerRoutingCompiler.compile(routing, onto: base(rate: rate), phase: inlinePolicy)
        let compiled = try XCTUnwrap(config.routing)
        XCTAssertEqual(compiled.warnings, [])
        let c = try XCTUnwrap(RoutedPhaseDesigner.design(
            XCTUnwrap(RoutedPhaseDesignKey.make(routing.speakers[0], sampleRate: rate))).compensation)
        let merged = try XCTUnwrap(compiled.outputs[1].driverFIR)
        let product = MIMOUnroutedPlantModel.convolve(c.taps, lin.params)
        XCTAssertEqual(merged.params.count, c.taps.count + lin.params.count - 1)
        for (a, b) in zip(merged.params, product) { XCTAssertEqual(a, b, accuracy: 1e-6) }
        XCTAssertEqual(merged.latencyFrames, lin.latencyFrames + UInt32(c.latencyFrames))
        XCTAssertEqual(compiled.outputs[0].driverFIR?.params, c.taps)
        let totals = compiled.outputs.map { $0.delayFrames + Double($0.driverFIR?.latencyFrames ?? 0) }
        XCTAssertEqual(totals[0], totals[1], accuracy: 0.5, "outputs aligned")
    }

    // MARK: Validation, export and editor

    func testAnImportedFIRIsRefusedOnACompensatedWay() throws {
        var routing = compensated(.twoWay, crossoverHz: [2_000])
        routing.speakers[0].ways[0].importedFIR = RoutingImportedFIR(name: "x", sampleRate: 48_000, taps: [1], gridDB: [])
        let v = routing.validate(in: SpeakerRoutingContext(programLanes: 1, subwoofers: 0, sampleRate: 48_000))
        XCTAssertTrue(v.errors.contains(.importedFIRConflict(way: routing.speakers[0].ways[0].name.isEmpty
            ? routing.speakers[0].ways[0].id.uuidString : routing.speakers[0].ways[0].name)), "\(v.errors)")

        let m = SpeakerRoutingEditorModel(
            configuration: compensated(.twoWay, crossoverHz: [2_000]),
            context: SpeakerRoutingContext(programLanes: 1, subwoofers: 0, sampleRate: 48_000))
        let speaker = m.configuration.speakers[0]
        XCTAssertNotNil(m.importFIR(Data("1\n".utf8), fileName: "x.txt", way: speaker.ways[0].id, speaker: speaker.id))
    }

    func testThePickerOffersCompensationOnlyWithTheFlag() {
        XCTAssertEqual(SpeakerRoutingEditorModel.realisationOptions(.iir, flagOn: false), [.iir, .fir])
        XCTAssertEqual(SpeakerRoutingEditorModel.realisationOptions(.iir, flagOn: true), [.iir, .fir, .phaseCompensated])
        XCTAssertEqual(SpeakerRoutingEditorModel.realisationOptions(.compensated, flagOn: false), [.iir, .fir, .phaseCompensated],
                       "a stored choice still shows")
    }

    func testTheEditorSetsCompensationAndShowsTheDesignsLatency() async throws {
        var routing = compensated(.twoWay, crossoverHz: [2_000])
        for i in routing.speakers[0].ways.indices { routing.speakers[0].ways[i].realisation = .iir }
        // An unusual corner so the shared cache has nothing for it yet.
        routing.speakers[0].ways[0].lowPass?.cornerHz = 2_017
        routing.speakers[0].ways[1].highPass?.cornerHz = 2_017
        let m = SpeakerRoutingEditorModel(
            configuration: routing, context: SpeakerRoutingContext(programLanes: 1, subwoofers: 0, sampleRate: 48_000))
        let id = m.configuration.speakers[0].id
        XCTAssertNil(m.phaseCompensationDesign(m.configuration.speakers[0]), "not compensated")
        m.setRealisation(.phaseCompensated, speaker: id)
        XCTAssertEqual(m.realisationChoice(m.configuration.speakers[0]), .compensated)
        m.setPhaseCompensation(.aboveCrossover, speaker: id)
        XCTAssertEqual(m.configuration.speakers[0].phaseCompensation, .aboveCrossover)
        let revision = m.phaseDesignRevision
        XCTAssertNil(m.phaseCompensationDesign(m.configuration.speakers[0]), "reading never queues a design (G55)")
        m.requestPhaseCompensationDesign(m.configuration.speakers[0])
        let deadline = Date().addingTimeInterval(60)
        while m.phaseDesignRevision == revision, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        let outcome = try XCTUnwrap(m.phaseCompensationDesign(m.configuration.speakers[0]))
        XCTAssertTrue(ProductionRoutingEditorView.compensationFigure(outcome, sampleRate: 48_000).hasPrefix("Adds "))
        let key = try XCTUnwrap(RoutedPhaseDesignKey.make(m.configuration.speakers[0], sampleRate: 48_000))
        XCTAssertEqual(outcome, RoutedPhaseDesigner.design(key), "the editor's figure uses the compiler's key")
        m.setPhaseCompensation(.full, speaker: id)
        XCTAssertNil(m.configuration.speakers[0].phaseCompensation, "Full stores nothing")
    }

    func testOldProfilesDecodeAndTheWarningReads() throws {
        let routing = compensated(.twoWay, crossoverHz: [2_000])
        let text = try XCTUnwrap(String(data: JSONEncoder().encode(routing), encoding: .utf8))
        XCTAssertFalse(text.contains("phaseCompensation\""), "Full is not stored")
        let round = try JSONDecoder().decode(SpeakerRoutingConfiguration.self, from: JSONEncoder().encode(routing))
        XCTAssertEqual(round, routing)
        XCTAssertTrue(SpeakerRoutingEditorModel.describe(
            SpeakerRoutingWarning.phaseCompensationSkipped(speaker: "L", reason: .unavailable)).hasPrefix("L: "))
        let export = CamillaDSPRouting.exportRouting(routing, context: SpeakerRoutingContext(programLanes: 1, subwoofers: 0, sampleRate: 48_000))
        XCTAssertTrue(export.warnings.contains { $0.contains("phase compensation is left out") })
    }

    // MARK: G43, G44, G45

    func testThePickerKeyFollowsTheGraphsSplit() throws {
        var bass = BassManagementConfiguration()
        bass.enabled = true
        bass.frequencyHz = 91
        let folded = UnifiedGraphBassManagement(
            crossoverHz: 91, filterSpec: [Float(N60_GRAPH_FILTER_BUTTERWORTH), 2, Float(N60_GRAPH_FILTER_BUTTERWORTH), 2],
            subwoofers: [UnifiedGraphSubwoofer()])
        CrossoverPhaseLiveSplit.record(bass: bass, graphBass: folded, sampleRate: 48_000)
        let inputs = CrossoverPhaseFigures.Inputs(crossoverHz: 91, slope: bass.topology, sampleRate: 48_000)
        XCTAssertEqual(inputs.key(.linear), BassPhaseDesignKey(
            mode: .linear, compensation: .full, highPass: BassPhaseDesignKey.split(of: folded)!.highPass,
            lowPass: BassPhaseDesignKey.split(of: folded)!.lowPass, sampleRate: 48_000), "the graph's folded split")
        let other = CrossoverPhaseFigures.Inputs(crossoverHz: 91, slope: bass.topology, sampleRate: 96_000)
        XCTAssertEqual(other.highPass, BassPhaseDesignKey.split(crossoverHz: 91, slope: bass.topology).highPass,
                       "another rate is not the setting playing")
        let unfolded = UnifiedGraphBassManagement(crossoverHz: 91, subwoofers: [UnifiedGraphSubwoofer()])
        XCTAssertTrue(BassPhaseDesignKey.split(crossoverHz: 91, slope: .linkwitzRiley24) == BassPhaseDesignKey.split(of: unfolded)!,
                      "the default split is the graph's rule")
    }

    func testTheComparisonSideQueuesNoDesigns() throws {
        let engine = AudioIOEngine()
        var bass = BassManagementConfiguration()
        bass.enabled = true
        bass.frequencyHz = 87.3
        CrossoverPhaseChoice(mode: .linear, budget: .musicOnly, videoMode: false).write(to: &bass)
        var configuration = base(rate: 44_100)
        configuration.bassManagement = UnifiedGraphBassManagement(crossoverHz: 87.3, subwoofers: [UnifiedGraphSubwoofer()])
        let key = try XCTUnwrap(CrossoverPhaseResolver.key(graphBass: configuration.bassManagement!, bass: bass, sampleRate: 44_100))
        CrossoverPhaseLiveSplit.forget()
        engine.applyCrossoverPhase(to: &configuration, bass: bass, sampleRate: 44_100, requestDesigns: false)
        XCTAssertFalse(BassPhaseDesignCache.shared.isPending(key), "an analysed side queues nothing")
        XCTAssertNil(BassPhaseDesignCache.shared.cached(key))
        XCTAssertNil(CrossoverPhaseLiveSplit.recorded, "nor records the live split")
        XCTAssertNil(configuration.bassManagement?.phase)
    }

    func testATrailerTapsChangeIsARebuildNotALivePost() throws {
        func spec(_ tap: Float) throws -> UnifiedGraphSpec {
            var c = base(rate: 48_000, lanes: 2)
            c.bassManagement = UnifiedGraphBassManagement(crossoverHz: 80, subwoofers: [UnifiedGraphSubwoofer()])
            c.bassManagement?.phase = UnifiedGraphBassPhase(mode: .linear, latencyFrames: 1, mainTaps: [0, tap, 0], bassTaps: [0, 1, 0])
            return try c.makeSpec()
        }
        XCTAssertTrue(try spec(1).hasSameTopology(as: spec(1)))
        XCTAssertFalse(try spec(1).hasSameTopology(as: spec(0.5)), "same counts, new taps: a rebuild")
        var gain = base(rate: 48_000, lanes: 2)
        gain.bassManagement = UnifiedGraphBassManagement(crossoverHz: 80, subwoofers: [UnifiedGraphSubwoofer()])
        gain.bassManagement?.phase = UnifiedGraphBassPhase(mode: .linear, latencyFrames: 1, mainTaps: [0, 1, 0], bassTaps: [0, 1, 0])
        gain.bassManagement?.redirectDB = -3
        XCTAssertTrue(try spec(1).hasSameTopology(as: gain.makeSpec()), "a live parameter beside the trailer still posts live")
    }

    func testADriverFIRTapsChangeIsARebuild() throws {
        let routing = compensated(.twoWay, crossoverHz: [2_000])
        func spec(_ scale: Float) throws -> UnifiedGraphSpec {
            let c = CrossoverCore.PhaseCompensation(
                latencyFrames: 2, taps: [0, 0, scale, 0, 0], allpassDeviationDB: 0, groupDelayErrorMS: 0)
            return try SpeakerRoutingCompiler.compile(
                routing, onto: base(rate: 48_000), phase: RoutedPhasePolicy(lookup: { _ in .designed(c) })).makeSpec()
        }
        XCTAssertTrue(try spec(1).hasSameTopology(as: spec(1)))
        XCTAssertFalse(try spec(1).hasSameTopology(as: spec(-1)), "new DRIVER_FIR taps of the same length: a rebuild")
    }

    func testOldSetupSessionsDecodeWithoutAPhaseChoice() throws {
        let json = try JSONEncoder().encode(SystemSetupChoices())
        XCTAssertFalse(String(decoding: json, as: UTF8.self).contains("crossoverPhase"))
        XCTAssertNil(try JSONDecoder().decode(SystemSetupChoices.self, from: json).crossoverPhase)
        var chosen = SystemSetupChoices()
        chosen.crossoverPhase = CrossoverPhaseChoice(mode: .compensated, budget: .musicOnly, videoMode: false)
        XCTAssertEqual(try JSONDecoder().decode(SystemSetupChoices.self, from: JSONEncoder().encode(chosen)), chosen)
    }
}
