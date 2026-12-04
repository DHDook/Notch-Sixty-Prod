import CoreAudio
import Foundation

/// E23 S7b (design note 1, Q16): counts Core Audio's `kAudioDeviceProcessorOverload` notices for one output device. A
/// diagnostic only, shown beside the engine's late-block count: the notice cannot say whether our processing caused the
/// miss and cannot be produced in a test, so it never triggers the step-down. The E22 bench compares the two counts.
///
/// Control plane, main thread only: the listener block is registered on the main queue and `attach`, `stop` and `count` are
/// used from the main actor, so every mutation happens on one thread. No realtime involvement. `attach` moves the listener
/// to another device (or none); `stop` removes it.
final class ProcessorOverloadListener {
    private(set) var deviceID: AudioObjectID?
    private(set) var count: UInt64 = 0
    private var block: AudioObjectPropertyListenerBlock?
    private let queue = DispatchQueue.main

    /// Adds and removes the Core Audio property listener. Production uses the real calls; tests inject counters (G83).
    struct Registration {
        var add: (AudioObjectID, @escaping AudioObjectPropertyListenerBlock, DispatchQueue) -> Bool
        var remove: (AudioObjectID, @escaping AudioObjectPropertyListenerBlock, DispatchQueue) -> Void

        static let coreAudio = Registration(
            add: { device, block, queue in
                var address = ProcessorOverloadListener.address
                return AudioObjectAddPropertyListenerBlock(device, &address, queue, block) == noErr
            },
            remove: { device, block, queue in
                var address = ProcessorOverloadListener.address
                AudioObjectRemovePropertyListenerBlock(device, &address, queue, block)
            })
    }

    private let registration: Registration

    init(registration: Registration = .coreAudio) { self.registration = registration }

    deinit { stop() }

    fileprivate static var address: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioDeviceProcessorOverload,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
    }

    /// Listens on `deviceID` (nil stops). The count is kept across devices: it is a session diagnostic.
    func attach(_ deviceID: AudioObjectID?) {
        guard deviceID != self.deviceID else { return }
        stop()
        guard let deviceID, deviceID != kAudioObjectUnknown else { return }
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.count &+= 1 }
        if registration.add(deviceID, block, queue) {
            self.deviceID = deviceID
            self.block = block
        }
    }

    func stop() {
        guard let deviceID, let block else { return }
        registration.remove(deviceID, block, queue)
        self.deviceID = nil
        self.block = nil
    }

    /// Test seam: what one notice does.
    func noteOverloadForTesting() { count &+= 1 }
}
