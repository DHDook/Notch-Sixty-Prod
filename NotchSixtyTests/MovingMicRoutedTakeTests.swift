import AudioToolbox
import XCTest
@testable import NotchSixty

/// E38 S2 (design note 7, Q4): a moving-mic take on an active-crossover layout runs through the live graph. The noise
/// plays only on the measured lane, through that speaker's crossover (each way keeps its band), with room correction and
/// the user EQ bypassed; every exit clears the take. Rendered through the engine's hardware-free routed test seam.
@MainActor
final class MovingMicRoutedTakeTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private static let crossoverHz = 2_500.0
    private let flags = FeatureFlags()

    override func setUp() {
        super.setUp()
        flags.setEnabled(false, for: .activeCommissioning)  // no commissioning hold on the first start
    }

    override func tearDown() {
        flags.resetOverrides()
        super.tearDown()
    }

    private func ep(_ i: UInt32) -> PhysicalOutputEndpoint { PhysicalOutputEndpoint(deviceUID: "fixture", channelIndex: i) }
    /// LR8: one octave below the corner the high pass is about 48 dB down (LR4 gives only about 24.6 dB).
    private func spec() -> CrossoverCore.FilterSpec { .init(family: .linkwitzRiley, order: 8, cornerHz: Self.crossoverHz) }

    /// A stereo two-way: left ways on channels 0 and 1, right ways on 2 and 3.
    private func twoWay() -> SpeakerRoutingConfiguration {
        func speaker(_ name: String, _ lane: Int, _ first: UInt32) -> RoutedSpeaker {
            RoutedSpeaker(name: name, source: .program(lane), ways: [
                RoutedWay(name: "Woofer", endpoint: ep(first), lowPass: spec(), limiter: RoutingLimiter(), role: .woofer),
                RoutedWay(name: "Tweeter", endpoint: ep(first + 1), highPass: spec(), limiter: RoutingLimiter(), role: .tweeter),
            ])
        }
        return SpeakerRoutingConfiguration(speakers: [speaker("L", 0, 0), speaker("R", 1, 2)])
    }

    private func device(rate: Double) -> AudioOutputDevice {
        AudioOutputDevice(
            deviceID: 77, uid: "fixture", name: "fixture", nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: 4)
    }

    private func idleEngine(rate: Double, routing: SpeakerRoutingConfiguration) throws -> AudioIOEngine {
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: [device(rate: rate)]))
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: "fixture")
        try engine.replaceSpeakerRoutingConfiguration(routing)
        return engine
    }

    /// Builds the routed graph as `buildRoutedTransport` does and installs it behind the engine's test seam.
    private func startRouted(_ engine: AudioIOEngine, routing: SpeakerRoutingConfiguration, rate: Double) throws {
        let output = device(rate: rate)
        let plan = try routing.makeLivePlan(
            programLayout: .stereo, availableDevices: [output], sampleRate: rate, selectedOutputUID: "fixture",
            bassManagementEnabled: false)
        let renderGraph = try LiveNChannelRenderGraphCompiler.makeGraph(
            routePlan: plan, sampleRate: rate, gainConfiguration: DSPGainConfiguration(),
            bassManagementConfiguration: engine.bassManagementConfiguration)
        let labels = [kAudioChannelLabel_Left, kAudioChannelLabel_Right]
        let descriptions = labels.map { AudioChannelDescription(mChannelLabel: $0, mChannelFlags: [], mCoordinates: (0, 0, 0)) }
        var inputMap = N60ProgramInputMap()
        XCTAssertTrue(descriptions.withUnsafeBufferPointer {
            N60ProgramInputMapCompile($0.baseAddress!, UInt32($0.count), renderGraph.programLayout, &inputMap)
        })
        let configuration = try engine.makeRoutedGraphConfiguration(
            routing: routing, routePlan: plan, sampleRate: rate, inputs: engine.currentLiveGraphInputs)
        let session = try CoreAudioNChannelTransportSession(
            testingSelectedOutput: output, routePlan: plan, renderGraph: renderGraph, inputMap: inputMap, sampleRate: rate,
            unifiedGraphConfiguration: configuration)
        try engine.installTestingNChannelSession(session)
    }

    /// Renders `seconds` of silent program input and returns the four physical output lanes.
    private func render(_ engine: AudioIOEngine, rate: Double, seconds: Double = 0.3) throws -> [[Float]] {
        let host = try XCTUnwrap(engine.nChannelTransportSession?.unifiedGraphReadback)
        let frames = Int(rate * seconds)
        var lanes = [[Float]](repeating: [], count: 4)
        var start = 0
        while start < frames {
            let n = min(512, frames - start)
            let planar = [[Float]](repeating: [Float](repeating: 0, count: n), count: Int(host.spec.inputChannels))
            let out = try host.processOffline(input: planar, frames: n)
            let first = out.count - 4
            for lane in 0..<4 { lanes[lane] += out[first + lane] }
            start += n
        }
        return lanes
    }

    /// RMS in dB over the second half (past the generator's ramp and the filters' settling).
    private func rmsDB(_ x: [Float]) -> Double {
        let tail = x.suffix(x.count / 2)
        let power = tail.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(max(1, tail.count))
        return 10 * log10(max(power, 1e-30))
    }

    private func sine(_ hz: Double, levelDB: Double = -20) -> SignalGeneratorSettings {
        var settings = SignalGeneratorSettings()
        settings.kind = .sine
        settings.sineHz = hz
        settings.levelDB = levelDB
        settings.autoStopSeconds = 30
        return settings
    }

    func testTakePlaysOnlyTheMeasuredLaneAndEachWayStaysInItsBandAtEveryRate() throws {
        let routing = twoWay()
        for rate in Self.rates {
            let engine = try idleEngine(rate: rate, routing: routing)
            try startRouted(engine, routing: routing, rate: rate)
            defer { engine.removeTestingNChannelSession() }

            // The take's own noise: the left speaker's two ways play, the right speaker's stay silent.
            let timeline = MovingMicTimeline(sampleRate: rate, captureSeconds: 15, levelDB: -20)
            try engine.playMeasurementTake(timeline.settings(levelDB: -20), lane: 0)
            XCTAssertTrue(engine.measurementTakeActive, "\(rate)")
            XCTAssertEqual(engine.auditionOverride, .measurementTake, "\(rate): room correction off, user EQ bypassed")
            var lanes = try render(engine, rate: rate)
            XCTAssertGreaterThan(rmsDB(lanes[0]), -60, "\(rate): woofer plays")
            XCTAssertGreaterThan(rmsDB(lanes[1]), -60, "\(rate): tweeter plays")
            XCTAssertEqual(lanes[2].reduce(0) { max($0, abs($1)) }, 0, "\(rate): the other speaker is muted")
            XCTAssertEqual(lanes[3].reduce(0) { max($0, abs($1)) }, 0, "\(rate): the other speaker is muted")

            // Re-levelling the running take to tones: the tweeter one octave below the crossover is >= 40 dB under its
            // pass band, and the woofer one octave above is too.
            try engine.playMeasurementTake(sine(Self.crossoverHz / 2), lane: 0)
            lanes = try render(engine, rate: rate)
            let tweeterBelow = rmsDB(lanes[1]), wooferBelow = rmsDB(lanes[0])
            try engine.playMeasurementTake(sine(Self.crossoverHz * 2), lane: 0)
            lanes = try render(engine, rate: rate)
            let tweeterAbove = rmsDB(lanes[1]), wooferAbove = rmsDB(lanes[0])
            XCTAssertGreaterThanOrEqual(tweeterAbove - tweeterBelow, 40, "\(rate): tweeter one octave below the crossover")
            XCTAssertGreaterThanOrEqual(wooferBelow - wooferAbove, 40, "\(rate): woofer one octave above the crossover")

            XCTAssertTrue(engine.endMeasurementTake())
            XCTAssertFalse(engine.measurementTakeActive)
            XCTAssertNil(engine.auditionOverride)
            XCTAssertNil(engine.liveGenerator)
            lanes = try render(engine, rate: rate, seconds: 0.1)
            XCTAssertTrue(lanes.allSatisfy { $0.suffix($0.count / 2).allSatisfy { $0 == 0 } }, "\(rate): the noise is gone")
        }
    }

    func testTakeBypassesTheUserEQThatAPlainTestSignalKeeps() throws {
        let rate = 48_000.0
        let routing = twoWay()
        let engine = try idleEngine(rate: rate, routing: routing)
        try engine.addEQBand(EQBand(type: .peaking, frequencyHz: 8_000, gainDB: 12, q: 1))
        try startRouted(engine, routing: routing, rate: rate)
        defer { engine.removeTestingNChannelSession() }

        try engine.setLiveGenerator(sine(8_000), selection: .lane(0))
        let withEQ = rmsDB(try render(engine, rate: rate)[1])
        try engine.setLiveGenerator(nil)

        try engine.playMeasurementTake(sine(8_000), lane: 0)
        let bypassed = rmsDB(try render(engine, rate: rate)[1])
        engine.endMeasurementTake()
        XCTAssertEqual(withEQ - bypassed, 12, accuracy: 0.5, "the take does not hear the +12 dB user band")
    }

    func testStopClearsTheTake() throws {
        let rate = 48_000.0
        let routing = twoWay()
        let engine = try idleEngine(rate: rate, routing: routing)
        try startRouted(engine, routing: routing, rate: rate)
        try engine.playMeasurementTake(sine(1_000), lane: 0)
        XCTAssertTrue(engine.measurementTakeActive)
        // A stop, a sleep and an output change share the transport teardown, which drops the slot and the generator.
        engine.stop()
        XCTAssertFalse(engine.measurementTakeActive)
        XCTAssertNil(engine.auditionOverride)
        XCTAssertNil(engine.liveGenerator)
        XCTAssertTrue(engine.endMeasurementTake(), "ending a take that already ended does nothing")
    }

    func testNoOtherSlotWriterCanDropTheTakeWhileItsNoisePlays() throws {
        let rate = 48_000.0
        let routing = twoWay()
        let engine = try idleEngine(rate: rate, routing: routing)
        try startRouted(engine, routing: routing, rate: rate)
        defer { engine.removeTestingNChannelSession() }
        try engine.playMeasurementTake(sine(1_000), lane: 0)
        for attempt in [AuditionOverride?.none, .some(AuditionOverride(roomCorrection: .off))] {
            XCTAssertThrowsError(try engine.setAuditionOverride(attempt)) {
                XCTAssertEqual($0.localizedDescription, AudioIOEngine.measurementTakeHoldsSlot)
            }
            XCTAssertThrowsError(try engine.applyAuditionSide(
                content: ContentABAuditionState(contentState: ContentPresetState()), attenuationDB: 0, override: attempt)) {
                XCTAssertEqual($0.localizedDescription, AudioIOEngine.measurementTakeHoldsSlot, "the blind comparison's side")
            }
        }
        // The generator stage is the take's too: no other test signal can stop or swap the noise.
        XCTAssertThrowsError(try engine.setLiveGenerator(nil)) {
            XCTAssertEqual($0.localizedDescription, AudioIOEngine.measurementTakeHoldsSlot)
        }
        XCTAssertThrowsError(try engine.setLiveGenerator(sine(440), selection: .lane(1)))
        XCTAssertEqual(engine.liveGenerator?.settings.sineHz, 1_000)
        XCTAssertThrowsError(try engine.restoreApplied(), "the ABX sheet's restore")
        XCTAssertThrowsError(try engine.play(AuditionOverride(roomCorrection: .off)), "the ABX sheet's play")
        XCTAssertTrue(engine.measurementTakeActive, "the take still holds the slot")
        XCTAssertNotNil(engine.liveGenerator)
        XCTAssertGreaterThan(rmsDB(try render(engine, rate: rate)[0]), -60, "and its noise still plays")
        XCTAssertTrue(engine.endMeasurementTake())
        XCTAssertNil(engine.liveGenerator)
        XCTAssertNoThrow(try engine.setAuditionOverride(nil), "the slot is free again")
    }

    func testAnIdleEngineAndABusySlotGiveTheirMessages() throws {
        let rate = 48_000.0
        let routing = twoWay()
        let engine = try idleEngine(rate: rate, routing: routing)
        XCTAssertThrowsError(try engine.playMeasurementTake(sine(1_000), lane: 0)) {
            XCTAssertEqual($0.localizedDescription, MeasurementTakeError.engineIdleMessage)
        }
        XCTAssertNil(engine.auditionOverride)

        try startRouted(engine, routing: routing, rate: rate)
        defer { engine.removeTestingNChannelSession() }
        XCTAssertThrowsError(try engine.playMeasurementTake(sine(1_000, levelDB: 0), lane: 0)) {
            XCTAssertEqual($0 as? MeasurementTakeError, .aboveCeiling)
        }
        try engine.setLiveGenerator(sine(440), selection: .lane(1))
        XCTAssertThrowsError(try engine.playMeasurementTake(sine(1_000), lane: 0)) {
            XCTAssertEqual($0.localizedDescription, "Another test signal is playing. Stop it, then measure.")
        }
        XCTAssertNil(engine.auditionOverride, "a refused take leaves the slot as it was")
        XCTAssertEqual(engine.liveGenerator?.settings.sineHz, 440, "and the other signal playing")
    }
}

// MARK: - E38 S3: the routed take end to end (G6) and the engine's exits (G7)

/// A mutable device list, so a test can unplug the selected output.
final class MutableOutputCatalog: OutputDeviceCataloging {
    var devices: [AudioOutputDevice]
    init(devices: [AudioOutputDevice]) { self.devices = devices }
    func outputDevices() throws -> [AudioOutputDevice] { devices }
}

extension MovingMicRoutedTakeTests {
    /// G6: the moving-mic controller drives `LiveGraphMovingMicPlayback` on a routed two-way; the running graph's two
    /// Left ways sum in a simulated room into the microphone sink. The record matches the summed speaker in the room
    /// (LR8 ways sum to an all-pass, so the room alone) at the eight rates; the take ends with the slot and generator
    /// clear; the saved pair becomes the Room Correction source and gives a minimum-phase design with no sweep position.
    func testControllerThroughTheRoutedGraphMatchesTheSummedSpeakerAtEveryRate() throws {
        for rate in Self.rates {
            let routing = twoWay()
            let engine = try idleEngine(rate: rate, routing: routing)
            try startRouted(engine, routing: routing, rate: rate)
            defer { engine.removeTestingNChannelSession() }
            let host = try XCTUnwrap(engine.nChannelTransportSession?.unifiedGraphReadback)
            let environment = FakeMovingMicEnvironment(rate: rate)
            environment.playbackFactory = { _ in LiveGraphMovingMicPlayback(engine: engine) }
            let monitor = FakeMovingMicMonitor()
            monitor.openRate = rate
            let controller = MovingMicCaptureController(
                mode: .single, environment: environment, monitor: monitor,
                hop: { work in MainActor.assumeIsolated { work() } }, schedule: { _, _ in })
            controller.captureSeconds = 15
            controller.lane = 0
            controller.start()
            XCTAssertTrue(engine.measurementTakeActive, "\(rate): the take holds the slot")

            let taps = SimulatedMovingMicRoom.taps
            var history = [Double](repeating: 0, count: taps.count)
            var otherPeak: Float = 0
            var blocks = 0
            while controller.isRunning, let sink = monitor.sink, blocks < 1_000_000 {
                let n = 512
                let silence = [[Float]](repeating: [Float](repeating: 0, count: n), count: Int(host.spec.inputChannels))
                let out = try host.processOffline(input: silence, frames: n)
                let first = out.count - 4
                var mic = [Float](repeating: 0, count: n)
                for f in 0..<n {
                    for k in stride(from: taps.count - 1, to: 0, by: -1) { history[k] = history[k - 1] }
                    history[0] = Double(out[first][f]) + Double(out[first + 1][f])
                    var acc = 0.0
                    for k in 0..<taps.count { acc += taps[k] * history[k] }
                    mic[f] = Float(acc)
                    otherPeak = max(otherPeak, abs(out[first + 2][f]), abs(out[first + 3][f]))
                }
                sink.consume(mic, overrunFrames: 0)
                blocks += 1
            }
            XCTAssertEqual(controller.phase, .result, "\(rate)")
            XCTAssertEqual(otherPeak, 0, "\(rate): the Right speaker stays silent")
            XCTAssertFalse(engine.measurementTakeActive, "\(rate): the take released the slot")
            XCTAssertNil(engine.liveGenerator, "\(rate)")
            let take = try XCTUnwrap(controller.takes.first, "\(rate)")
            XCTAssertEqual(take.result.status.rejectedFrames, 0, "\(rate)")
            let top = 0.9 * min(20_000, 0.45 * rate)
            var worst = 0.0
            for (hz, db) in zip(take.result.frequenciesHz, take.result.magnitudeDB) where hz >= 30 && hz <= top {
                worst = max(worst, abs(db - SimulatedMovingMicRoom.responseDB(hz: hz, rate: rate)))
            }
            XCTAssertLessThan(worst, 0.5, "\(rate) Hz: worst \(worst) dB against the summed speaker in the room")

            // The record, paired, becomes the correction source and designs with no sweep position (no sub).
            var left = try XCTUnwrap(controller.records(createdAt: Date(timeIntervalSince1970: 1_800_000_000)).first)
            let pairID = UUID()
            left.channel = "Left"
            left.movingMic?.pairID = pairID
            var right = left
            right.id = UUID()
            right.channel = "Right"
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("E38S3-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let profiles = ProductProfileController(
                engine: AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: [])),
                storageURL: root.appendingPathComponent("profiles.json"))
            let projects = RoomCorrectionProjectController(
                profiles: profiles, store: RoomCorrectionProjectStore(rootDirectory: root.appendingPathComponent("rc")))
            projects.magnitudeSourceAvailable = { true }  // the source path, not the flag: runs under the flags-off matrix too
            let pair = try XCTUnwrap(RoomCorrectionMagnitudeSource.pairs(in: [left, right]).first)
            try projects.useMovingMicPair(left: pair.left, right: pair.right)
            try projects.setTarget(RoomCorrectionBuiltInTarget.flat.curve)
            let design = try projects.generateDesign(parameters: RoomCorrectionDesignParameters(
                correctionLowHz: 40, correctionHighHz: 10_000, smoothingOctaves: 1.0 / 12.0, maximumBoostDB: 6,
                maximumCutDB: 12, requestedTapCount: min(Int(N60_CONVOLUTION_MAX_TAPS), Int(4_096 * rate / 48_000))))
            XCTAssertEqual(design.sampleRate, rate)
            XCTAssertEqual(design.sourcePositions, [RoomCorrectionDesignSourcePosition(id: try XCTUnwrap(projects.magnitudeSource).id, weight: 1)])
            XCTAssertEqual(design.parameters.smoothingOctaves, 1.0 / 6.0, accuracy: 1e-12, "G3: the source reaches the design at 1/6 octave")
            let report = try projects.verification(for: design)
            // The room is a five-tap FIR at the device rate, so its in-band ripple shrinks as the rate rises; where it has
            // something to correct the design must improve it, and where it is nearly flat it must not make it worse.
            let band = stride(from: 40.0, through: 10_000, by: 10).map { SimulatedMovingMicRoom.responseDB(hz: $0, rate: rate) }
            let ripple = (band.max() ?? 0) - (band.min() ?? 0)
            if ripple > 4 {
                XCTAssertGreaterThan(report.improvementDB, 0, "\(rate): the design flattens the measured room (ripple \(ripple) dB)")
            } else {
                XCTAssertGreaterThan(report.improvementDB, -0.5, "\(rate): a nearly flat room stays flat (ripple \(ripple) dB)")
            }
        }
    }

    /// G7: `endMeasurementTake` keeps the slot and the generator when both republishes fail (the graph still plays the
    /// take), and one failure is retried; the retry or a later call removes both.
    func testEndingTheTakeSurvivesFailedRepublishes() throws {
        let rate = 48_000.0
        let routing = twoWay()
        let engine = try idleEngine(rate: rate, routing: routing)
        try startRouted(engine, routing: routing, rate: rate)
        defer { engine.removeTestingNChannelSession() }
        let session = try XCTUnwrap(engine.nChannelTransportSession)

        try engine.playMeasurementTake(sine(1_000), lane: 0)
        session.testingRepublishFailure = .configurationChangeRequiresRestart
        session.testingRepublishFailureCount = 2
        XCTAssertFalse(engine.endMeasurementTake(), "both republishes failed")
        XCTAssertTrue(engine.measurementTakeActive, "the slot stays, matching the graph that still plays the take")
        XCTAssertEqual(engine.liveGenerator?.settings.sineHz, 1_000)
        XCTAssertGreaterThan(rmsDB(try render(engine, rate: rate)[0]), -60, "and the noise still plays")
        XCTAssertTrue(engine.endMeasurementTake(), "a later call removes it")
        XCTAssertFalse(engine.measurementTakeActive)
        XCTAssertNil(engine.liveGenerator)
        XCTAssertLessThan(rmsDB(try render(engine, rate: rate)[0]), -100, "silent once removed")

        try engine.playMeasurementTake(sine(1_000), lane: 0)
        session.testingRepublishFailure = .configurationChangeRequiresRestart
        XCTAssertTrue(engine.endMeasurementTake(), "one failure is retried")
        XCTAssertFalse(engine.measurementTakeActive)
        XCTAssertNil(engine.liveGenerator)
    }

    /// G7: unplugging the selected output while a take plays tears the transport down through output recovery, which
    /// clears the slot and the generator, and the controller's playback reports the stop once.
    func testUnpluggingTheOutputClearsTheTake() throws {
        let rate = 48_000.0
        let routing = twoWay()
        let catalog = MutableOutputCatalog(devices: [device(rate: rate)])
        let engine = AudioIOEngine(deviceCatalog: catalog)
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: "fixture")
        try engine.replaceSpeakerRoutingConfiguration(routing)
        try startRouted(engine, routing: routing, rate: rate)
        defer { engine.stop(); engine.removeTestingNChannelSession() }
        let playback = LiveGraphMovingMicPlayback(engine: engine)
        var ended: [String] = []
        playback.onEnded = { ended.append($0) }
        try playback.play(sine(1_000), lane: 0)
        XCTAssertTrue(engine.measurementTakeActive)

        catalog.devices = []
        engine.handleDeviceListChanged()
        XCTAssertEqual(engine.lifecycleState, .recoveringOutput)
        XCTAssertNil(engine.nChannelTransportSession)
        XCTAssertFalse(engine.measurementTakeActive, "the teardown drops the slot")
        XCTAssertNil(engine.auditionOverride)
        XCTAssertNil(engine.liveGenerator)
        let deadline = Date().addingTimeInterval(2)
        while ended.isEmpty, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertEqual(ended, ["The noise stopped because playback stopped."])
        XCTAssertTrue(playback.stop(), "stopping after the teardown does nothing")
    }
}
