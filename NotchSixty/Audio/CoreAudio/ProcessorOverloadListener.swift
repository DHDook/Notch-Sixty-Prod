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

    init() {}

    deinit { stop() }

    private static var address: AudioObjectPropertyAddress {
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
        var address = Self.address
        if AudioObjectAddPropertyListenerBlock(deviceID, &address, queue, block) == noErr {
            self.deviceID = deviceID
            self.block = block
        }
    }

    func stop() {
        guard let deviceID, let block else { return }
        var address = Self.address
        AudioObjectRemovePropertyListenerBlock(deviceID, &address, queue, block)
        self.deviceID = nil
        self.block = nil
    }

    /// Test seam: what one notice does.
    func noteOverloadForTesting() { count &+= 1 }
}
