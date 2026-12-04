import CoreAudio
import Foundation

// E15 S2: the engine's view of hardware events, as a protocol so tests inject a fake monitor instead of Core Audio.
// The production monitor is `AudioHardwareEventMonitor` (device list, sample rate, exclusive access, sleep, wake).

protocol AudioHardwareEvents: AnyObject {
    var onDeviceListChanged: (() -> Void)? { get set }
    var onSelectedOutputSampleRateChanged: (() -> Void)? { get set }
    var onWillSleep: (() -> Void)? { get set }
    var onDidWake: (() -> Void)? { get set }
    func start() throws
    func monitorSampleRate(of deviceID: AudioDeviceID?) throws
    /// Removes the selected-output listeners: the sample rate and the exclusive-access watch.
    func removeSelectedOutputSampleRateMonitor()
    /// E23 S8: watches the device's exclusive (hog) owner; `onChange` runs on the main queue. Replaces any earlier watch;
    /// `removeSelectedOutputSampleRateMonitor` removes it.
    func monitorExclusiveAccess(of deviceID: AudioDeviceID, onChange: @escaping () -> Void) throws
    /// E23 S8: the pid holding the device in exclusive mode; -1 when free, nil when it cannot be read.
    func exclusiveAccessOwner(of deviceID: AudioDeviceID) -> pid_t?
    func stop()
}

extension AudioHardwareEvents {
    // Fakes that do not model exclusive access see a device that is always free.
    func monitorExclusiveAccess(of deviceID: AudioDeviceID, onChange: @escaping () -> Void) throws {}
    func exclusiveAccessOwner(of deviceID: AudioDeviceID) -> pid_t? { nil }
}

extension AudioHardwareEventMonitor: AudioHardwareEvents {}
