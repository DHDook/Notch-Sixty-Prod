import CoreAudio
import SwiftUI
import XCTest
@testable import NotchSixty

/// E39 S6h: the pages change the speaker setup through the one commit path, and an output picker never leaves half a group.
/// The production engine, profile controller, page models and file; only the devices, their volume and the routed session's
/// Core Audio are fakes.
@MainActor
final class E39SetupChangePagesTests: XCTestCase {
    private let flags = FeatureFlags()
    private var root: URL!
    private var engines: [AudioIOEngine] = []

    override func setUp() async throws {
        flags.setEnabled(true, for: .multiDAC)
        root = FileManager.default.temporaryDirectory.appendingPathComponent("NotchSixty-E39S6h-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        DriverPathForTests.release()
        for engine in engines {
            engine.transport.setupWriteObserverForTesting = nil
            engine.stop()
            engine.transport.routedSessionFactoryForTesting = nil
            engine.transport.buildTransportInterceptorForTesting = nil
        }
        engines = []
        flags.resetOverrides()
        try? FileManager.default.removeItem(at: root)
    }

    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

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
        var muted: Set<AudioDeviceID> = []
        /// false: a device with no volume or mute control of its own.
        var hardware = true
        func inspect(deviceID: AudioDeviceID) throws -> MasterVolumeDeviceSnapshot {
            guard hardware else { return MasterVolumeDeviceSnapshot(capabilities: .softwareOnly, level: nil, muted: nil) }
            return MasterVolumeDeviceSnapshot(
                capabilities: MasterVolumeDeviceCapabilities(
                    volumeReadable: true, volumeWritable: true, muteReadable: true, muteWritable: true),
                level: 0.7, muted: muted.contains(deviceID))
        }
        func setVolume(_ level: Double, deviceID: AudioDeviceID) throws {}
        func setMuted(_ value: Bool, deviceID: AudioDeviceID) throws {
            if value { muted.insert(deviceID) } else { muted.remove(deviceID) }
        }
        func monitor(deviceID: AudioDeviceID?) throws {}
        func stopMonitoring() {}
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

    private final class Buffers: OutputBufferSizeControlling {
        var frames: [AudioDeviceID: UInt32] = [:]
        func bufferFrameSizeRange(deviceID: AudioDeviceID) throws -> ClosedRange<UInt32> { 14...4_096 }
        func bufferFrameSize(deviceID: AudioDeviceID) throws -> UInt32 { frames[deviceID] ?? 480 }
        func setBufferFrameSize(_ value: UInt32, deviceID: AudioDeviceID) throws { frames[deviceID] = value }
    }

    /// Two sample formats on every device, and which devices were asked.
    private final class Formats: OutputFormatControlling {
        var asked: Set<AudioDeviceID> = []
        func options(deviceID: AudioDeviceID) -> [OutputFormatOption] {
            asked.insert(deviceID)
            return [16, 24].map { bits in
                OutputFormatOption(
                    streamID: 1, bitsPerChannel: bits, isFloat: false, isSignedInteger: true, channelsPerFrame: 8,
                    bytesPerFrame: bits, formatFlags: 0, minimumRate: 44_100, maximumRate: 384_000)
            }
        }
        func apply(_ option: OutputFormatOption, rate: Double) -> Bool { true }
    }

    private struct Injected: LocalizedError { var errorDescription: String? { "injected" } }

    @MainActor private struct App {
        let engine: AudioIOEngine
        let profiles: ProductProfileController
        let volume: Volume
        let catalog: Catalog
        let monitor: Monitor
        var setup: SpeakerSetupState { .capture(engine: engine, profiles: profiles) }
        var stored: PlaybackSystemState? { profiles.selectedSystemProfile?.state }
        var playing: Bool { engine.lifecycleState == .running }
        var wiring: [PhysicalOutputEndpoint] {
            engine.speakerRoutingConfiguration?.speakers.flatMap { $0.ways.map(\.endpoint) } ?? []
        }
    }

    private func launch(_ devices: [String] = ["dac", "other", "third"], rate: Double = 48_000) throws -> App {
        let ids: [String: AudioDeviceID] = ["dac": 70, "other": 71, "third": 72]
        let catalog = Catalog(devices.map { uid in
            AudioOutputDevice(
                deviceID: ids[uid]!, uid: uid, name: "The \(uid)", nominalSampleRate: rate,
                availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: 8)
        })
        let volume = Volume()
        let monitor = Monitor()
        let engine = AudioIOEngine(
            deviceCatalog: catalog, initialRouteConfiguration: AudioRouteConfiguration(selectedOutputUID: devices[0]),
            eventMonitor: monitor, masterVolumeController: volume, outputBufferSizeController: Buffers())
        engines.append(engine)
        _ = try engine.refreshOutputDevices()
        let driver = FakeSatelliteDriver()
        driver.devices = catalog.devices
        driver.buffer = 480
        engine.recovery.groupRateController = Rates(catalog)
        engine.transport.buildTransportInterceptorForTesting = { [weak engine] _ in
            // A session that is not routed would open a real device; the setup is already checked by then.
            if engine?.speakerRoutingConfiguration?.enabled != true { throw Injected() }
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
        let store = root.appendingPathComponent("\(UUID().uuidString)/profiles.json")
        try FileManager.default.createDirectory(at: store.deletingLastPathComponent(), withIntermediateDirectories: true)
        let profiles = ProductProfileController(engine: engine, storageURL: store)
        profiles.restoreSelectedLayers()
        return App(engine: engine, profiles: profiles, volume: volume, catalog: catalog, monitor: monitor)
    }

    // MARK: Fixtures

    private static func ep(_ uid: String, _ channel: UInt32) -> PhysicalOutputEndpoint {
        PhysicalOutputEndpoint(deviceUID: uid, channelIndex: channel)
    }

    private static func group(_ uids: [String]) -> OutputGroup {
        OutputGroup(
            members: uids.map { OutputGroupMember(deviceUID: $0, detectedChannelCount: 8, channelsInUse: 8) }, leaderUID: uids[0])
    }

    private static let guardLimiter = RoutingLimiter(ceilingDB: -9)
    private static let guardPower = RoutingPowerLimit(levelDB: -20, timeConstantMilliseconds: 1_500)

    /// A two-way pair on the first device, with the tweeters on `uid`.
    private static func twoWay(tweetersOn uid: String = "dac") -> SpeakerRoutingConfiguration {
        var routing = SpeakerRoutingTemplate.twoWay.build(
            mains: [.init(lane: 0, name: "Left", endpoints: [ep("dac", 0), ep("dac", 1)]),
                    .init(lane: 1, name: "Right", endpoints: [ep("dac", 2), ep("dac", 3)])], crossoverHz: [2_000])!
        for s in routing.speakers.indices {
            for w in routing.speakers[s].ways.indices where routing.speakers[s].ways[w].highPass != nil {
                routing.speakers[s].ways[w].endpoint.deviceUID = uid
            }
        }
        return routing
    }

    /// Left on the first device, right on the second, each with a cut, a limiter and a power limit.
    private static func pair() -> SpeakerRoutingConfiguration {
        SpeakerRoutingConfiguration(enabled: true, speakers: ["Left", "Right"].enumerated().map { index, name in
            var way = RoutedWay(name: name, endpoint: ep(index == 0 ? "dac" : "other", 0))
            way.trimDB = index == 0 ? -4 : -7
            way.limiter = guardLimiter
            way.powerLimit = guardPower
            return RoutedSpeaker(name: name, source: .program(index), ways: [way])
        })
    }

    /// Two full-range speakers on the first device and a subwoofer on the second, as Full setup stores them.
    private static func subOnSecond() -> SystemArrangement {
        var made = SystemArrangement(
            outputs: SystemOutputs(group: group(["dac", "other"])),
            speakers: [ArrangedSpeaker(role: .frontLeft, feed: .direct(ep("dac", 0))),
                       ArrangedSpeaker(role: .frontRight, feed: .direct(ep("dac", 1)))])
        made.bass = .dspToSubOutputs
        made.subwooferCount = 1
        made.subOutputs = [ep("other", 0)]
        return made
    }

    private enum Start: CaseIterable { case active, activeGroup, pairGroup, arrangedGroup }

    private func app(_ start: Start, playing: Bool = true) async throws -> App {
        let app = try launch()
        var state = SpeakerSetupState()
        switch start {
        case .active: state.routing = .captured(Self.twoWay())
        case .activeGroup:
            state.group = .captured(Self.group(["dac", "other"]))
            state.routing = .captured(Self.twoWay(tweetersOn: "other"))
        case .pairGroup:
            state.group = .captured(Self.group(["dac", "other"]))
            state.routing = .captured(Self.pair())
        case .arrangedGroup:
            let base = app.profiles.captureSystemState()
            state = try SpeakerSetupTargets.speakers(
                Self.subOnSecond(), base: base, topologyPreset: .current(from: base), chosenOutput: nil, engine: app.engine,
                profiles: app.profiles).target
        }
        let made = await app.profiles.commit(state)
        XCTAssertEqual(made.outcome, .committed, "\(start)")
        if start == .arrangedGroup {
            var routing = try XCTUnwrap(app.engine.speakerRoutingConfiguration)
            for s in routing.speakers.indices { routing.speakers[s].ways[0].trimDB = [-3, -5, -8][s] }
            var tuned = SpeakerSetupState()
            tuned.routing = .captured(routing)
            let done = await app.profiles.commit(tuned)
            XCTAssertEqual(done.outcome, .committed)
        }
        if playing { try app.engine.start() }
        XCTAssertEqual(app.playing, playing)
        return app
    }

    /// Starts as the product does, `failing` the first starts.
    @discardableResult
    private func installStart(_ app: App, failing: Int = 0) -> () -> Int {
        final class Count { var starts = 0 }
        let count = Count()
        app.engine.transport.setupChangeStart = { [weak engine = app.engine] stops in
            count.starts += 1
            if count.starts <= failing { throw Injected() }
            guard let engine, engine.transport.userStops == stops else { return }
            // Without a routing the session would open a real device; the change itself is what these tests check.
            guard engine.speakerRoutingConfiguration?.enabled == true else { return }
            try engine.start()
        }
        return { count.starts }
    }

    private func finished(_ app: App, line: UInt = #line) async {
        await app.profiles.setupChangeTask?.value
        XCTAssertFalse(app.engine.transport.setupChangeRunning, line: line)
        XCTAssertTrue(app.volume.muted.isEmpty, "nothing stays muted", line: line)
    }

    private func page(_ app: App) -> OutputRoutingPageModel {
        let profiles = app.profiles
        let model = OutputRoutingPageModel(
            load: { profiles.selectedOutputSetupDocument() }, store: { try profiles.replaceSelectedOutputSetupDocument($0) },
            confirmedStore: { try profiles.replaceSelectedOutputSetupDocument($0, lowerHighPass: .confirmed) })
        model.reload(devices: app.engine.outputDevices)
        return model
    }

    // MARK: Output Routing page

    func testEachDeviceEditOfTheOutputRoutingPageIsOneChange() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        struct Edit {
            var name: String, start: Start
            var run: (OutputRoutingPageModel) -> Void
            var group: [String]?, leader: String
        }
        let edits = [
            Edit(name: "add a device", start: .active, run: { $0.addDevice("other") }, group: ["dac", "other"], leader: "dac"),
            Edit(name: "move the leader", start: .activeGroup, run: { $0.setLeader("other") }, group: ["dac", "other"], leader: "other"),
            Edit(name: "add a third", start: .activeGroup, run: { $0.addDevice("third") }, group: ["dac", "other", "third"], leader: "dac"),
        ]
        for edit in edits {
            for playing in [false, true] {
                let app = try await app(edit.start, playing: playing)
                let starts = installStart(app)
                let wiring = app.wiring
                let model = page(app)
                edit.run(model)
                XCTAssertNil(model.errorText, edit.name)
                await finished(app)
                XCTAssertEqual(app.engine.activeOutputGroup?.deviceUIDs, edit.group, edit.name)
                XCTAssertEqual(app.stored?.storedOutputGroup, app.engine.activeOutputGroup, edit.name)
                XCTAssertEqual(app.engine.routeConfiguration.selectedOutputUID, edit.leader, edit.name)
                XCTAssertEqual(app.stored?.associatedOutputUID, edit.leader, edit.name)
                XCTAssertEqual(app.wiring, wiring, "\(edit.name): the crossover stays where it was")
                XCTAssertEqual(app.playing, playing, edit.name)
                XCTAssertEqual(starts(), playing ? 1 : 0, edit.name)
            }
        }
    }

    func testAnEditOfTheOutputRoutingPageWhoseStartFailsIsUndoneAndSaysWhy() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let app = try await app(.activeGroup)
        installStart(app, failing: 1)
        let before = app.setup, stored = app.stored
        let model = page(app)
        model.setLeader("other")
        await finished(app)
        XCTAssertEqual(app.setup, before)
        XCTAssertEqual(app.stored, stored)
        XCTAssertTrue(app.playing)
        let status = app.profiles.setupChangeStatus
        XCTAssertEqual(status.failure, "injected")
        model.setupChanged(devices: app.engine.outputDevices, offsets: [:], failure: status.failure)
        XCTAssertEqual(model.errorText, "injected")
        XCTAssertEqual(model.group?.leaderUID, "dac")
    }

    /// The page may wire a tweeter elsewhere but never leave it on its output without a high-pass.
    /// E39 S8: the whole feature through the production page and engine. A two-way on one device gets a second device,
    /// its tweeters move there and play; live treatment is refused on the two clocks; unplugging the second device stops
    /// everything and waits for it; the group is left only with the crossover back on one device, nothing louder.
    func testAGroupFromOneDevicePlaysWaitsAndIsLeftNoLouderAtEveryRate() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        for rate in Self.rates {
            let label = "\(rate) Hz"
            let app = try launch(rate: rate)
            var trimmed = Self.twoWay()
            for s in trimmed.speakers.indices {
                for w in trimmed.speakers[s].ways.indices where trimmed.speakers[s].ways[w].highPass != nil {
                    trimmed.speakers[s].ways[w].trimDB = -6
                }
            }
            var state = SpeakerSetupState()
            state.routing = .captured(trimmed)
            let made = await app.profiles.commit(state)
            XCTAssertEqual(made.outcome, .committed, label)
            installStart(app)
            try app.engine.start()

            func trims() -> [Double] {
                app.engine.speakerRoutingConfiguration?.speakers.flatMap { $0.ways.map(\.trimDB) } ?? []
            }
            let before = trims()
            let model = page(app)
            func moveTweeters(to uid: String) async throws {
                model.reload(devices: app.engine.outputDevices)
                let tweeters = try XCTUnwrap(model.document?.routing).speakers.flatMap(\.ways).filter { $0.highPass != nil }
                XCTAssertEqual(tweeters.count, 2, label)
                for tweeter in tweeters { model.setWayDevice(tweeter.id, deviceUID: uid) }
                model.applyConnections()
                XCTAssertNil(model.errorText, label)
                await finished(app)
            }

            model.addDevice("other")
            await finished(app)
            try await moveTweeters(to: "other")
            XCTAssertEqual(app.engine.activeOutputGroup?.deviceUIDs, ["dac", "other"], "\(label): \(model.errorText ?? "")")
            XCTAssertEqual(app.wiring.filter { $0.deviceUID == "other" }.count, 2, label)
            XCTAssertEqual(trims(), before, "\(label): nothing is louder on the new device")
            XCTAssertTrue(app.playing, label)
            XCTAssertNotNil(app.engine.nChannelTransportSession?.satelliteOutput, label)
            XCTAssertNotNil(app.engine.outputGroupClockRefusal, "\(label): two clocks refuse Quiet Zone")
            XCTAssertEqual(app.engine.mimoTreatmentContext().outputGroupClockRefusal, app.engine.outputGroupClockRefusal, label)

            let device = try XCTUnwrap(app.catalog.devices.first { $0.uid == "other" })
            app.catalog.devices.removeAll { $0.uid == "other" }
            app.monitor.onDeviceListChanged?()
            XCTAssertEqual(app.engine.lifecycleState, .recoveringOutput, label)
            XCTAssertNil(app.engine.nChannelTransportSession, "\(label): nothing plays on the devices that are left")
            XCTAssertEqual(app.engine.routeConfiguration.selectedOutputUID, "dac", "\(label): no other output is taken")
            app.catalog.devices.append(device)
            app.monitor.onDeviceListChanged?()
            let deadline = Date().addingTimeInterval(3)
            while !app.playing, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertTrue(app.playing, "\(label): it starts again when the device is back")

            let wired = app.setup
            XCTAssertThrowsError(try app.profiles.leaveOutputGroup(playingOn: "third"), "\(label): never without the crossover")
            XCTAssertEqual(app.setup, wired, label)
            try await moveTweeters(to: "dac")
            model.removeDevice("other")
            XCTAssertNil(model.errorText, label)
            await finished(app)
            XCTAssertNil(app.engine.activeOutputGroup, label)
            XCTAssertNil(app.stored?.storedOutputGroup, label)
            XCTAssertEqual(app.wiring.map(\.deviceUID), Array(repeating: "dac", count: 4), label)
            XCTAssertEqual(trims(), before, "\(label): leaving is not louder")
            app.engine.stop()
        }
    }

    func testTheOutputRoutingPageMovesAWayAndRefusesALostCrossover() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let app = try await app(.activeGroup)
        installStart(app)
        let model = page(app)
        let tweeter = try XCTUnwrap(model.document?.routing?.speakers[0].ways.first { $0.highPass != nil })
        model.setWayChannel(tweeter.id, channelIndex: 5)
        model.applyConnections()
        XCTAssertNil(model.errorText)
        await finished(app)
        XCTAssertTrue(app.wiring.contains(Self.ep("other", 5)))
        XCTAssertTrue(app.playing)

        var plain = try XCTUnwrap(app.profiles.selectedOutputSetupDocument())
        for w in plain.routing!.speakers[0].ways.indices { plain.routing!.speakers[0].ways[w].highPass = nil }
        let before = app.setup
        XCTAssertThrowsError(try app.profiles.replaceSelectedOutputSetupDocument(plain, lowerHighPass: .confirmed)) {
            guard case SpeakerSetupRefusal.crossoverLost = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(app.setup, before)
        XCTAssertTrue(app.playing, "a refusal does not stop playback")
    }

    // E39 S8 (G10): a layout's wiring is changed in the layout, so Full setup and this page stay in step.
    func testTheOutputRoutingPageMovesTheWiringOfAStoredLayout() async throws {
        try requireGraduated(.multiDAC)
        let app = try await app(.arrangedGroup)
        installStart(app)
        let model = page(app)
        var aligned = try XCTUnwrap(app.engine.speakerRoutingConfiguration)
        for s in aligned.speakers.indices {
            aligned.speakers[s].ways[0].delayMilliseconds = [1, 2, 3][s]
            aligned.speakers[s].ways[0].polarityInverted = s != 1
        }
        try app.profiles.replaceSelectedSystemSpeakerRouting(aligned)
        await finished(app)
        let ways = try XCTUnwrap(model.document?.routing?.speakers.flatMap(\.ways))
        XCTAssertEqual(ways.map(\.endpoint), [Self.ep("dac", 0), Self.ep("dac", 1), Self.ep("other", 0)])
        model.setWayChannel(ways[0].id, channelIndex: 1)  // left and right swapped
        model.setWayChannel(ways[1].id, channelIndex: 0)
        model.setWayChannel(ways[2].id, channelIndex: 4)  // the subwoofer moves along the second device
        model.applyConnections()
        XCTAssertNil(model.errorText)
        await finished(app)
        XCTAssertFalse(model.hasUnappliedConnections)
        // E39 S8: a light per device of the group that plays.
        XCTAssertEqual(app.engine.outputGroupDeviceHealth.map(\.uid), ["dac", "other"])
        XCTAssertEqual(app.engine.outputGroupDeviceHealth.map(\.name), ["The dac", "The other"])

        let stored = try XCTUnwrap(app.stored?.systemArrangement)
        XCTAssertEqual(stored.speakers.map(\.directEndpoint), [Self.ep("dac", 1), Self.ep("dac", 0)])
        XCTAssertEqual(stored.subOutputs, [Self.ep("other", 4)])
        XCTAssertEqual(app.wiring, [Self.ep("dac", 1), Self.ep("dac", 0), Self.ep("other", 4)])
        XCTAssertTrue(app.playing)
        // G170: swapped or moved, each speaker keeps its own delay and polarity.
        let played = try XCTUnwrap(app.engine.speakerRoutingConfiguration).speakers.map { $0.ways[0] }
        XCTAssertEqual(played.map(\.delayMilliseconds), [1, 2, 3])
        XCTAssertEqual(played.map(\.polarityInverted), [true, false, true])
        XCTAssertEqual(model.rebuildNotes, [], "nothing was lost")
        // Levels stay with their speaker or get quieter; a move never makes one louder.
        let trims = try XCTUnwrap(app.engine.speakerRoutingConfiguration?.speakers.map { $0.ways[0].trimDB })
        for (now, before) in zip(trims, [-3, -5, -8]) { XCTAssertLessThanOrEqual(now, Double(before) + 0.001) }
    }

    /// Left and right swapped in the routing alone: moving the sub must not swap them back.
    func testMovingTheSubAfterASwapMovesTheLayoutAndKeepsTheSwap() async throws {
        try requireGraduated(.multiDAC)
        let app = try await app(.arrangedGroup)
        installStart(app)
        var swapped = try XCTUnwrap(app.profiles.selectedOutputSetupDocument())
        swapped.routing?.speakers[0].ways[0].endpoint = Self.ep("dac", 1)
        swapped.routing?.speakers[1].ways[0].endpoint = Self.ep("dac", 0)
        try app.profiles.replaceSelectedOutputSetupDocument(swapped, lowerHighPass: .confirmed)
        await finished(app)
        let model = page(app)
        let sub = try XCTUnwrap(model.document?.routing?.speakers.last?.ways.first)
        model.setWayChannel(sub.id, channelIndex: 4)
        model.applyConnections()
        XCTAssertNil(model.errorText)
        await finished(app)
        XCTAssertEqual(app.wiring, [Self.ep("dac", 1), Self.ep("dac", 0), Self.ep("other", 4)])
        // The layout follows, so Full setup compiles this same wiring and undoes neither the swap nor the sub move.
        let layout = try XCTUnwrap(app.profiles.selectedOutputSetupDocument()?.arrangement)
        let made = try SystemArrangementCompiler.compile(layout, allowsOutputGroups: true).get()
        XCTAssertEqual(made.speakerRouting?.speakers.flatMap { $0.ways.map(\.endpoint) }, app.wiring)
    }

    // MARK: Speakers page

    func testTheSpeakersEditorKeepsTheGroupItsLevelsAndNeverLosesACrossover() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        for playing in [false, true] {
            let app = try await app(.arrangedGroup, playing: playing)
            installStart(app)
            let editor = SpeakersArrangementEditorModel(engine: app.engine, profiles: app.profiles)
            editor.chooseSubwooferCount(2)
            XCTAssertNil(editor.message)
            await finished(app)
            XCTAssertEqual(app.engine.activeOutputGroup?.deviceUIDs, ["dac", "other"])
            XCTAssertEqual(app.stored?.systemArrangement?.subwooferCount, 2)
            let trims = try XCTUnwrap(app.engine.speakerRoutingConfiguration).speakers.map { $0.ways[0].trimDB }
            XCTAssertEqual(Array(trims.prefix(3)), [-3, -5, -8], "what stays keeps its level")
            XCTAssertEqual(app.playing, playing)
        }
        // G105 (owner, 24 Dec 2026): refused here, always; only the routing editor may ask.
        let app = try await app(.activeGroup)
        let before = app.setup, stored = app.stored
        let editor = SpeakersArrangementEditorModel(engine: app.engine, profiles: app.profiles)
        editor.chooseBass(.dspToSubOutputs)
        XCTAssertEqual(app.setup, before)
        XCTAssertEqual(app.stored, stored)
        XCTAssertNotNil(editor.message)
        XCTAssertTrue(app.playing)
    }

    func testUndoAndRedoOfAGroupChangeMoveTheWholeSetup() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        for playing in [false, true] {
            let app = try await app(.active, playing: playing)
            installStart(app)
            let manager = UndoManager()
            manager.groupsByEvent = false
            let history = EditHistory<SpeakersPageEditState>()
            func live() -> SpeakersPageEditState { .current(engine: app.engine, profiles: app.profiles) }
            history.configure(undoManager: manager, live: live) {
                try await SpeakersPageEditState.commit($0, engine: app.engine, profiles: app.profiles)
            }
            let alone = app.setup
            var state = SpeakerSetupState()
            state.group = .captured(Self.group(["dac", "other"]))
            state.routing = .captured(Self.twoWay(tweetersOn: "other"))
            let before = live()
            let made = await app.profiles.commit(state)
            XCTAssertEqual(made.outcome, .committed)
            let grouped = app.setup
            manager.beginUndoGrouping()
            history.record(before: before, after: live())
            manager.endUndoGrouping()

            manager.undo()
            await history.settle()
            XCTAssertEqual(app.setup, alone)
            XCTAssertNil(app.engine.activeOutputGroup)
            XCTAssertNil(app.stored?.storedOutputGroup)
            XCTAssertEqual(app.playing, playing)
            manager.redo()
            await history.settle()
            XCTAssertEqual(app.setup, grouped)
            XCTAssertEqual(app.stored?.storedOutputGroup?.deviceUIDs, ["dac", "other"])
            XCTAssertEqual(app.playing, playing)
            await finished(app)
        }
    }

    /// The step written without a setup change (G52): the group goes and comes with its routing, the playing session is built
    /// once for it, and writing the same setup again, as a snapshot restore does, starts nothing.
    func testAnEditStateWrittenAtOnceBringsItsGroup() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let app = try await app(.activeGroup, playing: false)
        let grouped = SpeakersPageEditState.current(engine: app.engine, profiles: app.profiles)
        var alone = grouped
        alone.arrangement = nil
        alone.routing = Self.twoWay()
        try SpeakersPageEditState.apply(alone, engine: app.engine, profiles: app.profiles)
        XCTAssertNil(app.engine.activeOutputGroup, "no group is left without its routing")
        try SpeakersPageEditState.apply(grouped, engine: app.engine, profiles: app.profiles)
        XCTAssertEqual(app.engine.activeOutputGroup?.deviceUIDs, ["dac", "other"])

        try app.engine.start()
        final class Count { var builds = 0 }
        let count = Count()
        let checks = app.engine.transport.buildTransportInterceptorForTesting
        app.engine.transport.buildTransportInterceptorForTesting = { count.builds += 1; try checks?($0) }
        try SpeakersPageEditState.apply(grouped, engine: app.engine, profiles: app.profiles)
        let store = ConfigurationSnapshotStore(url: root.appendingPathComponent("\(UUID().uuidString).json"))
        let snapshots = ConfigurationSnapshotService(engine: app.engine, profiles: app.profiles, store: store)
        try snapshots.restore(snapshots.save(named: "Same").id)
        try await Task.sleep(for: .milliseconds(400))
        await finished(app)
        XCTAssertEqual(count.builds, 0, "nothing changed, so playback goes on")
        XCTAssertTrue(app.playing)
    }

    /// A leader that drives no speaker gives only the clock (G119): the group plays, one device is refused as before.
    func testAGroupWhoseLeaderDrivesNoSpeakerPlays() async throws {
        try requireGraduated(.multiDAC)
        let app = try launch()
        app.volume.hardware = false
        try app.engine.syncMasterVolumeMonitorToSelectedOutput()
        var pair = Self.pair()
        pair.speakers[0].ways[0].endpoint = Self.ep("other", 1)
        var state = SpeakerSetupState()
        state.group = .captured(Self.group(["dac", "other"]))
        state.routing = .captured(pair)
        let made = await app.profiles.commit(state)
        XCTAssertEqual(made.outcome, .committed)
        try app.engine.start()
        XCTAssertTrue(app.playing)
        XCTAssertEqual(app.engine.routeConfiguration.selectedOutputUID, "dac")
        // The app's own gain carries Volume and Mute, so they reach the speakers on the other device.
        var mute = app.engine.masterVolumeConfiguration
        mute.muted = true
        try app.engine.applyMasterVolumeConfiguration(mute, writeDevice: true)
        XCTAssertEqual(app.engine.currentMasterSoftwareGain, 0)

        // A leader with its own volume or mute changes nothing: the group's are still the app's (G145).
        app.engine.stop()
        app.volume.hardware = true
        try app.engine.syncMasterVolumeMonitorToSelectedOutput()
        try app.engine.start()
        XCTAssertTrue(app.playing)
        XCTAssertTrue(app.engine.usesAppVolumeForGroup)
        XCTAssertEqual(app.engine.currentMasterSoftwareGain, 0, "still muted")
        app.engine.stop()

        let single = try launch()
        try single.engine.replaceSpeakerRoutingConfiguration(pair)
        XCTAssertThrowsError(try single.engine.start())
        XCTAssertFalse(single.playing)
    }

    /// G145: the last speaker may leave a leader with its own volume; the app's volume reaches the other device.
    func testAnEditThatSilencesALeaderWithItsOwnVolumeKeepsAppVolume() async throws {
        try requireGraduated(.multiDAC)
        let app = try launch()
        var pair = Self.pair()
        pair.speakers[1].ways[0].endpoint = Self.ep("other", 1)
        var state = SpeakerSetupState()
        state.group = .captured(Self.group(["dac", "other"]))
        state.routing = .captured(pair)
        let made = await app.profiles.commit(state)
        XCTAssertEqual(made.outcome, .committed)
        try app.engine.start()
        var moved = try XCTUnwrap(app.engine.speakerRoutingConfiguration)
        moved.speakers[0].ways[0].endpoint = Self.ep("other", 0)
        try app.engine.replaceSpeakerRoutingConfiguration(moved)
        XCTAssertEqual(app.engine.speakerRoutingConfiguration, moved)
        XCTAssertTrue(app.engine.usesAppVolumeForGroup)
    }

    func testAnUndoThatDoesNotStartAgainSaysWhy() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let app = try await app(.activeGroup)
        installStart(app, failing: 9)
        var target = SpeakersPageEditState.current(engine: app.engine, profiles: app.profiles)
        target.routing = Self.twoWay()
        do {
            try await SpeakersPageEditState.commit(target, engine: app.engine, profiles: app.profiles)
            XCTFail("the start was refused")
        } catch { XCTAssertEqual(error.localizedDescription, "injected") }
        XCTAssertFalse(app.playing)
        // An undo has no other setup to go back to: it is in place, stopped, and says why.
        XCTAssertNil(app.engine.activeOutputGroup)
        XCTAssertEqual(app.wiring, Self.twoWay().speakers.flatMap { $0.ways.map(\.endpoint) })
        target.systemID = UUID()
        do {
            try await SpeakersPageEditState.commit(target, engine: app.engine, profiles: app.profiles)
            XCTFail("another system's step")
        } catch {}
    }

    // MARK: Crossover editor

    func testMovingAnOutputInTheRoutingEditorOfAGroupIsOneChange() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let app = try await app(.activeGroup)
        let starts = installStart(app)
        var moved = try XCTUnwrap(app.engine.speakerRoutingConfiguration)
        let w = try XCTUnwrap(moved.speakers[0].ways.firstIndex { $0.highPass != nil })
        var tuned = moved
        tuned.speakers[0].ways[w].trimDB = -2
        XCTAssertFalse(try app.profiles.changeGroupWiring(tuned, lowersHighPass: false), "a level stays a live edit")
        XCTAssertEqual(starts(), 0)
        moved.speakers[0].ways[w].endpoint.channelIndex = 5
        XCTAssertTrue(try app.profiles.changeGroupWiring(moved, lowersHighPass: false))
        await finished(app)
        XCTAssertEqual(app.engine.speakerRoutingConfiguration?.speakers, moved.speakers)
        XCTAssertEqual(app.stored?.speakerRouting?.speakers, moved.speakers)
        XCTAssertEqual(starts(), 1)
        // One device: every edit stays as it was.
        let single = try await self.app(.active)
        var other = try XCTUnwrap(single.engine.speakerRoutingConfiguration)
        other.speakers[0].ways[0].endpoint.channelIndex = 6
        XCTAssertFalse(try single.profiles.changeGroupWiring(other, lowersHighPass: false))
    }

    // MARK: Choosing an output (G45, Q15)

    func testTheDashboardNamesAGroupAfterItsClockLeaderAndStillFits() async throws {
        try requireGraduated(.multiDAC)
        let app = try await app(.pairGroup)
        XCTAssertEqual(app.engine.outputDisplayName, "The dac Group")
        XCTAssertEqual(app.engine.outputDevices.map(\.name), ["The dac", "The other", "The third"], "the menu lists devices")
        defer { LayoutFrameProbe.frames = nil }
        for width in [690, 1_280, 1_920] as [CGFloat] {
            LayoutFrameProbe.frames = [:]
            let page = HostedPage(
                ProductionStatusDashboardView(
                    engine: app.engine, profiles: app.profiles, navigation: ProductionNavigation(), failsafeMessage: nil,
                    resume: ResumeProcessingCoordinator(), inputPath: .tapOnly()),
                size: CGSize(width: width, height: 800))
            page.settle()
            let frames = LayoutFrameProbe.frames ?? [:]
            let card = try XCTUnwrap(frames["playback.card"])
            for name in ["output", "rate", "input", "balance", "mono"] {
                let frame = try XCTUnwrap(frames["playback.\(name)"], name)
                XCTAssertLessThanOrEqual(frame.maxX, card.maxX + 0.5, "\(name) at \(width)")
            }
        }
        try app.profiles.leaveOutputGroup(playingOn: "third")
        await finished(app)
        XCTAssertEqual(app.engine.outputDisplayName, "The third")
    }

    /// E36 S10: the protected order cannot leave a group, so while playing on the tap path the Dashboard refuses.
    func testTheDashboardRefusesToLeaveAPlayingGroupOnTheTapPath() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let app = try await app(.activeGroup, playing: true)
        app.engine.transport.macOutputHold = MacOutputHold(
            engine: app.engine, output: InertSystemOutput(), makeTap: { InertHoldingTap() }, driver: nil,
            followsMacOS: { false })
        let before = app.setup
        var said: String?
        DashboardOutputChoice.choose("third", engine: app.engine, profiles: app.profiles,
                                     finished: { said = $0 }, leaveGroup: { XCTAssertNil($0) })
        XCTAssertEqual(said, DashboardOutputChoice.groupRefusal)
        XCTAssertTrue(app.playing)
        XCTAssertEqual(app.setup, before)
    }

    func testChoosingAnOutputDuringAGroupAsksAndTheAnswerIsOneChange() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        for start in [Start.activeGroup, .pairGroup, .arrangedGroup] {
            for playing in [false, true] {
                let app = try await app(start, playing: playing)
                let starts = installStart(app)
                let before = app.setup
                XCTAssertNil(try app.profiles.chooseOutput("other"), "a device of the group")
                XCTAssertNil(try app.profiles.chooseOutput("dac"))
                XCTAssertThrowsError(try app.profiles.chooseOutput(nil))
                let question = try XCTUnwrap(try app.profiles.chooseOutput("third"))
                XCTAssertEqual(question.title, "Leave the group and play on The third?")
                XCTAssertEqual(app.setup, before, "nothing changes before the answer")
                // E36 S10: the Dashboard's picker asks the same question, playing or not, and interrupts nothing.
                var asked: OutputGroupLeave?
                DashboardOutputChoice.choose("third", engine: app.engine, profiles: app.profiles,
                                             finished: { XCTAssertNil($0) }, leaveGroup: { asked = $0 })
                XCTAssertEqual(asked?.title, question.title)
                XCTAssertEqual(app.playing, playing)
                XCTAssertEqual(app.setup, before)
                XCTAssertEqual(question.message.contains("subwoofer"), start == .arrangedGroup)
                if start == .activeGroup {
                    // Q15: the new device has no crossover, so the tweeters would get everything.
                    let stored = app.stored
                    XCTAssertThrowsError(try app.profiles.leaveOutputGroup(playingOn: "third")) {
                        guard case SpeakerSetupRefusal.crossoverLost = $0 else { return XCTFail("\($0)") }
                    }
                    XCTAssertEqual(app.setup, before)
                    XCTAssertEqual(app.stored, stored)
                    XCTAssertEqual(app.playing, playing)
                    XCTAssertEqual(starts(), 0)
                    continue
                }

                try app.profiles.leaveOutputGroup(playingOn: "third")
                await finished(app)
                XCTAssertNil(app.engine.activeOutputGroup)
                XCTAssertNil(app.stored?.storedOutputGroup)
                XCTAssertEqual(app.engine.routeConfiguration.selectedOutputUID, "third")
                XCTAssertEqual(app.stored?.associatedOutputUID, "third")
                XCTAssertTrue(app.wiring.allSatisfy { $0.deviceUID == "third" })
                XCTAssertEqual(starts(), playing ? 1 : 0)
                if start == .pairGroup { XCTAssertEqual(app.playing, playing) }
            }
        }
    }

    /// The left output moves with its cut and its protection; nothing on the new device is louder than it was.
    /// E36 G66: with the Mac kept silent the group is left behind the hold and the Mac's output goes to the chosen device.
    func testLeavingAGroupWhileTheMacIsKeptSilentMovesItsOutput() async throws {
        try requireGraduated(.multiDAC)
        for uid in ["third", "dac"] {
            let app = try await app(.pairGroup)
            installStart(app)
            let mac = try SilentMac(app.engine, playingOn: "dac", root: root)
            mac.output.current = "other"
            var failure: Error?
            await LeaveOutputGroup.leave(playingOn: uid, profiles: app.profiles) { result in
                if case .failure(let error) = result { failure = error }
            }?.value
            XCTAssertNil(failure, uid)
            XCTAssertNil(app.engine.activeOutputGroup, uid)
            XCTAssertEqual(app.engine.routeConfiguration.selectedOutputUID, uid)
            XCTAssertEqual(mac.output.current, uid)
            XCTAssertEqual(mac.output.log, ["set:\(uid)"])
            XCTAssertTrue(app.engine.isRunningSilentWhileOff, uid)
            XCTAssertFalse(mac.hold.isHolding, uid)
        }
    }

    func testLeavingAGroupWhileKeptSilentKeepsTheMacSilentWhenItsOutputWillNotMove() async throws {
        try requireGraduated(.multiDAC)
        let app = try await app(.pairGroup)
        installStart(app)
        let mac = try SilentMac(app.engine, playingOn: "dac", root: root)
        mac.output.refuseSet = true
        await LeaveOutputGroup.leave(playingOn: "third", profiles: app.profiles) { _ in }?.value
        XCTAssertNil(app.engine.activeOutputGroup, "the leave is not undone")
        XCTAssertTrue(mac.hold.isHolding)
        XCTAssertEqual(mac.hold.message, MacOutputHold.keptMessage)
        mac.hold.releaseNow()
    }

    func testALeaveThatIsRefusedWhileKeptSilentMovesNothing() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let app = try await app(.activeGroup)
        installStart(app)
        let mac = try SilentMac(app.engine, playingOn: "dac", root: root)
        var failure: Error?
        await LeaveOutputGroup.leave(playingOn: "third", profiles: app.profiles) { result in
            if case .failure(let error) = result { failure = error }
        }?.value
        XCTAssertNotNil(failure, "never without the crossover")
        XCTAssertEqual(mac.output.log, [])
        XCTAssertFalse(mac.hold.isHolding)
    }

    // MARK: A group while the Mac is kept silent (E36 G70, G71)

    private func assertKeptOnAMember(_ mac: SilentMac, _ engine: AudioIOEngine, on uid: String, line: UInt = #line) {
        XCTAssertEqual(engine.activeOutputGroup?.leaderUID, "other", line: line)
        XCTAssertEqual(mac.holds.value, 1, line: line)
        XCTAssertTrue(mac.hold.isHolding, "apps on the Mac's output are not silenced by the session", line: line)
        let leader = engine.outputDevices.first { $0.uid == "other" }?.name
        XCTAssertEqual(mac.hold.message, MacOutputHold.groupKeptMessage(leader: leader), line: line)
        XCTAssertEqual(mac.output.current, uid, "a group never moves the Mac's output", line: line)
        mac.hold.releaseNow()
    }

    // MARK: Start while the Mac is kept silent for a group (E36 G72)

    /// A group led by "other" playing after Start, kept silent with the Mac's output on `macOn` (nil: unreadable).
    private func startedWhileKept(macOn: String?, appsFollow: Duration = .zero) async throws -> (App, SilentMac) {
        try requireGraduated(.multiDAC)
        let app = try await app(.pairGroup)
        installStart(app)
        let mac = try SilentMac(app.engine, playingOn: "dac", root: root, appsFollow: appsFollow)
        await ProductionClockDoctorCard.useAsGroupLeader("other", profiles: app.profiles, engine: app.engine) { _ in }?.value
        XCTAssertEqual(mac.hold.message, MacOutputHold.groupKeptMessage(leader: name("other", app)))
        mac.output.current = macOn
        try await mac.product.startProcessing()
        XCTAssertEqual(app.engine.lifecycleState, .running)
        return (app, mac)
    }

    private func name(_ uid: String, _ app: App) -> String? { app.engine.outputDevices.first { $0.uid == uid }?.name }

    private func assertAwaiting(_ mac: SilentMac, _ app: App, leader: String, line: UInt = #line) async throws {
        try await Task.sleep(for: .milliseconds(100))  // several checks of the kept hold
        XCTAssertTrue(mac.hold.isHolding && mac.hold.isKeeping, "nothing is let out", line: line)
        let text = mac.hold.message ?? ""
        XCTAssertTrue(text.contains(name(leader, app) ?? "?") && text.contains("released by itself"), text, line: line)
    }

    private func assertReleases(_ mac: SilentMac, line: UInt = #line) async throws {
        let end = Date().addingTimeInterval(5)
        while mac.hold.isHolding, Date() < end { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(mac.hold.isHolding, line: line)
        XCTAssertNil(mac.hold.message, line: line)
    }

    /// The old leader, a device outside the group and an output that cannot be read.
    func testStartKeepsTheMacSilentUntilItPlaysToTheLeader() async throws {
        for macOn in ["dac", "third", nil] {
            let (app, mac) = try await startedWhileKept(macOn: macOn)
            try await assertAwaiting(mac, app, leader: "other")
            XCTAssertEqual(mac.output.current, macOn, "a group never moves the Mac's output")
            mac.output.current = "other"
            try await assertReleases(mac)
            XCTAssertEqual(app.engine.lifecycleState, .running)
        }
    }

    func testStartReleasesAtOnceWithTheMacOnTheLeaderOrTheDriver() async throws {
        for macOn in ["other", N60_VD_DEVICE_UID] {
            let (_, mac) = try await startedWhileKept(macOn: macOn)
            XCTAssertFalse(mac.hold.isHolding, macOn)
            XCTAssertNil(mac.hold.message, macOn)
        }
    }

    /// What the group's message asks for before Start: the setting change alone releases nothing.
    func testSettingTheMacToTheLeaderReleasesNothingUntilStart() async throws {
        try requireGraduated(.multiDAC)
        let app = try await app(.pairGroup)
        installStart(app)
        let mac = try SilentMac(app.engine, playingOn: "dac", root: root)
        await ProductionClockDoctorCard.useAsGroupLeader("other", profiles: app.profiles, engine: app.engine) { _ in }?.value
        mac.output.current = "other"
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(mac.hold.isKeeping)
        try await mac.product.startProcessing()
        XCTAssertFalse(mac.hold.isHolding)
    }

    func testTurningSilencingOffReleasesAHoldThatWaitsAfterStart() async throws {
        let (app, mac) = try await startedWhileKept(macOn: "dac")
        try await assertAwaiting(mac, app, leader: "other")
        try XCTUnwrap(mac.product.processingOffSilence).setSettingOn(false)
        try await assertReleases(mac)
        XCTAssertEqual(app.engine.lifecycleState, .running, "playback goes on")
    }

    func testQuitReleasesAHoldThatWaitsAfterStart() async throws {
        let (app, mac) = try await startedWhileKept(macOn: "dac")
        try await assertAwaiting(mac, app, leader: "other")
        mac.hold.shutdown()
        XCTAssertFalse(mac.hold.isHolding)
    }

    func testTheMacLeavingTheLeaderDuringTheAllowanceKeepsItSilent() async throws {
        let (app, mac) = try await startedWhileKept(macOn: "dac", appsFollow: .seconds(1))
        mac.output.current = "other"
        try await Task.sleep(for: .milliseconds(150))  // inside the allowance for apps to follow
        mac.output.current = "third"
        try await Task.sleep(for: .milliseconds(1500))
        try await assertAwaiting(mac, app, leader: "other")
    }

    /// A move of ours left over from a switch that was undone must not be what the wait is checked against. The flag
    /// stands in for "no group yet": the group then arrives without the protected change, which would forget the move.
    func testAnEarlierMoveOfOursDoesNotStopTheWaitFromReleasing() async throws {
        try requireGraduated(.multiDAC)
        let flags = FeatureFlags()
        defer { flags.resetOverrides() }
        let app = try await app(.pairGroup)
        installStart(app)
        let mac = try SilentMac(app.engine, playingOn: "dac", root: root)
        try await mac.product.startProcessing()
        flags.setEnabled(false, for: .multiDAC)
        XCTAssertNil(app.engine.activeOutputGroup)
        mac.output.current = "third"
        // Moved to the output in use and, its start failing, back again: the last confirmed move is to "third".
        let raised = await mac.hold.raise()
        let moved = await mac.hold.move(to: "dac")
        let movedBack = await mac.hold.moveBack()
        XCTAssertTrue(raised && moved && movedBack)
        XCTAssertEqual(mac.output.log, ["set:dac", "set:third"])
        mac.hold.keep(whileOff: false)
        flags.resetOverrides()
        await mac.hold.processingStarted()
        try await assertAwaiting(mac, app, leader: "dac")
        mac.output.current = "dac"
        try await assertReleases(mac)
    }

    func testALeaderChangedWhileTheHoldWaitsIsTheOneWaitedFor() async throws {
        let (app, mac) = try await startedWhileKept(macOn: "third")
        await ProductionClockDoctorCard.useAsGroupLeader("dac", profiles: app.profiles, engine: app.engine) { _ in }?.value
        await finished(app)
        XCTAssertEqual(app.engine.activeOutputGroup?.leaderUID, "dac")
        try await assertAwaiting(mac, app, leader: "dac")
        mac.output.current = "other"  // the old leader is no longer enough
        try await assertAwaiting(mac, app, leader: "dac")
        mac.output.current = "dac"
        try await assertReleases(mac)
    }

    func testAGroupLeftWhileTheHoldWaitsStillWaitsForTheMac() async throws {
        let (app, mac) = try await startedWhileKept(macOn: "dac")
        await LeaveOutputGroup.leave(playingOn: "third", profiles: app.profiles) { _ in }?.value
        await finished(app)
        XCTAssertNil(app.engine.activeOutputGroup)
        XCTAssertTrue(mac.hold.isHolding, "the Mac is not on the output in use")
        XCTAssertNotNil(mac.hold.message)
        mac.output.current = "third"
        try await assertReleases(mac)
    }

    private func routedPage(_ app: App, task: @escaping (Task<Void, Never>?) -> Void) -> OutputRoutingPageModel {
        let (profiles, engine) = (app.profiles, app.engine)
        let model = OutputRoutingPageModel(
            load: { profiles.selectedOutputSetupDocument() }, store: { try profiles.replaceSelectedOutputSetupDocument($0) },
            behindHold: { task(ProductionOutputRoutingHost.behindHold($0, engine: engine, change: $1, finished: $2)) })
        model.reload(devices: engine.outputDevices)
        return model
    }

    /// The Mac on the old leader, on the new one and outside the group.
    func testARoutingPageLeaderChangeReleasesOnlyWithTheMacOnTheNewLeader() async throws {
        try requireGraduated(.multiDAC)
        for macOn in ["dac", "other", "third"] {
            let app = try await app(.pairGroup)
            installStart(app)
            let mac = try SilentMac(app.engine, playingOn: "dac", root: root)
            mac.output.current = macOn
            var task: Task<Void, Never>?
            let model = routedPage(app) { task = $0 }
            model.setLeader("other")
            await task?.value
            XCTAssertNil(model.errorText, macOn)
            XCTAssertEqual(mac.output.log, [], macOn)
            if macOn == "other" {
                XCTAssertEqual(mac.holds.value, 1)
                XCTAssertFalse(mac.hold.isHolding)
                XCTAssertNil(mac.hold.message)
                XCTAssertTrue(app.engine.isRunningSilentWhileOff)
            } else {
                assertKeptOnAMember(mac, app.engine, on: macOn)
            }
        }
    }

    func testTheClockDoctorsGroupLeaderIsChangedBehindTheHold() async throws {
        try requireGraduated(.multiDAC)
        let app = try await app(.pairGroup)
        installStart(app)
        let mac = try SilentMac(app.engine, playingOn: "dac", root: root)
        var failure: Error?
        await ProductionClockDoctorCard.useAsGroupLeader("other", profiles: app.profiles, engine: app.engine) { result in
            if case .failure(let error) = result { failure = error }
        }?.value
        XCTAssertNil(failure)
        assertKeptOnAMember(mac, app.engine, on: "dac")
    }

    func testAnUndoOfTheLeaderOnTheSpeakersPageRunsBehindTheHold() async throws {
        try requireGraduated(.multiDAC)
        let app = try await app(.pairGroup, playing: false)
        installStart(app)
        let before = SpeakersPageEditState.current(engine: app.engine, profiles: app.profiles)
        try app.profiles.makeGroupLeader("other")
        await finished(app)
        let after = SpeakersPageEditState.current(engine: app.engine, profiles: app.profiles)
        try await SpeakersPageEditState.commit(before, engine: app.engine, profiles: app.profiles)
        try app.engine.start()
        let mac = try SilentMac(app.engine, playingOn: "dac", root: root)
        try await SpeakersPageEditState.commit(after, engine: app.engine, profiles: app.profiles)
        assertKeptOnAMember(mac, app.engine, on: "dac")
    }

    func testLeavingAGroupKeepsTheLevelsAndTheProtection() async throws {
        try requireGraduated(.multiDAC)
        let app = try await app(.pairGroup)
        installStart(app)
        try app.profiles.leaveOutputGroup(playingOn: "third")
        await finished(app)
        let ways = try XCTUnwrap(app.engine.speakerRoutingConfiguration).speakers.flatMap(\.ways)
        XCTAssertEqual(ways.map(\.trimDB), [-4, -7])
        XCTAssertEqual(ways.map(\.endpoint), [Self.ep("third", 0), Self.ep("third", 1)])
        XCTAssertTrue(ways.allSatisfy { $0.limiter == Self.guardLimiter && $0.powerLimit == Self.guardPower })

        let arranged = try await self.app(.arrangedGroup, playing: false)
        var aligned = try XCTUnwrap(arranged.engine.speakerRoutingConfiguration)
        aligned.speakers[0].ways[0].delayMilliseconds = 1.5
        try arranged.profiles.replaceSelectedSystemSpeakerRouting(aligned)
        await finished(arranged)
        let note = try XCTUnwrap(try arranged.profiles.leaveOutputGroup(playingOn: "third"))
        XCTAssertTrue(note.contains(OutputProgramRole.frontLeft.displayName), note)
        let feeds = try XCTUnwrap(arranged.stored?.systemArrangement)
        XCTAssertNil(arranged.stored?.storedOutputGroup)
        XCTAssertEqual(feeds.outputs.deviceUID, "third")
        let profile = arranged.engine.outputDeviceProfileConfiguration
        let trims = profile?.enabled == true ? profile?.speakerAssignments.map { $0.calibration?.trimDB ?? 0 }
            : [feeds.stereoAlignment?.left.trimDB ?? 0, feeds.stereoAlignment?.right.trimDB ?? 0]
        XCTAssertEqual(trims, [-3, -5])
        XCTAssertNil(arranged.engine.speakerRoutingConfiguration, "nothing to protect: a plain pair")

        // The same with a limiter on one speaker: the new device gets a routing, because only that can hold it.
        for playing in [false, true] {
            let app = try await self.app(.arrangedGroup, playing: playing)
            installStart(app)
            try await protect(app, speaker: 0)
            try app.profiles.leaveOutputGroup(playingOn: "third")
            await finished(app)
            let ways = try XCTUnwrap(app.stored?.speakerRouting).speakers.flatMap(\.ways)
            XCTAssertEqual(ways, app.engine.speakerRoutingConfiguration?.speakers.flatMap(\.ways))
            XCTAssertEqual(ways.map(\.endpoint), [Self.ep("third", 0), Self.ep("third", 1)])
            XCTAssertEqual(ways.map(\.trimDB), [-3, -5])
            XCTAssertEqual(ways.map(\.limiter), [Self.guardLimiter, nil])
            XCTAssertEqual(ways.map(\.powerLimit), [Self.guardPower, nil])
            XCTAssertNil(app.stored?.storedOutputGroup)
            XCTAssertEqual(app.engine.bassManagementConfiguration.enabled, false)
            XCTAssertEqual(app.playing, playing)
        }
    }

    private func protect(_ app: App, speaker: Int) async throws {
        var routing = try XCTUnwrap(app.engine.speakerRoutingConfiguration)
        routing.speakers[speaker].ways[0].limiter = Self.guardLimiter
        routing.speakers[speaker].ways[0].powerLimit = Self.guardPower
        var state = SpeakerSetupState()
        state.routing = .captured(routing)
        let done = await app.profiles.commit(state)
        XCTAssertEqual(done.outcome, .committed)
    }

    /// Speakers that need a device profile cannot hold a limiter, so a protected one is refused on a new device as well.
    func testSpeakersThatCannotHoldALimiterAreRefusedOnANewDevice() async throws {
        try requireGraduated(.multiDAC)
        let app = try await app(.arrangedGroup)
        try await protect(app, speaker: 1)
        let base = app.profiles.captureSystemState()
        let wanted = SystemSetupArrangementPlanner.arrangement(
            deviceUID: "third", detectedChannelCount: 8, channelsInUse: 3,
            choices: SystemSetupSpeakerChoices(bass: .dspToSubOutputs, subwooferCount: 1), keeping: nil)
        XCTAssertThrowsError(try SpeakerSetupTargets.speakers(
            wanted, base: base, topologyPreset: .current(from: base), chosenOutput: "third", engine: app.engine,
            profiles: app.profiles)) {
                XCTAssertTrue($0.localizedDescription.contains("Output 2 of The dac plays with its own limiter"), "\($0)")
            }
    }

    /// Full setup's Next onto one device: the same rule as the Dashboard's question.
    func testFullSetupDoesNotLeaveAGroupWithoutItsCrossover() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let app = try await app(.activeGroup)
        let base = app.profiles.captureSystemState()
        for uid in ["dac", "third"] {
            let wanted = SystemSetupArrangementPlanner.arrangement(
                deviceUID: uid, detectedChannelCount: 8, channelsInUse: 2, choices: SystemSetupSpeakerChoices(), keeping: nil)
            XCTAssertThrowsError(try SpeakerSetupTargets.speakers(
                wanted, base: base, topologyPreset: .current(from: base), chosenOutput: uid, engine: app.engine,
                profiles: app.profiles), uid) {
                    guard case SpeakerSetupRefusal.crossoverLost = $0 else { return XCTFail("\($0)") }
                }
        }
    }

    /// The routing from before the run counts only when it is on, and has a high-pass when the group's has one.
    func testAnEarlierRoutingThatDoesNotFilterDoesNotLetAGroupGo() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let app = try await app(.activeGroup)
        let base = app.profiles.captureSystemState()
        let wanted = SystemSetupArrangementPlanner.arrangement(
            deviceUID: "dac", detectedChannelCount: 8, channelsInUse: 2, choices: SystemSetupSpeakerChoices(), keeping: nil)
        let filter = CrossoverCore.FilterSpec(family: .linkwitzRiley, order: 4, cornerHz: 2_000)
        var filtered = SpeakerSetupTargets.pair(on: "dac")
        for s in filtered.speakers.indices { filtered.speakers[s].ways[0].highPass = filter }
        var off = filtered
        off.enabled = false
        var lowPassOnly = SpeakerSetupTargets.pair(on: "dac")
        for s in lowPassOnly.speakers.indices { lowPassOnly.speakers[s].ways[0].lowPass = filter }
        for (name, routing, isKept) in [("on", filtered, true), ("off", off, false), ("low-pass", lowPassOnly, false)] {
            var earlier = SpeakerSetupState()
            earlier.routing = .captured(routing)
            func next() throws -> SpeakerSetupTargets.Speakers {
                try SpeakerSetupTargets.speakers(
                    wanted, base: base, topologyPreset: .current(from: base), chosenOutput: "dac", earlier: earlier,
                    engine: app.engine, profiles: app.profiles)
            }
            if isKept {
                let kept = try XCTUnwrap(try next().target.routing.value ?? nil, name)
                XCTAssertTrue(kept.speakers.allSatisfy { $0.ways[0].highPass != nil }, name)
            } else {
                XCTAssertThrowsError(try next(), name) {
                    guard case SpeakerSetupRefusal.crossoverLost = $0 else { return XCTFail("\(name): \($0)") }
                }
            }
        }
    }

    /// Another page moves the leader and the undo puts it back: the next speaker edit still belongs to the whole group.
    func testAnEditAfterAnUndoOfTheLeaderKeepsTheGroup() async throws {
        try requireGraduated(.multiDAC)
        for refreshed in [true, false] {
            let app = try await app(.arrangedGroup, playing: false)
            let editor = SpeakersArrangementEditorModel(engine: app.engine, profiles: app.profiles)
            let before = SpeakersPageEditState.current(engine: app.engine, profiles: app.profiles)
            try app.profiles.makeGroupLeader("other")
            editor.setupChanged(app.profiles.setupChangeStatus)
            XCTAssertEqual(editor.arrangement?.outputs.group.leaderUID, "other")
            let revision = app.profiles.setupChangeStatus.revision
            try await SpeakersPageEditState.commit(before, engine: app.engine, profiles: app.profiles)
            XCTAssertEqual(app.profiles.setupChangeStatus, SetupChangeStatus(revision: revision + 1))
            if refreshed {
                editor.setupChanged(app.profiles.setupChangeStatus)
                XCTAssertEqual(editor.arrangement, app.stored?.systemArrangement)
            }
            editor.chooseSubwooferCount(2)
            XCTAssertNil(editor.message)
            XCTAssertEqual(app.engine.activeOutputGroup?.deviceUIDs, ["dac", "other"])
            XCTAssertEqual(app.stored?.storedOutputGroup?.leaderUID, "dac")
            XCTAssertEqual(app.stored?.systemArrangement?.subwooferCount, 2)
        }
    }

    func testALeaveWhoseStartFailsKeepsTheGroupPlaying() async throws {
        try requireGraduated(.multiDAC)
        let app = try await app(.pairGroup)
        installStart(app, failing: 1)
        let before = app.setup, stored = app.stored
        try app.profiles.leaveOutputGroup(playingOn: "third")
        await finished(app)
        XCTAssertEqual(app.setup, before)
        XCTAssertEqual(app.stored, stored)
        XCTAssertTrue(app.playing)
        XCTAssertEqual(app.profiles.setupChangeStatus.failure, "injected")
        XCTAssertThrowsError(try app.profiles.leaveOutputGroup(playingOn: "gone"))
        XCTAssertEqual(app.setup, before)
    }

    func testChoosingAnOutputWithoutAGroupIsAPlainSelection() async throws {
        let app = try launch()
        let before = app.stored
        XCTAssertNil(try app.profiles.chooseOutput("other"))
        XCTAssertEqual(app.engine.routeConfiguration.selectedOutputUID, "other")
        XCTAssertEqual(app.stored, before)
        XCTAssertNil(try app.profiles.chooseOutput(nil))
        XCTAssertNil(app.engine.routeConfiguration.selectedOutputUID)
    }

    func testTheClockDoctorMovesTheLeaderOfTheGroup() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        for start in [Start.activeGroup, .arrangedGroup] {
            let app = try await app(start)
            installStart(app)
            let wiring = app.wiring
            try app.profiles.makeGroupLeader("other")
            await finished(app)
            XCTAssertEqual(app.engine.activeOutputGroup?.leaderUID, "other")
            XCTAssertEqual(app.stored?.storedOutputGroup?.leaderUID, "other")
            XCTAssertEqual(app.engine.routeConfiguration.selectedOutputUID, "other")
            XCTAssertEqual(app.wiring, wiring)
            XCTAssertTrue(app.playing)
            XCTAssertThrowsError(try app.profiles.makeGroupLeader("third"))
        }
    }

    // MARK: The crossover gap (G95)

    /// Two systems with a crossover, one on each device; the first is loaded and plays.
    private func followed() async throws -> (App, UUID) {
        let app = try await app(.active, playing: false)
        let first = try XCTUnwrap(app.profiles.selectedSystemProfileID)
        _ = app.profiles.saveCurrentSystemProfile(named: "Second")
        let second = try XCTUnwrap(app.profiles.selectedSystemProfileID)
        var routing = Self.twoWay()
        for s in routing.speakers.indices {
            for w in routing.speakers[s].ways.indices { routing.speakers[s].ways[w].endpoint.deviceUID = "other" }
        }
        var state = SpeakerSetupState()
        state.selectedOutputUID = .captured("other")
        state.associatedOutputUID = .captured("other")
        state.routing = .captured(routing)
        let made = await app.profiles.commit(state)
        XCTAssertEqual(made.outcome, .committed)
        XCTAssertEqual(app.profiles.selectSystemProfile(first), .applied)
        XCTAssertEqual(app.engine.routeConfiguration.selectedOutputUID, "dac")
        try app.engine.start()
        return (app, second)
    }

    func testFollowKeepsACrossoverOutputMutedUntilPlaybackStartsAgain() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        var mutedMeanwhile: Set<AudioDeviceID> = []
        let (app, second) = try await followed()
        try app.engine.switchFollowedOutput(to: "other", resume: true) {
            mutedMeanwhile = app.volume.muted
            try app.profiles.applyBoundSystem(second)
        }
        XCTAssertEqual(mutedMeanwhile, [70])
        XCTAssertTrue(app.playing)
        XCTAssertTrue(app.wiring.allSatisfy { $0.deviceUID == "other" })
        XCTAssertTrue(app.volume.muted.isEmpty)

        let failing = try await self.app(.active)
        XCTAssertThrowsError(try failing.engine.switchFollowedOutput(to: "other", resume: true) { throw Injected() })
        XCTAssertTrue(failing.volume.muted.isEmpty, "a switch that gives up leaves nothing muted")

        let paused = try await self.app(.active)
        try paused.engine.switchFollowedOutput(to: "other", resume: false) { mutedMeanwhile = paused.volume.muted }
        XCTAssertEqual(mutedMeanwhile, [], "paused is a Stop")
    }

    func testTheStartOffsetStopSaysThatTheCrossoverIsOut() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let active = try await app(.activeGroup)
        XCTAssertEqual(
            active.engine.crossoverExposureWarning?.contains("The dac"), true, "the outputs behind a crossover are named")
        let pair = try await app(.pairGroup)
        XCTAssertNil(pair.engine.crossoverExposureWarning)
    }

    // MARK: Sample formats and screen fit

    func testEachDeviceOfTheGroupHasItsOwnFormatMenuAndThePageFits() async throws {
        try requireGraduated(.autoDither)
        let app = try await app(.activeGroup, playing: false)
        let model = page(app)
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            let formats = Formats()
            let hosted = HostedPage(ProductionOutputRoutingPage(
                model: model, devices: app.engine.outputDevices, engine: app.engine, formatControl: formats), size: size)
            XCTAssertEqual(formats.asked, [70, 71], "the devices of the group and no other")
            var frames: [CGRect] = []
            func walk(_ view: NSView) {
                let frame = view.convert(view.bounds, to: hosted.hosting)
                if frame.width > 0, frame.height > 0 { frames.append(frame) }
                view.subviews.forEach(walk)
            }
            walk(hosted.hosting)
            XCTAssertLessThanOrEqual(frames.map(\.maxX).max() ?? 0, size.width + 0.5)
            XCTAssertGreaterThanOrEqual(frames.map(\.minX).min() ?? 0, -0.5)
        }
        let formats = Formats()
        let selected = HostedPage(OutputFormatPicker(engine: app.engine, control: formats))
        XCTAssertEqual(formats.asked, [70], "the menu without a device, as with the flag off, is the selected output's")
        withExtendedLifetime(selected) {}
    }

    /// E39 S8: with the Dashboard's menu gone, one DAC still has its sample formats on Output Routing.
    func testOneDeviceHasItsFormatMenuOnOutputRouting() async throws {
        try requireGraduated(.autoDither, .multiDAC)
        let app = try await app(.active, playing: false)
        let formats = Formats()
        let hosted = HostedPage(ProductionOutputRoutingPage(
            model: page(app), devices: app.engine.outputDevices, engine: app.engine, formatControl: formats),
            size: CGSize(width: 1_280, height: 800))
        XCTAssertEqual(formats.asked, [70])
        withExtendedLifetime(hosted) {}
    }

    /// E39 S8: one DAC with no speaker setup of any kind, as a new user has it.
    func testAPlainSingleDeviceHasItsFormatMenuOnOutputRouting() async throws {
        try requireGraduated(.autoDither, .multiDAC)
        let app = try launch(["dac"])
        let model = page(app)
        let formats = Formats()
        let hosted = HostedPage(ProductionOutputRoutingPage(
            model: model, devices: app.engine.outputDevices, engine: app.engine, formatControl: formats),
            size: CGSize(width: 1_280, height: 800))
        XCTAssertEqual(model.deviceRows.map(\.uid), ["dac"])
        XCTAssertEqual(formats.asked, [70])
        withExtendedLifetime(hosted) {}
    }

    /// E39 S8: a stored arrangement on one DAC and another one picked: the device in use is not in the group, and it
    /// still has its format menu. A device that is neither has none.
    func testTheDeviceInUseHasAFormatMenuWhenTheArrangementListsAnother() async throws {
        try requireGraduated(.autoDither, .multiDAC)
        let app = try launch()
        try app.engine.selectOutput(uid: "other")
        var arrangement = Self.subOnSecond()
        arrangement.outputs = SystemOutputs(group: Self.group(["dac"]))
        arrangement.subwooferCount = 0
        arrangement.subOutputs = []
        var state = PlaybackSystemState()
        state.associatedOutputUID = "other"
        state.systemArrangement = arrangement
        let model = OutputRoutingPageModel(load: { OutputSetupDocument(state: state) }, store: { _ in })
        let formats = Formats()
        let hosted = HostedPage(ProductionOutputRoutingPage(
            model: model, devices: app.engine.outputDevices, engine: app.engine, formatControl: formats),
            size: CGSize(width: 1_280, height: 800))
        XCTAssertEqual(model.deviceRows.first { $0.uid == "other" }?.inGroup, false)
        XCTAssertEqual(formats.asked, [70, 71])
        withExtendedLifetime(hosted) {}
    }

    func testThePlaybackRowFitsWithAGroupAsTheOutput() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let app = try await app(.activeGroup)
        for width in [1_280.0, 1_920] {
            let hosted = HostedPage(
                ProductionPlaybackControlsRow(engine: app.engine, inputPath: .tapOnly(), profiles: app.profiles), size: CGSize(width: width, height: 400))
            func widest(_ view: NSView) -> CGFloat {
                ([view.convert(view.bounds, to: hosted.hosting).maxX] + view.subviews.map(widest)).max() ?? 0
            }
            XCTAssertLessThanOrEqual(widest(hosted.hosting), width + 0.5)
        }
    }
}
