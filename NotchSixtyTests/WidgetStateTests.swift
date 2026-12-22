import XCTest
@testable import NotchSixty

/// E16 S3: the widget state file, what the widget shows, the reload coalescer, the publisher and the command list.
@MainActor
final class WidgetStateTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("widget-state-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func snapshot(processing: Bool = true, volume: Double = 0.5) -> ControlStateSnapshot {
        ControlStateSnapshot(
            processing: processing, bypassed: false, roomCorrection: true, volumeLevel: volume, muted: false,
            controlMode: "softwareDSP", outputName: "Desk DAC", outputUID: "desk", system: nil, preset: nil,
            quietZoneStatus: "Off", roomTreatmentStatus: "Off")
    }

    private func file(enabled: Bool = true, running: Bool = true, snapshot: ControlStateSnapshot? = nil) -> WidgetStateFile {
        WidgetStateFile(
            automationEnabled: enabled, appRunning: running, writtenAt: Date(timeIntervalSince1970: 1_000),
            snapshot: snapshot, presets: [.init(id: UUID(), name: "Film")])
    }

    // MARK: File

    func testStateFileRoundTripsAndEachWriteReplacesTheLast() {
        let store = WidgetStateStore(directory: directory)
        XCTAssertEqual(store.read(), .missing)
        let first = file(snapshot: snapshot(volume: 0.2))
        XCTAssertTrue(store.write(first))
        XCTAssertEqual(store.read(), .file(first))
        let second = file(snapshot: snapshot(volume: 0.9))
        XCTAssertTrue(store.write(second))
        XCTAssertEqual(store.read(), .file(second))
        // Atomic replace leaves exactly one file behind, no temporary copy.
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        XCTAssertEqual(names, [WidgetShared.stateFileName])
    }

    func testWithoutAGroupContainerNothingIsWrittenAndNothingIsRead() {
        let store = WidgetStateStore(directory: nil)
        XCTAssertFalse(store.write(file()))
        XCTAssertEqual(store.read(), .missing)
    }

    func testAGarbledFileIsUnreadable() throws {
        try Data("not json".utf8).write(to: directory.appendingPathComponent(WidgetShared.stateFileName))
        XCTAssertEqual(WidgetStateStore(directory: directory).read(), .unreadable)
    }

    func testAVersionMismatchShowsOpenNotchSixty() throws {
        let future = #"{"version": 99, "somethingNew": true}"#
        try Data(future.utf8).write(to: directory.appendingPathComponent(WidgetShared.stateFileName))
        let result = WidgetStateStore(directory: directory).read()
        XCTAssertEqual(result, .versionMismatch(99))
        XCTAssertEqual(WidgetDisplay(result), .message("Open Notch Sixty"))
    }

    // MARK: Display

    func testDisplayStatesUsePlainText() {
        XCTAssertEqual(WidgetDisplay(.missing), .message("Open Notch Sixty"))
        XCTAssertEqual(WidgetDisplay(.unreadable), .message("Open Notch Sixty"))
        XCTAssertEqual(WidgetDisplay(.file(file(enabled: false, snapshot: snapshot()))), .message("Turn on in Notch Sixty"))
        XCTAssertEqual(WidgetDisplay(.file(file(running: false, snapshot: snapshot()))), .message("Open Notch Sixty"))
        XCTAssertEqual(WidgetDisplay(.file(file(snapshot: nil))), .message("Open Notch Sixty"))
        let state = snapshot()
        XCTAssertEqual(WidgetDisplay(.file(file(snapshot: state))), .state(state))
    }

    func testTheAppGroupIsPickedFromTheEntitlementList() {
        XCTAssertEqual(
            WidgetShared.appGroupID(from: ["ABCDE12345.group.n60vd", "ABCDE12345.group.notchsixty.shared"]),
            "ABCDE12345.group.notchsixty.shared")
        XCTAssertNil(WidgetShared.appGroupID(from: ["ABCDE12345.group.n60vd"]))
        XCTAssertNil(WidgetShared.appGroupID(from: nil))
    }

    // MARK: Commands

    func testTheWidgetCommandListHasNoQuietZoneMimoArmOrOutputEntry() {
        func kind(_ command: WidgetCommand) -> String {
            switch command {  // exhaustive: a new case will not compile until it is named here
            case .setProcessing: return "setProcessing"
            case .setMuted: return "setMuted"
            case .setRoomCorrection: return "setRoomCorrection"
            case .selectPreset: return "selectPreset"
            }
        }
        let samples: [WidgetCommand] = [.setProcessing(true), .setMuted(true), .setRoomCorrection(true), .selectPreset(UUID())]
        XCTAssertEqual(samples.map(kind), WidgetCommand.allKindNames)
        for name in WidgetCommand.allKindNames {
            for banned in ["quiet", "mimo", "arm", "output", "treatment"] {
                XCTAssertFalse(name.lowercased().contains(banned), name)
            }
        }
        let mapped = samples.map(\.controlCommand)
        let id = UUID()
        XCTAssertEqual(WidgetCommand.selectPreset(id).controlCommand, .selectPreset(id))
        XCTAssertEqual(mapped[0], .setProcessing(true))
        XCTAssertEqual(WidgetShared.allControlKinds.count, 4)
    }

    func testWidgetIntentsRefuseWhenTheAppHasNoHandler() async {
        WidgetCommandBridge.handler = nil
        let intent = WidgetSetMuteIntent(value: true)
        do {
            _ = try await intent.perform()
            XCTFail("should refuse")
        } catch {
            XCTAssertNotNil(error)
        }
    }

    // MARK: Reload coalescing

    func testReloadsAreCoalescedToOnePerSecondWithATrailingReload() {
        var coalescer = WidgetReloadCoalescer(minimumInterval: 1)
        let t0 = Date(timeIntervalSince1970: 1_000)
        XCTAssertTrue(coalescer.fileWritten(at: t0))
        XCTAssertFalse(coalescer.fileWritten(at: t0.addingTimeInterval(0.2)))
        XCTAssertFalse(coalescer.fileWritten(at: t0.addingTimeInterval(0.4)))
        XCTAssertFalse(coalescer.flush(at: t0.addingTimeInterval(0.6)))
        XCTAssertTrue(coalescer.flush(at: t0.addingTimeInterval(1.1)))
        XCTAssertFalse(coalescer.flush(at: t0.addingTimeInterval(1.2)), "nothing left pending")
    }

    // MARK: Publisher

    private final class CountingReloader: WidgetReloading {
        var count = 0
        func reload() { count += 1 }
    }

    /// E40 S3: a quit notice posted from a background thread still marks the file as not running.
    func testAQuitNoticeFromABackgroundThreadMarksTheFile() async throws {
        let name = Notification.Name("WidgetStateTests.quit-\(UUID().uuidString)")
        let service = ControlService(host: ControlServiceTests.FakeHost(), isEnabled: { true })
        let store = WidgetStateStore(directory: directory)
        let publisher = WidgetStatePublisher(service: service, store: store, reloader: CountingReloader(), terminationName: name)
        publisher.start(timerInterval: nil)
        func running() -> Bool? { if case .file(let file) = store.read() { return file.appRunning } else { return nil } }
        XCTAssertEqual(running(), true)
        await Task.detached { NotificationCenter.default.post(name: name, object: nil) }.value
        for _ in 0..<500 where running() != false { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(running(), false)
    }

    func testThePublisherWritesTheFirstFileThenFollowsChangesAndMarksTheQuit() throws {
        let host = ControlServiceTests.FakeHost()
        let service = ControlService(host: host, isEnabled: { true })
        let clock = ControlServiceTests.TestClock()
        let reloader = CountingReloader()
        let store = WidgetStateStore(directory: directory)
        let publisher = WidgetStatePublisher(service: service, store: store, reloader: reloader, clock: clock)
        publisher.start(timerInterval: nil)

        guard case .file(let first) = store.read() else { return XCTFail("no first file") }
        XCTAssertTrue(first.appRunning)
        XCTAssertEqual(first.snapshot?.volumeLevel, 0.5)
        XCTAssertEqual(reloader.count, 1)

        host.volumeLevel = 0.8
        clock.now = clock.now.addingTimeInterval(0.05)
        publisher.tick()  // inside the 10 per second window: held
        guard case .file(let held) = store.read() else { return XCTFail() }
        XCTAssertEqual(held.snapshot?.volumeLevel, 0.5)
        clock.now = clock.now.addingTimeInterval(1.5)
        publisher.tick()
        guard case .file(let second) = store.read() else { return XCTFail() }
        XCTAssertEqual(second.snapshot?.volumeLevel, 0.8)
        XCTAssertEqual(reloader.count, 2)

        publisher.stop()
        guard case .file(let last) = store.read() else { return XCTFail() }
        XCTAssertFalse(last.appRunning)
        XCTAssertEqual(WidgetDisplay(.file(last)), .message("Open Notch Sixty"))
    }

    func testWithTheFlagOffThePublisherWritesNoStateAndTheWidgetSaysTurnOn() {
        let host = ControlServiceTests.FakeHost()
        let service = ControlService(host: host, isEnabled: { false })
        let store = WidgetStateStore(directory: directory)
        let publisher = WidgetStatePublisher(
            service: service, store: store, reloader: CountingReloader(), clock: ControlServiceTests.TestClock())
        publisher.start(timerInterval: nil)
        guard case .file(let written) = store.read() else { return XCTFail() }
        XCTAssertNil(written.snapshot)
        XCTAssertEqual(WidgetDisplay(.file(written)), .message("Turn on in Notch Sixty"))
    }

    func testAWidgetCommandReachesTheControlServiceAndNeverArms() async {
        let host = ControlServiceTests.FakeHost()
        let service = ControlService(host: host, isEnabled: { true })
        AutomationRuntime.shared.install(service: service, navigation: nil)
        WidgetCommandBridge.handler = { await service.perform($0.controlCommand).refusalReason }
        defer { WidgetCommandBridge.handler = nil; AutomationRuntime.shared.uninstall() }
        let intent = WidgetSetMuteIntent(value: true)
        _ = try? await intent.perform()
        XCTAssertEqual(host.calls, ["mute true"])
    }
}
