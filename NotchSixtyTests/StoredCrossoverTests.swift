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
        let active = app.profiles.saveCurrentSystemProfile(named: "Active")
        try setCrossover(Self.active, in: app)

        XCTAssertEqual(app.profiles.selectSystemProfile(plain), .applied)
        XCTAssertNotEqual(app.engine.speakerRoutingConfiguration?.enabled, true, "the other system's crossover must go")
        XCTAssertEqual(app.profiles.selectSystemProfile(active), .applied)
        XCTAssertEqual(app.engine.speakerRoutingConfiguration, Self.active)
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
        let app = try launch()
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

    func testALegacyCrossoverWinsAndItsMigratedRoutingIsNotAppliedBesideIt() throws {
        let app = try launch()
        let plain = try XCTUnwrap(app.profiles.selectedSystemProfileID)
        let legacyID = app.profiles.saveCurrentSystemProfile(named: "Legacy")
        var bass = BassManagementConfiguration()
        bass.enabled = true
        bass.physicalOutputMode = .biAmp
        bass.frequencyHz = 400
        try app.profiles.replaceSelectedSystemBassManagement(bass)
        let buses: [SpeakerOutputBus] = [.leftLow, .rightLow, .leftHigh, .rightHigh]
        let legacy = MultiOutputRoutingConfiguration(enabled: true, routes: buses.enumerated().map { index, bus in
            SpeakerOutputRoute(
                name: bus.displayName, bus: bus,
                destination: PhysicalOutputEndpoint(deviceUID: "dac", channelIndex: UInt32(index)))
        })
        try app.profiles.replaceSelectedSystemOutputRouting(legacy)

        let second = try launch()
        XCTAssertNil(second.profiles.lastErrorDescription)
        XCTAssertEqual(second.engine.multiOutputRoutingConfiguration, legacy)
        XCTAssertNil(second.engine.speakerRoutingConfiguration)
        XCTAssertNotNil(second.profiles.selectedSystemProfile?.state.speakerRouting, "migrated beside it, as before")
        XCTAssertFalse(second.profiles.selectedSystemProfileIsDirty)
        XCTAssertNil(second.profiles.storedCrossoverBlock)

        // A system with a crossover, then the legacy one, then back: each leaves nothing of the other.
        XCTAssertEqual(second.profiles.selectSystemProfile(plain), .applied)
        try setCrossover(Self.active, in: second)
        XCTAssertEqual(second.profiles.selectSystemProfile(legacyID), .applied)
        XCTAssertNil(second.engine.speakerRoutingConfiguration)
        XCTAssertEqual(second.profiles.selectSystemProfile(plain), .applied)
        XCTAssertNotEqual(second.engine.multiOutputRoutingConfiguration?.enabled, true)
        XCTAssertEqual(second.engine.speakerRoutingConfiguration, Self.active)

        // Not loaded: refused, and a Save keeps it.
        XCTAssertEqual(second.profiles.selectSystemProfile(legacyID), .applied)
        let blocked = try launch(restore: false)
        XCTAssertThrowsError(try blocked.engine.start()) { assertBlocked($0) }
        blocked.profiles.overwriteSelectedSystemProfile()
        XCTAssertEqual(blocked.profiles.selectedSystemProfile?.state.outputRouting, legacy)
        XCTAssertThrowsError(try blocked.profiles.replaceSelectedSystemSpeakerRouting(Self.active)) { assertBlocked($0) }
        XCTAssertThrowsError(
            try blocked.profiles.replaceSelectedSystemBassManagement(BassManagementConfiguration())) { assertBlocked($0) }
        XCTAssertEqual(blocked.profiles.selectedSystemProfile?.state.bassManagement, bass, "its settings are kept")
        try blocked.profiles.removeStoredCrossover(defaults: try scratchDefaults())
        XCTAssertNil(blocked.profiles.storedCrossoverBlock)
        XCTAssertNil(blocked.profiles.selectedSystemProfile?.state.activeSpeakerRouting, "the migrated copy goes with it")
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
        XCTAssertEqual(try launch().engine.multiOutputRoutingConfiguration, legacy)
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
            XCTAssertEqual(next.engine.multiOutputRoutingConfiguration, legacy, kind)
            XCTAssertEqual(next.engine.bassManagementConfiguration, bass, kind)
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
