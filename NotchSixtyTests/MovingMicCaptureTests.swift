import os
import XCTest
@testable import NotchSixty

// E38 S2: the moving-mic take's controller, sink and timeline against fakes of the playback, the monitor and the app
// environment; the level-session full run through the real generator and averager; and the record invariants.

@MainActor
final class FakeMovingMicMonitor: MovingMicMonitoring {
    var isRunning = false
    var lastError: String?
    var sampleRate = 0.0
    var reading: SPLReading?
    var openRate = 48_000.0
    var failOpen: String?
    private(set) var sink: MonitorBlockSink?
    private(set) var ring: MonitorSampleRing?
    private(set) var opens = 0

    func start(microphone: AudioInputDevice, channel: Int) {
        opens += 1
        if let failOpen { lastError = failOpen; return }
        lastError = nil
        isRunning = true
        sampleRate = openRate
    }

    func attach(ring: MonitorSampleRing, sampleRate: Double) {
        self.ring = ring
        isRunning = true
        self.sampleRate = sampleRate
    }

    func stop() {
        isRunning = false
        sink = nil
        ring = nil
        sampleRate = 0
    }

    func setBlockSink(_ sink: MonitorBlockSink?) -> Bool {
        guard isRunning || sink == nil else { return false }
        self.sink = sink
        return true
    }
}

@MainActor
final class FakeMovingMicPlayback: MovingMicPlayback {
    var input: MovingMicPlaybackInput?
    var onEnded: ((String) -> Void)?
    private(set) var settings: [SignalGeneratorSettings] = []
    private(set) var lanes: [Int] = []
    private(set) var playing = false
    private(set) var stops = 0
    /// Refuses the play call with this index (0 is the silent start).
    var refuseAt: Int?

    var levelDB: Double? { playing ? settings.last?.levelDB : nil }

    func play(_ settings: SignalGeneratorSettings, lane: Int) throws {
        if let refuseAt, self.settings.count == refuseAt { throw MeasurementTakeError.unavailable("The renderer refused.") }
        self.settings.append(settings)
        lanes.append(lane)
        playing = true
    }

    func stop() -> Bool {
        playing = false
        stops += 1
        return true
    }
}

@MainActor
final class FakeMovingMicEnvironment: MovingMicCaptureEnvironment {
    var readinessReason: String?
    var laneChoices: [(index: Int, name: String, isLFE: Bool)] = [(0, "Left", false), (1, "Right", false), (2, "LFE", true)]
    var outputUID: String? = "out"
    var microphoneName: String? = "Test mic"
    var microphoneCalibration: RoomCorrectionMicrophoneCalibration?
    var routeResult: () throws -> MovingMicRoute
    var playbackFactory: (MovingMicRoute) -> MovingMicPlayback
    var playbackNotice: String?
    /// Adds one dropout every time the controller asks (every frame).
    var dropOnEveryFrame = false
    /// Adds one dropout when the controller asks for the `dropOnCall`-th time (1 is the first frame's event).
    var dropOnCall: Int?
    private(set) var dropoutCalls = 0
    private(set) var dropouts: UInt64 = 0
    private(set) var watching = false
    private(set) var playbacks: [MovingMicPlayback] = []
    private(set) var outputChange: (@MainActor (String?) -> Void)?

    init(rate: Double) {
        let mic = AudioInputDevice(
            deviceID: 1, uid: "mic", name: "Test mic", nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)])
        routeResult = { .liveGraph(microphone: mic, channel: 0, outputSampleRate: rate) }
        playbackFactory = { _ in FakeMovingMicPlayback() }
    }

    var lastPlayback: FakeMovingMicPlayback? { playbacks.last as? FakeMovingMicPlayback }

    func route() throws -> MovingMicRoute { try routeResult() }
    func stopPlaybackIfRunning() -> String? { playbackNotice }
    func makePlayback(for route: MovingMicRoute) -> MovingMicPlayback {
        let playback = playbackFactory(route)
        playbacks.append(playback)
        return playback
    }
    func observeOutputUID(_ onChange: @escaping @MainActor (String?) -> Void) -> AnyObject {
        outputChange = onChange
        return NSObject()
    }
    func beginDropoutWatch() { watching = true; dropouts = 0 }
    func dropoutCount() -> UInt64 {
        dropoutCalls += 1
        if dropOnEveryFrame || dropOnCall == dropoutCalls { dropouts += 1 }
        return dropouts
    }
    func endDropoutWatch() { watching = false }
}

/// A speaker in a room: one period of the excitation through a short FIR (circular, so it stays periodic), scaled by the
/// level the playback is at, plus a faint seeded noise floor.
struct SimulatedMovingMicRoom {
    static let taps: [Double] = [0.6, 0, 0, 0.25, -0.1]
    let period: [Float]
    let takeLevelDB: Double
    var position = 0
    var seed: UInt32 = 12_345
    /// Multiplies the signal from this sample on (a clipping microphone).
    var boostFrom: Int?
    var boost: Float = 1

    init(timeline: MovingMicTimeline) throws {
        let excitation = try MovingMicAverager.excitation(params: timeline.averagerParams(), seed: 1)
        let n = excitation.count
        period = (0..<n).map { i in
            var acc = 0.0
            for (k, h) in Self.taps.enumerated() { acc += h * Double(excitation[(i - k + n) % n]) }
            return Float(acc)
        }
        takeLevelDB = timeline.levelDB
    }

    static func responseDB(hz: Double, rate: Double) -> Double {
        var re = 0.0, im = 0.0
        for (k, h) in taps.enumerated() {
            let w = -2 * Double.pi * hz * Double(k) / rate
            re += h * cos(w)
            im += h * sin(w)
        }
        return 10 * log10(re * re + im * im)
    }

    mutating func next(_ count: Int, levelDB: Double?) -> [Float] {
        let gain: Float = levelDB.map { $0 <= -100 ? 0 : Float(pow(10, ($0 - takeLevelDB) / 20)) } ?? 0
        var out = [Float](repeating: 0, count: count)
        for i in 0..<count {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            let noise = 1e-6 * (Float(seed >> 9) / 8_388_608 - 0.5)
            var sample = gain * period[(position + i) % period.count]
            if let boostFrom, position + i >= boostFrom { sample *= boost }
            out[i] = sample + noise
        }
        position += count
        return out
    }
}

@MainActor
final class MovingMicCaptureTests: XCTestCase {
    static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    private var scheduled: [() -> Void] = []

    private func controller(_ mode: MovingMicCaptureController.Mode, environment: FakeMovingMicEnvironment,
                            monitor: FakeMovingMicMonitor) -> MovingMicCaptureController {
        let controller = MovingMicCaptureController(
            mode: mode, environment: environment, monitor: monitor,
            hop: { work in MainActor.assumeIsolated { work() } },
            schedule: { [unowned self] _, work in self.scheduled.append { MainActor.assumeIsolated { work() } } })
        controller.captureSeconds = 15
        return controller
    }

    /// Feeds the microphone through the sink, block by block, until `stop` holds or the take ends.
    private func drive(_ controller: MovingMicCaptureController, _ monitor: FakeMovingMicMonitor,
                       _ environment: FakeMovingMicEnvironment, room: inout SimulatedMovingMicRoom?,
                       block: Int = 4_096, until stop: () -> Bool = { false }) throws {
        var blocks = 0
        while controller.isRunning, !stop(), let sink = monitor.sink {
            if room == nil, let timeline = controller.timeline { room = try SimulatedMovingMicRoom(timeline: timeline) }
            let samples = room!.next(block, levelDB: environment.lastPlayback?.levelDB)
            sink.consume(samples, overrunFrames: 0)
            blocks += 1
            XCTAssertLessThan(blocks, 1_000_000, "the take never finished")
            if blocks >= 1_000_000 { return }
        }
    }

    private func isPreparing(_ phase: MovingMicCaptureController.Phase) -> Bool {
        if case .preparing = phase { return true }
        return false
    }

    // MARK: Timeline

    func testTimelineAtEveryRate() {
        for rate in Self.rates {
            let timeline = MovingMicTimeline(sampleRate: rate, captureSeconds: 30, levelDB: -20)
            XCTAssertEqual(timeline.periodFrames, MovingMicAverager.period(sampleRate: rate))
            XCTAssertGreaterThanOrEqual(Double(timeline.captureSamples) / rate, 30 - Double(timeline.periodFrames) / rate)
            XCTAssertLessThanOrEqual(Double(timeline.captureSamples) / rate, 30)
            XCTAssertEqual(timeline.fadeLevel(step: 0), -60)
            XCTAssertEqual(timeline.fadeLevel(step: MovingMicTimeline.fadeSteps), -20)
            XCTAssertEqual(Double(MovingMicTimeline.fadeSteps * timeline.stepSamples) / rate, 3, accuracy: 0.001)
            XCTAssertEqual(timeline.autoStopSeconds, timeline.totalSeconds + 2, accuracy: 1e-9)
            let settings = timeline.settings(levelDB: -20)
            XCTAssertEqual(settings.kind, .periodicBandPink)
            XCTAssertEqual(settings.periodFrames, timeline.periodFrames)
            XCTAssertNotNil(settings.stageParams(active: true, sampleRate: rate), "\(rate)")
            XCTAssertEqual(timeline.averagerParams().high_hz, min(20_000, 0.45 * rate), accuracy: 1e-6)
        }
        XCTAssertEqual(MovingMicTimeline(sampleRate: 48_000, captureSeconds: 30, levelDB: 0).levelDB, -6, "the ceiling clamps the level")
        XCTAssertEqual(MovingMicTimeline(sampleRate: 48_000, captureSeconds: 30, levelDB: -80).levelDB, -40)
    }

    // MARK: Full runs

    func testSingleTakeMatchesTheRoomAndSavesMagnitudeOnly() throws {
        let rate = 48_000.0
        let environment = FakeMovingMicEnvironment(rate: rate)
        let monitor = FakeMovingMicMonitor()
        monitor.openRate = rate
        let controller = controller(.single, environment: environment, monitor: monitor)
        controller.lane = 1
        controller.areaLabel = "Sofa"
        controller.start()
        XCTAssertTrue(environment.watching)
        var room: SimulatedMovingMicRoom?
        try drive(controller, monitor, environment, room: &room)
        XCTAssertEqual(controller.phase, .result)
        XCTAssertFalse(environment.watching)
        XCTAssertNil(monitor.sink)
        XCTAssertFalse(monitor.isRunning)
        let playback = try XCTUnwrap(environment.lastPlayback)
        XCTAssertFalse(playback.playing)
        XCTAssertEqual(Set(playback.lanes), [1], "every post plays on the chosen lane")
        let take = try XCTUnwrap(controller.takes.first)
        XCTAssertEqual(take.result.status.acceptedFrames, take.timeline.captureFrames)
        try assertMatchesRoom(take.result, rate: rate, tolerance: 0.2)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("E38S2-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = MeasurementLibrary(root: root)
        let saved = try controller.save(to: library, createdAt: Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertEqual(saved.count, 1)
        let loaded = try library.loadRecord(id: saved[0].id)
        XCTAssertEqual(loaded, saved[0])
        XCTAssertTrue(loaded.isMagnitudeOnly)
        XCTAssertFalse(loaded.hasImpulseResponse)
        XCTAssertEqual(loaded.method, .movingMicrophone)
        XCTAssertEqual(loaded.responseKind, .magnitudeOnly)
        XCTAssertNil(loaded.response?.phaseRadians)
        XCTAssertEqual(loaded.channel, "Right")
        XCTAssertEqual(loaded.movingMic?.areaLabel, "Sofa")
        XCTAssertNil(loaded.movingMic?.pairID)
        XCTAssertEqual(loaded.movingMic?.periodFrames, take.timeline.periodFrames)
    }

    func testPairPromptsBetweenTakesAndSavesOnePair() throws {
        let rate = 96_000.0
        let environment = FakeMovingMicEnvironment(rate: rate)
        let monitor = FakeMovingMicMonitor()
        monitor.openRate = rate
        let controller = controller(.pair, environment: environment, monitor: monitor)
        XCTAssertEqual(controller.pairLanes, [0, 1])
        controller.start()
        var room: SimulatedMovingMicRoom?
        try drive(controller, monitor, environment, room: &room)
        XCTAssertEqual(controller.phase, .betweenTakes)
        XCTAssertEqual(controller.takes.map(\.laneName), ["Left"])
        XCTAssertFalse(try XCTUnwrap(environment.lastPlayback).playing, "the noise is off between the takes")
        controller.continuePair()
        room = nil
        try drive(controller, monitor, environment, room: &room)
        XCTAssertEqual(controller.phase, .result)
        XCTAssertEqual(controller.takes.map(\.laneName), ["Left", "Right"])
        XCTAssertEqual(environment.playbacks.count, 2)
        XCTAssertEqual(Set((environment.playbacks[1] as! FakeMovingMicPlayback).lanes), [1])
        let records = controller.records()
        XCTAssertEqual(records.map(\.channel), ["Left", "Right"])
        XCTAssertNotNil(records[0].movingMic?.pairID)
        XCTAssertEqual(records[0].movingMic?.pairID, records[1].movingMic?.pairID)
    }

    /// The level-session path end to end at the eight rates: the real generator (periodic band pink) renders in the
    /// level session, the simulated room feeds its microphone ring, and the average matches the room.
    func testLevelSessionFullRunMatchesTheRoomAtEveryRate() throws {
        for rate in Self.rates {
            let transports = SyncLevelTransportFactory()
            let request = levelRequest(rate: rate)
            let environment = FakeMovingMicEnvironment(rate: rate)
            environment.routeResult = { .levelSession(request) }
            environment.playbackFactory = { _ in LevelSessionMovingMicPlayback(request: request, transport: transports.factory) }
            environment.playbackNotice = "Playback stopped for the measurement."
            let monitor = FakeMovingMicMonitor()
            let controller = controller(.single, environment: environment, monitor: monitor)
            controller.lane = 0
            controller.start()
            XCTAssertEqual(controller.notice, "Playback stopped for the measurement.")
            let pump = try XCTUnwrap(transports.pumps.first, "\(rate)")
            let ring = try XCTUnwrap(monitor.ring, "\(rate)")
            XCTAssertEqual(monitor.sampleRate, rate)
            var blocks = 0
            while controller.isRunning, let sink = monitor.sink, blocks < 200_000 {
                pump.render(2_048)
                sink.consume(ring.pop(maximum: 1 << 16), overrunFrames: ring.overrunFrames)
                blocks += 1
            }
            XCTAssertEqual(controller.phase, .result, "\(rate)")
            XCTAssertTrue(pump.cancelledOrStopped, "\(rate): the level session stopped")
            XCTAssertEqual(pump.otherLanePeak, 0, "\(rate): only the measured lane plays")
            let take = try XCTUnwrap(controller.takes.first, "\(rate)")
            XCTAssertEqual(take.result.status.rejectedFrames, 0, "\(rate)")
            try assertMatchesRoom(take.result, rate: rate, tolerance: 0.25)
        }
    }

    private func assertMatchesRoom(_ result: MovingMicAverager.Result, rate: Double, tolerance: Double,
                                   file: StaticString = #filePath, line: UInt = #line) throws {
        let top = 0.9 * min(20_000, 0.45 * rate)
        var worst = 0.0
        for (hz, db) in zip(result.frequenciesHz, result.magnitudeDB) where hz >= 30 && hz <= top {
            worst = max(worst, abs(db - SimulatedMovingMicRoom.responseDB(hz: hz, rate: rate)))
        }
        XCTAssertLessThan(worst, tolerance, "\(rate) Hz: worst \(worst) dB", file: file, line: line)
    }

    private func levelRequest(rate: Double) -> LevelSessionRequest {
        let uid = "moving-mic-output"
        let plan = LiveNChannelOutputRoutePlan(
            programLayout: .stereo, orderedDeviceUIDs: [uid], referenceDeviceUID: uid, physicalChannelCount: 2,
            programPhysicalChannels: [0, 1], subwooferPhysicalChannels: [], subwooferCount: 0,
            bassManagementEnabled: false, speakerCalibrations: [:], subwooferCalibrations: [])
        let input = AudioInputDevice(
            deviceID: 1, uid: "mic", name: "Mic", nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)])
        return LevelSessionRequest(routePlan: plan, outputs: [], input: input, inputChannel: 0, sampleRate: rate, lanes: [
            LevelSessionLane(roleIndex: 0, name: "Left", physicalChannel: 0, isLFE: false),
            LevelSessionLane(roleIndex: 1, name: "Right", physicalChannel: 1, isLFE: false),
        ])
    }

    // MARK: The fade, the auto-stop and the posts

    func testFadeStaircaseIsMonotonicOverThreeSecondsAndEveryPostCarriesTheAutoStop() throws {
        let rate = 44_100.0
        let environment = FakeMovingMicEnvironment(rate: rate)
        let monitor = FakeMovingMicMonitor()
        monitor.openRate = rate
        let controller = controller(.single, environment: environment, monitor: monitor)
        controller.levelDB = -14
        controller.start()
        var room: SimulatedMovingMicRoom?
        try drive(controller, monitor, environment, room: &room, block: 441)
        XCTAssertEqual(controller.phase, .result)
        let playback = try XCTUnwrap(environment.lastPlayback)
        let timeline = try XCTUnwrap(controller.timeline)
        let levels = playback.settings.map(\.levelDB)
        // Silent start, 31 fade posts from -60 to the take level, 5 fade-out posts back to -60.
        XCTAssertEqual(levels.count, 1 + MovingMicTimeline.fadeSteps + 1 + MovingMicTimeline.fadeOutSteps)
        XCTAssertEqual(levels[0], MovingMicTimeline.silentDB)
        let fade = Array(levels[1...(MovingMicTimeline.fadeSteps + 1)])
        XCTAssertEqual(fade.first, -60)
        XCTAssertEqual(fade.last, -14)
        for (a, b) in zip(fade, fade.dropFirst()) { XCTAssertLessThan(a, b) }
        let fadeOut = Array(levels.suffix(MovingMicTimeline.fadeOutSteps))
        for (a, b) in zip(fadeOut, fadeOut.dropFirst()) { XCTAssertGreaterThan(a, b) }
        XCTAssertEqual(fadeOut.last, -60)
        XCTAssertLessThanOrEqual(levels.max()!, SignalGeneratorSettings.hardCeilingDB)
        for settings in playback.settings {
            XCTAssertEqual(settings.autoStopSeconds, timeline.autoStopSeconds, accuracy: 1e-9)
            XCTAssertLessThanOrEqual(settings.autoStopSeconds, SignalGeneratorSettings.maxAutoStopSeconds)
            XCTAssertTrue(settings.muteOtherAudio)
        }
        // 30 steps of 0.1 s of microphone samples: 3 s from the first fade post to the take level.
        XCTAssertEqual(Double(MovingMicTimeline.fadeSteps * timeline.stepSamples) / rate, 3, accuracy: 1e-3)
        XCTAssertEqual(playback.stops, 1)
    }

    // MARK: Cancel, failure and stops

    private enum CancelPoint: CaseIterable { case preparing, capturing, finishing, betweenTakes, result }

    func testCancelInEachStateStopsTheNoiseAndSavesNothing() throws {
        for point in CancelPoint.allCases {
            let rate = 48_000.0
            let environment = FakeMovingMicEnvironment(rate: rate)
            let monitor = FakeMovingMicMonitor()
            monitor.openRate = rate
            let controller = controller(point == .betweenTakes ? .pair : .single, environment: environment, monitor: monitor)
            controller.start()
            var room: SimulatedMovingMicRoom?
            switch point {
            case .preparing:
                try drive(controller, monitor, environment, room: &room) {
                    if case .preparing(let progress) = controller.phase { return progress > 0.3 }
                    return false
                }
                XCTAssertTrue(isPreparing(controller.phase))
            case .capturing:
                try drive(controller, monitor, environment, room: &room) { (controller.live?.framesDone ?? 0) >= 3 }
                XCTAssertEqual(controller.phase, .capturing)
            case .finishing:
                try drive(controller, monitor, environment, room: &room) { controller.phase == .finishing }
                XCTAssertEqual(controller.phase, .finishing)
            case .betweenTakes, .result:
                try drive(controller, monitor, environment, room: &room)
                XCTAssertEqual(controller.phase, point == .result ? .result : .betweenTakes)
            }
            let playback = try XCTUnwrap(environment.lastPlayback)
            let sink = monitor.sink
            controller.cancel()
            XCTAssertEqual(controller.phase, .setup, "\(point)")
            XCTAssertTrue(controller.takes.isEmpty, "\(point)")
            XCTAssertFalse(playback.playing, "\(point): noise stopped")
            XCTAssertNil(monitor.sink, "\(point)")
            XCTAssertFalse(monitor.isRunning, "\(point): microphone closed")
            XCTAssertFalse(environment.watching, "\(point)")
            // A block the drain already held when the take was cancelled changes nothing.
            let posts = playback.settings.count
            sink?.consume([Float](repeating: 0.1, count: 48_000), overrunFrames: 0)
            XCTAssertEqual(playback.settings.count, posts, "\(point)")
            XCTAssertEqual(controller.phase, .setup, "\(point)")
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("E38S2-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let library = MeasurementLibrary(root: root)
            XCTAssertEqual(try controller.save(to: library), [], "\(point)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.path), "\(point): nothing written")
        }
    }

    func testClippingMicrophoneAbortsTheTake() throws {
        let rate = 48_000.0
        let environment = FakeMovingMicEnvironment(rate: rate)
        let monitor = FakeMovingMicMonitor()
        monitor.openRate = rate
        let controller = controller(.single, environment: environment, monitor: monitor)
        controller.start()
        var room: SimulatedMovingMicRoom?
        try drive(controller, monitor, environment, room: &room) { controller.phase == .capturing }
        let clipFrom = room?.position
        room?.boostFrom = clipFrom
        room?.boost = 1_000
        try drive(controller, monitor, environment, room: &room)
        XCTAssertEqual(controller.phase, .failed(MovingMicTakeFailure.clipped.errorDescription!))
        XCTAssertTrue(controller.takes.isEmpty)
        XCTAssertFalse(try XCTUnwrap(environment.lastPlayback).playing)
        let frames = try XCTUnwrap(controller.timeline).captureFrames
        XCTAssertLessThan(try XCTUnwrap(controller.live).framesDone, frames, "the take ends early, not after the full capture")
    }

    func testTooManyDropoutsAbortTheTake() throws {
        let rate = 48_000.0
        let environment = FakeMovingMicEnvironment(rate: rate)
        environment.dropOnEveryFrame = true
        let monitor = FakeMovingMicMonitor()
        monitor.openRate = rate
        let controller = controller(.single, environment: environment, monitor: monitor)
        controller.start()
        var room: SimulatedMovingMicRoom?
        try drive(controller, monitor, environment, room: &room)
        XCTAssertEqual(controller.phase, .failed(MovingMicTakeFailure.tooManyRejected.errorDescription!))
        XCTAssertGreaterThan(try XCTUnwrap(controller.live).status.rejectedDropout, 0)
        XCTAssertFalse(try XCTUnwrap(environment.lastPlayback).playing)
    }

    func testRingOverrunMarksTheFrameAsADropout() throws {
        let timeline = MovingMicTimeline(sampleRate: 48_000, captureSeconds: 15, levelDB: -20)
        let box = OSAllocatedUnfairLock(initialState: [MovingMicLiveFrame]())
        var frames: [MovingMicLiveFrame] { box.withLock { $0 } }
        let sink = try MovingMicCaptureSink(timeline: timeline, calibration: nil) { event in
            if case .frame(let frame) = event { box.withLock { $0.append(frame) } }
        }
        var room = try SimulatedMovingMicRoom(timeline: timeline)
        var overrun: UInt64 = 0
        var fed = 0
        let firstFrameEnd = timeline.preCaptureSamples + timeline.periodFrames
        while frames.count < 3 {
            let block = room.next(4_096, levelDB: -20)
            if fed > firstFrameEnd, frames.count == 1, overrun == 0 { overrun = 64 }
            sink.consume(block, overrunFrames: overrun)
            fed += block.count
        }
        XCTAssertEqual(frames[0].status.rejectedDropout, 0)
        XCTAssertEqual(frames[1].status.rejectedDropout, 1, "the frame the overrun landed in is rejected")
        XCTAssertEqual(frames[2].status.rejectedDropout, 1, "only that one")
    }

    /// G8 (E38 S3, recorded lag): the device dropout count is read when a frame's event arrives, so a dropout reported
    /// at the first frame's event is charged to the second frame, and only that one.
    func testADeviceDropoutIsChargedToTheNextFrame() throws {
        let rate = 48_000.0
        let environment = FakeMovingMicEnvironment(rate: rate)
        environment.dropOnCall = 1
        let monitor = FakeMovingMicMonitor()
        monitor.openRate = rate
        let controller = controller(.single, environment: environment, monitor: monitor)
        controller.start()
        var room: SimulatedMovingMicRoom?
        var seen: [MovingMicLiveFrame] = []
        try drive(controller, monitor, environment, room: &room, block: 1_024) {
            if let live = controller.live, seen.last != live { seen.append(live) }
            return seen.count >= 3
        }
        XCTAssertGreaterThanOrEqual(seen.count, 3)
        guard seen.count >= 3 else { return }
        XCTAssertEqual(seen[0].status.rejectedDropout, 0, "the frame whose event read the dropout was already kept")
        XCTAssertEqual(seen[1].status.rejectedDropout, 1, "the next frame carries it")
        XCTAssertEqual(seen[2].status.rejectedDropout, 1, "and only that one")
        controller.cancel()
    }

    func testOutputChangeStopsTheTake() throws {
        let environment = FakeMovingMicEnvironment(rate: 48_000)
        let monitor = FakeMovingMicMonitor()
        let controller = controller(.single, environment: environment, monitor: monitor)
        controller.start()
        environment.outputChange?("out")
        XCTAssertTrue(controller.isRunning, "the same output does not stop it")
        environment.outputChange?("other")
        XCTAssertEqual(controller.phase, .failed("The take stopped because the output device changed."))
        XCTAssertFalse(try XCTUnwrap(environment.lastPlayback).playing)
        XCTAssertFalse(monitor.isRunning)
    }

    func testNoiseEndingByItselfAndTheWatchdogStopTheTake() throws {
        let environment = FakeMovingMicEnvironment(rate: 48_000)
        let monitor = FakeMovingMicMonitor()
        let controller = controller(.single, environment: environment, monitor: monitor)
        controller.start()
        environment.lastPlayback?.onEnded?("The noise stopped because playback stopped.")
        XCTAssertEqual(controller.phase, .failed("The noise stopped because playback stopped."))
        XCTAssertFalse(monitor.isRunning)

        controller.retake()
        controller.start()
        XCTAssertEqual(scheduled.count, 2)
        scheduled[0]()  // the first take's watchdog is stale
        XCTAssertTrue(controller.isRunning)
        scheduled[1]()
        guard case .failed(let message) = controller.phase else { return XCTFail("\(controller.phase)") }
        XCTAssertTrue(message.contains("did not finish in time"))
        XCTAssertFalse(try XCTUnwrap(environment.lastPlayback).playing)
    }

    func testStartRefusalsAndRouteFailures() throws {
        let rate = 48_000.0
        let environment = FakeMovingMicEnvironment(rate: rate)
        let monitor = FakeMovingMicMonitor()
        let controller = controller(.single, environment: environment, monitor: monitor)

        environment.readinessReason = "Choose a measurement microphone."
        XCTAssertEqual(controller.startRefusal, "Choose a measurement microphone.")
        controller.start()
        XCTAssertEqual(controller.phase, .failed("Choose a measurement microphone."))
        XCTAssertTrue(environment.playbacks.isEmpty)
        environment.readinessReason = nil

        environment.routeResult = { throw MeasurementTakeError.engineIdle }
        controller.retake()
        controller.start()
        XCTAssertEqual(controller.phase, .failed(MeasurementTakeError.engineIdleMessage))

        // The microphone runs at another rate than the output: refused before any noise plays.
        environment.routeResult = { .liveGraph(microphone: AudioInputDevice(
            deviceID: 1, uid: "mic", name: "Mic", nominalSampleRate: 44_100, availableSampleRateRanges: []), channel: 0,
            outputSampleRate: rate) }
        monitor.openRate = 44_100
        controller.retake()
        controller.start()
        guard case .failed(let mismatch) = controller.phase else { return XCTFail("\(controller.phase)") }
        XCTAssertTrue(mismatch.contains("44.1 kHz") && mismatch.contains("48 kHz"), mismatch)
        XCTAssertTrue(environment.playbacks.isEmpty)
        XCTAssertFalse(monitor.isRunning)

        // A renderer that refuses the take gives its reason and leaves nothing running.
        monitor.openRate = rate
        environment.routeResult = { .liveGraph(microphone: AudioInputDevice(
            deviceID: 1, uid: "mic", name: "Mic", nominalSampleRate: rate, availableSampleRateRanges: []), channel: 0,
            outputSampleRate: rate) }
        environment.playbackFactory = { _ in let p = FakeMovingMicPlayback(); p.refuseAt = 0; return p }
        controller.retake()
        controller.start()
        XCTAssertEqual(controller.phase, .failed("The renderer refused."))
        XCTAssertFalse(monitor.isRunning)
        XCTAssertNil(monitor.sink)

        let pair = self.controller(.pair, environment: environment, monitor: monitor)
        environment.laneChoices = [(0, "Centre", false), (1, "LFE", true)]
        XCTAssertEqual(pair.startRefusal, "The output has no left and right lanes to measure as a pair.")
    }

    // MARK: Records

    func testOldRecordsDecodeAndKeepTheirMeaning() throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        // A record as every build before E38 wrote it: none of the E38 keys.
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        let written = try encoder.encode(MeasurementRecord(name: "Old", createdAt: Date(timeIntervalSince1970: 0), sampleRate: 48_000))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: written) as? [String: Any])
        for key in ["method", "responseKind", "movingMic"] { object[key] = nil }
        let sweep = try JSONSerialization.data(withJSONObject: object)
        let old = try decoder.decode(MeasurementRecord.self, from: sweep)
        XCTAssertNil(old.method)
        XCTAssertNil(old.movingMic)
        XCTAssertEqual(old.resolvedMethod, .sweep)
        XCTAssertFalse(old.isMagnitudeOnly)
        XCTAssertNoThrow(try old.requireImpulseResponse())
        var curve = old
        curve.hasImpulseResponse = false
        XCTAssertEqual(curve.resolvedMethod, .importedCurve)
        XCTAssertFalse(curve.isMagnitudeOnly)
    }

    /// A moving-mic record written by S2, before the summary carried a capture stamp (E38 S3).
    func testS2MovingMicRecordsWithoutAStampDecode() throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        var record = movingMicRecord()
        record.movingMic?.captureStamp = RoomCaptureStamp(
            timingTier: nil, sessionID: nil, outputDeviceUID: "dac", arrangementRevision: "r1")
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(record)) as? [String: Any])
        var summary = try XCTUnwrap(object["movingMic"] as? [String: Any])
        XCTAssertNotNil(summary["captureStamp"])
        summary["captureStamp"] = nil
        object["movingMic"] = summary
        let decoded = try decoder.decode(MeasurementRecord.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(decoded.movingMic?.captureStamp)
        var expected = record
        expected.movingMic?.captureStamp = nil
        XCTAssertEqual(decoded.movingMic, expected.movingMic)
    }

    private func movingMicRecord() -> MeasurementRecord {
        var record = MeasurementRecord(name: "Moving", createdAt: Date(timeIntervalSince1970: 1_000), sampleRate: 48_000)
        record.method = .movingMicrophone
        record.responseKind = .magnitudeOnly
        record.response = RoomCorrectionFrequencyResponse(frequenciesHz: [100, 1_000], magnitudeDB: [0, 1], phaseRadians: nil)
        record.movingMic = MovingMicCaptureSummary(
            periodFrames: 65_536, acceptedFrames: 20, rejectedFrames: 1, durationSeconds: 27.3, levelDBFS: -20,
            bandLowHz: 20, bandHighHz: 20_000, usableLowHz: 25, usableHighHz: 18_000, frameSpreadDB: 2.5,
            areaLabel: "Sofa", pairID: UUID())
        return record
    }

    func testSaveRefusesAMagnitudeOnlyRecordWithAnImpulseResponseOrPhase() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("E38S2-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = MeasurementLibrary(root: root)
        let record = movingMicRecord()
        XCTAssertThrowsError(try library.save(record, impulseResponse: [1, 0, 0]))
        XCTAssertThrowsError(try library.save(record, impulseResponse: nil, rawCapture: [0, 0]))
        var phased = record
        phased.response?.phaseRadians = [0, 0]
        XCTAssertThrowsError(try library.save(phased, impulseResponse: nil))
        let saved = try library.save(record, impulseResponse: nil)
        XCTAssertEqual(try library.loadRecord(id: saved.id), saved)
        XCTAssertEqual(try library.load().records.map(\.id), [saved.id])
    }

    func testEveryImpulseResponseConsumerRefusesAMovingMicAverage() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("E38S2-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = MeasurementLibrary(root: root)
        let saved = try library.save(movingMicRecord(), impulseResponse: nil)
        let refusal = MeasurementLibraryError.incompatible(MeasurementRecord.magnitudeOnlyRefusal)
        XCTAssertThrowsError(try saved.requireImpulseResponse()) { XCTAssertEqual($0 as? MeasurementLibraryError, refusal) }
        XCTAssertThrowsError(try library.roomCorrectionAnalysis(left: saved, right: saved)) {
            XCTAssertEqual($0 as? MeasurementLibraryError, refusal)
        }
        XCTAssertThrowsError(try MeasurementAnalysisSource.library(saved, from: library)) {
            XCTAssertEqual($0 as? MeasurementLibraryError, refusal)
        }
        XCTAssertThrowsError(try library.exportImpulseWAV(id: saved.id)) { XCTAssertEqual($0 as? MeasurementLibraryError, refusal) }
    }

    // MARK: Flag and screen fit

    func testTheLibraryEntryShowsOnlyWithTheFlag() throws {
        let flags = FeatureFlags()
        defer { flags.resetOverrides() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("E38S2-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = AudioIOEngine()
        let launcher = MovingMicCaptureLauncher(
            engine: engine,
            profiles: ProductProfileController(engine: engine, storageURL: root.appendingPathComponent("profiles.json")),
            calibration: RoomCorrectionCalibrationController(engine: engine))
        let model = MeasurementLibraryModel(library: MeasurementLibrary(root: root))
        let withEntry = MeasurementLibraryView(model: model, latestCapture: nil, movingMic: launcher)
        let withoutEntry = MeasurementLibraryView(model: model, latestCapture: nil)

        flags.setEnabled(false, for: .movingMicAverage)
        XCTAssertFalse(MovingMicCaptureLauncher.isAvailable)
        XCTAssertFalse(withEntry.showsMovingMicEntry, "flag off hides it")

        // The nightly flags-off matrix forces every graduated flag off, so the flag-on half cannot run there.
        try requireGraduated(.movingMicAverage)
        flags.setEnabled(true, for: .movingMicAverage)
        XCTAssertTrue(MovingMicCaptureLauncher.isAvailable)
        XCTAssertTrue(withEntry.showsMovingMicEntry, "flag on shows it")
        XCTAssertFalse(withoutEntry.showsMovingMicEntry, "a page without a launcher never shows it")
        XCTAssertTrue(FeatureFlag.movingMicAverage.graduated, "S3 graduates the flag")
    }

    func testTheSheetFitsAt1280x800And1920x1000InEveryState() throws {
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            for mode in [MovingMicCaptureController.Mode.single, .pair] {
                let rate = 48_000.0
                let environment = FakeMovingMicEnvironment(rate: rate)
                let monitor = FakeMovingMicMonitor()
                monitor.openRate = rate
                let controller = controller(mode, environment: environment, monitor: monitor)
                let root = FileManager.default.temporaryDirectory.appendingPathComponent("E38S2-\(UUID().uuidString)")
                let page = HostedPage(
                    MovingMicCaptureSheet(controller: controller, library: MeasurementLibrary(root: root)),
                    size: CGSize(width: MovingMicCaptureSheet.width, height: size.height))
                func check(_ state: String) {
                    page.settle(0.1)
                    // SwiftUI draws plain buttons without an NSButton, so only AppKit-backed controls are read here; the
                    // sheet's laid-out size bounds the rest.
                    let controls = page.controls
                    if state == "setup" { XCTAssertFalse(controls.isEmpty, "setup shows controls") }
                    XCTAssertLessThanOrEqual(page.hosting.fittingSize.width, MovingMicCaptureSheet.width + 0.5, "\(mode) \(state)")
                    for control in controls {
                        let frame = control.view.convert(control.view.bounds, to: page.hosting)
                        XCTAssertLessThanOrEqual(frame.maxX, MovingMicCaptureSheet.width + 0.5, "\(mode) \(state): \(control.label) \(control.title)")
                        XCTAssertLessThanOrEqual(frame.maxX, size.width + 0.5)
                        XCTAssertGreaterThanOrEqual(frame.minX, -0.5)
                    }
                    XCTAssertLessThanOrEqual(page.hosting.fittingSize.height, size.height, "\(mode) \(state) fits the height")
                }
                check("setup")
                controller.start()
                var room: SimulatedMovingMicRoom?
                try drive(controller, monitor, environment, room: &room) { controller.phase == .capturing && (controller.live?.framesDone ?? 0) > 1 }
                check("capturing")
                try drive(controller, monitor, environment, room: &room)
                check(mode == .pair ? "between takes" : "result")
                controller.cancel()
            }
        }
    }
}

/// A level-session transport the test renders block by block: lane `micLane` feeds the simulated room, and the room's
/// output reaches the microphone one block later, as through a real device.
/// Unchecked: single owner, only the main-actor test that made it renders or reads it.
final class SyncLevelPump: LevelSessionTransporting, @unchecked Sendable {
    private let context: OpaquePointer
    private let laneCount: Int
    let micLane: Int
    private var history = [Float](repeating: 0, count: SimulatedMovingMicRoom.taps.count)
    private var mic: [Float] = []
    private(set) var otherLanePeak: Float = 0
    private(set) var cancelledOrStopped = false
    var didStopCleanly: Bool { true }

    init(context: OpaquePointer, laneCount: Int, micLane: Int = 0) {
        self.context = context
        self.laneCount = laneCount
        self.micLane = micLane
    }

    func start() throws {}
    func stop() { cancelledOrStopped = true }
    func cancel() { cancelledOrStopped = true }

    func render(_ frames: Int) {
        let storage = (0..<laneCount).map { _ in UnsafeMutablePointer<Float>.allocate(capacity: frames) }
        defer { storage.forEach { $0.deallocate() } }
        var pointers: [UnsafeMutablePointer<Float>?] = storage
        var strides = [UInt32](repeating: 1, count: laneCount)
        if mic.count != frames { mic = [Float](repeating: 0, count: frames) }
        _ = mic.withUnsafeBufferPointer { m in
            N60LevelSessionProcess(context, m.baseAddress, 1, &pointers, &strides, UInt32(frames))
        }
        for lane in 0..<laneCount where lane != micLane {
            for f in 0..<frames { otherLanePeak = max(otherLanePeak, abs(storage[lane][f])) }
        }
        let taps = SimulatedMovingMicRoom.taps
        let out = storage[micLane]
        for f in 0..<frames {
            for k in stride(from: taps.count - 1, to: 0, by: -1) { history[k] = history[k - 1] }
            history[0] = out[f]
            var acc = 0.0
            for k in 0..<taps.count { acc += taps[k] * Double(history[k]) }
            mic[f] = Float(acc)
        }
    }
}

@MainActor
final class SyncLevelTransportFactory {
    private(set) var pumps: [SyncLevelPump] = []

    var factory: LevelSessionTransportFactory {
        { [unowned self] _, context, channels in
            MainActor.assumeIsolated {
                let pump = SyncLevelPump(context: context, laneCount: channels.count)
                self.pumps.append(pump)
                return pump
            } as SyncLevelPump
        }
    }
}
