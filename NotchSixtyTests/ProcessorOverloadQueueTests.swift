import CoreAudio
import XCTest
@testable import NotchSixty

/// E40 S4 (G7): overload notices are counted on the listener's own queue, whatever the main thread is doing, and a removed
/// listener's late block never reaches a count. A real device's notices are a bench check (E22).
@MainActor
final class ProcessorOverloadQueueTests: XCTestCase {
    /// Stands in for Core Audio: it calls a registered block on the queue it was registered with, and like Core Audio its
    /// removal does not wait for a block that is running.
    private final class HAL {
        private(set) var blocks: [AudioObjectID: (block: AudioPropertyListener, queue: DispatchQueue)] = [:]
        var registration: ProcessorOverloadListener.Registration {
            .init(add: { [unowned self] device, block, queue in blocks[device] = (block, queue); return true },
                  remove: { [unowned self] device, block, queue in
                      XCTAssertTrue(blocks[device]?.block === block, "the same block is removed")
                      XCTAssertTrue(blocks[device]?.queue === queue, "from the same queue")
                      blocks[device] = nil
                  })
        }
    }

    nonisolated private static func call(_ block: AudioPropertyListener) {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDeviceProcessorOverload, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        withUnsafePointer(to: &address) { block(1, $0) }
    }

    func testNoticesAreCountedWhileTheMainThreadIsBlocked() throws {
        let hal = HAL()
        let listener = ProcessorOverloadListener(registration: hal.registration)
        listener.attach(7)
        let (block, queue) = try XCTUnwrap(hal.blocks[7])
        XCTAssertFalse(queue === DispatchQueue.main)
        nonisolated(unsafe) let handed = block
        let counted = DispatchSemaphore(value: 0)
        for _ in 0..<20 {
            queue.async {
                XCTAssertFalse(Thread.isMainThread)
                Self.call(handed)
                counted.signal()
            }
        }
        // Nothing hops through the main queue: this wait holds the main thread the whole time.
        for _ in 0..<20 { XCTAssertEqual(counted.wait(timeout: .now() + 5), .success) }
        XCTAssertEqual(listener.count, 20)
    }

    /// The take that is ending reads the count at once, so a notice counted before the read must be in it.
    func testAMeasurementWatcherSeesNoticesThatArrivedWhileItsTakeHeldTheMainThread() throws {
        let hal = HAL()
        let listener = ProcessorOverloadListener(registration: hal.registration)
        listener.attach(7)
        let before = listener.count
        let (block, queue) = try XCTUnwrap(hal.blocks[7])
        nonisolated(unsafe) let handed = block
        queue.sync { Self.call(handed) }
        XCTAssertEqual(listener.count - before, 1)
    }

    func testALateBlockOfARemovedListenerIsNotCounted() throws {
        let hal = HAL()
        let listener = ProcessorOverloadListener(registration: hal.registration)
        listener.attach(7)
        let first = try XCTUnwrap(hal.blocks[7]).block
        Self.call(first)
        listener.attach(8)
        Self.call(first)
        XCTAssertEqual(listener.count, 1, "the old device's late notice is not the new device's")
        Self.call(try XCTUnwrap(hal.blocks[8]).block)
        XCTAssertEqual(listener.count, 2)
        listener.stop()
        Self.call(first)
        XCTAssertEqual(listener.count, 2, "the count is kept after stop, and nothing adds to it")
        listener.attach(7)
        XCTAssertEqual(listener.count, 2)
    }

    func testABlockMayRunAfterTheListenerIsGone() throws {
        let hal = HAL()
        var listener: ProcessorOverloadListener? = ProcessorOverloadListener(registration: hal.registration)
        weak let gone = listener
        listener?.attach(7)
        let block = try XCTUnwrap(hal.blocks[7]).block
        listener = nil
        XCTAssertNil(gone, "the block does not keep the listener")
        XCTAssertTrue(hal.blocks.isEmpty, "the listener is removed with its owner")
        Self.call(block)
    }

    /// Run under Thread Sanitizer: notices on the queue, reads and device moves on main, and the last release while blocks run.
    func testNoticesReadsAndMovesAtTheSameTime() throws {
        let hal = HAL()
        for _ in 0..<50 {
            var listener: ProcessorOverloadListener? = ProcessorOverloadListener(registration: hal.registration)
            let group = DispatchGroup()
            var last: UInt64 = 0
            for device in AudioObjectID(1)...4 {
                listener?.attach(device)
                let (block, queue) = try XCTUnwrap(hal.blocks[device])
                nonisolated(unsafe) let handed = block
                for _ in 0..<25 { queue.async(group: group) { Self.call(handed) } }
                let now = try XCTUnwrap(listener).count
                XCTAssertGreaterThanOrEqual(now, last, "the count never falls")
                last = now
            }
            listener = nil
            group.wait()
            XCTAssertLessThanOrEqual(last, 100)
        }
    }
}
