import CoreAudio
import Foundation

/// E30 S5: the devices inside an aggregate or Multi-Output Device. macOS plays to every one of them, so the software-volume
/// crash gate has to see through it. Two short Core Audio property reads on the calling (main) thread, never the audio thread.
enum AggregateOutputMembers {
    /// Empty for an ordinary device, or when the list cannot be read.
    static func uids(ofOutput uid: String) -> [String] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var name = uid as CFString
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let found = withUnsafeMutablePointer(to: &name) {
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<CFString>.size), $0, &size, &deviceID)
        }
        guard found == noErr, deviceID != AudioDeviceID(kAudioObjectUnknown) else { return [] }

        address.mSelector = kAudioAggregateDevicePropertyFullSubDeviceList
        guard AudioObjectHasProperty(deviceID, &address) else { return [] }
        var list: Unmanaged<CFArray>?
        size = UInt32(MemoryLayout<Unmanaged<CFArray>?>.size)
        let read = withUnsafeMutablePointer(to: &list) { AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, $0) }
        guard read == noErr, let members = list?.takeRetainedValue() as? [String] else { return [] }
        return members
    }
}
