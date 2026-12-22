import AudioToolbox
import CoreAudio
import Combine
import os
import XCTest
@testable import NotchSixty

// E40 S3: callbacks formed in main-actor code run on their real queues with `DynamicActorIsolation` on. The setting puts
// an executor check at the start of such a closure, so an unmarked one crashes the test process here instead of the app.

// MARK: - Fakes

/// A microphone with no hardware: `N60MeasurementMonitorIOProc` runs on the fake's own device queue with the capture's real
/// context, as Core Audio's IO thread would run it.
final class FakeInputDeviceIO: InputCaptureIO, @unchecked Sendable {
    let sampleRate: Double
    let channels: Int
    let startStatus: OSStatus
    // The mutable state below is touched only on `device`.
    private let device = DispatchQueue(label: "test.fake-input-device", qos: .userInteractive)
    private var contexts: [OpaquePointer] = []
    private var runningCount = 0
    private var deliveredFrames = 0
    private var removed = 0

    init(sampleRate: Double, channels: Int, startStatus: OSStatus = noErr) {
        self.sampleRate = sampleRate
        self.channels = channels
        self.startStatus = startStatus
    }

    func inputFormat(of device: AudioDeviceID) -> (status: OSStatus, format: AudioStreamBasicDescription) {
        let bytes = UInt32(4 * channels)
        return (noErr, AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: bytes, mFramesPerPacket: 1,
            mBytesPerFrame: bytes, mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0))
    }

    func createIOProc(on _: AudioDeviceID, context: OpaquePointer) -> (status: OSStatus, id: AudioDeviceIOProcID?) {
        device.sync { contexts.append(context) }
        return (noErr, N60MeasurementMonitorIOProc)
    }

    func start(_: AudioDeviceID, _: AudioDeviceIOProcID) -> OSStatus {
        device.sync { if startStatus == noErr { runningCount += 1 } }
        return startStatus
    }

    func stopAndDestroy(_: AudioDeviceID, _: AudioDeviceIOProcID) {
        // The queue is serial, so no callback is in flight or starts after this returns.
        device.sync { contexts = []; runningCount = 0; removed += 1 }
    }

    /// Queues `lanes` (one array per channel) in device-sized callbacks. A callback queued after the stop does nothing.
    func deliver(_ lanes: [[Float]], blockFrames: Int = 512) {
        let frames = lanes[0].count
        for start in stride(from: 0, to: frames, by: blockFrames) {
            device.async { self.callback(lanes, start: start, count: min(blockFrames, frames - start)) }
        }
    }

    func waitForDevice() { device.sync {} }
    /// Frames the callbacks handed over before the stop.
    var delivered: Int { device.sync { deliveredFrames } }
    var removals: Int { device.sync { removed } }
    var registered: Int { device.sync { contexts.count } }

    private func callback(_ lanes: [[Float]], start: Int, count: Int) {
        guard runningCount > 0, runningCount == contexts.count else { return }
        var interleaved = [Float](repeating: 0, count: count * channels)
        for c in 0..<channels { for i in 0..<count { interleaved[i * channels + c] = lanes[c][start + i] } }
        interleaved.withUnsafeMutableBytes { bytes in
            var input = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                mNumberChannels: UInt32(channels), mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress))
            var output = AudioBufferList(mNumberBuffers: 0, mBuffers: AudioBuffer())
            var time = AudioTimeStamp()
            for context in contexts {
                _ = N60MeasurementMonitorIOProc(1, &time, &input, &time, &output, &time, UnsafeMutableRawPointer(context))
            }
        }
        deliveredFrames += count
    }
}

/// Collects what the monitor drains, on its drain queue. `gate` holds a drain in flight.
private final class CollectingBlockSink: MonitorBlockSink, @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Float] = []
    private var ranOnMain = false
    private var overruns: UInt64 = 0
    let entered = DispatchSemaphore(value: 0)
    let gate: DispatchSemaphore?
    init(gate: DispatchSemaphore? = nil) { self.gate = gate }

    func consume(_ block: [Float], overrunFrames: UInt64) {
        entered.signal()
        gate?.wait()
        lock.withLock {
            samples.append(contentsOf: block)
            overruns = overrunFrames
            if Thread.isMainThread { ranOnMain = true }
        }
    }
    var state: (samples: [Float], overruns: UInt64, onMain: Bool) { lock.withLock { (samples, overruns, ranOnMain) } }
}

/// A Core Audio property registry with no hardware. `fire` calls the block an owner registered, on the queue it gave.
private final class FakePropertyListeners: @unchecked Sendable {
    private struct Entry: @unchecked Sendable {
        let object: AudioObjectID
        let address: AudioObjectPropertyAddress
        let queue: DispatchQueue
        let block: AudioPropertyListener
    }
    private let lock = NSLock()
    private var entries: [Entry] = []
    private var mismatches = 0
    /// Runs at the start of every removal, before the fake takes its own lock.
    var onRemove: @Sendable () -> Void = {}

    var listeners: AudioPropertyListeners {
        AudioPropertyListeners(
            add: { object, address, queue, block in
                self.lock.withLock { self.entries.append(Entry(object: object, address: address, queue: queue, block: block)) }
                return noErr
            },
            remove: { object, address, queue, block in
                self.onRemove()
                self.lock.withLock {
                    // Core Audio removes a listener only when the object, the address, the queue and the block all match.
                    if let i = self.entries.firstIndex(where: {
                        $0.object == object && $0.address.mSelector == address.mSelector && $0.address.mScope == address.mScope
                            && $0.address.mElement == address.mElement && $0.queue === queue
                            && $0.block === block
                    }) { self.entries.remove(at: i) } else { self.mismatches += 1 }
                }
            })
    }

    var count: Int { lock.withLock { entries.count } }
    var unmatchedRemovals: Int { lock.withLock { mismatches } }

    /// Runs every matching block on its own queue and returns how many matched.
    @discardableResult
    func fire(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> Int {
        let matching = lock.withLock { entries.filter { $0.object == object && $0.address.mSelector == selector } }
        for entry in matching {
            entry.queue.async {
                var address = entry.address
                entry.block(1, &address)
            }
        }
        return matching.count
    }
}

// MARK: - Captures

@MainActor
final class RuntimeIsolationCaptureTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    private func microphone(rate: Double, channels: Int = 2) -> AudioInputDevice {
        AudioInputDevice(
            deviceID: 1, uid: "mic", name: "Test mic", nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], inputChannelCount: channels)
    }

    /// Every sample differs from its neighbours and between channels, so a lost, repeated or swapped sample shows.
    private func ramp(_ count: Int, seed: Int = 0) -> [Float] {
        (0..<count).map { Float(($0 &* 7 &+ seed &* 1_000_003) & 0xFF_FFFF) / 16_777_216 - 0.5 }
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 10, _ done: () -> Bool) {
        let end = Date().addingTimeInterval(timeout)
        while !done(), Date() < end { usleep(2_000) }
        XCTAssertTrue(done(), "timed out: \(what)")
    }

    /// Sends 2.5 rings of audio in three parts and waits for the timer to empty the ring between them: without a running
    /// timer the ring would overrun.
    private func sendInParts(_ lanes: [[Float]], to io: FakeInputDeviceIO, buffered: () -> Int, label: String) {
        let total = lanes[0].count
        let part = (total + 2) / 3
        for start in stride(from: 0, to: total, by: part) {
            io.deliver(lanes.map { Array($0[start..<min(start + part, total)]) })
            io.waitForDevice()
            waitUntil(label) { buffered() == 0 }
        }
    }

    func testTheLoopbackTimerDrainsEverySampleAtEveryRate() throws {
        for rate in Self.rates {
            let io = FakeInputDeviceIO(sampleRate: rate, channels: 2)
            let session = LoopbackCaptureSession(io: io)
            try session.start(device: microphone(rate: rate), channels: [0, 1])
            let count = 5 * MeasurementInputMonitor.ringFrames(sampleRate: rate) / 2
            let lanes = [ramp(count), ramp(count, seed: 1)]
            sendInParts(lanes, to: io, buffered: { session.bufferedFrames }, label: "loopback \(rate)")
            let result = session.stop()
            XCTAssertEqual(result.sampleRate, rate)
            XCTAssertEqual(result.overrunFrames, 0, "\(rate)")
            XCTAssertTrue(result.channels == lanes, "\(rate): the drain changed the samples")
            XCTAssertEqual(io.removals, 2)
        }
    }

    func testTheProbeTimerDrainsEverySampleAtEveryRate() throws {
        for rate in Self.rates {
            let io = FakeInputDeviceIO(sampleRate: rate, channels: 2)
            let recorder = try ProbeMicrophoneRecorder(microphone: microphone(rate: rate), channel: 1, io: io)
            try recorder.begin()
            let count = 5 * MeasurementInputMonitor.ringFrames(sampleRate: rate) / 2
            let lanes = [ramp(count), ramp(count, seed: 1)]
            sendInParts(lanes, to: io, buffered: { recorder.bufferedFrames }, label: "probe \(rate)")
            XCTAssertTrue(recorder.finish() == lanes[1], "\(rate): the drain changed the samples")
            XCTAssertEqual(recorder.overrunFrames, 0, "\(rate)")
            XCTAssertEqual(io.removals, 1)
        }
    }

    func testTheMonitorTimerDrainsEverySampleAtEveryRateAndPublishesOnMain() throws {
        for rate in Self.rates {
            let io = FakeInputDeviceIO(sampleRate: rate, channels: 2)
            let monitor = MeasurementInputMonitor(io: io)
            monitor.start(microphone: microphone(rate: rate), channel: 1)
            XCTAssertNil(monitor.lastError)
            let sink = CollectingBlockSink()
            XCTAssertTrue(monitor.setBlockSink(sink))
            let count = 5 * MeasurementInputMonitor.ringFrames(sampleRate: rate) / 2
            let lanes = [ramp(count), ramp(count, seed: 1)]
            sendInParts(lanes, to: io, buffered: { monitor.bufferedFrames }, label: "monitor \(rate)")
            waitUntil("the last block reaches the sink") { sink.state.samples.count >= count }
            XCTAssertTrue(sink.state.samples == lanes[1], "\(rate): the drain changed the samples")
            XCTAssertEqual(sink.state.overruns, 0, "\(rate)")
            XCTAssertFalse(sink.state.onMain, "the drain runs on the monitor's queue")
            let end = Date().addingTimeInterval(5)
            while monitor.reading == nil, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            XCTAssertNotNil(monitor.reading, "\(rate): the reading is published on the main actor")
            monitor.stop()
            XCTAssertEqual(io.removals, 1)
        }
    }

    /// A stop while the callback still delivers and the timer is draining: what comes back is an unbroken run from the first
    /// sample to the last one the device handed over.
    func testStoppingACaptureDuringADrainKeepsAnUnbrokenRun() throws {
        let rate = 384_000.0
        let lane = ramp(1 << 19)
        for attempt in 0..<8 {
            let io = FakeInputDeviceIO(sampleRate: rate, channels: 1)
            let session = LoopbackCaptureSession(io: io)
            try session.start(device: microphone(rate: rate, channels: 1), channels: [0])
            io.deliver([lane], blockFrames: 64)
            usleep(UInt32(48_000 + attempt * 1_000))  // the first drain is due at 50 ms
            let captured = session.stop()
            let delivered = io.delivered
            XCTAssertEqual(captured.channels[0].count, delivered)
            XCTAssertTrue(captured.channels[0] == Array(lane[0..<delivered]), "loopback attempt \(attempt)")
            XCTAssertEqual(session.bufferedFrames, 0)

            let probeIO = FakeInputDeviceIO(sampleRate: rate, channels: 1)
            let recorder = try ProbeMicrophoneRecorder(microphone: microphone(rate: rate, channels: 1), channel: 0, io: probeIO)
            try recorder.begin()
            probeIO.deliver([lane], blockFrames: 64)
            usleep(UInt32(48_000 + attempt * 1_000))
            let recorded = recorder.finish()
            let recordedFrames = probeIO.delivered
            XCTAssertTrue(recorded == Array(lane[0..<recordedFrames]), "probe attempt \(attempt)")
        }
    }

    /// The monitor's stop waits for the drain in flight, and nothing is delivered after it returns.
    func testStoppingTheMonitorWaitsForTheDrainInFlight() throws {
        let io = FakeInputDeviceIO(sampleRate: 48_000, channels: 1)
        let monitor = MeasurementInputMonitor(io: io)
        monitor.start(microphone: microphone(rate: 48_000, channels: 1), channel: 0)
        let gate = DispatchSemaphore(value: 0)
        let sink = CollectingBlockSink(gate: gate)
        XCTAssertTrue(monitor.setBlockSink(sink))
        io.deliver([ramp(4_800)])
        XCTAssertEqual(sink.entered.wait(timeout: .now() + 5), .success, "the timer drained on its queue")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { for _ in 0..<64 { gate.signal() } }
        monitor.stop()
        let atStop = sink.state.samples.count
        XCTAssertGreaterThan(atStop, 0, "the stop waited for the block in flight")
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        XCTAssertEqual(sink.state.samples.count, atStop)
        XCTAssertNil(monitor.reading, "a reading queued before the stop is dropped")
        XCTAssertEqual(io.registered, 0)
    }

    /// A device that refuses to start (unplugged between the format read and the start) leaves no timer or callback.
    func testADeviceLostAtStartIsTornDown() throws {
        let lost = OSStatus(kAudioHardwareBadDeviceError)
        let loopbackIO = FakeInputDeviceIO(sampleRate: 48_000, channels: 1, startStatus: lost)
        let session = LoopbackCaptureSession(io: loopbackIO)
        XCTAssertThrowsError(try session.start(device: microphone(rate: 48_000, channels: 1), channels: [0]))
        XCTAssertEqual(loopbackIO.registered, 0)
        let probeIO = FakeInputDeviceIO(sampleRate: 48_000, channels: 1, startStatus: lost)
        let recorder = try ProbeMicrophoneRecorder(microphone: microphone(rate: 48_000, channels: 1), channel: 0, io: probeIO)
        XCTAssertThrowsError(try recorder.begin())
        XCTAssertEqual(probeIO.registered, 0)
        let monitorIO = FakeInputDeviceIO(sampleRate: 48_000, channels: 1, startStatus: lost)
        let monitor = MeasurementInputMonitor(io: monitorIO)
        monitor.start(microphone: microphone(rate: 48_000, channels: 1), channel: 0)
        XCTAssertFalse(monitor.isRunning)
        XCTAssertNotNil(monitor.lastError)
        XCTAssertEqual(monitorIO.registered, 0)
        usleep(120_000)  // past two timer periods
    }

    /// G5: the moving-mic take's events leave the sink on the monitor's drain queue and reach the controller through its own
    /// (default) hop. The real monitor and timer run; only the microphone and the noise are fakes.
    func testTheMovingMicTakeAdvancesFromTheRealDrainQueueThroughTheDefaultHop() throws {
        let rate = 48_000.0
        let io = FakeInputDeviceIO(sampleRate: rate, channels: 1)
        let monitor = MeasurementInputMonitor(io: io)
        let environment = FakeMovingMicEnvironment(rate: rate)
        let controller = MovingMicCaptureController(mode: .single, environment: environment, monitor: monitor)
        controller.captureSeconds = 15
        controller.lane = 0
        controller.start()
        XCTAssertEqual(controller.phase, .preparing(progress: 0))
        let playback = try XCTUnwrap(environment.lastPlayback)
        XCTAssertEqual(playback.settings.count, 1, "only the silent start so far")
        let end = Date().addingTimeInterval(20)
        while controller.phase != .capturing, controller.isRunning, Date() < end {
            if monitor.bufferedFrames < 48_000 { io.deliver([ramp(24_000).map { $0 * 1e-4 }]) }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(controller.phase, .capturing)
        XCTAssertGreaterThan(playback.settings.count, MovingMicTimeline.fadeSteps, "every fade step reached the playback")
        controller.cancel()
        XCTAssertEqual(controller.phase, .setup)
        XCTAssertFalse(monitor.isRunning)
    }
}

// MARK: - Core Audio listeners

@MainActor
final class RuntimeIsolationListenerTests: XCTestCase {
    private let system = AudioObjectID(kAudioObjectSystemObject)

    private final class ThreadLog: @unchecked Sendable {
        private let lock = NSLock()
        private var main = 0
        private var background = 0
        func note() { lock.withLock { if Thread.isMainThread { main += 1 } else { background += 1 } } }
        var counts: [Int] { lock.withLock { [main, background] } }
    }

    private func spin(_ timeout: TimeInterval = 5, until done: () -> Bool) {
        let end = Date().addingTimeInterval(timeout)
        while !done(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
    }

    func testHardwareEventsArriveOnMainForRateDeviceListAndHogModeAndSurviveAStopInside() throws {
        let fake = FakePropertyListeners()
        let events = AudioHardwareEventMonitor(listeners: fake.listeners)
        let rate = ThreadLog(), devices = ThreadLog(), hog = ThreadLog()
        events.onSelectedOutputSampleRateChanged = { rate.note() }
        events.onDeviceListChanged = { devices.note() }
        try events.start()
        try events.monitorSampleRate(of: 7)
        try events.monitorMemberSampleRates(of: [8, 9])
        try events.monitorExclusiveAccess(of: 7) { hog.note() }
        XCTAssertEqual(fake.count, 5)
        XCTAssertEqual(fake.fire(7, kAudioDevicePropertyNominalSampleRate), 1)
        XCTAssertEqual(fake.fire(8, kAudioDevicePropertyNominalSampleRate), 1)
        XCTAssertEqual(fake.fire(9, kAudioDevicePropertyNominalSampleRate), 1)
        XCTAssertEqual(fake.fire(system, kAudioHardwarePropertyDevices), 1)
        XCTAssertEqual(fake.fire(7, kAudioDevicePropertyHogMode), 1)
        spin { rate.counts[0] == 3 && devices.counts[0] == 1 && hog.counts[0] == 1 }
        XCTAssertEqual(rate.counts, [3, 0])
        XCTAssertEqual(devices.counts, [1, 0])
        XCTAssertEqual(hog.counts, [1, 0])

        // The device is unplugged and the owner stops from inside the callback, with another event already queued.
        events.onDeviceListChanged = { [weak events] in devices.note(); events?.stop() }
        fake.fire(system, kAudioHardwarePropertyDevices)
        fake.fire(7, kAudioDevicePropertyNominalSampleRate)
        spin { devices.counts[0] == 2 }
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        XCTAssertEqual(devices.counts, [2, 0])
        XCTAssertEqual(fake.count, 0, "every listener was removed with the object, queue and block it was added with")
        XCTAssertEqual(fake.unmatchedRemovals, 0)
    }

    func testFollowOutputEventsArriveOnMainAndSurviveAStopInside() throws {
        let fake = FakePropertyListeners()
        let source = CoreAudioFollowOutputEventSource(listeners: fake.listeners, resolveDevice: { $0 == "usb" ? 7 : nil })
        let log = ThreadLog(), list = ThreadLog()
        source.onDefaultOutputChanged = { _ in log.note() }
        source.onDeviceListChanged = { list.note() }
        try source.start()
        source.monitorDataSource(ofDeviceUID: "usb")
        XCTAssertEqual(fake.count, 3)
        XCTAssertEqual(fake.fire(system, kAudioHardwarePropertyDefaultOutputDevice), 1)
        XCTAssertEqual(fake.fire(system, kAudioHardwarePropertyDevices), 1)
        // The data-source block runs on main; it reports only when a real device answers, so it reports nothing here.
        XCTAssertEqual(fake.fire(7, kAudioDevicePropertyDataSource), 1)
        spin { log.counts[0] == 1 && list.counts[0] == 1 }
        XCTAssertEqual(log.counts, [1, 0])
        XCTAssertEqual(list.counts, [1, 0])
        source.onDefaultOutputChanged = { [weak source] _ in log.note(); source?.stop() }
        fake.fire(system, kAudioHardwarePropertyDefaultOutputDevice)
        fake.fire(system, kAudioHardwarePropertyDevices)
        spin { log.counts[0] == 2 }
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        XCTAssertEqual(fake.count, 0)
        XCTAssertEqual(fake.unmatchedRemovals, 0)
    }

    func testVolumeAndMuteEventsArriveOnMainAndSurviveAStopInside() throws {
        let fake = FakePropertyListeners()
        let volume = CoreAudioMasterVolumeController(listeners: fake.listeners)
        let log = ThreadLog()
        volume.onExternalChange = { log.note() }
        let addresses = [UInt32(1), 2].map {
            AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioDevicePropertyScopeOutput, mElement: $0)
        }
        try volume.installListeners(deviceID: 7, volumeAddresses: addresses, muteReadable: true)
        XCTAssertEqual(fake.fire(7, kAudioDevicePropertyVolumeScalar), 2)
        XCTAssertEqual(fake.fire(7, kAudioDevicePropertyMute), 1)
        spin { log.counts[0] == 3 }
        XCTAssertEqual(log.counts, [3, 0])
        volume.onExternalChange = { [weak volume] in log.note(); volume?.stopMonitoring() }
        fake.fire(7, kAudioDevicePropertyVolumeScalar)
        spin { log.counts[0] >= 4 }
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        XCTAssertEqual(fake.count, 0)
        XCTAssertEqual(fake.unmatchedRemovals, 0)
    }

    func testRateObservationAndSatelliteSettingsArriveOnMainAndEndWhenDropped() throws {
        let fake = FakePropertyListeners()
        let log = ThreadLog(), settings = ThreadLog()
        let observation = try XCTUnwrap(CoreAudioOutputSampleRateController(listeners: fake.listeners)
            .observeNominalRate(deviceID: 7) { log.note() })
        var satellite = CoreAudioSatelliteDriver(listeners: fake.listeners).observeDeviceSettings(deviceID: 8) { settings.note() }
        XCTAssertNotNil(satellite)
        XCTAssertEqual(fake.count, 3)
        fake.fire(7, kAudioDevicePropertyNominalSampleRate)
        fake.fire(8, kAudioDevicePropertyNominalSampleRate)
        fake.fire(8, kAudioDevicePropertyBufferFrameSize)
        spin { log.counts[0] == 1 && settings.counts[0] == 2 }
        XCTAssertEqual(log.counts, [1, 0])
        XCTAssertEqual(settings.counts, [2, 0])
        observation.cancel()
        satellite = nil
        XCTAssertEqual(fake.count, 0)
        XCTAssertEqual(fake.unmatchedRemovals, 0)
    }

    /// G6: a removed listener is gone. Core Audio holds the block until a removal matches it, so what the block captured is
    /// released only when the removal worked. `kAudioHardwarePropertyDevices` is only listened to; nothing is changed.
    func testRemovingAListenerFromCoreAudioReleasesIt() throws {
        final class Token {}
        let address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        weak var released: Token?
        try autoreleasepool {
            let token = Token()
            released = token
            let listener = AudioPropertyListener { _, _ in _ = token }
            let status = AudioPropertyListeners.coreAudio.add(system, address, .main, listener)
            try XCTSkipUnless(status == noErr, "Core Audio is not available here (\(status))")
            AudioPropertyListeners.coreAudio.remove(system, address, .main, listener)
        }
        spin { released == nil }
        XCTAssertNil(released, "Core Audio still holds the listener after its removal")
    }

    /// Core Audio neither waits for a listener that is running nor deadlocks when a listener removes itself. Toggles
    /// `kAudioHardwarePropertySleepingIsAllowed`, which applies to this process only, and puts it back.
    func testRemovingARunningListenerReturnsAtOnceAndAListenerCanRemoveItself() throws {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertySleepingIsAllowed, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var original: UInt32 = 1, size = UInt32(MemoryLayout<UInt32>.size)
        try XCTSkipUnless(
            AudioObjectGetPropertyData(system, &address, 0, nil, &size, &original) == noErr, "Core Audio is not available here")
        func set(_ value: UInt32) { var value = value; AudioObjectSetPropertyData(system, &address, 0, nil, size, &value) }
        defer { set(original) }
        let core = AudioPropertyListeners.coreAudio, queue = DispatchQueue(label: "runtime-isolation.listener")

        let entered = DispatchSemaphore(value: 0), gate = DispatchSemaphore(value: 0)
        let running = AudioPropertyListener { @Sendable _, _ in entered.signal(); gate.wait() }
        XCTAssertEqual(core.add(system, address, queue, running), noErr)
        set(original == 0 ? 1 : 0)
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        let started = Date()
        core.remove(system, address, queue, running)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
        gate.signal()
        queue.sync {}

        var fired = 0
        var own: AudioPropertyListener?
        own = AudioPropertyListener { [address] _, _ in
            fired += 1
            if let own { core.remove(AudioObjectID(kAudioObjectSystemObject), address, .main, own) }
        }
        XCTAssertEqual(core.add(system, address, .main, try XCTUnwrap(own)), noErr)
        set(original)
        spin { fired > 0 }
        XCTAssertEqual(fired, 1)
        set(original == 0 ? 1 : 0)
        spin(0.3) { fired > 1 }
        XCTAssertEqual(fired, 1, "the listener removed itself")
        own = nil
    }

    /// The default-output observer's block runs on its own utility queue; the monitor's closure hops to the main actor.
    func testTheDefaultOutputObserverRunsOffMainAndTheMonitorPublishesOnMain() async throws {
        final class Reader: DefaultOutputDeviceReading, @unchecked Sendable {
            private let lock = NSLock()
            private var uid: String? = "first"
            func set(_ value: String?) { lock.withLock { uid = value } }
            func defaultOutputDeviceUID() -> String? { lock.withLock { uid } }
        }
        let fake = FakePropertyListeners()
        let direct = CoreAudioDefaultOutputChangeObserver(listeners: fake.listeners)
        let log = ThreadLog()
        direct.start { log.note() }
        fake.fire(system, kAudioHardwarePropertyDefaultOutputDevice)
        for _ in 0..<500 where log.counts == [0, 0] { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(log.counts, [0, 1])
        direct.stop()
        XCTAssertEqual(fake.count, 0)

        let reader = Reader()
        let monitor = DefaultOutputMonitor(
            reader: reader, observer: CoreAudioDefaultOutputChangeObserver(listeners: fake.listeners))
        monitor.start()
        for _ in 0..<500 where monitor.defaultOutputUID != "first" { try await Task.sleep(for: .milliseconds(5)) }
        reader.set(nil)  // the default output is unplugged
        XCTAssertEqual(fake.fire(system, kAudioHardwarePropertyDefaultOutputDevice), 1)
        for _ in 0..<500 where monitor.defaultOutputUID != nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNil(monitor.defaultOutputUID)
        monitor.stop()
        XCTAssertEqual(fake.count, 0)
        XCTAssertEqual(fake.unmatchedRemovals, 0)
    }

    /// The dither follower republishes from its own queue when a stream's physical format changes, and a stop while that
    /// read is running removes the listener.
    func testTheDitherFollowerRepublishesOffMainAndStopsDuringARead() throws {
        let fake = FakePropertyListeners()
        let configuration = UnifiedGraphConfiguration(sampleRate: 48_000, lanes: [UnifiedGraphLane(), UnifiedGraphLane()])
        let host = try UnifiedGraphHost(spec: try configuration.makeSpec())
        defer { host.release() }
        let log = ThreadLog()
        let entered = DispatchSemaphore(value: 0), gate = DispatchSemaphore(value: 0)
        let follower = OutputDitherFollower(
            host: host, members: [OutputDitherMember(deviceID: 7, laneOffset: 0, channelCount: 2)], laneCount: 2,
            reader: { @Sendable _ in log.note(); entered.signal(); gate.wait(); return [] }, listeners: fake.listeners,
            streams: { _ in [70, 71] })
        follower.listen()
        XCTAssertEqual(fake.count, 2)
        XCTAssertEqual(fake.fire(70, kAudioStreamPropertyPhysicalFormat), 1)
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        follower.stop()
        gate.signal()
        XCTAssertEqual(log.counts, [0, 1])
        XCTAssertEqual(fake.count, 0)
        XCTAssertEqual(fake.unmatchedRemovals, 0)
    }

    /// A released host removes its dither listeners after letting go of its own lock, which the listener takes to republish.
    func testReleasingTheHostRemovesTheDitherListenersOutsideItsLock() throws {
        let fake = FakePropertyListeners()
        let configuration = UnifiedGraphConfiguration(sampleRate: 48_000, lanes: [UnifiedGraphLane(), UnifiedGraphLane()])
        let host = try UnifiedGraphHost(spec: try configuration.makeSpec())
        let follower = OutputDitherFollower(
            host: host, members: [OutputDitherMember(deviceID: 7, laneOffset: 0, channelCount: 2)], laneCount: 2,
            reader: { @Sendable _ in [] }, listeners: fake.listeners, streams: { _ in [70, 71] })
        follower.listen()
        host.ditherFollower = follower
        let removals = OSAllocatedUnfairLock(initialState: [Bool]())
        fake.onRemove = { [unowned host] in
            let read = DispatchSemaphore(value: 0)
            DispatchQueue.global().async { _ = host.currentDitherGroups; read.signal() }
            let free = read.wait(timeout: .now() + 2) == .success
            removals.withLock { $0.append(free) }
        }
        host.release()
        XCTAssertEqual(removals.withLock { $0 }, [true, true], "the host lock is free during each removal")
        XCTAssertEqual(fake.count, 0)
        XCTAssertNil(host.ditherFollower)
    }
}

/// E40 S3: the shared notification sink. Every main-actor owner of a notification goes through it, including the app's
/// own quit and became-active handlers (`ProductController`, `OutputFollowWiring`), whose real notices cannot be posted here.
@MainActor
final class RuntimeIsolationNotificationTests: XCTestCase {
    func testAMainThreadPostRunsBeforeItReturnsAndABackgroundPostRunsOnMain() async throws {
        let name = Notification.Name("RuntimeIsolation-\(UUID().uuidString)")
        var runs: [Bool] = []
        var sink: AnyCancellable? = NotificationCenter.default.mainActorSink(for: name) { runs.append(Thread.isMainThread) }
        NotificationCenter.default.post(name: name, object: nil)
        XCTAssertEqual(runs, [true], "quitting relies on the handler finishing inside the post")

        await Task.detached { NotificationCenter.default.post(name: name, object: nil) }.value
        for _ in 0..<500 where runs.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(runs, [true, true])

        withExtendedLifetime(sink) {}
        sink = nil
        NotificationCenter.default.post(name: name, object: nil)
        XCTAssertEqual(runs.count, 2)
    }
}
