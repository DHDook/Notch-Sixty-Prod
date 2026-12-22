import Darwin
import Foundation

/// Runs a closure on a fresh thread with a small fixed stack (512 KB is what a GCD worker or a Swift cooperative-pool
/// thread gets) and measures how much of that stack the closure used.
///
/// Measurement: before `body` runs, the thread paints its own unused stack (from just above the lowest page up to
/// 16 KB below its current stack pointer) with a byte pattern; afterwards the lowest overwritten byte gives the peak
/// depth. A closure that needs more than the stack hits the guard page and crashes the test process, which is the
/// failure this harness exists to catch (EXC_BAD_ACCESS, "Thread stack size exceeded").
enum SmallStackThread {
    struct Measurement {
        /// The stack the thread was given.
        let stackBytes: Int
        /// Bytes between the top of the stack and the deepest byte written while `body` ran (an upper bound on the peak:
        /// it includes the harness's own few frames).
        let peakBytes: Int
    }

    private static let pattern: UInt8 = 0xA5
    /// Left unpainted below the stack pointer when painting starts (the painter's own frames, and any red zone).
    private static let liveMargin = 16 * 1_024
    /// The lowest page is never painted (some systems put the guard page inside the reported size).
    private static let floorSkip = 4 * 1_024

    /// Runs `body` on a thread with `stackBytes` of stack (rounded up to a page) and waits for it.
    static func run(stackBytes: Int, _ body: @escaping () -> Void) -> Measurement {
        let page = Int(getpagesize())
        let size = (stackBytes + page - 1) / page * page
        let done = DispatchSemaphore(value: 0)
        let result = Box()
        // Unchecked: the caller waits on `done`, so only the new thread touches what `body` captured while it runs.
        nonisolated(unsafe) let body = body
        let thread = Thread {
            result.peak = paintRunAndMeasure(body)
            done.signal()
        }
        thread.stackSize = size
        thread.start()
        done.wait()
        return Measurement(stackBytes: size, peakBytes: result.peak)
    }

    private final class Box: @unchecked Sendable { var peak = 0 }

    @inline(never)
    private static func paintRunAndMeasure(_ body: () -> Void) -> Int {
        let me = pthread_self()
        let top = UInt(bitPattern: pthread_get_stackaddr_np(me))
        let size = UInt(pthread_get_stacksize_np(me))
        let floor = top - size + UInt(floorSkip)
        var marker: UInt8 = 0
        let stackPointer = withUnsafeMutablePointer(to: &marker) { UInt(bitPattern: $0) }
        let ceiling = stackPointer - UInt(liveMargin)
        guard ceiling > floor, let base = UnsafeMutableRawPointer(bitPattern: floor) else { return Int(size) }
        memset(base, Int32(pattern), Int(ceiling - floor))
        body()
        var address = floor
        while address < ceiling, base.load(fromByteOffset: Int(address - floor), as: UInt8.self) == pattern {
            address += 1
        }
        return Int(top - address)
    }
}
