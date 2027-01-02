import CoreAudio
import SwiftUI
import XCTest
@testable import NotchSixty

/// E39 S6f part 2: the gaps left by the one commit path. Every test drives the production engine, profile controller and
/// file; only the devices, their volume controls and the routed session's Core Audio are fakes.
@MainActor
final class SetupChangeGapTests: XCTestCase {
    private let flags = FeatureFlags()
    private var root: URL!
    private var engines: [AudioIOEngine] = []

    override func setUp() async throws {
        flags.setEnabled(true, for: .multiDAC)
        root = FileManager.default.temporaryDirectory.appendingPathComponent("NotchSixty-E39S6f2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        DriverPathForTests.release()
        for engine in engines {
            engine.transport.setupWriteObserverForTesting = nil
            engine.transport.setupChangeRunning = false
            engine.stop()
            engine.transport.routedSessionFactoryForTesting = nil
            engine.transport.buildTransportInterceptorForTesting = nil
        }
        engines = []
        flags.resetOverrides()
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
        var owner: pid_t?
        /// Refuses the listener that a start adds once its session is built.
        var refusesListener = false
        func start() throws {}
        func monitorSampleRate(of deviceID: AudioDeviceID?) throws { if refusesListener, deviceID != nil { throw Injected() } }
        func monitorMemberSampleRates(of deviceIDs: [AudioDeviceID]) throws {}
        func monitorExclusiveAccess(of deviceID: AudioDeviceID, onChange: @escaping () -> Void) throws {}
        func exclusiveAccessOwner(of deviceID: AudioDeviceID) -> pid_t? { owner }
        func removeSelectedOutputSampleRateMonitor() {}
        func stop() {}
    }

    /// The device's own mute and volume, per device.
    private final class Volume: MasterVolumeDeviceControlling {
        var onExternalChange: (() -> Void)?
        var levels: [AudioDeviceID: Double] = [:]
        var loudest: [AudioDeviceID: Double] = [:]
        var muted: Set<AudioDeviceID> = []
        var hasMute = true
        var refusesUnmute = false
        var ignoresLevelsAbove: Double?
        var writes = 0
        var levelsWritten: [Double] = []
        /// Runs when a mute is taken off, with the level the device then plays at.
        var unmuted: ((Double) -> Void)?
        /// Before each write.
        var willWrite: (() -> Void)?
        /// The same hardware after the app has gone.
        func afterTheApp() -> Volume {
            let volume = Volume()
            (volume.levels, volume.loudest, volume.muted, volume.hasMute) = (levels, loudest, muted, hasMute)
            return volume
        }
        /// The device applies a write only when `land()` runs, after the read back.
        var late = false
        private var pending: [() -> Void] = []
        func land() { late = false; pending.forEach { $0() }; pending = [] }
        func inspect(deviceID: AudioDeviceID) throws -> MasterVolumeDeviceSnapshot {
            var snapshot = MasterVolumeDeviceSnapshot(
                capabilities: MasterVolumeDeviceCapabilities(
                    volumeReadable: true, volumeWritable: true, muteReadable: hasMute, muteWritable: hasMute),
                level: levels[deviceID] ?? 0.7, muted: hasMute ? muted.contains(deviceID) : nil)
            if let loudest = loudest[deviceID] { snapshot.loudestLevel = loudest }
            return snapshot
        }
        func setVolume(_ level: Double, deviceID: AudioDeviceID) throws {
            willWrite?()
            writes += 1
            levelsWritten.append(level)
            if let limit = ignoresLevelsAbove, level > limit { return }
            if late { pending.append { self.levels[deviceID] = level } } else { levels[deviceID] = level }
        }
        func setMuted(_ muted: Bool, deviceID: AudioDeviceID) throws {
            guard hasMute else { return }
            willWrite?()
            writes += 1
            if late { return pending.append { if muted { self.muted.insert(deviceID) } else { self.muted.remove(deviceID) } } }
            if !muted, self.muted.contains(deviceID) { unmuted?(levels[deviceID] ?? 0.7) }
            if muted { self.muted.insert(deviceID) } else if !refusesUnmute { self.muted.remove(deviceID) }
        }
        func monitor(deviceID: AudioDeviceID?) throws {}
        func stopMonitoring() {}
        func isSilent(_ id: AudioDeviceID) -> Bool { muted.contains(id) || levels[id] == 0 }
    }

    private final class Rates: OutputSampleRateControlling, @unchecked Sendable {
        let catalog: Catalog
        init(_ catalog: Catalog) { self.catalog = catalog }
        func availableRates(deviceID: AudioDeviceID) throws -> [Double] { [] }
        func nominalRate(deviceID: AudioDeviceID) throws -> Double {
            catalog.devices.first { $0.deviceID == deviceID }?.nominalSampleRate ?? 0
        }
        func setNominalRate(_ rate: Double, deviceID: AudioDeviceID) throws {}
        func observeNominalRate(deviceID: AudioDeviceID, handler: @escaping @Sendable () -> Void) -> OutputSampleRateObservation? { nil }
    }

    /// A build of a session that is not routed. Refused, so no test ever opens a real device.
    private struct UnroutedBuild: Error {}
    private struct Injected: LocalizedError { var errorDescription: String? { "injected" } }

    private struct App {
        let engine: AudioIOEngine
        let profiles: ProductProfileController
        let catalog: Catalog
        let volume: Volume
        let monitor: Monitor
    }

    private var store: URL { root.appendingPathComponent("profiles.json") }

    private var muteRecords: URL { root.appendingPathComponent("Recovery/setup-mute.json") }

    private func launch(
        restore: Bool = true, devices: [String] = ["dac", "other", "third"], on hardware: Volume? = nil, recordsMutes: Bool = false
    ) throws -> App {
        let catalog = Catalog(devices.map { uid in
            AudioOutputDevice(
                deviceID: ["dac": 70, "other": 71, "third": 72][uid]!, uid: uid, name: uid, nominalSampleRate: 48_000,
                availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: 8)
        })
        let monitor = Monitor(), volume = hardware ?? Volume()
        let engine = AudioIOEngine(
            deviceCatalog: catalog, initialRouteConfiguration: AudioRouteConfiguration(selectedOutputUID: devices[0]),
            eventMonitor: monitor, masterVolumeController: volume, masterVolumeStore: volumeStore)
        engines.append(engine)
        if recordsMutes {
            engine.recovery.muteRecords = SetupMuteRecordStore(url: muteRecords)
            engine.loadMutesFromLastRun()
        }
        _ = try engine.refreshOutputDevices()
        let driver = FakeSatelliteDriver()
        driver.devices = catalog.devices
        driver.buffer = 480
        engine.recovery.groupRateController = Rates(catalog)
        engine.transport.buildTransportInterceptorForTesting = { [weak engine] _ in
            if engine?.speakerRoutingConfiguration?.enabled != true { throw UnroutedBuild() }
        }
        engine.transport.routedSessionFactoryForTesting = { request in
            let descriptions = [kAudioChannelLabel_Left, kAudioChannelLabel_Right].map {
                AudioChannelDescription(mChannelLabel: $0, mChannelFlags: [], mCoordinates: (0, 0, 0))
            }
            var inputMap = N60ProgramInputMap()
            _ = descriptions.withUnsafeBufferPointer {
                N60ProgramInputMapCompile($0.baseAddress!, UInt32($0.count), request.renderGraph.value.programLayout, &inputMap)
            }
            return try CoreAudioNChannelTransportSession(
                testingSelectedOutput: request.output, routePlan: request.routePlan, renderGraph: request.renderGraph.value,
                inputMap: inputMap, sampleRate: request.output.nominalSampleRate,
                unifiedGraphConfiguration: request.configuration, satelliteDriver: driver)
        }
        let profiles = ProductProfileController(engine: engine, storageURL: store)
        if restore { profiles.restoreSelectedLayers() }
        return App(engine: engine, profiles: profiles, catalog: catalog, volume: volume, monitor: monitor)
    }

    // MARK: Fixtures

    private static func ep(_ uid: String, _ channel: UInt32) -> PhysicalOutputEndpoint {
        PhysicalOutputEndpoint(deviceUID: uid, channelIndex: channel)
    }

    private static func twoWay(_ crossover: Double = 2_000) -> SpeakerRoutingConfiguration {
        SpeakerRoutingTemplate.twoWay.build(
            mains: [.init(lane: 0, name: "Left", endpoints: [ep("dac", 0), ep("dac", 1)]),
                    .init(lane: 1, name: "Right", endpoints: [ep("dac", 2), ep("dac", 3)])],
            crossoverHz: [crossover])!
    }

    private static func twoWay(on uid: String) -> SpeakerRoutingConfiguration {
        SpeakerRoutingTemplate.twoWay.build(
            mains: [.init(lane: 0, name: "Left", endpoints: [ep(uid, 0), ep(uid, 1)]),
                    .init(lane: 1, name: "Right", endpoints: [ep(uid, 2), ep(uid, 3)])],
            crossoverHz: [2_000])!
    }

    private static let active = twoWay()

    /// `active` with other corners on the same drivers.
    private static func corners(_ hz: Double) -> SpeakerRoutingConfiguration {
        var routing = active
        for s in routing.speakers.indices {
            for w in routing.speakers[s].ways.indices {
                routing.speakers[s].ways[w].highPass?.cornerHz = hz
                routing.speakers[s].ways[w].lowPass?.cornerHz = hz
            }
        }
        return routing
    }

    private static func group(_ uids: [String], channelsInUse: Int = 8) -> OutputGroup {
        OutputGroup(
            members: uids.map { OutputGroupMember(deviceUID: $0, detectedChannelCount: 8, channelsInUse: channelsInUse) },
            leaderUID: uids[0])
    }

    private static func change(_ build: (inout SpeakerSetupState) -> Void) -> SpeakerSetupState {
        var state = SpeakerSetupState()
        build(&state)
        return state
    }

    /// Set where a test needs the app's own level to outlive the process, as it does in the product.
    private var volumeStore: UserDefaultsMasterVolumeStore?

    private func storedVolumes() throws -> UserDefaultsMasterVolumeStore {
        let suite = testSuiteName("SetupChangeGapTests-\(UUID().uuidString)")
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return UserDefaultsMasterVolumeStore(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
    }

    private static let toGroup = change { $0.group = .captured(group(["dac", "other"])) }

    /// Starts as the product does, `failing` the first starts; `during` runs before each.
    private func installStart(_ app: App, failing: Int = 0, during: @escaping () -> Void = {}) {
        final class Count { var starts = 0 }
        let count = Count()
        app.engine.transport.setupChangeStart = { [weak engine = app.engine] stops in
            count.starts += 1
            during()
            if count.starts <= failing { throw Injected() }
            guard let engine, engine.transport.userStops == stops else { return }
            try engine.start()
        }
    }

    private func playingActive(
        _ routing: SpeakerRoutingConfiguration = active, on hardware: Volume? = nil, recordsMutes: Bool = false
    ) throws -> App {
        try? FileManager.default.removeItem(at: store)
        let app = try launch(on: hardware, recordsMutes: recordsMutes)
        try app.profiles.replaceSelectedSystemSpeakerRouting(routing)
        try app.engine.start()
        XCTAssertFalse(app.volume.isSilent(70), "nothing is muted before a change")
        return app
    }

    private func editArchive(_ edit: (inout [String: Any]) -> Void) throws {
        var archive = try JSONSerialization.jsonObject(with: Data(contentsOf: store)) as! [String: Any]
        edit(&archive)
        try JSONSerialization.data(withJSONObject: archive).write(to: store)
    }

    // MARK: G94, restarts that begin later

    /// The old settings feed no crossover, so nothing is muted at the teardown; what the new ones feed is muted before the
    /// restart is asked for.
    func testARestartMutesWhatOnlyTheNewSettingsFeed() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        flags.setEnabled(false, for: .multiDAC)
        let passive = try XCTUnwrap(SpeakerRoutingTemplate.mainsPlusSub.build(
            mains: [.init(lane: 0, name: "Left", endpoints: [Self.ep("dac", 0)]),
                    .init(lane: 1, name: "Right", endpoints: [Self.ep("dac", 1)])],
            crossoverHz: []))
        XCTAssertTrue(ActiveSpeakerFailsafe.crossoverDeviceUIDs(passive).isEmpty)

        // A system switch.
        let app = try playingActive(passive)
        let one = try XCTUnwrap(app.profiles.selectedSystemProfileID)
        app.engine.stop()
        _ = app.profiles.saveCurrentSystemProfile(named: "Active")
        let other = try XCTUnwrap(app.profiles.selectedSystemProfileID)
        try app.profiles.replaceSelectedSystemSpeakerRouting(Self.active)
        // E36 S14: a switch would not drop the live crossover, so `other` takes it back once `one` is selected.
        let wired = try XCTUnwrap(app.profiles.selectedSystemProfile?.state)
        try app.profiles.replaceSelectedSystemSpeakerRouting(passive, lowerHighPass: .confirmed)
        XCTAssertEqual(app.profiles.selectSystemProfile(one), .applied)
        var backup = app.profiles.makeBackupSnapshot()
        let index = try XCTUnwrap(backup.systemProfiles.firstIndex { $0.id == other })
        backup.systemProfiles[index].state = wired
        _ = try app.profiles.restoreBackupSnapshot(backup, availableOutputUIDs: ["dac", "other", "third"])
        try app.engine.start()
        XCTAssertFalse(app.volume.isSilent(70))
        var silent: [Bool] = []
        app.engine.transport.setupChangeRestart = { silent.append(app.volume.isSilent(70)) }
        XCTAssertEqual(app.profiles.selectSystemProfile(other), .applied)
        XCTAssertEqual(silent, [true], "system switch")
        try app.engine.start()
        XCTAssertFalse(app.volume.isSilent(70))
        app.engine.transport.setupChangeRestart = nil

        // The silent rebuild of a processing-off hold.
        let held = try playingActive(passive)
        silent = []
        held.engine.transport.processingOffRestart = { silent.append(held.volume.isSilent(70)) }
        held.engine.rebuildingProcessingOffHold { held.engine.restoreSpeakerRoutingConfiguration(Self.active) }
        XCTAssertEqual(silent, [true], "processing off")
        held.engine.endCrossoverGap()
        held.engine.transport.processingOffRestart = nil

        // A change made while held silent, which has nothing to start but the silent session.
        let changed = try playingActive(passive)
        silent = []
        changed.engine.transport.setProcessingOffHold(true)
        changed.engine.transport.processingOffRestart = { silent.append(changed.volume.isSilent(70)) }
        let write = try changed.profiles.writeSetup(Self.change { $0.routing = .captured(Self.active) })
        XCTAssertNotNil(changed.profiles.finishSetupIfNothingToStart(write))
        XCTAssertEqual(silent, [true], "setup change while held")
        changed.engine.endCrossoverGap()
        changed.engine.transport.setProcessingOffHold(false)
        changed.engine.transport.processingOffRestart = nil

        // A followed output that feeds drivers.
        let followed = try playingActive(passive)
        silent = []
        followed.engine.transport.buildTransportInterceptorForTesting = { _ in silent.append(followed.volume.isSilent(71)) }
        try followed.engine.switchFollowedOutput(to: "other", resume: true) {
            followed.engine.restoreSpeakerRoutingConfiguration(Self.twoWay(on: "other"))
        }
        XCTAssertEqual(silent.first, true, "follow output")
        XCTAssertFalse(followed.volume.isSilent(71))
    }

    /// G94: the reason a start failed does not replace the note that a device could not be muted.
    func testAFailedStartKeepsTheNoteThatADeviceCouldNotBeMuted() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        for noteShownByTheTeardown in [false, true] {
            let volume = Volume()
            if !noteShownByTheTeardown {
                volume.hasMute = false
                volume.loudest = [70: 0.9]
            }
            let app = try playingActive(on: volume)
            app.engine.stop(cause: .reconfiguration)
            // With a mute control the gap is open, so the failed start's teardown ends it and says the note itself.
            if noteShownByTheTeardown { app.engine.recovery.crossoverGap.exposed = ["dac"] }
            let build = app.engine.transport.buildTransportInterceptorForTesting
            app.engine.transport.buildTransportInterceptorForTesting = { _ in throw Injected() }
            XCTAssertThrowsError(try app.engine.start())
            var message = app.engine.lastErrorDescription ?? "no message"
            XCTAssertTrue(message.contains("dac could not be muted"), message)
            XCTAssertTrue(message.contains(Injected().localizedDescription), message)
            // The next start succeeds: the note is still said, and only that once.
            app.engine.transport.buildTransportInterceptorForTesting = build
            app.engine.stop()  // out of the failed state, as Start does
            try app.engine.start()
            XCTAssertEqual(app.engine.lifecycleState, .running)
            message = app.engine.lastErrorDescription ?? "no message"
            XCTAssertTrue(message.contains("dac could not be muted"), message)
            XCTAssertFalse(message.contains(Injected().localizedDescription), message)
            app.engine.stop()
            app.volume.hasMute = true
            app.volume.loudest = [:]
            try app.engine.start()
            XCTAssertNil(app.engine.lastErrorDescription)
        }
    }

    // MARK: G61, the gap between two sessions

    func testADeviceFedByACrossoverIsMutedFromTheOldSessionToTheNextOne() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        for hasMute in [true, false] {
            let app = try playingActive()
            app.volume.hasMute = hasMute
            app.volume.levels[70] = 0.4
            var seen = 0
            let check = { [volume = app.volume] in
                seen += 1
                XCTAssertTrue(volume.isSilent(70), "mute control: \(hasMute)")
                XCTAssertFalse(volume.isSilent(71), "a device without a crossover is left alone")
            }
            app.engine.transport.setupWriteObserverForTesting = { _ in check() }
            installStart(app, during: check)
            let result = await app.profiles.commit(Self.toGroup)
            XCTAssertEqual(result.outcome, .committed)
            XCTAssertGreaterThan(seen, 8)
            XCTAssertEqual(app.engine.lifecycleState, .running)
            XCTAssertTrue(app.volume.muted.isEmpty)
            XCTAssertEqual(app.volume.levels[70], 0.4)
            XCTAssertTrue(app.engine.recovery.exclusiveHoldRestores.isEmpty)
        }
    }

    /// G94: a device that cannot be muted stays as it is, and the end of the gap says so.
    func testADeviceThatCannotBeMutedIsNamedAfterTheGap() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let volume = Volume()
        volume.hasMute = false
        volume.loudest = [70: 0.9]  // different channel levels: the level is left alone as well
        let app = try playingActive(on: volume)
        installStart(app)
        let result = await app.profiles.commit(Self.toGroup)
        XCTAssertEqual(result.outcome, .committed)
        XCTAssertTrue(app.engine.lastErrorDescription?.contains("dac could not be muted") == true,
                      app.engine.lastErrorDescription ?? "no message")
        XCTAssertTrue(volume.levelsWritten.isEmpty)
    }

    func testTheGapEndsWhenTheChangeGivesUpOrTheUserStops() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        for kind in ["one failed start", "two failed starts", "Stop"] {
            let app = try playingActive()
            installStart(app, failing: kind == "one failed start" ? 1 : kind == "Stop" ? 0 : 2) {
                XCTAssertTrue(app.volume.isSilent(70), kind)
                if kind == "Stop" { app.engine.stop() }
            }
            let result = await app.profiles.commit(Self.toGroup)
            XCTAssertEqual(result.processingWasStopped, kind != "one failed start", kind)
            XCTAssertFalse(app.volume.isSilent(70), "\(kind): as a Stop leaves it")
            XCTAssertFalse(app.engine.recovery.crossoverGap.active, kind)
            XCTAssertTrue(app.engine.recovery.exclusiveHoldRestores.isEmpty, kind)
        }
    }

    /// The product's own restart, when the start fails after it built its session: the teardown is part of the same gap.
    func testARestartThatFailsAfterItsSessionWasBuiltUnmutesTheDevice() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let app = try launch()
        let suite = testSuiteName("SetupChangeGapTests-\(UUID().uuidString)")
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let product = ProductController(audioEngine: app.engine, processingOffSilenceDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        app.engine.restoreSpeakerRoutingConfiguration(Self.active)
        try app.engine.start()
        app.monitor.refusesListener = true
        try app.engine.stoppingForCrossoverChange(to: Self.corners(2_500)) {
            app.engine.restoreSpeakerRoutingConfiguration(Self.corners(2_500))
        }
        XCTAssertTrue(app.volume.isSilent(70))
        for _ in 0..<100 where app.engine.lifecycleState == .idle || app.volume.isSilent(70) {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNotEqual(app.engine.lifecycleState, .running)
        XCTAssertFalse(app.volume.isSilent(70))
        XCTAssertFalse(app.engine.recovery.crossoverGap.active)
        XCTAssertTrue(app.engine.recovery.exclusiveHoldRestores.isEmpty)
        withExtendedLifetime(product) {}
    }

    /// A change made while stopped does not end the mute that an earlier change's restart still needs.
    func testAChangeThatStopsNothingLeavesAnotherChangesGap() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let app = try playingActive()
        let one = try XCTUnwrap(app.profiles.selectedSystemProfileID)
        app.engine.stop()
        _ = app.profiles.saveCurrentSystemProfile(named: "Second")
        try app.profiles.replaceSelectedSystemSpeakerRouting(Self.corners(2_500))
        try app.engine.start()
        app.engine.transport.setupChangeRestart = {}  // still loading its plug-ins
        XCTAssertEqual(app.profiles.selectSystemProfile(one), .applied)
        XCTAssertTrue(app.volume.isSilent(70))
        installStart(app)
        let result = await app.profiles.commit(Self.change { $0.routing = .captured(Self.corners(2_600)) })
        XCTAssertEqual(result.outcome, .committed)
        XCTAssertTrue(app.volume.isSilent(70))
        try app.engine.start()
        XCTAssertFalse(app.volume.isSilent(70))
        app.engine.transport.setupChangeRestart = nil
    }

    /// With every flag off too: a system switch needs no group.
    func testASystemSwitchMutesTheGapWithTheFlagOff() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        flags.setEnabled(false, for: .multiDAC)
        for restarts in [true, false] {
            let app = try playingActive()
            let one = try XCTUnwrap(app.profiles.selectedSystemProfileID)
            app.engine.stop()
            XCTAssertFalse(app.volume.isSilent(70), "Stop is not a gap")
            _ = app.profiles.saveCurrentSystemProfile(named: "Second")
            try app.profiles.replaceSelectedSystemSpeakerRouting(Self.corners(2_500))
            try app.engine.start()
            if restarts {
                app.engine.transport.setupChangeRestart = { XCTAssertTrue(app.volume.isSilent(70)) }
            }
            XCTAssertEqual(app.profiles.selectSystemProfile(one), .applied)
            XCTAssertEqual(app.volume.isSilent(70), restarts, "without a restart hook playback stays stopped, as after Stop")
            if restarts {
                try app.engine.start()
                XCTAssertFalse(app.volume.isSilent(70))
            }
            app.engine.transport.setupChangeRestart = nil
        }
    }

    func testARebuildMutesTheGapAndAStopEndsIt() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let app = try playingActive()
        app.engine.tearDownTransport(fadeOut: true, cause: .reconfiguration)
        XCTAssertTrue(app.volume.isSilent(70))
        app.engine.tearDownTransport(fadeOut: false, cause: .stop)
        XCTAssertFalse(app.volume.isSilent(70))
        // No crossover, no mute.
        app.engine.transport.setSpeakerRoutingConfiguration(nil)
        XCTAssertNil(app.engine.crossoverGapMute(cause: .reconfiguration))
    }

    /// G94: every successful build notes what it feeds through a crossover, so a later change still mutes that device
    /// when the new settings no longer name it.
    func testARebuildNotesTheCrossoverDevicesForTheNextTeardownAtEveryRate() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let app = try playingActive()
        for rate in [44_100.0, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000] {
            app.engine.recovery.crossoverGap.built = []
            XCTAssertNil(app.engine.exclusiveRestoreMessageAfterRebuild(), "\(rate)")
            XCTAssertEqual(app.engine.recovery.crossoverGap.built, ["dac"], "\(rate)")
        }
        app.engine.transport.setSpeakerRoutingConfiguration(nil)
        app.engine.tearDownTransport(fadeOut: true, cause: .reconfiguration)
        XCTAssertTrue(app.volume.isSilent(70), "the device the old session fed is muted still")
    }

    func testTheUsersOwnMuteAndVolumeSurviveTheGap() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let muted = try playingActive()
        muted.volume.muted = [70]
        installStart(muted)
        _ = await muted.profiles.commit(Self.toGroup)
        XCTAssertTrue(muted.volume.muted.contains(70), "the user's mute stays")

        let app = try playingActive()
        try app.engine.syncMasterVolumeMonitorToSelectedOutput()
        installStart(app) {
            XCTAssertEqual(app.engine.masterVolumeConfiguration.muted, false, "the engine's own mute is not shown as the user's")
            try? app.engine.setMasterVolumeLevel(0.3)
            XCTAssertTrue(app.volume.isSilent(70), "a volume key in the gap does not end the mute")
        }
        _ = await app.profiles.commit(Self.toGroup)
        XCTAssertFalse(app.volume.isSilent(70))
        // E39 G145: the new setup is a group, so the key sets the app's own level and the device is left where it was.
        XCTAssertEqual(app.engine.masterVolumeConfiguration.level, 0.3, accuracy: 1e-6)
        XCTAssertEqual(app.engine.currentMasterSoftwareGain, MasterVolumeConfiguration(level: 0.3, muted: false).softwareGain(for: .softwareOnly))
    }

    func testUnequalChannelsWithoutAMuteControlAreLeftAlone() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let app = try playingActive()
        app.volume.hasMute = false
        app.volume.levels[70] = 0.4
        app.volume.loudest[70] = 0.8
        app.engine.transport.setupWriteObserverForTesting = { _ in XCTAssertEqual(app.volume.levels[70], 0.4) }
        installStart(app)
        _ = await app.profiles.commit(Self.toGroup)
        XCTAssertEqual(app.volume.levels[70], 0.4)
    }

    func testAForgottenGapEndsAtItsLimitAndQuitEndsItToo() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let app = try playingActive()
        app.engine.tearDownTransport(fadeOut: true, cause: .reconfiguration)
        let gap = app.engine.recovery.crossoverGap.generation
        app.engine.crossoverGapLimitReached(gap &- 1)
        XCTAssertTrue(app.volume.isSilent(70), "an earlier gap's limit does nothing")
        app.engine.transport.setupChangeRunning = true
        app.engine.crossoverGapLimitReached(gap)
        XCTAssertTrue(app.volume.isSilent(70), "a setup change ends its own gap")
        app.engine.transport.setupChangeRunning = false
        app.engine.crossoverGapLimitReached(gap)
        XCTAssertFalse(app.volume.isSilent(70))

        let quitting = try playingActive()
        quitting.engine.tearDownTransport(fadeOut: true, cause: .reconfiguration)
        XCTAssertTrue(quitting.volume.isSilent(70))
        quitting.engine.stopMasterVolumeForTermination()
        XCTAssertFalse(quitting.volume.isSilent(70))
    }

    func testARefusedUnmuteIsReportedAndTriedAgain() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let app = try playingActive()
        app.volume.refusesUnmute = true
        installStart(app)
        _ = await app.profiles.commit(Self.toGroup)
        XCTAssertTrue(app.volume.isSilent(70))
        XCTAssertTrue((app.engine.lastErrorDescription ?? "").contains("while it changed your setup"), app.engine.lastErrorDescription ?? "")
        app.volume.refusesUnmute = false
        app.engine.restoreExclusiveHoldProtection()
        XCTAssertFalse(app.volume.isSilent(70))
    }

    /// G101: a device that refused to be put back keeps its record. Unmuted outside the app since, it is muted in the next
    /// gap like any other, and gets the level it had then.
    func testADeviceUnmutedOutsideTheAppIsMutedInTheNextGap() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        for hasMute in [true, false] {
            let app = try playingActive()
            app.volume.hasMute = hasMute
            app.volume.levels[70] = 0.7
            app.volume.refusesUnmute = true
            let set = app.volume
            if !hasMute { set.ignoresLevelsAbove = 0 }
            installStart(app)
            _ = await app.profiles.commit(Self.toGroup)
            XCTAssertTrue(set.isSilent(70), "mute control: \(hasMute)")
            XCTAssertNotNil(app.engine.recovery.exclusiveHoldRestores["dac"])

            set.refusesUnmute = false
            set.ignoresLevelsAbove = nil
            set.muted = []
            set.levels[70] = 0.3
            // Straight to the gap: the retry at the next build or device-list change has not run yet.
            app.engine.beginCrossoverGap(["dac"])
            XCTAssertTrue(set.isSilent(70), "the next gap is silent, mute control: \(hasMute)")
            XCTAssertEqual(app.engine.recovery.exclusiveHoldRestores["dac"]?.forSetupChange, true)
            app.engine.endCrossoverGap()
            XCTAssertFalse(set.isSilent(70), "mute control: \(hasMute)")
            XCTAssertEqual(set.levels[70] ?? 0, 0.3, accuracy: 1e-9, "mute control: \(hasMute)")
            XCTAssertTrue(app.engine.recovery.exclusiveHoldRestores.isEmpty)
        }
    }

    /// Core Audio may apply a write after the call has returned: the read back then shows the old value.
    func testAMuteThatTheDeviceShowsLateIsStillPutBack() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        for hasMute in [true, false] {
            let app = try playingActive()
            app.volume.hasMute = hasMute
            app.volume.levels[70] = 0.4
            app.volume.late = true
            installStart(app) {
                app.volume.land()
                XCTAssertTrue(app.volume.isSilent(70))
            }
            _ = await app.profiles.commit(Self.toGroup)
            XCTAssertEqual(app.engine.lifecycleState, .running)
            XCTAssertFalse(app.volume.muted.contains(70), "mute control: \(hasMute)")
            XCTAssertEqual(app.volume.levels[70], 0.4)
            XCTAssertTrue(app.engine.recovery.exclusiveHoldRestores.isEmpty)
        }
    }

    /// E39 S8 (G99): a hold's mute or lowered volume that the device shows only later is still recorded and put back.
    func testAHoldRecordsAMuteThatTheDeviceShowsLate() {
        for hasMute in [true, false] {
            let volume = Volume()
            volume.hasMute = hasMute
            volume.levels[70] = 0.4
            volume.late = true
            let (outcome, restore) = ExclusiveOutputAccess.protect(
                deviceID: 70, uid: "dac", controller: volume, keepsLateWrites: true)
            XCTAssertEqual(outcome, .refused, "nothing shows yet")
            volume.land()
            XCTAssertTrue(volume.isSilent(70), "mute control: \(hasMute)")
            guard let restore else { XCTFail("no record, mute control: \(hasMute)"); continue }
            XCTAssertTrue(ExclusiveOutputAccess.restore(restore, deviceID: 70, controller: volume))
            XCTAssertFalse(volume.muted.contains(70), "mute control: \(hasMute)")
            XCTAssertEqual(volume.levels[70], 0.4, "mute control: \(hasMute)")
        }
    }

    /// Two systems with other corners on the "dac": the first remembers 0.6, the second plays at 0.2.
    private func playingQuietly(hasMute: Bool) throws -> (App, louder: UUID) {
        let app = try playingActive()
        app.volume.hasMute = hasMute
        app.engine.volumeSafety.isEnabled = true
        let one = try XCTUnwrap(app.profiles.selectedSystemProfileID)
        app.engine.stop()
        _ = app.profiles.saveCurrentSystemProfile(named: "Second")
        try app.profiles.replaceSelectedSystemSpeakerRouting(Self.corners(2_500))
        app.engine.volumeSafety.setRemembersVolumePerSystem(true)
        app.engine.volumeSafety.setSystemVolumes([
            one.uuidString: SystemVolumeRecord(outputUID: "dac", controlMode: MasterVolumeControlMode.device.rawValue, level: 0.6),
        ])
        app.volume.levels[70] = 0.2
        try app.engine.synchronizeMasterVolumeFromSelectedDevice()
        app.volume.levelsWritten = []
        return (app, one)
    }

    /// E30 G24: a refused restart in the gap. The louder volume of the new system never reaches the crossover-fed device.
    func testARefusedRestartInTheGapNeverPlaysTheRestoredLouderVolume() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        for hasMute in [true, false] {
            for late in [false, true] {
                let what = "mute control \(hasMute), late \(late)"
                let (app, louder) = try playingQuietly(hasMute: hasMute)
                try app.engine.start()
                app.engine.transport.setupChangeRestart = {}
                XCTAssertEqual(app.profiles.selectSystemProfile(louder), .applied)
                XCTAssertTrue(app.volume.isSilent(70), what)
                app.volume.late = late
                app.profiles.reportRestartFailure(Injected())
                app.engine.endCrossoverGap()
                app.volume.land()
                app.engine.retryPendingExclusiveRestore()
                try app.engine.synchronizeMasterVolumeFromSelectedDevice()
                XCTAssertLessThanOrEqual(app.volume.levelsWritten.max() ?? 0, 0.2, what)
                XCTAssertFalse(app.volume.muted.contains(70), what)
                XCTAssertEqual(app.volume.levels[70], 0.2, what)
                XCTAssertEqual(app.engine.masterVolumeConfiguration.level, 0.2, what)
                XCTAssertTrue(app.engine.recovery.exclusiveHoldRestores.isEmpty, what)
                app.engine.transport.setupChangeRestart = nil
            }
        }
    }

    /// The same when the device already had the louder volume as the gap began: it is lowered before it is unmuted.
    func testADeviceMutedAtTheLouderVolumeIsLoweredBeforeItIsUnmuted() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        for hasMute in [true, false] {
            let (app, louder) = try playingQuietly(hasMute: hasMute)
            XCTAssertEqual(app.profiles.selectSystemProfile(louder), .applied)
            XCTAssertEqual(app.volume.levels[70], 0.6)
            app.engine.beginCrossoverGap(["dac"])
            XCTAssertTrue(app.volume.isSilent(70))
            app.volume.levelsWritten = []
            app.volume.unmuted = { XCTAssertEqual($0, 0.2) }
            app.profiles.reportRestartFailure(Injected())
            XCTAssertTrue(app.volume.isSilent(70), "still in the gap")
            app.engine.endCrossoverGap()
            XCTAssertLessThanOrEqual(app.volume.levelsWritten.max() ?? 0, 0.2)
            XCTAssertEqual(app.volume.levels[70], 0.2, "mute control \(hasMute)")
            XCTAssertFalse(app.volume.muted.contains(70))
        }
    }

    /// Applying a plug-in rack that cannot be swapped live restarts the engine.
    func testAPlugInRackRestartMutesTheGapAndGivesTheDeviceBack() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        for fails in [false, true] {
            let app = try playingActive()
            let build = try XCTUnwrap(app.engine.transport.routedSessionFactoryForTesting)
            var builds = 0
            app.engine.transport.routedSessionFactoryForTesting = {
                builds += 1
                XCTAssertTrue(app.volume.isSilent(70))
                if fails { throw Injected() }
                return try build($0)
            }
            let rack = try AudioUnitLiveRackRuntime(
                format: AudioUnitRackProcessingFormat(sampleRate: 48_000, channelCount: 2, maximumFramesPerSlice: 4_096),
                totalLatencyFrames: 0, stages: [], componentsBySlot: [])
            if fails {
                XCTAssertThrowsError(try app.engine.restoreAudioUnitRackAfterFormatChange(rack))
            } else {
                try app.engine.restoreAudioUnitRackAfterFormatChange(rack)
                XCTAssertEqual(app.engine.lifecycleState, .running)
            }
            XCTAssertEqual(builds, fails ? 2 : 1)
            XCTAssertFalse(app.volume.isSilent(70), "fails: \(fails)")
            XCTAssertFalse(app.engine.recovery.crossoverGap.active || app.engine.recovery.crossoverGap.owned)
        }
    }

    func testTheLimitWaitsForARestartThatOwnsItsGapAndAnOlderRestartLeavesANewerGap() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let app = try playingActive()
        app.engine.stopForSetupChange(cause: .stop)
        let first = app.engine.recovery.crossoverGap.generation
        app.engine.crossoverGapLimitReached(first)
        XCTAssertTrue(app.volume.isSilent(70), "the plug-ins may take longer than the limit to load")
        try app.engine.start()
        app.engine.stopForSetupChange(cause: .stop)
        app.engine.endCrossoverGap(ifStill: first)
        XCTAssertTrue(app.volume.isSilent(70), "the first restart is over")
        app.engine.endCrossoverGap(ifStill: app.engine.recovery.crossoverGap.generation)
        XCTAssertFalse(app.volume.isSilent(70))
    }

    // MARK: G60, tools that open the output themselves

    func testEveryToolThatPlaysPastStartIsRefusedWhileTheCrossoverIsMissing() async throws {
        let app = try launch()
        try app.profiles.replaceSelectedSystemSpeakerRouting(Self.active)
        app.engine.transport.setSpeakerRoutingConfiguration(nil)
        XCTAssertNotNil(app.profiles.storedCrossoverBlock)
        let microphone = RoomCorrectionCalibrationController(engine: app.engine)
        func refused(_ tool: String, _ body: () throws -> Void) {
            app.engine.setLastError(nil)
            XCTAssertThrowsError(try body(), tool) { XCTAssertTrue($0 is StoredCrossoverMissingError, "\(tool): \($0)") }
        }
        // The measurement laboratory, multichannel calibration (three ways in), BRIR and moving-microphone captures.
        refused("measurements") { _ = try MeasurementPlaybackPolicy.stopPlaybackIfRunning(app.engine) }
        refused("captures") { _ = try MeasurementPlaybackPolicy.stopPlaybackIfRunning(MeasurementPlaybackControl.engine(app.engine)) }
        var stopped = false
        XCTAssertThrowsError(try MeasurementPlaybackPolicy.stopPlaybackIfRunning(MeasurementPlaybackControl(
            isRunning: { true }, stop: { stopped = true }, requireCrossover: { throw Injected() })))
        XCTAssertFalse(stopped, "a refusal stops nothing")

        let generator = MeasurementGeneratorController(engine: app.engine, profiles: app.profiles, microphone: microphone)
        generator.play(SignalGeneratorSettings())
        XCTAssertFalse(generator.isPlaying)
        XCTAssertTrue((generator.message ?? "").contains("is not loaded"), generator.message ?? "no message")

        let noise = LevelSessionNoisePlayer(
            engine: app.engine,
            environment: EngineLevelSessionEnvironment(engine: app.engine, profiles: app.profiles, microphone: microphone),
            monitor: MeasurementInputMonitor())
        var pink = SignalGeneratorSettings()
        pink.kind = .pink
        pink.levelDB = SystemSetupLevelPlan.ceilingDB
        pink.ceilingDB = SignalGeneratorSettings.hardCeilingDB
        refused("level noise") { try noise.start(pink, selection: .allProgram(includeLFE: false)) }
        XCTAssertFalse(noise.isPlaying)

        let capture = SpeakerOptimizerMeasurementController(engine: app.engine, profiles: app.profiles, microphone: microphone)
        refused("optimizer measurement") { try capture.beginNextMeasurement() }
    }

    /// G56, through the product's own restart: a tone or a sweep that comes before the start is refused, stops nothing, and
    /// the start still happens. With the flag off too: a switch restarts playback on one device as well.
    func testEveryToolIsRefusedWhilePlaybackIsAboutToStartAgain() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        for multiDAC in [true, false] {
            flags.setEnabled(multiDAC, for: .multiDAC)
            let app = try launch()
            let suite = testSuiteName("SetupChangeGapTests-\(UUID().uuidString)")
            addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
            let product = ProductController(audioEngine: app.engine, processingOffSilenceDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
            app.engine.restoreSpeakerRoutingConfiguration(Self.active)
            try app.engine.start()
            let microphone = RoomCorrectionCalibrationController(engine: app.engine)
            let generator = MeasurementGeneratorController(engine: app.engine, profiles: app.profiles, microphone: microphone)
            let noise = LevelSessionNoisePlayer(
                engine: app.engine,
                environment: EngineLevelSessionEnvironment(engine: app.engine, profiles: app.profiles, microphone: microphone),
                monitor: MeasurementInputMonitor())
            let capture = SpeakerOptimizerMeasurementController(engine: app.engine, profiles: app.profiles, microphone: microphone)
            func checkRefused(_ when: String) {
                let reason = SpeakerSetupRefusal.changeRunning.localizedDescription
                func refused(_ tool: String, _ body: () throws -> Void) {
                    XCTAssertThrowsError(try body(), "\(when), \(tool)") {
                        XCTAssertEqual($0.localizedDescription, reason, "\(when), \(tool)")
                    }
                }
                let stops = app.engine.transport.userStops
                refused("measurements") { _ = try MeasurementPlaybackPolicy.stopPlaybackIfRunning(app.engine) }
                refused("captures") { _ = try MeasurementPlaybackPolicy.stopPlaybackIfRunning(MeasurementPlaybackControl.engine(app.engine)) }
                refused("the Room Correction sweep") { try MeasurementPlaybackControl.engine(app.engine).requireCrossover() }
                var pink = SignalGeneratorSettings()
                pink.kind = .pink
                pink.levelDB = SystemSetupLevelPlan.ceilingDB
                pink.ceilingDB = SignalGeneratorSettings.hardCeilingDB
                refused("level noise") { try noise.start(pink, selection: .allProgram(includeLFE: false)) }
                refused("optimizer measurement") { try capture.beginNextMeasurement() }
                generator.play(SignalGeneratorSettings())
                XCTAssertFalse(generator.isPlaying || noise.isPlaying, when)
                XCTAssertEqual(generator.message, reason, when)
                XCTAssertEqual(app.engine.transport.userStops, stops, "\(when): a refused tool does not stop the restart")
            }

            try app.engine.stoppingForCrossoverChange(to: Self.corners(2_500)) {
                app.engine.restoreSpeakerRoutingConfiguration(Self.corners(2_500))
            }
            XCTAssertEqual(app.engine.lifecycleState, .idle)
            checkRefused("before the restart, multi-DAC \(multiDAC)")
            let end = Date().addingTimeInterval(120)
            while app.engine.transport.setupRestartsPending > 0, Date() < end { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertEqual(app.engine.lifecycleState, .running, app.engine.lastErrorDescription ?? "")
            XCTAssertFalse(app.volume.isSilent(70))
            app.engine.transport.setupChangeRunning = true
            checkRefused("while a change is written, multi-DAC \(multiDAC)")
            app.engine.transport.setupChangeRunning = false
            XCTAssertEqual(app.engine.lifecycleState, .running)
            XCTAssertNotNil(try MeasurementPlaybackPolicy.stopPlaybackIfRunning(app.engine), "allowed again")
            withExtendedLifetime(product) {}
        }
    }

    /// G53: the Room Correction page could store a correction with a system whose crossover is not loaded, and play it.
    func testARoomCorrectionIsNotStoredWhileTheCrossoverIsMissing() throws {
        for multiDAC in [true, false] {
            flags.setEnabled(multiDAC, for: .multiDAC)
            let app = try launch()
            try app.profiles.replaceSelectedSystemSpeakerRouting(Self.active)
            app.engine.transport.setSpeakerRoutingConfiguration(nil)
            let stored = app.profiles.selectedSystemProfile, live = app.engine.roomCorrectionConfiguration
            XCTAssertThrowsError(try app.profiles.replaceSelectedSystemRoomCorrection(try Self.room(-4), calibrationSummary: nil)) {
                XCTAssertTrue($0 is StoredCrossoverMissingError, "\($0)")
            }
            XCTAssertEqual(app.profiles.selectedSystemProfile, stored)
            XCTAssertEqual(app.engine.roomCorrectionConfiguration, live)
            app.engine.transport.setSpeakerRoutingConfiguration(Self.active)
            XCTAssertNoThrow(try app.profiles.replaceSelectedSystemRoomCorrection(try Self.room(-4), calibrationSummary: nil))
        }
    }

    /// G54: a group is built on its leader, across all its devices; a headphone profile over any of their crossovers is refused.
    func testAHeadphoneProfileIsRefusedOverTheCrossoverOfAnyDeviceOfAGroup() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let app = try launch()
        app.engine.setOutputGroup(Self.group(["dac", "other"]))
        try app.engine.replaceHeadphoneDeviceProfileConfiguration(HeadphoneDeviceProfileConfiguration(enabled: true, name: "HP"))
        let devices = app.engine.outputDevices
        for (fed, refused) in [("dac", true), ("other", true), ("third", false)] {
            app.engine.transport.setSpeakerRoutingConfiguration(Self.twoWay(on: fed))
            for output in devices where output.uid != "third" {
                if refused {
                    XCTAssertThrowsError(try app.engine.requireCrossoverForBuild(output: output), "\(fed) on \(output.uid)") {
                        XCTAssertEqual(($0 as? HeadphoneProfileOverCrossoverError)?.outputName, fed)
                    }
                } else {
                    XCTAssertNoThrow(try app.engine.requireCrossoverForBuild(output: output), "\(fed) on \(output.uid)")
                }
            }
        }
    }

    // MARK: G93, with every flag off

    /// G79, flag off: a snapshot restore is one change, and one that fails at any write leaves the earlier setup.
    func testASnapshotRestoreIsWholeWithTheFlagOff() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        flags.setEnabled(false, for: .multiDAC)
        let app = try playingActive()
        let snapshots = ConfigurationSnapshotService(
            engine: app.engine, profiles: app.profiles,
            store: ConfigurationSnapshotStore(url: root.appendingPathComponent("snapshots.json")))
        let saved = snapshots.save(named: "Two-way")
        app.engine.stop()
        try app.profiles.replaceSelectedSystemSpeakerRouting(Self.corners(2_500))
        try app.engine.start()
        installStart(app)
        for step in ["gain", "speaker wiring and crossover", "profile file"] {
            let before = SpeakerSetupState.capture(engine: app.engine, profiles: app.profiles)
            var failed = false  // once, so the undo of the same part works
            app.engine.transport.setupWriteObserverForTesting = {
                if $0 == step, !failed { failed = true; throw Injected() }
            }
            do {
                _ = try await snapshots.restoreOffMain(saved.id)
                XCTFail("not refused at \(step)")
            } catch { XCTAssertEqual(error.localizedDescription, "injected", step) }
            app.engine.transport.setupWriteObserverForTesting = nil
            XCTAssertEqual(SpeakerSetupState.capture(engine: app.engine, profiles: app.profiles), before, step)
            XCTAssertEqual(app.engine.lifecycleState, .running, step)
        }
        _ = try await snapshots.restoreOffMain(saved.id)
        XCTAssertEqual(app.engine.speakerRoutingConfiguration, Self.active)
        XCTAssertEqual(app.engine.lifecycleState, .running)
        XCTAssertEqual(try launch().engine.speakerRoutingConfiguration, Self.active)
    }

    /// G77, flag off: an edit made while the stored crossover is not loaded loads the whole system first.
    func testAnEditLoadsTheMissingSystemFirstWithTheFlagOff() throws {
        flags.setEnabled(false, for: .multiDAC)
        let first = try launch()
        try first.profiles.replaceSelectedSystemSpeakerRouting(Self.active)
        var gain = first.engine.gainConfiguration
        gain.outputGainDB = -9
        try first.engine.replaceGainConfiguration(gain)
        first.profiles.overwriteSelectedSystemProfile()
        let blocked = try launch(restore: false)
        XCTAssertNotNil(blocked.profiles.storedCrossoverBlock)
        XCTAssertNotEqual(blocked.engine.gainConfiguration.outputGainDB, -9)
        try blocked.profiles.replaceSelectedSystemSpeakerRouting(Self.corners(2_500))
        XCTAssertEqual(blocked.engine.gainConfiguration.outputGainDB, -9, "the rest of the system came with it")
        XCTAssertEqual(blocked.engine.speakerRoutingConfiguration, Self.corners(2_500))
    }

    /// G70, flag off, through the product's own restart: Stop while the start prepares is final.
    func testAStopDuringTheRestartIsFinalWithTheFlagOff() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        flags.setEnabled(false, for: .multiDAC)
        let app = try launch()
        let suite = testSuiteName("SetupChangeGapTests-\(UUID().uuidString)")
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let product = ProductController(audioEngine: app.engine, processingOffSilenceDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        app.engine.restoreSpeakerRoutingConfiguration(Self.active)
        try app.engine.start()
        try app.engine.stoppingForCrossoverChange(to: Self.corners(2_500)) {
            app.engine.restoreSpeakerRoutingConfiguration(Self.corners(2_500))
        }
        XCTAssertTrue(app.volume.isSilent(70), "the gap is muted while the product prepares its start")
        app.engine.stop()
        let end = Date().addingTimeInterval(120)
        while app.engine.transport.setupRestartsPending > 0, Date() < end { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(app.engine.transport.setupRestartsPending, 0)
        XCTAssertEqual(app.engine.lifecycleState, .idle)
        XCTAssertFalse(app.volume.isSilent(70))
        withExtendedLifetime(product) {}
    }

    // MARK: G62, deleting a Playback System

    func testDeletingTheSelectedSystemAppliesTheNextOneFirst() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let app = try launch()
        let kept = try XCTUnwrap(app.profiles.selectedSystemProfileID)
        try app.profiles.replaceSelectedSystemSpeakerRouting(Self.active)
        let second = app.profiles.saveCurrentSystemProfile(named: "Second")
        try app.profiles.replaceSelectedSystemSpeakerRouting(Self.corners(2_500))
        app.profiles.deleteSelectedSystemProfile()
        XCTAssertEqual(app.profiles.systemProfiles.map(\.id), [kept])
        XCTAssertEqual(app.profiles.selectedSystemProfileID, kept)
        XCTAssertEqual(app.engine.speakerRoutingConfiguration, Self.active, "the next one is loaded, not only selected")
        XCTAssertNil(app.profiles.storedCrossoverBlock)
        XCTAssertNoThrow(try app.engine.start())
        app.engine.stop()
        XCTAssertFalse(try launch().profiles.systemProfiles.contains { $0.id == second })

        // The last one: a default system keeps what plays, with its crossover.
        app.profiles.deleteSelectedSystemProfile()
        XCTAssertEqual(app.profiles.systemProfiles.count, 1)
        XCTAssertFalse(app.profiles.systemProfiles.contains { $0.id == second })
        XCTAssertEqual(app.profiles.selectedSystemProfile?.state.speakerRouting, Self.active)
        XCTAssertEqual(try launch().engine.speakerRoutingConfiguration, Self.active)
    }

    /// G62, second half: after a calibrated group's system is deleted, the next one has nothing of it, and a calibration
    /// made then is stored without the deleted system's group.
    func testACalibrationAfterDeletingAGroupsSystemHoldsNothingOfIt() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        for nextIsGroup in [false, true] {
            for playing in [false, true] {
                let label = "next is a group \(nextIsGroup), playing \(playing)"
                try? FileManager.default.removeItem(at: store)
                let app = try launch()
                let next = try XCTUnwrap(app.profiles.selectedSystemProfileID)
                if nextIsGroup {
                    let own = Self.calibratedGroup(trimDB: -1, delayMilliseconds: 0.2)
                    app.engine.setOutputGroup(own.outputGroup)
                    try app.profiles.replaceSelectedSystemSpeakerRouting(own)
                }
                let nextRouting = app.engine.speakerRoutingConfiguration, nextRoom = app.engine.roomCorrectionConfiguration
                app.profiles.saveCurrentSystemProfile(named: "Group")
                let gone = Self.calibratedGroup(trimDB: -6, delayMilliseconds: 1.5)
                app.engine.setOutputGroup(gone.outputGroup)
                try app.profiles.replaceSelectedSystemSpeakerRouting(gone)
                try app.profiles.replaceSelectedSystemGroupCalibration(routing: gone, roomCorrection: Self.room(-6))
                // E36 S14: a system without the crossover is not applied over it; the user removes it first.
                if !nextIsGroup { try app.profiles.replaceSelectedSystemSpeakerRouting(nil, lowerHighPass: .confirmed) }
                // This rig builds routed sessions only, so nothing plays once the crossover is removed.
                if playing && nextIsGroup { try app.engine.start() }
                app.engine.transport.setupChangeRestart = {}
                defer { app.engine.transport.setupChangeRestart = nil }

                app.profiles.deleteSelectedSystemProfile()
                XCTAssertEqual(app.profiles.selectedSystemProfileID, next, "\(label): \(app.profiles.lastErrorDescription ?? "")")
                XCTAssertEqual(app.engine.speakerRoutingConfiguration, nextRouting, label)
                XCTAssertEqual(app.engine.roomCorrectionConfiguration, nextRoom, label)
                XCTAssertEqual(app.engine.activeOutputGroup?.deviceUIDs, nextIsGroup ? ["dac", "other"] : nil, label)

                let room = try Self.room(-3)
                var routing = nextRouting
                if nextIsGroup {
                    routing = Self.calibratedGroup(trimDB: -2, delayMilliseconds: 0.4)
                    try app.profiles.replaceSelectedSystemGroupCalibration(routing: try XCTUnwrap(routing), roomCorrection: room)
                } else {
                    try app.profiles.replaceSelectedSystemRoomCorrection(room, calibrationSummary: nil)
                }
                let stored = try XCTUnwrap(app.profiles.selectedSystemProfile?.state)
                XCTAssertEqual(stored.speakerRouting, routing, label)
                XCTAssertEqual(stored.roomCorrection, room, label)
                XCTAssertEqual(stored.systemArrangement?.outputs.group, nil, label)
                app.engine.stop()
                let relaunched = try launch()
                XCTAssertEqual(relaunched.engine.speakerRoutingConfiguration, routing, label)
                XCTAssertEqual(relaunched.engine.roomCorrectionConfiguration, room, label)
                XCTAssertEqual(relaunched.engine.activeOutputGroup?.deviceUIDs, nextIsGroup ? ["dac", "other"] : nil, label)
            }
        }
    }

    func testASystemIsNotDeletedWhenTheNextOneCannotBeApplied() throws {
        let app = try launch()
        let first = try XCTUnwrap(app.profiles.selectedSystemProfileID)
        app.profiles.renameSelectedSystemProfile(to: "First")
        let second = app.profiles.saveCurrentSystemProfile(named: "Second")
        try app.profiles.replaceSelectedSystemSpeakerRouting(Self.active)
        app.profiles.useSystem(first, for: OutputKey(deviceUID: "gone"))
        app.profiles.deleteSelectedSystemProfile()
        XCTAssertEqual(app.profiles.selectedSystemProfileID, second)
        XCTAssertEqual(app.profiles.systemProfiles.count, 2)
        XCTAssertEqual(app.engine.speakerRoutingConfiguration, Self.active)
        let reason = app.profiles.lastErrorDescription ?? ""
        XCTAssertTrue(reason.contains("“Second” was not deleted because “First”"), reason)
    }

    // MARK: G71, G76, G78: the file

    func testACrossoverSurvivesAnOlderVersionRewritingTheFile() throws {
        let app = try launch()
        try app.profiles.replaceSelectedSystemSpeakerRouting(Self.active)
        try editArchive { $0["storesCrossovers"] = nil }
        let next = try launch()
        XCTAssertEqual(next.engine.speakerRoutingConfiguration, Self.active)
        XCTAssertNil(next.profiles.lastErrorDescription)
        // Removed by the user, it is off the list too.
        try next.profiles.replaceSelectedSystemSpeakerRouting(nil, lowerHighPass: .confirmed)
        XCTAssertEqual(ProfileStoreRecovery.keptCrossoverIDs(for: store), [])
    }

    func testAnUnreadableFileIsKeptAndTheUserIsTold() throws {
        let bytes = Data("not a profile file".utf8)
        try bytes.write(to: store)
        let app = try launch()
        let notice = try XCTUnwrap(app.profiles.storageNotice)
        let copies = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.contains("unreadable-") }
        XCTAssertEqual(copies.count, 1)
        XCTAssertTrue(notice.contains(copies[0]) && notice.contains("crossover"), notice)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(copies[0])), bytes)
        // The same bytes again make no second copy; other bytes do.
        try bytes.write(to: store)
        XCTAssertEqual(ProfileStoreRecovery.keepCopy(of: store), copies[0])
        try Data("other".utf8).write(to: store)
        XCTAssertNotEqual(ProfileStoreRecovery.keepCopy(of: store), copies[0])
        app.profiles.dismissStorageNotice()
        XCTAssertNil(app.profiles.storageNotice)
    }

    func testASystemLeftOutAtLoadIsNamedAndTheFileKept() throws {
        let app = try launch()
        _ = app.profiles.saveCurrentSystemProfile(named: "Den")
        try app.profiles.replaceSelectedSystemSpeakerRouting(Self.active)
        XCTAssertNil(try launch().profiles.storageNotice, "nothing to say about a good file")
        // Bass off with a subwoofer in the device profile: a combination the load check drops.
        let sub = OutputDeviceProfileConfiguration(
            enabled: true, programLayout: .stereo,
            speakerAssignments: [SemanticSpeakerOutputAssignment(role: .frontLeft, destination: Self.ep("dac", 0)),
                                 SemanticSpeakerOutputAssignment(role: .frontRight, destination: Self.ep("dac", 1))],
            subwooferAssignments: [PhysicalSubwooferOutputAssignment(index: 0, destination: Self.ep("dac", 4))])
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(sub))
        try editArchive { archive in
            var systems = archive["systemProfiles"] as! [[String: Any]]
            let index = systems.firstIndex { $0["name"] as? String == "Den" }!
            var state = systems[index]["state"] as! [String: Any]
            state["outputDeviceProfile"] = encoded
            systems[index]["state"] = state
            archive["systemProfiles"] = systems
        }
        let next = try launch()
        XCTAssertFalse(next.profiles.systemProfiles.contains { $0.name == "Den" })
        let notice = try XCTUnwrap(next.profiles.storageNotice)
        XCTAssertTrue(notice.contains("The Playback System “Den”") && notice.contains("unreadable-"), notice)
    }

    func testARestoreSaysWhenACrossoverDidNotComeBack() throws {
        let app = try launch()
        let plain = app.profiles.makeBackupSnapshot()
        app.profiles.renameSelectedSystemProfile(to: "Den")
        try app.profiles.replaceSelectedSystemSpeakerRouting(Self.active)
        let full = app.profiles.makeBackupSnapshot()
        let uids: Set<String> = ["dac", "other", "third"]
        var old = full
        old.storesCrossovers = nil

        XCTAssertNil(try app.profiles.restoreBackupSnapshot(full, availableOutputUIDs: uids).crossoverNotice)
        let earlier = try app.profiles.restoreBackupSnapshot(old, availableOutputUIDs: uids)
        XCTAssertTrue((earlier.crossoverNotice ?? "").contains("“Den” came back without one"), earlier.crossoverNotice ?? "no notice")
        XCTAssertEqual(app.profiles.storageNotice, earlier.crossoverNotice)
        XCTAssertNil(try app.profiles.restoreBackupSnapshot(full, availableOutputUIDs: uids).crossoverNotice)
        XCTAssertNil(app.profiles.storageNotice)
        let replaced = try app.profiles.restoreBackupSnapshot(plain, availableOutputUIDs: uids)
        XCTAssertTrue((replaced.crossoverNotice ?? "").contains("“Den” had a crossover"), replaced.crossoverNotice ?? "no notice")
    }

    // MARK: G75, G80, G81: what a save carries

    func testSaveAndSaveAsKeepTheHeadphoneListAndCorrectionStrength() throws {
        let app = try launch()
        app.profiles.setSelectedSystemCorrectionStrength(0.5)
        try app.profiles.editSelectedSystemHeadphoneList { $0 = HeadphoneList() }
        let list = app.profiles.selectedSystemProfile?.state.headphoneList
        XCTAssertNotNil(list)
        XCTAssertFalse(app.profiles.selectedSystemProfileIsDirty)
        app.profiles.overwriteSelectedSystemProfile()
        XCTAssertEqual(app.profiles.selectedSystemProfile?.state.correctionStrength, 0.5)
        _ = app.profiles.saveCurrentSystemProfile(named: "Copy")
        XCTAssertEqual(app.profiles.selectedSystemProfile?.state.correctionStrength, 0.5)
        XCTAssertEqual(app.profiles.selectedSystemProfile?.state.headphoneList, list)
    }

    func testACopyOfASystemWaitingForReviewWaitsToo() throws {
        let app = try launch()
        try app.profiles.replaceSelectedSystemSpeakerRouting(Self.active)
        app.profiles.associateSelectedSystemWithCurrentOutput()
        var backup = app.profiles.makeBackupSnapshot()
        backup.systemProfiles[0].state.associatedOutputUID = "gone"
        let target = try launch(restore: false)  // the engine holds nothing of it
        _ = try target.profiles.restoreBackupSnapshot(backup, availableOutputUIDs: ["dac"])
        let imported = backup.systemProfiles[0].id
        XCTAssertNotNil(target.profiles.hardwareMappingRequirement(for: imported))
        _ = target.profiles.selectSystemProfile(imported)
        let copy = target.profiles.saveCurrentSystemProfile(named: "Copy")
        XCTAssertNotEqual(copy, imported)
        XCTAssertEqual(target.profiles.hardwareMappingRequirement(for: copy)?.importedDeviceUIDs,
                       target.profiles.hardwareMappingRequirement(for: imported)?.importedDeviceUIDs)
        XCTAssertNotNil(target.profiles.hardwareMappingRequirement(for: copy))
    }

    func testSwitchingTheLegacyRoutingOffKeepsACrossoverStoredOnItsOwn() throws {
        let app = try launch()
        try app.profiles.replaceSelectedSystemSpeakerRouting(Self.active)
        let buses: [SpeakerOutputBus] = [.leftFullRange, .rightFullRange]
        let legacy = MultiOutputRoutingConfiguration(enabled: true, routes: buses.enumerated().map { index, bus in
            SpeakerOutputRoute(name: bus.displayName, bus: bus, destination: Self.ep("dac", UInt32(index)))
        })
        var backup = app.profiles.makeBackupSnapshot()
        backup.systemProfiles[0].state.outputRouting = legacy
        try app.profiles.replaceSelectedSystemSpeakerRouting(nil, lowerHighPass: .confirmed)  // E36 S14
        _ = try app.profiles.restoreBackupSnapshot(backup, availableOutputUIDs: ["dac", "other", "third"])
        XCTAssertEqual(app.profiles.selectSystemProfile(backup.systemProfiles[0].id), .applied)  // a restore only stores
        XCTAssertEqual(app.engine.multiOutputRoutingConfiguration, legacy)
        XCTAssertEqual(app.profiles.selectedSystemProfile?.state.speakerRouting, Self.active)
        try app.profiles.replaceSelectedSystemOutputRouting(nil)
        XCTAssertEqual(app.profiles.selectedSystemProfile?.state.speakerRouting, Self.active, "it is the crossover, not a leftover")
        XCTAssertNotNil(app.profiles.storedCrossoverBlock, "and nothing plays until it is loaded")
        XCTAssertNil(app.profiles.loadStoredCrossoverAgain())
        XCTAssertEqual(app.engine.speakerRoutingConfiguration, Self.active)
    }

    // MARK: G87, lowering a tweeter's high-pass

    private func assertAsks(_ error: Error, _ from: String, _ to: String?, file: StaticString = #filePath, line: UInt = #line) {
        guard case SpeakerSetupRefusal.highPassLowered(let lowering) = error else {
            return XCTFail("\(error)", file: file, line: line)
        }
        XCTAssertTrue(lowering.message.contains("Left High"), lowering.message, file: file, line: line)
        XCTAssertTrue(lowering.message.contains(from), lowering.message, file: file, line: line)
        if let to { XCTAssertTrue(lowering.message.contains(to), lowering.message, file: file, line: line) }
    }

    func testLoweringATweetersHighPassByMoreThanAnOctaveIsRefusedUntilConfirmed() throws {
        for multiDAC in [false, true] {
            flags.setEnabled(multiDAC, for: .multiDAC)
            try? FileManager.default.removeItem(at: store)
            let app = try launch()
            let set = { try app.profiles.replaceSelectedSystemSpeakerRouting($0) }
            try set(Self.corners(4_000))
            let stored = app.profiles.selectedSystemProfile?.state
            XCTAssertThrowsError(try set(Self.corners(1_999))) { assertAsks($0, "4000 Hz", "1999 Hz") }
            XCTAssertEqual(app.engine.speakerRoutingConfiguration, Self.corners(4_000))
            XCTAssertEqual(app.profiles.selectedSystemProfile?.state, stored, "nothing was written")
            XCTAssertThrowsError(try set(nil)) { assertAsks($0, "4000 Hz", nil) }
            try set(Self.corners(2_000))  // exactly one octave
            XCTAssertThrowsError(try set(Self.corners(1_500)), "two small steps are one large one") { assertAsks($0, "4000 Hz", "1500 Hz") }
            try app.profiles.replaceSelectedSystemSpeakerRouting(Self.corners(1_500), lowerHighPass: .confirmed)
            XCTAssertEqual(app.engine.speakerRoutingConfiguration, Self.corners(1_500))
            try set(Self.corners(800))  // from the corner the user confirmed
            XCTAssertThrowsError(try set(Self.corners(6_000))) { assertRaise($0, "800 Hz", "6000 Hz") }  // the woofer's side (G116)
        }
    }

    /// Neither an undo and redo nor another role for a while counts as the user's confirmation.
    func testAnUndoOrARoleChangeDoesNotResetTheReference() throws {
        let app = try launch()
        func set(_ routing: SpeakerRoutingConfiguration, _ consent: HighPassConsent = .ask) throws {
            try app.profiles.replaceSelectedSystemSpeakerRouting(routing, lowerHighPass: consent)
        }
        try set(Self.corners(2_000))
        try set(Self.corners(1_100))
        try set(Self.corners(2_000), .goingBack)
        try set(Self.corners(1_100), .goingBack)
        XCTAssertThrowsError(try set(Self.corners(600))) { assertAsks($0, "2000 Hz", "600 Hz") }
        // An undone raise is not held against the user.
        try set(Self.corners(5_000), .confirmed)
        try set(Self.corners(1_100), .goingBack)
        try set(Self.corners(1_050))

        func midrange(_ hz: Double) -> SpeakerRoutingConfiguration {
            var routing = Self.corners(hz)
            for s in routing.speakers.indices {
                for w in routing.speakers[s].ways.indices where routing.speakers[s].ways[w].effectiveHighPassHz != nil {
                    routing.speakers[s].ways[w].role = .midrange
                }
            }
            return routing
        }
        let tweeter = Self.corners(600)
        var references = HighPassLoweringCheck.updated([:], from: nil, to: Self.corners(2_000), consent: .ask)
        references = HighPassLoweringCheck.updated(references, from: Self.corners(2_000), to: midrange(2_000), consent: .ask)
        XCTAssertNil(HighPassLoweringCheck.lowered(from: midrange(2_000), to: midrange(600), references: references), "no tweeter")
        references = HighPassLoweringCheck.updated(references, from: midrange(2_000), to: midrange(600), consent: .ask)
        XCTAssertEqual(HighPassLoweringCheck.lowered(from: midrange(600), to: tweeter, references: references)?.fromHz, 2_000)
        references = HighPassLoweringCheck.updated(references, from: midrange(600), to: tweeter, consent: .confirmed)
        XCTAssertNil(HighPassLoweringCheck.lowered(from: tweeter, to: Self.corners(400), references: references))
    }

    /// Confirming one tweeter keeps the reference of an output the question did not name: here one that is a midrange for now.
    func testAConfirmationKeepsTheReferenceOfAnOutputItDidNotName() throws {
        func setup(_ left: Double, _ right: Double, rightIsTweeter: Bool = true) -> SpeakerRoutingConfiguration {
            var routing = Self.corners(left)
            routing.speakers[1] = Self.corners(right).speakers[1]
            for w in routing.speakers[1].ways.indices where routing.speakers[1].ways[w].effectiveHighPassHz != nil {
                routing.speakers[1].ways[w].role = rightIsTweeter ? .tweeter : .midrange
            }
            return routing
        }
        let steps = [setup(3_000, 2_000), setup(3_000, 2_000, rightIsTweeter: false), setup(3_000, 600, rightIsTweeter: false)]
        var references = HighPassLoweringCheck.updated([:], from: nil, to: steps[0], consent: .ask)
        for (old, new) in zip(steps, steps.dropFirst()) {
            XCTAssertNil(HighPassLoweringCheck.lowered(from: old, to: new, references: references))
            references = HighPassLoweringCheck.updated(references, from: old, to: new, consent: .ask)
        }
        let confirmed = setup(1_000, 600, rightIsTweeter: false)
        let asked = HighPassLoweringCheck.lowered(from: steps[2], to: confirmed, references: references)
        XCTAssertEqual(asked?.driver, "Left High")
        XCTAssertEqual(asked?.others, [])
        references = HighPassLoweringCheck.updated(references, from: steps[2], to: confirmed, consent: .confirmed)
        let back = HighPassLoweringCheck.lowered(from: confirmed, to: setup(1_000, 600), references: references)
        XCTAssertEqual(back?.driver, "Right High")
        XCTAssertEqual(back?.fromHz, 2_000)
    }

    /// One answer names every tweeter it covers and starts afresh only for those.
    func testAConfirmationCoversOnlyTheTweetersItMoved() throws {
        func corners(_ left: Double, _ right: Double) -> SpeakerRoutingConfiguration {
            var routing = Self.corners(left)
            routing.speakers[1] = Self.corners(right).speakers[1]
            return routing
        }
        var references = HighPassLoweringCheck.updated([:], from: nil, to: corners(4_000, 4_000), consent: .ask)
        let both = HighPassLoweringCheck.lowered(from: corners(4_000, 4_000), to: corners(1_000, 1_500), references: references)
        XCTAssertEqual(both?.driver, "Left High")
        XCTAssertEqual(both?.others.map(\.driver), ["Right High"])
        XCTAssertTrue(both?.message.contains("Right High, from 4000 Hz to 1500 Hz") == true, both?.message ?? "nil")

        references = HighPassLoweringCheck.updated(references, from: corners(4_000, 4_000), to: corners(4_000, 2_000), consent: .ask)
        references = HighPassLoweringCheck.updated(references, from: corners(4_000, 2_000), to: corners(1_500, 2_000), consent: .confirmed)
        XCTAssertNil(HighPassLoweringCheck.lowered(from: corners(1_500, 2_000), to: corners(800, 2_000), references: references))
        XCTAssertEqual(HighPassLoweringCheck.lowered(from: corners(1_500, 2_000), to: corners(1_500, 1_000), references: references)?.fromHz, 4_000)
    }

    func testUndoLaunchSwitchAndRestoresAreNotAskedAboutTheHighPass() async throws {
        let app = try launch()
        let low = try XCTUnwrap(app.profiles.selectedSystemProfileID)
        try app.profiles.replaceSelectedSystemSpeakerRouting(Self.corners(1_000))
        let snapshots = ConfigurationSnapshotService(
            engine: app.engine, profiles: app.profiles,
            store: ConfigurationSnapshotStore(url: root.appendingPathComponent("snapshots.json")))
        let saved = snapshots.save(named: "Low"), backup = app.profiles.makeBackupSnapshot()
        let before = SpeakersPageEditState.current(engine: app.engine, profiles: app.profiles)
        func raise() throws { try app.profiles.replaceSelectedSystemSpeakerRouting(Self.corners(4_000), lowerHighPass: .confirmed) }
        func isLow(_ what: String) { XCTAssertEqual(app.engine.speakerRoutingConfiguration, Self.corners(1_000), what) }

        try raise()
        try SpeakersPageEditState.apply(before, engine: app.engine, profiles: app.profiles)
        isLow("undo")
        try raise()
        try snapshots.restore(saved.id)
        isLow("snapshot restore")
        try raise()
        let restored = await app.profiles.commit(Self.change { $0.routing = .captured(Self.corners(1_000)) }, intent: .restore)
        XCTAssertEqual(restored.outcome, .committed)
        isLow("undo of a setup change")
        _ = app.profiles.saveCurrentSystemProfile(named: "High")
        try raise()
        XCTAssertEqual(app.profiles.selectSystemProfile(low), .applied)
        isLow("switch")
        XCTAssertThrowsError(try { try raise(); try app.profiles.replaceSelectedSystemSpeakerRouting(Self.corners(1_000)) }(),
                             "an edit after it is asked again")
        _ = try app.profiles.restoreBackupSnapshot(backup, availableOutputUIDs: ["dac", "other", "third"])
        XCTAssertEqual(app.profiles.selectSystemProfile(low), .applied)  // a restore only stores
        isLow("backup restore")
        XCTAssertEqual(try launch().engine.speakerRoutingConfiguration, Self.corners(1_000), "launch")
    }

    func testACommittedChangeAsksToo() async throws {
        let app = try launch()
        try app.profiles.replaceSelectedSystemSpeakerRouting(Self.corners(4_000))
        let lower = Self.change { $0.routing = .captured(Self.corners(1_500)) }
        let asked = await app.profiles.commit(lower)
        guard case .refused(let reason) = asked.outcome else { return XCTFail("\(asked.outcome)") }
        XCTAssertTrue(reason.contains("4000 Hz") && reason.contains("1500 Hz"), reason)
        XCTAssertEqual(app.engine.speakerRoutingConfiguration, Self.corners(4_000))
        let confirmed = await app.profiles.commit(lower, lowersHighPass: true)
        XCTAssertEqual(confirmed.outcome, .committed)
        XCTAssertEqual(app.engine.speakerRoutingConfiguration, Self.corners(1_500))
    }

    // MARK: G88 to G92

    /// What a page stores while playback starts again, and no setup change writes, survives the undo of a failed start.
    func testAnEditDuringARestartThatFailsIsKept() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let app = try playingActive()
        func editMeanwhile() {
            app.profiles.setSelectedSystemCorrectionStrength(0.25)
            XCTAssertThrowsError(try app.profiles.editSelectedSystemHeadphoneList { _ in }, "hardware edits are refused meanwhile")
            app.profiles.useSelectedSystem(for: OutputKey(deviceUID: "third"))
        }
        installStart(app, failing: 1, during: editMeanwhile)
        let result = await app.profiles.commit(Self.toGroup)
        XCTAssertEqual(result.outcome, .rolledBack("injected"))
        XCTAssertEqual(app.profiles.selectedSystemProfile?.state.correctionStrength, 0.25)
        XCTAssertNotEqual(app.profiles.selectedSystemProfile?.state.associatedOutputUID, "third")
        XCTAssertNil(app.profiles.selectedSystemProfile?.state.storedOutputGroup)
        XCTAssertEqual(try launch().profiles.selectedSystemProfile?.state.correctionStrength, 0.25, "and saved")
    }

    func testAGroupWithOtherSettingsStopsFirst() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let app = try playingActive()
        installStart(app)
        _ = await app.profiles.commit(Self.toGroup)
        let narrower = Self.change { $0.group = .captured(Self.group(["dac", "other"], channelsInUse: 6)) }
        let plan = try SpeakerSetupPlanner.plan(
            from: .capture(engine: app.engine, profiles: app.profiles), to: narrower, facts: app.profiles.setupFacts).get()
        XCTAssertEqual(plan.playback, .stopFirst)
        var starts = 0
        installStart(app) { starts += 1 }
        let result = await app.profiles.commit(narrower)
        XCTAssertEqual(result.outcome, .committed)
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(app.engine.activeOutputGroup, Self.group(["dac", "other"], channelsInUse: 6))
    }

    func testPartsThatCouldNotBePutBackRefuseEveryStartUntilTheSystemIsLoadedOrTheUserAccepts() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        for accepts in [false, true] {
            let app = try playingActive()
            installStart(app)
            app.engine.transport.setupWriteObserverForTesting = { if $0 == "gain" { throw Injected() } }
            let result = await app.profiles.commit(Self.toGroup)
            app.engine.transport.setupWriteObserverForTesting = nil
            XCTAssertEqual(result.notRestored, ["gain"])
            XCTAssertThrowsError(try app.engine.start()) {
                XCTAssertTrue($0.localizedDescription.contains("Not put back: gain"), $0.localizedDescription)
            }
            // The card shows it within the page at both window sizes, with its two ways out.
            for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
                let width = size.width - 280
                let page = HostedPage(
                    VStack(spacing: 0) {
                        StoredCrossoverBanner(engine: app.engine, profiles: app.profiles)
                        StoredCrossoverBlockCard(engine: app.engine, profiles: app.profiles)
                    }.frame(width: width), size: CGSize(width: width, height: 500))
                XCTAssertTrue(page.selectableTexts.contains { $0.text.contains("Not put back: gain") })
                XCTAssertLessThanOrEqual(page.hosting.fittingSize.width, width + 0.5)
                XCTAssertLessThan(page.hosting.fittingSize.height, 260)
            }
            if accepts { app.profiles.playWithoutMissingParts() } else { XCTAssertNil(app.profiles.loadStoredCrossoverAgain()) }
            XCTAssertNil(app.profiles.storedCrossoverBlock)
            XCTAssertNoThrow(try app.engine.start())
        }
    }

    func testTheStorageNoticeFitsThePage() throws {
        try Data("not a profile file".utf8).write(to: store)
        let app = try launch()
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            let width = size.width - 280
            let page = HostedPage(
                StoredCrossoverBanner(engine: app.engine, profiles: app.profiles).frame(width: width),
                size: CGSize(width: width, height: 400))
            XCTAssertLessThanOrEqual(page.hosting.fittingSize.width, width + 0.5)
            XCTAssertGreaterThan(page.hosting.fittingSize.height, 10, "it is shown")
            XCTAssertLessThan(page.hosting.fittingSize.height, 140)
        }
    }

    /// The signal Follow macOS output waits for comes once per change, after the change has ended.
    func testTheEndOfASetupChangeIsAnnouncedOnce() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let app = try playingActive()
        var ended = 0
        app.engine.transport.setupChangeEnded = {
            ended += 1
            XCTAssertFalse(app.engine.setupChangeRunning)
        }
        installStart(app) { XCTAssertTrue(app.engine.setupChangeRunning) }
        _ = await app.profiles.commit(Self.toGroup)
        XCTAssertEqual(ended, 1, "with a restart")
        app.engine.stop()
        _ = await app.profiles.commit(Self.change { $0.group = .captured(nil) })
        XCTAssertEqual(ended, 2, "without one")
    }

    func testAChangeWhilePlaybackWaitsForADeviceOrAnotherApp() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        // Held by another app: the change is made and playback goes on waiting, on the new setup.
        let held = try launch()
        try held.profiles.replaceSelectedSystemSpeakerRouting(Self.active)
        held.monitor.owner = 1  // launchd: alive, and not this app
        try held.engine.start()
        XCTAssertEqual(held.engine.lifecycleState, .outputHeldByAnotherApp)
        installStart(held)
        let result = await held.profiles.commit(Self.change { $0.routing = .captured(Self.corners(2_500)) })
        XCTAssertEqual(result.outcome, .committed)
        XCTAssertFalse(result.processingWasStopped)
        XCTAssertEqual(held.engine.lifecycleState, .outputHeldByAnotherApp)
        XCTAssertEqual(held.engine.speakerRoutingConfiguration, Self.corners(2_500))
        held.monitor.owner = nil

        // Unplugged: a change that still needs the device is refused by name, and playback goes on waiting for it.
        let app = try playingActive()
        installStart(app)
        let dac = app.catalog.devices.removeFirst()
        app.monitor.onDeviceListChanged?()
        XCTAssertEqual(app.engine.lifecycleState, .recoveringOutput)
        let refused = await app.profiles.commit(Self.change { $0.routing = .captured(Self.corners(2_500)) })
        guard case .refused(let reason) = refused.outcome else { return XCTFail("\(refused.outcome)") }
        XCTAssertTrue(reason.contains("not connected"), reason)
        XCTAssertEqual(app.engine.lifecycleState, .recoveringOutput)
        XCTAssertEqual(app.engine.speakerRoutingConfiguration, Self.active)
        app.catalog.devices.insert(dac, at: 0)
    }

    // MARK: Full setup's Save (part 1, added after its review)

    func testFullSetupSaveIsRefusedWhileASetupChangeRunsAndCanBePressedAgain() async throws {
        let rig = try OfflineSetupRig(rate: 48_000)
        defer { rig.tearDown() }
        try await rig.driveToSave(label: "save")
        rig.model.setProfileName("Refused")
        let count = rig.profiles.systemProfiles.count
        rig.engine.transport.setupChangeRunning = true
        rig.model.save()
        rig.engine.transport.setupChangeRunning = false
        XCTAssertEqual(rig.model.message, SpeakerSetupRefusal.changeRunning.localizedDescription)
        XCTAssertEqual(rig.model.step, .save)
        XCTAssertTrue(rig.model.isRunning, "the flow is not finished")
        XCTAssertNil(rig.model.savedProfileName)
        XCTAssertEqual(rig.profiles.systemProfiles.count, count)
        rig.model.save()
        XCTAssertNil(rig.model.message)
        XCTAssertNotNil(rig.model.savedProfileName)
        XCTAssertEqual(rig.profiles.systemProfiles.count, count + 1)
    }

    // MARK: G98, a crash in the gap

    private enum CrashPoint { case inTheGap, beforeTheRestore, afterTheRestore }

    /// Plays through a crossover, changes the setup, and takes the process away at `point`: the file and the devices stay as
    /// they were at that moment.
    private func crash(
        _ point: CrashPoint = .inTheGap, hasMute: Bool = true, routing: SpeakerRoutingConfiguration = active,
        inTheGap: @escaping (App) throws -> Void = { _ in }
    ) async throws -> Volume {
        try? FileManager.default.removeItem(at: muteRecords)
        let hardware = Volume()
        hardware.hasMute = hasMute
        hardware.levels = [70: 0.4, 71: 0.6]
        let app = try playingActive(routing, on: hardware, recordsMutes: true)
        var left: Volume?, file: Data?
        let take = {
            guard left == nil else { return }
            left = app.volume.afterTheApp()
            file = try? Data(contentsOf: self.muteRecords)
        }
        installStart(app) {
            try? inTheGap(app)
            if point == .inTheGap { return take() }
            app.volume.willWrite = {
                if point == .beforeTheRestore { take() }
            }
        }
        let result = await app.profiles.commit(Self.toGroup)
        XCTAssertEqual(result.outcome, .committed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: muteRecords.path), "removed once every device is back")
        app.volume.willWrite = nil
        if point == .afterTheRestore { left = app.volume.afterTheApp() }
        app.engine.recovery.muteRecords = nil  // the process is gone
        if point == .afterTheRestore { file = try restoringRecord() }
        try XCTUnwrap(file).write(to: muteRecords)
        return try XCTUnwrap(left)
    }

    /// The file between the restore and its removal.
    private func restoringRecord(level: Double = 0.4) throws -> Data {
        let store = SetupMuteRecordStore(url: muteRecords)
        store.set(.init(restore: .init(
            uid: "dac", unmute: true, volume: nil, forSetupChange: true, levelWhenMuted: level), phase: .restoring), for: "dac")
        return try Data(contentsOf: muteRecords)
    }

    private func finishLaunch(_ app: App, start: Bool = false) async {
        app.engine.prepareForUse()
        await app.engine.holdingMutesFromLastRun { if start { try? app.engine.start() } }
    }

    private func assertSettled(_ app: App, _ what: String, line: UInt = #line) {
        XCTAssertFalse(app.engine.recovery.crossoverGap.active, what, line: line)
        XCTAssertTrue(app.engine.recovery.exclusiveHoldRestores.isEmpty, what, line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: muteRecords.path), what, line: line)
    }

    func testTheRecordIsOnDiskBeforeTheDeviceIsTouchedAndGoneOnceItIsBack() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        for hasMute in [true, false] {
            let hardware = Volume()
            hardware.hasMute = hasMute
            hardware.levels[70] = 0.4
            let app = try playingActive(on: hardware, recordsMutes: true)
            var phases: [SetupMuteRecordStore.Phase?] = []
            hardware.willWrite = { [muteRecords] in
                let entry = SetupMuteRecordStore(url: muteRecords).entries["dac"]
                phases.append(entry?.phase)
                XCTAssertEqual(entry?.restore.unmute, hasMute)
                XCTAssertEqual(entry?.restore.volume, hasMute ? nil : 0.4)
            }
            installStart(app)
            _ = await app.profiles.commit(Self.toGroup)
            XCTAssertEqual(phases, [.muted, .restoring], "mute control: \(hasMute)")
            assertSettled(app, "mute control: \(hasMute)")
        }
    }

    /// Nothing here depends on a flag: the mute is live for everyone.
    func testTheNextLaunchPutsBackWhatACrashInTheGapLeft() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        for flag in [true, false] {
            for hasMute in [true, false] {
                flags.setEnabled(true, for: .multiDAC)
                let hardware = try await crash(hasMute: hasMute)
                XCTAssertTrue(hardware.isSilent(70), "the crash leaves it silent")
                flags.setEnabled(flag, for: .multiDAC)
                let app = try launch(on: hardware, recordsMutes: true)
                app.engine.prepareForUse()
                XCTAssertTrue(hardware.isSilent(70), "not before the launch has decided")
                // E39 G145: a group's level is the app's own, 100 % until it is changed, over the device's own 0.4.
                XCTAssertEqual(app.engine.masterVolumeConfiguration.level, flag ? 1 : 0.4, "the engine's mute is not the user's")
                XCTAssertFalse(app.engine.masterVolumeConfiguration.muted)
                await app.engine.holdingMutesFromLastRun {}
                XCTAssertFalse(hardware.isSilent(70), "flag \(flag), mute control \(hasMute)")
                XCTAssertEqual(hardware.levels[70], 0.4)
                XCTAssertEqual(hardware.levels[71], 0.6, "a device the app did not mute is not written")
                XCTAssertNil(app.engine.lastErrorDescription)
                assertSettled(app, "flag \(flag), mute control \(hasMute)")
            }
        }
    }

    /// G61 holds at launch too: the mute comes off only when the new session runs.
    func testALaunchStraightIntoProcessingKeepsTheTweeterMutedUntilItRuns() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let hardware = try await crash()
        let app = try launch(on: hardware, recordsMutes: true)
        var states: [AudioLifecycleState] = []
        hardware.willWrite = { states.append(app.engine.lifecycle.state) }
        await finishLaunch(app, start: true)
        XCTAssertEqual(states, [.running])
        XCTAssertFalse(hardware.isSilent(70))
        assertSettled(app, "running")

        // A start that is refused ends the gap, as in any change.
        let again = try await crash()
        let refused = try launch(on: again, recordsMutes: true)
        refused.monitor.refusesListener = true
        await finishLaunch(refused, start: true)
        XCTAssertNotEqual(refused.engine.lifecycleState, .running)
        XCTAssertFalse(again.isSilent(70))
        assertSettled(refused, "refused")
    }

    /// After a crash the product opens in Safe Launch: nothing plays until the user chooses, so the mute waits too.
    func testSafeLaunchKeepsTheMuteUntilTheUserHasChosen() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        for silentAfterwards in [false, true] {
            if silentAfterwards { try requireGraduated(.silenceWhenOff) }
            let hardware = try await crash()
            let app = try launch(on: hardware, recordsMutes: false)
            app.engine.recovery.muteRecords = SetupMuteRecordStore(url: muteRecords)
            let suite = testSuiteName("SetupChangeGapTests-\(UUID().uuidString)")
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defaults.set(true, forKey: PreferenceKeys.Application.systemAudioHasRun)
            addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
            let product = ProductController(audioEngine: app.engine, processingOffSilenceDefaults: defaults)
            product.startsSilentAtLaunch = silentAfterwards
            for _ in 0..<5 { product.recovery.recordStartFailure(.audioStart, description: "crash") }
            XCTAssertTrue(product.recovery.safeLaunchActive)
            product.loadMutesFromLastRun()
            app.engine.prepareForUse()
            await product.startAtLaunch()
            try await Task.sleep(for: .milliseconds(200))
            app.monitor.onDeviceListChanged?()
            app.engine.crossoverGapLimitReached(app.engine.recovery.crossoverGap.generation)
            XCTAssertTrue(hardware.isSilent(70), "still waiting for the choice")
            XCTAssertTrue(FileManager.default.fileExists(atPath: muteRecords.path), "a second crash here is covered too")
            app.engine.restoreSpeakerRoutingConfiguration(Self.active)
            var states: [AudioLifecycleState] = []
            hardware.willWrite = { states.append(app.engine.lifecycle.state) }
            product.recovery.openNormally()
            product.safeLaunchAnswered()
            for _ in 0..<150 where hardware.isSilent(70) { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertFalse(hardware.isSilent(70))
            XCTAssertEqual(states, [silentAfterwards ? .running : .idle], "a silent session that follows runs first")
            assertSettled(app, "answered")
            withExtendedLifetime(product) {}
        }
    }

    /// The main window's tasks run again whenever it is opened: they must not touch a later change's gap.
    func testOpeningTheWindowAgainLeavesALaterChangesGapAlone() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let hardware = try await crash()
        // A second record, for a device that is away, stays pending through all of this.
        SetupMuteRecordStore(url: muteRecords).set(.init(restore: .init(
            uid: "third", unmute: true, volume: nil, forSetupChange: true, levelWhenMuted: 0.3)), for: "third")
        try? FileManager.default.removeItem(at: store)
        let app = try launch(devices: ["dac", "other"], on: hardware, recordsMutes: false)
        app.engine.recovery.muteRecords = SetupMuteRecordStore(url: muteRecords)
        let suite = testSuiteName("SetupChangeGapTests-\(UUID().uuidString)")
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let product = ProductController(audioEngine: app.engine, processingOffSilenceDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        product.startsSilentAtLaunch = false
        product.loadMutesFromLastRun()
        app.engine.prepareForUse()
        await product.startAtLaunch()
        XCTAssertFalse(hardware.isSilent(70))
        XCTAssertEqual(Set(app.engine.recovery.uncheckedMutes.keys), ["third"])

        app.engine.beginCrossoverGap(["dac"])
        app.engine.recovery.crossoverGap.owned = true  // its start is still loading plug-ins
        let gap = app.engine.recovery.crossoverGap.generation
        product.loadMutesFromLastRun()
        await product.startAtLaunch()
        XCTAssertTrue(hardware.isSilent(70), "the change's start has not finished")
        XCTAssertEqual(app.engine.recovery.crossoverGap.generation, gap, "the start can still end its own gap")
        XCTAssertFalse(app.engine.recovery.mutesWaitForSafeLaunch)
        app.engine.endCrossoverGap(ifStill: gap)
        XCTAssertFalse(hardware.isSilent(70))
        withExtendedLifetime(product) {}
    }

    func testAMuteTheUserSetsWhileSafeLaunchWaitsIsLeftAlone() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        for hasMute in [true, false] {
            let hardware = try await crash(hasMute: hasMute)
            let app = try launch(on: hardware, recordsMutes: true)
            app.engine.recovery.mutesWaitForSafeLaunch = true
            await finishLaunch(app)
            XCTAssertTrue(hardware.isSilent(70))
            hardware.levels[70] = 0.9  // unmuted, turned up and, where it can be, muted again
            app.engine.recovery.mutesWaitForSafeLaunch = false
            await app.engine.holdingMutesFromLastRun {}
            XCTAssertEqual(hardware.writes, 0)
            XCTAssertEqual(hardware.muted.contains(70), hasMute)
            XCTAssertEqual(app.engine.lastErrorDescription?.contains("cannot tell") == true, hasMute)
            assertSettled(app, "mute control \(hasMute)")
        }
    }

    func testTheMessageAboutAMutedDeviceEndsWithTheMute() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let hardware = try await crash()
        hardware.levels[70] = 0.9
        try? FileManager.default.removeItem(at: store)
        let app = try launch(devices: ["other"], on: hardware, recordsMutes: true)
        await finishLaunch(app)
        app.catalog.devices = try launch(on: Volume()).catalog.devices
        app.monitor.onDeviceListChanged?()
        XCTAssertTrue(app.engine.lastErrorDescription?.contains("cannot tell") == true)
        hardware.muted = []
        try app.engine.selectOutput(uid: "dac")
        app.engine.restoreSpeakerRoutingConfiguration(Self.active)
        try app.engine.start()
        XCTAssertNil(app.engine.lastErrorDescription)
    }

    func testQuittingInSafeLaunchPutsTheDeviceBack() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let hardware = try await crash()
        let app = try launch(on: hardware, recordsMutes: true)
        app.engine.recovery.mutesWaitForSafeLaunch = true
        app.engine.prepareForUse()
        app.engine.shutdownForTermination()
        XCTAssertFalse(hardware.isSilent(70))
        assertSettled(app, "quit")
    }

    func testADeviceThatIsAwayAtLaunchIsPutBackWhenItReturns() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        for selected in ["dac", "other", nil] {
            let hardware = try await crash()
            let app = try launch(devices: ["dac", "other", "third"].filter { $0 != "dac" }, on: hardware, recordsMutes: true)
            app.engine.restoreSpeakerRoutingConfiguration(nil)
            if selected != "dac" { try app.engine.selectOutput(uid: selected) }
            await finishLaunch(app)
            XCTAssertTrue(hardware.isSilent(70))
            XCTAssertTrue(FileManager.default.fileExists(atPath: muteRecords.path), "kept for its return, in a later run too")
            XCTAssertNil(app.engine.lastErrorDescription, "an absent device waits without a message")
            app.catalog.devices.append(try launch(on: Volume()).catalog.devices[0])
            app.monitor.onDeviceListChanged?()
            XCTAssertFalse(hardware.isSilent(70), selected ?? "none")
            XCTAssertEqual(hardware.levels[70], 0.4)
            assertSettled(app, selected ?? "none")
        }
    }

    func testEveryDeviceOfTheChangeIsPutBackByItself() async throws {
        let hardware = Volume()
        hardware.levels = [70: 0.4, 71: 0.6, 72: 0.3]
        let crashed = try launch(on: hardware, recordsMutes: true)
        crashed.engine.beginCrossoverGap(["dac", "other", "third"])
        XCTAssertEqual(hardware.muted, [70, 71, 72])
        XCTAssertEqual(Set(SetupMuteRecordStore(url: muteRecords).entries.keys), ["dac", "other", "third"])
        crashed.engine.recovery.muteRecords = nil
        hardware.muted.remove(72)  // the user has already turned one back on
        let app = try launch(devices: ["dac", "third"], on: hardware, recordsMutes: true)
        await finishLaunch(app)
        XCTAssertEqual(hardware.muted, [71], "the one that is here; the other waits")
        XCTAssertEqual(Set(SetupMuteRecordStore(url: muteRecords).entries.keys), ["other"])
        app.engine.recovery.muteRecords = nil
        let next = try launch(on: hardware, recordsMutes: true)
        await finishLaunch(next)
        XCTAssertTrue(hardware.muted.isEmpty)
        assertSettled(next, "both")
    }

    func testASecondCrashDuringRecoveryIsRecoveredByTheNextLaunch() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let hardware = try await crash()
        let second = try launch(on: hardware, recordsMutes: true)
        second.engine.prepareForUse()
        XCTAssertTrue(hardware.isSilent(70))
        second.engine.recovery.muteRecords = nil  // gone again, before the launch had decided
        let third = try launch(on: hardware, recordsMutes: true)
        await finishLaunch(third)
        XCTAssertFalse(hardware.isSilent(70))
        assertSettled(third, "third run")

        // A device that refuses keeps its record for the launch after this one.
        let stuck = try await crash()
        stuck.refusesUnmute = true
        let refused = try launch(on: stuck, recordsMutes: true)
        await finishLaunch(refused)
        XCTAssertEqual(SetupMuteRecordStore(url: muteRecords).entries["dac"]?.phase, .muted)
        XCTAssertTrue(refused.engine.lastErrorDescription?.contains("could not turn it back up") == true)
        refused.engine.recovery.muteRecords = nil
        stuck.refusesUnmute = false
        let later = try launch(on: stuck, recordsMutes: true)
        await finishLaunch(later)
        XCTAssertFalse(stuck.isSilent(70))
        assertSettled(later, "accepted later")
    }

    func testAChangeTheUserMadeAfterTheCrashIsLeftAlone() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        typealias Case = (name: String, hasMute: Bool, change: (Volume) -> Void, told: Bool)
        let cases: [Case] = [
            ("unmuted", true, { $0.muted = [] }, false),
            ("unmuted and turned up", true, { $0.muted = []; $0.levels[70] = 0.9 }, false),
            ("muted, turned up", true, { $0.levels[70] = 0.9 }, true),
            ("muted, turned down", true, { $0.levels[70] = 0.2 }, true),
            ("one channel turned up under the mute", true, { $0.loudest[70] = 0.8 }, true),
            ("turned up from zero", false, { $0.levels[70] = 0.1 }, false)]
        for test in cases {
            let hardware = try await crash(hasMute: test.hasMute)
            test.change(hardware)
            let (muted, levels) = (hardware.muted, hardware.levels)
            let app = try launch(on: hardware, recordsMutes: true)
            await finishLaunch(app)
            XCTAssertEqual(hardware.writes, 0, test.name)
            XCTAssertEqual(hardware.muted, muted, test.name)
            XCTAssertEqual(hardware.levels, levels, test.name)
            XCTAssertEqual(app.engine.lastErrorDescription != nil, test.told, test.name)
            assertSettled(app, test.name)
        }
    }

    /// A choice made in the app during the gap is part of the record, but nothing comes back louder than it was.
    func testAChoiceMadeInTheAppDuringTheGapComesBackOnlyWhereItIsQuieter() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        for (hasMute, grouped) in [(true, false), (false, false), (true, true), (false, true)] {
            // With the flag off the group is ignored and the device's own volume is the app's, as before E39 G145.
            flags.setEnabled(grouped, for: .multiDAC)
            for (chosen, onDevice) in [(0.2, 0.2), (0.9, 0.4)] {
                let expected = grouped ? 0.4 : onDevice
                volumeStore = grouped ? try storedVolumes() : nil
                let hardware = try await crash(hasMute: hasMute) { app in
                    var volume = app.engine.masterVolumeConfiguration
                    volume.level = chosen
                    try app.engine.applyMasterVolumeConfiguration(volume, writeDevice: true)
                }
                let app = try launch(on: hardware, recordsMutes: true)
                await finishLaunch(app)
                XCTAssertFalse(hardware.muted.contains(70))
                XCTAssertEqual(hardware.levels[70], expected, "group \(grouped), mute control \(hasMute), chosen \(chosen)")
                if grouped { XCTAssertEqual(app.engine.masterVolumeConfiguration.level, chosen, "the app's own level") }
                assertSettled(app, "\(chosen)")
            }
        }
        for grouped in [false, true] {
            flags.setEnabled(grouped, for: .multiDAC)
            volumeStore = grouped ? try storedVolumes() : nil
            let hardware = try await crash { app in
                var volume = app.engine.masterVolumeConfiguration
                volume.muted = true
                try app.engine.applyMasterVolumeConfiguration(volume, writeDevice: true)
            }
            let app = try launch(on: hardware, recordsMutes: true)
            await finishLaunch(app)
            // E39 G145: a group's Mute is the app's own, so the engine's gain holds it and not the device's switch.
            if grouped {
                XCTAssertTrue(app.engine.masterVolumeConfiguration.muted, "the user muted it in the app")
                XCTAssertEqual(app.engine.currentMasterSoftwareGain, 0)
            } else {
                XCTAssertTrue(hardware.muted.contains(70), "the user muted it in the app")
            }
            XCTAssertNil(app.engine.lastErrorDescription)
            assertSettled(app, "muted in the app, group \(grouped)")
        }
    }

    func testACrashWhileTheDeviceWasPutBackNeverUndoesTheUsersMute() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        // Put back, but the record was not removed yet: nothing to do.
        let restored = try await crash(.afterTheRestore)
        let app = try launch(on: restored, recordsMutes: true)
        await finishLaunch(app)
        XCTAssertEqual(restored.writes, 0)
        XCTAssertNil(app.engine.lastErrorDescription)
        assertSettled(app, "restored")

        // The same, and the user has muted it since: it stays muted, and the message says why.
        let muted = try await crash(.afterTheRestore)
        muted.muted = [70]
        let next = try launch(on: muted, recordsMutes: true)
        await finishLaunch(next, start: true)
        XCTAssertEqual(muted.muted, [70])
        XCTAssertEqual(next.engine.lifecycleState, .running)
        XCTAssertTrue(next.engine.lastErrorDescription?.contains("cannot tell") == true, "still shown after the start")
        assertSettled(next, "muted by the user")

        // Before the write itself the file is the same, so this is left to the user too.
        let before = try await crash(.beforeTheRestore)
        let last = try launch(on: before, recordsMutes: true)
        await finishLaunch(last)
        XCTAssertTrue(before.isSilent(70))
        XCTAssertTrue(last.engine.lastErrorDescription?.contains("cannot tell") == true)
        assertSettled(last, "unknown")
    }

    func testARecordThatCannotBeReadOrMakesNoSenseChangesNothing() async throws {
        let good = "{\"uid\":\"dac\",\"unmute\":true,\"forSetupChange\":true,\"levelWhenMuted\":0.4}"
        func file(_ version: Int, _ restore: String, uid: String = "dac") -> String {
            "{\"version\":\(version),\"devices\":{\"\(uid)\":{\"phase\":\"muted\",\"restore\":\(restore)}}}"
        }
        let bad = [
            "", "{", "null", file(99, good), file(1, good, uid: "other"), file(1, "{}"),
            file(1, "{\"uid\":\"dac\",\"unmute\":false,\"volume\":7,\"forSetupChange\":true}"),
            file(1, "{\"uid\":\"dac\",\"unmute\":false,\"forSetupChange\":true}")]
        try FileManager.default.createDirectory(at: muteRecords.deletingLastPathComponent(), withIntermediateDirectories: true)
        for text in bad + [file(1, good)] {
            let hardware = Volume()
            hardware.levels[70] = 0.4
            hardware.muted = [70]
            try Data(text.utf8).write(to: muteRecords)
            let app = try launch(on: hardware, recordsMutes: true)
            await finishLaunch(app)
            XCTAssertEqual(hardware.isSilent(70), text != file(1, good), text)
        }
        // One bad entry does not lose the good one.
        let hardware = Volume()
        hardware.levels[70] = 0.4
        hardware.muted = [70]
        try Data("{\"version\":1,\"devices\":{\"other\":{},\"dac\":{\"phase\":\"muted\",\"restore\":\(good)}}}".utf8).write(to: muteRecords)
        let app = try launch(on: hardware, recordsMutes: true)
        await finishLaunch(app)
        XCTAssertFalse(hardware.isSilent(70))
    }

    /// A record from disk is not acted on while another app has the device.
    func testTheRecoveryWaitsForAnotherAppsHold() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let hardware = try await crash()
        let app = try launch(on: hardware, recordsMutes: true)
        app.monitor.owner = 1  // launchd: alive, and not this app
        await finishLaunch(app)
        XCTAssertTrue(hardware.isSilent(70))
        XCTAssertTrue(FileManager.default.fileExists(atPath: muteRecords.path))
        app.monitor.owner = nil
        app.monitor.onDeviceListChanged?()
        XCTAssertFalse(hardware.isSilent(70))
        assertSettled(app, "let go")
    }

    func testTheProductKeepsItsRecordsBesideTheRecoveryFile() {
        XCTAssertEqual(SetupMuteRecordStore.defaultURL().lastPathComponent, "setup-mute.json")
        XCTAssertEqual(
            SetupMuteRecordStore.defaultURL().deletingLastPathComponent(),
            ProductRecoveryStore.defaultStorageURL().deletingLastPathComponent())
        XCTAssertNotNil(ProductController().audioEngine.recovery.muteRecords, "wired in the app")
    }

    // MARK: A running output group with a stored calibration (S6b with S6f)

    /// One active speaker on each device of the group, with the levels and delays a calibration writes.
    private static func calibratedGroup(trimDB: Double, delayMilliseconds: Double) -> SpeakerRoutingConfiguration {
        var routing = SpeakerRoutingTemplate.twoWay.build(
            mains: [.init(lane: 0, name: "Left", endpoints: [ep("dac", 0), ep("dac", 1)]),
                    .init(lane: 1, name: "Right", endpoints: [ep("other", 0), ep("other", 1)])],
            crossoverHz: [2_000])!
        routing.outputGroup = group(["dac", "other"])
        for w in routing.speakers[1].ways.indices {
            routing.speakers[1].ways[w].trimDB = trimDB
            routing.speakers[1].ways[w].delayMilliseconds = delayMilliseconds
        }
        return routing
    }

    private static func room(_ db: Double) throws -> RoomCorrectionConfiguration {
        let frequencies = try RoomCorrectionCore.gridFrequencies()
        let zeros = [Double](repeating: 0, count: frequencies.count)
        let grid = RoomCorrectionGridDesign(
            correctionDB: frequencies.map { $0 < 1_000 ? db : 0 }, correctionPhaseRadians: zeros, coherence: zeros, seatContribution: [])
        let design = RoomCorrectionMultiLaneDesign(
            latencyMode: .video, laneCount: 2, lanes: (0..<2).map { RoomCorrectionLaneDesign(lane: $0, grid: grid) })
        return RoomCorrectionConfiguration(
            enabled: true, lanes: RoomCorrectionLaneInstall(name: "Seat", design: design, programLaneCount: 2, subwooferCount: 0))
    }

    /// The configuration of every routed session the engine builds from here on.
    private final class Built { var configurations: [UnifiedGraphConfiguration] = [] }

    private func recordSessions(_ app: App) throws -> Built {
        let built = Built()
        let make = try XCTUnwrap(app.engine.transport.routedSessionFactoryForTesting)
        app.engine.transport.routedSessionFactoryForTesting = { request in
            built.configurations.append(request.configuration)
            return try make(request)
        }
        return built
    }

    private func assertHolds(
        _ app: App, _ routing: SpeakerRoutingConfiguration, _ room: RoomCorrectionConfiguration, _ what: String, line: UInt = #line
    ) {
        XCTAssertNil(app.profiles.lastErrorDescription, what, line: line)
        XCTAssertEqual(app.engine.speakerRoutingConfiguration, routing, what, line: line)
        XCTAssertEqual(app.engine.roomCorrectionConfiguration, room, what, line: line)
        XCTAssertEqual(app.engine.activeOutputGroup?.deviceUIDs, ["dac", "other"], what, line: line)
        XCTAssertEqual(app.profiles.selectedSystemProfile?.state.speakerRouting, routing, what, line: line)
        XCTAssertEqual(app.profiles.selectedSystemProfile?.state.roomCorrection, room, what, line: line)
    }

    func testASystemSwitchOnARunningGroupStoresAndPlaysItsCalibration() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        for hasMute in [true, false] {
            try? FileManager.default.removeItem(at: store)
            let hardware = Volume()
            hardware.hasMute = hasMute
            hardware.levels = [70: 0.4, 71: 0.6]
            let app = try launch(on: hardware, recordsMutes: true)
            let built = try recordSessions(app)
            try app.profiles.replaceSelectedSystemSpeakerRouting(Self.active)
            let plain = try XCTUnwrap(app.profiles.selectedSystemProfileID)
            let group = app.profiles.saveCurrentSystemProfile(named: "Group")
            try app.profiles.replaceSelectedSystemSpeakerRouting(Self.calibratedGroup(trimDB: 0, delayMilliseconds: 0))
            app.engine.setOutputGroup(Self.group(["dac", "other"]))
            try app.engine.start()
            XCTAssertEqual(built.configurations.count, 1)

            // The calibration is written while the group plays, as the measurement steps do.
            let routing = Self.calibratedGroup(trimDB: -3, delayMilliseconds: 0.8), room = try Self.room(-4)
            var calibrated = try XCTUnwrap(app.engine.speakerRoutingConfiguration)
            for w in calibrated.speakers[1].ways.indices {
                calibrated.speakers[1].ways[w].trimDB = routing.speakers[1].ways[w].trimDB
                calibrated.speakers[1].ways[w].delayMilliseconds = routing.speakers[1].ways[w].delayMilliseconds
            }
            try app.profiles.replaceSelectedSystemGroupCalibration(routing: calibrated, roomCorrection: room)
            assertHolds(app, calibrated, room, "written while playing")
            app.engine.stop()
            try app.engine.start()
            let playing = try XCTUnwrap(built.configurations.last)
            XCTAssertNotEqual(playing, built.configurations.first, "the calibration is in the graph")

            // To the one-device system: every device the group's crossovers feed is muted until it plays.
            app.engine.transport.setupChangeRestart = {}
            XCTAssertEqual(app.profiles.selectSystemProfile(plain), .applied)
            XCTAssertEqual(app.engine.lifecycleState, .idle)
            XCTAssertTrue(app.volume.isSilent(70) && app.volume.isSilent(71), "both members, mute control: \(hasMute)")
            XCTAssertEqual(Set(SetupMuteRecordStore(url: muteRecords).entries.keys), ["dac", "other"])
            XCTAssertNil(app.engine.activeOutputGroup)
            XCTAssertNotEqual(app.engine.roomCorrectionConfiguration, room, "the group's lanes do not play on the other system")
            try app.engine.start()
            assertSettled(app, "to the one-device system")
            XCTAssertEqual([app.volume.levels[70], app.volume.levels[71]], [0.4, 0.6])
            XCTAssertTrue(app.volume.muted.isEmpty)
            XCTAssertEqual(app.profiles.systemProfiles.first { $0.id == group }?.state.speakerRouting, calibrated)
            XCTAssertEqual(app.profiles.systemProfiles.first { $0.id == group }?.state.roomCorrection, room)

            // And back: the same graph as before the switch.
            XCTAssertEqual(app.profiles.selectSystemProfile(group), .applied)
            XCTAssertTrue(app.volume.isSilent(70))
            try app.engine.start()
            assertSettled(app, "back to the group")
            assertHolds(app, calibrated, room, "back to the group")
            XCTAssertEqual(built.configurations.last, playing)
            XCTAssertEqual([app.volume.levels[70], app.volume.levels[71]], [0.4, 0.6])

            app.engine.transport.setupChangeRestart = nil
            app.engine.stop()
            assertHolds(try launch(on: hardware), calibrated, room, "after a relaunch")
        }
    }

    /// Two systems on the same group and crossovers differ only in their calibration.
    func testASwitchBetweenTwoCalibrationsOfARunningGroupKeepsEachOne() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        try? FileManager.default.removeItem(at: store)
        let app = try launch(recordsMutes: true)
        let built = try recordSessions(app)
        let first = Self.calibratedGroup(trimDB: -3, delayMilliseconds: 0.8), firstRoom = try Self.room(-4)
        app.engine.setOutputGroup(first.outputGroup)
        try app.profiles.replaceSelectedSystemSpeakerRouting(first)
        try app.profiles.replaceSelectedSystemGroupCalibration(routing: first, roomCorrection: firstRoom)
        let one = try XCTUnwrap(app.profiles.selectedSystemProfileID)
        let two = app.profiles.saveCurrentSystemProfile(named: "Second seat")
        var second = first
        for w in second.speakers[1].ways.indices {
            second.speakers[1].ways[w].trimDB = -6
            second.speakers[1].ways[w].delayMilliseconds = 1.5
        }
        let secondRoom = try Self.room(-2)
        try app.profiles.replaceSelectedSystemGroupCalibration(routing: second, roomCorrection: secondRoom)
        try app.engine.start()
        app.engine.transport.setupChangeRestart = {}
        defer { app.engine.transport.setupChangeRestart = nil }
        for (id, routing, room) in [(one, first, firstRoom), (two, second, secondRoom), (one, first, firstRoom)] {
            XCTAssertEqual(app.profiles.selectSystemProfile(id), .applied)
            if app.engine.lifecycleState == .idle {
                XCTAssertTrue(app.volume.isSilent(70) && app.volume.isSilent(71))
                try app.engine.start()
            }
            XCTAssertEqual(app.engine.lifecycleState, .running)
            assertHolds(app, routing, room, "switched")
            assertSettled(app, "switched")
        }
        // What the running session holds is what a new one would be built with.
        app.engine.stop()
        try app.engine.start()
        let firstGraph = try XCTUnwrap(built.configurations.last)
        XCTAssertEqual(app.profiles.selectSystemProfile(two), .applied)
        app.engine.stop()
        try app.engine.start()
        XCTAssertNotEqual(built.configurations.last, firstGraph)
    }

    /// A calibration is refused while a setup change on the running group starts playback again; a crash in that gap leaves
    /// a record of both members, and the next launch puts both back.
    func testACalibrationIsRefusedAndACrashIsRepairedWhileARunningGroupChanges() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        try? FileManager.default.removeItem(at: store)
        let hardware = Volume()
        hardware.levels = [70: 0.4, 71: 0.6]
        let app = try launch(on: hardware, recordsMutes: true)
        let routing = Self.calibratedGroup(trimDB: -3, delayMilliseconds: 0.8), room = try Self.room(-4)
        app.engine.setOutputGroup(routing.outputGroup)
        try app.profiles.replaceSelectedSystemSpeakerRouting(routing)
        try app.profiles.replaceSelectedSystemGroupCalibration(routing: routing, roomCorrection: room)
        try app.engine.start()
        var left: Volume?, file: Data?
        installStart(app) {
            XCTAssertTrue(app.volume.isSilent(70) && app.volume.isSilent(71))
            left = app.volume.afterTheApp()
            file = try? Data(contentsOf: self.muteRecords)
            do {
                try app.profiles.replaceSelectedSystemGroupCalibration(routing: routing, roomCorrection: RoomCorrectionConfiguration())
                XCTFail("a calibration was stored during the change")
            } catch { XCTAssertEqual(error as? SpeakerSetupRefusal, .changeRunning) }
        }
        let fewer = Self.group(["dac", "other"], channelsInUse: 6)
        let result = await app.profiles.commit(Self.change { $0.group = .captured(fewer) })
        var changed = routing
        changed.outputGroup = fewer
        XCTAssertEqual(result.outcome, .committed)
        assertHolds(app, changed, room, "the change keeps the calibration")
        assertSettled(app, "after the change")
        XCTAssertEqual([app.volume.levels[70], app.volume.levels[71]], [0.4, 0.6])
        app.engine.stop()

        let after = try XCTUnwrap(left)
        try XCTUnwrap(file).write(to: muteRecords)
        let next = try launch(on: after, recordsMutes: true)
        XCTAssertTrue(after.isSilent(70) && after.isSilent(71))
        await finishLaunch(next, start: true)
        XCTAssertEqual(next.engine.lifecycleState, .running)
        assertHolds(next, changed, room, "after the crash")
        assertSettled(next, "after the crash")
        XCTAssertEqual([after.levels[70], after.levels[71]], [0.4, 0.6])
        XCTAssertTrue(after.muted.isEmpty)
    }

    // MARK: A sample rate chosen on the Dashboard (E30 S6) on a crossover output

    /// Writes the rate into the device list and reports it, as a DAC does.
    private final class DashboardRates: OutputSampleRateControlling, @unchecked Sendable {
        let app: App
        var atWrite: (() -> Void)?
        init(_ app: App) { self.app = app }
        func availableRates(deviceID: AudioDeviceID) throws -> [Double] { [] }
        func nominalRate(deviceID: AudioDeviceID) throws -> Double {
            app.catalog.devices.first { $0.deviceID == deviceID }?.nominalSampleRate ?? 0
        }
        func setNominalRate(_ rate: Double, deviceID: AudioDeviceID) throws {
            let write = { [app] in
                self.atWrite?()
                app.catalog.devices = app.catalog.devices.map { device in
                    guard device.deviceID == deviceID else { return device }
                    return AudioOutputDevice(
                        deviceID: device.deviceID, uid: device.uid, name: device.name, nominalSampleRate: rate,
                        availableSampleRateRanges: device.availableSampleRateRanges, outputChannelCount: device.outputChannelCount)
                }
                if deviceID == 70 { app.monitor.onSelectedOutputSampleRateChanged?() }
            }
            if Thread.isMainThread { write() } else { DispatchQueue.main.sync(execute: write) }
        }
        func observeNominalRate(deviceID: AudioDeviceID, handler: @escaping @Sendable () -> Void) -> OutputSampleRateObservation? { nil }
    }

    func testADashboardRateChangeMutesTheCrossoverOutputUntilTheNewRatePlaysAtEveryRate() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let hardware = Volume()
        hardware.levels[70] = 0.4
        let app = try playingActive(on: hardware, recordsMutes: true)
        let rates = DashboardRates(app)
        for rate in [44_100, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000, 48_000] as [Double] {
            var silences: [Bool] = []
            rates.atWrite = { XCTAssertFalse(hardware.isSilent(70), "faded, not muted, before the rate is written") }
            hardware.willWrite = { [muteRecords] in
                silences.append(hardware.isSilent(70))
                XCTAssertNotNil(SetupMuteRecordStore(url: muteRecords).entries["dac"], "\(rate)")
            }
            try await app.engine.changeOutputDeviceRate(rate, deviceID: 70, controller: rates)
            for _ in 0..<200 where app.engine.lifecycleState != .running || hardware.isSilent(70) {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(app.engine.lifecycleState, .running, "\(rate)")
            XCTAssertEqual(app.engine.selectedOutputDevice?.nominalSampleRate, rate)
            XCTAssertEqual(silences, [false, true], "muted once and put back once at \(rate)")
            XCTAssertEqual(hardware.levels[70], 0.4)
            XCTAssertEqual(app.engine.speakerRoutingConfiguration, Self.active)
            assertSettled(app, "\(rate)")
        }
    }

    /// E30 G35: the setup change has playback stopped and planned for the old rate, so it goes on as if nothing was chosen.
    func testADashboardRateChosenDuringASetupChangeIsRefusedAndTheChangeGoesOn() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let hardware = Volume()
        hardware.levels[70] = 0.4
        let app = try playingActive(on: hardware, recordsMutes: true)
        let rates = DashboardRates(app)
        app.engine.recovery.groupRateController = rates  // the second device follows the first one's rate
        var ran = false
        app.engine.transport.setupChangeStart = { [weak engine = app.engine] stops in
            guard let engine else { return }
            XCTAssertTrue(hardware.isSilent(70))
            do {
                try await engine.changeOutputDeviceRate(96_000, deviceID: 70, controller: rates)
                XCTFail("expected a refusal")
            } catch { XCTAssertEqual(error as? OutputSampleRateError, .setupChanging) }
            ran = true
            XCTAssertTrue(hardware.isSilent(70), "the refusal does not end the change's mute")
            guard engine.transport.userStops == stops else { return XCTFail("counted as a Stop") }
            try engine.start()
        }
        let result = await app.profiles.commit(Self.toGroup)
        XCTAssertEqual(result.outcome, .committed)
        XCTAssertTrue(ran)
        XCTAssertEqual(app.engine.lifecycleState, .running)
        XCTAssertEqual(app.engine.selectedOutputDevice?.nominalSampleRate, 48_000)
        XCTAssertEqual(hardware.levels[70], 0.4)
        assertSettled(app, "rate chosen in the gap")
        try await app.engine.changeOutputDeviceRate(96_000, deviceID: 70, controller: rates)
        for _ in 0..<200 where app.engine.lifecycleState != .running || hardware.isSilent(70) {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(app.engine.selectedOutputDevice?.nominalSampleRate, 96_000, "and works again afterwards")
        XCTAssertEqual(hardware.levels[70], 0.4)
    }

    // MARK: S6i, G112: one device of a group is lost

    /// Woofers on "dac", tweeters on "other"; "third" is in the group without a crossover.
    private static let split: SpeakerRoutingConfiguration = {
        var routing = active
        for s in routing.speakers.indices {
            for w in routing.speakers[s].ways.indices where routing.speakers[s].ways[w].highPass != nil {
                routing.speakers[s].ways[w].endpoint.deviceUID = "other"
            }
        }
        return routing
    }()

    private func playingGroup(on hardware: Volume? = nil, recordsMutes: Bool = false) async throws -> App {
        try? FileManager.default.removeItem(at: store)
        let app = try launch(on: hardware, recordsMutes: recordsMutes)
        let made = await app.profiles.commit(Self.change {
            $0.group = .captured(Self.group(["dac", "other", "third"]))
            $0.routing = .captured(Self.split)
        })
        XCTAssertEqual(made.outcome, .committed)
        try app.engine.start()
        XCTAssertEqual(app.engine.lifecycleState, .running)
        XCTAssertTrue(app.volume.muted.isEmpty)
        return app
    }

    @discardableResult private func lose(_ uid: String, _ app: App) -> AudioOutputDevice {
        let device = app.catalog.devices.first { $0.uid == uid }!
        app.catalog.devices.removeAll { $0.uid == uid }
        app.monitor.onDeviceListChanged?()
        return device
    }

    private func giveBack(_ device: AudioOutputDevice, _ app: App) {
        app.catalog.devices.append(device)
        app.monitor.onDeviceListChanged?()
        app.engine.performRecoveryAttempt(generation: app.engine.recoveryGeneration)
    }

    func testLosingADeviceOfAGroupMutesTheOthersThatNeedTheirCrossoverUntilItIsBack() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        for hasMute in [true, false] {
            let hardware = Volume()
            hardware.hasMute = hasMute
            hardware.levels = [70: 0.4, 71: 0.6, 72: 0.5]
            let app = try await playingGroup(on: hardware)
            let gone = lose("other", app)
            XCTAssertEqual(app.engine.lifecycleState, .recoveringOutput)
            XCTAssertTrue(hardware.isSilent(70), "mute control \(hasMute)")
            XCTAssertFalse(hardware.isSilent(72), "no crossover, no mute")
            app.engine.performRecoveryAttempt(generation: app.engine.recoveryGeneration)
            let text = app.engine.lastErrorDescription ?? ""
            XCTAssertTrue(text.contains("dac is muted until then") && text.contains("Stop ends the mute"), text)
            XCTAssertFalse(text.contains("third"), text)
            XCTAssertTrue(text.hasPrefix("Waiting for \(gone.name) to return."), "G117: \(text)")
            // Also while the group is whole again and only its program source is missing.
            XCTAssertTrue(app.engine.withGroupMuteText("Waiting.").hasPrefix("Waiting. dac is muted"))
            // The limit of a forgotten gap does not end a wait that can last for hours.
            app.engine.crossoverGapLimitReached(app.engine.recovery.crossoverGap.generation)
            XCTAssertTrue(hardware.isSilent(70))

            giveBack(gone, app)
            XCTAssertEqual(app.engine.lifecycleState, .running, app.engine.lastErrorDescription ?? "")
            XCTAssertFalse(hardware.isSilent(70), "mute control \(hasMute)")
            XCTAssertEqual(hardware.levels, [70: 0.4, 71: 0.6, 72: 0.5])
            XCTAssertNil(app.engine.lastErrorDescription)
            assertSettled(app, "mute control \(hasMute)")
        }
    }

    /// Every other way out of the wait gives the device its sound back.
    func testAGroupsMuteEndsWithStopQuitAFailureAndAnotherSetup() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        for way in ["Stop", "Quit", "failure", "another setup"] {
            let app = try await playingGroup(recordsMutes: true)
            let gone = lose("other", app)
            XCTAssertTrue(app.volume.isSilent(70), way)
            switch way {
            case "Stop": app.engine.stop()
            case "Quit": app.engine.shutdownForTermination()
            case "failure":
                app.monitor.refusesListener = true
                app.catalog.devices.append(gone)
                for _ in 0..<40 where app.engine.lifecycleState == .recoveringOutput {
                    XCTAssertTrue(app.volume.isSilent(70), "still being built")
                    app.engine.performRecoveryAttempt(generation: app.engine.recoveryGeneration)
                }
                XCTAssertEqual(app.engine.lifecycleState, .failed)
            default:
                installStart(app) { XCTAssertTrue(app.volume.isSilent(70), "the change keeps the mute through its own gap") }
                let result = await app.profiles.commit(Self.change {
                    $0.group = .captured(nil)
                    $0.selectedOutputUID = .captured("dac")
                    $0.routing = .captured(Self.active)
                })
                XCTAssertEqual(result.outcome, .committed, way)
                XCTAssertEqual(app.engine.lifecycleState, .running, way)
            }
            XCTAssertFalse(app.volume.isSilent(70), way)
            XCTAssertFalse(app.engine.lastErrorDescription?.contains("muted until then") == true, app.engine.lastErrorDescription ?? "")
            XCTAssertNil(app.engine.recovery.groupWait, way)
            assertSettled(app, way)
        }
    }

    func testTheNextLaunchPutsBackADeviceMutedForALostGroupMember() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let hardware = Volume()
        hardware.levels[70] = 0.4
        let crashed = try await playingGroup(on: hardware, recordsMutes: true)
        lose("other", crashed)
        XCTAssertTrue(hardware.isSilent(70))
        XCTAssertEqual(Set(SetupMuteRecordStore(url: muteRecords).entries.keys), ["dac"])
        let left = hardware.afterTheApp()
        crashed.engine.recovery.muteRecords = nil  // the process is gone
        let app = try launch(devices: ["dac", "third"], on: left, recordsMutes: true)
        await finishLaunch(app)
        XCTAssertFalse(left.isSilent(70))
        XCTAssertEqual(left.levels[70], 0.4)
        assertSettled(app, "relaunch")
    }

    /// Two devices go; the one that comes back first waits muted, and a second loss of a device does the same.
    func testADeviceThatReturnsWhileAnotherIsAwayIsMutedToo() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let app = try await playingGroup()
        let tweeters = lose("other", app), idle = lose("third", app)
        XCTAssertTrue(app.volume.isSilent(70))
        giveBack(tweeters, app)
        XCTAssertEqual(app.engine.lifecycleState, .recoveringOutput)
        XCTAssertTrue(app.volume.isSilent(71), "full range from other apps would reach its tweeters")
        giveBack(idle, app)
        XCTAssertEqual(app.engine.lifecycleState, .running, app.engine.lastErrorDescription ?? "")
        XCTAssertTrue(app.volume.muted.isEmpty)
        assertSettled(app, "both back")
        // The wait can begin again.
        lose("third", app)
        XCTAssertEqual(app.volume.muted, [70, 71])
        app.engine.stop()
        XCTAssertTrue(app.volume.muted.isEmpty)
    }

    /// The user's own unmute stays, and a device that cannot be muted is named: both with the warning.
    func testADeviceThatPlaysDuringTheWaitIsNamed() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let app = try await playingGroup()
        lose("third", app)
        XCTAssertEqual(app.volume.muted, [70, 71])
        app.volume.muted = [71]
        app.engine.performRecoveryAttempt(generation: app.engine.recoveryGeneration)
        XCTAssertEqual(app.volume.muted, [71], "the user unmuted it")
        let text = app.engine.lastErrorDescription ?? ""
        XCTAssertTrue(text.contains("other is muted until then"), text)
        XCTAssertTrue(text.contains("Other apps can play to dac without the crossover"), text)
        app.engine.stop()

        let bare = try await playingGroup()
        bare.volume.hasMute = false
        bare.volume.levels[70] = 0.4
        bare.volume.loudest[70] = 0.8
        lose("other", bare)
        bare.engine.performRecoveryAttempt(generation: bare.engine.recoveryGeneration)
        XCTAssertFalse(bare.volume.isSilent(70))
        XCTAssertTrue(bare.engine.lastErrorDescription?.contains("Other apps can play to dac") == true, bare.engine.lastErrorDescription ?? "")
        XCTAssertEqual(bare.volume.levels[70], 0.4)
    }

    /// A device lost during sleep, and one whose crossover is edited away while the group waits.
    func testADeviceLostDuringSleepMutesTheOthersAfterTheWake() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let app = try await playingGroup()
        app.monitor.onWillSleep?()
        app.catalog.devices.removeAll { $0.uid == "other" }
        app.monitor.onDidWake?()
        app.engine.performRecoveryAttempt(generation: app.engine.recoveryGeneration)
        XCTAssertEqual(app.engine.lifecycleState, .recoveringOutput)
        XCTAssertTrue(app.volume.isSilent(70))
        app.engine.stop()
        XCTAssertFalse(app.volume.isSilent(70))
        assertSettled(app, "sleep")
    }

    /// One device without a group: its loss mutes nothing, as before.
    func testLosingTheOnlyDeviceMutesNothing() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let app = try playingActive()
        lose("dac", app)
        XCTAssertEqual(app.engine.lifecycleState, .recoveringOutput)
        XCTAssertTrue(app.volume.muted.isEmpty)
        XCTAssertNil(app.engine.recovery.groupWait)
    }

    // MARK: S6i, G106: the reference of small high-pass steps over a relaunch

    func testSmallHighPassStepsCannotPassAnOctaveOverARelaunch() throws {
        for multiDAC in [false, true] {
            flags.setEnabled(multiDAC, for: .multiDAC)
            try? FileManager.default.removeItem(at: store)
            var app = try launch()
            try app.profiles.replaceSelectedSystemSpeakerRouting(Self.corners(4_000))
            try app.profiles.replaceSelectedSystemSpeakerRouting(Self.corners(2_500))
            app = try launch()
            XCTAssertThrowsError(try app.profiles.replaceSelectedSystemSpeakerRouting(Self.corners(1_900))) {
                assertAsks($0, "4000 Hz", "1900 Hz")
            }
            XCTAssertThrowsError(try app.profiles.replaceSelectedSystemSpeakerRouting(nil)) { assertAsks($0, "4000 Hz", nil) }
            // A copy of the system has the same tweeters, so the same reference.
            _ = app.profiles.saveCurrentSystemProfile(named: "Copy")
            XCTAssertThrowsError(try app.profiles.replaceSelectedSystemSpeakerRouting(Self.corners(1_900))) {
                assertAsks($0, "4000 Hz", "1900 Hz")
            }
            // The confirmed corner is the reference from then on, over a relaunch as well.
            try app.profiles.replaceSelectedSystemSpeakerRouting(Self.corners(1_900), lowerHighPass: .confirmed)
            app = try launch()
            try app.profiles.replaceSelectedSystemSpeakerRouting(Self.corners(1_000))
        }
    }

    /// The file holds a reference only when the routing in it does not say the same: a system whose corners are as safe as
    /// they ever were is written as before S6i.
    func testTheFileHoldsAReferenceOnlyWhenThereIsSomethingToRemember() throws {
        let app = try launch()
        func stored() throws -> [StoredHighPassReference]? {
            let file = String(decoding: try Data(contentsOf: store), as: UTF8.self)
            let value = app.profiles.selectedSystemProfile?.highPassReferences
            XCTAssertEqual(file.contains("highPassReferences"), value != nil)
            return value
        }
        try app.profiles.replaceSelectedSystemSpeakerRouting(Self.corners(2_000))
        XCTAssertNil(try stored())
        // Up is safer for the tweeter, but not for the woofer: only its low-pass is remembered.
        try app.profiles.replaceSelectedSystemSpeakerRouting(Self.corners(3_000))
        let up = try XCTUnwrap(try stored())
        XCTAssertEqual(Set(up.map(\.lowPassHz)), [2_000])
        XCTAssertEqual(Set(up.map(\.peakHz)), [nil])
        // Back down: the woofer is as safe as ever, and the tweeter's 3 kHz is remembered.
        try app.profiles.replaceSelectedSystemSpeakerRouting(Self.corners(2_000))
        let down = try XCTUnwrap(try stored())
        XCTAssertEqual(Set(down.map(\.lowPassHz)), [nil])
        XCTAssertEqual(Set(down.map(\.peakHz)), [3_000])
    }

    /// A change that is undone leaves the reference of before, in the file as well.
    func testAChangeThatIsUndoneLeavesTheStoredReference() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        for failing in ["the start", "the file"] {
            let app = try playingActive(Self.corners(4_000))
            try app.profiles.replaceSelectedSystemSpeakerRouting(Self.corners(2_500))
            let before = try XCTUnwrap(app.profiles.selectedSystemProfile?.highPassReferences)
            XCTAssertEqual(Set(before.flatMap { [$0.peakHz, $0.lowPassHz].compactMap { $0 } }), [4_000])
            installStart(app, failing: failing == "the start" ? 1 : 0)
            if failing == "the file" {
                app.engine.transport.setupWriteObserverForTesting = { if $0 == "profile file" { throw Injected() } }
            }
            let result = await app.profiles.commit(
                Self.change {
                    $0.group = .captured(Self.group(["dac", "third"]))
                    $0.routing = .captured(Self.corners(1_500))
                }, lowersHighPass: true)
            app.engine.transport.setupWriteObserverForTesting = nil
            XCTAssertNotEqual(result.outcome, .committed, failing)
            XCTAssertEqual(app.engine.speakerRoutingConfiguration, Self.corners(2_500), failing)
            XCTAssertEqual(app.profiles.selectedSystemProfile?.highPassReferences, before, failing)
            app.engine.stop()
            let next = try launch()
            XCTAssertEqual(next.profiles.selectedSystemProfile?.highPassReferences, before, failing)
        }
    }

    /// A file from before S6i has no references, and a damaged one may hold values that are none: then the corners of the
    /// routing itself count.
    func testAFileWithoutReferencesOrWithBadOnesLoads() throws {
        func apart(_ high: Double, _ low: Double) -> SpeakerRoutingConfiguration {
            var routing = Self.corners(high)
            for s in routing.speakers.indices {
                for w in routing.speakers[s].ways.indices { routing.speakers[s].ways[w].lowPass?.cornerHz = low }
            }
            return routing
        }
        for bad in [nil, -5, 0, 1e300] as [Double?] {
            try? FileManager.default.removeItem(at: store)
            var app = try launch()
            for routing in [Self.corners(4_000), Self.corners(2_500), apart(2_500, 4_000)] {
                try app.profiles.replaceSelectedSystemSpeakerRouting(routing)
            }
            var damaged = 0
            try editArchive { archive in
                var systems = archive["systemProfiles"] as! [[String: Any]]
                for i in systems.indices where systems[i]["highPassReferences"] != nil {
                    var stored = systems[i]["highPassReferences"] as! [[String: Any]]
                    for j in stored.indices {
                        for key in ["peakHz", "lastHz", "lowPassHz", "lastLowPassHz"] where stored[j][key] != nil {
                            stored[j][key] = key.hasPrefix("last") ? stored[j][key] : bad
                            damaged += 1
                        }
                    }
                    systems[i]["highPassReferences"] = bad == nil ? nil : stored
                }
                archive["systemProfiles"] = systems
            }
            XCTAssertGreaterThanOrEqual(damaged, 8, "two tweeters and two woofers had a reference")
            app = try launch()
            XCTAssertEqual(app.engine.speakerRoutingConfiguration, apart(2_500, 4_000))
            XCTAssertThrowsError(try app.profiles.replaceSelectedSystemSpeakerRouting(apart(1_200, 4_000))) {
                assertAsks($0, "2500 Hz", "1200 Hz")
            }
            XCTAssertThrowsError(try app.profiles.replaceSelectedSystemSpeakerRouting(apart(2_500, 8_001))) {
                assertRaise($0, "4000 Hz", "8001 Hz")
            }
        }
    }

    // MARK: S6i, G113: a woofer's or midrange's low-pass

    func testRemovingALowPassIsRefusedUntilConfirmed() throws {
        for multiDAC in [false, true] {
            flags.setEnabled(multiDAC, for: .multiDAC)
            try? FileManager.default.removeItem(at: store)
            let app = try launch()
            try app.profiles.replaceSelectedSystemSpeakerRouting(Self.active)
            let stored = app.profiles.selectedSystemProfile?.state
            var open = Self.active
            for w in open.speakers[0].ways.indices { open.speakers[0].ways[w].lowPass = nil }
            XCTAssertThrowsError(try app.profiles.replaceSelectedSystemSpeakerRouting(open)) {
                guard case SpeakerSetupRefusal.highPassLowered(let asked) = $0 else { return XCTFail("\($0)") }
                XCTAssertEqual(asked.kind, .lowPass)
                XCTAssertTrue(asked.removesFilter)
                XCTAssertEqual(asked.title, "Remove the low-pass?")
                XCTAssertTrue(asked.message.contains("Left Low has a low-pass at 2000 Hz"), asked.message)
                XCTAssertTrue(asked.others.isEmpty)
            }
            XCTAssertEqual(app.engine.speakerRoutingConfiguration, Self.active)
            XCTAssertEqual(app.profiles.selectedSystemProfile?.state, stored, "nothing was written")
            // The whole matrix off: one question names every driver.
            XCTAssertThrowsError(try app.profiles.replaceSelectedSystemSpeakerRouting(nil)) {
                guard case SpeakerSetupRefusal.highPassLowered(let asked) = $0 else { return XCTFail("\($0)") }
                XCTAssertEqual(asked.kind, .highPass)
                XCTAssertEqual(asked.others.filter { $0.kind == .lowPass }.map(\.driver), ["Left Low", "Right Low"])
                XCTAssertTrue(asked.message.contains("Also without a low-pass: Left Low"), asked.message)
            }
            // A corner within an octave is no question.
            var moved = Self.active
            for w in moved.speakers[0].ways.indices { moved.speakers[0].ways[w].lowPass?.cornerHz = 4_000 }
            try app.profiles.replaceSelectedSystemSpeakerRouting(moved)
            try app.profiles.replaceSelectedSystemSpeakerRouting(open, lowerHighPass: .confirmed)
            XCTAssertEqual(app.engine.speakerRoutingConfiguration, open)
            XCTAssertEqual(app.profiles.selectedSystemProfile?.state.speakerRouting, open)
        }
    }

    /// The editor of a group makes one checked change; its confirmation covers the low-pass there too.
    func testRemovingALowPassInAGroupAsksAndTheAnswerIsOneChange() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let app = try await playingGroup()
        installStart(app)
        var open = try XCTUnwrap(app.engine.speakerRoutingConfiguration)
        let low = try XCTUnwrap(open.speakers[0].ways.firstIndex { $0.lowPass != nil })
        open.speakers[0].ways[low].lowPass = nil
        open.speakers[0].ways[low].endpoint = Self.ep("third", 0)
        let before = app.engine.speakerRoutingConfiguration
        XCTAssertThrowsError(try app.profiles.changeGroupWiring(open, lowersHighPass: false)) {
            guard case SpeakerSetupRefusal.highPassLowered(let asked) = $0 else { return XCTFail("\($0)") }
            XCTAssertEqual(asked.kind, .lowPass)
        }
        XCTAssertEqual(app.engine.speakerRoutingConfiguration, before)
        XCTAssertEqual(app.engine.lifecycleState, .running)
        XCTAssertTrue(try app.profiles.changeGroupWiring(open, lowersHighPass: true))
        for _ in 0..<200 where app.engine.lifecycleState != .running || app.engine.speakerRoutingConfiguration == before {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(app.engine.speakerRoutingConfiguration?.speakers[0].ways[low].lowPass)
        XCTAssertEqual(app.engine.lifecycleState, .running)
    }

    /// E39 S8 (G118): with every output here and only the programme source gone, the crossover outputs are muted too.
    func testAGroupWaitingOnlyForItsProgramSourceMutesTheOutputsThatNeedTheirCrossover() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let hardware = Volume()
        hardware.levels = [70: 0.4, 71: 0.6, 72: 0.5]
        let app = try await playingGroup(on: hardware)
        var fold = ProgramFoldDown()
        fold.programSourceDeviceUID = "elsewhere"
        try app.engine.applyProgramFoldDown(try XCTUnwrap(ProgramFoldDownPlan(layout: .fiveOne, foldDown: fold)))
        app.engine.beginOutputRecovery()
        XCTAssertEqual(app.engine.lifecycleState, .recoveringOutput)
        XCTAssertTrue(hardware.isSilent(70))
        XCTAssertFalse(hardware.isSilent(72), "no crossover, no mute")
        app.engine.performRecoveryAttempt(generation: app.engine.recoveryGeneration)
        let text = app.engine.lastErrorDescription ?? ""
        XCTAssertTrue(text.contains("dac and other are muted until then"), text)
        XCTAssertTrue(hardware.isSilent(71))
        app.engine.stop()
        XCTAssertFalse(hardware.isSilent(70))
        XCTAssertEqual(hardware.levels, [70: 0.4, 71: 0.6, 72: 0.5])
    }

    /// E39 S8 (G142): a woofer's output taken by a way that only has a subsonic high-pass is asked like the woofer.
    func testASubsonicOnlyWayOnAWoofersOutputIsAskedAboutTheLowPass() throws {
        let old = Self.active
        let woofer = old.speakers[0].ways[0]
        let corner = try XCTUnwrap(woofer.lowPass?.cornerHz)
        func replaced(highPassHz: Double) throws -> SpeakerRoutingConfiguration {
            var new = old
            new.speakers[0].ways[0].id = UUID()
            new.speakers[0].ways[0].role = .woofer
            new.speakers[0].ways[0].lowPass = nil
            var highPass = try XCTUnwrap(old.speakers[0].ways[1].highPass)
            highPass.cornerHz = highPassHz
            new.speakers[0].ways[0].highPass = highPass
            return new
        }
        let asked = HighPassLoweringCheck.lowered(from: old, to: try replaced(highPassHz: 20), references: [:])
        XCTAssertEqual(asked?.kind, .lowPass)
        XCTAssertEqual(asked?.fromHz, corner)
        XCTAssertNil(HighPassLoweringCheck.lowered(from: old, to: try replaced(highPassHz: corner), references: [:]))
    }

    /// A midrange counts; a tweeter's and a subwoofer's low-pass do not.
    func testOnlyAWooferOrMidrangeIsAskedAboutItsLowPass() throws {
        let three = SpeakerRoutingTemplate.threeWay.build(
            mains: [.init(lane: 0, name: "Left", endpoints: [Self.ep("dac", 0), Self.ep("dac", 1), Self.ep("dac", 2)])],
            crossoverHz: [400, 3_000])!
        for w in three.speakers[0].ways.indices where three.speakers[0].ways[w].lowPass != nil {
            var open = three
            open.speakers[0].ways[w].lowPass = nil
            let asked = HighPassLoweringCheck.lowered(from: three, to: open, references: [:])
            XCTAssertEqual(asked?.kind, .lowPass, "way \(w)")
            XCTAssertEqual(asked?.fromHz, three.speakers[0].ways[w].lowPass?.cornerHz)
        }
        var sub = Self.active
        sub.speakers[0].source = RoutingSource(kind: .sub, index: 0)
        var open = sub
        open.speakers[0].ways[0].lowPass = nil
        XCTAssertNil(HighPassLoweringCheck.lowered(from: sub, to: open, references: [:]))
    }

    // MARK: S6i, G116: a low-pass that goes up by more than an octave

    private func assertRaise(
        _ error: Error, _ from: String, _ to: String, _ driver: String = "Left Low", file: StaticString = #filePath, line: UInt = #line
    ) {
        guard case SpeakerSetupRefusal.highPassLowered(let asked) = error else { return XCTFail("\(error)", file: file, line: line) }
        XCTAssertEqual(asked.kind, .lowPass, file: file, line: line)
        XCTAssertFalse(asked.removesFilter, file: file, line: line)
        XCTAssertEqual(asked.title, "Raise the low-pass?", file: file, line: line)
        XCTAssertEqual(asked.confirmTitle, "Raise it", file: file, line: line)
        XCTAssertTrue(asked.message.contains("The low-pass of \(driver) would go from \(from) to \(to)"), asked.message, file: file, line: line)
    }

    /// `active` with only the low-passes moved.
    private static func lowPasses(_ hz: Double) -> SpeakerRoutingConfiguration {
        var routing = active
        for s in routing.speakers.indices {
            for w in routing.speakers[s].ways.indices { routing.speakers[s].ways[w].lowPass?.cornerHz = hz }
        }
        return routing
    }

    func testRaisingALowPassByMoreThanAnOctaveIsRefusedUntilConfirmed() throws {
        for multiDAC in [false, true] {
            flags.setEnabled(multiDAC, for: .multiDAC)
            try? FileManager.default.removeItem(at: store)
            var app = try launch()
            try app.profiles.replaceSelectedSystemSpeakerRouting(Self.active)
            let stored = app.profiles.selectedSystemProfile?.state
            XCTAssertThrowsError(try app.profiles.replaceSelectedSystemSpeakerRouting(Self.lowPasses(4_001))) {
                assertRaise($0, "2000 Hz", "4001 Hz")
                XCTAssertTrue($0.localizedDescription.contains("Also with a higher low-pass: Right Low, from 2000 Hz to 4001 Hz"),
                              $0.localizedDescription)
            }
            XCTAssertEqual(app.engine.speakerRoutingConfiguration, Self.active)
            XCTAssertEqual(app.profiles.selectedSystemProfile?.state, stored, "nothing was written")
            // Two small steps are one large one, over a relaunch and in a copy of the system as well.
            try app.profiles.replaceSelectedSystemSpeakerRouting(Self.lowPasses(3_000))
            app = try launch()
            XCTAssertThrowsError(try app.profiles.replaceSelectedSystemSpeakerRouting(Self.lowPasses(5_000))) {
                assertRaise($0, "2000 Hz", "5000 Hz")
            }
            _ = app.profiles.saveCurrentSystemProfile(named: "Copy")
            XCTAssertThrowsError(try app.profiles.replaceSelectedSystemSpeakerRouting(Self.lowPasses(5_000))) {
                assertRaise($0, "2000 Hz", "5000 Hz")
            }
            // The confirmed corner is the reference from then on.
            try app.profiles.replaceSelectedSystemSpeakerRouting(Self.lowPasses(5_000), lowerHighPass: .confirmed)
            app = try launch()
            try app.profiles.replaceSelectedSystemSpeakerRouting(Self.lowPasses(9_000))
            XCTAssertThrowsError(try app.profiles.replaceSelectedSystemSpeakerRouting(Self.lowPasses(10_001))) {
                assertRaise($0, "5000 Hz", "10001 Hz")
            }
            try app.profiles.replaceSelectedSystemSpeakerRouting(Self.lowPasses(1_000))  // down is never asked
        }
    }

    /// Undo, redo, a snapshot, a switch and a setup restore are not asked, and none of them counts as the user's answer.
    func testGoingBackToAHigherLowPassIsNotAskedAndIsNoAnswer() async throws {
        let app = try launch()
        func set(_ hz: Double, _ consent: HighPassConsent = .ask) throws {
            try app.profiles.replaceSelectedSystemSpeakerRouting(Self.lowPasses(hz), lowerHighPass: consent)
        }
        try set(2_000)
        try set(3_800)
        try set(2_000, .goingBack)
        try set(3_800, .goingBack)
        XCTAssertThrowsError(try set(4_500)) { assertRaise($0, "2000 Hz", "4500 Hz") }
        // A lower corner that was undone is not held against the user.
        try set(500)
        try set(3_800, .goingBack)
        try set(3_900)

        try app.profiles.replaceSelectedSystemSpeakerRouting(Self.lowPasses(9_000), lowerHighPass: .confirmed)
        let snapshots = ConfigurationSnapshotService(
            engine: app.engine, profiles: app.profiles,
            store: ConfigurationSnapshotStore(url: root.appendingPathComponent("snapshots.json")))
        let saved = snapshots.save(named: "High")
        let high = SpeakersPageEditState.current(engine: app.engine, profiles: app.profiles)
        func isHigh(_ what: String) { XCTAssertEqual(app.engine.speakerRoutingConfiguration, Self.lowPasses(9_000), what) }
        try set(1_000)
        try SpeakersPageEditState.apply(high, engine: app.engine, profiles: app.profiles)
        isHigh("undo")
        try set(1_000)
        try snapshots.restore(saved.id)
        isHigh("snapshot")
        try set(1_000)
        let restored = await app.profiles.commit(Self.change { $0.routing = .captured(Self.lowPasses(9_000)) }, intent: .restore)
        XCTAssertEqual(restored.outcome, .committed)
        isHigh("undo of a setup change")
    }

    /// A setup change asks too, one answer covers it, and a change that fails leaves the reference of before.
    func testACommittedChangeAsksAboutARaisedLowPassAndAFailedOneKeepsTheReference() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let app = try playingActive(Self.active)
        let before = app.profiles.selectedSystemProfile?.highPassReferences
        let change = Self.change {
            $0.group = .captured(Self.group(["dac", "third"]))
            $0.routing = .captured(Self.lowPasses(6_000))
        }
        let asked = await app.profiles.commit(change)
        guard case .refused(let reason) = asked.outcome else { return XCTFail("\(asked.outcome)") }
        XCTAssertTrue(reason.contains("2000 Hz") && reason.contains("6000 Hz"), reason)
        installStart(app, failing: 1)
        let failed = await app.profiles.commit(change, lowersHighPass: true)
        XCTAssertNotEqual(failed.outcome, .committed)
        XCTAssertEqual(app.engine.speakerRoutingConfiguration, Self.active)
        XCTAssertEqual(app.profiles.selectedSystemProfile?.highPassReferences, before)
        installStart(app)
        let confirmed = await app.profiles.commit(change, lowersHighPass: true)
        XCTAssertEqual(confirmed.outcome, .committed)
        XCTAssertEqual(Set(app.profiles.selectedHighPassReferences.values.compactMap(\.lowPass.safestHz)), [6_000])
        XCTAssertNil(app.profiles.selectedSystemProfile?.highPassReferences, "the confirmed corner is the routing's own")
    }

    /// The reference follows a woofer to another output; another kind of driver starts afresh; a subwoofer is not asked.
    func testTheLowPassReferenceFollowsTheDriver() throws {
        func ask(_ old: SpeakerRoutingConfiguration, _ new: SpeakerRoutingConfiguration, _ references: HighPassReferences = [:]) -> HighPassLowering? {
            HighPassLoweringCheck.lowered(from: old, to: new, references: references)
        }
        func low(_ routing: SpeakerRoutingConfiguration) throws -> Int {
            try XCTUnwrap(routing.speakers[0].ways.firstIndex { $0.lowPass != nil })
        }
        var moved = Self.active
        let w = try low(moved)
        moved.speakers[0].ways[w].endpoint = Self.ep("dac", 6)
        moved.speakers[0].ways[w].lowPass?.cornerHz = 3_500
        var references = HighPassLoweringCheck.updated([:], from: nil, to: Self.active, consent: .ask)
        XCTAssertNil(ask(Self.active, moved, references))
        references = HighPassLoweringCheck.updated(references, from: Self.active, to: moved, consent: .ask)
        var higher = moved
        higher.speakers[0].ways[w].lowPass?.cornerHz = 5_000
        XCTAssertEqual(ask(moved, higher, references)?.fromHz, 2_000)
        references = HighPassLoweringCheck.updated(references, from: moved, to: higher, consent: .confirmed)
        var again = higher
        again.speakers[0].ways[w].lowPass?.cornerHz = 9_000
        XCTAssertNil(ask(higher, again, references))
        // A move and a raise in one change.
        var both = Self.active
        both.speakers[0].ways[w].endpoint = Self.ep("dac", 6)
        both.speakers[0].ways[w].lowPass?.cornerHz = 5_000
        XCTAssertEqual(ask(Self.active, both)?.toHz, 5_000)

        // Three-way to two-way: the woofer plays higher, the old midrange output gets a tweeter.
        let ends = [Self.ep("dac", 0), Self.ep("dac", 1), Self.ep("dac", 2)]
        let three = try XCTUnwrap(SpeakerRoutingTemplate.threeWay.build(mains: [.init(lane: 0, name: "Left", endpoints: ends)], crossoverHz: [400, 3_000]))
        let two = try XCTUnwrap(SpeakerRoutingTemplate.twoWay.build(mains: [.init(lane: 0, name: "Left", endpoints: Array(ends.prefix(2)))], crossoverHz: [2_000]))
        let asked = ask(three, two)
        XCTAssertEqual(asked?.kind, .lowPass)
        XCTAssertEqual(asked?.fromHz, 400)
        XCTAssertEqual(asked?.toHz, 2_000)
        // Back to three ways: the midrange's own corner is new, not a raised one.
        let back = ask(two, three)
        XCTAssertEqual(back?.kind, .highPass, "the old tweeter output plays from 400 Hz")
        XCTAssertEqual(back?.others, [])
        // A midrange counts, and a drop of its tweeter's corner in the same change is asked with it.
        var wide = three
        for i in wide.speakers[0].ways.indices {
            if wide.speakers[0].ways[i].highPass != nil, wide.speakers[0].ways[i].lowPass != nil { wide.speakers[0].ways[i].lowPass?.cornerHz = 7_000 }
            if wide.speakers[0].ways[i].highPass != nil, wide.speakers[0].ways[i].lowPass == nil { wide.speakers[0].ways[i].highPass?.cornerHz = 1_000 }
        }
        let mixed = ask(three, wide)
        XCTAssertEqual(mixed?.kind, .highPass)
        XCTAssertTrue(mixed?.message.contains("Also with a higher low-pass: ") == true, mixed?.message ?? "nil")
        XCTAssertEqual(mixed?.removesFilter, false)

        var sub = Self.active
        sub.speakers[0].source = RoutingSource(kind: .sub, index: 0)
        var subHigher = sub
        subHigher.speakers[0].ways[w].lowPass?.cornerHz = 9_000
        XCTAssertNil(ask(sub, subHigher))
    }

    /// Another role for a while, or a removal that was undone, does not reset the reference.
    func testARoleChangeOrAnUndoneRemovalKeepsTheLowPassReference() throws {
        func tweeter(_ hz: Double) -> SpeakerRoutingConfiguration {
            var routing = Self.lowPasses(hz)
            for s in routing.speakers.indices {
                for w in routing.speakers[s].ways.indices where routing.speakers[s].ways[w].lowPass != nil { routing.speakers[s].ways[w].role = .tweeter }
            }
            return routing
        }
        var references: HighPassReferences = [:]
        let steps = [Self.lowPasses(2_000), tweeter(2_000), tweeter(9_000)]
        references = HighPassLoweringCheck.updated(references, from: nil, to: steps[0], consent: .ask)
        for (old, new) in zip(steps, steps.dropFirst()) {
            references = HighPassLoweringCheck.updated(references, from: old, to: new, consent: .ask)
        }
        XCTAssertEqual(HighPassLoweringCheck.lowered(from: steps[2], to: Self.lowPasses(9_000), references: references)?.fromHz, 2_000)

        var open = Self.lowPasses(3_500)
        for s in open.speakers.indices { for w in open.speakers[s].ways.indices { open.speakers[s].ways[w].lowPass = nil } }
        references = HighPassLoweringCheck.updated([:], from: nil, to: Self.lowPasses(2_000), consent: .ask)
        references = HighPassLoweringCheck.updated(references, from: Self.lowPasses(2_000), to: Self.lowPasses(3_500), consent: .ask)
        references = HighPassLoweringCheck.updated(references, from: Self.lowPasses(3_500), to: open, consent: .confirmed)
        XCTAssertNil(HighPassLoweringCheck.lowered(from: open, to: Self.lowPasses(9_000), references: references), "a new filter is no raise")
        references = HighPassLoweringCheck.updated(references, from: open, to: Self.lowPasses(3_500), consent: .goingBack)
        XCTAssertEqual(HighPassLoweringCheck.lowered(from: Self.lowPasses(3_500), to: Self.lowPasses(5_000), references: references)?.fromHz, 2_000)
    }

    /// The high-pass reference goes with a tweeter to another output, as the low-pass one does.
    func testTheHighPassReferenceFollowsTheTweeter() throws {
        let t = try XCTUnwrap(Self.active.speakers[0].ways.firstIndex { $0.highPass != nil })
        func at(_ channel: UInt32?, _ hz: Double) -> SpeakerRoutingConfiguration {
            var routing = Self.corners(4_000)
            if let channel { routing.speakers[0].ways[t].endpoint = Self.ep("dac", channel) }
            routing.speakers[0].ways[t].highPass?.cornerHz = hz
            return routing
        }
        func ask(_ old: SpeakerRoutingConfiguration, _ new: SpeakerRoutingConfiguration, _ references: HighPassReferences) -> HighPassLowering? {
            HighPassLoweringCheck.lowered(from: old, to: new, references: references)
        }
        let steps = [at(nil, 4_000), at(nil, 2_100), at(6, 2_100)]
        var references = HighPassLoweringCheck.updated([:], from: nil, to: steps[0], consent: .ask)
        for (old, new) in zip(steps, steps.dropFirst()) {
            XCTAssertNil(ask(old, new, references))
            references = HighPassLoweringCheck.updated(references, from: old, to: new, consent: .ask)
        }
        let asked = ask(steps[2], at(6, 1_100), references)
        XCTAssertEqual(asked?.fromHz, 4_000)
        XCTAssertEqual(asked?.toHz, 1_100)
        // Over a relaunch as well, and on to a third output.
        let stored = StoredHighPassReference.references(StoredHighPassReference.stored(references, with: steps[2]))
        XCTAssertEqual(ask(steps[2], at(7, 1_100), stored)?.fromHz, 4_000)
        // The answer counts at the output the tweeter has then.
        references = HighPassLoweringCheck.updated(references, from: steps[2], to: at(7, 1_100), consent: .confirmed)
        XCTAssertNil(ask(at(7, 1_100), at(7, 600), references))
        XCTAssertEqual(ask(at(7, 1_100), at(7, 500), references)?.fromHz, 1_100)
        // A move and a drop, or a removal, in one change.
        XCTAssertEqual(ask(steps[0], at(6, 1_900), [:])?.toHz, 1_900)
        var bare = at(6, 4_000)
        bare.speakers[0].ways[t].highPass = nil
        XCTAssertEqual(ask(steps[0], bare, [:])?.removesFilter, true)
    }

    /// Woofer, then another role, then its low-pass away, then a woofer again: the last step asks.
    func testALowPassRemovedUnderAnotherRoleIsAsked() throws {
        func woofer(as role: DriverRole?, low: Double?) -> SpeakerRoutingConfiguration {
            var routing = Self.active
            for s in routing.speakers.indices {
                for w in routing.speakers[s].ways.indices where Self.active.speakers[s].ways[w].lowPass != nil {
                    if let role { routing.speakers[s].ways[w].role = role }
                    if let low { routing.speakers[s].ways[w].lowPass?.cornerHz = low } else { routing.speakers[s].ways[w].lowPass = nil }
                }
            }
            return routing
        }
        for role in [DriverRole.tweeter, .subwoofer] {
            let steps = [Self.active, woofer(as: role, low: 2_000), woofer(as: role, low: nil)]
            var references = HighPassLoweringCheck.updated([:], from: nil, to: steps[0], consent: .ask)
            for (old, new) in zip(steps, steps.dropFirst()) {
                references = HighPassLoweringCheck.updated(references, from: old, to: new, consent: .ask)
            }
            let back = woofer(as: .woofer, low: nil)
            let asked = HighPassLoweringCheck.lowered(from: steps[2], to: back, references: references)
            XCTAssertEqual(asked?.kind, .lowPass, "\(role)")
            XCTAssertEqual(asked?.fromHz, 2_000, "\(role)")
            XCTAssertNil(asked?.toHz, "\(role)")
            references = HighPassLoweringCheck.updated(references, from: steps[2], to: back, consent: .confirmed)
            XCTAssertNil(HighPassLoweringCheck.lowered(from: back, to: back, references: references), "asked once")
        }
    }
}
