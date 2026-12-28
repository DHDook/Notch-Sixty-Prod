import AppKit
import XCTest
@testable import NotchSixty

/// E40 S2: main-actor objects whose clean-up moved to `isolated deinit`, and the edit histories, released from another
/// thread. The power assertion and shortcut recorder tests check the clean-up itself; the others check that a release on
/// any thread is safe.
@MainActor
final class OffMainReleaseTests: XCTestCase {
    private final class Backend: PowerAssertionBackend, Sendable {
        /// For each release, whether it ran on the main thread.
        let releases = Guarded<[Bool]>([])
        func create(reason: String) -> UInt32? { 7 }
        func release(_ id: UInt32) { releases.update { $0.append(Thread.isMainThread) } }
    }

    private final class Registrar: GlobalHotkeyRegistering {
        var onPress: ((UInt32) -> Void)?
        func register(id: UInt32, binding: HotkeyBinding) -> HotkeyRegistrationResult { .registered }
        func unregisterAll() {}
    }

    private struct WeakReference { weak var object: AnyObject? }
    /// Carries the last reference to the background thread, which only drops it. A view is not `Sendable`.
    private struct LastReference: @unchecked Sendable { var object: AnyObject? }

    /// Makes an object here, drops its last reference on a background thread, and waits for it to go away.
    private func releaseOffMain<Object: AnyObject>(
        _ make: () -> Object, file: StaticString = #filePath, line: UInt = #line
    ) async {
        var reference = WeakReference()
        let holder = Guarded(LastReference())
        autoreleasepool {
            let object = make()
            reference.object = object
            holder.update { $0.object = object }
        }
        XCTAssertNotNil(reference.object, "the holder keeps it alive", file: file, line: line)
        let dropped = expectation(description: "dropped")
        DispatchQueue.global().async {
            XCTAssertFalse(Thread.isMainThread, file: file, line: line)
            autoreleasepool { holder.update { $0.object = nil } }
            dropped.fulfill()
        }
        await fulfillment(of: [dropped], timeout: 10)
        // The clean-up hops to the main actor: a later main-actor turn has run it.
        await Task.yield()
        let deadline = Date().addingTimeInterval(5)
        while reference.object != nil, Date() < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNil(reference.object, "released", file: file, line: line)
    }

    private func sendKey() throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0, windowNumber: 0, context: nil,
            characters: "k", charactersIgnoringModifiers: "k", isARepeat: false, keyCode: 40))
        NSApplication.shared.sendEvent(event)
    }

    func testThePowerAssertionIsReleasedOnceOnTheMainThread() async {
        let backend = Backend()
        await releaseOffMain {
            let assertion = OvernightPowerAssertion(backend: backend)
            XCTAssertTrue(assertion.update(wanted: true))
            return assertion
        }
        let deadline = Date().addingTimeInterval(5)
        while backend.releases.value.isEmpty, Date() < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(backend.releases.value, [true])
    }

    func testTheShortcutRecorderDropsItsKeyMonitor() async throws {
        let suite = testSuiteName("e40-off-main-\(UUID().uuidString)")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let hotkeys = HotkeyController(
            registrar: Registrar(), defaults: defaults, service: { nil }, volumeStep: { .fraction(denominator: 16) }, isEnabled: { true })
        await releaseOffMain {
            let recorder = HotkeyRecorder()
            recorder.start(.mute, controller: hotkeys)
            XCTAssertEqual(recorder.recording, .mute)
            return recorder
        }
        try sendKey()
        XCTAssertTrue(hotkeys.bindings.isEmpty, "a key pressed later is not recorded")

        // The same key does reach a recorder that is still alive.
        let recorder = HotkeyRecorder()
        recorder.start(.mute, controller: hotkeys)
        try sendKey()
        XCTAssertNotNil(hotkeys.bindings[.mute])
        recorder.stop()
    }

    /// No window here, so no monitor is installed: this checks only that the view can go away on any thread.
    func testTheEqualizerGraphCatcherCanBeReleasedAnywhere() async {
        await releaseOffMain { EQGraphEventCatcher.CatcherView() }
    }

    /// The observer holds the controller weakly, so this checks a safe release, not that the observer is gone.
    func testTheEqualizerAuditionCanBeReleasedAnywhere() async {
        let engine = AudioIOEngine()
        await releaseOffMain { EQAuditionController(engine: engine) }
        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: NSWindow())
        XCTAssertNil(engine.eqAudition)
    }

    func testAnEditHistoryWithOpenStepsCanBeReleasedAnywhere() async {
        let undoManager = UndoManager()
        await releaseOffMain {
            var live = 0
            let history = EditHistory<Int>()
            history.configure(undoManager: undoManager, live: { live }, apply: { live = $0 })
            live = 1
            history.observeEdit { _, _ in (name: "Edit", key: nil) }
            XCTAssertEqual(history.undoCount, 1)
            return history
        }
    }
}
