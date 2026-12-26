import CoreAudio
import Foundation

/// E19 S12c: records one microphone channel into memory on the microphone's own clock, with an input-only IOProc and the
/// monitor ring (the `MeasurementInputMonitor` pattern: the callback only pushes into the SPSC ring, a 50 ms timer drains it).
@MainActor
final class ProbeMicrophoneRecorder: ProbeMicrophoneRecording {
    let sampleRate: Double
    private let deviceID: AudioDeviceID
    private let ring: MonitorSampleRing
    /// `nonisolated(unsafe)`: set once in `init` and read by `deinit`, which destroys it after the callback has stopped.
    nonisolated(unsafe) private let context: OpaquePointer
    private var ioProc: AudioDeviceIOProcID?
    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "notchsixty.probe.recorder", qos: .userInitiated)
    private let store = Store()
    private var overrunAtBegin: UInt64 = 0
    private(set) var overrunFrames: UInt64 = 0
    private let io: any InputCaptureIO
    /// Frames waiting in the ring.
    var bufferedFrames: Int { ring.availableFrames }

    /// `@unchecked Sendable`: `lock` guards `samples`, the only state.
    private final class Store: @unchecked Sendable {
        private let lock = NSLock()
        private var samples: [Float] = []
        func append(_ chunk: [Float]) { lock.lock(); samples.append(contentsOf: chunk); lock.unlock() }
        func take() -> [Float] { lock.lock(); defer { lock.unlock() }; let out = samples; samples = []; return out }
    }

    init(microphone: AudioInputDevice, channel: Int, io: any InputCaptureIO = CoreAudioInputCaptureIO()) throws {
        self.io = io
        let (status, asbd) = io.inputFormat(of: microphone.deviceID)
        guard status == noErr else { throw MeasurementInputMonitorError.coreAudioFailure("read the input format", status) }
        guard asbd.mFormatID == kAudioFormatLinearPCM, asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              asbd.mBitsPerChannel == 32, asbd.mSampleRate >= 8_000 else { throw MeasurementInputMonitorError.unsupportedFormat }
        guard channel >= 0, channel < Int(asbd.mChannelsPerFrame) else { throw MeasurementInputMonitorError.channelUnavailable }
        sampleRate = asbd.mSampleRate
        deviceID = microphone.deviceID
        do { ring = try MonitorSampleRing(capacityFrames: MeasurementInputMonitor.ringFrames(sampleRate: asbd.mSampleRate)) } catch {
            throw MeasurementInputMonitorError.allocationFailed
        }
        guard let context = N60MeasurementMonitorContextCreate(ring.handle, UInt32(channel)) else {
            throw MeasurementInputMonitorError.allocationFailed
        }
        self.context = context
    }

    deinit {
        // An abandoned recorder (dropped between `begin` and `finish`) stops its callback before the context goes.
        if let ioProc { io.stopAndDestroy(deviceID, ioProc) }
        N60MeasurementMonitorContextDestroy(context)
    }

    func begin() throws {
        ring.reset()
        overrunAtBegin = ring.overrunFrames
        overrunFrames = 0
        _ = store.take()
        let created = io.createIOProc(on: deviceID, context: context)
        ioProc = created.id
        guard created.status == noErr, let ioProc = created.id else {
            throw MeasurementInputMonitorError.coreAudioFailure("register the recorder", created.status)
        }
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(50))
        let ring = self.ring
        let store = self.store
        // `@Sendable`: runs on `queue`, not the main actor this is formed on. The ring has one consumer (this timer, then
        // `finish` once the queue is idle) and the store is locked.
        source.setEventHandler { @Sendable in store.append(ring.pop(maximum: ring.availableFrames)) }
        timer = source
        source.resume()
        let status = io.start(deviceID, ioProc)
        guard status == noErr else {
            _ = finish()
            throw MeasurementInputMonitorError.coreAudioFailure("start the recorder", status)
        }
    }

    func finish() -> [Float] {
        if let ioProc { io.stopAndDestroy(deviceID, ioProc) }
        ioProc = nil
        timer?.cancel()
        timer = nil
        queue.sync {}
        store.append(ring.pop(maximum: ring.availableFrames))
        let total = ring.overrunFrames
        overrunFrames = total >= overrunAtBegin ? total - overrunAtBegin : total
        return store.take()
    }
}
