import Synchronization

/// A value a test shares with a callback that runs on another thread. The mutex makes it `Sendable` as far as the compiler
/// can check, so tests need no unchecked annotation for a counter or a flag.
final class Guarded<Value: Sendable>: Sendable {
    private let storage: Mutex<Value>
    init(_ value: Value) { storage = Mutex(value) }
    var value: Value { storage.withLock { $0 } }
    func update(_ change: (inout Value) -> Void) { storage.withLock { change(&$0) } }
}
