import CoreAudio
import SwiftUI
import XCTest
@testable import NotchSixty

/// E39 S6d (G44): a Playback System keeps its active crossover. It is saved on every edit, comes back at relaunch and on
/// a switch, and playback never starts without it. Everything runs through the production profile controller and engine;
/// only the devices, the store's folder and the routed session's Core Audio are fakes.
@MainActor
final class StoredCrossoverTests: XCTestCase {
    static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private var root: URL!
    private var engines: [AudioIOEngine] = []

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("NotchSixty-E39S6d-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        DriverPathForTests.release()
        for engine in engines {
            engine.endProcessingOffHold()
            engine.stop()
            engine.transport.routedSessionFactoryForTesting = nil
            engine.transport.buildTransportInterceptorForTesting = nil
        }
        engines = []
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: Fakes

    private final class Catalog: OutputDeviceCataloging {
        var devices: [AudioOutputDevice]
        init(_ devices: [AudioOutputDevice]) { self.devices = devices }
        func outputDevices() throws -> [AudioOutputDevice] { devices }
    }

    private final class Monitor: AudioHardwareEvents {
        var onDeviceListChanged: (() -> Void)?
        var onSelectedOutputSampleRateChanged: (() -> Void)?
        var onWillSleep: (() -> Void)?
        var onDidWake: (() -> Void)?
        func start() throws {}
        func monitorSampleRate(of deviceID: AudioDeviceID?) throws {}
        func monitorMemberSampleRates(of deviceIDs: [AudioDeviceID]) throws {}
        func removeSelectedOutputSampleRateMonitor() {}
        func stop() {}
    }

    private final class Volume: MasterVolumeDeviceControlling {
        var onExternalChange: (() -> Void)?
        func inspect(deviceID: AudioDeviceID) throws -> MasterVolumeDeviceSnapshot {
            MasterVolumeDeviceSnapshot(
                capabilities: MasterVolumeDeviceCapabilities(
                    volumeReadable: true, volumeWritable: true, muteReadable: true, muteWritable: true),
                level: 0.7, muted: false)
        }
        func setVolume(_ level: Double, deviceID: AudioDeviceID) throws {}
        func setMuted(_ muted: Bool, deviceID: AudioDeviceID) throws {}
        func monitor(deviceID: AudioDeviceID?) throws {}
        func stopMonitoring() {}
    }

    /// A build of a session that is not routed. Refused, so no test ever opens a real device.
    private struct UnroutedBuild: Error {}

    /// What each build of a transport was given.
    private final class Builds {
        var routings: [SpeakerRoutingConfiguration?] = []
        var graphs: [UnifiedGraphConfiguration] = []
    }

    /// One launch of the app: a new engine and a new profile controller on the same archive.
    private struct App {
        let engine: AudioIOEngine
        let profiles: ProductProfileController
        let catalog: Catalog
        let builds: Builds
        let monitor: Monitor
    }

    private func launch(rate: Double = 48_000, restore: Bool = true, devices: [String] = ["dac", "other"]) throws -> App {
        let ranges = [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)]
        let catalog = Catalog(devices.enumerated().map { index, uid in
            AudioOutputDevice(
                deviceID: UInt32(70 + index), uid: uid, name: uid, nominalSampleRate: rate,
                availableSampleRateRanges: ranges, outputChannelCount: 8)
        })
        let monitor = Monitor()
        let engine = AudioIOEngine(
            deviceCatalog: catalog, initialRouteConfiguration: AudioRouteConfiguration(selectedOutputUID: devices[0]),
            eventMonitor: monitor, masterVolumeController: Volume())
        engines.append(engine)
        _ = try engine.refreshOutputDevices()
        let builds = Builds()
        engine.transport.buildTransportInterceptorForTesting = { [weak engine] _ in
            let routing = engine?.speakerRoutingConfiguration
            builds.routings.append(routing)
            if routing?.enabled != true { throw UnroutedBuild() }
        }
        engine.transport.routedSessionFactoryForTesting = { request in
            builds.graphs.append(request.configuration)
            let descriptions = [kAudioChannelLabel_Left, kAudioChannelLabel_Right].map {
                AudioChannelDescription(mChannelLabel: $0, mChannelFlags: [], mCoordinates: (0, 0, 0))
            }
            var inputMap = N60ProgramInputMap()
            _ = descriptions.withUnsafeBufferPointer {
                N60ProgramInputMapCompile(
                    $0.baseAddress!, UInt32($0.count), request.renderGraph.value.programLayout, &inputMap)
            }
            return try CoreAudioNChannelTransportSession(
                testingSelectedOutput: request.output, routePlan: request.routePlan, renderGraph: request.renderGraph.value,
                inputMap: inputMap, sampleRate: request.output.nominalSampleRate,
                unifiedGraphConfiguration: request.configuration, satelliteDriver: FakeSatelliteDriver())
        }
        let profiles = ProductProfileController(
            engine: engine, storageURL: root.appendingPathComponent("profiles.json"))
        if restore { profiles.restoreSelectedLayers() }
        return App(engine: engine, profiles: profiles, catalog: catalog, builds: builds, monitor: monitor)
    }

    // MARK: Fixtures

    private static func routing(crossover: Double = 2_000, device: String = "dac", firstChannel: UInt32 = 0)
        -> SpeakerRoutingConfiguration {
        func ep(_ channel: UInt32) -> PhysicalOutputEndpoint {
            PhysicalOutputEndpoint(deviceUID: device, channelIndex: firstChannel + channel)
        }
        return SpeakerRoutingTemplate.twoWay.build(
            mains: [.init(lane: 0, name: "Left", endpoints: [ep(0), ep(1)]),
                    .init(lane: 1, name: "Right", endpoints: [ep(2), ep(3)])],
            crossoverHz: [crossover])!
    }

    /// One crossover for the whole suite: a template gives its ways new identifiers each time.
    private static let active = routing()

    /// The Speakers page's own edit (its undo and redo write through this), so the crossover is set as a user sets it.
    private func setCrossover(_ routing: SpeakerRoutingConfiguration?, in app: App) throws {
        var target = SpeakersPageEditState.current(engine: app.engine, profiles: app.profiles)
        target.routing = routing
        try SpeakersPageEditState.apply(target, engine: app.engine, profiles: app.profiles)
    }

    // MARK: Relaunch

    func testTheCrossoverComesBackAtRelaunchAndPlaybackUsesIt() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let first = try launch()
        try setCrossover(Self.active, in: first)

        let second = try launch()
        XCTAssertEqual(second.engine.speakerRoutingConfiguration, Self.active)
        XCTAssertFalse(second.profiles.selectedSystemProfileIsDirty)
        XCTAssertNil(second.profiles.lastErrorDescription)
        try second.engine.start()
        XCTAssertEqual(second.engine.lifecycleState, .running)
        XCTAssertEqual(second.builds.routings, [Self.active])
    }

    func testTheGraphAfterRelaunchIsTheGraphBeforeAtEveryRate() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        for rate in Self.rates {
            let first = try launch(rate: rate)
            try setCrossover(Self.routing(crossover: 1_800), in: first)
            try first.engine.start()
            first.engine.stop()
            let second = try launch(rate: rate)
            guard second.engine.speakerRoutingConfiguration?.enabled == true else {
                XCTFail("\(rate): the crossover was lost")
                continue
            }
            try second.engine.start()
            second.engine.stop()
            XCTAssertEqual(first.builds.graphs.count, 1, "\(rate)")
            XCTAssertEqual(second.builds.graphs.first, first.builds.graphs.first, "\(rate)")
        }
    }

    // MARK: System switch and save

    func testASwitchAwayClearsTheCrossoverAndASwitchBackRestoresIt() throws {
        let app = try launch()
        let plain = try XCTUnwrap(app.profiles.selectedSystemProfileID)
        try app.engine.selectOutput(uid: "other")  // E36 S14: the plain system plays on another device.
        app.profiles.overwriteSelectedSystemProfile()
        app.profiles.associateSelectedSystemWithCurrentOutput()
        try app.engine.selectOutput(uid: "dac")
        let active = app.profiles.saveCurrentSystemProfile(named: "Active")
        app.profiles.associateSelectedSystemWithCurrentOutput()
        try setCrossover(Self.active, in: app)

        XCTAssertEqual(app.profiles.selectSystemProfile(plain), .applied)
        XCTAssertNotEqual(app.engine.speakerRoutingConfiguration?.enabled, true, "the other system's crossover must go")
        XCTAssertEqual(app.profiles.selectSystemProfile(active), .applied)
        XCTAssertEqual(app.engine.speakerRoutingConfiguration, Self.active)
    }

    /// E36 S14: a system that would play full range on the outputs the crossover feeds now is refused whole, and so is
    /// Follow's switch to it; nothing changes.
    func testASystemThatWouldPlayASeparateDriverUnfilteredIsRefused() throws {
        let app = try launch()
        let plain = try XCTUnwrap(app.profiles.selectedSystemProfileID)
        let active = app.profiles.saveCurrentSystemProfile(named: "Active")
        try setCrossover(Self.active, in: app)

        guard case .refused(let reason) = app.profiles.selectSystemProfile(plain) else { return XCTFail("must be refused") }
        XCTAssertTrue(reason.contains("would play without its crossover"), reason)
        XCTAssertThrowsError(try app.profiles.applyBoundSystem(plain)) { XCTAssertTrue($0 is SpeakerSetupRefusal, "\($0)") }
        XCTAssertEqual(app.profiles.selectedSystemProfileID, active)
        XCTAssertEqual(app.engine.speakerRoutingConfiguration, Self.active)
    }

    /// E36 S14: only separately wired drivers are judged. Full-range mains high-passed for a subwoofer can be swapped
    /// for a plain system on the same device.
    func testFullRangeSpeakersWithASubwooferDoNotBlockASystemSwitch() throws {
        var target = SpeakerSetupState()
        target.selectedOutputUID = .captured("dac")
        var routing = Self.active
        for index in routing.speakers.indices {
            var way = routing.speakers[index].ways[routing.speakers[index].ways.count - 1]
            (way.role, way.roleInferred) = (.fullRange, nil)
            routing.speakers[index].ways = [way]
        }
        XCTAssertNoThrow(try SpeakerSetupPlanner.checkSeparateDriversKept(
            from: routing, legacy: nil, mode: nil, target: target, targetLegacy: nil))
        XCTAssertThrowsError(try SpeakerSetupPlanner.checkSeparateDriversKept(
            from: Self.active, legacy: nil, mode: nil, target: target, targetLegacy: nil))
    }

    /// E36 S14: a switch asks nothing about a lower corner, a driver's own safe frequency is the floor; an old Mid or
    /// High output needs a high-pass, and a rebuilt driver nobody named may not turn into a plain output.
    func testASwitchMayNotWeakenAWiredDriversFilter() throws {
        func kept(
            _ live: SpeakerRoutingConfiguration?, legacy: MultiOutputRoutingConfiguration? = nil,
            to routing: SpeakerRoutingConfiguration?
        ) throws {
            var target = SpeakerSetupState()
            target.selectedOutputUID = .captured("dac")
            target.routing = .captured(routing)
            try SpeakerSetupPlanner.checkSeparateDriversKept(
                from: live, legacy: legacy, mode: .biAmp, target: target, targetLegacy: nil)
        }
        func eachTweeter(_ change: (inout RoutedWay) -> Void) -> SpeakerRoutingConfiguration {
            var routing = Self.active
            for index in routing.speakers.indices {
                change(&routing.speakers[index].ways[routing.speakers[index].ways.count - 1])
            }
            return routing
        }
        XCTAssertNoThrow(try kept(Self.active, to: eachTweeter { $0.highPass?.cornerHz = 1_800 }))
        XCTAssertThrowsError(try kept(Self.active, to: eachTweeter {
            $0.role = .fullRange
            $0.highPass?.cornerHz = 80
        }), "mains high-passed for a subwoofer on a tweeter's output")

        let (_, legacy) = legacyTwoWay()
        let lowPassed = eachTweeter { ($0.highPass, $0.lowPass) = (nil, Self.active.speakers[0].ways[0].lowPass) }
        XCTAssertThrowsError(try kept(nil, legacy: legacy, to: lowPassed), "a low-pass sends a tweeter the bass")

        var rebuilt = Self.active
        for index in rebuilt.speakers.indices {
            var way = rebuilt.speakers[index].ways[0]
            (way.highPass, way.lowPass) = (nil, nil)
            (way.role, way.roleInferred, way.rebuiltFromOutput) = (.woofer, true, .leftLow)
            rebuilt.speakers[index].ways = [way]
        }
        XCTAssertThrowsError(try kept(rebuilt, to: nil))
    }

    func testSaveAndSaveAsKeepTheCrossoverAndTheEditedMarkComparesIt() throws {
        let app = try launch()
        XCTAssertFalse(app.profiles.selectedSystemProfileIsDirty)
        try app.engine.replaceSpeakerRoutingConfiguration(Self.active)
        XCTAssertTrue(app.profiles.selectedSystemProfileIsDirty, "a crossover the profile does not hold is a change")
        app.profiles.overwriteSelectedSystemProfile()
        XCTAssertFalse(app.profiles.selectedSystemProfileIsDirty)
        XCTAssertEqual(app.profiles.selectedSystemProfile?.state.speakerRouting, Self.active)

        let copy = app.profiles.saveCurrentSystemProfile(named: "Copy")
        let second = try launch()
        XCTAssertEqual(second.profiles.selectedSystemProfileID, copy)
        XCTAssertEqual(second.engine.speakerRoutingConfiguration, Self.active)
    }

    func testADriverTableEditIsSaved() throws {
        let first = try launch()
        try setCrossover(Self.active, in: first)
        let way = try XCTUnwrap(Self.active.speakers.first?.ways.last?.id)
        let live = try XCTUnwrap(first.engine.speakerRoutingConfiguration)
        let id = live.speakers[0].ways.last?.id ?? way
        try SpeakerDriverTableEditor.edit(way: id, engine: first.engine, profiles: first.profiles) { $0.trimDB = -3 }

        let second = try launch()
        XCTAssertEqual(second.engine.speakerRoutingConfiguration?.speakers[0].ways.last?.trimDB, -3)
    }

    func testAProfileWithNothingStoredLoadsWithNoRoutingAndNoRefusal() throws {
        let first = try launch()
        XCTAssertNil(first.profiles.selectedSystemProfile?.state.speakerRouting)
        let second = try launch()
        XCTAssertNil(second.engine.speakerRoutingConfiguration)
        XCTAssertNil(second.profiles.lastErrorDescription)
        XCTAssertFalse(second.profiles.selectedSystemProfileIsDirty)
        XCTAssertThrowsError(try second.engine.start()) { XCTAssertTrue($0 is UnroutedBuild, "Start is not refused: \($0)") }
    }

    /// A selected system that stores a crossover the engine could not load: its output is not connected at this launch.
    private func launchBlocked() throws -> App {
        let first = try launch()
        _ = first.profiles.saveCurrentSystemProfile(named: "Active")
        first.profiles.associateSelectedSystemWithCurrentOutput()
        try setCrossover(Self.active, in: first)
        let second = try launch(devices: ["other"])
        XCTAssertNil(second.engine.speakerRoutingConfiguration)
        XCTAssertNotNil(second.profiles.lastErrorDescription, "the launch restore must have been refused")
        return second
    }

    private func assertBlocked(_ error: Error, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(error is StoredCrossoverMissingError, "\(error)", file: file, line: line)
    }

    private func until(_ what: String, _ done: () -> Bool) async {
        let deadline = Date().addingTimeInterval(4)
        while !done(), Date() < deadline { try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(done(), what)
    }

    // MARK: Refusals

    func testStartIsRefusedWithTheReasonWhenTheLaunchRestoreFailed() throws {
        let app = try launchBlocked()
        XCTAssertThrowsError(try app.engine.start()) { assertBlocked($0) }
        XCTAssertEqual(app.engine.lifecycleState, .idle)
        XCTAssertEqual(app.builds.routings.count, 0, "nothing was opened")
        let shown = app.engine.lastErrorDescription ?? ""
        XCTAssertTrue(shown.contains("“Active”") && shown.contains("Speakers & Room"), shown)
        XCTAssertTrue(shown.contains("The reason was"), shown)
        XCTAssertEqual(app.profiles.crossoverToGuard, Self.active, "the launch-at-login warning covers it")
    }

    func testTheSilentSessionIsNotResumedWhileTheCrossoverIsMissing() throws {
        let app = try launchBlocked()
        app.engine.transport.setProcessingOffHold(true)
        XCTAssertThrowsError(try app.engine.resumeFromProcessingOffHold()) { assertBlocked($0) }
        XCTAssertTrue(app.engine.transport.processingOffHold, "it stays silent")
    }

    func testARebuildOrRecoveryWithoutTheCrossoverFailsInsteadOfPlaying() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        for trigger in ["rate change", "device returns"] {
            let app = try launch()
            try setCrossover(Self.active, in: app)
            try app.engine.start()
            XCTAssertEqual(app.engine.lifecycleState, .running)
            // Whatever loses it, the next build must notice.
            app.engine.transport.setSpeakerRoutingConfiguration(nil)
            if trigger == "rate change" {
                app.engine.scheduleSampleRateReconfiguration(settleDelay: 0.01)
            } else {
                let dac = app.catalog.devices.removeFirst()
                app.monitor.onDeviceListChanged?()
                XCTAssertEqual(app.engine.lifecycleState, .recoveringOutput)
                app.catalog.devices.insert(dac, at: 0)
                app.monitor.onDeviceListChanged?()
            }
            await until("\(trigger): failed") { app.engine.lifecycleState == .failed }
            XCTAssertTrue((app.engine.lastErrorDescription ?? "").contains("is not loaded"), app.engine.lastErrorDescription ?? "")
            XCTAssertEqual(app.builds.routings, [Self.active], "\(trigger): no build without the crossover")
            app.engine.stop()
        }
    }

    func testAHeadphoneProfileCannotPlayThroughTheCrossoversOutput() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let app = try launch()
        try setCrossover(Self.active, in: app)
        var headphones = HeadphoneDeviceProfileConfiguration()
        headphones.enabled = true
        headphones.outputDeviceUID = "dac"
        try app.engine.replaceHeadphoneDeviceProfileConfiguration(headphones)
        XCTAssertThrowsError(try app.engine.start()) {
            XCTAssertEqual($0 as? HeadphoneProfileOverCrossoverError, .init(outputName: "dac"))
        }
        XCTAssertEqual(app.builds.routings.count, 0)
    }

    func testSavingWhileBlockedKeepsTheCrossover() throws {
        let app = try launchBlocked()
        app.profiles.overwriteSelectedSystemProfile()
        XCTAssertEqual(app.profiles.selectedSystemProfile?.state.speakerRouting, Self.active)
        _ = app.profiles.saveCurrentSystemProfile(named: "Copy")
        XCTAssertEqual(app.profiles.selectedSystemProfile?.state.speakerRouting, Self.active)
        XCTAssertThrowsError(try app.engine.start()) { assertBlocked($0) }
    }

    func testBothWaysOutOfTheBlockWork() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        // Loading again once it can be loaded.
        let first = try launch()
        try setCrossover(Self.active, in: first)
        let again = try launch(restore: false)
        XCTAssertThrowsError(try again.engine.start()) { assertBlocked($0) }
        XCTAssertEqual(again.profiles.selectSystemProfile(try XCTUnwrap(again.profiles.selectedSystemProfileID)), .applied)
        try again.engine.start()
        XCTAssertEqual(again.builds.routings, [Self.active])
        again.engine.stop()
        // Removing it, for good.
        let removing = try launch(restore: false)
        try removing.profiles.removeStoredCrossover(defaults: try scratchDefaults())
        XCTAssertNil(removing.profiles.storedCrossoverBlock)
        XCTAssertThrowsError(try removing.engine.start()) { XCTAssertTrue($0 is UnroutedBuild, "\($0)") }
        XCTAssertNil(try launch().engine.speakerRoutingConfiguration)
    }

    /// Editors, undo and snapshot restores all write through one function: while the crossover is missing none of them may
    /// leave the system without one.
    func testNothingButTheRemovalErasesACrossoverThatIsNotLoaded() throws {
        let app = try launch()
        try setCrossover(Self.active, in: app)
        let snapshots = ConfigurationSnapshotService(
            engine: app.engine, profiles: app.profiles,
            store: ConfigurationSnapshotStore(url: root.appendingPathComponent("snapshots.json")))
        let withCrossover = snapshots.save(named: "Two way")
        let blocked = try launch(restore: false)
        let blockedSnapshots = ConfigurationSnapshotService(
            engine: blocked.engine, profiles: blocked.profiles, store: snapshots.store)
        let without = blockedSnapshots.capture(name: "None")
        snapshots.store.add(without)
        func stored() -> SpeakerRoutingConfiguration? { blocked.profiles.selectedSystemProfile?.state.speakerRouting }

        for id in [without.id, withCrossover.id] {
            XCTAssertThrowsError(try blockedSnapshots.restore(id)) { assertBlocked($0) }
            XCTAssertEqual(stored(), Self.active)
        }
        var off = Self.active
        off.enabled = false
        for edit in [nil, off, SpeakerRoutingConfiguration(enabled: false)] {
            XCTAssertThrowsError(try blocked.profiles.replaceSelectedSystemSpeakerRouting(edit)) { assertBlocked($0) }
            XCTAssertEqual(stored(), Self.active)
        }
        XCTAssertEqual(blocked.profiles.speakerRoutingForEditing, Self.active, "the editor shows it, not an empty matrix")
        XCTAssertThrowsError(try blocked.engine.start()) { assertBlocked($0) }

        // The user sets another crossover, then undoes it: back to the stored one, never to none.
        let before = SpeakersPageEditState.current(engine: blocked.engine, profiles: blocked.profiles)
        try setCrossover(Self.routing(crossover: 3_000), in: blocked)
        XCTAssertNil(blocked.profiles.storedCrossoverBlock)
        try SpeakersPageEditState.apply(before, engine: blocked.engine, profiles: blocked.profiles)
        XCTAssertEqual(blocked.engine.speakerRoutingConfiguration, Self.active)
        XCTAssertEqual(stored(), Self.active)
        // Loaded, it can be switched off like any other setting.
        try blocked.profiles.replaceSelectedSystemSpeakerRouting(off, lowerHighPass: .confirmed)
        XCTAssertNil(blocked.profiles.storedCrossoverBlock)
    }

    func testSavingWhileBlockedKeepsTheBassManagementTheCrossoverReads() throws {
        let app = try launch()
        try setCrossover(Self.active, in: app)
        var bass = BassManagementConfiguration()
        bass.enabled = true
        try app.profiles.replaceSelectedSystemBassManagement(bass)
        let blocked = try launch(restore: false)
        XCTAssertFalse(blocked.engine.bassManagementConfiguration.enabled)
        blocked.profiles.overwriteSelectedSystemProfile()
        XCTAssertEqual(blocked.profiles.selectedSystemProfile?.state.bassManagement, bass)
        XCTAssertNil(blocked.profiles.loadStoredCrossoverAgain())
        XCTAssertNil(blocked.profiles.storedCrossoverBlock)
    }

    func testRefusedStartsNeverOpenSafeLaunch() async throws {
        let first = try launch()
        try setCrossover(Self.active, in: first)
        let app = try launch(restore: false)
        let product = ProductController(audioEngine: app.engine, processingOffSilenceDefaults: try scratchDefaults())
        let profiles = app.profiles
        app.engine.transport.storedCrossoverBlock = { [weak profiles] in profiles?.storedCrossoverBlock }
        let failures = product.recovery.persistentState.consecutiveAudioStartFailures
        for _ in 0...ProductRecoveryController.failureThreshold {
            do {
                try await product.startProcessing()
                XCTFail("refused")
            } catch { assertBlocked(error) }
        }
        XCTAssertFalse(product.recovery.safeLaunchActive)
        XCTAssertEqual(product.recovery.persistentState.consecutiveAudioStartFailures, failures)
    }

    // MARK: Switching while playing

    func testASwitchWhilePlayingStopsFirstAndStartsAgainWithTheNewCrossover() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let app = try launch()
        try setCrossover(Self.active, in: app)
        let firstID = try XCTUnwrap(app.profiles.selectedSystemProfileID)
        _ = app.profiles.saveCurrentSystemProfile(named: "Second")
        let second = Self.routing(crossover: 3_000)
        try setCrossover(second, in: app)
        var restarts = 0
        app.engine.transport.setupChangeRestart = { [weak engine = app.engine] in
            restarts += 1
            XCTAssertEqual(engine?.lifecycleState, .idle)
            XCTAssertEqual(engine?.speakerRoutingConfiguration, Self.active, "the new crossover is in before the restart")
        }
        try app.engine.start()
        XCTAssertEqual(app.profiles.selectSystemProfile(firstID), .applied)
        XCTAssertEqual(restarts, 1)
        XCTAssertFalse(app.engine.transportSessionBuilt)
        try app.engine.start()
        XCTAssertEqual(app.builds.routings, [second, Self.active], "one crossover, then the other, never none")
    }

    func testARefusedSwitchWhilePlayingPutsTheOldCrossoverBack() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let app = try launch()
        try setCrossover(Self.routing(crossover: 3_000), in: app)  // E36 S14: the target keeps a crossover.
        let badID = app.profiles.saveCurrentSystemProfile(named: "Bad")
        // Valid to store, refused by the engine: a subwoofer gain far out of range.
        var archive = try JSONSerialization.jsonObject(
            with: Data(contentsOf: root.appendingPathComponent("profiles.json"))) as! [String: Any]
        var systems = archive["systemProfiles"] as! [[String: Any]]
        let index = try XCTUnwrap(systems.firstIndex { $0["id"] as? String == badID.uuidString })
        var state = systems[index]["state"] as! [String: Any]
        var bass = state["bassManagement"] as! [String: Any]
        bass["subGainDB"] = 900
        state["bassManagement"] = bass
        systems[index]["state"] = state
        archive["systemProfiles"] = systems
        archive["selectedSystemProfileID"] = systems[1 - index]["id"]
        try JSONSerialization.data(withJSONObject: archive).write(to: root.appendingPathComponent("profiles.json"))

        let next = try launch()
        XCTAssertEqual(next.profiles.systemProfiles.count, 2)
        try setCrossover(Self.active, in: next)
        var restarts = 0
        next.engine.transport.setupChangeRestart = { restarts += 1 }
        try next.engine.start()
        guard case .refused = next.profiles.selectSystemProfile(badID) else { return XCTFail("the switch must be refused") }
        XCTAssertEqual(next.engine.speakerRoutingConfiguration, Self.active)
        XCTAssertEqual(restarts, 1)
        XCTAssertNil(next.profiles.storedCrossoverBlock)
        try next.engine.start()
        XCTAssertEqual(next.builds.routings, [Self.active, Self.active])
    }

    func testTheProductStartsPlaybackAgainAfterTheChange() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let app = try launch()
        let product = ProductController(audioEngine: app.engine, processingOffSilenceDefaults: try scratchDefaults())
        app.engine.restoreSpeakerRoutingConfiguration(Self.active)
        try app.engine.start()
        let next = Self.routing(crossover: 3_000)
        try app.engine.stoppingForCrossoverChange(to: next) { app.engine.restoreSpeakerRoutingConfiguration(next) }
        XCTAssertEqual(app.engine.lifecycleState, .idle)
        await until("playing again") { app.engine.lifecycleState == .running }
        XCTAssertEqual(app.builds.routings, [Self.active, next])
        withExtendedLifetime(product) {}
    }

    // MARK: Legacy crossovers

    /// An old crossover that cannot be converted still wins over everything else, as before E36 S12.
    func testAnUnconvertedOldCrossoverIsKeptAndBlocksAsBefore() throws {
        let app = try launch()
        let plain = try XCTUnwrap(app.profiles.selectedSystemProfileID)
        // E36 S14: the other system holds a crossover, as one without would not be applied over the old drivers.
        // Its channels follow the old outputs (lows on 1 and 2, highs on 3 and 4).
        func ep(_ channel: UInt32) -> PhysicalOutputEndpoint {
            PhysicalOutputEndpoint(deviceUID: "dac", channelIndex: channel)
        }
        let matching = try XCTUnwrap(SpeakerRoutingTemplate.twoWay.build(
            mains: [.init(lane: 0, name: "Left", endpoints: [ep(0), ep(2)]),
                    .init(lane: 1, name: "Right", endpoints: [ep(1), ep(3)])],
            crossoverHz: [2_000]))
        try setCrossover(matching, in: app)
        let legacyID = app.profiles.saveCurrentSystemProfile(named: "Legacy")
        var bass = BassManagementConfiguration()
        bass.enabled = false  // refused: the old routing needs bass management
        bass.physicalOutputMode = .biAmp
        bass.frequencyHz = 400
        try app.profiles.replaceSelectedSystemBassManagement(bass)
        let (_, legacy) = legacyTwoWay()
        try app.profiles.replaceSelectedSystemOutputRouting(legacy)

        let second = try launch()
        XCTAssertNil(second.profiles.lastErrorDescription)
        XCTAssertEqual(second.engine.multiOutputRoutingConfiguration, legacy)
        XCTAssertNil(second.engine.speakerRoutingConfiguration)
        XCTAssertFalse(second.profiles.selectedSystemProfileIsDirty)
        XCTAssertNil(second.profiles.storedCrossoverBlock)

        // A system with a crossover, then the old one, then back: each leaves nothing of the other.
        XCTAssertEqual(second.profiles.selectSystemProfile(plain), .applied)
        XCTAssertEqual(second.profiles.selectSystemProfile(legacyID), .applied)
        XCTAssertNil(second.engine.speakerRoutingConfiguration)
        XCTAssertEqual(second.profiles.selectSystemProfile(plain), .applied)
        XCTAssertNotEqual(second.engine.multiOutputRoutingConfiguration?.enabled, true)
        XCTAssertEqual(second.engine.speakerRoutingConfiguration, matching)
    }

    // MARK: Snapshots and backup

    func testASnapshotRestoreStoresTheCrossoverItPutsBack() throws {
        let app = try launch()
        let snapshots = ConfigurationSnapshotService(
            engine: app.engine, profiles: app.profiles,
            store: ConfigurationSnapshotStore(url: root.appendingPathComponent("snapshots.json")))
        try setCrossover(Self.active, in: app)
        let saved = snapshots.save(named: "Two way")
        try setCrossover(Self.routing(crossover: 3_000), in: app)
        try snapshots.restore(saved.id)
        XCTAssertNil(app.profiles.storedCrossoverBlock)
        XCTAssertEqual(try launch().engine.speakerRoutingConfiguration, Self.active)
    }

    func testABackupWithACrossoverOnAMissingDeviceAsksForMapping() throws {
        let app = try launch()
        try setCrossover(Self.active, in: app)
        let backup = app.profiles.makeBackupSnapshot()
        let other = try launch(devices: ["other"])
        let report = try other.profiles.restoreBackupSnapshot(backup, availableOutputUIDs: ["other"])
        XCTAssertEqual(report.hardwareMappingRequiredCount, 1)
        // Only the crossover names the second device here.
        try setCrossover(Self.routing(device: "other"), in: app)
        let elsewhere = try other.profiles.restoreBackupSnapshot(
            app.profiles.makeBackupSnapshot(), availableOutputUIDs: ["dac"])
        XCTAssertEqual(elsewhere.hardwareMappingRequiredCount, 1, "the crossover's own device asks for mapping")
        // On a Mac with the device it comes back with its crossover, and Start waits until it is loaded.
        let same = try launch(restore: false)
        _ = try same.profiles.restoreBackupSnapshot(backup, availableOutputUIDs: ["dac", "other"])
        XCTAssertThrowsError(try same.engine.start()) { assertBlocked($0) }
        try same.profiles.applySelectedLayersNow()
        XCTAssertEqual(same.engine.speakerRoutingConfiguration, Self.active)
    }

    /// The restored system is not selected while a device is missing, but the DAC that is there is still wired for it.
    func testARestoredCrossoverWaitingForItsDevicesRefusesStartOnItsOutput() throws {
        let app = try launch()
        try setCrossover(Self.active, in: app)
        app.profiles.associateSelectedSystemWithCurrentOutput()
        var backup = app.profiles.makeBackupSnapshot()
        let index = try XCTUnwrap(backup.systemProfiles.firstIndex { $0.id == backup.selectedSystemProfileID })
        backup.systemProfiles[index].state.associatedOutputUID = "gone"
        let target = try launch(devices: ["dac"])
        try target.profiles.replaceSelectedSystemSpeakerRouting(nil, lowerHighPass: .confirmed)
        _ = try target.profiles.restoreBackupSnapshot(backup, availableOutputUIDs: ["dac"])
        for next in [target, try launch(devices: ["dac"])] {
            XCTAssertNil(next.profiles.selectedSystemProfileID)
            XCTAssertThrowsError(try next.engine.start()) {
                assertBlocked($0)
                XCTAssertTrue($0.localizedDescription.contains("Playback System menu"), $0.localizedDescription)
            }
        }
        // On an output it does not feed there is nothing to protect.
        let elsewhere = try launch(devices: ["other"])
        XCTAssertNil(elsewhere.profiles.selectedSystemProfileID)
        XCTAssertNil(elsewhere.profiles.storedCrossoverBlock)
    }

    private func legacyTwoWay() -> (BassManagementConfiguration, MultiOutputRoutingConfiguration) {
        var bass = BassManagementConfiguration()
        bass.enabled = true
        bass.physicalOutputMode = .biAmp
        bass.frequencyHz = 400
        let buses: [SpeakerOutputBus] = [.leftLow, .rightLow, .leftHigh, .rightHigh]
        return (bass, MultiOutputRoutingConfiguration(enabled: true, routes: buses.enumerated().map { index, bus in
            SpeakerOutputRoute(
                name: bus.displayName, bus: bus,
                destination: PhysicalOutputEndpoint(deviceUID: "dac", channelIndex: UInt32(index)))
        }))
    }

    func testASnapshotRestoreStoresALegacyCrossoverBothWays() throws {
        let app = try launch()
        let snapshots = ConfigurationSnapshotService(
            engine: app.engine, profiles: app.profiles,
            store: ConfigurationSnapshotStore(url: root.appendingPathComponent("snapshots.json")))
        let plain = snapshots.save(named: "Plain")
        let (bass, legacy) = legacyTwoWay()
        try app.profiles.replaceSelectedSystemBassManagement(bass)
        try app.profiles.replaceSelectedSystemOutputRouting(legacy)
        let twoWay = snapshots.save(named: "Two way")

        try snapshots.restore(plain.id)
        XCTAssertNil(app.profiles.storedCrossoverBlock, "Start is not refused after leaving the crossover on purpose")
        XCTAssertNotEqual(try launch().engine.multiOutputRoutingConfiguration?.enabled, true)
        try snapshots.restore(twoWay.id)
        XCTAssertNil(app.profiles.storedCrossoverBlock)
        try assertConverted(app.engine, from: bass, legacy)
        try assertConverted(try launch().engine, from: bass, legacy)
    }

    /// A legacy routing without a crossover (full-range mains) stored under the restored active one would win at launch.
    func testASnapshotRestoreReplacesALegacyRoutingWithoutACrossover() throws {
        let app = try launch()
        let snapshots = ConfigurationSnapshotService(
            engine: app.engine, profiles: app.profiles,
            store: ConfigurationSnapshotStore(url: root.appendingPathComponent("snapshots.json")))
        try setCrossover(Self.active, in: app)
        let twoWay = snapshots.save(named: "Two way")
        try app.profiles.replaceSelectedSystemSpeakerRouting(nil, lowerHighPass: .confirmed)
        let buses: [SpeakerOutputBus] = [.leftFullRange, .rightFullRange]
        let mains = MultiOutputRoutingConfiguration(enabled: true, routes: buses.enumerated().map { index, bus in
            SpeakerOutputRoute(
                name: bus.displayName, bus: bus,
                destination: PhysicalOutputEndpoint(deviceUID: "dac", channelIndex: UInt32(index)))
        })
        try app.profiles.replaceSelectedSystemOutputRouting(mains)
        let fullRange = snapshots.save(named: "Mains")

        try snapshots.restore(twoWay.id)
        let second = try launch()
        XCTAssertEqual(second.engine.speakerRoutingConfiguration, Self.active)
        XCTAssertNotEqual(second.engine.multiOutputRoutingConfiguration?.enabled, true)
        XCTAssertNil(second.profiles.storedCrossoverBlock)
        try snapshots.restore(fullRange.id)
        XCTAssertEqual(try launch().engine.multiOutputRoutingConfiguration, mains)
    }

    func testASnapshotRestoreStoresTheBassManagementItsRoutingReads() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let app = try launch()
        let snapshots = ConfigurationSnapshotService(
            engine: app.engine, profiles: app.profiles,
            store: ConfigurationSnapshotStore(url: root.appendingPathComponent("snapshots.json")))
        var bass = BassManagementConfiguration()
        bass.enabled = true
        try app.profiles.replaceSelectedSystemBassManagement(bass)
        var withSub = Self.active
        withSub.speakers.append(RoutedSpeaker(name: "Sub", source: .sub(0), ways: [
            RoutedWay(name: "Sub", endpoint: PhysicalOutputEndpoint(deviceUID: "dac", channelIndex: 4))]))
        try app.profiles.replaceSelectedSystemSpeakerRouting(withSub)
        let saved = snapshots.save(named: "With bass")
        try app.profiles.replaceSelectedSystemSpeakerRouting(nil, lowerHighPass: .confirmed)
        try app.profiles.replaceSelectedSystemBassManagement(BassManagementConfiguration())
        try snapshots.restore(saved.id)
        let second = try launch()
        XCTAssertEqual(second.engine.bassManagementConfiguration, bass)
        try second.engine.start()
        XCTAssertEqual(second.builds.routings, [withSub])
    }

    // MARK: What is saved can always be loaded again (G66, G67)

    /// The engine holds the converted form of an old system, and nothing of the old one.
    private func assertConverted(
        _ engine: AudioIOEngine, from bass: BassManagementConfiguration, _ legacy: MultiOutputRoutingConfiguration,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        var old = PlaybackSystemState()
        old.bassManagement = bass
        old.outputRouting = legacy
        guard case .converted(let expected) = LegacyRoutingConversion.convert(old) else {
            return XCTFail("\(LegacyRoutingConversion.convert(old))", file: file, line: line)
        }
        XCTAssertEqual(engine.speakerRoutingConfiguration, expected.speakerRouting, file: file, line: line)
        XCTAssertNotEqual(engine.multiOutputRoutingConfiguration?.enabled, true, file: file, line: line)
        XCTAssertEqual(engine.bassManagementConfiguration, expected.bassManagement, file: file, line: line)
    }

    private func snapshotService(_ app: App) -> ConfigurationSnapshotService {
        ConfigurationSnapshotService(
            engine: app.engine, profiles: app.profiles,
            store: ConfigurationSnapshotStore(url: root.appendingPathComponent("snapshots.json")))
    }

    /// Stereo mains on the DAC, with a subwoofer when `subs` is 1. A profile with subs is only valid with bass management on.
    private static func deviceProfile(subs: UInt32 = 0) -> OutputDeviceProfileConfiguration {
        func ep(_ channel: UInt32) -> PhysicalOutputEndpoint { PhysicalOutputEndpoint(deviceUID: "dac", channelIndex: channel) }
        return OutputDeviceProfileConfiguration(
            enabled: true, programLayout: .stereo,
            speakerAssignments: [
                SemanticSpeakerOutputAssignment(role: .frontLeft, destination: ep(0)),
                SemanticSpeakerOutputAssignment(role: .frontRight, destination: ep(1)),
            ],
            subwooferAssignments: (0..<subs).map { PhysicalSubwooferOutputAssignment(index: $0, destination: ep(4 + $0)) })
    }

    private static func headphones() -> HeadphoneDeviceProfileConfiguration {
        var headphones = HeadphoneDeviceProfileConfiguration()
        headphones.enabled = true
        headphones.outputDeviceUID = "dac"
        headphones.name = testSuiteName("Pair")
        return headphones
    }

    private static func bassOn() -> BassManagementConfiguration {
        var bass = BassManagementConfiguration()
        bass.enabled = true
        return bass
    }

    /// The next launch: the system is still there and plays with its crossover.
    private func assertPlaysWithItsCrossoverAfterRelaunch(
        _ id: UUID?, _ label: String, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let next = try launch()
        XCTAssertEqual(next.profiles.selectedSystemProfileID, id, "\(label): dropped at launch", file: file, line: line)
        XCTAssertNil(next.profiles.lastErrorDescription, label, file: file, line: line)
        XCTAssertEqual(next.engine.speakerRoutingConfiguration, Self.active, label, file: file, line: line)
        do { try next.engine.start() } catch { XCTFail("\(label): \(error)", file: file, line: line) }
        XCTAssertEqual(next.builds.routings, [Self.active], label, file: file, line: line)
        next.engine.stop()
    }

    /// A crossover snapshot restored over a system that has since been given a device profile with a subwoofer.
    func testASnapshotRestoredOverADeviceProfileSurvivesTheRelaunch() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let app = try launch()
        // Another system first in the list: what a launch falls back to when the selected one is dropped.
        let id = app.profiles.saveCurrentSystemProfile(named: "Speakers")
        try setCrossover(Self.active, in: app)
        let snapshots = snapshotService(app)
        let twoWay = snapshots.save(named: "Two way")
        try setCrossover(nil, in: app)
        try app.profiles.replaceSelectedSystemBassManagement(Self.bassOn())
        try app.profiles.replaceSelectedSystemOutputDeviceProfile(Self.deviceProfile(subs: 1))
        let withSub = snapshots.save(named: "With sub")

        try snapshots.restore(twoWay.id)
        XCTAssertNil(app.profiles.selectedSystemProfile?.state.outputDeviceProfile)
        try assertPlaysWithItsCrossoverAfterRelaunch(id, "crossover")
        // And back: the profile, its bass management and no crossover.
        try snapshots.restore(withSub.id)
        let back = try launch()
        XCTAssertEqual(back.profiles.selectedSystemProfileID, id)
        XCTAssertEqual(back.engine.outputDeviceProfileConfiguration, Self.deviceProfile(subs: 1))
        XCTAssertEqual(back.engine.bassManagementConfiguration, Self.bassOn())
        XCTAssertNil(back.engine.speakerRoutingConfiguration)
        XCTAssertNil(back.profiles.storedCrossoverBlock)
    }

    /// The same for a legacy crossover, over a system that has since been given a device or a headphone profile.
    func testALegacySnapshotRestoredOverAnotherProfileSurvivesTheRelaunch() throws {
        for kind in ["device profile", "headphones"] {
            try? FileManager.default.removeItem(at: root.appendingPathComponent("profiles.json"))
            let app = try launch()
            let id = app.profiles.saveCurrentSystemProfile(named: "Speakers")
            let snapshots = snapshotService(app)
            let (bass, legacy) = legacyTwoWay()
            try app.profiles.replaceSelectedSystemBassManagement(bass)
            try app.profiles.replaceSelectedSystemOutputRouting(legacy)
            let twoWay = snapshots.save(named: "Legacy")
            try app.profiles.replaceSelectedSystemOutputRouting(nil)
            try app.profiles.replaceSelectedSystemBassManagement(BassManagementConfiguration())
            if kind == "headphones" {
                try app.profiles.replaceSelectedSystemHeadphoneDeviceProfile(Self.headphones())
            } else {
                try app.profiles.replaceSelectedSystemOutputDeviceProfile(Self.deviceProfile())
            }

            try snapshots.restore(twoWay.id)
            let next = try launch()
            XCTAssertEqual(next.profiles.selectedSystemProfileID, id, "\(kind): dropped at launch")
            try assertConverted(next.engine, from: bass, legacy)
            XCTAssertNil(next.profiles.storedCrossoverBlock, kind)
        }
    }

    /// The store cannot be written: the restore fails, and neither the engine nor the system keeps a part of it.
    func testASnapshotRestoreThatCannotBeStoredChangesNothing() throws {
        let app = try launch()
        try setCrossover(Self.active, in: app)
        let snapshots = snapshotService(app)
        let twoWay = snapshots.save(named: "Two way")
        try setCrossover(nil, in: app)
        try app.profiles.replaceSelectedSystemBassManagement(Self.bassOn())
        try app.profiles.replaceSelectedSystemOutputDeviceProfile(Self.deviceProfile(subs: 1))
        let engineBefore = app.profiles.captureSystemState()
        let storedBefore = app.profiles.selectedSystemProfile?.state
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: root.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path) }
        XCTAssertThrowsError(try snapshots.restore(twoWay.id))
        XCTAssertEqual(app.profiles.captureSystemState(), engineBefore)
        XCTAssertEqual(app.profiles.selectedSystemProfile?.state, storedBefore)
        XCTAssertNil(app.profiles.storedCrossoverBlock)
    }

    /// The same with a legacy crossover: the routing is not written on its own, so the last write is the one that fails.
    func testALegacySnapshotRestoreThatCannotBeStoredChangesNothing() throws {
        let app = try launch()
        let snapshots = snapshotService(app)
        let (bass, legacy) = legacyTwoWay()
        try app.profiles.replaceSelectedSystemBassManagement(bass)
        try app.profiles.replaceSelectedSystemOutputRouting(legacy)
        let twoWay = snapshots.save(named: "Legacy")
        try app.profiles.replaceSelectedSystemOutputRouting(nil)
        try app.profiles.replaceSelectedSystemBassManagement(BassManagementConfiguration())
        try app.profiles.replaceSelectedSystemOutputDeviceProfile(Self.deviceProfile())
        let engineBefore = app.profiles.captureSystemState()
        let storedBefore = app.profiles.selectedSystemProfile?.state
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: root.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path) }
        XCTAssertThrowsError(try snapshots.restore(twoWay.id))
        XCTAssertEqual(app.profiles.captureSystemState(), engineBefore)
        XCTAssertEqual(app.profiles.selectedSystemProfile?.state, storedBefore)
        XCTAssertNil(app.profiles.storedCrossoverBlock)
    }

    /// Deleting the selected system loads the next one (S6f, G62), so nothing of the deleted one is left to be saved.
    func testSavingAfterADeleteNeverMixesTwoSystems() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let app = try launch()
        let kept = try XCTUnwrap(app.profiles.selectedSystemProfileID)
        try setCrossover(Self.active, in: app)
        _ = app.profiles.saveCurrentSystemProfile(named: "With sub")
        try setCrossover(nil, in: app)
        try app.profiles.replaceSelectedSystemBassManagement(Self.bassOn())
        try app.profiles.replaceSelectedSystemOutputDeviceProfile(Self.deviceProfile(subs: 1))
        app.profiles.deleteSelectedSystemProfile()
        XCTAssertEqual(app.profiles.selectedSystemProfileID, kept)
        let stored = app.profiles.selectedSystemProfile?.state

        app.profiles.overwriteSelectedSystemProfile()
        XCTAssertEqual(app.profiles.selectedSystemProfile?.state, stored, "nothing of the deleted system is saved")
        XCTAssertNil(app.profiles.lastErrorDescription)
        try assertPlaysWithItsCrossoverAfterRelaunch(kept, "Save")
        let copy = app.profiles.saveCurrentSystemProfile(named: "Copy")
        XCTAssertEqual(app.profiles.selectedSystemProfile?.state, stored)
        try assertPlaysWithItsCrossoverAfterRelaunch(copy, "Save As")
    }

    /// A failed launch leaves a neutral engine. A Save then must not replace the system's other hardware settings.
    func testSavingWhileBlockedKeepsEverythingTheSystemStores() throws {
        let first = try launch()
        try setCrossover(Self.active, in: first)
        try first.profiles.replaceSelectedSystemOutputDeviceProfile(Self.deviceProfile())
        var processing = SpeakerDriverProcessingConfiguration()
        var high = SpeakerDriverBusProcessingConfiguration(bus: .leftHigh)
        high.trimDB = -6
        processing.replace(high)
        try first.profiles.replaceSelectedSystemSpeakerDriverProcessing(processing)
        let stored = first.profiles.selectedSystemProfile?.state
        XCTAssertNotNil(stored?.speakerDriverProcessing)

        let blocked = try launch(restore: false)
        blocked.profiles.overwriteSelectedSystemProfile()
        XCTAssertEqual(blocked.profiles.selectedSystemProfile?.state, stored)
        _ = blocked.profiles.saveCurrentSystemProfile(named: "Copy")
        XCTAssertEqual(blocked.profiles.selectedSystemProfile?.state, stored)
    }

    /// The one write path refuses any system the next launch would drop, whichever setter it comes from.
    func testASystemTheNextLaunchWouldDropIsNeverStored() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let app = try launch()
        try setCrossover(Self.active, in: app)
        let id = app.profiles.selectedSystemProfileID
        let stored = app.profiles.selectedSystemProfile?.state
        // Accepted by the engine, but a stored headphone profile must name its output.
        var unnamed = Self.headphones()
        unnamed.outputDeviceUID = nil
        XCTAssertThrowsError(try app.profiles.replaceSelectedSystemHeadphoneDeviceProfile(unnamed))
        XCTAssertEqual(app.profiles.selectedSystemProfile?.state, stored)
        XCTAssertNotEqual(app.engine.headphoneDeviceProfileConfiguration?.enabled, true, "the engine is put back too")
        // The same through a Save.
        try app.engine.replaceHeadphoneDeviceProfileConfiguration(unnamed)
        app.profiles.overwriteSelectedSystemProfile()
        XCTAssertEqual(app.profiles.selectedSystemProfile?.state, stored)
        XCTAssertNotNil(app.profiles.lastErrorDescription)
        try assertPlaysWithItsCrossoverAfterRelaunch(id, "refused writes")
    }

    // MARK: Edits while the crossover is not loaded (G68, G69)

    /// Every editor of the system's hardware is refused before it writes anything: no half of an edit is stored, and its
    /// own rollback, which starts from the engine's neutral settings, changes nothing either.
    func testEveryHardwareEditIsRefusedWholeWhileBlocked() throws {
        let first = try launch()
        try setCrossover(Self.active, in: first)
        try first.profiles.replaceSelectedSystemOutputDeviceProfile(Self.deviceProfile())
        let app = try launch(restore: false)
        let stored = try XCTUnwrap(app.profiles.selectedSystemProfile?.state)
        func check(_ label: String) {
            XCTAssertEqual(app.profiles.selectedSystemProfile?.state, stored, label)
            XCTAssertNil(app.engine.speakerRoutingConfiguration, "\(label): the crossover alone went to the engine")
            XCTAssertThrowsError(try app.engine.start(), label) { assertBlocked($0) }
        }
        let base = app.profiles.captureSystemState()
        let arrangement = SystemSetupArrangementPlanner.arrangement(
            deviceUID: "dac", detectedChannelCount: 8, channelsInUse: 2, choices: SystemSetupSpeakerChoices())
        XCTAssertThrowsError(try SystemArrangementApplier.apply(
            arrangement, base: base, topologyPreset: SystemSetupTopologyPreset.current(from: base),
            profiles: app.profiles, engine: app.engine)) { assertBlocked($0) }
        check("arrangement")

        let editor = SpeakersArrangementEditorModel(engine: app.engine, profiles: app.profiles)
        editor.chooseBass(.dspToSubOutputs)
        XCTAssertTrue((editor.message ?? "").contains("is not loaded"), editor.message ?? "no message")
        check("Speakers page arrangement editor")

        var document = try XCTUnwrap(app.profiles.selectedOutputSetupDocument(groupsEnabled: true))
        document.routing = Self.routing(crossover: 3_000)
        XCTAssertThrowsError(try app.profiles.replaceSelectedOutputSetupDocument(document, groupsEnabled: true)) {
            assertBlocked($0)
        }
        check("Output Routing page")

        XCTAssertThrowsError(try app.profiles.replaceSelectedSystemOutputDeviceProfile(nil)) { assertBlocked($0) }
        XCTAssertThrowsError(try app.profiles.replaceSelectedSystemHeadphoneDeviceProfile(Self.headphones())) { assertBlocked($0) }
        XCTAssertThrowsError(try app.profiles.editSelectedSystemHeadphoneList { _ in }) { assertBlocked($0) }
        XCTAssertThrowsError(
            try app.profiles.replaceSelectedSystemSpeakerDriverProcessing(SpeakerDriverProcessingConfiguration())) { assertBlocked($0) }
        // A legacy routing wins over the stored crossover: switching one on would play these outputs without it.
        let buses: [SpeakerOutputBus] = [.leftFullRange, .rightFullRange]
        XCTAssertThrowsError(try app.profiles.replaceSelectedSystemOutputRouting(MultiOutputRoutingConfiguration(
            enabled: true, routes: buses.enumerated().map { index, bus in
                SpeakerOutputRoute(
                    name: bus.displayName, bus: bus,
                    destination: PhysicalOutputEndpoint(deviceUID: "dac", channelIndex: UInt32(index)))
            }))) { assertBlocked($0) }
        check("single settings")
        // Loaded, the same edits work.
        XCTAssertNil(app.profiles.loadStoredCrossoverAgain())
        try app.profiles.replaceSelectedSystemOutputDeviceProfile(nil)
        XCTAssertNil(app.profiles.selectedSystemProfile?.state.outputDeviceProfile)
    }

    func testFullSetupDoesNotBeginWhileBlocked() throws {
        let rig = try OfflineSetupRig(rate: 48_000)
        defer { rig.tearDown() }
        try rig.profiles.replaceSelectedSystemSpeakerRouting(Self.routing(device: OfflineSetupRig.outputUID))
        // A saved, unfinished run must not be thrown away by the refusal.
        rig.model.begin()
        XCTAssertTrue(rig.model.isRunning, rig.model.message ?? "")
        rig.model.closeForLater()
        func reopened() -> SystemSetupFlowModel {
            SystemSetupFlowModel(
                engine: rig.engine, profiles: rig.profiles, microphone: rig.microphone, calibration: rig.calibration,
                sessions: SystemSetupSessionStore(directory: rig.root.appendingPathComponent("sessions")),
                roomProjectsDirectory: rig.root.appendingPathComponent("RoomCorrection"),
                abxDirectory: rig.root.appendingPathComponent("ABX"), abxSwitchHold: 0)
        }
        let stored = rig.profiles.selectedSystemProfile?.state
        let loaded = rig.engine.speakerRoutingConfiguration
        rig.engine.transport.setSpeakerRoutingConfiguration(nil)
        XCTAssertNotNil(rig.profiles.storedCrossoverBlock)
        for preset in [SystemSetupPreset.full, .simple] {
            let model = reopened()
            model.begin(preset: preset)
            XCTAssertFalse(model.isRunning)
            XCTAssertTrue((model.message ?? "").contains("is not loaded"), model.message ?? "no message")
            XCTAssertEqual(rig.profiles.selectedSystemProfile?.state, stored)
        }
        rig.engine.transport.setSpeakerRoutingConfiguration(loaded)
        let model = reopened()
        model.begin()
        XCTAssertEqual(model.message, "Resumed where you left off.")
        model.cancel()
    }

    /// The open editor still shows the first system when the second is loaded; its roles and limiters must be filled in
    /// on the second one's crossover, not the first's.
    func testAnOpenEditorNeverWritesOneSystemsCrossoverIntoAnother() throws {
        try requireGraduated(.activeCommissioning)
        func editor(_ app: App) -> HostedPage {
            let page = HostedPage(
                ProductionRoutingEditorView(engine: app.engine, profiles: app.profiles).frame(width: 1_000),
                size: CGSize(width: 1_000, height: 3_000))
            page.settle(0.4)
            return page
        }
        let first = try launch()
        let second = try XCTUnwrap(first.profiles.selectedSystemProfileID)
        try setCrossover(Self.routing(crossover: 3_000), in: first)
        withExtendedLifetime(editor(first)) {}  // fills in what it needs, so nothing is left to change
        let stored = try XCTUnwrap(first.profiles.selectedSystemProfile?.state.speakerRouting)
        _ = first.profiles.saveCurrentSystemProfile(named: "Blocked")
        try first.profiles.replaceSelectedSystemSpeakerRouting(Self.active)

        let app = try launch(restore: false)
        XCTAssertNotNil(app.profiles.storedCrossoverBlock)
        let page = editor(app)
        XCTAssertEqual(app.profiles.selectSystemProfile(second), .applied)
        page.settle(0.4)
        XCTAssertEqual(app.profiles.selectedSystemProfile?.state.speakerRouting, stored)
        XCTAssertEqual(app.engine.speakerRoutingConfiguration, stored)
        withExtendedLifetime(page) {}
    }

    /// E39 S6h (G82): the same with both systems loaded in turn, there and back, under one open editor.
    func testAnOpenEditorStoresNothingInEitherOfTwoLoadedSystems() throws {
        try requireGraduated(.activeCommissioning)
        func editor(_ app: App) -> HostedPage {
            let page = HostedPage(
                ProductionRoutingEditorView(engine: app.engine, profiles: app.profiles).frame(width: 1_000),
                size: CGSize(width: 1_000, height: 3_000))
            page.settle(0.4)
            return page
        }
        let app = try launch()
        let first = try XCTUnwrap(app.profiles.selectedSystemProfileID)
        try setCrossover(Self.active, in: app)
        withExtendedLifetime(editor(app)) {}  // fills in what it needs, so nothing is left to change
        let firstState = try XCTUnwrap(app.profiles.selectedSystemProfile?.state)
        _ = app.profiles.saveCurrentSystemProfile(named: "Second")
        let second = try XCTUnwrap(app.profiles.selectedSystemProfileID)
        XCTAssertNotEqual(first, second)
        try setCrossover(Self.routing(crossover: 3_000), in: app)
        withExtendedLifetime(editor(app)) {}
        let secondState = try XCTUnwrap(app.profiles.selectedSystemProfile?.state)
        XCTAssertNotEqual(firstState.speakerRouting, secondState.speakerRouting)

        let page = editor(app)
        for (system, state) in [(first, firstState), (second, secondState), (first, firstState)] {
            XCTAssertEqual(app.profiles.selectSystemProfile(system), .applied)
            page.settle(0.4)
            XCTAssertEqual(app.engine.speakerRoutingConfiguration, state.speakerRouting)
            let stored = Dictionary(uniqueKeysWithValues: app.profiles.systemProfiles.map { ($0.id, $0.state.speakerRouting) })
            XCTAssertEqual(stored[first], firstState.speakerRouting)
            XCTAssertEqual(stored[second], secondState.speakerRouting)
        }
        withExtendedLifetime(page) {}
    }

    /// The system names another output, which can only change while stopped. The refusal must not stop playback or load it.
    func testARestoreThatNeedsAnotherOutputIsRefusedWithoutStoppingPlayback() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let app = try launch()
        try setCrossover(Self.active, in: app)
        app.profiles.useSelectedSystem(for: OutputKey(deviceUID: "other"))
        _ = app.profiles.saveCurrentSystemProfile(named: "Second")
        let playing = Self.routing(crossover: 3_000)
        try setCrossover(playing, in: app)
        try app.engine.start()
        var restarts = 0
        app.engine.transport.setupChangeRestart = { restarts += 1 }
        let second = app.profiles.selectedSystemProfileID
        app.profiles.deleteSelectedSystemProfile()
        XCTAssertEqual(app.profiles.selectedSystemProfileID, second, "the next system cannot be loaded, so this one stays")
        XCTAssertEqual(app.engine.speakerRoutingConfiguration, playing)
        app.profiles.useSelectedSystem(for: OutputKey(deviceUID: "other"))
        XCTAssertThrowsError(try app.profiles.applySelectedLayersNow()) {
            guard case ProductProfileError.outputChangeRequiresIdle = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(app.engine.lifecycleState, .running)
        XCTAssertEqual(app.engine.routeConfiguration.selectedOutputUID, "dac")
        XCTAssertEqual(app.engine.speakerRoutingConfiguration, playing)
        XCTAssertEqual(restarts, 0)
    }

    /// Earlier versions kept the routing migrated from a legacy one after it was switched off, and never applied it.
    func testALeftoverRoutingInAnOlderFileIsNotApplied() throws {
        let app = try launch()
        try setCrossover(Self.active, in: app)
        let url = root.appendingPathComponent("profiles.json")
        var archive = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        XCTAssertEqual(archive["storesCrossovers"] as? Bool, true)
        archive["storesCrossovers"] = nil
        try JSONSerialization.data(withJSONObject: archive).write(to: url)
        // A version that old never wrote the list of stored crossovers either (S6f, G71).
        try FileManager.default.removeItem(at: root.appendingPathComponent("profiles.crossovers.json"))
        let next = try launch()
        XCTAssertNil(next.engine.speakerRoutingConfiguration)
        XCTAssertNil(next.profiles.storedCrossoverBlock)
        var backup = app.profiles.makeBackupSnapshot()
        backup.storesCrossovers = nil
        _ = try next.profiles.restoreBackupSnapshot(backup, availableOutputUIDs: ["dac", "other"])
        XCTAssertNil(next.profiles.selectedSystemProfile?.state.speakerRouting)
    }

    // MARK: Upgrade notice and pages

    private func scratchDefaults() throws -> UserDefaults {
        let name = testSuiteName("StoredCrossoverTests-\(UUID().uuidString)")
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: name) }
        return try XCTUnwrap(UserDefaults(suiteName: name))
    }

    func testTheUpgradeNoticeShowsOnlyWhereACrossoverWasConfirmedAndIsNotStored() throws {
        let defaults = try scratchDefaults()
        let app = try launch()
        app.engine.transport.setCommissioningConfirmations(SpeakerCommissioningConfirmations())
        XCTAssertNil(app.profiles.lostCrossoverNotice(defaults: defaults))
        var known = SpeakerCommissioningConfirmations()
        known.confirm(Self.active.allWays.map(\.id), in: Self.active, deviceUID: "dac")
        app.engine.transport.setCommissioningConfirmations(known)
        XCTAssertNotNil(app.profiles.lostCrossoverNotice(defaults: defaults))
        XCTAssertNil(app.profiles.storedCrossoverBlock, "a notice never refuses Start")
        app.profiles.dismissLostCrossoverNotice(defaults: defaults)
        XCTAssertNil(app.profiles.lostCrossoverNotice(defaults: defaults))
        let fresh = try scratchDefaults()
        XCTAssertNotNil(app.profiles.lostCrossoverNotice(defaults: fresh))
        try setCrossover(Self.active, in: app)
        XCTAssertNil(app.profiles.lostCrossoverNotice(defaults: fresh))
    }

    /// The editor fills in missing roles and limiters when it opens. While the crossover is not loaded that would put it in
    /// the engine without the rest of its system, only because the page was looked at.
    func testOpeningTheEditorNeverLoadsTheCrossover() throws {
        let flags = FeatureFlags()
        try requireGraduated(.activeCommissioning)
        XCTAssertTrue(flags.isEnabled(.activeCommissioning))
        let app = try launch()
        try setCrossover(Self.active, in: app)
        let blocked = try launch(restore: false)
        func open() {
            let page = HostedPage(
                ProductionRoutingEditorView(engine: blocked.engine, profiles: blocked.profiles).frame(width: 1_000),
                size: CGSize(width: 1_000, height: 3_000))
            page.settle(0.4)
        }
        open()
        XCTAssertNil(blocked.engine.speakerRoutingConfiguration)
        XCTAssertEqual(blocked.profiles.selectedSystemProfile?.state.speakerRouting, Self.active)
        XCTAssertNotNil(blocked.profiles.storedCrossoverBlock)
        // Loaded, it fills them in as before.
        XCTAssertNil(blocked.profiles.loadStoredCrossoverAgain())
        open()
        XCTAssertNotEqual(blocked.engine.speakerRoutingConfiguration, Self.active)
        XCTAssertNil(blocked.profiles.storedCrossoverBlock)
    }

    /// SwiftUI draws the buttons itself and the hosted harness cannot see them, so the card is checked by its reason text
    /// and its laid-out width; what each button calls is covered by `testBothWaysOutOfTheBlockWork`.
    func testTheBlockCardShowsTheReasonWithinThePageAndGoesAway() throws {
        let app = try launchBlocked()
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            let width = size.width - 280
            let page = HostedPage(
                VStack(spacing: 0) {
                    StoredCrossoverBanner(engine: app.engine, profiles: app.profiles)
                    StoredCrossoverBlockCard(engine: app.engine, profiles: app.profiles)
                }.frame(width: width),
                size: CGSize(width: width, height: 500))
            XCTAssertTrue(page.selectableTexts.contains { $0.text.contains("“Active”") }, "the reason is shown")
            XCTAssertLessThanOrEqual(page.hosting.fittingSize.width, width + 0.5)
            XCTAssertLessThan(page.hosting.fittingSize.height, 260, "no dead space, and the reason wraps at \(size.width)")
        }
        let page = HostedPage(
            StoredCrossoverBlockCard(engine: app.engine, profiles: app.profiles), size: CGSize(width: 1_000, height: 400))
        XCTAssertFalse(page.selectableTexts.isEmpty)
        try app.profiles.removeStoredCrossover(defaults: try scratchDefaults())
        page.settle()
        XCTAssertTrue(page.selectableTexts.isEmpty, "the card goes away")
    }
}

// MARK: - E36 S12 part 2 (G77): old physical routing

extension StoredCrossoverTests {
    /// Stores an old bi-amp system as the old app left it: nothing beside the old routing, driver settings per bus.
    /// With bass management off the conversion refuses the system, while the page's rebuild can still take it.
    private func storeOldSystem(_ app: App, limiter: Double? = -6, bassOn: Bool = true) throws {
        var (bass, legacy) = legacyTwoWay()
        bass.enabled = bassOn
        try app.engine.replaceSpeakerDriverProcessingConfiguration(SpeakerDriverProcessingConfiguration(
            buses: legacy.routes.map {
                SpeakerDriverBusProcessingConfiguration(
                    bus: $0.bus, enabled: true, trimDB: -3, delayMilliseconds: 1,
                    limiterEnabled: limiter != nil, limiterThresholdDBFS: limiter ?? -3)
            }))
        try app.engine.replaceBassManagementConfiguration(bass)
        try app.engine.replaceMultiOutputRoutingConfiguration(legacy)
        app.profiles.overwriteSelectedSystemProfile()
        XCTAssertEqual(app.profiles.selectedSystemProfile?.state.outputRouting, legacy)
    }

    private func switchBassOff(_ app: App) throws {
        var bass = app.engine.bassManagementConfiguration
        bass.enabled = false
        try app.profiles.replaceSelectedSystemBassManagement(bass)
    }

    private func pageModel(_ app: App) -> OutputRoutingPageModel {
        let engine = app.engine, profiles = app.profiles
        let model = OutputRoutingPageModel(
            load: { profiles.selectedOutputSetupDocument() },
            store: { try profiles.replaceSelectedOutputSetupDocument($0) },
            legacy: {
                LegacyRoutingNotice.make(
                    routing: engine.multiOutputRoutingConfiguration, bassManagement: engine.bassManagementConfiguration,
                    driverProcessing: engine.speakerDriverProcessingConfiguration,
                    reason: (profiles.selectedSystemProfile?.state).flatMap(LegacyRoutingConversion.refusal(of:)))
            },
            rebuildStore: { try profiles.rebuildSelectedSystemFromLegacyRouting($0) })
        model.reload(devices: engine.outputDevices)
        return model
    }

    func testAnOldSystemPlaysThroughItsConvertedRoutingFromTheNextLaunchOn() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let first = try launch()
        try storeOldSystem(first)

        let second = try launch()
        let routing = try XCTUnwrap(second.engine.speakerRoutingConfiguration)
        XCTAssertTrue(routing.enabled)
        XCTAssertNotEqual(second.engine.multiOutputRoutingConfiguration?.enabled, true)
        XCTAssertNil(second.engine.bassManagementConfiguration.physicalOutputMode)
        XCTAssertFalse(second.profiles.selectedSystemProfileIsDirty)
        try second.engine.start()
        XCTAssertEqual(second.builds.routings, [routing])
        second.engine.stop()

        let third = try launch()
        XCTAssertEqual(third.profiles.selectedSystemProfile?.state, second.profiles.selectedSystemProfile?.state)
        XCTAssertEqual(third.engine.speakerRoutingConfiguration, routing)

        // Edited and saved like any other crossover.
        var edited = routing
        edited.speakers[0].ways[0].trimDB -= 2
        try setCrossover(edited, in: third)
        XCTAssertEqual(try launch().engine.speakerRoutingConfiguration, edited)
    }

    func testARestoredBackupOfAnOldSystemConvertsAsALaunchDoes() throws {
        let first = try launch()
        try storeOldSystem(first)
        let backup = first.profiles.makeBackupSnapshot()
        let relaunched = try launch()
        let expected = try XCTUnwrap(relaunched.profiles.selectedSystemProfile?.state)

        try? FileManager.default.removeItem(at: root.appendingPathComponent("profiles.json"))
        let empty = try launch()
        _ = try empty.profiles.restoreBackupSnapshot(backup)
        let restored = empty.profiles.systemProfiles.first { $0.id == relaunched.profiles.selectedSystemProfileID }
        XCTAssertEqual(restored?.state, expected)
    }

    /// The converted 400 Hz tweeter keeps its old corner through a relaunch and a snapshot, and naming it a tweeter on
    /// the measurement card does not turn that corner into the driver's limit.
    func testAConvertedTweetersOldCornerSurvivesAndTheCardDoesNotAdoptIt() throws {
        let first = try launch()
        try storeOldSystem(first)
        let second = try launch()
        func tweeter(_ app: App) throws -> RoutedWay {
            try XCTUnwrap(app.profiles.selectedSystemProfile?.state.speakerRouting?.speakers[0].ways.last)
        }
        func assertInherited(_ app: App, _ label: String) throws {
            let way = try tweeter(app)
            XCTAssertEqual(way.inheritedLowestSafeHz, 400, label)
            XCTAssertNil(way.lowestSafeHz, label)
            XCTAssertEqual(way.roleInferred, true, label)
        }
        try assertInherited(second, "converted")
        try assertInherited(try launch(), "reloaded")

        let third = try launch()
        let snapshots = ConfigurationSnapshotService(
            engine: third.engine, profiles: third.profiles,
            store: ConfigurationSnapshotStore(url: root.appendingPathComponent("snapshots.json")))
        let saved = snapshots.save(named: "Converted")
        var changed = try XCTUnwrap(third.engine.speakerRoutingConfiguration)
        changed.speakers[0].ways[0].trimDB -= 2
        try setCrossover(changed, in: third)
        try snapshots.restore(saved.id)
        try assertInherited(third, "snapshot restore")

        let backup = third.profiles.makeBackupSnapshot()
        try? FileManager.default.removeItem(at: root.appendingPathComponent("profiles.json"))
        let empty = try launch()
        _ = try empty.profiles.restoreBackupSnapshot(backup)
        let restored = empty.profiles.systemProfiles.compactMap { $0.state.speakerRouting?.speakers.first?.ways.last }
        XCTAssertEqual(restored.compactMap(\.inheritedLowestSafeHz), [400], "backup restore")
        XCTAssertEqual(restored.compactMap(\.lowestSafeHz), [], "backup restore")

        let stored = try XCTUnwrap(third.profiles.selectedSystemProfile?.state)
        let id = try tweeter(third).id
        let driver = try XCTUnwrap(third.profiles.labUnnamedDrivers.first { $0.wayID == id })
        XCTAssertThrowsError(try third.profiles.nameDriver(driver, as: .tweeter)) {
            XCTAssertTrue($0.localizedDescription.contains("lowest safe frequency"), $0.localizedDescription)
        }
        XCTAssertEqual(third.profiles.selectedSystemProfile?.state, stored)
        try third.profiles.nameDriver(driver, as: .fullRange)
        let named = try tweeter(third)
        XCTAssertNil(named.inheritedLowestSafeHz)
        XCTAssertNil(named.lowestSafeHz)
        XCTAssertTrue(named.isDriverTypeKnown)
    }

    func testARefusedOldSystemIsKeptAndTheRebuildWorks() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let first = try launch()
        try storeOldSystem(first, bassOn: false)
        let stored = try XCTUnwrap(first.profiles.selectedSystemProfile?.state)

        let second = try launch()
        XCTAssertEqual(second.profiles.selectedSystemProfile?.state, stored, "kept as it was")
        XCTAssertNotNil(LegacyRoutingConversion.refusal(of: stored))
        let model = pageModel(second)
        XCTAssertNotNil(model.legacyNotice?.reason)
        XCTAssertNil(model.legacyNotice?.rebuildRefusal)
        model.rebuildFromLegacyRouting()
        XCTAssertNil(model.errorText)
        XCTAssertTrue(model.rebuildNotes.contains { $0.contains("old crossover was off") }, "\(model.rebuildNotes)")
        let routing = try XCTUnwrap(second.engine.speakerRoutingConfiguration)
        XCTAssertNotEqual(second.engine.multiOutputRoutingConfiguration?.enabled, true)
        for way in routing.speakers.flatMap(\.ways) {
            XCTAssertTrue(way.highPass != nil || way.lowPass != nil, "\(way.name) would play full range")
            XCTAssertEqual(way.trimDB, -3, way.name)
            XCTAssertEqual(way.delayMilliseconds, 1, way.name)
            XCTAssertEqual(way.limiter?.ceilingDB ?? 0, -6, accuracy: 6, way.name)
            XCTAssertLessThanOrEqual(way.limiter?.ceilingDB ?? 0, -6, way.name)
        }
        try second.engine.start()
        second.engine.stop()
        let third = try launch()
        XCTAssertEqual(third.engine.speakerRoutingConfiguration, routing)
        XCTAssertNil(LegacyRoutingConversion.refusal(of: try XCTUnwrap(third.profiles.selectedSystemProfile?.state)))
    }

    /// E36 S14 (G92): the production rebuild of lone old Low outputs, with the old crossover gone, is refused on
    /// normal capture, also after a relaunch, until the editor's Confirm names each driver full range.
    func testARebuiltLoneLowOutputIsRefusedOnCaptureUntilConfirmed() throws {
        try requireGraduated(.multiDAC)
        let first = try launch()
        var (bass, legacy) = legacyTwoWay()
        bass.physicalOutputMode = nil
        legacy.routes.removeAll { $0.bus == .leftHigh || $0.bus == .rightHigh }
        try first.engine.replaceBassManagementConfiguration(bass)
        try first.engine.replaceMultiOutputRoutingConfiguration(legacy)
        first.profiles.overwriteSelectedSystemProfile()

        let second = try launch()
        let page = pageModel(second)
        page.rebuildFromLegacyRouting()
        XCTAssertNil(page.errorText)
        XCTAssertThrowsError(try second.engine.start()) { XCTAssertTrue($0 is SeparateDriversNeedDriverError, "\($0)") }

        let third = try launch()
        XCTAssertThrowsError(try third.engine.start()) { XCTAssertTrue($0 is SeparateDriversNeedDriverError, "\($0)") }
        DriverPathForTests.engage()  // The driver path does not make a guess into a full-range speaker.
        XCTAssertThrowsError(try third.engine.start()) { XCTAssertTrue($0 is UnnamedRebuiltDriverError, "\($0)") }
        DriverPathForTests.release()
        let editor = SpeakerRoutingEditorModel(
            configuration: try XCTUnwrap(third.engine.speakerRoutingConfiguration),
            context: SpeakerRoutingContext(programLanes: 2, subwoofers: 0, sampleRate: 48_000, enforceDriverRoles: true))
        for speaker in editor.configuration.speakers {
            editor.confirmRole(way: speaker.ways[0].id, speaker: speaker.id)
            XCTAssertNil(editor.roleRefusal)
        }
        try third.profiles.replaceSelectedSystemSpeakerRouting(editor.configuration)
        try third.engine.start()
        third.engine.stop()
        try launch().engine.start()
    }

    /// E36 S14 (G84): an old routing turned off before it could convert leaves its crossover mode and driver settings,
    /// which refuse a routed start. Saving a new speaker setup removes them, from either place that saves one.
    func testANewSpeakerSetupRemovesWhatATurnedOffOldRoutingLeft() throws {
        DriverPathForTests.engage()
        try requireGraduated(.multiDAC)
        for fromEditor in [true, false] {
            try? FileManager.default.removeItem(at: root.appendingPathComponent("profiles.json"))
            let first = try launch()
            try storeOldSystem(first, bassOn: false)
            var off = try XCTUnwrap(first.engine.multiOutputRoutingConfiguration)
            off.enabled = false
            try first.profiles.replaceSelectedSystemOutputRouting(off)

            let second = try launch()
            XCTAssertNotNil(second.engine.bassManagementConfiguration.physicalOutputMode)
            XCTAssertFalse(second.engine.speakerDriverProcessingConfiguration.isNeutral)
            let before = SpeakerSetupState.capture(engine: second.engine, profiles: second.profiles)
            let drivers = second.engine.speakerDriverProcessingConfiguration
            if fromEditor {
                try second.profiles.replaceSelectedSystemSpeakerRouting(Self.active)
            } else {
                var target = SpeakerSetupState()
                target.routing = .captured(Self.active)
                try second.profiles.changeSetup(target)
            }
            XCTAssertNil(second.engine.bassManagementConfiguration.physicalOutputMode, "editor \(fromEditor)")
            XCTAssertTrue(second.engine.speakerDriverProcessingConfiguration.isNeutral, "editor \(fromEditor)")
            try second.engine.start()
            second.engine.stop()
            let third = try launch()
            XCTAssertNil(third.profiles.selectedSystemProfile?.state.speakerDriverProcessing)
            XCTAssertNil(third.profiles.selectedSystemProfile?.state.bassManagement.physicalOutputMode)
            try third.engine.start()
            third.engine.stop()
            guard !fromEditor else { continue }
            // Going back (a setup Cancel) brings the old driver settings with the old setup.
            try second.profiles.changeSetup(before, intent: .restore)
            XCTAssertEqual(second.engine.speakerDriverProcessingConfiguration, drivers)
            XCTAssertEqual(second.profiles.selectedSystemProfile?.state.speakerDriverProcessing, drivers)
        }
    }

    func testARebuildThatCannotKeepALimiterSaysSoAndChangesNothing() throws {
        try requireGraduated(.multiDAC)
        let first = try launch()
        try storeOldSystem(first, limiter: -25)
        let app = try launch()
        let before = app.profiles.selectedSystemProfile?.state
        let model = pageModel(app)
        XCTAssertTrue(model.legacyNotice?.rebuildRefusal?.contains("limiter") == true)
        model.rebuildFromLegacyRouting()
        XCTAssertTrue(model.errorText?.contains("limiter") == true, model.errorText ?? "")
        XCTAssertEqual(app.profiles.selectedSystemProfile?.state, before)
        XCTAssertNil(app.engine.speakerRoutingConfiguration)
    }

    func testAFailedRebuildChangesNothing() throws {
        try requireGraduated(.multiDAC)
        let first = try launch()
        try storeOldSystem(first, bassOn: false)
        let app = try launch()
        let engineBefore = app.profiles.captureSystemState()
        let storedBefore = app.profiles.selectedSystemProfile?.state
        let model = pageModel(app)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: root.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path) }
        model.rebuildFromLegacyRouting()
        XCTAssertNotNil(model.errorText)
        XCTAssertEqual(app.profiles.captureSystemState(), engineBefore)
        XCTAssertEqual(app.profiles.selectedSystemProfile?.state, storedBefore)
    }

    func testTurningARefusedOldRoutingOffLetsTheSystemStart() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let first = try launch()
        try storeOldSystem(first, limiter: -25)
        let app = try launch()
        try app.profiles.turnOffOldRoutingOfSelectedSystem()
        XCTAssertNotEqual(app.engine.multiOutputRoutingConfiguration?.enabled, true)
        XCTAssertNil(app.engine.bassManagementConfiguration.physicalOutputMode)
        XCTAssertTrue(app.engine.speakerDriverProcessingConfiguration.isNeutral)
        // It reaches the transport build (the fake refuses every unrouted one): nothing about the old setup stops it.
        XCTAssertThrowsError(try app.engine.start()) { XCTAssertTrue($0 is UnroutedBuild, "\($0)") }
        // And speakers set up afterwards play.
        try switchBassOff(app)  // the routing pages switch it with the speakers; `setCrossover` does not
        try setCrossover(Self.active, in: app)
        let third = try launch()
        XCTAssertNil(third.engine.bassManagementConfiguration.physicalOutputMode)
        try third.engine.start()
        XCTAssertEqual(third.engine.lifecycleState, .running)
    }

    /// A system turned off before the old settings went with it: its driver limits are not silently left out of a
    /// routed start, and saving a new speaker setup removes them (E36 G84).
    func testLeftoverDriverSettingsRefuseARoutedStartUntilASetupIsSaved() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let app = try launch()
        try storeOldSystem(app, limiter: -25)
        var off = try XCTUnwrap(app.engine.multiOutputRoutingConfiguration)
        off.enabled = false
        try app.profiles.replaceSelectedSystemOutputRouting(off)
        try switchBassOff(app)
        try app.engine.replaceSpeakerRoutingConfiguration(Self.active)
        XCTAssertThrowsError(try app.engine.start()) { XCTAssertTrue($0 is LiveNChannelTransportError, "\($0)") }
        app.engine.stop()
        try app.engine.replaceSpeakerRoutingConfiguration(nil)
        try setCrossover(Self.active, in: app)
        XCTAssertTrue(app.engine.speakerDriverProcessingConfiguration.isNeutral)
        try app.engine.start()
    }

    func testAFailedTurnOffChangesNothing() throws {
        let first = try launch()
        try storeOldSystem(first, limiter: -25)
        let app = try launch()
        let engineBefore = app.profiles.captureSystemState()
        let storedBefore = app.profiles.selectedSystemProfile?.state
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: root.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path) }
        XCTAssertThrowsError(try app.profiles.turnOffOldRoutingOfSelectedSystem())
        XCTAssertEqual(app.profiles.captureSystemState(), engineBefore)
        XCTAssertEqual(app.profiles.selectedSystemProfile?.state, storedBefore)
    }
}
