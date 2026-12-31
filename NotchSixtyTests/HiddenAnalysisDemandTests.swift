import CoreAudio
import SwiftUI
import XCTest
@testable import NotchSixty

/// E23 (G133, G134): the pages' analysis demand is held only while their window can be seen, and the integrated loudness
/// pauses and continues. G135: a session built by a stop and start in one step gets the held demand. The page tests run the real loops on an engine with a testing session.
@MainActor
final class HiddenAnalysisDemandTests: XCTestCase {
    private final class FakeVisibility: MeterVisibilityProviding {
        var metersAreVisible = true
    }

    private final class Catalog: OutputDeviceCataloging {
        let devices = [AudioOutputDevice(
            deviceID: 41, uid: "dac", name: "DAC", nominalSampleRate: 48_000,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 48_000, maximum: 48_000)], outputChannelCount: 4)]
        func outputDevices() throws -> [AudioOutputDevice] { devices }
    }

    private final class Monitor: AudioHardwareEvents {
        var onDeviceListChanged: (() -> Void)?
        var onSelectedOutputSampleRateChanged: (() -> Void)?
        var onWillSleep: (() -> Void)?
        var onDidWake: (() -> Void)?
        func start() throws {}
        func monitorSampleRate(of deviceID: AudioDeviceID?) throws {}
        func removeSelectedOutputSampleRateMonitor() {}
        func stop() {}
    }

    private static let dashboardMask = UInt32(N60_ANALYSIS_DEMAND_STEREO) | ProductionAnalysisDemand.loudness
    private static let faceplateMask = VUScopeFeed.demand(running: true, metersOn: true)
    private static let otherMask = UInt32(N60_ANALYSIS_DEMAND_SPECTRUM)

    private var storedMeters: Any?

    override func setUp() async throws {
        storedMeters = ProductProcessEnvironment.preferences.object(forKey: PreferenceKeys.vuMetersEnabled)
    }

    override func tearDown() async throws {
        DriverPathForTests.release()
        ProductProcessEnvironment.preferences.set(storedMeters, forKey: PreferenceKeys.vuMetersEnabled)
        ProductionMeterHub.resetForTesting()
    }

    /// An engine that is running, with a routed stereo setup whose session is the testing one.
    private func runningEngine() throws -> AudioIOEngine {
        let engine = AudioIOEngine(deviceCatalog: Catalog(), eventMonitor: Monitor(), masterVolumeStore: nil)
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: "dac")
        func endpoints(_ first: UInt32) -> [PhysicalOutputEndpoint] {
            [first, first + 1].map { PhysicalOutputEndpoint(deviceUID: "dac", channelIndex: $0) }
        }
        try engine.replaceSpeakerRoutingConfiguration(SpeakerRoutingTemplate.twoWay.build(
            mains: [.init(lane: 0, name: "Left", endpoints: endpoints(0)), .init(lane: 1, name: "Right", endpoints: endpoints(2))],
            crossoverHz: [2_000])!)
        let driver = FakeSatelliteDriver()
        engine.transport.routedSessionFactoryForTesting = { request in
            let descriptions = [kAudioChannelLabel_Left, kAudioChannelLabel_Right].map {
                AudioChannelDescription(mChannelLabel: $0, mChannelFlags: [], mCoordinates: (0, 0, 0))
            }
            var inputMap = N60ProgramInputMap()
            _ = descriptions.withUnsafeBufferPointer {
                N60ProgramInputMapCompile($0.baseAddress!, UInt32($0.count), request.renderGraph.value.programLayout, &inputMap)
            }
            return try CoreAudioNChannelTransportSession(
                testingSelectedOutput: request.output, routePlan: request.routePlan, renderGraph: request.renderGraph.value,
                inputMap: inputMap, sampleRate: request.output.nominalSampleRate,
                unifiedGraphConfiguration: request.configuration, satelliteDriver: driver)
        }
        try engine.start()
        XCTAssertEqual(engine.lifecycleState, .running)
        return engine
    }

    private func finish(_ engine: AudioIOEngine) {
        engine.stop(cause: .stop)
        engine.transport.routedSessionFactoryForTesting = nil
    }

    private func until(_ what: String, _ done: () -> Bool) async {
        let deadline = Date().addingTimeInterval(4)
        while !done(), Date() < deadline { try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(done(), what)
    }

    private func dashboard(_ engine: AudioIOEngine) -> HostedPage {
        let product = ProductController(audioEngine: engine)
        return HostedPage(ProductionStatusDashboardView(
            engine: engine, profiles: product.profiles, navigation: ProductionNavigation(), failsafeMessage: nil,
            resume: product.resume, inputPath: product.audioInputPath, live: DashboardLiveFigures(),
            history: SessionEventHistory(store: nil)), size: CGSize(width: 1_280, height: 800))
    }

    // MARK: The page loops

    private func checkHidingAndShowing(metersOn: Bool, mask expected: UInt32?, page makePage: (AudioIOEngine) -> HostedPage) async throws {
        ProductProcessEnvironment.preferences.set(metersOn, forKey: PreferenceKeys.vuMetersEnabled)
        let visibility = FakeVisibility()
        ProductionMeterHub.resetForTesting(visibility: visibility)
        let engine = try runningEngine()
        defer { finish(engine) }
        let ledger = ProductionMetersView.analysisDemandLedger(for: engine)
        let page = makePage(engine)

        await until("visible holds the demand") { expected.map { ledger.effective == $0 } ?? (ledger.effective != 0) }
        // A page may refine its mask once its first transport snapshot arrives (Meters with graduated flags off).
        if expected == nil { try await Task.sleep(for: .milliseconds(800)) }
        let mask = ledger.effective
        visibility.metersAreVisible = false
        await until("hidden holds none") { ledger.effective == 0 }
        visibility.metersAreVisible = true
        await until("visible again") { ledger.effective == mask }

        // Another page's demand is left alone, and stopping while hidden releases nothing of it.
        let other = ledger.acquire(Self.otherMask)
        visibility.metersAreVisible = false
        await until("only the other holder") { ledger.effective == Self.otherMask }
        engine.stop(cause: .stop)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(ledger.effective, Self.otherMask)
        ledger.release(other)
        XCTAssertEqual(ledger.effective, 0)
        withExtendedLifetime(page) {}
    }

    func testTheDashboardLoopHoldsItsDemandOnlyWhileVisible() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try await checkHidingAndShowing(metersOn: false, mask: Self.dashboardMask, page: dashboard)
    }

    func testTheFaceplateLoopHoldsItsDemandOnlyWhileVisible() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try await checkHidingAndShowing(metersOn: true, mask: Self.faceplateMask) {
            HostedPage(VUFaceplatePanel(engine: $0), size: CGSize(width: 1_280, height: 800))
        }
    }

    func testAPageOpenedHiddenHoldsNothingUntilShown() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        ProductProcessEnvironment.preferences.set(true, forKey: PreferenceKeys.vuMetersEnabled)
        let visibility = FakeVisibility()
        visibility.metersAreVisible = false
        ProductionMeterHub.resetForTesting(visibility: visibility)
        let engine = try runningEngine()
        defer { finish(engine) }
        let ledger = ProductionMetersView.analysisDemandLedger(for: engine)
        let page = dashboard(engine)

        for _ in 0..<40 {
            XCTAssertEqual(ledger.effective, 0, "hidden from the start")
            try await Task.sleep(for: .milliseconds(20))
        }
        visibility.metersAreVisible = true
        // The Dashboard loop's demand; the faceplate adds its own to it while `e33.vu-faceplate` shows it.
        await until("shown") { ledger.effective & Self.dashboardMask == Self.dashboardMask }
        withExtendedLifetime(page) {}
    }

    func testTheMetersLoopHoldsItsDemandOnlyWhileVisible() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try await checkHidingAndShowing(metersOn: false, mask: nil) { engine in
            let product = ProductController(audioEngine: engine)
            return HostedPage(ProductionMetersView(
                engine: engine, assistant: product.headroomAssistant,
                startPlayback: { try await product.startProcessing() }), size: CGSize(width: 1_280, height: 800))
        }
    }

    func testTheSignalPathLoopHoldsItsDemandOnlyWhileVisible() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try await checkHidingAndShowing(metersOn: false, mask: UInt32(N60_ANALYSIS_DEMAND_STEREO)) {
            HostedPage(ProductionSignalPathView(engine: $0), size: CGSize(width: 1_280, height: 800))
        }
    }

    /// The page reads nothing while the engine is stopped, and must still let go when the window is hidden.
    func testTheSignalPathPageReleasesWhenHiddenAfterAStop() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let visibility = FakeVisibility()
        ProductionMeterHub.resetForTesting(visibility: visibility)
        let engine = try runningEngine()
        defer { finish(engine) }
        let ledger = ProductionMetersView.analysisDemandLedger(for: engine)
        let page = HostedPage(ProductionSignalPathView(engine: engine), size: CGSize(width: 1_280, height: 800))
        await until("visible holds it") { ledger.effective != 0 }
        engine.stop(cause: .stop)
        try await Task.sleep(for: .milliseconds(600))
        visibility.metersAreVisible = false
        await until("hidden holds none") { ledger.effective == 0 }
        withExtendedLifetime(page) {}
    }

    // MARK: A session built by a stop and start in one step (G135)

    /// The demand the running session's analysis worker is measuring with (0 while it has none).
    private func measuring(_ engine: AudioIOEngine) -> UInt32 { engine.productionAnalysisSnapshot().demandMask }

    /// No suspension between the two, as in a switch while playing: no page loop sees the engine stopped.
    private func stopAndStart(_ engine: AudioIOEngine) throws {
        engine.stop(cause: .stop)
        try engine.start()
        XCTAssertEqual(engine.lifecycleState, .running)
    }

    func testASessionBuiltInOneStepGetsTheDemandAPageHolds() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        ProductProcessEnvironment.preferences.set(false, forKey: PreferenceKeys.vuMetersEnabled)
        let visibility = FakeVisibility()
        ProductionMeterHub.resetForTesting(visibility: visibility)
        let engine = try runningEngine()
        defer { finish(engine) }
        let ledger = ProductionMetersView.analysisDemandLedger(for: engine)
        let page = dashboard(engine)
        let stereo = UInt32(N60_ANALYSIS_DEMAND_STEREO)
        await until("the first session measures") { self.measuring(engine) & stereo != 0 }
        let first = measuring(engine)

        try stopAndStart(engine)
        XCTAssertEqual(ledger.effective, Self.dashboardMask, "the page still holds it")
        await until("the new session measures") { self.measuring(engine) == first }

        // While the overload step-down pauses analysis a new session gets none, and Restore all brings it back.
        ledger.paused = true
        await until("paused") { self.measuring(engine) == 0 }
        try stopAndStart(engine)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(measuring(engine), 0, "paused: a new session gets none")
        ledger.paused = false
        await until("restored") { self.measuring(engine) == first }

        // Hidden: the page holds nothing, so neither does a new session.
        visibility.metersAreVisible = false
        await until("hidden") { ledger.effective == 0 }
        try stopAndStart(engine)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(measuring(engine), 0, "hidden: a new session gets none")
        withExtendedLifetime(page) {}
    }

    func testASessionBuiltInOneStepGetsTheDetailedMetersTheLevelsPageHolds() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        ProductionMeterHub.resetForTesting(visibility: FakeVisibility())
        let engine = try runningEngine()
        defer { finish(engine) }
        let product = ProductController(audioEngine: engine)
        let page = HostedPage(ProductionMetersView(
            engine: engine, assistant: product.headroomAssistant,
            startPlayback: { try await product.startProcessing() }), size: CGSize(width: 1_280, height: 800))
        func detailed() -> Bool { engine.nChannelTransportSession?.bridgeSnapshot(for: .snapshots)?.meter.enabled == true }
        await until("the first session meters in detail") { detailed() }
        try stopAndStart(engine)
        await until("the new session does too") { detailed() }
        withExtendedLifetime(page) {}
    }

    func testASessionGetsNoDemandWhenNobodyHoldsIt() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let engine = try runningEngine()
        defer { finish(engine) }
        let ledger = ProductionMetersView.analysisDemandLedger(for: engine)
        ledger.release(ledger.acquire(Self.dashboardMask))
        try stopAndStart(engine)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(measuring(engine), 0)
    }

    func testTheProgramAnalyserMeasuresTheNewSessionToo() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        ProductionMeterHub.resetForTesting(visibility: FakeVisibility())
        let engine = try runningEngine()
        defer { finish(engine) }
        let suite = testSuiteName("HiddenAnalysisDemandTests.\(UUID().uuidString)")
        let store = UserDefaults(suiteName: suite)!
        defer { store.removePersistentDomain(forName: suite) }
        let analyser = EQProgramAnalyserController(source: engine, defaults: store)
        analyser.setOn(true)
        let task = Task { await analyser.run() }
        let spectrum = UInt32(N60_ANALYSIS_DEMAND_SPECTRUM)
        await until("measuring") { self.measuring(engine) & spectrum != 0 }
        try stopAndStart(engine)
        await until("the new session measures") { self.measuring(engine) & spectrum != 0 }
        task.cancel()
        await task.value
        await until("released") { self.measuring(engine) == 0 }
    }

    // MARK: The holder

    func testTheHolderAcquiresAndReleasesOnceEach() {
        var applied: [UInt32] = []
        let ledger = AnalysisDemandLedger { applied.append($0) }
        var demand = VisibleAnalysisDemand(ledger: ledger, mask: Self.dashboardMask)
        demand.follow(visible: false)
        demand.release()
        XCTAssertEqual(applied, [], "hidden at start: nothing acquired, nothing released")
        demand.follow(visible: true)
        demand.follow(visible: true)
        demand.follow(visible: false)
        demand.follow(visible: false)
        demand.release()
        XCTAssertEqual(applied, [Self.dashboardMask, 0])
    }

    // MARK: Loudness across a pause

    /// Through the production worker and bridge: a demand of 0 publishes an empty snapshot, the shown figure stays until
    /// the worker publishes again, and the integrated measurement continues from where it paused.
    func testIntegratedLoudnessPausesAndContinuesThroughADemandOfNone() async throws {
        let bridge = try XCTUnwrap(N60RealtimeAudioBridgeCreate(262_144))
        defer { N60RealtimeAudioBridgeDestroy(bridge) }
        N60RealtimeAudioBridgeConfigureOutputGate(bridge, 0, 0)  // no start prefill: the tone reaches the output at once
        var graph = N60DSPGraphSnapshotMakeUnity(48_000)  // the output proc needs a graph to deliver frames
        let configuration = try XCTUnwrap(UnifiedGraphTranslator.stereoConfiguration(snapshot: &graph, sampleRate: 48_000))
        let host = try UnifiedGraphHost(spec: configuration.makeSpec())
        XCTAssertTrue(N60RealtimeAudioBridgeSetUnifiedGraph(bridge, try XCTUnwrap(host.rawGraph), 512, 48_000))
        defer { withExtendedLifetime(host) { N60RealtimeAudioBridgeReleaseUnifiedGraph(bridge) } }
        let worker = ProductionAnalysisWorker(bridge: bridge)
        defer { worker.stop() }
        let ledger = AnalysisDemandLedger { mask in
            N60RealtimeAudioBridgeSetAnalysisDemand(bridge, mask)
            worker.setDemand(mask, sampleRate: 48_000)
        }
        var demand = VisibleAnalysisDemand(ledger: ledger, mask: Self.dashboardMask)
        demand.follow(visible: true)
        await until("measuring") { worker.snapshot().loudnessOutput != nil }
        await play(bridge, worker, amplitude: 0.25, blocks: 300)
        let before = try XCTUnwrap(demand.integrated(from: worker.snapshot()))

        demand.follow(visible: false)
        await until("empty at no demand") { worker.snapshot().loudnessOutput == nil }
        await play(bridge, worker, amplitude: 0.9, blocks: 100)
        XCTAssertNil(worker.snapshot().loudnessOutput, "nothing measured while hidden")

        demand.follow(visible: true)
        // Nothing is published yet, or the first publication is already there: either way the figure is the same.
        XCTAssertEqual(demand.integrated(from: .empty), before, "the shown figure does not flash empty")
        await until("measuring again") { worker.snapshot().loudnessOutput != nil }
        let resumed = try XCTUnwrap(worker.snapshot().loudnessOutput)
        XCTAssertEqual(try XCTUnwrap(resumed.integrated), before, accuracy: 0.001, "continues, not reset")
        XCTAssertNil(resumed.momentary, "the short windows restart")
        // Once a readout has arrived, a missing one (a new session with no demand) shows no old figure.
        XCTAssertNotNil(demand.integrated(from: worker.snapshot()))
        XCTAssertNil(demand.integrated(from: .empty))
        XCTAssertNotNil(demand.integrated(from: worker.snapshot()))
        // The overload step-down's pause is no gap to bridge: there is no figure while it holds.
        ledger.paused = true
        XCTAssertNil(demand.integrated(from: .empty))
        demand.release()
    }

    /// Feeds blocks of a 1 kHz tone through the bridge's two IO procs, slowly enough for the worker to drain them.
    private func play(_ bridge: OpaquePointer, _ worker: ProductionAnalysisWorker, amplitude: Float, blocks: Int) async {
        let frames = 512
        var input = [Float](repeating: 0, count: frames * 2)
        var output = [Float](repeating: 0, count: frames * 2)
        for block in 0..<blocks {
            for i in 0..<frames {
                let sample = amplitude * Float(sin(2.0 * .pi * 1_000.0 * Double(block * frames + i) / 48_000))
                input[i * 2] = sample
                input[i * 2 + 1] = sample
            }
            input.withUnsafeMutableBytes { inBytes in
                output.withUnsafeMutableBytes { outBytes in
                    var inList = AudioBufferList(
                        mNumberBuffers: 1,
                        mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(inBytes.count), mData: inBytes.baseAddress))
                    var outList = AudioBufferList(
                        mNumberBuffers: 1,
                        mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(outBytes.count), mData: outBytes.baseAddress))
                    var stamp = AudioTimeStamp()
                    stamp.mFlags = .sampleTimeValid
                    stamp.mSampleTime = Double(block * frames)
                    _ = N60CaptureIOProc(0, &stamp, &inList, &stamp, &outList, &stamp, UnsafeMutableRawPointer(bridge))
                    _ = N60OutputIOProc(0, &stamp, &inList, &stamp, &outList, &stamp, UnsafeMutableRawPointer(bridge))
                }
            }
            if block % 8 == 7 { try? await Task.sleep(for: .milliseconds(30)) }
        }
        try? await Task.sleep(for: .milliseconds(300))
    }
}
