import XCTest
@testable import NotchSixty

/// E38 S10 part 2 (I4): phase-compensated routed speakers through the engine. The session-start build
/// (`makeRoutedGraphConfiguration`, G45), the policy the engine passes (G52: flag, Video mode, budget), the republish when a
/// design is ready, the staged MIMO treatment staying off with a C in the graph, the merge cache (G54) and the live-split
/// signal (G55). End to end: the routing editor's choice reaches the published graph and its latency.
@MainActor
final class RoutedPhaseWiringTests: XCTestCase {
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

    /// Stereo mains, each a two-way speaker (outputs 0 and 1, 2 and 3), at an unusual corner so the shared cache has
    /// nothing for it before a test asks.
    private func routing(realisation: RoutingRealisation, corner: Double) -> SpeakerRoutingConfiguration {
        var routing = SpeakerRoutingTemplate.twoWay.build(
            mains: [.init(lane: 0, name: "L", endpoints: [ep(0), ep(1)]), .init(lane: 1, name: "R", endpoints: [ep(2), ep(3)])],
            crossoverHz: [corner])!
        routing.enabled = true
        for s in routing.speakers.indices {
            for w in routing.speakers[s].ways.indices { routing.speakers[s].ways[w].realisation = realisation }
        }
        return routing
    }

    private func device(rate: Double) -> AudioOutputDevice {
        AudioOutputDevice(
            deviceID: 78, uid: "dev", name: "Fixture", nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: 4)
    }

    private func plan(_ routing: SpeakerRoutingConfiguration, rate: Double) throws -> LiveNChannelOutputRoutePlan {
        try routing.makeLivePlan(
            programLayout: .stereo, availableDevices: [device(rate: rate)], sampleRate: rate, selectedOutputUID: "dev",
            bassManagementEnabled: false)
    }

    private func firstKey(_ routing: SpeakerRoutingConfiguration, rate: Double) throws -> RoutedPhaseDesignKey {
        try XCTUnwrap(RoutedPhaseDesignKey.make(routing.speakers[0], sampleRate: rate))
    }

    private func build(
        _ engine: AudioIOEngine, _ routing: SpeakerRoutingConfiguration, rate: Double,
        inputs: AudioIOEngine.LiveGraphInputs? = nil
    ) throws -> UnifiedGraphConfiguration {
        try engine.makeRoutedGraphConfiguration(
            routing: routing, routePlan: try plan(routing, rate: rate), sampleRate: rate,
            inputs: inputs ?? engine.currentLiveGraphInputs)
    }

    // MARK: Session start (G45)

    func testSessionStartPlaysTheCachedCAtTheStandardRates() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "needs a graduated flag on; the nightly flags-off matrix (FC1) covers the flags-off path elsewhere")
        for rate in Self.standardRates {
            let label = "rate \(rate)"
            let compensated = routing(realisation: .phaseCompensated, corner: 1_913)
            let engine = AudioIOEngine()
            engine.transport.setSpeakerRoutingConfiguration(compensated)
            let key = try firstKey(compensated, rate: rate)
            let outcome = RoutedPhaseDesignCache.shared.design(key)
            let c = try XCTUnwrap(outcome.compensation, label)
            let config = try build(engine, compensated, rate: rate)
            let outputs = try XCTUnwrap(config.routing?.outputs, label)
            XCTAssertEqual(outputs.count, 4, label)
            for output in outputs {
                let fir = try XCTUnwrap(output.driverFIR, "\(label): every filtered way carries C")
                XCTAssertEqual(fir.params, c.taps, label)
                XCTAssertEqual(Int(fir.latencyFrames), UnifiedGraphBassPhase.firFrames + c.latencyFrames, label)
            }
            XCTAssertEqual(config.routing?.pendingPhaseDesigns, [], label)
            XCTAssertEqual(config.routing?.warnings, [], label)
            XCTAssertNoThrow(try config.makeSpec(), label)
        }
    }

    func testAMissingDesignIsRequestedAndPlaysMinimumPhaseUntilReady() async throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "needs a graduated flag on; the nightly flags-off matrix (FC1) covers the flags-off path elsewhere")
        let rate = 48_000.0
        let compensated = routing(realisation: .phaseCompensated, corner: 1_877)
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: [device(rate: rate)]))
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: "dev")
        engine.transport.setSpeakerRoutingConfiguration(compensated)
        let key = try firstKey(compensated, rate: rate)
        XCTAssertNil(RoutedPhaseDesignCache.shared.cached(key))
        let first = try build(engine, compensated, rate: rate)
        XCTAssertEqual(first.routing?.pendingPhaseDesigns, [key], "the compile reports what it found missing")
        XCTAssertTrue(first.routing?.outputs.allSatisfy { $0.driverFIR == nil } ?? false, "minimum phase plays meanwhile")
        let deadline = Date().addingTimeInterval(60)
        while RoutedPhaseDesignCache.shared.cached(key) == nil, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertNotNil(RoutedPhaseDesignCache.shared.cached(key), "requested off the main actor by the compile")
        let second = try build(engine, compensated, rate: rate)
        XCTAssertTrue(second.routing?.outputs.allSatisfy { $0.driverFIR != nil } ?? false)
        // The device's other rates follow, so a rate change finds its design ready.
        for other in [96_000.0] {
            let otherKey = key.at(sampleRate: other)
            let wait = Date().addingTimeInterval(120)
            while RoutedPhaseDesignCache.shared.cached(otherKey) == nil, Date() < wait { try await Task.sleep(nanoseconds: 20_000_000) }
            XCTAssertNotNil(RoutedPhaseDesignCache.shared.cached(otherKey), "prepared for \(other)")
        }
    }

    // MARK: Policy (G52)

    func testVideoModeAndTheFlagPlayMinimumPhaseAndKeepTheChoice() throws {
        let rate = 48_000.0
        let compensated = routing(realisation: .phaseCompensated, corner: 1_931)
        RoutedPhaseDesignCache.shared.design(try firstKey(compensated, rate: rate))
        let engine = AudioIOEngine()
        engine.transport.setSpeakerRoutingConfiguration(compensated)
        var inputs = engine.currentLiveGraphInputs
        inputs.bass.videoMode = true
        let video = try build(engine, compensated, rate: rate, inputs: inputs)
        XCTAssertTrue(video.routing?.outputs.allSatisfy { $0.driverFIR == nil } ?? false, "Video mode (Q17)")
        XCTAssertEqual(video.routing?.warnings.count, 2, "one note per speaker")
        XCTAssertEqual(compensated.speakers[0].ways[0].realisation, .phaseCompensated, "the stored choice is kept")

        FeatureFlags().setEnabled(false, for: .crossoverPhaseModes)
        let off = try build(engine, compensated, rate: rate)
        XCTAssertTrue(off.routing?.outputs.allSatisfy { $0.driverFIR == nil } ?? false, "flag off plays minimum phase")
        XCTAssertFalse(engine.routedPhaseCompensationPlays(compensated, sampleRate: rate, bass: engine.bassManagementConfiguration))
    }

    func testTheBudgetIsTheSpeakersPages() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "needs a graduated flag on; the nightly flags-off matrix (FC1) covers the flags-off path elsewhere")
        let rate = 48_000.0
        let compensated = routing(realisation: .phaseCompensated, corner: 1_700)
        let key = try firstKey(compensated, rate: rate)
        let outcome = RoutedPhaseDesignCache.shared.design(key)
        // Whatever the design needs, a policy with a smaller budget than that plays minimum phase with the figure.
        let needed = try XCTUnwrap(outcome.addedFrames)
        let engine = AudioIOEngine()
        engine.transport.setSpeakerRoutingConfiguration(compensated)
        var inputs = engine.currentLiveGraphInputs
        inputs.bass.phaseLatencyBudget = nil
        let standard = try build(engine, compensated, rate: rate, inputs: inputs)
        let fitsStandard = needed <= CrossoverLatencyBudget.standard.frames(sampleRate: rate)
        XCTAssertEqual(standard.routing?.outputs.allSatisfy { $0.driverFIR != nil }, fitsStandard)
        if !fitsStandard {
            inputs.bass.phaseLatencyBudget = .musicOnly
            let music = try build(engine, compensated, rate: rate, inputs: inputs)
            XCTAssertEqual(music.routing?.outputs.allSatisfy { $0.driverFIR != nil }, outcome.fits(.musicOnly, sampleRate: rate))
        }
    }

    // MARK: Republish and MIMO

    func testTheEditorsChoiceReachesThePublishedGraphAndItsLatency() async throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "needs a graduated flag on; the nightly flags-off matrix (FC1) covers the flags-off path elsewhere")
        let rate = 48_000.0
        let minimum = routing(realisation: .iir, corner: 1_867)
        let p = try plan(minimum, rate: rate)
        let renderGraph = try LiveNChannelRenderGraphCompiler.makeGraph(
            routePlan: p, sampleRate: rate, gainConfiguration: DSPGainConfiguration(),
            bassManagementConfiguration: BassManagementConfiguration())
        let descriptions = [kAudioChannelLabel_Left, kAudioChannelLabel_Right].map {
            AudioChannelDescription(mChannelLabel: $0, mChannelFlags: [], mCoordinates: (0, 0, 0))
        }
        var inputMap = N60ProgramInputMap()
        XCTAssertTrue(descriptions.withUnsafeBufferPointer {
            N60ProgramInputMapCompile($0.baseAddress!, UInt32($0.count), renderGraph.programLayout, &inputMap)
        })
        let engine = AudioIOEngine()
        engine.transport.setSpeakerRoutingConfiguration(minimum)
        let configuration = try engine.makeRoutedGraphConfiguration(
            routing: minimum, routePlan: p, sampleRate: rate, inputs: engine.currentLiveGraphInputs)
        let session = try CoreAudioNChannelTransportSession(
            testingSelectedOutput: device(rate: rate), routePlan: p, renderGraph: renderGraph, inputMap: inputMap,
            sampleRate: rate, unifiedGraphConfiguration: configuration)
        try engine.installTestingNChannelSession(session)
        defer { engine.removeTestingNChannelSession() }
        let host = try XCTUnwrap(session.unifiedGraphReadback)
        let before = try UnifiedGraphLatency.describe(host.spec).maxFrames

        // The routing editor's choice (the model the page uses) is what the engine receives.
        let model = SpeakerRoutingEditorModel(
            configuration: minimum, context: SpeakerRoutingContext(programLanes: 2, subwoofers: 0, sampleRate: rate))
        for speaker in model.configuration.speakers { model.setRealisation(.phaseCompensated, speaker: speaker.id) }
        let chosen = model.configuration
        XCTAssertEqual(model.realisationChoice(chosen.speakers[0]), .compensated)
        let key = try firstKey(chosen, rate: rate)
        XCTAssertNil(RoutedPhaseDesignCache.shared.cached(key))
        try engine.replaceSpeakerRoutingConfiguration(chosen)
        XCTAssertTrue(host.waitForDeferredBuilds())
        XCTAssertEqual(try UnifiedGraphLatency.describe(host.spec).maxFrames, before, "minimum phase plays while C is designed")

        let deadline = Date().addingTimeInterval(60)
        while RoutedPhaseDesignCache.shared.cached(key) == nil, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        let added = try XCTUnwrap(RoutedPhaseDesignCache.shared.cached(key)?.addedFrames)
        let republished = Date().addingTimeInterval(60)
        while Date() < republished {
            if host.waitForDeferredBuilds(), try UnifiedGraphLatency.describe(host.spec).maxFrames == before + added { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(try UnifiedGraphLatency.describe(host.spec).maxFrames, before + added,
                       "the republished graph adds C's latency to every output")
        XCTAssertTrue(engine.routedPhaseCompensationPlays(chosen, sampleRate: rate, bass: engine.bassManagementConfiguration),
                      "a staged MIMO treatment is left detached while a C plays")
    }

    // MARK: Merge cache (G54) and live split (G55)

    func testTheMergeIsKeptByContent() {
        let cache = MergedFIRCache()
        let c: [Float] = [0, 1, 0.5, 0.25]
        let lin: [Float] = [1, 0, -0.5]
        let first = cache.merged(c, lin)
        XCTAssertEqual(first, MIMOUnroutedPlantModel.convolve(c, lin))
        XCTAssertEqual(cache.hits, 0)
        XCTAssertEqual(cache.merged(c, lin), first)
        XCTAssertEqual(cache.hits, 1, "the same speaker republished does not convolve again")
        XCTAssertNotEqual(cache.merged(c, [1, 0, -0.25]), first, "a changed linearisation is a new merge")
        XCTAssertEqual(cache.hits, 1)
    }

    func testTheLiveSplitSignalsAChangeOnce() {
        var bass = BassManagementConfiguration()
        bass.enabled = true
        bass.frequencyHz = 93
        let graph = UnifiedGraphBassManagement(crossoverHz: 93, subwoofers: [UnifiedGraphSubwoofer()])
        var posts = 0
        let token = NotificationCenter.default.addObserver(
            forName: CrossoverPhaseLiveSplit.changed, object: nil, queue: nil) { _ in posts += 1 }
        defer { NotificationCenter.default.removeObserver(token) }
        CrossoverPhaseLiveSplit.record(bass: bass, graphBass: graph, sampleRate: 48_000)
        XCTAssertEqual(posts, 1)
        CrossoverPhaseLiveSplit.record(bass: bass, graphBass: graph, sampleRate: 48_000)
        XCTAssertEqual(posts, 1, "an unchanged split is not a change")
        CrossoverPhaseLiveSplit.record(bass: bass, graphBass: graph, sampleRate: 96_000)
        XCTAssertEqual(posts, 2)
    }
}
