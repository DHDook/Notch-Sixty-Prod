import CoreAudio
import Foundation

/// E30 S6: the one place the app writes a device's nominal sample rate. The Dashboard's rate picker, the Speakers page's switch buttons, the output groups (both through
/// `CoreAudioOutputSampleRateController`) and automatic rate following (`DriverRateFollowingSystem`) all call it.
///
/// Control plane only, never from an audio callback. One call is one HAL write: no retry, no other rate tried, no resampling
/// (AGENTS.md section 3). The HAL applies the change later; whoever needs the outcome reads the rate back. Any rate the
/// device offers up to `RateCapacity.supportedMaximumSampleRate`; a higher one is refused here, for every caller. No state,
/// so nothing to reset.
enum NominalSampleRateWriter {
    static var address: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
    }

    /// The device's rate now, nil when it cannot be read (the device has gone).
    static func read(_ deviceID: AudioDeviceID) -> Double? {
        var address = Self.address
        var rate = Float64(0)
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &rate) == noErr else { return nil }
        return rate
    }

    /// Asks the device for `rate`, once. `noErr` means the request was accepted, not that the device has changed yet.
    static func write(_ rate: Double, to deviceID: AudioDeviceID) -> OSStatus {
        guard rate <= RateCapacity.supportedMaximumSampleRate else { return kAudioHardwareUnsupportedOperationError }
        var address = Self.address
        var value = Float64(rate)
        return AudioObjectSetPropertyData(deviceID, &address, 0, nil, UInt32(MemoryLayout<Float64>.size), &value)
    }
}
