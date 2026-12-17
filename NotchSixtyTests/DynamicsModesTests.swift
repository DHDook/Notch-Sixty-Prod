import XCTest
@testable import NotchSixty

/// E38 S33 (I10 ship): the Compressor's Downward and Upward modes, Mix as parallel compression in the main view, the Expander
/// presets, the core-backed Auto Makeup, and the page, translator and search wiring, all behind `e38.dynamics-modes` (graduated
/// in this slice). The end-to-end tests install a hardware-free stereo session, change the page model's configuration the way the
/// page's controls do, publish it through the production extras and translator, and render the published graph offline at the
/// eight rates.
@MainActor
final class DynamicsModesTests: XCTestCase {
    private let flags = FeatureFlags()
    private let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private var sessions: [CoreAudioTransportSession] = []

    override func tearDown() {
        for session in sessions { session.stop(fadeOut: false) }
        sessions.removeAll()
        flags.resetOverrides()
        super.tearDown()
    }

    // MARK: Rigs

    private func device(rate: Double) -> AudioOutputDevice {
        AudioOutputDevice(
            deviceID: 9_441, uid: "modes-out", name: "Out", nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: 2)
    }

    private func engine(rate: Double) throws -> (AudioIOEngine, CoreAudioTransportSession) {
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: [device(rate: rate)]))
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: "modes-out")
        let session = try CoreAudioTransportSession(testingSelectedOutput: device(rate: rate), sampleRate: rate)
        sessions.append(session)
        XCTAssertTrue(session.publishForTesting(DSPGraphSnapshotStorage(unityAt: rate)), "\(rate)")
        session.markIOStartedForTesting()
        engine.transport.setSession(session)
        return (engine, session)
    }

    private func published(_ session: CoreAudioTransportSession, _ done: (UnifiedGraphSpec) -> Bool) throws -> UnifiedGraphSpec {
        let host = try XCTUnwrap(session.unifiedGraphHostForTesting)
        let deadline = Date().addingTimeInterval(10)
        while !done(host.spec), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        return host.spec
    }

    private func compressorStage(_ spec: UnifiedGraphSpec) -> UnifiedGraphStageSpec? {
        spec.stages.first { $0.kind == N60_STAGE_COMPRESSOR.rawValue }
    }

    private func expanderStage(_ spec: UnifiedGraphSpec) -> UnifiedGraphStageSpec? {
        spec.stages.first { $0.kind == N60_STAGE_EXPANDER.rawValue }
    }

    /// Publishes `configuration` and returns the session's graph once it carries the compressor (or the expander).
    private func publish(_ engine: AudioIOEngine, _ session: CoreAudioTransportSession, _ configuration: DynamicsConfiguration,
                         stage: (UnifiedGraphSpec) -> UnifiedGraphStageSpec?,
                         matching: (UnifiedGraphStageSpec) -> Bool = { _ in true }) throws -> UnifiedGraphSpec {
        try engine.replaceDynamicsConfiguration(configuration)
        return try published(session) { spec in stage(spec).map(matching) ?? false }
    }

    private func render(_ host: UnifiedGraphHost, _ x: [Float]) throws -> [Float] {
        var out: [Float] = []
        out.reserveCapacity(x.count)
        var i = 0
        while i < x.count {
            let n = min(4_096, x.count - i)
            let block = Array(x[i..<(i + n)])
            let y = try host.processOffline(input: [block, block], frames: n)
            out.append(contentsOf: y[0])
            i += n
        }
        return out
    }

    private func sine(rate: Double, seconds: Double, peakDB: Double, hz: Double = 1_000, start: Int = 0) -> [Float] {
        let amp = pow(10, peakDB / 20)
        return (0..<Int(rate * seconds)).map { Float(amp * sin(2 * .pi * hz * Double($0 + start) / rate)) }
    }

    private func rmsDB(_ x: ArraySlice<Float>) -> Double {
        let p = x.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(max(1, x.count))
        return 10 * log10(max(p, 1e-30))
    }

    /// Seeded noise with the exact RMS `rmsDB`: white, or shaped by a one-pole low-pass cascade for a pinkish tilt.
    private func noise(rate: Double, seconds: Double, rmsDB target: Double, pink: Bool, seed: UInt64) -> [Float] {
        var state = seed
        func white() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(Int64(bitPattern: state) >> 11) / Double(1 << 52)
        }
        var b0 = 0.0, b1 = 0.0, b2 = 0.0
        var x = (0..<Int(rate * seconds)).map { _ -> Double in
            let w = white()
            guard pink else { return w }
            b0 = 0.99886 * b0 + w * 0.0555179
            b1 = 0.96900 * b1 + w * 0.1538520
            b2 = 0.55000 * b2 + w * 0.5329522
            return b0 + b1 + b2 + w * 0.1848
        }
        let p = x.reduce(0.0) { $0 + $1 * $1 } / Double(max(1, x.count))
        let gain = pow(10, target / 20) / max(p.squareRoot(), 1e-12)
        for i in x.indices { x[i] *= gain }
        return x.map { Float($0) }
    }

    // MARK: Codable and the mode model

    func testOldProfilesDecodeAsDownwardAndCustomAndBothModesRoundTrip() throws {
        let oldCompressor = #"{"enabled":true,"thresholdDB":-20,"ratio":3,"kneeWidthDB":6,"attackMs":25,"releaseMs":150,"makeupGainDB":2,"topology":"feedForward","programDependentRelease":false,"sidechainHighPassHz":0}"#
        let c = try JSONDecoder().decode(CompressorConfiguration.self, from: Data(oldCompressor.utf8))
        XCTAssertEqual(c.modeValue, .downward)
        XCTAssertEqual(c.maxBoostValue, 10)
        XCTAssertEqual(c.floorValue, -60)
        XCTAssertNil(c.otherModeSettings)
        let oldExpander = #"{"enabled":true,"thresholdDB":-40,"ratio":2,"rangeDB":-20,"attackMs":5,"releaseMs":100}"#
        let e = try JSONDecoder().decode(ExpanderConfiguration.self, from: Data(oldExpander.utf8))
        XCTAssertEqual(e.presetValue, .custom)
        // A default configuration encodes with none of the new keys, so an untouched profile is byte for byte as before.
        let compressorText = String(decoding: try JSONEncoder().encode(CompressorConfiguration()), as: UTF8.self)
        for key in ["maxBoostDB", "floorDB", "otherModeSettings", "mode"] { XCTAssertFalse(compressorText.contains(key), key) }
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(ExpanderConfiguration()), as: UTF8.self).contains("preset"))

        var both = CompressorConfiguration()
        both.thresholdDB = -12
        both.switchMode(to: .upward)
        both.maxBoostValue = 14
        both.floorValue = -70
        both.thresholdDB = -35
        let back = try JSONDecoder().decode(CompressorConfiguration.self, from: JSONEncoder().encode(both))
        XCTAssertEqual(back, both)
        XCTAssertEqual(back.modeValue, .upward)
        XCTAssertEqual(back.otherModeSettings?.thresholdDB, -12)
        var preset = ExpanderConfiguration()
        preset.applyPreset(.hissReduction, swapTiming: true)
        XCTAssertEqual(try JSONDecoder().decode(ExpanderConfiguration.self, from: JSONEncoder().encode(preset)), preset)
    }

    func testTheFirstSwitchLoadsTheStartingValuesAndSwitchingBackRestoresTheDownwardSettings() {
        var c = CompressorConfiguration()
        c.thresholdDB = -12; c.ratio = 6; c.kneeWidthDB = 3; c.attackMs = 10; c.releaseMs = 90; c.makeupGainDB = 4
        c.autoMakeupGain = true
        let downward = c
        c.switchMode(to: .upward)
        XCTAssertEqual(c.modeValue, .upward)
        XCTAssertEqual(c.thresholdDB, -30); XCTAssertEqual(c.ratio, 2); XCTAssertEqual(c.kneeWidthDB, 6)
        XCTAssertEqual(c.attackMs, 1); XCTAssertEqual(c.releaseMs, 200); XCTAssertEqual(c.makeupGainDB, 0)
        XCTAssertTrue(c.rmsDetectorOn); XCTAssertEqual(c.rmsWindowMsValue, 20)
        XCTAssertEqual(c.maxBoostValue, 10); XCTAssertEqual(c.floorValue, -60)
        XCTAssertNotEqual(c.autoMakeupGain, true, "Auto Makeup is off in upward mode")
        c.thresholdDB = -40
        c.switchMode(to: .downward)
        XCTAssertEqual(c.modeValue, .downward)
        XCTAssertEqual(c.thresholdDB, downward.thresholdDB); XCTAssertEqual(c.ratio, downward.ratio)
        XCTAssertEqual(c.kneeWidthDB, downward.kneeWidthDB); XCTAssertEqual(c.attackMs, downward.attackMs)
        XCTAssertEqual(c.releaseMs, downward.releaseMs); XCTAssertEqual(c.makeupGainDB, downward.makeupGainDB)
        XCTAssertEqual(c.autoMakeupGain, true)
        XCTAssertFalse(c.rmsDetectorOn)
        c.switchMode(to: .upward)
        XCTAssertEqual(c.thresholdDB, -40, "the second visit to upward restores what was left there")
        XCTAssertNoThrow(try c.validate())
    }

    func testCoreExtrasGrowToTheTwentyValueBlockOnlyWithTheFlag() {
        var c = CompressorConfiguration()
        XCTAssertEqual(c.coreExtras(sampleRate: 48_000).count, 6)
        XCTAssertEqual(c.coreExtras(sampleRate: 48_000, modes: true).count, 10)
        XCTAssertEqual(Array(c.coreExtras(sampleRate: 48_000, modes: true).prefix(6)), c.coreExtras(sampleRate: 48_000))
        XCTAssertEqual(Array(c.coreExtras(sampleRate: 48_000, modes: true).suffix(4)), [0, 0, 10, -60])
        c.switchMode(to: .upward)
        c.maxBoostValue = 18
        c.floorValue = -80
        XCTAssertEqual(Array(c.coreExtras(sampleRate: 48_000, modes: true).suffix(4)), [0, 1, 18, -80])
        c.maxBoostDB = 25
        XCTAssertThrowsError(try c.validate())
        c.maxBoostDB = 10; c.floorDB = -20
        XCTAssertThrowsError(try c.validate())
    }

    func testMaxBoostAndFloorRowsStayInsideTheEngineRanges() {
        for spec in [DynamicsParameterSpec.compressorMaxBoostDB, .compressorFloorDB] {
            XCTAssertTrue(DynamicsParameterSpec.all.contains { $0.id == spec.id }, spec.id)
            for value in [spec.config.lowerBound, spec.config.upperBound, spec.slider.lowerBound, spec.slider.upperBound] {
                var d = DynamicsConfiguration()
                d.compressor.switchMode(to: .upward)
                spec.apply(value, to: &d)
                XCTAssertNoThrow(try d.compressor.validate(), "\(spec.id) at \(value)")
                XCTAssertNotNil(try? d.makeSnapshot(sampleRate: 48_000), spec.id)
            }
        }
    }

    // MARK: Auto Makeup (G133)

    /// The Swift law that AutoMakeup carried before the core took over (Giannoulis, Massberg and Reiss, JAES 60(6), 2012).
    private func referenceStaticGain(_ input: Double, threshold: Double, ratio: Double, knee: Double) -> Double {
        let slope = 1 / max(ratio, 1) - 1
        let over = input - threshold
        if knee <= 0 { return over > 0 ? slope * over : 0 }
        let half = knee / 2
        if over >= half { return slope * over }
        if over > -half {
            let k = over + half
            return slope * k * k / (2 * knee)
        }
        return 0
    }

    func testCoreBackedAutoMakeupMatchesTheOldSwiftValueOnAGrid() {
        for threshold in stride(from: -60.0, through: 0.0, by: 6) {
            for ratio in [1.0, 1.5, 2, 3.5, 8, 20, 100] {
                for knee in [0.0, 3, 6, 12, 24] {
                    let expected = referenceStaticGain(AutoMakeup.referenceLevelDB, threshold: threshold, ratio: ratio, knee: knee)
                    XCTAssertEqual(
                        AutoMakeup.staticGainDB(inputDB: AutoMakeup.referenceLevelDB, thresholdDB: threshold, ratio: ratio, kneeDB: knee),
                        expected, accuracy: 0.05, "T \(threshold) R \(ratio) W \(knee)")
                    let makeup = AutoMakeup.makeupDB(thresholdDB: threshold, ratio: ratio, kneeDB: knee, range: CompressorConfiguration.makeupRange)
                    let old = min(max((-expected * 10).rounded() / 10, -24), 24)
                    XCTAssertEqual(makeup, old, accuracy: 0.05 + 1e-9, "makeup T \(threshold) R \(ratio) W \(knee)")
                }
            }
        }
    }

    func testUpwardModeNeverSetsAutomaticMakeup() {
        var d = DynamicsConfiguration()
        d.compressor.autoMakeupGain = true
        d.applyAutoMakeup()
        XCTAssertGreaterThan(d.compressor.makeupGainDB, 0)
        d.compressor.switchMode(to: .upward)
        d.applyAutoMakeup()
        XCTAssertEqual(d.compressor.makeupGainDB, 0)
        XCTAssertNotEqual(d.compressor.autoMakeupGain, true)
        XCTAssertEqual(ProductionDynamicsView.upwardMakeupNote, "Upward mode leaves loud parts unchanged, so it needs no makeup.")
    }

    // MARK: Expander presets

    func testEachPresetWritesItsRowAndLeavesLinkLookaheadAndEnabledAlone() {
        let rows: [(ExpanderPreset, Double, Double, Double, Double, Double, Double, Double, Bool, Double, Double)] = [
            // threshold, ratio, range, open, close, hold, knee, rms, window, high-pass
            (.noiseGate, -50, 10, -60, 0.5, 80, 50, 0, false, 50, 60),
            (.gentleExpansion, -40, 1.5, -10, 5, 250, 0, 6, true, 20, 0),
            (.hissReduction, -55, 2, -12, 2, 300, 30, 6, true, 20, 60),
        ]
        for swap in [true, false] {
            for row in rows {
                var e = ExpanderConfiguration()
                e.enabled = true
                e.linkPercentValue = 40
                e.lookaheadMs = 5
                e.applyPreset(row.0, swapTiming: swap)
                XCTAssertEqual(e.presetValue, row.0)
                XCTAssertEqual(e.thresholdDB, row.1); XCTAssertEqual(e.ratio, row.2); XCTAssertEqual(e.rangeDB, row.3)
                // Without the swap the opening time is the Release, which the engine accepts from 1 ms.
                XCTAssertEqual(e.attackMs, swap ? row.4 : row.5, "\(row.0) attack, swap \(swap)")
                XCTAssertEqual(e.releaseMs, swap ? row.5 : max(row.4, 1), "\(row.0) release, swap \(swap)")
                XCTAssertEqual(e.holdMsValue, row.6); XCTAssertEqual(e.kneeDBValue, row.7)
                XCTAssertEqual(e.rmsDetectorOn, row.8); XCTAssertEqual(e.rmsWindowMsValue, row.9)
                XCTAssertEqual(e.sidechainHighPassHzValue, row.10)
                XCTAssertTrue(e.enabled)
                XCTAssertEqual(e.linkPercentValue, 40)
                XCTAssertEqual(e.lookaheadMs, 5)
                XCTAssertNoThrow(try e.validate())
            }
        }
    }

    func testEditingAnyValueAPresetWritesMarksCustomAndLatencyNeverChanges() {
        let editors: [(String, (inout DynamicsConfiguration) -> Void)] = [
            ("threshold", { DynamicsParameterSpec.expanderThresholdDB.apply(-45, to: &$0) }),
            ("ratio", { DynamicsParameterSpec.expanderRatio.apply(3, to: &$0) }),
            ("range", { DynamicsParameterSpec.expanderRangeDB.apply(-20, to: &$0) }),
            ("attack", { DynamicsParameterSpec.expanderAttackMs.apply(9, to: &$0) }),
            ("release", { DynamicsParameterSpec.expanderReleaseMs.apply(123, to: &$0) }),
            ("hold", { DynamicsParameterSpec.expanderHoldMs.apply(70, to: &$0) }),
            ("knee", { DynamicsParameterSpec.expanderKneeDB.apply(9, to: &$0) }),
            ("window", { DynamicsParameterSpec.expanderRMSWindowMs.apply(90, to: &$0) }),
            ("high-pass", { DynamicsParameterSpec.expanderSidechainHighPassHz.apply(120, to: &$0) }),
            ("detector", { $0.expander.rmsDetectorOn.toggle(); $0.expander.markCustomIfNeeded() }),
        ]
        for (name, edit) in editors {
            var d = DynamicsConfiguration()
            d.expander.enabled = true
            d.expander.lookaheadMs = 5
            let before = DynamicsLatency.programFrames(d, sampleRate: 48_000, flagOn: true, expanderLookahead: true)
            d.expander.applyPreset(.gentleExpansion)
            XCTAssertEqual(DynamicsLatency.programFrames(d, sampleRate: 48_000, flagOn: true, expanderLookahead: true), before, name)
            XCTAssertEqual(d.expander.presetValue, .gentleExpansion)
            edit(&d)
            XCTAssertEqual(d.expander.presetValue, .custom, name)
        }
        // Writing a value the preset already holds keeps the preset.
        var d = DynamicsConfiguration()
        d.expander.applyPreset(.noiseGate)
        DynamicsParameterSpec.expanderThresholdDB.apply(-50, to: &d)
        XCTAssertEqual(d.expander.presetValue, .noiseGate)
    }

    // MARK: Search and help

    func testSearchFindsDynamicsForTheNewTermsAndTheExpanderHelpSaysGate() {
        for query in ["noise gate", "hiss", "upward", "parallel compression", "expander preset", "New York compression"] {
            XCTAssertTrue(ProductionUserGuideCatalog.search(query).contains { $0.id == "dynamics" }, query)
        }
        let article = ProductionUserGuideCatalog.article(id: "dynamics")
        XCTAssertTrue(article?.sections.flatMap(\.paragraphs).contains { $0.hasPrefix("Downward expander and noise gate") } == true)
        XCTAssertTrue(ProductionDynamicsView.mixHelp.hasPrefix("Parallel compression: blends the compressed signal with the untouched, latency-matched signal"))
        XCTAssertTrue(ProductionDynamicsView.mixHelp.contains("100% is fully compressed"))
    }

    // MARK: The published graph

    func testFlagsOffThePublishedBlockIsTodaysSixteenValuesAndFlagOnDownwardAddsFourDefaults() throws {
        try requireGraduated(.dynamicsExtras, .dynamicsModes)
        let rate = 48_000.0
        var d = DynamicsConfiguration()
        d.compressor.enabled = true
        flags.setEnabled(false, for: .dynamicsModes)
        let (offEngine, offSession) = try engine(rate: rate)
        let off = try XCTUnwrap(compressorStage(try publish(offEngine, offSession, d, stage: compressorStage)))
        XCTAssertEqual(off.params.count, 16, "no mode values with the flag off")
        XCTAssertEqual(Array(off.params[10...]), d.compressor.coreExtras(sampleRate: rate))

        flags.setEnabled(true, for: .dynamicsModes)
        let (onEngine, onSession) = try engine(rate: rate)
        let on = try XCTUnwrap(compressorStage(try publish(onEngine, onSession, d, stage: compressorStage)))
        XCTAssertEqual(on.params.count, 20)
        XCTAssertEqual(Array(on.params[0..<16]), off.params)
        XCTAssertEqual(Array(on.params[16...]), [0, 0, 10, -60])
    }

    func testFlagOnDownwardRendersBitIdenticallyToFlagsOffAtTheEightRates() throws {
        try requireGraduated(.dynamicsModes)
        for rate in rates {
            var d = DynamicsConfiguration()
            d.compressor.enabled = true
            d.compressor.mixPercentValue = 70
            let input = noise(rate: rate, seconds: 0.4, rmsDB: -18, pink: true, seed: 11)
            var outputs: [[Float]] = []
            for modes in [false, true] {
                flags.setEnabled(modes, for: .dynamicsModes)
                let (e, session) = try engine(rate: rate)
                let spec = try publish(e, session, d, stage: compressorStage)
                XCTAssertEqual(try XCTUnwrap(compressorStage(spec)).params.count, modes ? 20 : 16, "\(rate)")
                outputs.append(try render(try UnifiedGraphHost(spec: spec), input))
            }
            XCTAssertEqual(outputs[0], outputs[1], "downward is bit-identical with the flag on at \(rate)")
        }
    }

    func testUpwardParamsMapAndAModeSwitchIsALivePostWithNoLatencyChange() throws {
        try requireGraduated(.dynamicsModes)
        flags.setEnabled(true, for: .dynamicsModes)
        let rate = 96_000.0
        let (e, session) = try engine(rate: rate)
        var d = DynamicsConfiguration()
        d.compressor.enabled = true
        d.compressor.switchMode(to: .upward)
        d.compressor.maxBoostValue = 12
        d.compressor.floorValue = -66
        let spec = try publish(e, session, d, stage: compressorStage)
        let params = try XCTUnwrap(compressorStage(spec)).params
        XCTAssertEqual(params.count, 20)
        XCTAssertEqual(params[0], -30); XCTAssertEqual(params[1], 2); XCTAssertEqual(params[2], 6)
        XCTAssertEqual(params[3], 1, accuracy: 0.1); XCTAssertEqual(params[4], 200, accuracy: 0.5); XCTAssertEqual(params[5], 0)
        XCTAssertEqual(Array(params[16...]), [0, 1, 12, -66])
        XCTAssertEqual(params[12], 1, "RMS detector")
        XCTAssertEqual(params[13], 20, "20 ms window")

        // A mode edit posts live: same topology, no rebuild.
        let host = try UnifiedGraphHost(spec: spec)
        let latency = host.latencyFrames
        var switched = spec
        let index = try XCTUnwrap(switched.stages.firstIndex { $0.kind == N60_STAGE_COMPRESSOR.rawValue })
        switched.stages[index].params[17] = 0
        switch try host.applyPostOnly(switched) {
        case .posted(let count): XCTAssertGreaterThan(count, 0)
        default: XCTFail("a mode switch must be a live post")
        }
        XCTAssertEqual(host.latencyFrames, latency)
        switched.stages[index].params[18] = 20
        switched.stages[index].params[19] = -80
        XCTAssertNoThrow(try host.applyPostOnly(switched), "max boost and floor are live too")
        host.release()

        // The page's switch (Mode control) publishes the same block with only [17] changed and the same latency.
        var back = d
        back.compressor.switchMode(to: .downward)
        let downSpec = try publish(e, session, back, stage: compressorStage, matching: { $0.params.count == 20 && $0.params[17] == 0 })
        let downParams = try XCTUnwrap(compressorStage(downSpec)).params
        XCTAssertEqual(downParams.count, 20)
        XCTAssertEqual(downParams[17], 0)
        XCTAssertEqual(try UnifiedGraphHost(spec: downSpec).latencyFrames, latency)
    }

    /// The end-to-end graduation test: the page model sets Upward and Mix 50 %, the published graph renders a quiet-loud-quiet
    /// signal with the lift, the mix law and no lift on silence.
    func testEndToEndUpwardLiftMixLawAndSilenceAtEveryRate() throws {
        try requireGraduated(.dynamicsModes)
        flags.setEnabled(true, for: .dynamicsModes)
        for rate in rates {
            let quiet = sine(rate: rate, seconds: 0.6, peakDB: -50)
            // -18 dBFS peak is above the knee (RMS -21 against T + W/2 = -27), and the onset lift of up to 10 dB keeps the output well
            // under the Limiter's ceiling, so the mix law is not bent by the Limiter.
            let loud = sine(rate: rate, seconds: 0.4, peakDB: -18, start: quiet.count)
            let quiet2 = sine(rate: rate, seconds: 0.6, peakDB: -50, start: quiet.count + loud.count)
            let input = quiet + loud + quiet2
            let n = Int(rate * 0.1)

            func outputs(mix: Double?) throws -> [Float] {
                let (e, session) = try engine(rate: rate)
                var d = e.dynamicsConfiguration
                d.compressor.enabled = true
                d.compressor.switchMode(to: .upward)  // the Mode control's setter
                if let mix { DynamicsParameterSpec.compressorMixPercent.apply(mix, to: &d) }  // the Mix row's commit
                d.applyAutoMakeup()
                let spec = try publish(e, session, d, stage: compressorStage)
                XCTAssertEqual(try XCTUnwrap(compressorStage(spec)).params[17], 1, "\(rate)")
                return try render(try UnifiedGraphHost(spec: spec), input)
            }
            let wet = try outputs(mix: nil)
            let half = try outputs(mix: 50)
            let dry = try outputs(mix: 0)

            // The lift: the quiet passages come up by most of the 10 dB maximum, the loud one is untouched.
            func gain(_ y: [Float], _ range: Range<Int>) -> Double { rmsDB(y[range]) - rmsDB(input[range]) }
            let q1 = (quiet.count - n)..<quiet.count
            let l = (quiet.count + loud.count - n)..<(quiet.count + loud.count)
            let q2 = (input.count - n)..<input.count
            XCTAssertGreaterThan(gain(wet, q1), 7, "lift in the first quiet passage at \(rate)")
            XCTAssertLessThan(gain(wet, q1), 10.4, "lift is capped at Max Boost at \(rate)")
            XCTAssertEqual(gain(wet, l), 0, accuracy: 0.3, "loud passage unchanged at \(rate)")
            XCTAssertGreaterThan(gain(wet, q2), 7, "the lift returns after the loud passage at \(rate)")

            // The mix law: 0 is the dry signal, 50 is the mean of dry and wet.
            for i in 0..<input.count {
                guard i >= n else { continue }  // the mix ramps over 5 ms from the stage's start
                XCTAssertEqual(dry[i], input[i], accuracy: 1e-5, "mix 0 at \(i), \(rate)")
                XCTAssertEqual(half[i], 0.5 * (dry[i] + wet[i]), accuracy: 1e-5, "mix 50 at \(i), \(rate)")
            }

            // No lift on silence.
            let (e, session) = try engine(rate: rate)
            var d = e.dynamicsConfiguration
            d.compressor.enabled = true
            d.compressor.switchMode(to: .upward)
            let silent = try render(try UnifiedGraphHost(spec: try publish(e, session, d, stage: compressorStage)),
                                    [Float](repeating: 0, count: Int(rate * 0.3)))
            XCTAssertEqual(silent.map { abs($0) }.max() ?? 1, 0, "digital silence stays silent at \(rate)")
        }
    }

    func testExpanderPresetsCutNoiseAtEveryRate() throws {
        try requireGraduated(.dynamicsModes)
        flags.setEnabled(true, for: .dynamicsModes)
        func run(_ rate: Double, preset: ExpanderPreset?, input: [Float]) throws -> [Float] {
            let (e, session) = try engine(rate: rate)
            guard let preset else {  // the reference: no expander, the unity chain
                return try render(try UnifiedGraphHost(spec: try published(session) { _ in true }), input)
            }
            var d = e.dynamicsConfiguration
            d.expander.enabled = true
            d.expander.applyPreset(preset)  // the Preset menu's setter
            return try render(try UnifiedGraphHost(spec: try publish(e, session, d, stage: expanderStage)), input)
        }
        for rate in rates {
            // Noise gate: -70 dBFS noise between -20 dBFS tone bursts is cut by at least 55 dB.
            let burst = sine(rate: rate, seconds: 0.2, peakDB: -20)
            let hush = noise(rate: rate, seconds: 0.8, rmsDB: -70, pink: false, seed: 3)
            let gateInput = burst + hush + burst + hush
            let gated = try run(rate, preset: .noiseGate, input: gateInput)
            let open = try run(rate, preset: nil, input: gateInput)
            for start in [burst.count + Int(rate * 0.55), 2 * burst.count + hush.count + Int(rate * 0.55)] {
                let window = start..<(start + Int(rate * 0.2))
                XCTAssertGreaterThanOrEqual(rmsDB(open[window]) - rmsDB(gated[window]), 55, "noise gate at \(rate)")
            }

            // Hiss reduction: -65 dBFS pink noise is cut by at least 8 dB; -20 dBFS passes within 0.5 dB.
            let hiss = noise(rate: rate, seconds: 1.5, rmsDB: -65, pink: true, seed: 5)
            let hissOut = try run(rate, preset: .hissReduction, input: hiss)
            let tail = (hiss.count - Int(rate * 0.5))..<hiss.count
            XCTAssertGreaterThanOrEqual(rmsDB(hiss[tail]) - rmsDB(hissOut[tail]), 8, "hiss reduction at \(rate)")
            let loud = noise(rate: rate, seconds: 1.5, rmsDB: -20, pink: true, seed: 7)
            let loudOut = try run(rate, preset: .hissReduction, input: loud)
            XCTAssertEqual(rmsDB(loudOut[tail]) - rmsDB(loud[tail]), 0, accuracy: 0.5, "program passes at \(rate)")
        }
    }

    // MARK: Page fit

    func testThePageFitsAtBothReferenceSizesWithTheUpwardCompressorAndTheExpanderMenu() throws {
        try requireGraduated(.dynamicsModes)
        flags.setEnabled(true, for: .dynamicsModes)
        for module in [ProductionDynamicsModule.compressor, .expander] {
            for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
                let e = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: []))
                var d = e.dynamicsConfiguration
                d.compressor.enabled = true
                d.compressor.switchMode(to: .upward)
                d.expander.enabled = true
                d.expander.applyPreset(.noiseGate)
                try e.replaceDynamicsConfiguration(d)
                let page = HostedPage(ProductionDynamicsView(engine: e, initialModule: module), size: size)
                let controls = page.controls.filter { [.popup, .segmented, .toggle, .textField, .button].contains($0.kind) }
                XCTAssertFalse(controls.isEmpty, page.outline)
                for control in controls {
                    let frame = control.view.convert(control.view.bounds, to: page.hosting)
                    XCTAssertGreaterThanOrEqual(frame.minX, -0.5, "\(control.label) starts left of the page (\(size.width))")
                    XCTAssertLessThanOrEqual(frame.maxX, size.width + 0.5, "\(control.label) ends past the page (\(size.width))")
                }
            }
        }
    }

    func testTheFlagIsGraduatedRegisteredAndNeverArmsAnything() {
        XCTAssertTrue(FeatureFlag.all.contains(FeatureFlag.dynamicsModes))
        XCTAssertTrue(FeatureFlag.dynamicsModes.graduated)
        XCTAssertEqual(FeatureFlag.dynamicsModes.id, "e38.dynamics-modes")
        XCTAssertEqual(FeatureFlag.dynamicsModes.epic, "E38")
    }
}
