import CoreAudio
import Foundation

// E36 S5: control-plane access to the macOS default output, so switching to the virtual driver can take it over and give
// it back. Main thread only; never called from an audio callback. Allocation: Core Audio property calls only. Reset: none.

protocol SystemOutputControlling: AnyObject {
    func defaultOutputUID() -> String?
    /// Makes the device with this UID the macOS default output. False when the device is absent or macOS refuses.
    func setDefaultOutput(uid: String) -> Bool
    /// Whether macOS lists a device with this UID now.
    func isDevicePresent(uid: String) -> Bool
}

/// The previous default output UID, persisted so the next launch can restore it after a crash.
protocol PreviousOutputStoring: AnyObject {
    var previousOutputUID: String? { get set }
}

final class UserDefaultsPreviousOutputStore: PreviousOutputStoring {
    static let key = "e36.previousOutputUID"
    private let defaults: UserDefaults
    init(defaults: UserDefaults = ProductProcessEnvironment.preferences) { self.defaults = defaults }
    var previousOutputUID: String? {
        get { defaults.string(forKey: Self.key) }
        set { defaults.set(newValue, forKey: Self.key) }
    }
}

/// E36 G58 (owner, 28 Dec 2026): whether the user listens through the virtual audio driver, remembered across launches.
protocol DriverChoiceStoring: AnyObject {
    var listensThroughDriver: Bool { get set }
    /// E36 S10: the output the last normal Quit gave the Mac back to, while the driver choice was remembered.
    var handedBackOutputUID: String? { get set }
}

/// For this run only (tests and previews).
final class SessionDriverChoiceStore: DriverChoiceStoring {
    var listensThroughDriver = false
    var handedBackOutputUID: String?
}

final class UserDefaultsDriverChoiceStore: DriverChoiceStoring {
    static let key = "e36.listensThroughDriver"
    static let handedBackKey = "e36.handedBackOutputUID"
    private let defaults: UserDefaults
    init(defaults: UserDefaults = ProductProcessEnvironment.preferences) { self.defaults = defaults }
    var listensThroughDriver: Bool {
        get { defaults.bool(forKey: Self.key) }
        set { defaults.set(newValue, forKey: Self.key) }
    }
    var handedBackOutputUID: String? {
        get { defaults.string(forKey: Self.handedBackKey) }
        set { defaults.set(newValue, forKey: Self.handedBackKey) }
    }
}

final class CoreAudioSystemOutputController: SystemOutputControlling {
    private static let defaultOutputAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)

    func defaultOutputUID() -> String? {
        CoreAudioDefaultOutputDeviceReader().defaultOutputDeviceUID()
    }

    func isDevicePresent(uid: String) -> Bool { deviceID(forUID: uid) != nil }

    func setDefaultOutput(uid: String) -> Bool {
        // The virtual device is published by the lease written just before this call, and Core Audio announces it
        // asynchronously, so it may not be listed yet. Other devices are looked up once.
        let isVirtual = uid == N60_VD_DEVICE_UID
        let resolved = Self.resolveDevice(
            attempts: isVirtual ? Self.attempts(afterMiss: publicationMissed) : 1,
            lookup: { deviceID(forUID: uid) },
            pause: { Thread.sleep(forTimeInterval: Self.publicationPollSeconds) })
        if isVirtual { publicationMissed = resolved == nil }
        guard var deviceID = resolved else { return false }
        var address = Self.defaultOutputAddress
        return AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
            UInt32(MemoryLayout<AudioDeviceID>.size), &deviceID) == noErr
    }

    /// The wait runs on the main actor: at most one second. The status poll retries a failed takeover every two seconds,
    /// so after a miss the wait is a fifth of that until the device has been seen again.
    static let publicationAttempts = 50
    static let publicationRetryAttempts = 10
    static let publicationPollSeconds = 0.02
    private var publicationMissed = false

    static func attempts(afterMiss: Bool) -> Int { afterMiss ? publicationRetryAttempts : publicationAttempts }

    /// Looks up until a device appears or the attempts run out; pauses only between attempts.
    static func resolveDevice(attempts: Int, lookup: () -> AudioDeviceID?, pause: () -> Void) -> AudioDeviceID? {
        for attempt in 0..<max(attempts, 1) {
            if attempt > 0 { pause() }
            if let found = lookup() { return found }
        }
        return nil
    }

    private func deviceID(forUID uid: String) -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var qualifier = uid as CFString
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = withUnsafeMutablePointer(to: &qualifier) { pointer in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject), &address,
                UInt32(MemoryLayout<CFString>.size), pointer, &size, &deviceID)
        }
        return status == noErr && deviceID != AudioDeviceID(kAudioObjectUnknown) ? deviceID : nil
    }
}
