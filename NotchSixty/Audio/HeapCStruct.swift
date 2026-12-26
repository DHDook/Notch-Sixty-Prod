import Foundation

/// E23 G114: one large imported C struct kept on the heap, so Swift never holds it as a value on a thread's stack.
///
/// Swift imports a C struct as a value type, and in Debug every copy, temporary and `Optional` of it sits in the frame
/// of the function that touches it. The stereo graph snapshot (`N60DSPGraphSnapshot`, about 137 KB), the calibration
/// matrix (about 334 KB) and the N-channel render graph (about 73 KB) then gave control-thread frames of 0.4-0.9 MB,
/// safe only on the 8 MB main thread and fatal on a 512 KB GCD worker or Swift cooperative-pool thread ("Thread stack
/// size exceeded"). Keep the struct here instead and reach it through `value`, whose addressors hand out the heap
/// address: `&box.value` passes it straight to an `inout` Swift parameter or a C pointer parameter without a copy,
/// and `box.value.field` reads or writes one field in place.
///
/// Only for trivial C structs (no references, no Swift-managed fields): the storage is zero-filled raw memory and a
/// copy is a `memcpy`. Allocation: one heap block per box, made and freed on the control thread; never touched by an
/// audio callback. Not synchronised: one owner at a time, like the value it replaces.
/// Prefer `&box.value` to `box.pointer` in a call: if a call that takes `box.pointer` is the box's last use, Swift may
/// release the box before the callee runs; wrap such a call in `withExtendedLifetime(box)`.
/// `@unchecked Sendable`: one owner at a time, as above; the pointer never changes.
final class HeapCStruct<Value>: @unchecked Sendable {
    let pointer: UnsafeMutablePointer<Value>

    /// Zero-filled storage (what `= {0}` gives in C).
    init() {
        precondition(_isPOD(Value.self), "HeapCStruct holds trivial C structs only")
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: MemoryLayout<Value>.size, alignment: MemoryLayout<Value>.alignment)
        raw.initializeMemory(as: UInt8.self, repeating: 0, count: MemoryLayout<Value>.size)
        pointer = raw.bindMemory(to: Value.self, capacity: 1)
    }

    /// A separate copy of `other`'s bytes.
    convenience init(copying other: HeapCStruct<Value>) {
        self.init()
        UnsafeMutableRawPointer(pointer).copyMemory(from: other.pointer, byteCount: MemoryLayout<Value>.size)
    }

    /// Storage holding `value` (tests and small callers that already hold the value on their stack).
    convenience init(_ value: Value) {
        self.init()
        pointer.pointee = value
    }

    deinit { pointer.deallocate() }

    /// The stored struct, in place.
    var value: Value {
        unsafeAddress { UnsafePointer(pointer) }
        unsafeMutableAddress { pointer }
    }
}

/// The stereo graph snapshot every stereo publish builds (E23 G114).
typealias DSPGraphSnapshotStorage = HeapCStruct<N60DSPGraphSnapshot>

extension HeapCStruct where Value == N60DSPGraphSnapshot {
    /// The unity (pass-through) snapshot at `sampleRate`, built in place.
    convenience init(unityAt sampleRate: Double) {
        self.init()
        N60DSPGraphSnapshotInitUnity(pointer, sampleRate)
    }
}
