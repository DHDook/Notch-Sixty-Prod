import os
import CoreAudio
import XCTest
@testable import NotchSixty

/// E36 S13 (design note 14): what separate drivers change about giving the driver up. The production coordinator, input
/// model and Quit question run over a fake plug-in and a fake Mac output, so nothing on this Mac is changed.
@MainActor
final class SeparateDriverOutputTests: XCTestCase {
    private typealias Fakes = DriverInputCoordinatorTests
    private let virtual = N60_VD_DEVICE_UID

    private final class Rig {
        let plug = DriverInputCoordinatorTests.Plug(), output = DriverInputCoordinatorTests.FakeOutput()
        let store = DriverInputCoordinatorTests.FakeStore()
        var sources: [AudioInputPath] = []
        var captureFailure: String?, ringFailure: String?
        var playbackFailed = false
        var notes: [String] = []
        var holds = 0, droppedRestarts = 0
        var separate: Set<String> = ["dac.uid"], crossover: Set<String> = ["dac.uid"]
        var connected: [AudioOutputDevice] = []
        private(set) var coordinator: DriverInputCoordinator!

        @MainActor
        init() {
            let lease = DriverLeaseWriter(
                access: plug, scheduler: VirtualDeviceDriverTests.ManualScheduler(), sessionToken: 3)
            let driver = DriverStatusModel(discovery: DriverDiscovery(access: plug), lease: lease)
            var failure: String?
            let hooks = InputSwitchHooks(
                applySource: { [unowned self] in
                    sources.append($0)
                    failure = $0 == .virtualDriver ? ringFailure : captureFailure
                },
                applyFailure: { failure },
                playbackFailed: { [unowned self] in playbackFailed },
                announce: { [unowned self] in notes.append($0) },
                dropOwedRestart: { [unowned self] in droppedRestarts += 1 })
            coordinator = DriverInputCoordinator(driver: driver, output: output, store: store, hooks: hooks)
            coordinator.separateDrivers = SeparateDriverHooks(
                uids: { [unowned self] in separate }, crossoverUIDs: { [unowned self] in crossover },
                outputs: { [unowned self] in connected }, holdMac: { [unowned self] in holds += 1 })
        }

        @MainActor
        func engage() {
            coordinator.switchTo(.virtualDriver)
            sources.removeAll()
            output.log.removeAll()
        }
    }

    private static func device(_ uid: String, _ transport: OutputTransportKind = .usb) -> AudioOutputDevice {
        AudioOutputDevice(
            deviceID: 9, uid: uid, name: uid, nominalSampleRate: 48_000,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 48_000, maximum: 48_000)], outputChannelCount: 2,
            transport: transport)
    }

    private static let dac = device("dac.uid"), usb = device("usb.uid"), speakers = device("builtin.uid", .builtIn)

    // MARK: The output chosen on Quit and on driver off

    func testQuitAndDriverOffGiveTheMacASafeOutput() {
        let cases: [(String, [AudioOutputDevice], String?, Set<String>, String)] = [
            ("the previous output when it is safe", [Self.dac, Self.usb, Self.speakers], "usb.uid", ["dac.uid"], "usb.uid"),
            ("the built-in speakers", [Self.dac, Self.usb, Self.speakers], nil, ["dac.uid"], "builtin.uid"),
            ("another output", [Self.dac, Self.usb], nil, ["dac.uid"], "usb.uid"),
            ("never one with a crossover", [Self.dac, Self.speakers, Self.usb], nil, ["dac.uid", "builtin.uid"], "usb.uid"),
        ]
        for (name, connected, previous, crossover, expected) in cases {
            for quit in [true, false] {
                let rig = Rig()
                rig.connected = connected
                rig.crossover = crossover
                rig.engage()
                if let previous { rig.store.previousOutputUID = previous }
                XCTAssertNil(rig.coordinator.noSafeOutputWarning, name)
                if quit { rig.coordinator.shutdownForTermination() } else { rig.coordinator.switchTo(.processTap) }
                XCTAssertEqual(rig.output.current, expected, "\(name), quit \(quit)")
                XCTAssertFalse(rig.output.log.contains("set:dac.uid"), "\(name), quit \(quit): \(rig.output.log)")
                XCTAssertEqual(rig.holds, 0, name)
                XCTAssertNil(rig.coordinator.noSafeOutputWarning, name)
            }
        }
    }

    func testWithNoSafeOutputQuitAsksFirstAndNeverPicksTheSpeakers() throws {
        let rig = Rig()
        rig.connected = [Self.dac]
        rig.engage()
        XCTAssertEqual(rig.coordinator.noSafeOutputWarning, DriverInputCoordinator.noSafeOutputMessage)

        let model = AudioInputPathModel(
            probe: { .notInstalled }, downloadURL: nil, openURL: { _ in }, coordinator: rig.coordinator)
        let saved = (QuitVolumeWarning.engine, QuitVolumeWarning.inputPath, QuitVolumeWarning.askUnsafeOutput)
        defer { (QuitVolumeWarning.engine, QuitVolumeWarning.inputPath, QuitVolumeWarning.askUnsafeOutput) = saved }
        var asked: [String] = []
        var answer = false
        QuitVolumeWarning.engine = nil
        QuitVolumeWarning.inputPath = model
        QuitVolumeWarning.askUnsafeOutput = { asked.append($0); return answer }
        XCTAssertFalse(QuitVolumeWarning.mayQuit())
        answer = true
        XCTAssertTrue(QuitVolumeWarning.mayQuit())
        XCTAssertEqual(asked, Array(repeating: DriverInputCoordinator.noSafeOutputMessage, count: 2))
        XCTAssertEqual(rig.output.log, [], "asking changes nothing")

        // Logout and shutdown call no question; the termination itself still never picks the speakers' DAC.
        rig.coordinator.shutdownForTermination()
        XCTAssertFalse(rig.output.log.contains("set:dac.uid"), "\(rig.output.log)")
    }

    func testWithNoSafeOutputDriverOffAsksAndTheMacIsHeldWhenItTakesTheSpeakers() {
        let rig = Rig()
        rig.connected = [Self.dac]
        rig.captureFailure = "refused"
        let model = AudioInputPathModel(
            probe: { [plug = rig.plug] in plug.installed ? .installed(version: 1) : .notInstalled },
            downloadURL: nil, openURL: { _ in }, coordinator: rig.coordinator)
        model.select(.virtualDriver)
        XCTAssertEqual(model.selectedPath, .virtualDriver)
        rig.output.log.removeAll()
        var asked: [String] = []
        var answer = false
        model.confirmDriverOff = { asked.append($0); return answer }
        model.select(.processTap)
        XCTAssertEqual(asked, [DriverInputCoordinator.noSafeOutputMessage])
        XCTAssertEqual(model.selectedPath, .virtualDriver, "declined: the driver stays on")
        answer = true
        model.select(.processTap)
        XCTAssertEqual(model.selectedPath, .processTap)
        XCTAssertFalse(rig.output.log.contains("set:dac.uid"), "\(rig.output.log)")
        rig.output.current = "dac.uid"  // macOS picks for itself once the virtual device goes
        rig.coordinator.defaultOutputChanged()
        XCTAssertGreaterThan(rig.holds, 0)
    }

    func testFullRangeSpeakersKeepTheEarlierRules() {
        for quit in [true, false] {
            let rig = Rig()
            rig.separate = []
            rig.connected = [Self.dac, Self.speakers]
            rig.engage()
            XCTAssertNil(rig.coordinator.noSafeOutputWarning)
            if quit { rig.coordinator.shutdownForTermination() } else { rig.coordinator.switchTo(.processTap) }
            XCTAssertEqual(rig.output.current, "dac.uid", "the previous output, crossover or not")
            XCTAssertEqual(rig.holds, 0)
        }
    }

    func testQuitFromAGuardedMacAndAfterSafeLaunch() {
        let rig = Rig()
        rig.connected = [Self.dac, Self.speakers]
        rig.engage()
        rig.captureFailure = "refused"
        rig.output.current = "dac.uid"  // macOS picked the speakers' DAC before the app saw the loss
        rig.coordinator.defaultOutputChanged()
        XCTAssertGreaterThan(rig.holds, 0)
        XCTAssertNil(rig.coordinator.noSafeOutputWarning, "the speakers are there")
        rig.output.readsBeforeAnnounced = 3
        rig.coordinator.shutdownForTermination()
        XCTAssertEqual(rig.output.current, "builtin.uid", "moved before the hold is released")
        XCTAssertEqual(rig.output.defaultOutputUID(), "builtin.uid", "read back before the hold may close")


        // Safe Launch leaves the remembered driver alone: a Mac already on the drivers is held all the same.
        let safe = Rig()
        safe.connected = [Self.dac]
        safe.engage()
        safe.coordinator.shutdownForTermination()  // the choice is kept for the next launch
        XCTAssertTrue(safe.coordinator.remembersDriver)
        safe.output.current = "dac.uid"
        safe.holds = 0
        safe.coordinator.guardAfterSafeLaunch()
        XCTAssertGreaterThan(safe.holds, 0)

        // A safe output connected by Quit: the late-announced move is what the next launch compares with, so the
        // remembered driver choice is kept.
        safe.connected = [Self.dac, Self.speakers]
        safe.output.readsBeforeAnnounced = 1_000_000  // never announced within the wait
        safe.coordinator.shutdownForTermination()
        safe.output.announce()
        safe.coordinator.recoverAfterCrash()  // the next launch's first look
        XCTAssertTrue(safe.coordinator.remembersDriver)
    }

    /// E36 S14 (G89): an aggregate that is edited to take in the driver's DAC is reported, so it is silenced.
    func testAnEditedAggregateIsReportedAndThenCounted() async throws {
        let inside = OSAllocatedUnfairLock(initialState: ["usb.uid"])
        let aggregates = SeparateDriverAggregates()
        aggregates.read = { _ in inside.withLock { $0 } }
        var reports = 0
        aggregates.changed = { reports += 1 }
        let connected = [Self.dac, Self.device("multi.uid", .aggregate), Self.usb]
        XCTAssertEqual(aggregates.adding(to: ["dac.uid"], outputs: connected), ["dac.uid"])
        for _ in 0..<200 where reports == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(reports, 1)
        inside.withLock { $0 = ["usb.uid", "dac.uid"] }
        XCTAssertEqual(aggregates.adding(to: ["dac.uid"], outputs: connected), ["dac.uid", "multi.uid"])
    }

    func testAnAggregateMadeAgainUnderTheSameUIDIsListenedToAgain() async throws {
        let device = OSAllocatedUnfairLock(initialState: AudioDeviceID(10))
        let added = OSAllocatedUnfairLock(initialState: [AudioObjectID]())
        let listeners = AudioPropertyListeners(
            add: { object, _, _, _ in
                added.withLock { $0.append(object) }
                return noErr
            },
            remove: { _, _, _, _ in })
        let aggregates = SeparateDriverAggregates(watcher: AggregateMembersWatcher(
            listeners: listeners, aggregateID: { _ in device.withLock { $0 } }))
        aggregates.read = { _ in ["usb.uid"] }
        let connected = [Self.dac, Self.device("multi.uid", .aggregate), Self.usb]
        _ = aggregates.adding(to: ["dac.uid"], outputs: connected)
        for _ in 0..<200 where added.withLock({ $0.isEmpty }) { try await Task.sleep(for: .milliseconds(10)) }
        device.withLock { $0 = 11 }
        _ = aggregates.adding(to: ["dac.uid"], outputs: connected)
        for _ in 0..<200 where added.withLock({ $0.count }) < 2 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(added.withLock { $0 }, [10, 11])
    }

    func testAggregateAndVirtualOutputsAreNeverPickedWithSeparateDrivers() {
        let multi = Self.device("multi.uid", .aggregate), loop = Self.device("loop.uid", .virtual)
        let driver = Self.device(virtual, .virtual)
        let connected = [Self.dac, multi, loop, driver, Self.usb]
        let found = ActiveSpeakerFailsafe.includingOpaqueOutputs(["dac.uid"], outputs: connected)
        XCTAssertEqual(found, ["dac.uid", "multi.uid", "loop.uid"])
        XCTAssertEqual(ActiveSpeakerFailsafe.includingOpaqueOutputs([], outputs: connected), [], "full range")
        // E36 S14 (G89): an aggregate whose members are read and hold no driver DAC is an ordinary output again.
        for (members, listed) in [(["usb.uid"], false), (["usb.uid", "dac.uid"], true), (["loop.uid"], true), ([], true)] {
            let now = ActiveSpeakerFailsafe.includingOpaqueOutputs(["dac.uid"], outputs: connected) { _ in members }
            XCTAssertEqual(now.contains("multi.uid"), listed, "\(members)")
            XCTAssertTrue(now.contains("loop.uid"), "a virtual output is never read")
        }

        let rig = Rig()
        rig.connected = connected
        rig.separate = found
        rig.engage()
        rig.store.previousOutputUID = "multi.uid"
        rig.coordinator.shutdownForTermination()
        XCTAssertEqual(rig.output.current, "usb.uid")
    }

    // MARK: Losing the driver

    private static let losses: [(String, @MainActor (Rig) -> Void)] = [
        ("driver gone", { rig in
            rig.plug.installed = false
            rig.output.virtualDevicePresent = false
            rig.output.current = "dac.uid"
            rig.coordinator.reconcile()
        }),
        ("output moved to the speakers", { rig in
            rig.output.current = "dac.uid"
            rig.coordinator.defaultOutputChanged()
        }),
        ("playback failed", { rig in
            rig.playbackFailed = true
            rig.coordinator.reconcile()
        }),
    ]

    func testEveryLossOfTheDriverStopsAndSilencesSeparateDriversAndReturnsFullRangeToCapture() {
        for (name, lose) in Self.losses {
            for separate in [true, false] {
                let rig = Rig()
                rig.separate = separate ? ["dac.uid"] : []
                rig.connected = [Self.dac]  // nothing safe: macOS is left on, or takes, the speakers
                rig.engage()
                rig.captureFailure = separate ? "refused" : nil
                lose(rig)
                XCTAssertEqual(rig.coordinator.path, .processTap, name)
                XCTAssertEqual(rig.sources, [.processTap], name)
                XCTAssertFalse(rig.notes.isEmpty, name)
                guard separate else {
                    XCTAssertEqual(rig.holds, 0, "\(name): full range plays on capture")
                    XCTAssertEqual(rig.droppedRestarts, 0, name)
                    continue
                }
                XCTAssertEqual(rig.droppedRestarts, 1, "\(name): nothing starts it again")
                XCTAssertTrue(rig.coordinator.statusMessage?.contains("Processing is stopped") == true, name)
                // The fake leaves the output; where the Mac has not taken the speakers yet it does now.
                rig.output.current = "dac.uid"
                rig.coordinator.defaultOutputChanged()
                XCTAssertGreaterThan(rig.holds, 0, "\(name): the Mac is kept silent")
                rig.sources.removeAll()
                rig.coordinator.reconcile()
                XCTAssertEqual(rig.sources, [], "\(name): no later retry on capture")
            }
        }
    }

    func testAFailedTakeoverAndAMissingDriverAtLaunchHoldTheMacOnTheSpeakers() {
        for (name, arrange) in [
            ("takeover refused", { (rig: Rig) in rig.output.refuseSet = true }),
            ("driver missing", { (rig: Rig) in rig.plug.installed = false }),
        ] {
            let rig = Rig()
            rig.connected = [Self.dac]
            arrange(rig)
            rig.coordinator.switchTo(.virtualDriver)
            XCTAssertEqual(rig.sources, [], name)
            XCTAssertGreaterThan(rig.holds, 0, name)
            XCTAssertTrue(rig.coordinator.statusMessage?.contains("processing stays stopped") == true, name)
        }
        let launch = Rig()
        launch.plug.installed = false
        launch.coordinator.declineRemembered("Driver not installed.")
        XCTAssertGreaterThan(launch.holds, 0)
        XCTAssertTrue(launch.coordinator.statusMessage?.contains("processing is stopped") == true)

        let ring = Rig()
        ring.connected = [Self.dac, Self.speakers]
        ring.ringFailure = "no ring"
        ring.captureFailure = "refused"
        ring.coordinator.switchTo(.virtualDriver)
        XCTAssertEqual(ring.coordinator.path, .processTap)
        XCTAssertEqual(ring.output.current, "builtin.uid", "a safe output, not the speakers' DAC")
        XCTAssertEqual(ring.droppedRestarts, 1)
    }
}
