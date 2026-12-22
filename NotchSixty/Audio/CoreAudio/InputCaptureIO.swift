import CoreAudio
import Foundation

/// E40 S3: the Core Audio calls a microphone capture makes, so tests can run a capture's real timer handler on its real
/// queue with no hardware. The captures (`LoopbackCaptureSession`, `ProbeMicrophoneRecorder`, `MeasurementInputMonitor`)
/// always register `N60MeasurementMonitorIOProc`, whose context pushes one channel into the capture's ring.
///
/// Control plane only: every call is made off the audio thread, and the audio callback itself is unchanged.
protocol InputCaptureIO: Sendable {
    func inputFormat(of device: AudioDeviceID) -> (status: OSStatus, format: AudioStreamBasicDescription)
    /// Registers `N60MeasurementMonitorIOProc` with `context` (an `N60MeasurementMonitorContext`).
    func createIOProc(on device: AudioDeviceID, context: OpaquePointer) -> (status: OSStatus, id: AudioDeviceIOProcID?)
    func start(_ device: AudioDeviceID, _ ioProc: AudioDeviceIOProcID) -> OSStatus
    /// Stops the callback, then unregisters it. No callback runs after this returns, so the context can be freed.
    func stopAndDestroy(_ device: AudioDeviceID, _ ioProc: AudioDeviceIOProcID)
}

struct CoreAudioInputCaptureIO: InputCaptureIO {
    func inputFormat(of device: AudioDeviceID) -> (status: OSStatus, format: AudioStreamBasicDescription) {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat, mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain)
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &format)
        return (status, format)
    }

    func createIOProc(on device: AudioDeviceID, context: OpaquePointer) -> (status: OSStatus, id: AudioDeviceIOProcID?) {
        var id: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcID(device, N60MeasurementMonitorIOProc, UnsafeMutableRawPointer(context), &id)
        return (status, id)
    }

    func start(_ device: AudioDeviceID, _ ioProc: AudioDeviceIOProcID) -> OSStatus { AudioDeviceStart(device, ioProc) }

    func stopAndDestroy(_ device: AudioDeviceID, _ ioProc: AudioDeviceIOProcID) {
        AudioDeviceStop(device, ioProc)
        AudioDeviceDestroyIOProcID(device, ioProc)
    }
}
