import CoreAudio
import XCTest
@testable import NotchSixty

/// E39 S6f: `ProductProfileController.commit`, the one way a speaker setup changes, on the production engine, profile
/// controller and file; only the devices and the routed session's Core Audio are fakes. A failure is injected at every write
/// and at the start: the end is the whole earlier or the whole new setup, or playback stopped with what is missing named.
@MainActor
final class SetupCommitTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private let flags = FeatureFlags()
    private var root: URL!
    private var engines: [AudioIOEngine] = []

    override func setUp() async throws {
        flags.setEnabled(true, for: .multiDAC)
        root = FileManager.default.temporaryDirectory.appendingPathComponent("NotchSixty-E39S6f-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        DriverPathForTests.release()
        for engine in engines {
            engine.transport.setupWriteObserverForTesting = nil
            engine.endProcessingOffHold()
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
        func start() throws {}
        func monitorSampleRate(of deviceID: AudioDeviceID?) throws {}
        func monitorMemberSampleRates(of deviceIDs: [AudioDeviceID]) throws {}
        func removeSelectedOutputSampleRateMonitor() {}
        func stop() {}
    }

    private final class Volume: MasterVolumeDeviceControlling {
        var onExternalChange: (() -> Void)?
        var levels: [AudioDeviceID: Double] = [:]
        func inspect(deviceID: AudioDeviceID) throws -> MasterVolumeDeviceSnapshot {
            MasterVolumeDeviceSnapshot(
                capabilities: MasterVolumeDeviceCapabilities(
                    volumeReadable: true, volumeWritable: true, muteReadable: true, muteWritable: true),
                level: levels[deviceID] ?? 0.7, muted: false)
        }
        func setVolume(_ level: Double, deviceID: AudioDeviceID) throws { levels[deviceID] = level }
        func setMuted(_ muted: Bool, deviceID: AudioDeviceID) throws {}
        func monitor(deviceID: AudioDeviceID?) throws {}
        func stopMonitoring() {}
    }

    /// Every fake device already runs at the group's rate, so nothing is ever set.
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

    private final class Buffers: OutputBufferSizeControlling {
        var frames: [AudioDeviceID: UInt32] = [:]
        func bufferFrameSizeRange(deviceID: AudioDeviceID) throws -> ClosedRange<UInt32> { 14...4_096 }
        func bufferFrameSize(deviceID: AudioDeviceID) throws -> UInt32 { frames[deviceID] ?? 480 }
        func setBufferFrameSize(_ value: UInt32, deviceID: AudioDeviceID) throws { frames[deviceID] = value }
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
        let driver: FakeSatelliteDriver
    }

    private func launch(rate: Double = 48_000, restore: Bool = true, devices: [String] = ["dac", "other", "third"]) throws -> App {
        let ranges = [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)]
        let catalog = Catalog(devices.enumerated().map { index, uid in
            AudioOutputDevice(
                deviceID: UInt32(70 + index), uid: uid, name: uid, nominalSampleRate: rate,
                availableSampleRateRanges: ranges, outputChannelCount: 8)
        })
        let monitor = Monitor()
        let engine = AudioIOEngine(
            deviceCatalog: catalog, initialRouteConfiguration: AudioRouteConfiguration(selectedOutputUID: devices[0]),
            eventMonitor: monitor, masterVolumeController: Volume(), outputBufferSizeController: Buffers())
        engines.append(engine)
        _ = try engine.refreshOutputDevices()
        let builds = Builds()
        let driver = FakeSatelliteDriver()
        driver.devices = catalog.devices
        driver.buffer = 480
        engine.recovery.groupRateController = Rates(catalog)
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
                unifiedGraphConfiguration: request.configuration, satelliteDriver: driver)
        }
        let profiles = ProductProfileController(
            engine: engine, storageURL: root.appendingPathComponent("profiles.json"))
        if restore { profiles.restoreSelectedLayers() }
        return App(engine: engine, profiles: profiles, catalog: catalog, builds: builds, driver: driver)
    }

    // MARK: Fixtures

    private struct Injected: LocalizedError { var errorDescription: String? { "injected" } }

    private static func ep(_ uid: String, _ channel: UInt32) -> PhysicalOutputEndpoint {
        PhysicalOutputEndpoint(deviceUID: uid, channelIndex: channel)
    }

    private static func twoWay(_ crossover: Double = 2_000) -> SpeakerRoutingConfiguration {
        SpeakerRoutingTemplate.twoWay.build(
            mains: [.init(lane: 0, name: "Left", endpoints: [ep("dac", 0), ep("dac", 1)]),
                    .init(lane: 1, name: "Right", endpoints: [ep("dac", 2), ep("dac", 3)])],
            crossoverHz: [crossover])!
    }

    private static let active = twoWay()

    /// The same speakers with both tweeters on `uid`.
    private static func spread(_ uid: String = "other") -> SpeakerRoutingConfiguration {
        var routing = active
        for s in routing.speakers.indices {
            for w in routing.speakers[s].ways.indices where routing.speakers[s].ways[w].highPass != nil {
                routing.speakers[s].ways[w].endpoint.deviceUID = uid
            }
        }
        return routing
    }

    private static let subID = UUID()
    private static func withSub(_ base: SpeakerRoutingConfiguration, on uid: String = "dac") -> SpeakerRoutingConfiguration {
        var routing = base
        let way = RoutedWay(id: subID, name: "Sub 1", endpoint: ep(uid, 6), role: .subwoofer)
        routing.speakers.append(RoutedSpeaker(id: subID, name: "Sub 1", source: .sub(0), ways: [way]))
        return routing
    }

    private static func group(_ uids: [String], leader: String? = nil) -> OutputGroup {
        OutputGroup(
            members: uids.map { OutputGroupMember(deviceUID: $0, detectedChannelCount: 8, channelsInUse: 8) },
            leaderUID: leader ?? uids[0])
    }

    private static func change(_ build: (inout SpeakerSetupState) -> Void) -> SpeakerSetupState {
        var state = SpeakerSetupState()
        build(&state)
        return state
    }

    private struct Row {
        var name: String
        var from: [SpeakerSetupState]
        var to: SpeakerSetupState
    }

    private static let toActive = change { $0.routing = .captured(active) }
    private static let toSpread = change { $0.group = .captured(group(["dac", "other"])); $0.routing = .captured(spread()) }
    private static let toSub = change { $0.routing = .captured(withSub(active)) }

    /// Every kind of change of S6e's table that a routed session plays.
    private static let rows: [Row] = [
        Row(name: "enter a group with the tweeters moved", from: [toActive], to: toSpread),
        Row(name: "enter a group with the crossover kept", from: [toActive],
            to: change { $0.group = .captured(group(["dac", "other"])) }),
        Row(name: "move the leader", from: [toActive, toSpread],
            to: change { $0.group = .captured(group(["dac", "other"], leader: "other")) }),
        Row(name: "add a device to the group", from: [toActive, toSpread],
            to: change { $0.group = .captured(group(["dac", "other", "third"])) }),
        Row(name: "leave the group and rewire the tweeters", from: [toActive, toSpread],
            to: change { $0.group = .captured(nil); $0.routing = .captured(active) }),
        Row(name: "add a subwoofer", from: [toActive], to: toSub),
        Row(name: "remove the subwoofer", from: [toActive, toSub], to: toActive),
        Row(name: "move the subwoofer to another output", from: [toActive, toSub],
            to: change {
                var routing = withSub(active)
                routing.speakers[2].ways[0].endpoint.channelIndex = 7
                $0.routing = .captured(routing)
            }),
        Row(name: "change the crossover while playing", from: [toActive], to: change { $0.routing = .captured(retuned) }),
    ]

    private static let retuned: SpeakerRoutingConfiguration = {
        var routing = active
        for s in routing.speakers.indices {
            for w in routing.speakers[s].ways.indices {
                routing.speakers[s].ways[w].highPass?.cornerHz = 2_500
                routing.speakers[s].ways[w].lowPass?.cornerHz = 2_500
            }
        }
        return routing
    }()

    /// What the user would find: the engine's setup, the file's system and whether it plays.
    private struct End: Equatable {
        var setup: SpeakerSetupState
        var stored: PlaybackSystemState?
        var published: OutputGroup?
        var playing: Bool
    }

    private func end(_ app: App) -> End {
        End(setup: .capture(engine: app.engine, profiles: app.profiles), stored: app.profiles.selectedSystemProfile?.state,
            published: app.engine.activeOutputGroup, playing: app.engine.lifecycleState == .running)
    }

    /// Starts as the product does, `failing` the first starts.
    private func installStart(_ app: App, failing: Int = 0) -> () -> Int {
        final class Count { var starts = 0 }
        let count = Count()
        app.engine.transport.setupChangeStart = { [weak engine = app.engine] stops in
            count.starts += 1
            if count.starts <= failing { throw Injected() }
            guard let engine, engine.transport.userStops == stops else { return }
            try engine.start()
        }
        return { count.starts }
    }

    private func playing(_ row: Row, failingStarts: Int = 0) async throws -> (App, () -> Int) {
        try? FileManager.default.removeItem(at: root.appendingPathComponent("profiles.json"))
        let app = try launch()
        for state in row.from {
            let result = await app.profiles.commit(state)
            XCTAssertEqual(result.outcome, .committed, "\(row.name): preparing")
        }
        try app.engine.start()
        XCTAssertEqual(app.engine.lifecycleState, .running, row.name)
        return (app, installStart(app, failing: failingStarts))
    }

    /// The setup a fresh launch reads from the file.
    private func relaunched() throws -> SpeakerSetupState {
        let app = try launch()
        XCTAssertNil(app.profiles.lastErrorDescription)
        return .capture(engine: app.engine, profiles: app.profiles)
    }

    /// E30 G45: a change that starts while a rate is being written, also with processing stopped, is refused with the
    /// reason and changes nothing; the same change goes through afterwards.
    func testAChangeIsRefusedWhileARateIsBeingWritten() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        for row in Self.rows {
            for stopped in [true, false] {
                let (app, _) = try await playing(row)
                if stopped { app.engine.stop() }
                let before = SpeakerSetupState.capture(engine: app.engine, profiles: app.profiles)
                app.engine.recovery.setUserRateChangeInFlight(true)
                let refused = await app.profiles.commit(row.to)
                guard case .refused(let reason) = refused.outcome else { XCTFail("\(row.name): \(refused.outcome)"); continue }
                XCTAssertEqual(reason, OutputSampleRateError.rateChanging.localizedDescription, row.name)
                XCTAssertEqual(.capture(engine: app.engine, profiles: app.profiles), before, row.name)
                app.engine.recovery.setUserRateChangeInFlight(false)
                let result = await app.profiles.commit(row.to)
                XCTAssertEqual(result.outcome, .committed, "\(row.name): once the rate stands")
            }
        }
    }

    // MARK: The table, whole

    func testEveryChangeEndsInTheNewSetupPlayingAndSavedOnce() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        for row in Self.rows {
            let (app, starts) = try await playing(row)
            var steps: [String] = []
            app.engine.transport.setupWriteObserverForTesting = { [weak engine = app.engine] step in
                steps.append(step)
                XCTAssertEqual(engine?.speakerRoutingConfiguration?.enabled, true, "\(row.name): no crossover at \(step)")
            }
            let builds = app.builds.graphs.count
            let changes = app.engine.overloadLiveGraphHost?.graphChangeCount
            let stops = try SpeakerSetupPlanner.plan(
                from: .capture(engine: app.engine, profiles: app.profiles), to: row.to, facts: app.profiles.setupFacts).get().playback == .stopFirst
            let result = await app.profiles.commit(row.to)
            XCTAssertEqual(result, SpeakerSetupCommitResult(outcome: .committed), row.name)
            XCTAssertEqual(app.engine.lifecycleState, .running, row.name)
            XCTAssertEqual(starts(), stops ? 1 : 0, "\(row.name): one start, only after a stop")
            XCTAssertEqual(app.builds.graphs.count, builds + (stops ? 1 : 0), row.name)
            if !stops, let changes {
                XCTAssertEqual(app.engine.overloadLiveGraphHost?.graphChangeCount, changes + 1, "\(row.name): one publish")
            }
            XCTAssertEqual(steps.filter { $0 == "profile file" }.count, 1, "\(row.name): one save")
            XCTAssertEqual(steps.last, "profile file", "\(row.name): the file is the commit point")
            // Bass goes on before the routing that needs it, and off after the routing that used it.
            let bass = try XCTUnwrap(steps.firstIndex(of: "bass management"))
            let wiring = try XCTUnwrap(steps.firstIndex(of: "speaker wiring and crossover"))
            XCTAssertEqual(bass < wiring, app.engine.bassManagementConfiguration.enabled, row.name)
            XCTAssertFalse(app.engine.transport.setupChangeRunning)
            XCTAssertNil(app.profiles.lastErrorDescription, row.name)
            let after = end(app)
            for (asked, got) in [(row.to.group.value, after.setup.group.value)] where asked != nil {
                XCTAssertEqual(asked!, got!, row.name)
            }
            if let group = row.to.group.value ?? nil {
                XCTAssertEqual(after.setup.selectedOutputUID.value ?? nil, group.leaderUID, row.name)
                XCTAssertEqual(after.published, group, "\(row.name): the transport plays the group")
            }
            app.engine.transport.setupWriteObserverForTesting = nil
            app.engine.stop()
            XCTAssertEqual(try relaunched(), after.setup, "\(row.name): a relaunch gives the new setup")
        }
    }

    func testAFailureAtEveryWritePutsTheWholeEarlierSetupBack() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        for row in Self.rows {
            let (probe, _) = try await playing(row)
            var steps = 0
            probe.engine.transport.setupWriteObserverForTesting = { _ in steps += 1 }
            _ = await probe.profiles.commit(row.to)
            probe.engine.transport.setupWriteObserverForTesting = nil
            probe.engine.stop()
            XCTAssertGreaterThan(steps, 8, row.name)
            for failing in 0..<steps {
                let (app, _) = try await playing(row)
                let before = end(app)
                var step = 0
                var name = ""
                app.engine.transport.setupWriteObserverForTesting = { current in
                    defer { step += 1 }
                    if step == failing { name = current; throw Injected() }
                }
                let result = await app.profiles.commit(row.to)
                let label = "\(row.name), failing at \(name)"
                XCTAssertEqual(result.outcome, .rolledBack("injected"), label)
                XCTAssertFalse(result.processingWasStopped, label)
                XCTAssertEqual(result.notRestored, [], label)
                XCTAssertEqual(end(app), before, label)
                XCTAssertEqual(app.profiles.lastErrorDescription, "injected", label)
                XCTAssertFalse(app.engine.transport.setupChangeRunning, label)
                app.engine.transport.setupWriteObserverForTesting = nil
                app.engine.stop()
                XCTAssertEqual(try relaunched(), before.setup, "\(label): the file still holds the earlier setup")
            }
        }
    }

    func testAFailedStartPutsTheEarlierSetupBackAndASecondFailureStaysStopped() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        for row in Self.rows {
            for failing in [1, 2] {
                let (app, starts) = try await playing(row, failingStarts: failing)
                let before = end(app)
                let result = await app.profiles.commit(row.to)
                let label = "\(row.name), \(failing) failed starts"
                if starts() == 0 {
                    XCTAssertEqual(result.outcome, .committed, "\(label): changed live, so nothing had to start")
                    app.engine.stop()
                    continue
                }
                XCTAssertEqual(starts(), 2, label)
                XCTAssertEqual(result.outcome, failing == 1 ? .rolledBack("injected") : .stopped("injected"), label)
                XCTAssertEqual(result.processingWasStopped, failing == 2, label)
                // E36 G56: left stopped by the failed starts alone, so the driver path would fall back to the tap.
                XCTAssertEqual(app.engine.needsTapFallbackForInputSwitch, failing == 2, label)
                var after = end(app)
                XCTAssertEqual(after.playing, failing == 1, label)
                after.playing = true
                XCTAssertEqual(after, before, "\(label): the earlier setup is whole")
                XCTAssertNotNil(app.profiles.lastErrorDescription, label)
                if failing == 2 {  // the fallback's start plays, and asks for the rack the change's stop dropped (G55)
                    var rebuilds = 0
                    app.engine.onAudioUnitRackRequiresRebuild = { rebuilds += 1 }
                    try app.engine.startForInputSwitch()
                    XCTAssertEqual(app.engine.lifecycleState, .running, label)
                    XCTAssertEqual(rebuilds, 1, label)
                    XCTAssertFalse(app.engine.needsTapFallbackForInputSwitch, label)
                }
                app.engine.stop()
                XCTAssertFalse(app.engine.needsTapFallbackForInputSwitch, "\(label): a user Stop wins")
                XCTAssertEqual(try relaunched(), before.setup, label)
            }
        }
    }

    func testAPartThatCannotBePutBackIsNamedAndNothingPlays() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let (app, starts) = try await playing(Self.rows[0])
        app.engine.transport.setupWriteObserverForTesting = { step in if step == "gain" { throw Injected() } }
        let result = await app.profiles.commit(Self.toSpread)
        XCTAssertEqual(result.notRestored, ["gain"])
        XCTAssertTrue(result.processingWasStopped)
        guard case .stopped(let reason) = result.outcome else { return XCTFail("\(result.outcome)") }
        XCTAssertTrue(reason.contains("gain") && reason.contains("injected"), reason)
        XCTAssertEqual(app.profiles.lastErrorDescription, reason)
        XCTAssertEqual(starts(), 0)
        XCTAssertEqual(app.engine.lifecycleState, .idle)
        XCTAssertEqual(app.engine.speakerRoutingConfiguration, Self.active, "the crossover is back all the same")
        XCTAssertFalse(app.engine.needsTapFallbackForInputSwitch, "a missing part must stay stopped (E36 G56)")
    }

    func testAPartThatCannotBePutBackOnALiveChangeStopsPlayback() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let row = try XCTUnwrap(Self.rows.last)
        let (app, starts) = try await playing(row)
        app.engine.transport.setupWriteObserverForTesting = { step in
            if step == "speaker wiring and crossover" || step == "gain" { throw Injected() }
        }
        let result = await app.profiles.commit(row.to)
        XCTAssertTrue(result.processingWasStopped)
        XCTAssertTrue(result.notRestored.contains("gain"))
        XCTAssertEqual(starts(), 0)
        XCTAssertEqual(app.engine.lifecycleState, .idle)
        XCTAssertEqual(app.engine.speakerRoutingConfiguration, Self.active)
    }

    /// The rollback itself cannot be published: the new crossover is still what is heard, so playback stops.
    func testARollbackThatCannotBePublishedStopsPlayback() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let row = try XCTUnwrap(Self.rows.last)
        let (app, starts) = try await playing(row)
        defer { AudioIOEngine.batchEndFailureForTesting = nil }
        app.engine.transport.setupWriteObserverForTesting = { step in
            guard step == "profile file" else { return }
            AudioIOEngine.batchEndFailureForTesting = Injected()
            throw Injected()
        }
        let result = await app.profiles.commit(row.to)
        XCTAssertNil(AudioIOEngine.batchEndFailureForTesting, "the rollback reached its publish")
        guard case .stopped = result.outcome else { return XCTFail("\(result.outcome)") }
        XCTAssertEqual(result.notRestored, ["speaker setup"])
        XCTAssertTrue(result.processingWasStopped)
        XCTAssertEqual(starts(), 0)
        XCTAssertEqual(app.engine.lifecycleState, .idle)
        XCTAssertEqual(app.engine.speakerRoutingConfiguration, Self.active)
    }

    /// A change whose own publish fails, as a user change and as an undo: the earlier setup goes on, whole.
    func testAChangeThatCannotBePublishedLeavesTheEarlierSetupWhole() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let row = try XCTUnwrap(Self.rows.last)
        for intent in [SpeakerSetupPlanner.Intent.change, .restore] {
            let (app, _) = try await playing(row)
            defer { AudioIOEngine.batchEndFailureForTesting = nil }
            let before = end(app)
            AudioIOEngine.batchEndFailureForTesting = Injected()
            let result = await app.profiles.commit(row.to, intent: intent)
            guard case .rolledBack = result.outcome else { XCTFail("\(result.outcome)"); continue }
            XCTAssertEqual(end(app), before)
            app.engine.stop()
        }
    }

    /// The selection and the parts of the setup cannot move while playback starts again, so a failed start puts the earlier
    /// setup back into its own system and never into another one.
    func testNothingElseChangesTheSystemsWhileAChangeStartsAgain() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let (app, _) = try await playing(Self.rows[0])
        app.engine.stop()
        let first = try XCTUnwrap(app.profiles.selectedSystemProfileID)
        let other = app.profiles.saveCurrentSystemProfile(named: "Other")
        XCTAssertEqual(app.profiles.selectSystemProfile(first), .applied)
        try app.engine.start()
        let before = end(app), systems = app.profiles.systemProfiles
        var starts = 0
        app.engine.transport.setupChangeStart = { [weak engine = app.engine, weak profiles = app.profiles] _ in
            starts += 1
            guard let engine, let profiles else { return }
            if starts > 1 { return try engine.start() }
            profiles.deleteSelectedSystemProfile()
            XCTAssertEqual(profiles.lastErrorDescription, SpeakerSetupRefusal.changeRunning.localizedDescription)
            XCTAssertEqual(profiles.saveCurrentSystemProfile(named: "Third"), first)
            profiles.overwriteSelectedSystemProfile()
            XCTAssertNotEqual(profiles.selectSystemProfile(other), .applied)
            XCTAssertThrowsError(try engine.selectOutput(uid: "third"))
            let profile = engine.outputDeviceProfileConfiguration
            XCTAssertThrowsError(try engine.useAsClockMaster(uid: "other"))
            XCTAssertEqual(engine.outputDeviceProfileConfiguration, profile)
            XCTAssertThrowsError(try profiles.replaceSelectedSystemBassManagement(BassManagementConfiguration()))
            XCTAssertThrowsError(try profiles.replaceSelectedSystemOutputDeviceProfile(nil))
            XCTAssertThrowsError(try profiles.replaceSelectedSystemArrangement(nil))
            XCTAssertThrowsError(try profiles.restoreBackupSnapshot(profiles.makeBackupSnapshot()))
            throw Injected()
        }
        let result = await app.profiles.commit(Self.toSpread)
        XCTAssertEqual(result.outcome, .rolledBack("injected"))
        XCTAssertEqual(end(app), before)
        XCTAssertEqual(app.profiles.systemProfiles, systems, "every system is as it was")
        XCTAssertEqual(app.profiles.selectedSystemProfileID, first)
    }

    func testAGainTurnedDownWhilePlaybackStartsAgainStaysDownAfterARollback() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        for (asked, expected) in [(-20.0, -20.0), (6.0, 0.0)] {
            let (app, _) = try await playing(Self.rows[0])
            XCTAssertEqual(app.engine.gainConfiguration.outputGainDB, 0)
            var starts = 0
            app.engine.transport.setupChangeStart = { [weak engine = app.engine] _ in
                starts += 1
                if starts > 1 { return try XCTUnwrap(engine).start() }
                try engine?.setOutputGainDB(asked)
                throw Injected()
            }
            let result = await app.profiles.commit(Self.toSpread)
            XCTAssertEqual(result.outcome, .rolledBack("injected"))
            XCTAssertEqual(app.engine.gainConfiguration.outputGainDB, expected, "never louder than before or than asked")
            XCTAssertEqual(app.engine.lifecycleState, .running)
            app.engine.stop()
        }
    }

    /// If the selection moves all the same, the earlier setup goes into its own system and nothing plays.
    func testAMovedSelectionIsNeverWrittenAndNothingPlays() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let (app, _) = try await playing(Self.rows[0])
        app.engine.stop()
        let first = try XCTUnwrap(app.profiles.selectedSystemProfileID)
        let other = app.profiles.saveCurrentSystemProfile(named: "Other")
        XCTAssertEqual(app.profiles.selectSystemProfile(first), .applied)
        try app.engine.start()
        let systems = app.profiles.systemProfiles
        app.engine.transport.setupChangeStart = { [weak engine = app.engine, weak profiles = app.profiles] _ in
            engine?.transport.setupChangeRunning = false
            _ = profiles?.selectSystemProfile(other)
            engine?.transport.setupChangeRunning = true
            throw Injected()
        }
        let result = await app.profiles.commit(Self.toSpread)
        XCTAssertTrue(result.notRestored.contains("selected Playback System"))
        XCTAssertEqual(app.engine.lifecycleState, .idle)
        XCTAssertEqual(app.profiles.systemProfiles, systems)
    }

    // MARK: Restore

    func testARestoreGoesBackToTheEarlierValue() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let (app, _) = try await playing(Self.rows[0])
        let before = end(app)
        _ = await app.profiles.commit(Self.toSpread)
        XCTAssertNotEqual(end(app), before)
        let result = await app.profiles.commit(before.setup, intent: .restore)
        XCTAssertEqual(result.outcome, .committed)
        XCTAssertEqual(end(app).setup, before.setup)
        XCTAssertTrue(end(app).playing)
    }

    func testARestoreNamesWhatItCouldNotPutBackAndKeepsTheRest() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let (app, _) = try await playing(Self.rows[0])
        let before = end(app)
        _ = await app.profiles.commit(Self.toSpread)
        app.engine.transport.setupWriteObserverForTesting = { step in if step == "room correction" { throw Injected() } }
        let result = await app.profiles.commit(before.setup, intent: .restore)
        XCTAssertEqual(result.notRestored, ["room correction"])
        XCTAssertTrue(result.processingWasStopped)
        XCTAssertEqual(app.engine.speakerRoutingConfiguration, Self.active)
        XCTAssertNil(app.engine.activeOutputGroup)
    }

    func testARestoreWhoseFileCannotBeWrittenKeepsPlayingAndSaysSo() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let (app, _) = try await playing(Self.rows[0])
        let before = end(app)
        _ = await app.profiles.commit(Self.toSpread)
        app.engine.transport.setupWriteObserverForTesting = { step in if step == "profile file" { throw Injected() } }
        let result = await app.profiles.commit(before.setup, intent: .restore)
        XCTAssertEqual(result.notRestored, ["saved Playback System"])
        XCTAssertEqual(result.outcome, .committed)
        XCTAssertTrue(end(app).playing)
        XCTAssertNotNil(app.profiles.lastErrorDescription)
    }

    // MARK: Refusals, stops and arms

    func testARefusedChangeTouchesNothing() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let (app, starts) = try await playing(Self.rows[0])
        let before = end(app)
        var wrote = false
        app.engine.transport.setupWriteObserverForTesting = { _ in wrote = true }
        for refused in [Self.change { $0.routing = .captured(nil) },
                        Self.change { $0.group = .captured(Self.group(["dac", "gone"])) },
                        Self.change { $0.routing = .captured(Self.withSub(Self.active)); $0.bass = .captured(BassManagementConfiguration()) }] {
            let result = await app.profiles.commit(refused)
            guard case .refused(let reason) = result.outcome else { XCTFail("\(result.outcome)"); continue }
            XCTAssertEqual(app.profiles.lastErrorDescription, reason)
            XCTAssertEqual(end(app), before)
        }
        XCTAssertFalse(wrote)
        XCTAssertEqual(starts(), 0)
    }

    func testASecondChangeOrSwitchDuringTheRestartIsRefusedAndAStopIsFinal() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let (app, _) = try await playing(Self.rows[0])
        let system = try XCTUnwrap(app.profiles.selectedSystemProfileID)
        app.engine.transport.setupChangeStart = { [weak engine = app.engine, weak profiles = app.profiles] stops in
            guard let engine, let profiles else { return }
            let second = await profiles.commit(Self.toActive)
            XCTAssertEqual(second.outcome, .refused(SpeakerSetupRefusal.changeRunning.localizedDescription))
            XCTAssertNotEqual(profiles.selectSystemProfile(system), .applied)
            XCTAssertThrowsError(try profiles.replaceSelectedSystemSpeakerRouting(Self.active))
            engine.stop()
            guard engine.transport.userStops == stops else { return }
            XCTFail("the Stop was not counted")
        }
        let result = await app.profiles.commit(Self.toSpread)
        XCTAssertEqual(result.outcome, .committed)
        XCTAssertTrue(result.processingWasStopped)
        XCTAssertEqual(app.engine.lifecycleState, .idle, "a Stop during the change is final")
        XCTAssertEqual(end(app).published, Self.group(["dac", "other"]))
        XCTAssertFalse(app.engine.transport.setupChangeRunning)
    }

    /// G70, through the product's own restart: Stop pressed while the start prepares.
    func testAStopWhileTheProductPreparesItsRestartIsFinal() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let app = try launch()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: testSuiteName("SetupCommitTests-\(UUID().uuidString)")))
        let product = ProductController(audioEngine: app.engine, processingOffSilenceDefaults: defaults)
        app.engine.restoreSpeakerRoutingConfiguration(Self.active)
        for viaCommit in [false, true] {
            try app.engine.start()
            let builds = app.builds.graphs.count
            if viaCommit {
                let start = try XCTUnwrap(app.engine.transport.setupChangeStart)
                let stops = app.engine.transport.userStops
                app.engine.stop(cause: .stop)
                app.engine.stop()
                try await start(stops)
            } else {
                try app.engine.stoppingForCrossoverChange(to: Self.retuned) {
                    app.engine.restoreSpeakerRoutingConfiguration(Self.retuned)
                }
                XCTAssertEqual(app.engine.transport.setupRestartsPending, 1)
                app.engine.stop()
                await restartsEnd(app)
            }
            XCTAssertEqual(app.engine.lifecycleState, .idle, "via commit: \(viaCommit)")
            XCTAssertEqual(app.builds.graphs.count, builds, "nothing was started")
            app.engine.restoreSpeakerRoutingConfiguration(Self.active)
        }
        let stops = app.engine.transport.userStops
        try await app.engine.transport.setupChangeStart?(stops)
        XCTAssertEqual(app.engine.lifecycleState, .running, "with no Stop it starts")
        withExtendedLifetime(product) {}
    }

    /// Waits until the restarts the product was asked for have ended, for the result and not for a time.
    private func restartsEnd(_ app: App, line: UInt = #line) async {
        let end = Date().addingTimeInterval(120)
        while app.engine.transport.setupRestartsPending > 0, Date() < end { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(app.engine.transport.setupRestartsPending, 0, "the restart has not ended", line: line)
    }

    func testNothingIsArmedByAChange() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let (app, _) = try await playing(Self.rows[0])
        let result = await app.profiles.commit(Self.toSpread)
        XCTAssertEqual(result.outcome, .committed)
        XCTAssertFalse(app.engine.mimoGraphTreatment.isArmed)
        XCTAssertFalse(app.engine.activeQuietZoneRuntimeTarget.active)
    }

    // MARK: Launch and switch (G35, G41)

    func testAGroupOfPlainStereoComesBackAtRelaunchOnItsLeader() async throws {
        try requireGraduated(.multiDAC)
        let app = try launch()
        let result = await app.profiles.commit(Self.change { $0.group = .captured(Self.group(["dac", "other"], leader: "other")) })
        XCTAssertEqual(result.outcome, .committed)
        XCTAssertEqual(app.engine.routeConfiguration.selectedOutputUID, "other")
        let next = try launch()
        XCTAssertEqual(next.engine.routeConfiguration.selectedOutputUID, "other", "the leader wins over the remembered output")
        XCTAssertEqual(next.engine.activeOutputGroup, Self.group(["dac", "other"], leader: "other"))
        let left = await next.profiles.commit(Self.change { $0.group = .captured(nil) })
        XCTAssertEqual(left.outcome, .committed)
        XCTAssertNil(next.engine.activeOutputGroup)
        XCTAssertNil(try launch().engine.activeOutputGroup)
    }

    func testASystemSwitchThatChangesOnlyTheGroupStopsFirst() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let (app, _) = try await playing(Self.rows[0])
        app.engine.stop()
        let one = try XCTUnwrap(app.profiles.selectedSystemProfileID)
        _ = app.profiles.saveCurrentSystemProfile(named: "Two devices")
        let grouped = await app.profiles.commit(Self.change { $0.group = .captured(Self.group(["dac", "other"])) })
        XCTAssertEqual(grouped.outcome, .committed)
        let two = try XCTUnwrap(app.profiles.selectedSystemProfileID)
        XCTAssertEqual(app.profiles.selectSystemProfile(one), .applied)
        XCTAssertNil(app.engine.activeOutputGroup)
        try app.engine.start()
        var restarts = 0
        app.engine.transport.setupChangeRestart = { [weak engine = app.engine] in
            restarts += 1
            XCTAssertEqual(engine?.lifecycleState, .idle)
        }
        XCTAssertEqual(app.profiles.selectSystemProfile(two), .applied)
        XCTAssertEqual(restarts, 1, "another group of devices needs a new session")
        try app.engine.start()  // the product's hook starts after the switch has ended
        XCTAssertEqual(app.engine.activeOutputGroup, Self.group(["dac", "other"]))
        XCTAssertEqual(app.engine.lifecycleState, .running)
    }

    // MARK: Volume (E30 S5)

    /// Two systems that remember 0.6 and 0.2, with the first selected at 0.6.
    private func rememberingVolumes(_ app: App) throws -> (first: UUID, second: UUID) {
        app.engine.volumeSafety.isEnabled = true
        app.engine.volumeSafety.setRemembersVolumePerSystem(true)
        try app.engine.syncMasterVolumeMonitorToSelectedOutput()
        let first = try XCTUnwrap(app.profiles.selectedSystemProfileID)
        let second = app.profiles.saveCurrentSystemProfile(named: "Second")
        try app.engine.setMasterVolumeLevel(0.2)
        XCTAssertEqual(app.profiles.selectSystemProfile(first), .applied)
        try app.engine.setMasterVolumeLevel(0.6)
        XCTAssertEqual(app.profiles.selectSystemProfile(second), .applied)
        XCTAssertEqual(app.profiles.selectSystemProfile(first), .applied)
        XCTAssertEqual(app.engine.masterVolumeConfiguration.level, 0.6, accuracy: 1e-9)
        return (first, second)
    }

    func testEachSystemsVolumeSurvivesACommitARollbackAndARestore() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let (app, _) = try await playing(Self.rows[0])
        let (first, second) = try rememberingVolumes(app)
        let service = snapshots(app)
        let saved = service.save(named: "One device")
        let remembered = app.engine.volumeSafety.systemVolumes
        XCTAssertEqual(remembered.count, 2)
        func check(_ what: String, level: Double = 0.6) {
            XCTAssertEqual(app.engine.lifecycleState, .running, what)
            XCTAssertEqual(app.engine.selectedOutputDevice?.uid, "dac", what)
            XCTAssertEqual(app.engine.masterVolumeConfiguration.level, level, accuracy: 1e-9, what)
            XCTAssertEqual(app.engine.volumeSafety.systemVolumes, remembered, what)
        }
        // A change to another leader and back, one whose start fails, one refused at the file, and a snapshot restore.
        let otherLeader = Self.change {
            $0.group = .captured(Self.group(["dac", "other"], leader: "other")); $0.routing = .captured(Self.spread())
        }
        _ = installStart(app, failing: 1)
        let undone = await app.profiles.commit(otherLeader)
        XCTAssertEqual(undone.outcome, .rolledBack("injected"))
        check("a start that failed")
        app.engine.transport.setupWriteObserverForTesting = { if $0 == "profile file" { throw Injected() } }
        let unsaved = await app.profiles.commit(otherLeader)
        XCTAssertEqual(unsaved.outcome, .rolledBack("injected"))
        app.engine.transport.setupWriteObserverForTesting = nil
        check("a file that could not be written")
        let grouped = await app.profiles.commit(Self.toSpread)
        XCTAssertEqual(grouped.outcome, .committed)
        check("a change into a group, which starts at its own full level (E39 G145)", level: 1)
        _ = try await service.restoreOffMain(saved.id)
        check("a snapshot restore")
        app.engine.stop()
        XCTAssertEqual(app.profiles.selectSystemProfile(second), .applied)
        XCTAssertEqual(app.engine.masterVolumeConfiguration.level, 0.2, accuracy: 1e-9, "a switch still restores")
        XCTAssertEqual(app.profiles.selectSystemProfile(first), .applied)
        XCTAssertEqual(app.engine.masterVolumeConfiguration.level, 0.6, accuracy: 1e-9)
    }

    /// The louder volume a switch restored goes back when the start is refused, not when a change is refused with no start.
    func testARefusedStartOfAChangeTakesALouderRestoredVolumeBack() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        for viaCommit in [false, true] {
            let (app, _) = try await playing(Self.rows[0])
            let defaults = try XCTUnwrap(UserDefaults(suiteName: testSuiteName("SetupCommitTests-\(UUID().uuidString)")))
            let product = ProductController(audioEngine: app.engine, processingOffSilenceDefaults: defaults)
            app.engine.stop()
            let profiles = product.profiles
            app.engine.volumeSafety.isEnabled = true
            app.engine.volumeSafety.setRemembersVolumePerSystem(true)
            try app.engine.syncMasterVolumeMonitorToSelectedOutput()
            try app.engine.setMasterVolumeLevel(0.6)
            let now = try XCTUnwrap(app.engine.currentSystemVolume)
            var quiet = now
            quiet.level = 0.2
            try app.engine.setMasterVolumeLevel(0.2)
            _ = try app.engine.restoreSystemVolume(now)
            app.engine.volumeSafety.switchToUndo = .init(before: quiet, restored: now, reported: now)
            _ = await profiles.commit(Self.change { $0.group = .captured(Self.group(["dac", "gone"])) })
            XCTAssertEqual(app.engine.masterVolumeConfiguration.level, 0.6, accuracy: 1e-9, "a refused change starts nothing")
            app.engine.transport.buildTransportInterceptorForTesting = { _ in throw UnroutedBuild() }
            if viaCommit {
                let start = try XCTUnwrap(app.engine.transport.setupChangeStart)
                do { try await start(app.engine.transport.userStops); XCTFail("started") } catch {}
            } else {
                app.engine.transport.setupChangeRestart?()
                XCTAssertEqual(app.engine.transport.setupRestartsPending, 1)
                await restartsEnd(app)
            }
            XCTAssertEqual(app.engine.masterVolumeConfiguration.level, 0.2, accuracy: 1e-9, "via commit: \(viaCommit)")
            XCTAssertNotEqual(app.engine.lifecycleState, .running)
            withExtendedLifetime(product) {}
        }
    }

    // MARK: Snapshot restore (G36, G79)

    private func snapshots(_ app: App) -> ConfigurationSnapshotService {
        ConfigurationSnapshotService(
            engine: app.engine, profiles: app.profiles,
            store: ConfigurationSnapshotStore(url: root.appendingPathComponent("snapshots.json")))
    }

    func testASnapshotRestoreIsOneChangeAndAFailedStartUndoesAllOfIt() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        for failing in [0, 1] {
            let (app, _) = try await playing(Self.rows[0])
            let service = snapshots(app)
            let saved = service.save(named: "One device")
            _ = await app.profiles.commit(Self.toSpread)
            var gain = app.engine.gainConfiguration
            gain.outputGainDB = -7
            try app.engine.replaceGainConfiguration(gain)
            let before = end(app), content = app.profiles.captureContentState(), held = service.store.snapshots.count
            _ = installStart(app, failing: failing)
            do {
                let automatic = try await service.restoreOffMain(saved.id)
                XCTAssertEqual(failing, 0)
                XCTAssertTrue(automatic.automatic)
                XCTAssertEqual(app.engine.speakerRoutingConfiguration, Self.active)
                XCTAssertNil(app.engine.activeOutputGroup)
                XCTAssertNotEqual(app.engine.gainConfiguration.outputGainDB, -7)
                XCTAssertEqual(service.store.snapshots.count, held + 1)
            } catch {
                XCTAssertEqual(failing, 1, "\(error)")
                XCTAssertEqual(end(app), before)
                XCTAssertEqual(app.profiles.captureContentState(), content)
                XCTAssertEqual(service.store.snapshots.count, held, "no Before restoring snapshot of a restore that was undone")
            }
            XCTAssertEqual(app.engine.lifecycleState, .running)
            let setup = SpeakerSetupState.capture(engine: app.engine, profiles: app.profiles)
            app.engine.stop()
            XCTAssertEqual(try relaunched().group, setup.group)
        }
    }

    /// E30 G43: a new strength that still designs is not the one of the correction that plays. A restore whose start fails
    /// ends that change and goes back to the strength of the correction; one refused before anything is stored leaves it.
    func testAFailedRestoreDuringAStrengthChangeGoesBackToTheStrengthThatPlays() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        for refusedAtOnce in [false, true] {
            let (app, _) = try await playing(Self.rows[0])
            let service = snapshots(app)
            app.profiles.setSelectedSystemCorrectionStrength(0.25)
            let saved = service.save(named: "One device")
            _ = await app.profiles.commit(Self.toSpread)
            let systemID = try XCTUnwrap(app.profiles.selectedSystemProfileID)
            app.profiles.setSelectedSystemCorrectionStrength(0.5)
            app.profiles.strengthUnsettled[systemID] = .init(
                changeID: UUID(), settled: 0.8, restores: app.profiles.correctionRestores[systemID, default: 0])
            if refusedAtOnce {
                var refused = false  // once: the way back works
                app.engine.transport.setupWriteObserverForTesting = { step in
                    guard step == "room correction", !refused else { return }
                    refused = true
                    throw Injected()
                }
            } else { _ = installStart(app, failing: 1) }
            do {
                _ = try await service.restoreOffMain(saved.id)
                XCTFail("not refused")
            } catch {}
            XCTAssertEqual(app.profiles.selectedSystemProfile?.state.correctionStrength, refusedAtOnce ? 0.5 : 0.8)
            XCTAssertEqual(app.engine.lifecycleState, .running)
            app.engine.transport.setupWriteObserverForTesting = nil
            app.engine.stop()
        }
    }

    func testASnapshotRestoreRefusedAtAnyWriteLeavesTheEarlierSetupPlaying() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let (probe, _) = try await playing(Self.rows[0])
        let saved = snapshots(probe).save(named: "One device")
        _ = await probe.profiles.commit(Self.toSpread)
        var steps = 0
        probe.engine.transport.setupWriteObserverForTesting = { _ in steps += 1 }
        _ = try await snapshots(probe).restoreOffMain(saved.id)
        probe.engine.transport.setupWriteObserverForTesting = nil
        probe.engine.stop()
        XCTAssertGreaterThan(steps, 8)
        for failing in 0..<steps {
            let (app, _) = try await playing(Self.rows[0])
            _ = await app.profiles.commit(Self.toSpread)
            let before = end(app)
            var step = 0
            app.engine.transport.setupWriteObserverForTesting = { _ in
                defer { step += 1 }
                if step == failing { throw Injected() }
            }
            do {
                _ = try await snapshots(app).restoreOffMain(saved.id)
                XCTFail("not refused at \(failing)")
            } catch { XCTAssertEqual(error.localizedDescription, "injected") }
            XCTAssertEqual(end(app), before, "step \(failing)")
            app.engine.transport.setupWriteObserverForTesting = nil
            app.engine.stop()
        }
    }

    // MARK: Crossover editor on a system that is not loaded (G77)

    func testAnEditWhileTheStoredCrossoverIsNotLoadedLoadsTheWholeSystemFirst() async throws {
        let first = try launch()
        _ = await first.profiles.commit(Self.toActive)
        first.profiles.associateSelectedSystemWithCurrentOutput()
        var gain = first.engine.gainConfiguration
        gain.outputGainDB = -9
        try first.engine.replaceGainConfiguration(gain)
        first.profiles.overwriteSelectedSystemProfile()
        XCTAssertEqual(first.profiles.selectedSystemProfile?.state.speakerRouting, Self.active)
        let stored = try XCTUnwrap(first.profiles.selectedSystemProfile?.state)

        let blocked = try launch(devices: ["other"])
        XCTAssertNotNil(blocked.profiles.storedCrossoverBlock)
        XCTAssertThrowsError(try blocked.profiles.replaceSelectedSystemSpeakerRouting(Self.retuned), "its device is still gone")
        XCTAssertNil(blocked.engine.speakerRoutingConfiguration)
        blocked.catalog.devices += first.catalog.devices.filter { $0.uid == "dac" }
        _ = try blocked.engine.refreshOutputDevices()
        try blocked.profiles.replaceSelectedSystemSpeakerRouting(Self.retuned)
        XCTAssertEqual(blocked.engine.speakerRoutingConfiguration, Self.retuned)
        let expected = stored.composingGain(over: blocked.engine.gainConfiguration)
        XCTAssertEqual(blocked.engine.gainConfiguration, expected, "the rest of the system came with it")
        XCTAssertNil(blocked.profiles.storedCrossoverBlock)
    }

    // MARK: Setter order (G85)

    /// The order the engine is written in, off and on. A switch writes exactly as before S6f. A snapshot
    /// restore is a setup change in both (G93): profiles that stay are not taken out, and bass that is off is set after the routing.
    func testTheSetterOrderOfEachPathIsFixed() async throws {
        let today = [
            "headphone profile", "speaker output profile", "physical output routing", "driver processing", "playback controls",
            "bass management", "speaker wiring and crossover", "speaker output profile", "gain", "room correction",
            "speaker impulse response", "headphone profile", "speaker arrangement"]
        let change = [
            "physical output routing", "driver processing", "playback controls", "speaker wiring and crossover",
            "bass management", "speaker output profile", "gain", "room correction", "speaker impulse response",
            "headphone profile", "speaker arrangement"]
        for on in [false, true] {
            flags.setEnabled(on, for: .multiDAC)
            try? FileManager.default.removeItem(at: root.appendingPathComponent("profiles.json"))
            let app = try launch()
            try app.profiles.replaceSelectedSystemSpeakerRouting(Self.active)
            let one = try XCTUnwrap(app.profiles.selectedSystemProfileID)
            let service = snapshots(app)
            let saved = service.save(named: "Two-way")
            _ = app.profiles.saveCurrentSystemProfile(named: "Retuned")
            try app.profiles.replaceSelectedSystemSpeakerRouting(Self.retuned)
            var steps: [String] = []
            app.engine.transport.setupWriteObserverForTesting = { steps.append($0) }
            XCTAssertEqual(app.profiles.selectSystemProfile(one), .applied)
            XCTAssertEqual(steps, today, "switch, flag on: \(on)")
            steps = []
            try service.restore(saved.id)
            XCTAssertEqual(steps.filter { $0 != "profile file" }, change, "restore, flag on: \(on)")
            app.engine.transport.setupWriteObserverForTesting = nil
        }
    }

    // MARK: Single-device parity at the standard rates

    /// The same actions with the flag off and on end in the same setup, file and graph.
    func testSingleDeviceActionsEndInTheSameSetupAndGraphWithTheFlagOffAndOnAtEveryRate() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        for rate in Self.rates {
            var ends: [[SpeakerSetupState]] = [], graphs: [[UnifiedGraphConfiguration]] = [], files: [[PlaybackSystemState?]] = []
            for on in [false, true] {
                flags.setEnabled(on, for: .multiDAC)
                try? FileManager.default.removeItem(at: root.appendingPathComponent("profiles.json"))
                try? FileManager.default.removeItem(at: root.appendingPathComponent("snapshots.json"))
                let app = try launch(rate: rate)
                _ = installStart(app)
                app.engine.transport.setupChangeRestart = { [weak engine = app.engine] in try? engine?.start() }
                var states: [SpeakerSetupState] = [], stored: [PlaybackSystemState?] = [], built: [UnifiedGraphConfiguration] = []
                func record() {
                    states.append(.capture(engine: app.engine, profiles: app.profiles))
                    stored.append(app.profiles.selectedSystemProfile?.state)
                    if let graph = app.builds.graphs.last { built.append(graph) }
                }
                try app.profiles.replaceSelectedSystemSpeakerRouting(Self.active)
                try app.engine.start()
                record()
                let one = try XCTUnwrap(app.profiles.selectedSystemProfileID)
                let service = snapshots(app)
                let saved = service.save(named: "Two-way")
                app.engine.stop()
                let two = app.profiles.saveCurrentSystemProfile(named: "Retuned")
                try app.profiles.replaceSelectedSystemSpeakerRouting(Self.retuned)
                try app.engine.start()
                record()
                XCTAssertEqual(app.profiles.selectSystemProfile(one), .applied)
                record()
                XCTAssertEqual(app.profiles.selectSystemProfile(two), .applied)
                record()
                app.engine.stop()
                _ = try await service.restoreOffMain(saved.id)
                try app.engine.start()
                record()
                app.engine.stop()
                let next = try launch(rate: rate)
                try next.engine.start()
                states.append(.capture(engine: next.engine, profiles: next.profiles))
                built.append(try XCTUnwrap(next.builds.graphs.last))
                next.engine.stop()
                ends.append(states); graphs.append(built); files.append(stored)
            }
            XCTAssertEqual(ends[0].count, 6)
            XCTAssertEqual(ends[0], ends[1], "\(rate): setup")
            XCTAssertEqual(files[0], files[1], "\(rate): file")
            XCTAssertEqual(graphs[0].count, graphs[1].count)
            for (index, pair) in zip(graphs[0], graphs[1]).enumerated() { XCTAssertEqual(pair.0, pair.1, "\(rate): graph \(index)") }
        }
    }

    /// A committed change plays the graph a relaunch of the same setup plays.
    func testACommittedChangePlaysTheGraphOfAFreshLaunchAtEveryRate() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        for rate in Self.rates {
            for target in [Self.toSpread, Self.toSub] {
                try? FileManager.default.removeItem(at: root.appendingPathComponent("profiles.json"))
                let app = try launch(rate: rate)
                _ = await app.profiles.commit(Self.toActive)
                try app.engine.start()
                _ = installStart(app)
                let result = await app.profiles.commit(target)
                XCTAssertEqual(result.outcome, .committed, "\(rate)")
                let committed = try XCTUnwrap(app.builds.graphs.last)
                XCTAssertEqual(app.builds.graphs.count, 2, "\(rate)")
                app.engine.stop()
                let next = try launch(rate: rate)
                try next.engine.start()
                XCTAssertEqual(next.builds.graphs.last, committed, "\(rate)")
                next.engine.stop()
            }
        }
    }
}
