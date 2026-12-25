/// A weak reference to an object only the main thread uses, carried through a `@Sendable` closure that ends on the main
/// queue (E40 S4): a notification block, a completion on another queue, a detached task.
/// `@unchecked Sendable`: the runtime's weak storage is thread-safe, the reference never changes after `init`, and the object
/// is handed out only on the main actor, which the compiler checks.
struct MainThreadWeak<Object: AnyObject>: @unchecked Sendable {
    private weak var object: Object?

    init(_ object: Object) { self.object = object }

    @MainActor var value: Object? { object }
}
