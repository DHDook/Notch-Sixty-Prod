import CoreAudio
import XCTest
@testable import NotchSixty

/// E36 S5: the switch, default-output takeover and restore, crash recovery and the no-fallback rule, on fakes.
/// The control plane has no sample-rate dependence (rates are S3), so these run once, not per rate.
@MainActor
final class DriverInputCoordinatorTests: XCTestCase {
    typealias Plug = VirtualDeviceDriverTests.FakePlugIn

    final class FakeOutput: SystemOutputControlling {
        var current: String? = "dac.uid"
        var log: [String] = []
        /// Shares the hooks' event list, so a test sees the order of output moves and engine steps.
        var events: LogBox?
        var onSet: ((String) -> Void)?
        var refuseSet = false
        /// Reports success but leaves the output where it was.
        var ignoreSet = false
        var absent: Set<String> = []
        var virtualDevicePresent = true
        func isDevicePresent(uid: String) -> Bool { !absent.contains(uid) && (uid != N60_VD_DEVICE_UID || virtualDevicePresent) }
        /// A move macOS announces late: the old output is still read this many times (G49).
        var readsBeforeAnnounced = 0
        private var stale: (uid: String?, reads: Int)?
        func announce() { stale = nil }
        func defaultOutputUID() -> String? {
            guard let old = stale else { return current }
            stale = old.reads > 1 ? (old.uid, old.reads - 1) : nil
            return old.uid
        }
        func setDefaultOutput(uid: String) -> Bool {
            log.append("set:\(uid)")
            events?.events.append("set:\(uid)")
            onSet?(uid)
            guard !refuseSet, !absent.contains(uid), isDevicePresent(uid: uid) else { return false }
            if !ignoreSet {
                if readsBeforeAnnounced > 0 { stale = (current, readsBeforeAnnounced) }
                current = uid
            }
            return true
        }
    }

    final class FakeStore: PreviousOutputStoring { var previousOutputUID: String? }

    private func make(_ plug: Plug, _ output: FakeOutput, _ store: FakeStore, log: LogBox)
        -> (DriverInputCoordinator, DriverLeaseWriter) {
        let lease = DriverLeaseWriter(access: plug, scheduler: VirtualDeviceDriverTests.ManualScheduler(), sessionToken: 3)
        let driver = DriverStatusModel(discovery: DriverDiscovery(access: plug), lease: lease)
        let hooks = InputSwitchHooks(
            fadeOut: { log.events.append("fadeOut") },
            applySource: { log.events.append("source:\($0.rawValue)") },
            fadeIn: { log.events.append("fadeIn") })
        return (DriverInputCoordinator(driver: driver, output: output, store: store, hooks: hooks), lease)
    }

    final class LogBox { var events: [String] = [] }

    func testSwitchToDriverFadesOutThenTakesOverThenChangesSource() {
        let plug = Plug(), output = FakeOutput(), store = FakeStore(), log = LogBox()
        let (c, lease) = make(plug, output, store, log: log)
        XCTAssertEqual(c.switchTo(.virtualDriver), .virtualDriver)
        XCTAssertEqual(log.events, ["fadeOut", "source:virtualDriver", "fadeIn"])
        XCTAssertEqual(output.current, N60_VD_DEVICE_UID)
        XCTAssertEqual(store.previousOutputUID, "dac.uid")
        XCTAssertTrue(lease.isActive)
        XCTAssertEqual(c.lifecycle.state, .running)
    }

    func testSwitchAwayRestoresOutputBeforeReleasingLease() {
        let plug = Plug(), output = FakeOutput(), store = FakeStore(), log = LogBox()
        let (c, lease) = make(plug, output, store, log: log)
        c.switchTo(.virtualDriver)
        log.events.removeAll()
        let leasesBefore = plug.leases.count
        XCTAssertEqual(c.switchTo(.processTap), .processTap)
        XCTAssertEqual(output.current, "dac.uid")
        XCTAssertNil(store.previousOutputUID)
        XCTAssertFalse(lease.isActive)
        XCTAssertEqual(plug.leases.count, leasesBefore + 1)
        XCTAssertEqual(plug.leases.last?.validMs, 0, "lease released")
        XCTAssertEqual(log.events, ["fadeOut", "source:processTap", "fadeIn"])
        XCTAssertEqual(output.log.last, "set:dac.uid")
    }

    func testQuitRestoresOutputThenReleasesLease() {
        let plug = Plug(), output = FakeOutput(), store = FakeStore(), log = LogBox()
        let (c, lease) = make(plug, output, store, log: log)
        c.switchTo(.virtualDriver)
        c.shutdownForTermination()
        XCTAssertEqual(output.current, "dac.uid")
        XCTAssertNil(store.previousOutputUID)
        XCTAssertFalse(lease.isActive)
        XCTAssertEqual(plug.leases.last?.validMs, 0)
        // A notification still queued when Quit ran starts nothing.
        log.events.removeAll()
        c.defaultOutputChanged()
        c.reconcile()
        XCTAssertTrue(log.events.isEmpty)
        XCTAssertEqual(output.current, "dac.uid")
    }

    func testNextLaunchAfterCrashRestoresPreviousOutput() {
        let plug = Plug(), output = FakeOutput(), store = FakeStore(), log = LogBox()
        store.previousOutputUID = "dac.uid"
        output.current = N60_VD_DEVICE_UID
        let (c, _) = make(plug, output, store, log: log)
        c.recoverAfterCrash()
        XCTAssertEqual(output.current, "dac.uid")
        XCTAssertNil(store.previousOutputUID)
    }

    func testCrashRecoveryKeepsARealOutputMacOSAlreadyChose() {
        let plug = Plug(), output = FakeOutput(), store = FakeStore(), log = LogBox()
        store.previousOutputUID = "dac.uid"
        output.current = "builtin.uid"
        let (c, _) = make(plug, output, store, log: log)
        c.recoverAfterCrash()
        XCTAssertEqual(output.current, "builtin.uid")
        XCTAssertNil(store.previousOutputUID)
        XCTAssertTrue(output.log.isEmpty)
    }

    func testMissingDriverWaitsAndNeverFallsBackOrTouchesOutput() {
        let plug = Plug(), output = FakeOutput(), store = FakeStore(), log = LogBox()
        plug.installed = false
        let (c, _) = make(plug, output, store, log: log)
        XCTAssertEqual(c.switchTo(.virtualDriver), .virtualDriver, "the choice stands; no tap fallback")
        XCTAssertEqual(c.lifecycle.state, .waitingForInputDevice)
        XCTAssertFalse(log.events.contains("source:processTap"))
        XCTAssertFalse(log.events.contains("source:virtualDriver"))
        XCTAssertTrue(output.log.isEmpty)
        XCTAssertNotNil(c.statusMessage)
    }

    func testUnknownVersionAndRefusedLeaseNeverFallBack() {
        for configure in [{ (p: Plug) in p.version = 99 }, { (p: Plug) in p.leaseWriteStatus = -1 }] {
            let plug = Plug(), output = FakeOutput(), store = FakeStore(), log = LogBox()
            configure(plug)
            let (c, lease) = make(plug, output, store, log: log)
            c.switchTo(.virtualDriver)
            XCTAssertEqual(c.lifecycle.state, .waitingForInputDevice)
            XCTAssertEqual(c.path, .virtualDriver)
            XCTAssertFalse(lease.isActive)
            XCTAssertEqual(output.current, "dac.uid")
        }
    }

    func testRefusedTakeoverReleasesLeaseAndWaits() {
        let plug = Plug(), output = FakeOutput(), store = FakeStore(), log = LogBox()
        output.refuseSet = true
        let (c, lease) = make(plug, output, store, log: log)
        c.switchTo(.virtualDriver)
        XCTAssertEqual(c.lifecycle.state, .waitingForInputDevice)
        XCTAssertFalse(lease.isActive)
        XCTAssertEqual(output.current, "dac.uid")
    }

    func testTapPathIsUntouchedByPollingAndDefaultStaysTap() {
        let plug = Plug(), output = FakeOutput(), store = FakeStore(), log = LogBox()
        let (c, lease) = make(plug, output, store, log: log)
        c.reconcile()
        XCTAssertEqual(c.path, .processTap)
        XCTAssertTrue(log.events.isEmpty)
        XCTAssertTrue(plug.leases.isEmpty)
        XCTAssertFalse(lease.isActive)
    }

    func testModelSwitchGoesThroughCoordinator() {
        let plug = Plug(), output = FakeOutput(), store = FakeStore(), log = LogBox()
        let (c, _) = make(plug, output, store, log: log)
        let model = AudioInputPathModel(probe: { c.status }, downloadURL: nil, openURL: { _ in }, coordinator: c)
        model.select(.virtualDriver)
        XCTAssertEqual(model.selectedPath, .virtualDriver)
        XCTAssertEqual(output.current, N60_VD_DEVICE_UID)
        model.select(.processTap)
        XCTAssertEqual(model.selectedPath, .processTap)
        XCTAssertEqual(output.current, "dac.uid")
        XCTAssertNil(model.waitingMessage)
    }

    // MARK: Never an unmuted gap (the DAC may only be the default output while the tap session mutes it)

    func testAFailedEngineTurnsTheDriverOffWithTheTapStartedBeforeTheOutputReturns() {
        let rig = Rig()
        rig.engage()
        rig.coordinator.reconcile()
        XCTAssertTrue(rig.log.events.isEmpty)
        rig.playbackFailed = true
        rig.coordinator.reconcile()
        XCTAssertEqual(rig.log.events, ["fadeOut", "source:processTap", "fadeIn", "set:dac.uid"])
        XCTAssertEqual(rig.notes, [DriverInputCoordinator.playbackFailedMessage])
        XCTAssertFalse(rig.lease.isActive)
        rig.log.events.removeAll()
        rig.coordinator.reconcile()
        XCTAssertTrue(rig.log.events.isEmpty, "never re-engages by itself")
    }

    func testAFailedEngineIsNotActedOnWhileTheTakeoverIsUnfinished() {
        let rig = Rig()
        rig.playbackFailed = true  // the tap session beside the waiting switch is not the driver's to judge
        rig.output.refuseSet = true
        rig.coordinator.switchTo(.virtualDriver)
        rig.coordinator.reconcile()
        XCTAssertEqual(rig.coordinator.path, .virtualDriver)
        XCTAssertEqual(rig.coordinator.lifecycle.state, .waitingForInputDevice)
        XCTAssertTrue(rig.notes.isEmpty)
    }

    /// Hooks with settable failures, sharing one event list with the output.
    final class Rig {
        let plug = Plug(), output = FakeOutput(), store = FakeStore(), log = LogBox()
        var preflightFailure: String?
        var startFailure: String?
        var ringFailure: String?
        var playbackFailed = false
        var notes: [String] = []
        private(set) var coordinator: DriverInputCoordinator!
        let lease: DriverLeaseWriter

        @MainActor
        init() {
            output.events = log
            lease = DriverLeaseWriter(access: plug, scheduler: VirtualDeviceDriverTests.ManualScheduler(), sessionToken: 3)
            let driver = DriverStatusModel(discovery: DriverDiscovery(access: plug), lease: lease)
            var failure: String?
            let hooks = InputSwitchHooks(
                fadeOut: { [log] in log.events.append("fadeOut") },
                applySource: { [log, unowned self] in
                    log.events.append("source:\($0.rawValue)")
                    failure = $0 == .virtualDriver ? ringFailure : startFailure
                },
                fadeIn: { [log] in log.events.append("fadeIn") },
                applyFailure: { failure },
                preflight: { [unowned self] in preflightFailure },
                playbackFailed: { [unowned self] in playbackFailed },
                announce: { [unowned self] in notes.append($0) })
            coordinator = DriverInputCoordinator(driver: driver, output: output, store: store, hooks: hooks)
        }

        /// The driver path, running, with the lists emptied.
        @MainActor
        func engage() {
            coordinator.switchTo(.virtualDriver)
            log.events.removeAll()
            output.log.removeAll()
        }
    }

    private let virtual = N60_VD_DEVICE_UID

    func testTheOutputMovesBeforeTheTapSessionStopsAndReturnsOnlyAfterItStarts() {
        let rig = Rig()
        rig.coordinator.switchTo(.virtualDriver)
        XCTAssertEqual(rig.log.events, ["set:\(virtual)", "fadeOut", "source:virtualDriver", "fadeIn"])
        rig.log.events.removeAll()
        rig.coordinator.switchTo(.processTap)
        XCTAssertEqual(rig.log.events, ["fadeOut", "source:processTap", "fadeIn", "set:dac.uid"])
        XCTAssertFalse(rig.lease.isActive)
    }

    func testADriverThatCannotBeEngagedLeavesTheTapSessionRunning() {
        let failures: [(String, (Rig) -> Void)] = [
            ("lease refused", { $0.plug.leaseWriteStatus = kAudioHardwareUnspecifiedError }),
            ("driver missing", { $0.plug.installed = false }),
            ("source not ready", { $0.preflightFailure = "Not ready." }),
            ("output refused", { $0.output.refuseSet = true }),
        ]
        for (name, arrange) in failures {
            let rig = Rig()
            arrange(rig)
            XCTAssertEqual(rig.coordinator.switchTo(.virtualDriver), .virtualDriver, "\(name): the choice stands")
            rig.coordinator.reconcile()
            XCTAssertEqual(rig.coordinator.lifecycle.state, .waitingForInputDevice, name)
            XCTAssertFalse(rig.log.events.contains { $0 == "fadeOut" || $0.hasPrefix("source:") }, "\(name): \(rig.log.events)")
            XCTAssertEqual(rig.output.current, "dac.uid", name)
            XCTAssertNil(rig.store.previousOutputUID, name)
            XCTAssertFalse(rig.lease.isActive, name)
            XCTAssertNotNil(rig.coordinator.statusMessage, name)

            // Turning the switch off again touches neither the engine nor the output.
            rig.log.events.removeAll()
            rig.coordinator.switchTo(.processTap)
            XCTAssertTrue(rig.log.events.isEmpty, "\(name): \(rig.log.events)")
            XCTAssertNil(rig.coordinator.statusMessage, name)
        }
    }

    func testTheDriverEngagesLaterAndOnlyThenStopsTheTapSession() {
        let rig = Rig()
        rig.output.refuseSet = true
        rig.coordinator.switchTo(.virtualDriver)
        rig.log.events.removeAll()
        rig.output.refuseSet = false
        rig.coordinator.reconcile()
        XCTAssertEqual(rig.log.events, ["set:\(virtual)", "fadeOut", "source:virtualDriver", "fadeIn"])
        XCTAssertEqual(rig.coordinator.lifecycle.state, .running)
    }

    func testARingSessionThatFailsToStartTurnsTheDriverOffAndReturnsToTheTap() {
        let rig = Rig()
        rig.ringFailure = "no ring"
        XCTAssertEqual(rig.coordinator.switchTo(.virtualDriver), .processTap)
        XCTAssertEqual(rig.log.events, ["set:\(virtual)", "fadeOut", "source:virtualDriver", "fadeOut", "source:processTap",
                                        "fadeIn", "set:dac.uid"])
        XCTAssertFalse(rig.lease.isActive)
        XCTAssertEqual(rig.coordinator.lifecycle.state, .running)
        XCTAssertTrue(rig.coordinator.statusMessage?.contains("could not start: no ring") == true)
        XCTAssertEqual(rig.notes, [rig.coordinator.statusMessage ?? ""])
        rig.log.events.removeAll()
        rig.coordinator.reconcile()
        XCTAssertTrue(rig.log.events.isEmpty, "never re-engages by itself")
    }

    func testATapSessionThatFailsToStartKeepsTheOutputOnTheVirtualDeviceUntilItDoes() {
        let rig = Rig()
        rig.engage()
        rig.startFailure = "no permission"
        XCTAssertEqual(rig.coordinator.switchTo(.processTap), .processTap)
        XCTAssertEqual(rig.coordinator.lifecycle.state, .waitingForInputDevice)
        XCTAssertEqual(rig.output.current, virtual, "other apps stay silent rather than direct to the DAC")
        XCTAssertTrue(rig.lease.isActive)
        XCTAssertTrue(rig.coordinator.statusMessage?.contains("no permission") == true)

        rig.coordinator.reconcile()
        XCTAssertEqual(rig.output.current, virtual)
        rig.coordinator.recoverAfterCrash()
        XCTAssertEqual(rig.output.current, virtual, "not a crashed run's leftover")

        rig.startFailure = nil
        rig.coordinator.reconcile()
        XCTAssertEqual(rig.output.current, "dac.uid")
        XCTAssertFalse(rig.lease.isActive)
        XCTAssertNil(rig.store.previousOutputUID)
        XCTAssertNil(rig.coordinator.statusMessage)
        XCTAssertEqual(rig.coordinator.lifecycle.state, .running)
        rig.log.events.removeAll()
        rig.coordinator.reconcile()
        XCTAssertTrue(rig.log.events.isEmpty, "nothing left to retry")
    }

    func testQuitWhileTheTapSessionIsStillPendingRestoresTheOutput() {
        let rig = Rig()
        rig.engage()
        rig.startFailure = "no permission"
        rig.coordinator.switchTo(.processTap)
        rig.coordinator.shutdownForTermination()
        XCTAssertEqual(rig.output.current, "dac.uid")
        XCTAssertFalse(rig.lease.isActive)
    }

    func testBackToTheDriverFromAPendingTapSessionDoesNotFadeAgain() {
        let rig = Rig()
        rig.engage()
        rig.startFailure = "no permission"
        rig.coordinator.switchTo(.processTap)
        rig.log.events.removeAll()
        rig.coordinator.switchTo(.virtualDriver)
        XCTAssertEqual(rig.log.events, ["source:processTap", "source:virtualDriver", "fadeIn"],
                       "one more try at the tap, then the switcher keeps its pending retry")
        XCTAssertEqual(rig.coordinator.lifecycle.state, .running)
        XCTAssertEqual(rig.store.previousOutputUID, "dac.uid")
    }

    func testATapSessionStartedSinceTheLastPollIsFadedOutBeforeTheDriver() {
        let rig = Rig()
        rig.engage()
        rig.startFailure = "no permission"
        rig.coordinator.switchTo(.processTap)
        rig.startFailure = nil
        rig.log.events.removeAll()
        rig.coordinator.switchTo(.virtualDriver)
        XCTAssertEqual(rig.log.events, ["source:processTap", "fadeIn", "set:dac.uid",
                                        "set:\(virtual)", "fadeOut", "source:virtualDriver", "fadeIn"])
        XCTAssertEqual(rig.coordinator.lifecycle.state, .running)
    }

    /// G49: macOS accepting the takeover is not enough; the tap session mutes the DAC until it is read back.
    func testATakeoverNotYetReadBackKeepsTheTapSession() {
        for viaListener in [true, false] {
            let rig = Rig()
            rig.output.ignoreSet = true
            rig.coordinator.switchTo(.virtualDriver)
            rig.coordinator.reconcile()
            rig.coordinator.reconcile()
            rig.coordinator.defaultOutputChanged()
            XCTAssertEqual(rig.coordinator.path, .virtualDriver)
            XCTAssertEqual(rig.coordinator.lifecycle.state, .waitingForInputDevice)
            XCTAssertTrue(rig.lease.isActive, "the virtual device stays for macOS to switch to")
            XCTAssertFalse(rig.log.events.contains { $0 == "fadeOut" || $0.hasPrefix("source:") }, "\(rig.log.events)")

            // It is announced later: only now does the tap stop.
            rig.log.events.removeAll()
            rig.output.current = virtual
            if viaListener { rig.coordinator.defaultOutputChanged() } else { rig.coordinator.reconcile() }
            XCTAssertEqual(rig.log.events, ["fadeOut", "source:virtualDriver", "fadeIn"])
            XCTAssertEqual(rig.coordinator.lifecycle.state, .running)
            XCTAssertNil(rig.coordinator.statusMessage)
        }
    }

    /// G49: given up on, or overtaken by the user's pick, while still waiting: the tap never stops.
    func testAPendingTakeoverThatIsAbandonedLeavesTheTapSessionAlone() {
        for picked in ["headphones.uid", nil] {
            let rig = Rig()
            rig.output.ignoreSet = true
            rig.coordinator.switchTo(.virtualDriver)
            if let picked {
                rig.output.current = picked
                rig.coordinator.defaultOutputChanged()
            } else {
                rig.coordinator.switchTo(.processTap)
            }
            XCTAssertEqual(rig.coordinator.path, .processTap)
            XCTAssertEqual(rig.output.current, picked ?? "dac.uid")
            XCTAssertNil(rig.store.previousOutputUID)
            XCTAssertFalse(rig.lease.isActive)
            XCTAssertFalse(rig.log.events.contains { $0 == "fadeOut" || $0.hasPrefix("source:") }, "\(rig.log.events)")
        }
    }

    /// G49: macOS is asked once, so a pick made meanwhile (here the DAC, the output at the choice) is never taken back;
    /// a takeover still unread after the poll limit turns the driver off with the tap still running.
    func testAnUnreadTakeoverIsAskedOnceThenGivenUp() {
        let rig = Rig()
        rig.output.ignoreSet = true
        rig.coordinator.switchTo(.virtualDriver)
        for _ in 1..<DriverInputCoordinator.takeoverPollLimit { rig.coordinator.reconcile() }
        XCTAssertEqual(rig.coordinator.lifecycle.state, .waitingForInputDevice)
        rig.coordinator.reconcile()
        XCTAssertEqual(rig.coordinator.path, .processTap)
        XCTAssertEqual(rig.output.log.count, 1, "\(rig.output.log)")
        XCTAssertEqual(rig.output.current, "dac.uid")
        XCTAssertFalse(rig.lease.isActive)
        XCTAssertNotNil(rig.coordinator.statusMessage)
        XCTAssertFalse(rig.log.events.contains { $0 == "fadeOut" || $0.hasPrefix("source:") }, "\(rig.log.events)")
    }

    /// With no tap session to keep, a takeover never read back still turns the driver off.
    func testATakeoverThatNeverReadsBackWithNoTapSessionTurnsTheDriverOff() {
        let rig = Rig()
        rig.engage()
        rig.startFailure = "no permission"
        rig.output.current = "dac.uid"
        rig.coordinator.defaultOutputChanged()
        rig.output.ignoreSet = true
        rig.coordinator.switchTo(.virtualDriver)
        rig.coordinator.reconcile()
        rig.coordinator.reconcile()
        XCTAssertEqual(rig.coordinator.path, .processTap)
        XCTAssertEqual(rig.output.current, "dac.uid")
        XCTAssertFalse(rig.lease.isActive)
    }

    // MARK: The output moved away by the user or macOS (owner ruling, 27 Dec 2026)

    func testMovingTheOutputAwayTurnsTheDriverOffAndLeavesThePickedOutputAlone() {
        for picked in ["dac.uid", "headphones.uid"] {
            for viaListener in [true, false] {
                let rig = Rig()
                rig.engage()
                rig.output.current = picked
                if viaListener { rig.coordinator.defaultOutputChanged() } else { rig.coordinator.reconcile() }
                XCTAssertEqual(rig.coordinator.path, .processTap, picked)
                XCTAssertEqual(rig.output.current, picked)
                XCTAssertTrue(rig.output.log.isEmpty, "never sets an output: \(rig.output.log)")
                XCTAssertNil(rig.store.previousOutputUID)
                XCTAssertFalse(rig.lease.isActive)
                XCTAssertEqual(rig.log.events, ["fadeOut", "source:processTap", "fadeIn"])
                XCTAssertEqual(rig.coordinator.statusMessage, DriverInputCoordinator.outputChangedMessage)
                XCTAssertEqual(rig.notes, [DriverInputCoordinator.outputChangedMessage])
                XCTAssertEqual(rig.coordinator.lifecycle.state, .running)
                rig.coordinator.reconcile()
                rig.coordinator.defaultOutputChanged()
                XCTAssertEqual(rig.coordinator.path, .processTap, "it never takes the output back")
                XCTAssertEqual(rig.output.current, picked)
            }
        }
    }

    func testAnUnreadableOutputAndTheAppsOwnChangesDoNotTurnTheDriverOff() {
        let rig = Rig()
        rig.coordinator.switchTo(.virtualDriver)
        rig.coordinator.defaultOutputChanged()
        XCTAssertEqual(rig.coordinator.path, .virtualDriver, "its own takeover")
        rig.output.current = nil
        rig.coordinator.defaultOutputChanged()
        rig.coordinator.reconcile()
        XCTAssertEqual(rig.coordinator.path, .virtualDriver, "unreadable is not a change")
        rig.output.current = virtual
        rig.coordinator.switchTo(.processTap)
        rig.coordinator.defaultOutputChanged()
        XCTAssertNil(rig.coordinator.statusMessage, "its own restore")
        rig.coordinator.switchTo(.virtualDriver)
        rig.coordinator.defaultOutputChanged()
        XCTAssertEqual(rig.coordinator.path, .virtualDriver)
        XCTAssertTrue(rig.notes.isEmpty)
    }

    func testAVanishedVirtualDeviceTurnsTheDriverOffAndNeverReengages() {
        let vanishings: [(String, (Rig) -> Void)] = [
            ("driver gone", { $0.plug.installed = false }),
            ("device unlisted, output still reading it", { $0.output.virtualDevicePresent = false }),
            ("device unlisted, macOS moved", { $0.output.virtualDevicePresent = false; $0.output.current = "builtin.uid" }),
            ("output unreadable and device unlisted", { $0.output.virtualDevicePresent = false; $0.output.current = nil }),
            ("republished before it was seen missing", { $0.output.current = "builtin.uid" }),
        ]
        for (name, vanish) in vanishings {
            let rig = Rig()
            rig.engage()
            vanish(rig)
            let left = rig.output.current
            rig.coordinator.reconcile()
            XCTAssertEqual(rig.coordinator.path, .processTap, name)
            XCTAssertEqual(rig.coordinator.lifecycle.state, .running, name)
            XCTAssertEqual(rig.log.events.filter { !$0.hasPrefix("set:") }, ["fadeOut", "source:processTap", "fadeIn"], name)
            XCTAssertEqual(rig.coordinator.statusMessage, DriverInputCoordinator.outputChangedMessage, name)
            XCTAssertNil(rig.store.previousOutputUID, name)
            if left == "builtin.uid" { XCTAssertTrue(rig.output.log.isEmpty, "\(name): \(rig.output.log)") }

            // It comes back: nothing is re-engaged or taken back.
            rig.plug.installed = true
            rig.output.virtualDevicePresent = true
            let output = rig.output.current
            rig.log.events.removeAll()
            rig.coordinator.reconcile()
            rig.coordinator.defaultOutputChanged()
            XCTAssertEqual(rig.coordinator.path, .processTap, name)
            XCTAssertEqual(rig.output.current, output, name)
            XCTAssertTrue(rig.log.events.isEmpty, name)
        }
    }

    func testAnOutputPickedWhileWaitingIsNotOverriddenByALaterEngage() {
        for viaListener in [true, false] {
            let rig = Rig()
            rig.plug.installed = false
            rig.coordinator.switchTo(.virtualDriver)
            rig.output.current = nil
            rig.coordinator.reconcile()
            XCTAssertEqual(rig.coordinator.path, .virtualDriver, "unreadable is not a pick")
            rig.output.current = "headphones.uid"
            rig.plug.installed = true
            if viaListener { rig.coordinator.defaultOutputChanged() } else { rig.coordinator.reconcile() }
            XCTAssertEqual(rig.coordinator.path, .processTap)
            XCTAssertEqual(rig.output.current, "headphones.uid")
            XCTAssertTrue(rig.output.log.isEmpty, "\(rig.output.log)")
            XCTAssertFalse(rig.log.events.contains { $0 == "fadeOut" || $0.hasPrefix("source:") }, "the tap never stopped")
            XCTAssertEqual(rig.coordinator.statusMessage, DriverInputCoordinator.outputChangedMessage)
        }
    }

    func testATapSessionFailingAfterTheOutputMovedReleasesAndKeepsRetrying() {
        let rig = Rig()
        rig.engage()
        rig.startFailure = "no permission"
        rig.output.current = "builtin.uid"
        rig.coordinator.defaultOutputChanged()
        XCTAssertFalse(rig.lease.isActive)
        XCTAssertEqual(rig.output.current, "builtin.uid")
        XCTAssertTrue(rig.coordinator.statusMessage?.hasPrefix(DriverInputCoordinator.outputChangedMessage) == true)
        XCTAssertTrue(rig.coordinator.statusMessage?.contains("no permission") == true)
        rig.startFailure = nil
        rig.log.events.removeAll()
        rig.coordinator.reconcile()
        XCTAssertEqual(rig.log.events, ["source:processTap", "fadeIn"])
        XCTAssertEqual(rig.coordinator.statusMessage, DriverInputCoordinator.outputChangedMessage)
        XCTAssertTrue(rig.output.log.isEmpty)
    }

    func testTheModelShowsTheDriverOffAfterTheOutputChanged() {
        let rig = Rig()
        let coordinator: DriverInputCoordinator = rig.coordinator
        let model = AudioInputPathModel(probe: { coordinator.status }, downloadURL: nil, openURL: { _ in }, coordinator: coordinator)
        var activity = 0
        model.onPathActivity = { activity += 1 }
        model.select(.virtualDriver)
        activity = 0
        rig.output.current = "dac.uid"
        model.defaultOutputChanged()
        XCTAssertEqual(model.selectedPath, .processTap)
        XCTAssertEqual(model.waitingMessage, DriverInputCoordinator.outputChangedMessage)
        XCTAssertEqual(activity, 1)
    }

    // MARK: Opening the menu bar panel or a window reruns `prepareForUse`

    func testPreparingAgainWithTheDriverPathOnLeavesTheOutputOnTheVirtualDevice() throws {
        try requireGraduated(.virtualDriver)
        let rig = Rig()
        let coordinator: DriverInputCoordinator = rig.coordinator
        let model = AudioInputPathModel(probe: { coordinator.status }, downloadURL: nil, openURL: { _ in }, coordinator: coordinator)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            model.stopMonitoring()
            try? FileManager.default.removeItem(at: folder)
        }
        let product = ProductController(audioEngine: AudioIOEngine(deviceCatalog: NoDevices()),
                                        storageDirectory: folder, audioInputPath: model)
        product.prepareForUse()
        model.select(.virtualDriver)
        XCTAssertEqual(rig.output.current, virtual)

        product.prepareForUse()
        product.prepareForUse()
        XCTAssertEqual(rig.output.current, virtual, "other apps must not be sent back to the DAC")
        XCTAssertEqual(rig.store.previousOutputUID, "dac.uid")
        XCTAssertEqual(model.selectedPath, .virtualDriver)
    }

    private final class NoDevices: OutputDeviceCataloging {
        func outputDevices() throws -> [AudioOutputDevice] { [] }
    }
}
