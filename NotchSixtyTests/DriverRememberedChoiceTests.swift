import CoreAudio
import XCTest
@testable import NotchSixty

/// E36 G58 (owner, 28 Dec 2026): the driver choice is remembered across launches. The control plane has no sample-rate
/// dependence, so these run once, not per rate.
@MainActor
final class DriverRememberedChoiceTests: XCTestCase {
    typealias Output = DriverInputCoordinatorTests.FakeOutput
    private let virtual = N60_VD_DEVICE_UID

    /// What survives a relaunch: the driver, the Mac's output and the two stored records.
    private final class Mac {
        let plug = VirtualDeviceDriverTests.FakePlugIn(), output = Output()
        let store = DriverInputCoordinatorTests.FakeStore(), choice = SessionDriverChoiceStore()
    }

    /// One run of the app: the real model, coordinator and engine switcher over a fake engine.
    private final class Run {
        let selection = DriverCaptureSelection()
        let engine: DriverSessionWiringTests.FakeEngine
        let switcher: DriverEngineSwitcher
        let lease: DriverLeaseWriter
        let coordinator: DriverInputCoordinator
        let model: AudioInputPathModel

        @MainActor
        init(_ mac: Mac, running: Bool, monitoring: Bool = true) {
            engine = DriverSessionWiringTests.FakeEngine(selection: selection)
            engine.running = running
            switcher = DriverEngineSwitcher(selection: selection, request: { [plug = mac.plug] in
                DriverCaptureSelection.Request(plugIn: 77, appGroupID: "ABCDE12345.group.n60vd", access: plug)
            })
            switcher.attach(engine)
            lease = DriverLeaseWriter(access: mac.plug, scheduler: VirtualDeviceDriverTests.ManualScheduler(), sessionToken: 3)
            let coordinator = DriverInputCoordinator(
                driver: DriverStatusModel(discovery: DriverDiscovery(access: mac.plug), lease: lease),
                output: mac.output, store: mac.store, hooks: switcher.hooks, choice: mac.choice)
            self.coordinator = coordinator
            model = AudioInputPathModel(probe: { coordinator.status }, downloadURL: nil, openURL: { _ in },
                                        coordinator: coordinator)
            model.recoverAtLaunch()
            if monitoring { model.startMonitoring(everySeconds: 3600) }
        }

        /// Launch: `resumes` stands for Resume Processing, `keepsSession` for the silent session.
        @MainActor
        func launch(resumes: Bool = false, keepsSession: Bool = true, blocker: String? = nil) async {
            await model.applyingRememberedChoice(
                blocker: { blocker }, sessionRunning: { [engine] in engine.running || keepsSession },
                afterFallback: { [engine] in engine.log.append("afterFallback") }
            ) { [engine] _ in
                if resumes, !engine.running { try? engine.startForInputSwitch() }
            }
        }

        @MainActor
        func quit() {
            coordinator.shutdownForTermination()
            model.stopMonitoring()
        }
    }

    /// A Mac whose user switched the driver on and quit normally.
    private func rememberedMac() -> Mac {
        let mac = Mac()
        let first = Run(mac, running: true)
        first.model.select(.virtualDriver)
        first.quit()
        mac.output.log.removeAll()
        return mac
    }

    private func assertNormalCapture(_ mac: Mac, _ run: Run, keeps: Bool = true,
                                     file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(run.model.selectedPath, .processTap, file: file, line: line)
        XCTAssertNotEqual(mac.output.current, virtual, file: file, line: line)
        XCTAssertNil(mac.store.previousOutputUID, file: file, line: line)
        XCTAssertNil(run.selection.current, file: file, line: line)
        XCTAssertFalse(run.lease.isActive, file: file, line: line)
        XCTAssertEqual(mac.choice.listensThroughDriver, keeps, file: file, line: line)
    }

    func testARelaunchTakesTheDriverBeforeProcessingStartsSoTheTapNeverStarts() async {
        let mac = rememberedMac()
        XCTAssertTrue(mac.choice.listensThroughDriver, "a normal Quit keeps the choice")
        XCTAssertEqual(mac.output.current, "dac.uid", "Quit gave the output back")
        let run = Run(mac, running: false)
        await run.launch(resumes: true)
        XCTAssertEqual(run.model.selectedPath, .virtualDriver)
        XCTAssertEqual(mac.output.current, virtual)
        XCTAssertEqual(mac.store.previousOutputUID, "dac.uid")
        XCTAssertEqual(run.engine.log, ["start:driver"])
        XCTAssertTrue(run.lease.isActive)
        XCTAssertNil(run.model.waitingMessage)
        run.quit()
        XCTAssertTrue(mac.choice.listensThroughDriver)
        XCTAssertEqual(mac.output.current, "dac.uid")
    }

    func testProcessingThatIsNotAutoStartedStaysStopped() async {
        let mac = rememberedMac()
        let run = Run(mac, running: false)
        await run.launch(resumes: false)
        XCTAssertEqual(run.model.selectedPath, .virtualDriver)
        XCTAssertFalse(run.engine.running)
        XCTAssertEqual(run.engine.log, [])
        run.quit()
    }

    func testSwitchingTheDriverOffClearsTheChoice() async {
        let mac = rememberedMac()
        let run = Run(mac, running: false)
        await run.launch(resumes: true)
        run.model.select(.processTap)
        XCTAssertFalse(mac.choice.listensThroughDriver)
        run.quit()
        let next = Run(mac, running: false)
        XCTAssertFalse(next.model.hasRememberedChoiceToApply)
        mac.output.log.removeAll()
        await next.launch(resumes: true)
        XCTAssertEqual(mac.output.log, [])
        XCTAssertEqual(next.engine.log, ["start:tap"])
        next.quit()
    }

    func testARefusedSwitchStoresNothing() {
        let failures: [(Mac) -> Void] = [
            { $0.plug.installed = false }, { $0.plug.leaseWriteStatus = -1 }, { $0.output.refuseSet = true },
        ]
        for arrange in failures {
            let mac = Mac()
            arrange(mac)
            let run = Run(mac, running: true)
            run.model.select(.virtualDriver)
            XCTAssertFalse(mac.choice.listensThroughDriver)
            run.quit()
        }
    }

    func testADriverThatIsMissingStaleOrRefusedAtLaunchMeansNormalCaptureAndKeepsTheChoice() async {
        let failures: [(String, (Mac) -> Void, (Mac) -> Void)] = [
            ("missing", { $0.plug.installed = false }, { $0.plug.installed = true }),
            ("stale", { $0.plug.version = 0 }, { $0.plug.version = VirtualDeviceProtocol.currentVersion }),
            ("lease refused", { $0.plug.leaseWriteStatus = -1 }, { $0.plug.leaseWriteStatus = noErr }),
            ("output refused", { $0.output.refuseSet = true }, { $0.output.refuseSet = false }),
        ]
        for (name, arrange, repair) in failures {
            let mac = rememberedMac()
            arrange(mac)
            let run = Run(mac, running: false)
            await run.launch(resumes: true)
            assertNormalCapture(mac, run)
            XCTAssertEqual(run.engine.log, ["start:tap"], name)
            XCTAssertTrue(run.model.waitingMessage?.contains("normal capture path") == true, name)
            XCTAssertEqual(run.engine.notes, [run.model.waitingMessage ?? ""], name)
            // Not taken back later in this run, even once the driver is there.
            repair(mac)
            run.model.refresh()
            run.model.defaultOutputChanged()
            await run.launch()
            XCTAssertEqual(run.model.selectedPath, .processTap, name)
            run.quit()
            // A later launch with the driver present uses it.
            let next = Run(mac, running: false)
            await next.launch(resumes: true)
            XCTAssertEqual(next.model.selectedPath, .virtualDriver, name)
            next.quit()
        }
    }

    func testATakeoverAnnouncedLaterIsWaitedForBeforeAnythingStarts() async {
        for keepsSession in [true, false] {
            let mac = rememberedMac()
            mac.output.ignoreSet = true
            let run = Run(mac, running: false)
            let launch = Task { await run.launch(resumes: true, keepsSession: keepsSession) }
            while mac.output.log.isEmpty { await Task.yield() }
            XCTAssertEqual(run.engine.log, [], "nothing starts beside an unconfirmed takeover")
            mac.output.ignoreSet = false
            mac.output.current = virtual
            run.model.defaultOutputChanged()
            await launch.value
            XCTAssertEqual(run.model.selectedPath, .virtualDriver)
            XCTAssertEqual(run.engine.log, ["start:driver"])
            run.quit()
        }
    }

    func testATakeoverThatIsNeverAnnouncedEndsOnNormalCaptureAndKeepsTheChoice() async {
        let mac = rememberedMac()
        mac.output.ignoreSet = true
        let run = Run(mac, running: false)
        let launch = Task { await run.launch(resumes: true) }
        while mac.output.log.isEmpty { await Task.yield() }
        for _ in 0..<DriverInputCoordinator.takeoverPollLimit { run.model.refresh() }
        await launch.value
        assertNormalCapture(mac, run)
        XCTAssertEqual(run.engine.log, ["start:tap"])
        run.quit()
    }

    func testAnUnpluggedOutputWhileTheTakeoverIsAwaitedKeepsTheChoice() async {
        let mac = rememberedMac()
        mac.output.ignoreSet = true
        let run = Run(mac, running: false)
        let launch = Task { await run.launch() }
        while mac.output.log.isEmpty { await Task.yield() }
        mac.output.absent = ["dac.uid"]
        mac.output.current = "builtin.uid"
        run.model.defaultOutputChanged()
        await launch.value
        XCTAssertEqual(run.model.selectedPath, .processTap)
        XCTAssertTrue(mac.choice.listensThroughDriver)
        run.quit()
    }

    func testAnOutputThatCannotPlayKeepsTheMacsOutputWhereItIs() async {
        let mac = rememberedMac()
        let run = Run(mac, running: false)
        await run.launch(blocker: "The selected output is not connected.")
        assertNormalCapture(mac, run)
        XCTAssertEqual(mac.output.log, [])
        XCTAssertTrue(run.model.waitingMessage?.contains("not connected") == true)
        run.quit()
    }

    func testTheDriverIsNeverLeftAsOutputWithoutASession() async {
        let mac = rememberedMac()
        let run = Run(mac, running: false)
        await run.launch(keepsSession: false)
        assertNormalCapture(mac, run)
        XCTAssertEqual(mac.output.current, "dac.uid")
        XCTAssertEqual(run.engine.log, ["afterFallback"], "nothing was started")
        run.quit()
    }

    func testAnEngineThatCannotStartOnTheDriverAtLaunchKeepsTheChoice() async {
        let mac = rememberedMac()
        let run = Run(mac, running: true)  // started by the user before launch got here
        run.engine.opener = { [selection = run.selection] in
            if selection.current != nil { throw NSError(domain: "ring", code: 1) }
        }
        await run.launch()
        assertNormalCapture(mac, run)
        XCTAssertTrue(run.engine.running, "back on the tap")
        run.quit()
    }

    func testMovingTheOutputAwayClearsTheChoice() async {
        for viaListener in [true, false] {
            let mac = rememberedMac()
            let run = Run(mac, running: false)
            await run.launch(resumes: true)
            mac.output.current = "headphones.uid"
            if viaListener { run.model.defaultOutputChanged() } else { run.model.refresh(); run.model.refresh() }
            assertNormalCapture(mac, run, keeps: false)
            XCTAssertEqual(mac.output.current, "headphones.uid")
            run.quit()
        }
    }

    func testAVanishedDriverKeepsTheChoiceEvenWhenMacOSMovesTheOutput() async {
        let failures: [(String, (Mac) -> Void)] = [
            ("removed", { $0.plug.installed = false; $0.output.virtualDevicePresent = false }),
            ("device unlisted", { $0.output.virtualDevicePresent = false }),
        ]
        for (name, vanish) in failures {
            let mac = rememberedMac()
            let run = Run(mac, running: false)
            await run.launch(resumes: true)
            vanish(mac)
            mac.output.current = "builtin.uid"
            run.model.defaultOutputChanged()
            XCTAssertEqual(run.model.selectedPath, .processTap, name)
            XCTAssertTrue(mac.choice.listensThroughDriver, name)
            run.quit()
        }
    }

    func testARelaunchAfterACrashKeepsTheRealPreviousOutput() async {
        // macOS may still report the virtual device, before or after the recovery's restore lands.
        for readsBackAtOnce in [true, false] {
            let mac = rememberedMac()
            mac.store.previousOutputUID = "dac.uid"
            mac.output.current = virtual
            mac.output.ignoreSet = !readsBackAtOnce
            let run = Run(mac, running: false)
            mac.output.ignoreSet = false
            await run.launch(resumes: true)
            XCTAssertEqual(run.model.selectedPath, .virtualDriver)
            XCTAssertEqual(mac.output.current, virtual)
            XCTAssertEqual(mac.store.previousOutputUID, "dac.uid")
            XCTAssertEqual(mac.output.log.last, "set:\(virtual)", "asked again, so a late restore cannot win")
            run.quit()
            XCTAssertEqual(mac.output.current, "dac.uid")
        }
    }

    func testARememberedChoiceIsAppliedOnlyWithTheFeatureOnAndOnlyOnce() async {
        let mac = rememberedMac()
        let off = Run(mac, running: false, monitoring: false)  // the feature off never starts monitoring
        await off.launch(resumes: true)
        XCTAssertEqual(mac.output.log, [])
        XCTAssertEqual(off.engine.log, ["start:tap"])
        XCTAssertTrue(mac.choice.listensThroughDriver)

        let chosen = Run(mac, running: false)
        chosen.model.select(.virtualDriver)
        chosen.model.select(.processTap)
        mac.output.log.removeAll()
        mac.choice.listensThroughDriver = true
        await chosen.launch()
        XCTAssertEqual(mac.output.log, [], "the user's own choice in this run stands")
        chosen.quit()
    }

    func testTheRestoreTakesTheSwitchsOwnStepsAndAStoppedProcessingSessionRestartsSilent() async {
        let mac = rememberedMac()
        let run = Run(mac, running: false)
        await run.launch()
        XCTAssertEqual(mac.output.log, ["set:\(virtual)"], "no volume or other device is touched")
        XCTAssertFalse(run.engine.restartsSilent)
        XCTAssertEqual(run.engine.log, [])
        run.quit()
    }

    // MARK: E36 S10: the output changed while the app was closed

    func testAnOutputChangedWhileClosedIsLeftAloneAndTheChoiceForgotten() async {
        let mac = rememberedMac()
        XCTAssertEqual(mac.choice.handedBackOutputUID, "dac.uid")
        mac.output.current = "headphones.uid"
        let run = Run(mac, running: false)
        XCTAssertFalse(run.model.hasRememberedChoiceToApply)
        XCTAssertEqual(run.model.waitingMessage, DriverInputCoordinator.movedWhileClosedMessage)
        await run.launch(resumes: true)
        assertNormalCapture(mac, run, keeps: false)
        XCTAssertEqual(mac.output.current, "headphones.uid")
        XCTAssertEqual(mac.output.log, [], "the Mac's output is not touched")
        XCTAssertEqual(run.engine.log, ["start:tap"])
        run.quit()
        XCTAssertNil(mac.choice.handedBackOutputUID)
    }

    func testAnUnchangedOutputRestoresTheDriverAndTheHandBackIsReadOnce() async {
        let mac = rememberedMac()
        let run = Run(mac, running: false)
        XCTAssertNil(mac.choice.handedBackOutputUID, "read once, so a later crash finds no record")
        await run.launch(resumes: true)
        XCTAssertEqual(run.model.selectedPath, .virtualDriver)
        run.quit()
        XCTAssertEqual(mac.choice.handedBackOutputUID, "dac.uid")
    }

    /// A crash, a force quit, or an update from a version that stored only the choice.
    func testWithNoHandBackRecordTheDriverIsRestored() async {
        let mac = rememberedMac()
        mac.choice.handedBackOutputUID = nil
        mac.output.current = "headphones.uid"
        let run = Run(mac, running: false)
        await run.launch(resumes: true)
        XCTAssertEqual(run.model.selectedPath, .virtualDriver)
        XCTAssertEqual(mac.output.current, virtual)
        run.quit()
    }

    func testAnOldFormatStoreHasNoHandBackRecord() throws {
        let name = "DriverRememberedChoiceTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(true, forKey: "e36.listensThroughDriver")
        let store = UserDefaultsDriverChoiceStore(defaults: defaults)
        XCTAssertTrue(store.listensThroughDriver)
        XCTAssertNil(store.handedBackOutputUID)
        store.handedBackOutputUID = "dac.uid"
        XCTAssertEqual(UserDefaultsDriverChoiceStore(defaults: defaults).handedBackOutputUID, "dac.uid")
        store.handedBackOutputUID = nil
        XCTAssertNil(UserDefaultsDriverChoiceStore(defaults: defaults).handedBackOutputUID)
    }

    func testTheStoredChoiceSurvivesInItsOwnSuite() throws {
        let name = "DriverRememberedChoiceTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertFalse(UserDefaultsDriverChoiceStore(defaults: defaults).listensThroughDriver)
        UserDefaultsDriverChoiceStore(defaults: defaults).listensThroughDriver = true
        XCTAssertTrue(UserDefaultsDriverChoiceStore(defaults: defaults).listensThroughDriver)
    }

    /// Through the product's launch: with a connected output and no session able to run (no engine attached to the
    /// switch, no silent-session coordinator), the driver is taken and then given back.
    func testTheProductsLaunchAppliesTheRememberedChoice() async throws {
        try requireGraduated(.virtualDriver)
        for connected in [true, false] {
            let mac = rememberedMac()
            let lease = DriverLeaseWriter(access: mac.plug, scheduler: VirtualDeviceDriverTests.ManualScheduler(), sessionToken: 4)
            let coordinator = DriverInputCoordinator(
                driver: DriverStatusModel(discovery: DriverDiscovery(access: mac.plug), lease: lease),
                output: mac.output, store: mac.store, choice: mac.choice)
            let model = AudioInputPathModel(probe: { coordinator.status }, downloadURL: nil, openURL: { _ in },
                                            coordinator: coordinator)
            let device = AudioOutputDevice(
                deviceID: 41, uid: "dac", name: "DAC", nominalSampleRate: 48_000,
                availableSampleRateRanges: [AudioSampleRateRange(minimum: 8_000, maximum: 384_000)], outputChannelCount: 2)
            let engine = AudioIOEngine(deviceCatalog: Devices(connected ? [device] : []),
                                       eventMonitor: ProcessingOffSilenceTests.FakeMonitor())
            _ = try engine.refreshOutputDevices()
            if connected { try engine.selectOutput(uid: "dac") }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer {
                model.stopMonitoring()
                try? FileManager.default.removeItem(at: folder)
            }
            let product = ProductController(audioEngine: engine, storageDirectory: folder, audioInputPath: model)
            product.prepareForUse()
            await product.startAtLaunch()
            XCTAssertEqual(mac.output.log, connected ? ["set:\(virtual)", "set:dac.uid"] : [])
            XCTAssertEqual(mac.output.current, "dac.uid")
            XCTAssertEqual(engine.lifecycleState, .idle)
            XCTAssertTrue(mac.choice.listensThroughDriver)
            XCTAssertTrue(model.waitingMessage?.contains("normal capture path") == true)
        }
    }

    private final class Devices: OutputDeviceCataloging {
        let devices: [AudioOutputDevice]
        init(_ devices: [AudioOutputDevice]) { self.devices = devices }
        func outputDevices() throws -> [AudioOutputDevice] { devices }
    }
}
