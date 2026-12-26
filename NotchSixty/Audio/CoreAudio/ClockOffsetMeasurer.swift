import CoreAudio
import Foundation

// E37 S4a: the device-offset measurement on the live satellite path (design note "Offset measurement (S4)"; Q11 (i) is
// the stated exception to Q3: only this measurement runs on the satellite path, all other calibration stays on the
// aggregate). The probe player in the master callback plays the timing chirp on one master channel and one satellite
// channel at the same graph frame; a loopback recorder on one two-input device records both cables. A cable check plays one
// channel at a time first, so a swapped cable (which would flip the sign) is refused by name. Control plane only: nothing
// here runs in an audio callback.

/// The probe side: `SatelliteOutputController` in production, a fake in tests.
protocol ClockOffsetProbing: AnyObject {
    /// Flattened channels of the master block (nil: none). False when the path has no probe.
    func setProbeTargets(_ channelA: UInt32?, _ channelB: UInt32?) -> Bool
    func cueProbe()
}

/// The capture side: one window of two loopback inputs. `action` runs once the recorder is receiving, so the probe it
/// cues lands inside the window.
protocol ClockOffsetLoopbackRecording: AnyObject {
    var sampleRate: Double { get }
    func capture(seconds: Double, during action: () -> Void) async throws -> (a: [Float], b: [Float])
}

enum ClockOffsetMeasurementError: Error, Equatable, LocalizedError {
    case noProbe
    /// The probe on `device`'s cable arrived on the other input (or both): the cables are swapped or crossed.
    case cableWrongInput(device: String)
    /// The probe on `device`'s cable arrived nowhere: not connected, wrong channel, or the device is muted.
    case cableNoSignal(device: String)
    case weakArrival
    case spread(masterFrames: Double)
    case overLimit(seconds: Double)
    case recorder(String)
    case failed(Int32)

    var errorDescription: String? {
        switch self {
        case .noProbe: "The satellite path is not running, so there is nothing to measure."
        case .cableWrongInput(let device): "The probe from \(device) arrived on the wrong input. Swap the two loopback cables."
        case .cableNoSignal(let device): "Nothing arrived from \(device). Check its loopback cable and channel."
        case .weakArrival: "The probe arrived too weakly to time. Check the input level and the cables."
        case .spread(let frames): String(format: "The repeats disagree by %.2f samples; measure again.", frames)
        case .overLimit(let seconds): String(format: "The offset (%.1f ms) is over the graph's delay limit.", seconds * 1_000)
        case .recorder(let reason): "The loopback input could not record: \(reason)."
        case .failed(let code): "The offset estimate failed (\(code))."
        }
    }
}

struct ClockOffsetMeasurement: Equatable {
    /// Satellite arrival minus master arrival (positive: the satellite plays later).
    var offsetSeconds: Double
    /// `offsetSeconds` minus what the reports already explain: what the profile stores.
    var residualSeconds: Double
    var spreadMasterFrames: Double
    var repeats: UInt32
}

/// The offset chirp (2 to 18 kHz, 50 ms, -30 dBFS peak; `n60_measure_offset_chirp_defaults`) at a rate.
enum ClockOffsetProbeSignal {
    static func samples(rate: Double) -> [Float] {
        var params = n60_measure_chirp_params()
        n60_measure_offset_chirp_defaults(rate, &params)
        var length: UInt64 = 0
        guard n60_measure_chirp_length(&params, &length) == N60_MEASURE_OK, length > 0 else { return [] }
        var out = [Float](repeating: 0, count: Int(length))
        var count: UInt64 = 0
        let status = out.withUnsafeMutableBufferPointer { n60_measure_chirp_generate(&params, $0.baseAddress!, length, &count) }
        return status == N60_MEASURE_OK ? out : []
    }
}

/// `@unchecked Sendable`: every field is immutable; the probe's calls take the satellite path's own lock, and the recorder
/// belongs to the one `measure` the caller awaits.
final class ClockOffsetMeasurer: @unchecked Sendable {
    static let defaultRepeats: UInt32 = 8
    /// One capture window: the chirp (50 ms) plus both devices' latencies and the satellite path, with room to spare.
    static let windowSeconds = 0.4

    private let probe: ClockOffsetProbing
    private let recorder: ClockOffsetLoopbackRecording
    private let masterRate: Double
    private let repeats: UInt32

    init(probe: ClockOffsetProbing, recorder: ClockOffsetLoopbackRecording, masterRate: Double, repeats: UInt32 = defaultRepeats) {
        self.probe = probe
        self.recorder = recorder
        self.masterRate = masterRate
        self.repeats = min(max(repeats, 1), UInt32(N60_MEASURE_OFFSET_MAX_REPEATS))
    }

    /// `masterChannel` and `satelliteChannel` are flattened channels of the master block. `reportedMasterSeconds` and
    /// `reportedSatelliteSeconds` are the latencies the app already accounts for (HAL latency; the satellite's includes its
    /// path latency), so the residual is what the reports miss.
    func measure(
        masterChannel: UInt32, satelliteChannel: UInt32, masterName: String, satelliteName: String,
        reportedMasterSeconds: Double, reportedSatelliteSeconds: Double
    ) async throws -> ClockOffsetMeasurement {
        let rate = recorder.sampleRate
        let template = ClockOffsetProbeSignal.samples(rate: rate)
        guard !template.isEmpty, masterRate > 0 else { throw ClockOffsetMeasurementError.recorder("unsupported rate") }
        var params = n60_measure_offset_params()
        n60_measure_offset_defaults(rate, masterRate, &params)
        defer { _ = probe.setProbeTargets(nil, nil) }

        // Cable check: each device's probe alone must arrive on its own input only.
        for (channel, expected, name) in [(masterChannel, UInt32(0), masterName), (satelliteChannel, UInt32(1), satelliteName)] {
            guard probe.setProbeTargets(expected == 0 ? channel : nil, expected == 1 ? channel : nil) else {
                throw ClockOffsetMeasurementError.noProbe
            }
            let take = try await recorder.capture(seconds: Self.windowSeconds) { probe.cueProbe() }
            var cable = n60_measure_offset_cable()
            let status = Self.withCapture(take) { a, b, frames in
                template.withUnsafeBufferPointer {
                    n60_measure_offset_check_cable(&params, $0.baseAddress!, UInt64($0.count), a, b, frames, expected, &cable)
                }
            }
            switch status {
            case N60_MEASURE_OK: break
            case N60_MEASURE_ERR_OFFSET_WRONG_INPUT: throw ClockOffsetMeasurementError.cableWrongInput(device: name)
            case N60_MEASURE_ERR_OFFSET_WEAK: throw ClockOffsetMeasurementError.cableNoSignal(device: name)
            default: throw ClockOffsetMeasurementError.failed(status)
            }
        }

        // Both probes at the same graph frame, `repeats` times.
        guard probe.setProbeTargets(masterChannel, satelliteChannel) else { throw ClockOffsetMeasurementError.noProbe }
        var a: [Float] = [], b: [Float] = []
        var frames = 0
        for _ in 0..<repeats {
            let take = try await recorder.capture(seconds: Self.windowSeconds) { probe.cueProbe() }
            let n = min(take.a.count, take.b.count)
            guard n >= template.count else { throw ClockOffsetMeasurementError.recorder("short capture") }
            if frames == 0 { frames = n }
            // Every repeat has the same length (the recorder's window); trim to the first.
            a.append(contentsOf: take.a.prefix(frames))
            b.append(contentsOf: take.b.prefix(frames))
            guard a.count == b.count, a.count % frames == 0 else { throw ClockOffsetMeasurementError.recorder("short capture") }
        }
        var result = n60_measure_offset_result()
        let status = a.withUnsafeBufferPointer { pa in
            b.withUnsafeBufferPointer { pb in
                template.withUnsafeBufferPointer {
                    n60_measure_offset_estimate(
                        &params, $0.baseAddress!, UInt64($0.count), pa.baseAddress!, pb.baseAddress!, UInt64(frames), repeats,
                        &result)
                }
            }
        }
        switch status {
        case N60_MEASURE_OK: break
        case N60_MEASURE_ERR_OFFSET_WEAK: throw ClockOffsetMeasurementError.weakArrival
        case N60_MEASURE_ERR_OFFSET_SPREAD: throw ClockOffsetMeasurementError.spread(masterFrames: result.spread_master_frames)
        case N60_MEASURE_ERR_OFFSET_LIMIT: throw ClockOffsetMeasurementError.overLimit(seconds: result.offset_seconds)
        default: throw ClockOffsetMeasurementError.failed(status)
        }
        return ClockOffsetMeasurement(
            offsetSeconds: result.offset_seconds,
            residualSeconds: result.offset_seconds - (reportedSatelliteSeconds - reportedMasterSeconds),
            spreadMasterFrames: result.spread_master_frames, repeats: repeats)
    }

    private static func withCapture(
        _ take: (a: [Float], b: [Float]), _ body: (UnsafePointer<Float>, UnsafePointer<Float>, UInt64) -> Int32
    ) -> Int32 {
        let n = min(take.a.count, take.b.count)
        guard n > 0 else { return N60_MEASURE_ERR_ARGUMENT }
        return take.a.withUnsafeBufferPointer { pa in
            take.b.withUnsafeBufferPointer { pb in body(pa.baseAddress!, pb.baseAddress!, UInt64(n)) }
        }
    }
}

/// The production recorder: an input-only IOProc on the loopback input device (`N60LoopbackRecorder.c`), no aggregate.
final class CoreAudioLoopbackRecorder: ClockOffsetLoopbackRecording {
    let sampleRate: Double
    private let deviceID: AudioDeviceID
    private let recorder: UnsafeMutablePointer<N60LoopbackRecorder>
    private var procID: AudioDeviceIOProcID?

    /// Opens and starts the IOProc. `channelA` and `channelB` are zero-based flattened input channels of the device.
    init(deviceID: AudioDeviceID, channelA: UInt32, channelB: UInt32) throws {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat, mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain)
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &asbd) == noErr,
              asbd.mFormatID == kAudioFormatLinearPCM, asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              asbd.mBitsPerChannel == 32, asbd.mSampleRate >= 8_000 else {
            throw ClockOffsetMeasurementError.recorder("the input needs a 32-bit floating-point stream")
        }
        let channels = Self.inputChannelCount(deviceID)
        guard channelA != channelB, channelA < channels, channelB < channels else {
            throw ClockOffsetMeasurementError.recorder("the input has \(channels) channels")
        }
        let capacity = UInt32((asbd.mSampleRate * ClockOffsetMeasurer.windowSeconds).rounded(.up))
        guard let recorder = N60LoopbackRecorderCreate(capacity, channelA, channelB) else {
            throw ClockOffsetMeasurementError.recorder("allocation failed")
        }
        self.sampleRate = asbd.mSampleRate
        self.deviceID = deviceID
        self.recorder = recorder
        var proc: AudioDeviceIOProcID?
        guard AudioDeviceCreateIOProcID(deviceID, N60LoopbackRecorderIOProc, UnsafeMutableRawPointer(recorder), &proc) == noErr,
              let proc else {
            N60LoopbackRecorderDestroy(recorder)
            throw ClockOffsetMeasurementError.recorder("could not register the input callback")
        }
        guard AudioDeviceStart(deviceID, proc) == noErr else {
            AudioDeviceDestroyIOProcID(deviceID, proc)
            N60LoopbackRecorderDestroy(recorder)
            throw ClockOffsetMeasurementError.recorder("could not start the input")
        }
        procID = proc
    }

    deinit { close() }

    func close() {
        if let procID {
            AudioDeviceStop(deviceID, procID)
            AudioDeviceDestroyIOProcID(deviceID, procID)
            self.procID = nil
            N60LoopbackRecorderDestroy(recorder)
        }
    }

    func capture(seconds: Double, during action: () -> Void) async throws -> (a: [Float], b: [Float]) {
        let missingBefore = N60LoopbackRecorderMissingChannelBlocks(recorder)
        guard procID != nil, N60LoopbackRecorderArm(recorder) else { throw ClockOffsetMeasurementError.recorder("busy") }
        // Wait until the callback is writing, so the probe lands inside the window.
        let deadline = Date().addingTimeInterval(1.0 + seconds * 4)
        while N60LoopbackRecorderWritten(recorder) == 0 {
            guard Date() < deadline else {
                N60LoopbackRecorderDisarm(recorder)
                throw ClockOffsetMeasurementError.recorder("the input delivers no audio")
            }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        action()
        while N60LoopbackRecorderArmed(recorder) != 0 {
            guard Date() < deadline else {
                N60LoopbackRecorderDisarm(recorder)
                throw ClockOffsetMeasurementError.recorder("the input stopped")
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        // A block without both channels was recorded as silence: say so instead of a misleading "no signal on the cable".
        guard N60LoopbackRecorderMissingChannelBlocks(recorder) == missingBefore else {
            throw ClockOffsetMeasurementError.recorder("the input channel layout changed")
        }
        let n = Int(N60LoopbackRecorderWritten(recorder))
        let a = Array(UnsafeBufferPointer(start: recorder.pointee.a, count: n))
        let b = Array(UnsafeBufferPointer(start: recorder.pointee.b, count: n))
        return (a, b)
    }

    private static func inputChannelCount(_ deviceID: AudioDeviceID) -> UInt32 {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration, mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + $1.mNumberChannels }
    }
}
