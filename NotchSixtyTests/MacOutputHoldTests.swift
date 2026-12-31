import CoreAudio
import XCTest
@testable import NotchSixty

/// E36 S10 (G59): on the tap path the Dashboard's picker moves the Mac's output too, behind a holding tap. The production
/// engine, product start path and profile controller run; the Mac's default output and the holding tap are fakes, so no
/// test changes this Mac's output or creates a tap. Control plane only, so these run once, not per rate.
@MainActor
final class MacOutputHoldTests: XCTestCase {
    private typealias Fakes = DriverInputCoordinatorTests
    private var harness: DashboardPickerTests!

    override func setUp() async throws {
        harness = DashboardPickerTests()
        try await harness.setUp()
    }

    override func tearDown() async throws {
        try await harness.tearDown()
        harness = nil
    }

    private final class Tap: HoldingTap {
        var startsOK = true
        var runs = true
        var isOpen = false
        var made = 0
        var onStart: (() -> Void)?
        var onClose: (() -> Void)?
        private var count = 0
        var runCount: Int {
            if isOpen && runs { count += 1 }
            return count
        }
        func start() -> Bool {
            made += 1
            onStart?()
            isOpen = startsOK
            return startsOK
        }
        func close() {
            guard isOpen else { return }
            onClose?()
            isOpen = false
        }
    }

    private struct Refused: LocalizedError { var errorDescription: String? { "failsafe refused" } }

    @MainActor private final class Rig {
        let app: DashboardPickerTests.App
        let product: ProductController
        let output = Fakes.FakeOutput()
        let tap = Tap()
        var hold: MacOutputHold!
        /// What the next hold made is; the first tap unless a test replaces it.
        var nextTap: Tap?
        var log: [String] = []
        var followsMacOS = false
        var failStartOn: Set<String> = []
        var neverRuns: Set<String> = []
        /// Runs inside a start, before it.
        var duringStart: (() async -> Void)?
        var engine: AudioIOEngine { app.engine }
        /// The product starts only a route on the selected output, so the routing follows the pick as a profile would.
        func route(to uid: String) throws {
            try engine.replaceSpeakerRoutingConfiguration(XCTUnwrap(SpeakerRoutingTemplate.mainsPlusSub.build(
                mains: [.init(lane: 0, name: "Left", endpoints: [.init(deviceUID: uid, channelIndex: 0)]),
                        .init(lane: 1, name: "Right", endpoints: [.init(deviceUID: uid, channelIndex: 1)])],
                crossoverHz: [])))
        }
        init(app: DashboardPickerTests.App, product: ProductController) {
            self.app = app
            self.product = product
        }
    }

    private func rig(playing: Bool = true, appsFollow: Duration = .zero) throws -> Rig {
        let app = playing ? try harness.playing(active: false) : try harness.make()
        let rig = Rig(app: app, product: harness.product(app))
        rig.output.current = "dac"
        var timing = MacOutputHold.Timing()
        timing.firstCallback = .milliseconds(100)
        timing.moveConfirmed = .milliseconds(100)
        timing.running = .milliseconds(100)
        timing.appsFollow = appsFollow
        timing.alive = .milliseconds(50)
        timing.keptCheck = .milliseconds(20)
        rig.hold = MacOutputHold(
            engine: app.engine, output: rig.output, makeTap: { rig.nextTap ?? rig.tap }, driver: nil,
            followsMacOS: { rig.followsMacOS }, timing: timing)
        app.engine.transport.macOutputHold = rig.hold
        rig.tap.onStart = { [unowned rig] in
            XCTAssertEqual(rig.engine.lifecycleState, .running, "other apps are silenced before our session stops")
            rig.log.append("hold")
        }
        rig.tap.onClose = { [unowned rig] in rig.log.append("release") }
        rig.output.onSet = { [unowned rig] uid in
            rig.log.append("mac:\(uid)")
            if playing {
                XCTAssertTrue(rig.tap.isOpen, "the Mac's output only moves behind the hold")
                XCTAssertEqual(rig.engine.lifecycleState, .idle)
            }
        }
        let start = app.engine.transport.setupChangeStart
        app.engine.transport.setupChangeStart = { [unowned rig] stops in
            let uid = rig.engine.selectedOutputDevice?.uid ?? "none"
            rig.log.append("start:\(uid)")
            await rig.duringStart?()
            if rig.failStartOn.contains(uid) { throw Refused() }
            if rig.neverRuns.contains(uid) { return }
            try rig.route(to: uid)
            try await start?(stops)
        }
        return rig
    }

    private func choose(_ uid: String, _ rig: Rig) async -> String? { await harness.choose(uid, rig.app) }

    private func assertBack(_ rig: Rig, _ error: String?, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(error?.contains("Back on the previous output") == true, error ?? "no error", file: file, line: line)
        XCTAssertEqual(rig.engine.routeConfiguration.selectedOutputUID, "dac", file: file, line: line)
        XCTAssertEqual(rig.output.current, "dac", file: file, line: line)
        XCTAssertEqual(rig.engine.lifecycleState, .running, file: file, line: line)
        XCTAssertFalse(rig.tap.isOpen, "no hold left behind", file: file, line: line)
        XCTAssertNil(rig.hold.message, file: file, line: line)
    }

    private func assertKept(_ rig: Rig, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(rig.tap.isOpen, "nothing raw is let out", file: file, line: line)
        XCTAssertEqual(rig.hold.message, MacOutputHold.keptMessage, file: file, line: line)
        XCTAssertNotEqual(rig.engine.lifecycleState, .running, file: file, line: line)
    }

    // MARK: The order

    func testAPickWhilePlayingHoldsStopsMovesStartsAndReleasesInThatOrder() async throws {
        let rig = try rig()
        rig.tap.onClose = { [unowned rig] in
            XCTAssertEqual(rig.engine.lifecycleState, .running, "the hold closes last")
            rig.log.append("release")
        }
        let error = await choose("other", rig)
        XCTAssertNil(error)
        XCTAssertEqual(rig.log, ["hold", "mac:other", "start:other", "release"])
        XCTAssertEqual(rig.output.current, "other")
        XCTAssertFalse(rig.tap.isOpen)
        XCTAssertNil(rig.hold.message)
    }

    // MARK: Failures

    func testAHoldThatCannotBeMadeOrNeverRunsChangesNothing() async throws {
        for startsOK in [false, true] {
            let rig = try rig()
            rig.tap.startsOK = startsOK
            rig.tap.runs = false
            let error = await choose("other", rig)
            XCTAssertNotNil(error)
            XCTAssertEqual(rig.engine.routeConfiguration.selectedOutputUID, "dac")
            XCTAssertEqual(rig.engine.lifecycleState, .running)
            XCTAssertEqual(rig.output.log, [])
            XCTAssertFalse(rig.tap.isOpen)
        }
    }

    func testANewOutputThatWillNotStartPutsTheMacAndTheSessionBack() async throws {
        let rig = try rig()
        rig.failStartOn = ["other"]
        let error = await choose("other", rig)
        XCTAssertTrue(error?.contains("failsafe refused") == true, error ?? "no error")
        assertBack(rig, error)
        XCTAssertEqual(rig.log, ["hold", "mac:other", "start:other", "mac:dac", "start:dac", "release"])
    }

    func testAStartThatNeverReachesRunningGoesBack() async throws {
        let rig = try rig()
        rig.neverRuns = ["other"]
        assertBack(rig, await choose("other", rig))
    }

    func testAMoveMacOSRefusesGoesBack() async throws {
        let rig = try rig()
        rig.output.refuseSet = true
        let error = await choose("other", rig)
        XCTAssertTrue(error?.contains("did not move") == true, error ?? "no error")
        assertBack(rig, error)
        XCTAssertEqual(rig.log, ["hold", "mac:other", "start:dac", "release"])
    }

    func testAMoveMacOSNeverConfirmsGoesBack() async throws {
        let rig = try rig()
        rig.output.ignoreSet = true
        let error = await choose("other", rig)
        XCTAssertTrue(error?.contains("did not move") == true, error ?? "no error")
        assertBack(rig, error)
        XCTAssertEqual(rig.output.log, ["set:other", "set:dac"], "the late move is replaced by the old output")
    }

    /// The new output fails and macOS then refuses the way back.
    private func kept() async throws -> Rig {
        let rig = try rig()
        rig.failStartOn = ["other"]
        rig.duringStart = { [unowned rig] in rig.output.refuseSet = true }
        let error = await choose("other", rig)
        XCTAssertTrue(error?.contains("would not move the sound output back") == true, error ?? "no error")
        assertKept(rig)
        rig.duringStart = nil
        rig.output.refuseSet = false
        rig.failStartOn = []
        try rig.route(to: XCTUnwrap(rig.engine.routeConfiguration.selectedOutputUID))
        return rig
    }

    func testWhenTheWayBackFailsTheMacStaysSilentUntilStartIsPressed() async throws {
        let rig = try await kept()
        try await rig.product.startProcessing()
        XCTAssertEqual(rig.engine.lifecycleState, .running)
        XCTAssertEqual(rig.engine.routeConfiguration.selectedOutputUID, rig.output.current)
        XCTAssertFalse(rig.tap.isOpen)
        XCTAssertNil(rig.hold.message)
    }

    func testStopNoOutputAndQuitEachReleaseAKeptMac() async throws {
        let stopped = try await kept()
        stopped.engine.stop()
        XCTAssertFalse(stopped.tap.isOpen)
        XCTAssertNil(stopped.hold.message)

        let cleared = try await kept()
        let error = await withCheckedContinuation { continuation in
            DashboardOutputChoice.choose(nil, engine: cleared.engine, profiles: cleared.app.profiles,
                                         finished: { continuation.resume(returning: $0) }, leaveGroup: { _ in })
        }
        XCTAssertNil(error)
        XCTAssertFalse(cleared.tap.isOpen)
        XCTAssertNil(cleared.engine.routeConfiguration.selectedOutputUID)

        let quit = try await kept()
        quit.product.shutdownForTermination()
        XCTAssertFalse(quit.tap.isOpen)
    }

    func testAnotherPickFromAKeptMacReusesTheOneHold() async throws {
        let rig = try await kept()
        let error = await choose("dac", rig)
        XCTAssertNil(error)
        XCTAssertEqual(rig.tap.made, 1)
        XCTAssertFalse(rig.tap.isOpen)
        XCTAssertEqual(rig.output.current, "dac")
        XCTAssertEqual(rig.engine.lifecycleState, .running)
    }

    func testWhenNeitherOutputStartsTheMacStaysSilent() async throws {
        let rig = try rig()
        rig.failStartOn = ["dac", "other"]
        let error = await choose("other", rig)
        XCTAssertTrue(error?.contains("would not start either") == true, error ?? "no error")
        assertKept(rig)
        XCTAssertEqual(rig.output.current, "dac")
    }

    // MARK: Interruptions

    func testASecondPickDuringASwitchIsRefusedAndMakesNoSecondHold() async throws {
        let rig = try rig()
        var second: String?
        rig.duringStart = { [unowned rig] in
            rig.duringStart = nil
            second = await self.choose("dac", rig)
        }
        let first = await choose("other", rig)
        XCTAssertNil(first)
        XCTAssertNotNil(second)
        XCTAssertEqual(rig.tap.made, 1)
        XCTAssertFalse(rig.tap.isOpen)
        XCTAssertEqual(rig.output.current, "other")
    }

    /// E36 S13: a pick from a Mac kept silent because its output feeds separate drivers never puts the Mac back there,
    /// and neither a switch that gives up nor a Stop releases it while it still plays to them.
    func testAPickFromAGuardedMacNeverMovesItBackOntoSeparateDrivers() async throws {
        let rig = try rig(playing: false)
        rig.tap.onStart = nil  // nothing is playing, so there is no order to check
        rig.hold.separateDriverUIDs = { ["dac"] }
        await rig.hold.guardSeparateDrivers()
        XCTAssertTrue(rig.hold.isKeeping)
        _ = await rig.hold.raise()
        rig.hold.releaseNow()
        XCTAssertTrue(rig.tap.isOpen, "a switch that gives up does not release it")
        XCTAssertTrue(rig.hold.isKeeping)
        rig.failStartOn = ["dac", "other"]  // the capture path refuses separate drivers
        _ = await choose("other", rig)
        XCTAssertFalse(rig.log.contains("mac:dac"), "\(rig.log)")
        XCTAssertNotEqual(rig.output.current, "dac", "\(rig.log)")
    }

    /// E36 S13 (G79): the holding tap is up before the call returns, ahead of the driver path's blocking teardown.
    func testTheGuardStartsItsTapAtOnce() async throws {
        let rig = try rig(playing: false)
        rig.tap.onStart = nil  // nothing is playing, so there is no order to check
        rig.hold.separateDriverUIDs = { ["dac"] }
        rig.hold.startGuardNow()
        XCTAssertTrue(rig.tap.isOpen)
        rig.hold.shutdown()
        XCTAssertFalse(rig.tap.isOpen, "Quit releases it")
    }

    func testStopDuringASwitchStartsNothingAndReleasesTheHold() async throws {
        let rig = try rig()
        rig.output.onSet = { [unowned rig] _ in rig.engine.stop() }
        // Stop ends the switch: nothing is started and nothing goes back.
        let error = await choose("other", rig)
        XCTAssertNil(error)
        XCTAssertEqual(rig.engine.lifecycleState, .idle)
        XCTAssertFalse(rig.tap.isOpen)
        XCTAssertEqual(rig.log, ["hold", "release"], "no start after Stop")
    }

    func testQuitDuringASwitchStartsNothingAndReleasesTheHold() async throws {
        let rig = try rig()
        rig.output.onSet = { [unowned rig] _ in rig.product.shutdownForTermination() }
        _ = await choose("other", rig)
        XCTAssertFalse(rig.tap.isOpen)
        XCTAssertFalse(rig.log.contains { $0.hasPrefix("start:") })
    }

    // MARK: A pick while stopped

    func testAPickWhileStoppedMovesTheMacOnlyAfterTheNextStart() async throws {
        let rig = try rig(playing: false)
        rig.output.onSet = { [unowned rig] uid in
            XCTAssertEqual(rig.engine.lifecycleState, .running, "the new output's session is up first")
            rig.log.append("mac:\(uid)")
        }
        let error = await choose("other", rig)
        XCTAssertNil(error)
        XCTAssertEqual(rig.output.log, [])
        try rig.route(to: "other")
        try await rig.product.startProcessing()
        XCTAssertEqual(rig.engine.lifecycleState, .running, rig.engine.lastErrorDescription ?? "")
        XCTAssertEqual(rig.output.log, ["set:other"])
        XCTAssertEqual(rig.tap.made, 0)
    }

    func testAPendingMoveIsDroppedWhenTheUserChangedTheMacsOutputThemself() async throws {
        let rig = try rig()
        rig.engine.stop()
        rig.output.onSet = nil
        _ = await choose("other", rig)
        rig.output.current = "hdmi"
        try rig.route(to: "other")
        try rig.engine.start()
        await rig.hold.processingStarted()
        XCTAssertEqual(rig.output.log, [])
    }

    // MARK: Releasing only when it is safe

    func testStartFromAKeptMacMovesItToTheSessionBeforeReleasing() async throws {
        let rig = try await kept()
        rig.output.current = "hdmi"
        rig.output.log = []
        rig.log = []
        rig.output.onSet = { [unowned rig] uid in
            XCTAssertTrue(rig.tap.isOpen)
            rig.log.append("mac:\(uid)")
        }
        try await rig.product.startProcessing()
        let selected = try XCTUnwrap(rig.engine.routeConfiguration.selectedOutputUID)
        XCTAssertEqual(rig.log, ["mac:\(selected)", "release"])
        XCTAssertFalse(rig.tap.isOpen)
    }

    func testStartFromAKeptMacStaysSilentWhileTheMacCannotBeMoved() async throws {
        let rig = try await kept()
        rig.output.current = "hdmi"
        rig.output.refuseSet = true
        rig.output.onSet = { [unowned rig] _ in XCTAssertTrue(rig.tap.isOpen) }
        try await rig.product.startProcessing()
        XCTAssertTrue(rig.tap.isOpen)
        XCTAssertEqual(rig.hold.message, MacOutputHold.keptMessage)
    }

    func testASelectionChangedDuringTheStartIsNotReleasedAsIfItHadWorked() async throws {
        let rig = try rig()
        let start = rig.engine.transport.setupChangeStart
        rig.engine.transport.setupChangeStart = { [unowned rig] stops in
            let first = rig.log.filter { $0.hasPrefix("start:") }.isEmpty
            try await start?(stops)
            guard first else { return }
            rig.engine.stop(cause: .reconfiguration)
            try rig.engine.selectOutput(uid: "dac")
            try rig.route(to: "dac")
            try rig.engine.start()
        }
        let error = await choose("other", rig)
        XCTAssertTrue(error?.contains("changed while it was being switched") == true, error ?? "no error")
        assertBack(rig, error)
    }

    func testAReaderThatStoppedIsReplacedWhileTheMacIsKeptSilent() async throws {
        let rig = try await kept()
        let next = Tap()
        rig.nextTap = next
        rig.tap.runs = false
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(next.isOpen)
        XCTAssertFalse(rig.tap.isOpen)
        XCTAssertEqual(rig.hold.message, MacOutputHold.keptMessage)
        next.runs = false
        next.startsOK = false
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(rig.hold.message, MacOutputHold.lostMessage)
        rig.engine.stop()
        XCTAssertFalse(next.isOpen)
    }

    func testAnEngineStartFromAKeptMacReleasesToo() async throws {
        let rig = try await kept()
        try rig.engine.start()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(rig.tap.isOpen)
        XCTAssertNil(rig.hold.message)
    }

    func testAnAnnouncementDuringOurOwnMoveKeepsTheDriverChoice() {
        let rig = Fakes.Rig()
        rig.output.refuseSet = true
        rig.coordinator.switchTo(.virtualDriver)
        rig.coordinator.appWillMoveOutput(to: "speakers")
        rig.output.current = "speakers"
        rig.coordinator.defaultOutputChanged()
        rig.coordinator.appMovedOutput(to: "speakers")
        XCTAssertEqual(rig.coordinator.path, .virtualDriver)
    }

    func testAWaitingDriverIsNotEngagedWhileTheOutputIsBeingSwitched() {
        let rig = Fakes.Rig()
        rig.output.refuseSet = true
        rig.coordinator.switchTo(.virtualDriver)
        rig.output.refuseSet = false
        rig.output.log = []
        rig.coordinator.appIsSwitchingOutput = { true }
        rig.coordinator.reconcile()
        XCTAssertEqual(rig.output.log, [])
        rig.coordinator.appIsSwitchingOutput = { false }
        rig.coordinator.reconcile()
        XCTAssertEqual(rig.output.log, ["set:\(N60_VD_DEVICE_UID)"])
    }

    func testAFailedPickPutsTheMacBackEvenWhenItWasNotOnThePreviousOutput() async throws {
        let rig = try rig()
        rig.output.current = "hdmi"
        rig.failStartOn = ["other"]
        let error = await choose("other", rig)
        XCTAssertTrue(error?.contains("Back on the previous output") == true, error ?? "no error")
        XCTAssertEqual(rig.output.current, "hdmi")
        XCTAssertEqual(rig.engine.lifecycleState, .running)
        XCTAssertFalse(rig.tap.isOpen)
    }

    func testNoPlaybackSystemIsAppliedWhileTheOutputIsBeingSwitched() async throws {
        let rig = try rig()
        let id = try XCTUnwrap(rig.app.profiles.selectedSystemProfileID)
        var refused = false
        rig.duringStart = { [unowned rig] in
            if case .refused = rig.app.profiles.selectSystemProfile(id) { refused = true }
            XCTAssertTrue(rig.app.profiles.setupFacts.changeRunning)
        }
        let error = await choose("other", rig)
        XCTAssertNil(error)
        XCTAssertTrue(refused)
    }

    func testAPickTheMacAlreadyPlaysWorksAfterAnEarlierStoppedPickWasStarted() async throws {
        let rig = try rig(playing: false)
        rig.output.onSet = nil
        let first = await choose("other", rig)
        XCTAssertNil(first)
        try rig.route(to: "other")
        try await rig.product.startProcessing()
        XCTAssertEqual(rig.output.current, "other")
        rig.output.current = "dac"  // moved in System Settings
        let error = await choose("dac", rig)
        XCTAssertNil(error)
        XCTAssertEqual(rig.engine.lifecycleState, .running)
        XCTAssertFalse(rig.tap.isOpen)
    }

    func testStopWhileAKeptStartMovesTheMacLeavesNoHold() async throws {
        let rig = try await kept()
        rig.output.current = "hdmi"
        rig.output.onSet = { [unowned rig] _ in rig.engine.stop() }
        try await rig.product.startProcessing()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(rig.tap.isOpen)
        XCTAssertFalse(rig.hold.isKeeping)
    }

    func testStopWhileADeadReaderIsBeingReplacedLeavesNoHold() async throws {
        let rig = try await kept()
        let next = Tap()
        next.runs = false
        rig.nextTap = next
        rig.tap.runs = false
        for _ in 0..<200 where !next.isOpen { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(next.isOpen)
        rig.engine.stop()
        next.runs = true
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(next.isOpen)
        XCTAssertFalse(rig.tap.isOpen)
    }

    func testClearingAFailedStartToStartAgainKeepsTheMacSilent() async throws {
        let rig = try await kept()
        try rig.route(to: "dac")  // not the selected output, so the start fails
        XCTAssertThrowsError(try rig.engine.start())
        XCTAssertEqual(rig.engine.lifecycleState, .failed)
        rig.engine.stop()  // what every Start control does first from `failed`
        XCTAssertTrue(rig.tap.isOpen)
        XCTAssertTrue(rig.hold.isKeeping)
    }

    func testTheStopControlReleasesAKeptMacFromAFailedStartToo() async throws {
        let rig = try await kept()
        try rig.route(to: "dac")
        XCTAssertThrowsError(try rig.engine.start())
        rig.engine.switchProcessingOff()
        XCTAssertFalse(rig.tap.isOpen)
        XCTAssertNil(rig.hold.message)
    }

    func testAPickRefusedFromAKeptMacStaysKept() async throws {
        let rig = try await kept()
        let next = Tap()
        next.startsOK = false
        rig.nextTap = next
        rig.tap.runs = false
        let error = await choose("dac", rig)
        XCTAssertNotNil(error)
        XCTAssertTrue(rig.hold.isKeeping)
        XCTAssertNotNil(rig.hold.message)
        rig.engine.stop()
        XCTAssertFalse(rig.tap.isOpen)
    }

    // MARK: When the Mac's output is left alone

    func testFollowMacOSAFoldSourceAndAnOutputAlreadyThereMoveNothing() async throws {
        let rig = try rig(playing: false)
        rig.output.onSet = nil
        try rig.engine.selectOutput(uid: "other")
        rig.followsMacOS = true
        _ = await rig.hold.move(to: "other")
        rig.followsMacOS = false
        rig.output.current = "other"
        _ = await rig.hold.move(to: "other")
        rig.output.current = "hdmi"
        let plan = ProgramFoldDownPlan(layout: .fiveOne, foldDown: ProgramFoldDown(programSourceDeviceUID: "dac"))
        try rig.engine.applyProgramFoldDown(XCTUnwrap(plan))
        _ = await rig.hold.move(to: "other")
        XCTAssertEqual(rig.output.log, [])
    }

    func testWithTheDriverOnOnlyTheOutputItHandsBackToChanges() {
        let rig = Fakes.Rig()
        rig.coordinator.switchTo(.virtualDriver)
        XCTAssertEqual(rig.output.current, N60_VD_DEVICE_UID)
        rig.output.log = []
        rig.coordinator.userPickedOutput("speakers")
        XCTAssertEqual(rig.output.log, [])
        rig.coordinator.switchTo(.processTap)
        XCTAssertEqual(rig.output.current, "speakers")
    }

    func testOurOwnMoveWhileTheDriverWaitsIsNotTheUsersChange() {
        let rig = Fakes.Rig()
        rig.output.refuseSet = true
        rig.coordinator.switchTo(.virtualDriver)
        rig.output.current = "speakers"
        rig.coordinator.appMovedOutput(to: "speakers")
        rig.coordinator.defaultOutputChanged()
        XCTAssertEqual(rig.coordinator.path, .virtualDriver, "the driver choice is kept")
        rig.output.current = "hdmi"
        rig.coordinator.defaultOutputChanged()
        XCTAssertEqual(rig.coordinator.path, .processTap, "the user's own change still turns it off")
    }

    // MARK: A pick while processing is off and the Mac is kept silent (G64)

    /// Processing off through the product: the session runs silent on the Desk DAC. Silent starts are the product's own,
    /// after the routing follows the pick as a profile would.
    /// `preparing` runs while processing is still on.
    private func silentRig(appsFollow: Duration = .zero, preparing: ((Rig) throws -> Void)? = nil) throws -> Rig {
        try requireGraduated(.silenceWhenOff)
        harness.defaults.set(true, forKey: PreferenceKeys.Application.systemAudioHasRun)
        let rig = try rig(appsFollow: appsFollow)
        let silence = try XCTUnwrap(rig.product.processingOffSilence)
        let startSilent = silence.startSilent
        silence.startSilent = { [unowned rig] in
            let uid = rig.engine.selectedOutputDevice?.uid ?? "none"
            rig.log.append("silent:\(uid)")
            await rig.duringStart?()
            if rig.failStartOn.contains(uid) { throw Refused() }
            try rig.route(to: uid)
            try await startSilent?()
        }
        try preparing?(rig)
        rig.engine.switchProcessingOff()
        XCTAssertTrue(rig.engine.isRunningSilentWhileOff)
        rig.tap.onStart = { [unowned rig] in rig.log.append("hold") }
        rig.output.onSet = { [unowned rig] uid in
            XCTAssertTrue(rig.tap.isOpen, "the Mac's output only moves behind the hold")
            rig.log.append("mac:\(uid)")
        }
        return rig
    }

    private func assertSilent(_ rig: Rig, on uid: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(rig.engine.isRunningSilentWhileOff, "the silent session runs", file: file, line: line)
        XCTAssertEqual(rig.engine.lifecycleState, .idle, "processing stays off", file: file, line: line)
        XCTAssertEqual(rig.engine.routeConfiguration.selectedOutputUID, uid, file: file, line: line)
        XCTAssertEqual(rig.output.current, uid, "the Mac plays where it is silenced", file: file, line: line)
    }

    func testAPickWhileTheMacIsKeptSilentMovesItTooAndStaysOff() async throws {
        let rig = try silentRig()
        rig.tap.onClose = { [unowned rig] in
            self.assertSilent(rig, on: "other")
            rig.log.append("release")
        }
        let error = await choose("other", rig)
        XCTAssertNil(error)
        XCTAssertEqual(rig.log, ["hold", "mac:other", "silent:other", "release"])
        assertSilent(rig, on: "other")
        XCTAssertFalse(rig.tap.isOpen)
        XCTAssertNil(rig.hold.message)
    }

    func testASilentPickThatCannotBeSilencedGoesBack() async throws {
        let rig = try silentRig()
        rig.failStartOn = ["other"]
        let error = await choose("other", rig)
        XCTAssertTrue(error?.contains("could not silence it") == true, error ?? "no error")
        XCTAssertTrue(error?.contains("Back on the previous output") == true, error ?? "no error")
        assertSilent(rig, on: "dac")
        XCTAssertFalse(rig.tap.isOpen)
    }

    func testASilentPickMacOSRefusesOrNeverConfirmsGoesBack() async throws {
        for refused in [true, false] {
            let rig = try silentRig()
            rig.output.refuseSet = refused
            rig.output.ignoreSet = !refused
            let error = await choose("other", rig)
            XCTAssertTrue(error?.contains("did not move") == true, error ?? "no error")
            assertSilent(rig, on: "dac")
            XCTAssertFalse(rig.tap.isOpen)
        }
    }

    /// Neither output can be silenced: the Mac is kept muted, and a later pick still does not turn processing on.
    func testASilentPickThatFailsBothWaysKeepsTheMacSilentAndALaterPickStaysOff() async throws {
        let rig = try silentRig()
        rig.failStartOn = ["dac", "other"]
        let error = await choose("other", rig)
        XCTAssertTrue(error?.contains("would not start either") == true, error ?? "no error")
        assertKept(rig)
        rig.failStartOn = []
        rig.log = []
        let again = await choose("other", rig)
        XCTAssertNil(again)
        assertSilent(rig, on: "other")
        XCTAssertFalse(rig.tap.isOpen)
        XCTAssertFalse(rig.log.contains { $0.hasPrefix("start:") }, "processing was never started")
    }

    /// macOS refuses the way back: kept muted. Start releases onto the output in use.
    func testASilentPickWithNoWayBackKeepsTheMacSilentUntilStart() async throws {
        let rig = try silentRig()
        rig.failStartOn = ["other"]
        rig.duringStart = { [unowned rig] in rig.output.refuseSet = true }
        let error = await choose("other", rig)
        XCTAssertTrue(error?.contains("would not move the sound output back") == true, error ?? "no error")
        XCTAssertTrue(rig.hold.isKeeping)
        XCTAssertTrue(rig.tap.isOpen)
        rig.duringStart = nil
        rig.output.refuseSet = false
        try rig.route(to: XCTUnwrap(rig.engine.routeConfiguration.selectedOutputUID))
        try await rig.product.startProcessing()
        XCTAssertEqual(rig.engine.lifecycleState, .running)
        XCTAssertEqual(rig.engine.routeConfiguration.selectedOutputUID, rig.output.current)
        XCTAssertFalse(rig.tap.isOpen)
    }

    func testStopAndASecondPickDuringASilentPickChangeNothing() async throws {
        let rig = try silentRig()
        var second: String?
        rig.duringStart = { [unowned rig] in
            rig.duringStart = nil
            rig.engine.switchProcessingOff()
            XCTAssertTrue(rig.tap.isOpen, "Stop while off lets nothing out")
            second = await self.choose("dac", rig)
        }
        let error = await choose("other", rig)
        XCTAssertNil(error)
        XCTAssertNotNil(second)
        XCTAssertEqual(rig.tap.made, 1)
        assertSilent(rig, on: "other")
        XCTAssertFalse(rig.tap.isOpen)
    }

    func testStartDuringASilentPickPlaysOnTheNewOutput() async throws {
        let rig = try silentRig()
        rig.duringStart = { [unowned rig] in
            rig.duringStart = nil
            do {
                try rig.route(to: "other")
                try await rig.product.startProcessing()
            } catch { XCTFail("\(error)") }
            XCTAssertTrue(rig.tap.isOpen, "the switch releases, not Start")
        }
        let error = await choose("other", rig)
        XCTAssertNil(error)
        XCTAssertEqual(rig.engine.lifecycleState, .running)
        XCTAssertEqual(rig.engine.routeConfiguration.selectedOutputUID, "other")
        XCTAssertEqual(rig.output.current, "other")
        XCTAssertFalse(rig.tap.isOpen)
    }

    func testTurningSilencingOffDuringASilentPickReleasesAndKeepsThePick() async throws {
        let rig = try silentRig()
        let silence = try XCTUnwrap(rig.product.processingOffSilence)
        rig.duringStart = { silence.setSettingOn(false) }
        let error = await choose("other", rig)
        XCTAssertNil(error)
        XCTAssertFalse(rig.tap.isOpen)
        XCTAssertNil(rig.hold.message)
        XCTAssertFalse(rig.engine.transportActive)
        XCTAssertEqual(rig.engine.routeConfiguration.selectedOutputUID, "other")
    }

    func testTurningSilencingOffReleasesAMacKeptWhileOff() async throws {
        let rig = try silentRig()
        rig.failStartOn = ["dac", "other"]
        _ = await choose("other", rig)
        XCTAssertTrue(rig.hold.isKeeping)
        try XCTUnwrap(rig.product.processingOffSilence).setSettingOn(false)
        XCTAssertFalse(rig.tap.isOpen)
        XCTAssertNil(rig.hold.message)
    }

    func testQuitDuringASilentPickReleasesAndStartsNothingMore() async throws {
        let rig = try silentRig()
        rig.output.onSet = { [unowned rig] _ in rig.product.shutdownForTermination() }
        _ = await choose("other", rig)
        XCTAssertFalse(rig.tap.isOpen)
        XCTAssertFalse(rig.engine.transportActive)
    }

    func testWithSilencingOffAPickWhileOffStillMovesNothing() async throws {
        let rig = try silentRig()
        try XCTUnwrap(rig.product.processingOffSilence).setSettingOn(false)
        rig.log = []
        let error = await choose("other", rig)
        XCTAssertNil(error)
        XCTAssertEqual(rig.engine.routeConfiguration.selectedOutputUID, "other")
        XCTAssertEqual(rig.output.current, "dac")
        XCTAssertEqual(rig.log, [])
    }

    func testASlowSilentStartIsWaitedFor() async throws {
        let rig = try silentRig()
        rig.duringStart = { try? await Task.sleep(for: .milliseconds(400)) }  // beyond the `running` limit
        let error = await choose("other", rig)
        XCTAssertNil(error)
        assertSilent(rig, on: "other")
        XCTAssertFalse(rig.tap.isOpen)
    }

    /// Start after a failed silent pick, with the Mac's output not placeable: the hold covers it, setting or no setting.
    func testSilencingOffDoesNotReleaseAKeptHoldOnceProcessingRuns() async throws {
        let rig = try silentRig()
        rig.failStartOn = ["dac", "other"]
        _ = await choose("other", rig)
        XCTAssertTrue(rig.hold.isKeeping)
        rig.failStartOn = []
        let selected = try XCTUnwrap(rig.engine.routeConfiguration.selectedOutputUID)
        rig.output.current = selected == "dac" ? "other" : "dac"
        rig.output.refuseSet = true
        try rig.route(to: selected)
        try await rig.product.startProcessing()
        XCTAssertEqual(rig.engine.lifecycleState, .running)
        try XCTUnwrap(rig.product.processingOffSilence).setSettingOn(false)
        XCTAssertTrue(rig.hold.isKeeping)
        XCTAssertTrue(rig.tap.isOpen, "the Mac plays where the session does not listen")
    }

    // MARK: The holding tap

    // MARK: Changes made outside the picker while the Mac is kept silent (G67)

    /// Two Playback Systems, "Desk" on `dac` (selected) and "Phones" on `other`, made while processing is on.
    private func saveSystems(_ rig: Rig) throws -> UUID {
        rig.engine.stop()
        try rig.engine.selectOutput(uid: "other")
        try rig.route(to: "other")
        let phones = rig.product.profiles.saveCurrentSystemProfile(named: "Phones")
        try rig.engine.selectOutput(uid: "dac")
        try rig.route(to: "dac")
        rig.product.profiles.saveCurrentSystemProfile(named: "Desk")
        try rig.engine.start()
        return phones
    }

    private func assertMovedSilently(
        _ rig: Rig, to uid: String = "other", file: StaticString = #filePath, line: UInt = #line
    ) {
        assertSilent(rig, on: uid, file: file, line: line)
        XCTAssertEqual(rig.log.filter { $0 == "hold" || $0.hasPrefix("mac:") }, ["hold", "mac:\(uid)"], file: file, line: line)
        XCTAssertEqual(rig.log.last, "release", file: file, line: line)
        XCTAssertFalse(rig.tap.isOpen, file: file, line: line)
        XCTAssertNil(rig.hold.message, file: file, line: line)
    }

    func testAPlaybackSystemSavedForAnotherOutputMovesTheMacBehindTheHold() async throws {
        var phones = UUID()
        let rig = try silentRig { phones = try self.saveSystems($0) }
        rig.tap.onClose = { [unowned rig] in rig.log.append("release") }
        // The path of the toolbar and of automation.
        let outcome = await rig.product.profiles.selectSystemProfileOffMain(phones)
        XCTAssertEqual(outcome, .applied)
        assertMovedSilently(rig)
    }

    func testDeletingTheSelectedSystemMovesTheMacToTheNextOnesOutput() async throws {
        let rig = try silentRig { _ = try self.saveSystems($0) }
        let profiles = rig.product.profiles
        // Only the two made here, so the next one is "Phones".
        while let first = profiles.systemProfiles.first, first.name != "Phones", first.name != "Desk" {
            rig.engine.switchProcessingOff()
            let selected = profiles.selectedSystemProfileID
            profiles.selectSystemProfile(first.id)
            profiles.deleteSelectedSystemProfile()
            if let selected { profiles.selectSystemProfile(selected) }
        }
        try await Task.sleep(for: .milliseconds(100))
        rig.log = []
        rig.tap.onClose = { [unowned rig] in rig.log.append("release") }
        XCTAssertEqual(profiles.outputADeleteWouldSelect, "other")
        await SilentOutputChange.run(
            to: profiles.outputADeleteWouldSelect, engine: rig.engine, change: { profiles.deleteSelectedSystemProfile() },
            finished: { _ in })?.value
        assertMovedSilently(rig)
    }

    func testTheClockDoctorsMasterMovesTheMacBehindTheHold() async throws {
        let rig = try silentRig()
        rig.tap.onClose = { [unowned rig] in rig.log.append("release") }
        var failure: Error?
        await ProductionClockDoctorCard.useAsMaster("other", engine: rig.engine) { result in
            if case .failure(let error) = result { failure = error }
        }?.value
        XCTAssertNil(failure)
        XCTAssertEqual(rig.engine.routeConfiguration.selectedOutputUID, "other")
        XCTAssertEqual(rig.output.current, "other")
        XCTAssertEqual(rig.log.filter { $0 == "hold" || $0.hasPrefix("mac:") }, ["hold", "mac:other"])
    }

    func testAChangeOutsideThePickerThatCannotBeMovedKeepsTheMacSilent() async throws {
        let rig = try silentRig()
        rig.output.refuseSet = true
        await ProductionClockDoctorCard.useAsMaster("other", engine: rig.engine) { _ in }?.value
        XCTAssertEqual(rig.engine.routeConfiguration.selectedOutputUID, "other", "the change is not undone")
        assertKept(rig)
    }

    func testAChangeOutsideThePickerThatCannotBeSilencedChangesNothing() async throws {
        let rig = try silentRig()
        rig.tap.startsOK = false
        var reason: String?
        await ProductionClockDoctorCard.useAsMaster("other", engine: rig.engine) { result in
            if case .failure(let error) = result { reason = error.localizedDescription }
        }?.value
        XCTAssertEqual(reason, SilentOutputChangeRefused.notSilenced.errorDescription)
        assertSilent(rig, on: "dac")
    }

    /// Kept silent after a failed move, a later change that is refused must not let the sound out where the Mac still is.
    func testARefusedChangeLeavesAKeptMacSilentUntilItsOutputHasMoved() async throws {
        for stillRefused in [true, false] {
            let rig = try silentRig()
            rig.output.refuseSet = true
            await ProductionClockDoctorCard.useAsMaster("other", engine: rig.engine) { _ in }?.value
            assertKept(rig)
            rig.output.refuseSet = stillRefused
            await SilentOutputChange.run(
                to: "dac", engine: rig.engine, change: { throw Refused() }, finished: { (_: Result<Void, Error>) in })?.value
            if stillRefused {
                assertKept(rig)
            } else {
                XCTAssertEqual(rig.output.current, "other", "the move that was owed")
                XCTAssertFalse(rig.tap.isOpen)
            }
            rig.hold.releaseNow()
        }
    }

    func testAFailedPickFromAKeptMacStaysSilentWhileItsOutputIsElsewhere() async throws {
        let rig = try silentRig()
        rig.output.refuseSet = true
        await ProductionClockDoctorCard.useAsMaster("other", engine: rig.engine) { _ in }?.value
        assertKept(rig)
        rig.output.current = "speakers.elsewhere"  // and the Mac plays somewhere else again
        let error = await choose("dac", rig)
        XCTAssertNotNil(error)
        XCTAssertEqual(rig.engine.routeConfiguration.selectedOutputUID, "other", error ?? "")
        XCTAssertEqual(rig.output.current, "speakers.elsewhere")
        assertKept(rig)
        rig.hold.releaseNow()
    }

    // MARK: The other paths that change the output (G71)

    /// A system saved for the first device, then the Mac and the selection moved to the other.
    private func savedForTheFirstDevice() async throws -> Rig {
        let rig = try silentRig()
        rig.product.profiles.saveCurrentSystemProfile(named: "Desk")
        rig.product.profiles.associateSelectedSystemWithCurrentOutput()
        await ProductionClockDoctorCard.useAsMaster("other", engine: rig.engine) { _ in }?.value
        XCTAssertEqual(rig.output.current, "other")
        rig.tap.onClose = { [unowned rig] in rig.log.append("release") }
        rig.log = []
        return rig
    }

    private func openSafeLaunch(_ rig: Rig) {
        for _ in 0..<3 {
            rig.product.recovery.recordStartFailure(.audioStart, description: "no")
        }
        XCTAssertTrue(rig.product.recovery.safeLaunchActive)
    }

    private func assertAnsweringMovesTheMac(_ answer: SafeLaunchAnswer, line: UInt = #line) async throws {
        let rig = try await savedForTheFirstDevice()
        if answer == .restoreLastKnownGood {
            rig.product.recovery.recordSuccessfulStart(profiles: rig.product.profiles.makeBackupSnapshot())
        }
        openSafeLaunch(rig)
        var failure: Error?
        await rig.product.answerSafeLaunch(answer) { result in
            if case .failure(let error) = result { failure = error }
        }?.value
        XCTAssertNil(failure, line: line)
        XCTAssertFalse(rig.product.recovery.safeLaunchActive, line: line)
        assertMovedSilently(rig, to: "dac", line: line)
    }

    func testOpeningNormallyFromSafeLaunchMovesTheMacBehindTheHold() async throws {
        try await assertAnsweringMovesTheMac(.openNormally)
    }

    func testOpeningWithPlugInsBypassedMovesTheMacBehindTheHold() async throws {
        try await assertAnsweringMovesTheMac(.bypassPlugIns)
    }

    func testRestoringTheLastKnownGoodSetupMovesTheMacBehindTheHold() async throws {
        try await assertAnsweringMovesTheMac(.restoreLastKnownGood)
    }

    func testTheCrossoverEditorDoesNotLoadASystemThatWouldChangeTheOutputOfAKeptMac() async throws {
        let rig = try silentRig()
        let profiles = rig.product.profiles
        profiles.saveCurrentSystemProfile(named: "Desk")
        profiles.associateSelectedSystemWithCurrentOutput()
        rig.output.refuseSet = true
        await ProductionClockDoctorCard.useAsMaster("other", engine: rig.engine) { _ in }?.value
        assertKept(rig)
        profiles.missingSetupParts = ["the crossover"]
        XCTAssertThrowsError(try profiles.loadStoredSystemBeforeEdit()) {
            let text = $0.localizedDescription
            XCTAssertTrue(text.contains("load the system again, or remove its crossover"), text)
            XCTAssertFalse(text.contains("set or remove"), text)
        }
        XCTAssertEqual(rig.engine.routeConfiguration.selectedOutputUID, "other")
        assertKept(rig)
        rig.hold.releaseNow()
    }

    func testTheOldDashboardPickerMovesTheMacBehindTheHold() async throws {
        let rig = try silentRig()
        rig.tap.onClose = { [unowned rig] in rig.log.append("release") }
        var said: String?
        await ProductionDashboardView.chooseOutput(
            "other", engine: rig.engine, profiles: rig.product.profiles, leaveGroup: { XCTAssertNil($0) },
            finished: { said = $0 })?.value
        XCTAssertNil(said)
        assertMovedSilently(rig)
    }

    func testNoOutputOnTheOldDashboardPickerReleasesAKeptMac() async throws {
        let rig = try silentRig()
        rig.output.refuseSet = true
        await ProductionClockDoctorCard.useAsMaster("other", engine: rig.engine) { _ in }?.value
        assertKept(rig)
        ProductionDashboardView.chooseOutput(
            nil, engine: rig.engine, profiles: rig.product.profiles, leaveGroup: { XCTAssertNil($0) },
            finished: { XCTAssertNil($0) })
        XCTAssertNil(rig.engine.routeConfiguration.selectedOutputUID)
        XCTAssertFalse(rig.tap.isOpen)
        XCTAssertNil(rig.hold.message)
    }

    func testTheSetupOutputStepWithOneDeviceMovesTheMacBehindTheHold() async throws {
        let rig = try silentRig()
        rig.product.profiles.saveCurrentSystemProfile(named: "Desk")
        rig.tap.onClose = { [unowned rig] in rig.log.append("release") }
        let model = try setupModel(rig)
        model.chooseOutput(uid: "other")
        XCTAssertTrue(model.isChangingSetup, "every step waits")
        await model.setupChangeTask?.value
        XCTAssertFalse(model.isChangingSetup)
        assertMovedSilently(rig)
    }

    /// Cancel and Close before the hold is up: nothing is selected or moved, and the Mac is released as before.
    private func leaveWhileTheOutputStepWaits(_ leave: (SystemSetupFlowModel) -> Void) async throws {
        let rig = try silentRig()
        rig.product.profiles.saveCurrentSystemProfile(named: "Desk")
        let model = try setupModel(rig)
        model.begin()
        XCTAssertTrue(model.isRunning, model.message ?? "")
        model.chooseOutput(uid: "other")
        let pending = try XCTUnwrap(model.setupChangeTask)
        leave(model)
        await pending.value
        XCTAssertEqual(rig.engine.routeConfiguration.selectedOutputUID, "dac")
        XCTAssertEqual(rig.output.current, "dac")
        XCTAssertFalse(rig.output.log.contains("set:other"), "\(rig.output.log)")
        XCTAssertFalse(rig.tap.isOpen)
        XCTAssertNil(rig.hold.message)
        XCTAssertNil(model.message)
        XCTAssertNil(model.restoreFailure)
        XCTAssertFalse(model.isChangingSetup)
        XCTAssertTrue(rig.engine.isRunningSilentWhileOff)
    }

    func testCancelWhileTheSetupOutputStepWaitsChangesNothing() async throws {
        try await leaveWhileTheOutputStepWaits { $0.cancel() }
    }

    func testCloseWhileTheSetupOutputStepWaitsChangesNothing() async throws {
        try await leaveWhileTheOutputStepWaits { $0.closeForLater() }
    }

    func testCancelWhileTheSetupOutputStepWaitsLeavesAKeptMacSilent() async throws {
        let rig = try silentRig()
        rig.product.profiles.saveCurrentSystemProfile(named: "Desk")
        rig.output.refuseSet = true
        await ProductionClockDoctorCard.useAsMaster("other", engine: rig.engine) { _ in }?.value
        assertKept(rig)
        rig.output.refuseSet = false
        let model = try setupModel(rig)
        model.chooseOutput(uid: "dac")
        let pending = try XCTUnwrap(model.setupChangeTask)
        model.cancel()
        await pending.value
        XCTAssertEqual(rig.engine.routeConfiguration.selectedOutputUID, "other")
        XCTAssertEqual(rig.output.current, "dac", "not moved")
        assertKept(rig)
        XCTAssertNil(model.message)
        rig.hold.releaseNow()
    }

    func testASecondPickWhileTheSetupOutputStepWaitsIsNotTaken() async throws {
        let rig = try silentRig()
        rig.product.profiles.saveCurrentSystemProfile(named: "Desk")
        let model = try setupModel(rig)
        model.chooseOutput(uid: "other")
        let pending = try XCTUnwrap(model.setupChangeTask)
        model.chooseOutput(uid: "dac")
        await pending.value
        XCTAssertNil(model.setupChangeTask)
        XCTAssertEqual(rig.engine.routeConfiguration.selectedOutputUID, "other")
        XCTAssertEqual(rig.output.current, "other")
        XCTAssertFalse(rig.tap.isOpen)
        XCTAssertNil(model.message)
    }

    func testARefusalWhileTheSetupOutputStepWaitsIsSaidAndChangesNothing() async throws {
        let rig = try silentRig()
        rig.product.profiles.saveCurrentSystemProfile(named: "Desk")
        rig.tap.startsOK = false
        let model = try setupModel(rig)
        model.chooseOutput(uid: "other")
        await model.setupChangeTask?.value
        XCTAssertEqual(model.message, SilentOutputChangeRefused.notSilenced.errorDescription)
        XCTAssertFalse(model.isChangingSetup)
        XCTAssertEqual(rig.engine.routeConfiguration.selectedOutputUID, "dac")
        XCTAssertEqual(rig.output.current, "dac")
    }

    private func setupModel(_ rig: Rig) throws -> SystemSetupFlowModel {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("E36-G71-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let microphone = RoomCorrectionCalibrationController(
            engine: rig.engine, inputCatalog: OfflineInputCatalog(devices: []),
            permissionClient: OfflinePermission(status: .authorized))
        let model = SystemSetupFlowModel(
            engine: rig.engine, profiles: rig.product.profiles, microphone: microphone,
            calibration: MultichannelCalibrationController(
                engine: rig.engine, profiles: rig.product.profiles, microphone: microphone,
                store: MultichannelCalibrationCampaignStore(rootDirectory: folder.appendingPathComponent("campaigns"))),
            sessions: SystemSetupSessionStore(directory: folder.appendingPathComponent("sessions")),
            roomProjectsDirectory: folder.appendingPathComponent("RoomCorrection"),
            abxDirectory: folder.appendingPathComponent("ABX"), abxSwitchHold: 0)
        model.outputGroupsEnabled = false
        return model
    }

    // MARK: What lands inside a silent pick (G68)

    func testSilencingTurnedOffDuringTheRaiseReleasesAndChangesNothing() async throws {
        let rig = try silentRig()
        let silence = try XCTUnwrap(rig.product.processingOffSilence)
        rig.tap.onStart = { silence.setSettingOn(false) }
        let error = await choose("other", rig)
        XCTAssertTrue(error?.contains("Silencing was turned off") == true, error ?? "no error")
        XCTAssertEqual(rig.engine.routeConfiguration.selectedOutputUID, "dac")
        XCTAssertEqual(rig.output.current, "dac")
        XCTAssertFalse(rig.tap.isOpen)
        XCTAssertNil(rig.hold.message)
    }

    func testSilencingTurnedOffWhileAppsStillFollowReportsThePick() async throws {
        let rig = try silentRig(appsFollow: .milliseconds(400))
        let silence = try XCTUnwrap(rig.product.processingOffSilence)
        rig.output.onSet = { _ in
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(100))
                silence.setSettingOn(false)
            }
        }
        let error = await choose("other", rig)
        XCTAssertNil(error)
        XCTAssertEqual(rig.engine.routeConfiguration.selectedOutputUID, "other")
        XCTAssertEqual(rig.output.current, "other")
        XCTAssertFalse(rig.tap.isOpen)
        XCTAssertNil(rig.hold.message)
    }

    func testAStartThatFailsDuringASilentPickGoesBackToThePreviousOutput() async throws {
        let rig = try silentRig()
        var pressed = false
        rig.duringStart = { [unowned rig] in
            guard !pressed else { return }
            pressed = true
            rig.failStartOn = ["other"]
            try? await rig.product.startProcessing()
        }
        let error = await choose("other", rig)
        XCTAssertTrue(pressed)
        XCTAssertNotNil(error)
        XCTAssertEqual(rig.engine.routeConfiguration.selectedOutputUID, "dac", error ?? "")
        XCTAssertEqual(rig.output.current, "dac", error ?? "")
        XCTAssertNotEqual(rig.engine.lifecycleState, .failed, error ?? "")
    }

    func testAMeasurementThatTakesTheDeviceDuringASilentPickLetsNothingOut() async throws {
        let rig = try silentRig()
        rig.duringStart = { [unowned rig] in rig.engine.transport.processingOffDeviceTaken?(true) }
        _ = await choose("other", rig)
        XCTAssertTrue(rig.tap.isOpen || rig.output.current == rig.engine.routeConfiguration.selectedOutputUID)
        rig.duringStart = nil
        rig.engine.transport.processingOffDeviceTaken?(false)
    }

    // MARK: At launch (G67)

    private func noted(_ rig: Rig) -> String? {
        rig.hold.noteLaunch()
        return rig.hold.launchNote
    }

    func testAtLaunchAnotherMacOutputIsSaidAndNothingIsMoved() async throws {
        let rig = try silentRig()
        rig.output.current = "other"
        let note = try XCTUnwrap(noted(rig))
        XCTAssertTrue(note.contains("Headphones") && note.contains("Desk DAC"), note)
        XCTAssertEqual(rig.output.current, "other", "nothing is moved")
        XCTAssertFalse(rig.tap.isOpen)
        XCTAssertEqual(rig.log, [])
        rig.hold.dismissLaunchNote()
        XCTAssertNil(rig.hold.launchNote)
        XCTAssertNotNil(noted(rig))
        rig.output.current = "dac"
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(rig.hold.launchNote, "it goes once the outputs match")
    }

    func testTheLaunchNoteIsNotShownWhereItDoesNotApply() async throws {
        let rig = try silentRig()
        XCTAssertNil(noted(rig), "the outputs match")
        rig.output.current = "other"
        rig.followsMacOS = true
        XCTAssertNil(noted(rig), "following macOS")
        rig.followsMacOS = false
        rig.output.current = N60_VD_DEVICE_UID
        XCTAssertNil(noted(rig), "the driver is the Mac's output")
        rig.output.current = "other"
        XCTAssertNotNil(noted(rig))
        _ = await choose("other", rig)
        XCTAssertNil(rig.hold.launchNote, "a pick")
        rig.output.current = "dac"
        try XCTUnwrap(rig.product.processingOffSilence).setSettingOn(false)
        XCTAssertNil(noted(rig), "silencing is off")
    }

    func testTheProductSaysItAtTheEndOfLaunch() async throws {
        let rig = try silentRig()
        rig.output.current = "other"
        rig.product.startsSilentAtLaunch = true
        await rig.product.startAtLaunch()
        XCTAssertNotNil(rig.hold.launchNote)
        XCTAssertEqual(rig.output.current, "other")
    }

    func testTheHoldingTapIsOneGlobalMutingTapAndAFailedOneLeavesNothing() throws {
        let description = CoreAudioHoldingTap.tapSpec(excluding: 7).makeDescription()
        XCTAssertTrue(description.isPrivate)
        XCTAssertTrue(description.isExclusive, "everything but the processes listed")
        XCTAssertEqual(description.processes, [7])
        XCTAssertNil(description.deviceUID)
        XCTAssertEqual(description.muteBehavior, .mutedWhenTapped)

        let hal = CaptureSourceTests.FakeHAL()
        hal.aggregateStatus = -1
        let tap = CoreAudioHoldingTap(store: hal)
        XCTAssertFalse(tap.start())
        XCTAssertEqual(hal.calls, ["createTap", "createAggregate", "destroyTap 101"])
        XCTAssertEqual(tap.runCount, 0)
        tap.close()
        XCTAssertEqual(hal.calls.count, 3)
    }
}
