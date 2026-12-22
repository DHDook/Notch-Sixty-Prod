import CoreAudio
import Foundation

/// E40 S3 (G6): one property listener, kept as a single block object from its add to its removal.
///
/// Core Audio removes a listener only when it is given the same block object it was added with. Swift makes a new block each
/// time a closure is passed to `AudioObjectAddPropertyListenerBlock` or `AudioObjectRemovePropertyListenerBlock`, so removing
/// a stored closure matches nothing, returns `noErr`, and the listener keeps firing.
final class AudioPropertyListener {
    typealias Body = (UInt32, UnsafePointer<AudioObjectPropertyAddress>) -> Void
    private let block: @convention(block) (UInt32, UnsafePointer<AudioObjectPropertyAddress>) -> Void

    init(_ body: @escaping Body) { block = body }

    /// The block object itself: the same pointer every time.
    fileprivate var pointer: UnsafeRawPointer { UnsafeRawPointer(Unmanaged.passUnretained(block as AnyObject).toOpaque()) }

    /// Calls the listener as Core Audio would (tests).
    func callAsFunction(_ count: UInt32, _ addresses: UnsafePointer<AudioObjectPropertyAddress>) { block(count, addresses) }
}

/// E40 S3: the two Core Audio calls that add and remove a property listener, so tests can register an owner's real listener
/// and run it on the queue it was registered with. Production uses `coreAudio`.
///
/// Control plane only; nothing here runs on an audio callback.
struct AudioPropertyListeners: Sendable {
    var add: @Sendable (AudioObjectID, AudioObjectPropertyAddress, DispatchQueue, AudioPropertyListener) -> OSStatus
    var remove: @Sendable (AudioObjectID, AudioObjectPropertyAddress, DispatchQueue, AudioPropertyListener) -> Void

    static let coreAudio = AudioPropertyListeners(
        add: { object, address, queue, listener in
            withExtendedLifetime(listener) {
                withUnsafePointer(to: address) { N60PropertyListenerAdd(object, $0, queue, listener.pointer) }
            }
        },
        remove: { object, address, queue, listener in
            withExtendedLifetime(listener) {
                _ = withUnsafePointer(to: address) { N60PropertyListenerRemove(object, $0, queue, listener.pointer) }
            }
        })
}
