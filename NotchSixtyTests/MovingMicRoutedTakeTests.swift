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
