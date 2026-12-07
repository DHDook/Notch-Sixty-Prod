import Foundation

/// E23 S9 (G82): a graph host's identity for the overload step-down and its Core Audio listener. Every `UnifiedGraphHost`
/// takes the next value of one process-wide counter at init, so an identity is never reused, unlike `ObjectIdentifier`,
/// whose address a later host can take once the first is freed (a stopped session followed by a new one at the same
/// address would then look like the same host and keep the old counter baseline).
///
/// Control plane only. The counter is behind a lock and touched once per host init; the realtime path never reads it.
struct GraphHostInstanceID: Hashable, Sendable, CustomStringConvertible {
    let raw: UInt64

    private static let lock = NSLock()
    nonisolated(unsafe) private static var last: UInt64 = 0

    /// The next identity (1, 2, 3, ...). Any thread.
    static func next() -> GraphHostInstanceID {
        lock.lock(); defer { lock.unlock() }
        last &+= 1
        return GraphHostInstanceID(raw: last)
    }

    var description: String { "host#\(raw)" }
}
