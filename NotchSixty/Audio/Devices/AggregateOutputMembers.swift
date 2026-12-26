import CoreAudio
import Foundation

/// E30 S5: the devices inside an aggregate or Multi-Output Device. macOS plays to every one of them, so the software-volume
/// crash gate has to see through it. Short Core Audio property reads on the calling thread, never the audio thread.
enum AggregateOutputMembers {
    static let listAddress = AudioObjectPropertyAddress(
        mSelector: kAudioAggregateDevicePropertyFullSubDeviceList, mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)

    /// The aggregate device with this UID; nil for an ordinary device or one that is not there.
    static func aggregateID(ofOutput uid: String) -> AudioDeviceID? {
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
        guard found == noErr, deviceID != AudioDeviceID(kAudioObjectUnknown) else { return nil }
        address = listAddress
        return AudioObjectHasProperty(deviceID, &address) ? deviceID : nil
    }

    /// Empty for an ordinary device, or when the list cannot be read.
    static func uids(ofOutput uid: String) -> [String] {
        guard let deviceID = aggregateID(ofOutput: uid) else { return [] }
        var address = listAddress
        var list: Unmanaged<CFArray>?
        var size = UInt32(MemoryLayout<Unmanaged<CFArray>?>.size)
        let read = withUnsafeMutablePointer(to: &list) { AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, $0) }
        guard read == noErr, let members = list?.takeRetainedValue() as? [String] else { return [] }
        return members
    }

    /// The members that are there now, for a device known by its ID. Empty for an ordinary device.
    static func deviceIDs(ofOutput deviceID: AudioDeviceID) -> [AudioDeviceID] {
        var address = listAddress
        address.mSelector = kAudioAggregateDevicePropertyActiveSubDeviceList
        guard AudioObjectHasProperty(deviceID, &address) else { return [] }
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return Array(ids.prefix(Int(size) / MemoryLayout<AudioDeviceID>.size))
    }
}

/// E30 G18, G22: keeps what a set of outputs consists of, read on its own queue, and reads it again when somebody edits one
/// of the aggregates in Audio MIDI Setup. Control plane only.
/// `@unchecked Sendable`: every mutable field is touched only on `queue`, and by `deinit`, when nobody else holds it.
final class AggregateMembersWatcher: @unchecked Sendable {
    typealias Members = [String: [String]]
    typealias Deliver = @MainActor @Sendable (Members) -> Void

    private let queue = DispatchQueue(label: "com.notchsixty.aggregate-members", qos: .userInitiated)
    private let listeners: AudioPropertyListeners
    private let aggregateID: @Sendable (String) -> AudioDeviceID?
    // Used on `queue` only.
    private var outputs: Set<String> = []
    private var watched: [String: (id: AudioDeviceID, listener: AudioPropertyListener)] = [:]
    private var read: (@Sendable (String) -> [String])?
    private var deliver: Deliver?

    init(
        listeners: AudioPropertyListeners = .coreAudio,
        aggregateID: @escaping @Sendable (String) -> AudioDeviceID? = AggregateOutputMembers.aggregateID(ofOutput:)
    ) {
        self.listeners = listeners
        self.aggregateID = aggregateID
    }

    /// Reads `outputs` off the caller's thread, delivers what each consists of on the main actor, and watches them.
    func follow(_ outputs: Set<String>, read: @escaping @Sendable (String) -> [String], deliver: @escaping Deliver) {
        queue.async { [weak self] in
            guard let self else { return }
            self.outputs = outputs
            self.read = read
            self.deliver = deliver
            self.watch()
            self.readAll()
        }
    }

    /// One listener per aggregate; one that was deleted and made again under the same UID has a new ID.
    private func watch() {
        let ids = Dictionary(uniqueKeysWithValues: outputs.compactMap { uid in aggregateID(uid).map { (uid, $0) } })
        for (uid, entry) in watched where ids[uid] != entry.id {
            listeners.remove(entry.id, AggregateOutputMembers.listAddress, queue, entry.listener)
            watched[uid] = nil
        }
        for (uid, id) in ids where watched[uid] == nil {
            let listener = AudioPropertyListener { [weak self] _, _ in self?.readAll() }  // runs on `queue`
            guard listeners.add(id, AggregateOutputMembers.listAddress, queue, listener) == noErr else { continue }
            watched[uid] = (id, listener)
        }
    }

    private func readAll() {
        guard let read, let deliver else { return }
        let members = Dictionary(uniqueKeysWithValues: outputs.map { ($0, read($0)) })
        Task { @MainActor in deliver(members) }
    }

    deinit {
        for entry in watched.values { listeners.remove(entry.id, AggregateOutputMembers.listAddress, queue, entry.listener) }
    }
}
