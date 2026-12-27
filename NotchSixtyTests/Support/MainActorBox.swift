/// A value a test changes after handing a main-actor closure that reads it: Swift 6 does not allow a captured local
/// `var` to change once such a closure holds it (E40 S5).
@MainActor
final class MainActorBox<Value> {
    var value: Value
    init(_ value: Value) { self.value = value }
}
