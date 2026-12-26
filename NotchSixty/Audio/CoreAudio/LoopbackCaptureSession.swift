import CoreAudio
import Foundation

/// E22 S0b (`e22.bench-kit`): what the loopback probe needs from a capture, so tests inject a fake one.
@MainActor
protocol LoopbackCapturing: AnyObject {
    /// Starts capturing the given input channels (zero-based) of `device` at the device's nominal rate.
    func start(device: AudioInputDevice, channels: [Int]) throws
    /// Stops and returns one array per requested channel, plus the frames the ring dropped.
    func stop() -> LoopbackCapture
}

struct LoopbackCapture: Equatable {
    var sampleRate: Double
    var channels: [[Float]]
    var overrunFrames: UInt64
}

enum LoopbackCaptureError: Error, LocalizedError, Equatable {
    case alreadyRunning
    case noChannels
    case channelUnavailable(Int)
    case unsupportedFormat
    case allocationFailed
    case coreAudioFailure(String, Int32)

    var errorDescription: String? {
        switch self {
        case .alreadyRunning: "A loopback capture is already running."
        case .noChannels: "Choose at least one input channel."
        case .channelUnavailable(let c): "Input channel \(c + 1) is not on this device."
        case .unsupportedFormat: "The probe needs a 32-bit floating-point input stream."
        case .allocationFailed: "The probe could not allocate its capture buffers."
        case .coreAudioFailure(let action, let code): "Core Audio could not \(action) (\(code))."
        }
    }
}

/// Input-only capture on one device through the E11 monitor IOProc (`N60MeasurementMonitorIOProc`, unchanged): one
/// IOProc per requested channel, each filling its own SPSC ring, so the channels share the device clock and are sample
/// aligned. The callback allocates nothing and never waits (E11 S8); a worker queue drains the rings into arrays every
/// 50 ms. A drain that falls behind shows as counted overrun frames, which the report carries.
///
/// Capture only: no output is opened, no tap or aggregate is made, and the engine is not touched.
@MainActor
final class LoopbackCaptureSession: LoopbackCapturing {
    /// `@unchecked Sendable`: `samples` is touched only on the session's `queue` until `stop` has drained it; the rest on the main actor.
    private final class Channel: @unchecked Sendable {
        let ring: MonitorSampleRing
        var context: OpaquePointer?
        var ioProc: AudioDeviceIOProcID?
        var samples: [Float] = []
        init(ring: MonitorSampleRing) { self.ring = ring }
    }

    /// Longest run kept in memory (about 60 s at 384 kHz of one channel is 92 MB); draining stops at the limit and the ring then counts overrun frames.
    nonisolated static let maxSeconds = 60.0

    private let queue = DispatchQueue(label: "notchsixty.loopback.capture", qos: .userInitiated)
    private var timer: DispatchSourceTimer?
    private var capture: [Channel] = []
    private var deviceID: AudioDeviceID = 0
    private var sampleRate = 0.0
    private var running = false
    private let io: any InputCaptureIO

    init(io: any InputCaptureIO = CoreAudioInputCaptureIO()) { self.io = io }

    /// Frames waiting in the fullest ring (0 when stopped).
    var bufferedFrames: Int { capture.map(\.ring.availableFrames).max() ?? 0 }

    func start(device: AudioInputDevice, channels: [Int]) throws {
        guard !running else { throw LoopbackCaptureError.alreadyRunning }
        guard !channels.isEmpty else { throw LoopbackCaptureError.noChannels }
        let (status, asbd) = io.inputFormat(of: device.deviceID)
        guard status == noErr else { throw LoopbackCaptureError.coreAudioFailure("read the input format", status) }
        guard asbd.mFormatID == kAudioFormatLinearPCM, asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              asbd.mBitsPerChannel == 32, asbd.mSampleRate >= 8_000 else { throw LoopbackCaptureError.unsupportedFormat }
        for c in channels where c < 0 || c >= Int(asbd.mChannelsPerFrame) { throw LoopbackCaptureError.channelUnavailable(c) }

        deviceID = device.deviceID
        sampleRate = asbd.mSampleRate
        capture = []
        do {
            for channel in channels {
                let ring = try MonitorSampleRing(capacityFrames: MeasurementInputMonitor.ringFrames(sampleRate: sampleRate))
                let entry = Channel(ring: ring)
                guard let context = N60MeasurementMonitorContextCreate(ring.handle, UInt32(channel)) else {
                    throw LoopbackCaptureError.allocationFailed
                }
                entry.context = context
                capture.append(entry)
                let created = io.createIOProc(on: deviceID, context: context)
                entry.ioProc = created.id
                guard created.status == noErr, created.id != nil else {
                    throw LoopbackCaptureError.coreAudioFailure("register the capture callback", created.status)
                }
            }
            startTimer()
            for entry in capture {
                guard let ioProc = entry.ioProc else { continue }
                let started = io.start(deviceID, ioProc)
                guard started == noErr else { throw LoopbackCaptureError.coreAudioFailure("start the capture", started) }
            }
            running = true
        } catch {
            _ = stop()
            throw error
        }
    }

    func stop() -> LoopbackCapture {
        timer?.cancel()
        timer = nil
        for entry in capture {
            if let ioProc = entry.ioProc { io.stopAndDestroy(deviceID, ioProc) }
            entry.ioProc = nil
        }
        queue.sync {}  // a drain in flight finishes before the final one
        var overrun: UInt64 = 0
        for entry in capture {
            Self.drain(entry)
            overrun += entry.ring.overrunFrames
            if let context = entry.context { N60MeasurementMonitorContextDestroy(context) }
            entry.context = nil
        }
        let result = LoopbackCapture(sampleRate: sampleRate, channels: capture.map(\.samples), overrunFrames: overrun)
        capture = []
        running = false
        return result
    }

    private func startTimer() {
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(50))
        let entries = capture
        let limit = Int(Self.maxSeconds * sampleRate)
        // `@Sendable`: runs on `queue`, not the main actor this is formed on. `samples` is touched only there until `stop` has
        // cancelled the timer and waited for the queue.
        source.setEventHandler { @Sendable in
            for entry in entries where entry.samples.count < limit { Self.drain(entry) }
        }
        timer = source
        source.resume()
    }

    nonisolated private static func drain(_ entry: Channel) {
        while true {
            let chunk = entry.ring.pop(maximum: 1 << 14)
            if chunk.isEmpty { break }
            entry.samples.append(contentsOf: chunk)
        }
    }
}
