import CoreAudio
import Foundation
import os
import Synchronization

/// E23 S7b (design note 1, Q16): counts Core Audio's `kAudioDeviceProcessorOverload` notices for one output device. A
/// diagnostic only, shown beside the engine's late-block count: the notice cannot say whether our processing caused the
/// miss and cannot be produced in a test, so it never triggers the step-down. The E22 bench compares the two counts.
///
/// Realtime: Core Audio dispatches the block synchronously from the IO context (`AudioHardware.h`), so it may run on the IO
/// thread, and the IO thread waits for it. It must stay one relaxed atomic add: no lock, allocation, log or hop. It runs on
/// the listener's own serial queue, which nothing else may use (E40 S4, G7: on the main queue, a busy main thread could hold up
/// audio during an overload). It touches only the `Tally` of its own registration, never this object, so it needs no
/// lifetime check either.
///
/// Everything else here is main thread only: `attach`, `stop` and `count` are used from the main actor, and whoever shows a
/// notice (the overload step-down's poll, the dropout watcher at the end of a take) reads `count` there. `attach` moves the
/// listener to another device (or none); `stop` removes it.
final class ProcessorOverloadListener {
    private(set) var deviceID: AudioObjectID?
    /// Identity of the transport session the listener belongs to (its graph host's never-reused ID, G82). A restarted
    /// session can get the same `AudioObjectID`, so the pair (device, session) decides whether to re-register (E23 S9 part 2,
    /// G94).
    private(set) var session: GraphHostInstanceID?
    /// Notices since this object was made, over every device it listened on.
    var count: UInt64 { banked &+ (tally?.notices.load(ordering: .relaxed) ?? 0) }

    /// The notices of one registration. Core Audio does not wait for a running block when a listener is removed, so a late
    /// block adds to the tally of a registration that is already banked, where nobody reads it.
    private final class Tally: Sendable {
        let notices = Atomic<UInt64>(0)
    }

    private var tally: Tally?
    /// The notices of the registrations that ended.
    private var banked: UInt64 = 0
    /// The (device, session) pair whose registration Core Audio refused. It is not retried every poll; a new device or
    /// session clears it (G94).
    private var refused: (device: AudioObjectID, session: GraphHostInstanceID?)?
    private static let log = Logger(subsystem: "com.notchsixty.app", category: "overload")
    private var block: AudioPropertyListener?
    private let queue = DispatchQueue(label: "com.notchsixty.processor-overload", qos: .userInitiated)

    /// Adds and removes the Core Audio property listener. Production uses the real calls; tests inject counters (G83).
    struct Registration {
        var add: (AudioObjectID, AudioPropertyListener, DispatchQueue) -> Bool
        var remove: (AudioObjectID, AudioPropertyListener, DispatchQueue) -> Void

        static var coreAudio: Registration {
            Registration(
                add: { device, block, queue in
                    AudioPropertyListeners.coreAudio.add(device, ProcessorOverloadListener.address, queue, block) == noErr
                },
                remove: { device, block, queue in
                    AudioPropertyListeners.coreAudio.remove(device, ProcessorOverloadListener.address, queue, block)
                })
        }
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

    /// Listens on `deviceID` for the transport session `session` (nil device stops, as on session teardown). The same device
    /// in a new session re-registers. A refused registration logs one line and is not retried until the device or session
    /// changes. The count is kept across devices: it is a session diagnostic.
    func attach(_ deviceID: AudioObjectID?, session: GraphHostInstanceID? = nil) {
        if deviceID == self.deviceID, session == self.session, block != nil { return }
        guard let deviceID, deviceID != kAudioObjectUnknown else {
            stop()
            refused = nil
            return
        }
        if let refused, refused.device == deviceID, refused.session == session { return }
        stop()
        let tally = Tally()
        let block = AudioPropertyListener { _, _ in tally.notices.add(1, ordering: .relaxed) }
        if registration.add(deviceID, block, queue) {
            self.deviceID = deviceID
            self.session = session
            self.block = block
            self.tally = tally
            refused = nil
        } else {
            refused = (deviceID, session)
            Self.log.error("Processor overload listener refused for device \(deviceID, privacy: .public)")
        }
    }

    func stop() {
        guard let deviceID, let block else { return }
        registration.remove(deviceID, block, queue)
        banked = count
        tally = nil
        self.deviceID = nil
        self.session = nil
        self.block = nil
    }

    /// Test seam: what one notice does.
    func noteOverloadForTesting() {
        if let tally { tally.notices.add(1, ordering: .relaxed) } else { banked &+= 1 }
    }
}
