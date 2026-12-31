import CoreAudio
import XCTest
@testable import NotchSixty

/// E39 S6g: Full setup changes the speakers as one complete change. The production flow model, engine, profile controller
/// and files; only the devices and the routed session's Core Audio are fakes. A failure is injected at every write of Next
/// and Cancel, and the files are copied at every write and started again, as after a force-quit: the end is the whole
/// earlier or the whole new setup, and Cancel then always leads back to the earlier one.
@MainActor
final class E39SetupChangeFlowTests: XCTestCase {
    private nonisolated static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private static let newCrossoverHz = 110.0
    private let flags = FeatureFlags()
    private var root: URL!
    private var engines: [AudioIOEngine] = []

    override func setUp() async throws {
        flags.setEnabled(true, for: .multiDAC)
        root = FileManager.default.temporaryDirectory.appendingPathComponent("NotchSixty-E39S6g-\(UUID().uuidString)")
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

    private struct UnroutedBuild: Error {}
    private struct Injected: LocalizedError { var errorDescription: String? { "injected" } }

    /// The routing of every session that was built.
    private final class Builds { var routings: [SpeakerRoutingConfiguration?] = [] }

    /// One launch of the app with its setup window.
    private struct App {
        let engine: AudioIOEngine
        let profiles: ProductProfileController
        let builds: Builds
        let model: SystemSetupFlowModel
        let catalog: Catalog
        let directory: URL
        var sessionFiles: [String] {
            let files = (try? FileManager.default.contentsOfDirectory(atPath: directory.appendingPathComponent("sessions").path)) ?? []
            return files.filter { $0.hasPrefix("session-") }
        }
    }

    private func launch(_ directory: URL? = nil, rate: Double = 48_000, devices: [String] = ["dac", "other", "third"]) throws -> App {
        let directory = directory ?? root.appendingPathComponent("app")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let ranges = [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)]
        let catalog = Catalog(devices.enumerated().map { index, uid in
            AudioOutputDevice(
                deviceID: UInt32(70 + index), uid: uid, name: uid, nominalSampleRate: rate,
                availableSampleRateRanges: ranges, outputChannelCount: 8)
        })
        let engine = AudioIOEngine(
            deviceCatalog: catalog, initialRouteConfiguration: AudioRouteConfiguration(selectedOutputUID: devices[0]),
            eventMonitor: Monitor(), masterVolumeController: Volume(), outputBufferSizeController: Buffers())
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
        let profiles = ProductProfileController(engine: engine, storageURL: directory.appendingPathComponent("profiles.json"))
        profiles.restoreSelectedLayers()
        XCTAssertNil(profiles.lastErrorDescription)
        XCTAssertNil(profiles.storedCrossoverBlock)
        return App(engine: engine, profiles: profiles, builds: builds, model: window(engine, profiles, directory), catalog: catalog,
                   directory: directory)
    }

    private func window(_ engine: AudioIOEngine, _ profiles: ProductProfileController, _ directory: URL) -> SystemSetupFlowModel {
        let microphone = RoomCorrectionCalibrationController(
            engine: engine, inputCatalog: OfflineInputCatalog(devices: []), permissionClient: OfflinePermission(status: .authorized))
        let calibration = MultichannelCalibrationController(
            engine: engine, profiles: profiles, microphone: microphone,
            store: MultichannelCalibrationCampaignStore(rootDirectory: directory.appendingPathComponent("campaigns")))
        return SystemSetupFlowModel(
            engine: engine, profiles: profiles, microphone: microphone, calibration: calibration,
            sessions: SystemSetupSessionStore(directory: directory.appendingPathComponent("sessions")),
            roomProjectsDirectory: directory.appendingPathComponent("RoomCorrection"),
            abxDirectory: directory.appendingPathComponent("ABX"), abxSwitchHold: 0)
    }

    // MARK: Setups

    private static func ep(_ uid: String, _ channel: UInt32) -> PhysicalOutputEndpoint {
        PhysicalOutputEndpoint(deviceUID: uid, channelIndex: channel)
    }

    private static func twoWay(tweetersOn uid: String = "dac", crossover: Double = 2_000) -> SpeakerRoutingConfiguration {
        var routing = SpeakerRoutingTemplate.twoWay.build(
            mains: [.init(lane: 0, name: "Left", endpoints: [ep("dac", 0), ep("dac", 1)]),
                    .init(lane: 1, name: "Right", endpoints: [ep("dac", 2), ep("dac", 3)])],
            crossoverHz: [crossover])!
        for s in routing.speakers.indices {
            for w in routing.speakers[s].ways.indices where routing.speakers[s].ways[w].highPass != nil {
                routing.speakers[s].ways[w].endpoint.deviceUID = uid
            }
        }
        return routing
    }

    private static func group(_ uids: [String]) -> OutputGroup {
        OutputGroup(
            members: uids.map { OutputGroupMember(deviceUID: $0, detectedChannelCount: 8, channelsInUse: 2) }, leaderUID: uids[0])
    }

    /// Left and right on the first device, a subwoofer on the second (a group) or on the first.
    private static func arrangement(_ uids: [String]) -> SystemArrangement {
        var made = SystemArrangement(
            outputs: SystemOutputs(deviceUID: uids[0], detectedChannelCount: 8, channelsInUse: 3),
            speakers: [ArrangedSpeaker(role: .frontLeft, feed: .direct(ep(uids[0], 0))),
                       ArrangedSpeaker(role: .frontRight, feed: .direct(ep(uids[0], 1)))])
        if uids.count > 1 { made.outputs = SystemOutputs(group: group(uids)) }
        made.bass = .dspToSubOutputs
        made.subwooferCount = 1
        made.subOutputs = [uids.count > 1 ? ep(uids[1], 0) : ep(uids[0], 2)]
        return made
    }

    private enum Start: CaseIterable {
        /// One device with a subwoofer: an output device profile, no speaker routing.
        case stereoSub
        /// Two devices, with trims and delays someone measured.
        case tunedGroup
        /// One device with a two-way crossover.
        case twoWay
    }

    private static let starts: [Start] = [.stereoSub, .tunedGroup]

    private func prepare(_ start: Start, _ app: App) async throws {
        switch start {
        case .stereoSub, .tunedGroup:
            let base = app.profiles.captureSystemState()
            var preset = SystemSetupTopologyPreset.current(from: base)
            preset.crossoverHz = 95
            try SystemArrangementApplier.apply(
                Self.arrangement(start == .stereoSub ? ["dac"] : ["dac", "other"]), base: base, topologyPreset: preset,
                profiles: app.profiles, engine: app.engine)
            guard start == .tunedGroup else { return }
            var routing = try XCTUnwrap(app.engine.speakerRoutingConfiguration)
            routing.speakers[1].ways[0].trimDB = -2.5
            routing.speakers[1].ways[0].delayMilliseconds = 1.25
            routing.speakers[2].ways[0].trimDB = -7
            let tuned = await app.profiles.commit({ var state = SpeakerSetupState(); state.routing = .captured(routing); return state }())
            XCTAssertEqual(tuned.outcome, .committed)
        case .twoWay:
            try app.profiles.replaceSelectedSystemSpeakerRouting(Self.twoWay())
        }
    }

    private enum Choice: CaseIterable {
        /// Two devices, the subwoofer on the second one's second channel.
        case group
        /// Two devices, the subwoofer on the second one's first channel, as `tunedGroup` has it: only the crossover changes.
        case sameOutputs
        /// The other device leads and plays the speakers.
        case otherLeader
        /// Only the first device, with a subwoofer.
        case oneDevice
    }

    /// A group's routing is compiled anew at each Next, with new ids for its speakers; everything else is compared.
    private static func wiring(_ routing: SpeakerRoutingConfiguration?) -> SpeakerRoutingConfiguration? {
        var routing = routing
        let none = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
        for s in (routing?.speakers ?? []).indices {
            routing?.speakers[s].id = none
            for w in (routing?.speakers[s].ways ?? []).indices { routing?.speakers[s].ways[w].id = none }
        }
        return routing
    }

    private static func sameButIDs(_ setup: SpeakerSetupState) -> SpeakerSetupState {
        var setup = setup
        setup.routing = .captured(wiring(setup.routing.value ?? nil))
        return setup
    }

    /// The setup in use and the one in the file, as the user would find them.
    private struct Seen: Equatable {
        var setup: SpeakerSetupState
        var stored: PlaybackSystemState?
        var published: OutputGroup?
    }

    private func seen(_ app: App) -> Seen {
        Seen(setup: .capture(engine: app.engine, profiles: app.profiles), stored: app.profiles.selectedSystemProfile?.state,
             published: app.engine.activeOutputGroup)
    }

    /// The Output and Speakers steps up to the last Next. Nothing of it may change the setup.
    private func choose(_ choice: Choice, _ app: App, _ label: String) {
        let model = app.model, before = seen(app)
        model.begin(preset: .full)
        XCTAssertEqual(model.step, .output, "\(label): \(model.message ?? "")")
        model.chooseOutput(uid: "dac")
        let others = (model.outputGroup?.deviceUIDs ?? []).filter { $0 != "dac" }
        if choice == .oneDevice {
            others.forEach { model.removeOutputDevice(uid: $0) }
            model.chooseChannelCount(3)
        } else {
            if others.isEmpty { model.addOutputDevice(uid: "other") }
            if choice == .otherLeader { model.setOutputLeader(uid: "other") }
        }
        model.next()
        XCTAssertEqual(model.step, .topology, "\(label): \(model.message ?? "")")
        model.chooseBass(.dspToSubOutputs)
        if choice == .group {
            model.chooseSubOutput(index: 0, endpoint: Self.ep("other", 1))
            XCTAssertEqual(model.choices.arrangement?.subOutputs, [Self.ep("other", 1)], label)
        }
        if choice == .sameOutputs { model.chooseSubOutput(index: 0, endpoint: Self.ep("other", 0)) }
        model.topologyPreset.crossoverHz = Self.newCrossoverHz
        XCTAssertEqual(seen(app), before, "\(label): a choice changes nothing")
    }

    private func assertChosen(_ choice: Choice, _ app: App, _ label: String) {
        let now = seen(app), leader = choice == .otherLeader ? "other" : "dac"
        XCTAssertEqual(now.setup.selectedOutputUID.value ?? nil, leader, label)
        XCTAssertEqual(now.stored?.associatedOutputUID, leader, label)
        XCTAssertEqual(now.setup.bass.value?.frequencyHz, Self.newCrossoverHz, label)
        XCTAssertEqual(now.stored?.bassManagement, now.setup.bass.value, label)
        XCTAssertEqual(now.stored?.speakerRouting, now.setup.routing.value ?? nil, label)
        XCTAssertEqual(now.stored?.systemArrangement, now.setup.arrangement.value ?? nil, label)
        if choice == .oneDevice {
            XCTAssertNil(now.published, "\(label): the engine has left the group")
            XCTAssertNil(now.setup.routing.value ?? nil, label)
            XCTAssertNotNil(now.setup.outputDeviceProfile.value ?? nil, label)
        } else {
            XCTAssertEqual(now.published?.leaderUID, leader, label)
            XCTAssertEqual(now.published.map { Set($0.deviceUIDs) }, ["dac", "other"], label)
            XCTAssertEqual(SpeakerSetupState.subLaneCount(now.setup.routing.value ?? nil), 1, label)
        }
    }

    private func wait(_ label: String, seconds: Double = 30, line: UInt = #line, until done: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !done(), Date() < end { try? await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(done(), "\(label): not reached in \(seconds) s", line: line)
    }

    private func settled(_ app: App, _ label: String) async {
        await wait("\(label): settled") { !app.model.isChangingSetup && !app.model.isLeaving }
    }

    private func reset() throws { try? FileManager.default.removeItem(at: root.appendingPathComponent("app")) }

    // MARK: Next and Cancel, the Mac kept silent (E36 G67)

    func testNextAndCancelWhileTheMacIsKeptSilentAreMadeBehindTheHoldingTap() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        for start in [Start.tunedGroup, .twoWay] {
            try reset()
            let app = try launch()
            try await prepare(start, app)
            try app.engine.start()
            let before = seen(app)
            let mac = try SilentMac(app.engine, playingOn: "dac", root: root)
            let model = app.model
            // Two devices with the other one leading, so the selected output changes; every build stays routed.
            choose(.otherLeader, app, "kept silent")
            XCTAssertEqual(mac.holds.value, 0, "a choice holds nothing")

            model.next()
            if start == .twoWay {  // the crossover left behind is asked about before anything is held
                XCTAssertEqual(mac.holds.value, 0)
                model.confirmLowering()
            }
            XCTAssertTrue(model.isChangingSetup, "the change waits for the hold")
            await settled(app, "Next")
            await mac.settled(app.engine)
            XCTAssertEqual(model.step, .microphone, model.message ?? "")
            XCTAssertEqual(app.engine.routeConfiguration.selectedOutputUID, "other")
            XCTAssertEqual(mac.holds.value, 1)
            XCTAssertEqual(mac.output.log, [], "the Mac's output is never moved for a DAC group")
            XCTAssertTrue(app.engine.isRunningSilentWhileOff)
            XCTAssertTrue(mac.hold.isKeeping, "G70: the Mac plays to a member that is not the leader")

            // The Mac was left elsewhere: going back to one device brings it there. Back to the group, whose leader it
            // is not on, keeps it silent (G70).
            mac.output.current = "other"
            model.cancel()
            await settled(app, "Cancel")
            await mac.settled(app.engine)
            XCTAssertNil(model.restoreFailure)
            XCTAssertEqual(app.engine.routeConfiguration.selectedOutputUID, "dac")
            XCTAssertEqual(mac.holds.value, 1, "the kept hold is used again")
            XCTAssertEqual(mac.output.log, start == .twoWay ? ["set:dac"] : [])
            XCTAssertEqual(seen(app).setup, before.setup, "\(start)")
            XCTAssertTrue(app.engine.isRunningSilentWhileOff)
            XCTAssertEqual(mac.hold.isKeeping, start == .tunedGroup, "\(start)")
            mac.hold.releaseNow()
            XCTAssertEqual(app.sessionFiles, [])
        }
    }

    // MARK: Next and Cancel, stopped

    func testNextUsesTheWholeNewSetupAndCancelPutsTheWholeEarlierOneBackAtEveryRate() async throws {
        try requireGraduated(.multiDAC)
        for rate in Self.rates {
            for start in Self.starts {
                for choice in Choice.allCases {
                    try reset()
                    let label = "\(rate) Hz, \(start) to \(choice)"
                    let app = try launch(rate: rate)
                    try await prepare(start, app)
                    let before = seen(app)
                    choose(choice, app, label)
                    app.model.next()
                    XCTAssertEqual(app.model.step, .microphone, "\(label): \(app.model.message ?? "")")
                    assertChosen(choice, app, label)
                    let after = seen(app)
                    XCTAssertEqual(seen(try launch(rate: rate)), after, "\(label): a relaunch has the new setup")

                    app.model.cancel()
                    XCTAssertFalse(app.model.isLeaving, "\(label): nothing plays, so it is done at once")
                    XCTAssertNil(app.model.restoreFailure, label)
                    XCTAssertEqual(seen(app).setup, before.setup, label)
                    XCTAssertEqual(seen(app).published, before.published, label)
                    XCTAssertEqual(seen(app).stored, before.stored, "\(label): also the stored setup")
                    XCTAssertEqual(app.sessionFiles, [], label)
                    XCTAssertEqual(seen(try launch(rate: rate)).setup, before.setup, label)
                }
            }
        }
    }

    private func trims(_ routing: SpeakerRoutingConfiguration?) -> [Double] { routing?.speakers.flatMap { $0.ways.map(\.trimDB) } ?? [] }

    /// A compiled group routing has no trims. Next keeps the ones in use: at once while playing, and nothing gets louder on an
    /// output that was not measured.
    func testNextOnATunedGroupKeepsItsTrimsAndNeverGetsLouder() async throws {
        try requireGraduated(.multiDAC)
        for playing in [false, true] {
            for moves in [false, true] {
                for subTrim in [-7.0, 3.0] {
                    try reset()
                    let label = "playing \(playing), subwoofer moves \(moves), its trim \(subTrim)"
                    let app = try launch()
                    try await prepare(.tunedGroup, app)
                    var tuned = try XCTUnwrap(app.engine.speakerRoutingConfiguration)
                    tuned.speakers[2].ways[0].trimDB = subTrim
                    tuned.speakers[2].ways[0].delayMilliseconds = 2
                    tuned.speakers[2].ways[0].polarityInverted = true
                    try app.profiles.replaceSelectedSystemSpeakerRouting(tuned)
                    let before = seen(app)
                    if playing { try app.engine.start() }
                    _ = installStart(app)
                    choose(moves ? .group : .sameOutputs, app, label)
                    app.model.next()
                    XCTAssertEqual(app.model.isChangingSetup, playing && moves, "\(label): only another output needs a stop")
                    await settled(app, label)
                    XCTAssertEqual(app.model.step, .microphone, "\(label): \(app.model.message ?? "")")
                    XCTAssertEqual(app.engine.lifecycleState == .running, playing, label)
                    let now = try XCTUnwrap(app.engine.speakerRoutingConfiguration)
                    XCTAssertEqual(trims(now), [0, -2.5, moves ? min(subTrim, 0) : subTrim], label)
                    XCTAssertEqual(now.speakers[1].ways[0].delayMilliseconds, 1.25, label)
                    // G170: the subwoofer keeps its delay and polarity on the other output too.
                    XCTAssertEqual(now.speakers[2].ways[0].delayMilliseconds, 2, label)
                    XCTAssertTrue(now.speakers[2].ways[0].polarityInverted, label)
                    XCTAssertEqual(app.profiles.selectedSystemProfile?.state.speakerRouting, now, label)
                    app.model.cancel()
                    await settled(app, label)
                    XCTAssertEqual(seen(app), before, label)
                    app.engine.stop()
                }
            }
        }
    }

    /// G170: speakers moved within the devices that play keep their delay; a wholly different device, or the Dashboard's
    /// choice of output, takes none.
    func testDelaysDoNotFollowToAWhollyDifferentDevice() async throws {
        try requireGraduated(.multiDAC)
        let app = try launch()
        try await prepare(.tunedGroup, app)
        let base = app.profiles.captureSystemState()
        for (uid, follows, expected) in [("dac", true, 1.25), ("dac", false, 0), ("third", true, 0)] {
            var wanted = Self.arrangement([uid])  // left and right swapped, so that both move
            wanted.speakers[0].feed = .direct(Self.ep(uid, 1))
            wanted.speakers[1].feed = .direct(Self.ep(uid, 0))
            let speakers = try SpeakerSetupTargets.speakers(
                wanted, base: base, topologyPreset: .current(from: base), chosenOutput: uid,
                followsSpeakers: follows, engine: app.engine, profiles: app.profiles)
            let target = speakers.target
            XCTAssertEqual(speakers.resetNote == nil, expected != 0, "\(uid) \(follows) \(speakers.resetNote ?? "")")
            let profile = try XCTUnwrap(target.outputDeviceProfile.value ?? nil, uid)
            XCTAssertEqual(profile.speakerAssignments[1].calibration?.delayMilliseconds ?? 0, expected, "\(uid) \(follows)")
        }
    }

    /// The level, delay and polarity of left, right and the subwoofer, in whichever form the setup in use holds them.
    private func levels(_ app: App) -> [String] {
        func text(_ trim: Double, _ delay: Double, _ inverted: Bool) -> String { "\(trim) dB, \(delay) ms, \(inverted)" }
        if let routing = app.engine.speakerRoutingConfiguration, routing.enabled {
            return routing.speakers.map { text($0.ways[0].trimDB, $0.ways[0].delayMilliseconds, $0.ways[0].polarityInverted) }
        }
        if let profile = app.engine.outputDeviceProfileConfiguration, profile.enabled {
            return profile.speakerAssignments.map {
                let own = $0.calibration ?? SemanticSpeakerCalibration()
                return text(own.trimDB, own.delayMilliseconds, own.polarityInverted)
            } + profile.subwooferAssignments.map {
                let own = $0.calibration ?? PhysicalSubwooferCalibration()
                return text(own.gainDB, own.delayMilliseconds, own.polarityInverted)
            }
        }
        let feeds = (SpeakerSetupState.capture(engine: app.engine, profiles: app.profiles).stereoAlignment.value ?? nil)
            ?? StereoBassAlignment()
        return [feeds.left, feeds.right].map { text($0.trimDB, $0.delayMs, $0.polarityInverted) }
    }

    /// Joining or leaving a group changes the form the trims are held in, not what plays.
    func testNextKeepsTheTrimsWhenOneDeviceBecomesAGroupAtEveryRate() async throws {
        try requireGraduated(.multiDAC)
        for rate in Self.rates {
            for moves in [false, true] {
                try reset()
                let label = "\(rate) Hz, subwoofer moves \(moves)"
                let app = try launch(rate: rate)
                try await prepare(.stereoSub, app)
                var profile = try XCTUnwrap(app.engine.outputDeviceProfileConfiguration)
                var right = SemanticSpeakerCalibration(), sub = PhysicalSubwooferCalibration()
                right.trimDB = -2.5
                right.delayMilliseconds = 1.25
                sub.gainDB = -8
                sub.delayMilliseconds = 2
                sub.polarityInverted = true
                profile.speakerAssignments[1].calibration = right
                profile.subwooferAssignments[0].calibration = sub
                try app.profiles.replaceSelectedSystemOutputDeviceProfile(profile)
                let before = seen(app)
                XCTAssertEqual(levels(app), ["0.0 dB, 0.0 ms, false", "-2.5 dB, 1.25 ms, false", "-8.0 dB, 2.0 ms, true"], label)
                let own = Self.ep("dac", 2)
                choose(moves ? .group : .sameOutputs, app, label)
                if !moves { app.model.chooseSubOutput(index: 0, endpoint: own) }
                app.model.next()
                XCTAssertEqual(app.model.step, .microphone, "\(label): \(app.model.message ?? "")")
                XCTAssertNotNil(app.engine.activeOutputGroup, label)
                XCTAssertEqual(levels(app), [
                    "0.0 dB, 0.0 ms, false", "-2.5 dB, 1.25 ms, false", "-8.0 dB, 2.0 ms, true",  // G170: also when it moves
                ], label)
                let after = levels(app)
                XCTAssertEqual(levels(try launch(rate: rate)), after, "\(label): a relaunch has them too")
                app.model.cancel()
                XCTAssertEqual(seen(app), before, label)
            }
        }
    }

    func testNextKeepsTheFeedTrimsWhenTwoChannelStereoBecomesAGroup() async throws {
        try requireGraduated(.multiDAC)
        try reset()
        let app = try launch()
        let base = app.profiles.captureSystemState()
        var stereo = SystemArrangement(
            outputs: SystemOutputs(deviceUID: "dac", detectedChannelCount: 8, channelsInUse: 2),
            speakers: [ArrangedSpeaker(role: .frontLeft, feed: .direct(Self.ep("dac", 0))),
                       ArrangedSpeaker(role: .frontRight, feed: .direct(Self.ep("dac", 1)))])
        stereo.stereoAlignment = StereoBassAlignment(
            left: SpeakerFeedCalibration(trimDB: -4, delayMs: 0.5), right: SpeakerFeedCalibration(trimDB: -1, polarityInverted: true))
        try SystemArrangementApplier.apply(
            stereo, base: base, topologyPreset: .current(from: base), profiles: app.profiles, engine: app.engine)
        let before = seen(app)
        XCTAssertEqual(levels(app), ["-4.0 dB, 0.5 ms, false", "-1.0 dB, 0.0 ms, true"])
        choose(.group, app, "feeds")
        app.model.next()
        XCTAssertEqual(app.model.step, .microphone, app.model.message ?? "")
        XCTAssertEqual(levels(app), ["-4.0 dB, 0.5 ms, false", "-1.0 dB, 0.0 ms, true", "0.0 dB, 0.0 ms, false"])
        app.model.cancel()
        XCTAssertEqual(seen(app), before)
    }

    func testNextKeepsTheTrimsWhenAGroupBecomesOneDeviceAtEveryRate() async throws {
        try requireGraduated(.multiDAC)
        for rate in Self.rates {
            for channels in [2, 3] {
                try reset()
                let label = "\(rate) Hz, \(channels) channels"
                let app = try launch(rate: rate)
                try await prepare(.tunedGroup, app)
                let before = seen(app)
                app.model.begin(preset: .full)
                app.model.chooseOutput(uid: "dac")
                app.model.removeOutputDevice(uid: "other")
                app.model.chooseChannelCount(channels)
                app.model.next()
                if channels == 3 { app.model.chooseBass(.dspToSubOutputs) }
                app.model.next()
                XCTAssertEqual(app.model.step, .microphone, "\(label): \(app.model.message ?? "")")
                XCTAssertNil(app.engine.activeOutputGroup, label)
                XCTAssertNil(app.engine.speakerRoutingConfiguration, label)
                let kept = ["0.0 dB, 0.0 ms, false", "-2.5 dB, 1.25 ms, false"] + (channels == 3 ? ["-7.0 dB, 0.0 ms, false"] : [])
                XCTAssertEqual(levels(app), kept, label)
                XCTAssertEqual(levels(try launch(rate: rate)), kept, "\(label): a relaunch has them too")
                app.model.cancel()
                XCTAssertEqual(seen(app), before, label)
            }
        }
    }

    /// The Alignment step's levels are in use by then. Next on Speakers again must not go back to the louder ones from before
    /// the run.
    func testNextAgainKeepsTheLevelsAppliedInThisRun() async throws {
        try requireGraduated(.multiDAC)
        try reset()
        let app = try launch()
        try await prepare(.tunedGroup, app)
        let before = seen(app)
        choose(.sameOutputs, app, "again")
        app.model.next()
        XCTAssertEqual(app.model.step, .microphone, app.model.message ?? "")
        var aligned = try XCTUnwrap(app.engine.speakerRoutingConfiguration)
        aligned.speakers[0].ways[0].trimDB = -6
        aligned.speakers[2].ways[0].trimDB = -14
        try app.profiles.replaceSelectedSystemSpeakerRouting(aligned)
        app.model.back()
        app.model.topologyPreset.crossoverHz = 100
        app.model.next()
        XCTAssertEqual(app.model.step, .microphone, app.model.message ?? "")
        XCTAssertEqual(trims(app.engine.speakerRoutingConfiguration), [-6, -2.5, -14])
        app.model.cancel()
        XCTAssertEqual(seen(app), before)
    }

    /// After the group is left, Next again compiles from the setup before the run, which has no calibration. The levels in use
    /// stay, through 2 and 3 channels, and an Alignment of this run stays too.
    func testNextAgainAfterLeavingAGroupNeverGetsLouder() async throws {
        try requireGraduated(.multiDAC)
        for aligned in [false, true] {
            try reset()
            let label = "aligned \(aligned)"
            let app = try launch()
            try await prepare(.tunedGroup, app)
            let before = seen(app)
            choose(.oneDevice, app, label)
            app.model.next()
            XCTAssertEqual(app.model.step, .microphone, "\(label): \(app.model.message ?? "")")
            if aligned {
                var profile = try XCTUnwrap(app.engine.outputDeviceProfileConfiguration)
                var left = SemanticSpeakerCalibration(), sub = try XCTUnwrap(profile.subwooferAssignments[0].calibration)
                left.trimDB = -6
                sub.gainDB = -14
                profile.speakerAssignments[0].calibration = left
                profile.subwooferAssignments[0].calibration = sub
                try app.profiles.replaceSelectedSystemOutputDeviceProfile(profile)
            }
            let left = aligned ? "-6.0 dB, 0.0 ms, false" : "0.0 dB, 0.0 ms, false", right = "-2.5 dB, 1.25 ms, false"
            let sub = aligned ? "-14.0 dB, 0.0 ms, false" : "-7.0 dB, 0.0 ms, false"
            XCTAssertEqual(levels(app), [left, right, sub], label)
            app.model.back()
            app.model.topologyPreset.crossoverHz = 100
            app.model.next()
            XCTAssertEqual(app.model.step, .microphone, "\(label): \(app.model.message ?? "")")
            XCTAssertEqual(levels(app), [left, right, sub], "\(label): Next again")
            for channels in [2, 3] {
                app.model.back()
                app.model.back()
                XCTAssertEqual(app.model.step, .output, label)
                app.model.chooseChannelCount(channels)
                app.model.next()
                if channels == 3 { app.model.chooseBass(.dspToSubOutputs) }
                app.model.next()
                XCTAssertEqual(app.model.step, .microphone, "\(label), \(channels) channels: \(app.model.message ?? "")")
                // A subwoofer that did not play in between has the level this run gave it (G110).
                XCTAssertEqual(levels(app), [left, right] + (channels == 3 ? [sub] : []),
                               "\(label), \(channels) channels")
            }
            app.model.cancel()
            XCTAssertEqual(seen(app), before, label)
        }
    }

    /// One device's crossover comes back after a group, but not with a higher level than the group had in this run.
    func testAnEarlierCrossoverComesBackWithTheLowerLevelsOfThisRun() async throws {
        try reset()
        let app = try launch()
        var wiring = Self.twoWay()
        wiring.speakers[1].ways[1].trimDB = -3
        wiring.speakers[1].ways[1].delayMilliseconds = 0.5
        try app.profiles.replaceSelectedSystemSpeakerRouting(wiring)
        let live = SpeakerSetupState.capture(engine: app.engine, profiles: app.profiles)
        var now = live
        var group = wiring
        for s in group.speakers.indices { for w in group.speakers[s].ways.indices { group.speakers[s].ways[w].trimDB = -9 } }
        now.routing = .captured(group)
        let back = try XCTUnwrap(try PlayedLevels(now: now, before: live).keeping(in: wiring, .stereo))
        XCTAssertEqual(trims(back), [-9, -9, -9, -9])
        let same = try PlayedLevels(now: live, before: nil).keeping(in: wiring, .stereo)
        XCTAssertEqual(same, wiring, "what plays now stays as it is")
    }

    /// A refused write leaves the Speakers step in charge: no later step opens over a choice that is not in use.
    func testALevelOneDeviceCannotHoldIsRefusedAndLaterStepsStayClosed() async throws {
        try requireGraduated(.multiDAC)
        try reset()
        let app = try launch()
        try await prepare(.tunedGroup, app)
        var tuned = try XCTUnwrap(app.engine.speakerRoutingConfiguration)
        tuned.speakers[2].ways[0].trimDB = -30
        try app.profiles.replaceSelectedSystemSpeakerRouting(tuned)
        let before = seen(app)
        choose(.oneDevice, app, "limit")
        app.model.next()
        XCTAssertEqual(app.model.step, .topology)
        XCTAssertTrue(app.model.message?.contains("Subwoofer 1 plays with a level of -30 dB") == true, app.model.message ?? "")
        XCTAssertEqual(seen(app), before, "nothing changed")
        XCTAssertTrue(app.model.speakersPending)
        app.model.open(.microphone)
        XCTAssertEqual(app.model.step, .topology)
        app.model.cancel()
        XCTAssertEqual(seen(app), before)
    }

    /// What plays can differ from what is stored when setup opens. Cancel and Close give each back, also from another system.
    func testCancelGivesBackTheStoredSetupWhenAnotherOnePlayed() async throws {
        try requireGraduated(.multiDAC)
        for closes in [false, true] {
            for away in [false, true] {
                try reset()
                let label = "\(closes ? "Close" : "Cancel"), away \(away)"
                let app = try launch()
                try await prepare(.tunedGroup, app)
                let own = try XCTUnwrap(app.profiles.selectedSystemProfileID)
                let other = app.profiles.saveCurrentSystemProfile(named: "Desk")
                XCTAssertEqual(app.profiles.selectSystemProfile(own), .applied)
                var bass = app.engine.bassManagementConfiguration
                bass.frequencyHz = 101
                try app.engine.replaceBassManagementConfiguration(bass)
                let before = seen(app)
                XCTAssertNotEqual(before.stored?.bassManagement, bass, label)
                choose(.oneDevice, app, label)
                app.model.next()
                XCTAssertEqual(app.model.step, .microphone, "\(label): \(app.model.message ?? "")")
                if away { XCTAssertEqual(app.profiles.selectSystemProfile(other), .applied, label) }
                if closes { app.model.closeForLater() } else { app.model.cancel() }
                await settled(app, label)
                XCTAssertNil(app.model.restoreFailure, label)
                XCTAssertEqual(app.profiles.systemProfiles.first { $0.id == own }?.state, before.stored, label)
                if !away { XCTAssertEqual(seen(app), before, label) }
            }
        }
    }

    func testCancelBeforeTheSpeakersAreInUseWritesNothing() async throws {
        try requireGraduated(.multiDAC)
        let app = try launch()
        try await prepare(.tunedGroup, app)
        choose(.oneDevice, app, "early cancel")
        var steps: [String] = []
        app.engine.transport.setupWriteObserverForTesting = { steps.append($0) }
        app.model.cancel()
        XCTAssertEqual(steps, [])
        XCTAssertNil(app.model.restoreFailure)
        XCTAssertEqual(app.sessionFiles, [])
    }

    // MARK: Failures

    /// How many writes `work` makes, for a loop that fails each in turn.
    private func writes(_ app: App, _ work: () -> Void) -> Int {
        var count = 0
        app.engine.transport.setupWriteObserverForTesting = { _ in count += 1 }
        work()
        app.engine.transport.setupWriteObserverForTesting = nil
        return count
    }

    private func failing(_ index: Int, _ app: App, _ work: () -> Void) -> String {
        var step = 0, name = ""
        app.engine.transport.setupWriteObserverForTesting = { current in
            defer { step += 1 }
            if step == index { name = current; throw Injected() }
        }
        work()
        app.engine.transport.setupWriteObserverForTesting = nil
        return name
    }

    /// G33, G37: Next that fails anywhere leaves the earlier setup, stays on Speakers with the reason, and can be pressed again.
    func testANextThatFailsAtAnyWriteLeavesTheEarlierSetupAndCanBeRetried() async throws {
        try requireGraduated(.multiDAC)
        for start in Self.starts {
            for choice in Choice.allCases {
                var index = 0, count = 1
                while index < count {
                    try reset()
                    let app = try launch()
                    try await prepare(start, app)
                    let before = seen(app)
                    if index == 0 {
                        choose(choice, app, "\(start) to \(choice)")
                        count = writes(app) { app.model.next() }
                        XCTAssertGreaterThan(count, 5)
                        app.model.cancel()
                        XCTAssertEqual(seen(app), before)
                    }
                    choose(choice, app, "\(start) to \(choice)")
                    let name = failing(index, app) { app.model.next() }
                    let label = "\(start) to \(choice), failing at \(name)"
                    XCTAssertEqual(app.model.step, .topology, label)
                    XCTAssertEqual(app.model.message, "injected", label)
                    XCTAssertEqual(seen(app), before, label)
                    XCTAssertEqual(seen(try launch()).setup, before.setup, label)
                    app.model.open(.microphone)
                    XCTAssertEqual(app.model.step, .topology, "\(label): no later step before the speakers are in use")
                    app.model.next()
                    XCTAssertEqual(app.model.step, .microphone, "\(label): \(app.model.message ?? "")")
                    assertChosen(choice, app, label)
                    app.model.cancel()
                    XCTAssertEqual(seen(app), before, label)
                    index += 1
                }
            }
        }
    }

    /// A Cancel that fails keeps the session with the earlier setup in it; the next window can cancel again.
    func testACancelThatFailsAtAnyWriteCanBeCancelledAgain() async throws {
        try requireGraduated(.multiDAC)
        var blocked = 0
        for (start, choice) in [(Start.stereoSub, Choice.group), (.tunedGroup, .oneDevice), (.tunedGroup, .otherLeader)] {
            var index = 0, count = 1
            while index < count {
                try reset()
                let app = try launch()
                try await prepare(start, app)
                let before = seen(app)
                choose(choice, app, "\(start) to \(choice)")
                app.model.next()
                if index == 0 {
                    count = writes(app) { app.model.cancel() }
                    XCTAssertEqual(seen(app), before)
                    choose(choice, app, "\(start) to \(choice)")
                    app.model.next()
                }
                let name = failing(index, app) { app.model.cancel() }
                let label = "\(start) to \(choice), Cancel failing at \(name)"
                if app.model.restoreFailure == nil {
                    // The restore writes every part, whatever failed before it; a later write made this one good.
                    XCTAssertEqual(seen(app), before, label)
                    index += 1
                    continue
                }
                XCTAssertTrue(app.model.restoreFailure?.contains("This setup was kept") == true, "\(label): \(app.model.restoreFailure ?? "")")
                XCTAssertFalse(app.model.earlierSettingsAreBack, label)
                XCTAssertFalse(app.model.isRunning, label)
                XCTAssertEqual(app.sessionFiles.count, 1, label)
                let again = window(app.engine, app.profiles, app.directory)
                if app.profiles.storedCrossoverBlock != nil {
                    blocked += 1
                    XCTAssertTrue(app.model.restoreFailure?.contains("load the Playback System again") == true, label)
                    XCTAssertThrowsError(try app.engine.start(), "\(label): nothing plays with a part missing")
                    again.begin(preset: .full)
                    XCTAssertFalse(again.isRunning, label)
                    XCTAssertEqual(app.sessionFiles.count, 1, label)
                    XCTAssertNil(app.profiles.loadStoredCrossoverAgain(), label)
                }
                again.begin(preset: .full)
                XCTAssertTrue(again.isRunning, "\(label): \(again.message ?? "")")
                again.cancel()
                XCTAssertNil(again.restoreFailure, label)
                XCTAssertEqual(seen(app), before, label)
                XCTAssertEqual(app.sessionFiles, [], label)
                index += 1
            }
        }
        XCTAssertGreaterThan(blocked, 0, "the case with audio held off was seen")
    }

    // MARK: Force-quit

    /// Copies the app's files at every write of `work`, and after it.
    private func copies(_ app: App, _ work: () -> Void) throws -> [(name: String, directory: URL)] {
        var made: [(name: String, directory: URL)] = []
        func copy(_ name: String) {
            let to = root.appendingPathComponent("crash-\(UUID().uuidString)")
            do { try FileManager.default.copyItem(at: app.directory, to: to) } catch { XCTFail("\(error)") }
            made.append((name, to))
        }
        app.engine.transport.setupWriteObserverForTesting = { copy($0) }
        work()
        app.engine.transport.setupWriteObserverForTesting = nil
        copy("the end")
        return made
    }

    /// G30, G38: the relaunch has the whole earlier or the whole new setup; Cancel in it gives the earlier one.
    func testAForceQuitAtAnyPointOfNextOrCancelLeavesTheOldOrTheNewSetup() async throws {
        try requireGraduated(.multiDAC)
        for start in Self.starts {
            for choice in Choice.allCases {
                try reset()
                let app = try launch()
                try await prepare(start, app)
                let before = seen(app)
                choose(choice, app, "\(start) to \(choice)")
                let next = try copies(app) { app.model.next() }
                let after = seen(app)
                XCTAssertNotEqual(after.setup, before.setup)
                let cancel = try copies(app) { app.model.cancel() }
                for (leaving, points) in [(false, next), (true, cancel)] {
                    var ends = Set<Bool>()
                    for (index, point) in points.enumerated() {
                        let label = "\(start) to \(choice), \(leaving ? "Cancel" : "Next") cut off before \(point.name)"
                        let relaunched = try launch(point.directory)
                        let found = seen(relaunched).setup
                        XCTAssertTrue(found == before.setup || found == after.setup, "\(label): a mix")
                        ends.insert(found == before.setup)
                        let last = index == points.count - 1
                        if leaving, last { XCTAssertEqual(relaunched.sessionFiles, [], label); continue }
                        XCTAssertEqual(relaunched.sessionFiles.count, 1, "\(label): the session was saved first")
                        relaunched.model.begin(preset: .full)
                        XCTAssertTrue(relaunched.model.isRunning, label)
                        XCTAssertEqual(relaunched.model.topologyPreset.crossoverHz, Self.newCrossoverHz, "\(label): the choice is kept")
                        if relaunched.model.step.index > SystemSetupStep.topology.index {
                            // The run goes on past Speakers: what it shows is what plays.
                            XCTAssertEqual(Self.sameButIDs(seen(relaunched).setup), Self.sameButIDs(after.setup), label)
                        }
                        relaunched.model.cancel()
                        XCTAssertNil(relaunched.model.restoreFailure, label)
                        XCTAssertEqual(seen(relaunched).setup, before.setup, label)
                        XCTAssertEqual(seen(relaunched).stored, before.stored, label)
                    }
                    XCTAssertEqual(ends, [true, false], "both ends were seen")
                    points.forEach { try? FileManager.default.removeItem(at: $0.directory) }
                }
            }
        }
    }

    func testNothingIsChangedWhenTheEarlierSetupCannotBeSaved() async throws {
        try requireGraduated(.multiDAC)
        let app = try launch()
        try await prepare(.tunedGroup, app)
        let before = seen(app)
        choose(.oneDevice, app, "no session")
        let sessions = app.directory.appendingPathComponent("sessions")
        try? FileManager.default.removeItem(at: sessions)
        try Data().write(to: sessions)  // a file where the folder belongs
        app.model.next()
        XCTAssertEqual(app.model.step, .topology)
        XCTAssertTrue(app.model.message?.contains("could not be saved") == true, app.model.message ?? "")
        XCTAssertEqual(seen(app), before)
    }

    // MARK: Close, resume, set aside

    func testCloseGivesTheEarlierSetupBackAndResumeTheChosenOne() async throws {
        try requireGraduated(.multiDAC)
        for start in Self.starts {
            for choice in Choice.allCases {
                try reset()
                let label = "\(start) to \(choice)"
                let app = try launch()
                try await prepare(start, app)
                let before = seen(app)
                choose(choice, app, label)
                app.model.next()
                let after = seen(app)
                app.model.closeForLater()
                XCTAssertNil(app.model.restoreFailure, label)
                XCTAssertEqual(seen(app), before, label)
                XCTAssertEqual(app.sessionFiles.count, 1, label)

                let later = try launch()
                XCTAssertEqual(seen(later).setup, before.setup, label)
                later.model.begin(preset: .full)
                XCTAssertEqual(later.model.step, .microphone, "\(label): \(later.model.message ?? "")")
                XCTAssertEqual(later.model.outputGroup?.leaderUID, choice == .otherLeader ? "other" : "dac", "\(label): G32")
                XCTAssertEqual(Self.sameButIDs(seen(later).setup), Self.sameButIDs(after.setup), label)
                later.model.cancel()
                XCTAssertEqual(seen(later).setup, before.setup, label)
                XCTAssertEqual(seen(later).stored, before.stored, label)
            }
        }
    }

    /// Changes made between Close and the resume are the user's: Cancel returns to them.
    func testCancelAfterAResumeKeepsWhatWasChangedInBetween() async throws {
        try requireGraduated(.multiDAC)
        let app = try launch()
        try await prepare(.tunedGroup, app)
        choose(.oneDevice, app, "in between")
        app.model.next()
        app.model.closeForLater()
        var routing = try XCTUnwrap(app.engine.speakerRoutingConfiguration)
        routing.speakers[0].ways[0].trimDB = -4
        try app.profiles.replaceSelectedSystemSpeakerRouting(routing)
        let changed = seen(app)
        let again = window(app.engine, app.profiles, app.directory)
        again.begin(preset: .full)
        XCTAssertEqual(again.step, .microphone, again.message ?? "")
        XCTAssertNil(app.engine.speakerRoutingConfiguration)
        again.cancel()
        XCTAssertEqual(seen(app), changed)
    }

    /// The chosen second device is gone at the resume: the run goes back to Speakers and the setup stays as it is.
    func testAResumeThatCannotUseItsSpeakersGoesBackToTheSpeakersStep() async throws {
        try requireGraduated(.multiDAC)
        let app = try launch()
        try await prepare(.stereoSub, app)
        let before = seen(app)
        choose(.group, app, "missing device")
        app.model.next()
        app.model.closeForLater()
        let later = try launch(devices: ["dac"])
        later.model.begin(preset: .full)
        XCTAssertTrue(later.model.isRunning)
        XCTAssertLessThanOrEqual(later.model.step.index, SystemSetupStep.topology.index)
        XCTAssertNotNil(later.model.message)
        XCTAssertEqual(seen(later).setup, before.setup)
        later.model.open(.microphone)
        XCTAssertLessThanOrEqual(later.model.step.index, SystemSetupStep.topology.index)
        later.model.cancel()
        XCTAssertEqual(seen(later).setup, before.setup)
    }

    func testASetAsideRunPutsItsSetupBackBeforeTheOtherSetupStarts() async throws {
        try requireGraduated(.multiDAC)
        for fails in [false, true] {
            try reset()
            let first = try launch()
            try await prepare(.tunedGroup, first)
            let before = seen(first)
            choose(.oneDevice, first, "set aside")
            first.model.next()
            let chosen = seen(first)

            let app = try launch()  // the first window was never closed
            XCTAssertEqual(seen(app).setup, chosen.setup)
            if fails {
                app.engine.transport.setupWriteObserverForTesting = { step in if step == "profile file" { throw Injected() } }
                app.model.begin(preset: .simple)
                app.engine.transport.setupWriteObserverForTesting = nil
                XCTAssertFalse(app.model.isRunning, "a new run would replace the only record of the earlier setup")
                XCTAssertNotNil(app.model.restoreFailure)
                XCTAssertEqual(app.sessionFiles.count, 1)
            }
            app.model.begin(preset: .simple)
            XCTAssertTrue(app.model.isRunning, app.model.message ?? "")
            XCTAssertTrue(app.model.message?.contains("was set aside") == true, app.model.message ?? "")
            XCTAssertEqual(seen(app).setup, before.setup)
            XCTAssertEqual(seen(app).stored, before.stored)
            app.model.cancel()
            XCTAssertEqual(seen(app).setup, before.setup)
        }
    }

    // MARK: Sessions of an earlier version

    /// G43: the committed file is a run in the format of S6f part 3 on its Levels step. It does not know the wiring it started
    /// with, so Cancel leaves the wiring as it is, puts the rest back and says so.
    func testASessionOfAnEarlierVersionLeavesTheWiringAlone() async throws {
        try requireGraduated(.multiDAC)
        let app = try launch()
        try await prepare(.tunedGroup, app)
        let wiring = seen(app)
        let id = try XCTUnwrap(app.profiles.selectedSystemProfileID)
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/E39/setup-session-before-s6g.json")
        let old = try String(contentsOf: source, encoding: .utf8).replacingOccurrences(of: "PLAYBACK-SYSTEM", with: id.uuidString)
        XCTAssertFalse(old.contains("\"before\""))
        let sessions = app.directory.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        try Data(old.utf8).write(to: sessions.appendingPathComponent("session-\(id.uuidString).json"))
        app.model.begin(preset: .full)
        XCTAssertTrue(app.model.isRunning, app.model.message ?? "")
        // It has no record of its crossover: what plays counts as chosen, and a change has to be used first.
        XCTAssertEqual(app.model.topologyPreset.crossoverHz, wiring.setup.bass.value?.frequencyHz)
        XCTAssertFalse(app.model.speakersPending)
        app.model.open(.topology)
        app.model.open(.microphone)
        XCTAssertEqual(app.model.message, "Finish the steps before this one first.", "nothing is waiting for Next")
        app.model.topologyPreset.crossoverHz += 20
        app.model.open(.microphone)
        XCTAssertTrue(app.model.message?.contains("Press Next on the Speakers step") == true, app.model.message ?? "")
        XCTAssertEqual(app.model.step, .topology)
        app.model.cancel()
        XCTAssertTrue(app.model.restoreFailure?.contains("Wiring was left as it is now") == true, app.model.restoreFailure ?? "")
        XCTAssertTrue(app.model.earlierSettingsAreBack)
        let now = seen(app)
        XCTAssertEqual(now.setup.routing, wiring.setup.routing)
        XCTAssertEqual(now.setup.group, wiring.setup.group)
        XCTAssertEqual(now.setup.selectedOutputUID, wiring.setup.selectedOutputUID)
        XCTAssertEqual(now.setup.bass.value?.frequencyHz, 87, "the crossover frequency from before that run")
        XCTAssertEqual(now.setup.bass.value?.enabled, true, "the switch the wiring's subwoofer needs")
        XCTAssertEqual(app.sessionFiles, [])
        XCTAssertEqual(seen(try launch()).setup, now.setup)
    }

    // MARK: Playing

    /// Starts as the product does, failing the numbered starts.
    private func installStart(_ app: App, failing: Set<Int> = [], held: @escaping () async -> Void = {}) -> () -> Int {
        final class Count { var starts = 0 }
        let count = Count()
        app.engine.transport.setupChangeStart = { [weak engine = app.engine] stops in
            count.starts += 1
            if failing.contains(count.starts) { throw Injected() }
            await held()
            guard let engine, engine.transport.userStops == stops else { return }
            try engine.start()
        }
        return { count.starts }
    }

    /// Every write of a change that stops playback happens while nothing plays, and every session is built with a whole
    /// crossover: a routing that gives the subwoofer output its low-pass.
    private func watchForUnfilteredOutput(_ app: App, _ label: String) {
        app.engine.transport.setupWriteObserverForTesting = { [weak engine = app.engine] step in
            XCTAssertNotEqual(engine?.lifecycleState, .running, "\(label): \(step) while playing")
        }
    }

    private func assertBuildsAreFiltered(_ app: App, from first: Int, _ label: String) {
        for routing in app.builds.routings.dropFirst(first) {
            let subs = routing?.speakers.filter { $0.source.kind == .sub } ?? []
            XCTAssertEqual(subs.count, 1, "\(label): a session without the subwoofer's lane")
        }
    }

    func testAChangeWhilePlayingStopsOnceAndCancelPlaysTheEarlierSetupAgain() async throws {
        try requireGraduated(.multiDAC)
        for rate in Self.rates {
            for choice in [Choice.sameOutputs, .group, .otherLeader] {
                try reset()
                let label = "\(rate) Hz, \(choice)"
                let app = try launch(rate: rate)
                try await prepare(.tunedGroup, app)
                let before = seen(app)
                try app.engine.start()
                let starts = installStart(app)
                let built = app.builds.routings.count
                choose(choice, app, label)
                XCTAssertEqual(app.engine.lifecycleState, .running, label)
                // The same outputs take the new crossover live, in one published graph; other outputs need a stop.
                let stops = choice != .sameOutputs
                if stops { watchForUnfilteredOutput(app, label) }
                app.model.next()
                guard stops else {
                    XCTAssertFalse(app.model.isChangingSetup, label)
                    XCTAssertEqual(app.model.step, .microphone, "\(label): \(app.model.message ?? "")")
                    assertChosen(choice, app, label)
                    app.model.cancel()
                    XCTAssertNil(app.model.restoreFailure, label)
                    XCTAssertEqual(seen(app), before, label)
                    XCTAssertEqual(app.engine.lifecycleState, .running, label)
                    XCTAssertEqual(starts(), 0, label)
                    XCTAssertEqual(app.builds.routings.count, built, label)
                    app.engine.stop()
                    continue
                }
                XCTAssertTrue(app.model.isChangingSetup, label)
                XCTAssertNotNil(app.model.nextBlockedReason, "\(label): Next waits")
                app.model.next()
                app.model.back()
                XCTAssertEqual(app.model.step, .topology, "\(label): every step waits")
                await settled(app, label)
                XCTAssertEqual(app.model.step, .microphone, "\(label): \(app.model.message ?? "")")
                XCTAssertEqual(app.engine.lifecycleState, .running, label)
                XCTAssertEqual(starts(), 1, label)
                assertChosen(choice, app, label)
                app.model.cancel()
                XCTAssertTrue(app.model.isLeaving, "\(label): the window waits for playback")
                await settled(app, label)
                XCTAssertNil(app.model.restoreFailure, label)
                XCTAssertEqual(seen(app), before, label)
                XCTAssertEqual(app.engine.lifecycleState, .running, label)
                XCTAssertEqual(starts(), 2, label)
                XCTAssertEqual(app.sessionFiles, [], label)
                assertBuildsAreFiltered(app, from: built, label)
                app.engine.transport.setupWriteObserverForTesting = nil
                app.engine.stop()
            }
        }
    }

    /// Cancel and Close pressed while Next is still starting playback: they wait for it and then put the earlier setup back.
    func testLeavingWhileTheNewSetupIsStartingEndsInTheEarlierSetup() async throws {
        try requireGraduated(.multiDAC)
        for closes in [false, true] {
            for fails in [false, true] {
                try reset()
                let label = "\(closes ? "Close" : "Cancel"), Next's start fails: \(fails)"
                let app = try launch()
                try await prepare(.tunedGroup, app)
                let before = seen(app)
                try app.engine.start()
                var release = false
                _ = installStart(app, failing: fails ? [1] : [], held: { while !release { try? await Task.sleep(for: .milliseconds(1)) } })
                choose(.otherLeader, app, label)
                app.model.next()
                if closes { app.model.closeForLater() } else { app.model.cancel() }
                XCTAssertTrue(app.model.isLeaving, label)
                release = true
                await settled(app, label)
                XCTAssertNil(app.model.restoreFailure, label)
                XCTAssertFalse(app.model.isRunning && !closes, label)
                XCTAssertEqual(seen(app), before, label)
                XCTAssertEqual(app.engine.lifecycleState, .running, label)
                XCTAssertEqual(app.sessionFiles.count, closes ? 1 : 0, label)
                app.engine.stop()
            }
        }
    }

    /// Stop, a switch of the system, a second Close and a lost device while Next, or then Cancel, starts playback again.
    func testStopSwitchAndUnplugWhileASetupChangeStartsAgain() async throws {
        try requireGraduated(.multiDAC)
        for leaving in [false, true] {
            for unplugs in [false, true] {
                try reset()
                let label = "\(leaving ? "Cancel" : "Next"), \(unplugs ? "unplug" : "Stop")"
                let app = try launch()
                try await prepare(.tunedGroup, app)
                let before = seen(app)
                let own = try XCTUnwrap(app.profiles.selectedSystemProfileID)
                let other = app.profiles.saveCurrentSystemProfile(named: "Desk")
                XCTAssertEqual(app.profiles.selectSystemProfile(own), .applied)
                try app.engine.start()
                var holds = false, release = false
                _ = installStart(app, held: { while holds && !release { try? await Task.sleep(for: .milliseconds(1)) } })
                choose(.otherLeader, app, label)
                if leaving {
                    app.model.next()
                    await settled(app, label)
                    XCTAssertEqual(app.engine.lifecycleState, .running, label)
                }
                holds = true
                if leaving { app.model.cancel() } else { app.model.next() }
                XCTAssertTrue(app.model.isChangingSetup, label)
                XCTAssertNotEqual(app.profiles.selectSystemProfile(other), .applied, "\(label): refused meanwhile")
                app.model.skip()
                app.model.confirmLowering()
                if leaving { app.model.closeForLater() }
                XCTAssertTrue(app.model.isChangingSetup, label)
                if unplugs {
                    app.catalog.devices.removeAll { $0.uid == "other" }
                    _ = try app.engine.refreshOutputDevices()
                } else {
                    app.engine.stop()
                }
                release = true
                await settled(app, label)
                XCTAssertNotEqual(app.engine.lifecycleState, .running, "\(label): silent")
                XCTAssertEqual(app.profiles.selectedSystemProfileID, own, label)
                if !leaving {
                    XCTAssertEqual(app.model.step, unplugs ? .topology : .microphone, "\(label): \(app.model.message ?? "")")
                    if unplugs { XCTAssertEqual(seen(app).stored, before.stored, "\(label): the earlier setup") }
                    app.model.cancel()
                    await settled(app, label)
                }
                XCTAssertFalse(app.model.isRunning, label)
                XCTAssertEqual(seen(app).stored, before.stored, label)
                XCTAssertEqual(app.engine.speakerRoutingConfiguration, before.setup.routing.value ?? nil, label)
                XCTAssertNotEqual(app.engine.lifecycleState, .running, "\(label): silent")
            }
        }
    }

    func testAResumeWhilePlayingStopsOnceAndLeavingPlaysTheEarlierSetupAgain() async throws {
        try requireGraduated(.multiDAC)
        for closes in [false, true] {
            try reset()
            let label = closes ? "Close" : "Cancel"
            let app = try launch()
            try await prepare(.tunedGroup, app)
            let before = seen(app)
            choose(.otherLeader, app, label)
            app.model.next()
            let chosen = Self.sameButIDs(seen(app).setup)
            app.model.closeForLater()
            try app.engine.start()
            let starts = installStart(app)
            watchForUnfilteredOutput(app, label)
            let again = window(app.engine, app.profiles, app.directory)
            again.begin(preset: .full)
            XCTAssertTrue(again.isChangingSetup, label)
            again.next()
            await wait("\(label): resumed") { !again.isChangingSetup }
            XCTAssertEqual(again.step, .microphone, "\(label): \(again.message ?? "")")
            XCTAssertEqual(Self.sameButIDs(seen(app).setup), chosen, label)
            XCTAssertEqual(app.engine.lifecycleState, .running, label)
            XCTAssertEqual(starts(), 1, label)
            if closes { again.closeForLater() } else { again.cancel() }
            await wait("\(label): left") { !again.isChangingSetup }
            XCTAssertNil(again.restoreFailure, label)
            XCTAssertEqual(seen(app), before, label)
            XCTAssertEqual(app.engine.lifecycleState, .running, label)
            XCTAssertEqual(starts(), 2, label)
            XCTAssertEqual(app.sessionFiles.count, closes ? 1 : 0, label)
            app.engine.transport.setupWriteObserverForTesting = nil
            app.engine.stop()
        }
    }

    func testAFailedStartOfTheNewSetupPlaysTheEarlierOneAndASecondFailureStaysSilent() async throws {
        try requireGraduated(.multiDAC)
        for failures in [Set([1]), [1, 2]] {
            try reset()
            let label = "failing starts \(failures.sorted())"
            let app = try launch()
            try await prepare(.tunedGroup, app)
            let before = seen(app)
            try app.engine.start()
            _ = installStart(app, failing: failures)
            choose(.otherLeader, app, label)
            app.model.next()
            await settled(app, label)
            XCTAssertEqual(app.model.step, .topology, label)
            XCTAssertNotNil(app.model.message, label)
            XCTAssertEqual(seen(app), before, label)
            XCTAssertEqual(app.engine.lifecycleState == .running, failures.count == 1, label)
            app.model.cancel()
            await settled(app, label)
            XCTAssertNil(app.model.restoreFailure, label)
            XCTAssertEqual(seen(app), before, label)
            app.engine.stop()
        }
    }

    /// The earlier setup is back but playback did not start again: said as such, and the run is over.
    func testACancelWhoseStartFailsHasTheEarlierSetupBackAndSaysSo() async throws {
        try requireGraduated(.multiDAC)
        let app = try launch()
        try await prepare(.tunedGroup, app)
        let before = seen(app)
        try app.engine.start()
        choose(.otherLeader, app, "failed start")
        _ = installStart(app, failing: [2])
        app.model.next()
        await settled(app, "Next")
        app.model.cancel()
        await settled(app, "Cancel")
        XCTAssertTrue(app.model.restoreFailure?.contains("Playback could not start again") == true, app.model.restoreFailure ?? "")
        XCTAssertTrue(app.model.earlierSettingsAreBack)
        XCTAssertEqual(seen(app), before)
        XCTAssertNotEqual(app.engine.lifecycleState, .running)
        XCTAssertEqual(app.sessionFiles, [])
    }

    // MARK: Crossovers

    /// G37, G39: a crossover that the chosen speakers would lose is refused with the driver named; one device keeps it, with
    /// the bass switch its lanes need.
    func testACrossoverIsNeverLost() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        for playing in [false, true] {
            try reset()
            let label = "playing: \(playing)"
            let app = try launch()
            try await prepare(.twoWay, app)
            let before = seen(app)
            if playing { try app.engine.start(); _ = installStart(app) }
            choose(.group, app, label)
            app.engine.transport.setupWriteObserverForTesting = { XCTFail("\(label): wrote \($0)") }
            app.model.next()
            app.engine.transport.setupWriteObserverForTesting = nil
            XCTAssertEqual(app.model.step, .topology, label)
            XCTAssertTrue(app.model.message?.contains("Left") == true, app.model.message ?? "")
            XCTAssertNil(app.model.pendingLowering, "\(label): losing the filters is never offered")
            XCTAssertEqual(seen(app), before, label)
            XCTAssertEqual(app.engine.lifecycleState == .running, playing, label)
            app.model.cancel()

            choose(.oneDevice, app, label)
            // Until the last write of Next and of Cancel, the tweeter outputs have their high-pass or nothing plays.
            let built = app.builds.routings.count
            app.engine.transport.setupWriteObserverForTesting = { [weak engine = app.engine] step in
                XCTAssertTrue(engine?.lifecycleState != .running || engine?.speakerRoutingConfiguration == before.setup.routing.value ?? nil,
                              "\(label): \(step) with a tweeter unprotected")
            }
            app.model.next()
            await settled(app, label)
            XCTAssertEqual(app.model.step, .microphone, "\(label): \(app.model.message ?? "")")
            XCTAssertEqual(app.engine.speakerRoutingConfiguration, before.setup.routing.value ?? nil, "\(label): the crossover stays")
            XCTAssertFalse(app.engine.bassManagementConfiguration.enabled, "\(label): it has no subwoofer lane")
            XCTAssertEqual(app.engine.lifecycleState == .running, playing, label)
            if !playing { XCTAssertNoThrow(try app.engine.start()) }
            app.model.cancel()
            await settled(app, label)
            XCTAssertNil(app.model.restoreFailure, "\(label): G42")
            XCTAssertEqual(seen(app), before, label)
            app.engine.transport.setupWriteObserverForTesting = nil
            XCTAssertTrue(app.builds.routings.dropFirst(built).allSatisfy { $0 == before.setup.routing.value ?? nil }, label)
            app.engine.stop()
        }
    }

    func testLeavingAGroupWhoseTweetersAreOnTheOtherDeviceIsRefused() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let app = try launch()
        let group = OutputGroup(members: ["dac", "other"].map {
            OutputGroupMember(deviceUID: $0, detectedChannelCount: 8, channelsInUse: 8) }, leaderUID: "dac")
        var state = SpeakerSetupState()
        state.group = .captured(group)
        state.routing = .captured(Self.twoWay(tweetersOn: "other"))
        let grouped = await app.profiles.commit(state)
        XCTAssertEqual(grouped.outcome, .committed)
        let before = seen(app)
        try app.engine.start()
        _ = installStart(app)
        choose(.oneDevice, app, "split crossover")
        app.model.next()
        await settled(app, "split crossover")
        XCTAssertEqual(app.model.step, .topology)
        XCTAssertNotNil(app.model.message)
        XCTAssertEqual(seen(app), before)
        XCTAssertEqual(app.engine.lifecycleState, .running)
    }

    // MARK: G97

    /// The setup changed behind the run to a group with a higher tweeter corner; leaving that group would go back to the
    /// one-device crossover from before, more than an octave lower.
    func testFullSetupAsksBeforeATweetersHighPassGoesDownAlot() async throws {
        try requireGraduated(.multiDAC)
        for confirms in [false, true] {
            try reset()
            let app = try launch()
            try app.profiles.replaceSelectedSystemSpeakerRouting(Self.twoWay(crossover: 1_500))
            choose(.oneDevice, app, "G97")
            var state = SpeakerSetupState()
            state.group = .captured(OutputGroup(members: ["dac", "other"].map {
                OutputGroupMember(deviceUID: $0, detectedChannelCount: 8, channelsInUse: 8) }, leaderUID: "dac"))
            state.routing = .captured(Self.twoWay(crossover: 4_000))
            let raised = await app.profiles.commit(state, lowersHighPass: true)  // the woofers go up as far (G116)
            XCTAssertEqual(raised.outcome, .committed)
            let before = seen(app)
            app.model.next()
            let asked = try XCTUnwrap(app.model.pendingLowering, app.model.message ?? "")
            XCTAssertTrue(asked.message.contains("4000 Hz") && asked.message.contains("1500 Hz"), asked.message)
            XCTAssertFalse(asked.removesFilter)
            XCTAssertNil(app.model.message, "the question is enough")
            XCTAssertEqual(app.model.step, .topology)
            XCTAssertEqual(seen(app), before, "nothing before the answer")
            if confirms {
                // The answer counts only for the drop that was shown.
                state.routing = .captured(Self.twoWay(crossover: 5_000))
                let raisedAgain = await app.profiles.commit(state)
                XCTAssertEqual(raisedAgain.outcome, .committed)
                let now = seen(app)
                app.model.confirmLowering()
                XCTAssertTrue(app.model.pendingLowering?.message.contains("5000 Hz") == true, app.model.message ?? "")
                XCTAssertEqual(app.model.step, .topology)
                XCTAssertEqual(seen(app), now, "nothing before the new answer")
                app.model.pendingLowering = nil  // as the dialog does before its button's action
                app.model.confirmLowering()
                XCTAssertNil(app.model.pendingLowering)
                XCTAssertEqual(app.model.step, .microphone, app.model.message ?? "")
                XCTAssertEqual(Self.wiring(app.engine.speakerRoutingConfiguration), Self.wiring(Self.twoWay(crossover: 1_500)))
            } else {
                app.model.pendingLowering = nil  // the dialog's Cancel
                XCTAssertEqual(seen(app), before)
            }
        }
    }

    private func routingPage(_ app: App) -> OutputRoutingPageModel {
        let page = OutputRoutingPageModel(
            load: { app.profiles.selectedOutputSetupDocument() },
            store: { try app.profiles.replaceSelectedOutputSetupDocument($0) },
            confirmedStore: { try app.profiles.replaceSelectedOutputSetupDocument($0, lowerHighPass: .confirmed) })
        page.reload(devices: app.engine.outputDevices)
        return page
    }

    func testAnOutputSetupThatLowersAHighPassIsStoredOnlyWhenConfirmed() throws {
        try requireGraduated(.multiDAC)
        let app = try launch()
        try app.profiles.replaceSelectedSystemSpeakerRouting(Self.twoWay(crossover: 4_000))
        let before = seen(app)
        var lower = try XCTUnwrap(app.profiles.selectedOutputSetupDocument())
        lower.routing = Self.twoWay(crossover: 1_500)
        XCTAssertThrowsError(try app.profiles.replaceSelectedOutputSetupDocument(lower))
        XCTAssertEqual(seen(app), before, "refused before the first write")
        try app.profiles.replaceSelectedOutputSetupDocument(lower, lowerHighPass: .confirmed)
        XCTAssertEqual(app.engine.speakerRoutingConfiguration?.speakers, lower.routing?.speakers)
        XCTAssertEqual(app.profiles.selectedSystemProfile?.state.speakerRouting, app.engine.speakerRoutingConfiguration)
    }

    func testTheOutputRoutingPagesQuestionIsDroppedWhenTheSetupChangedMeanwhile() throws {
        try requireGraduated(.multiDAC)
        let app = try launch()
        try app.profiles.replaceSelectedSystemSpeakerRouting(Self.twoWay(crossover: 9_000))
        let page = routingPage(app)
        let speaker = try XCTUnwrap(page.speakerRows.first { $0.name == "Left" })
        page.changeSpeaker(speaker.id, type: .twoWay, position: .left)  // starts from the template's corner
        let asked = try XCTUnwrap(page.pendingLowering, page.errorText ?? "")
        XCTAssertTrue(asked.message.contains("9000 Hz"), asked.message)
        XCTAssertNil(page.errorText)
        XCTAssertEqual(Self.wiring(app.engine.speakerRoutingConfiguration), Self.wiring(Self.twoWay(crossover: 9_000)))
        let other = Self.twoWay(crossover: 10_000)
        try app.profiles.replaceSelectedSystemSpeakerRouting(other)
        page.confirmLowering()
        XCTAssertNotNil(page.errorText)
        XCTAssertEqual(app.engine.speakerRoutingConfiguration, other)

        page.reload(devices: app.engine.outputDevices)
        let left = try XCTUnwrap(page.speakerRows.first { $0.name == "Left" })
        page.changeSpeaker(left.id, type: .twoWay, position: .left)  // starts from the template's corner
        XCTAssertNotNil(page.pendingLowering)
        page.confirmLowering()
        XCTAssertNil(page.errorText)
        XCTAssertNil(page.pendingLowering)
        XCTAssertEqual(app.engine.speakerRoutingConfiguration?.speakers.first { $0.name == "Left" }?.ways.compactMap { $0.highPass?.cornerHz },
                       [asked.toHz])
    }

    /// Losing the high-pass altogether is not offered here: only the routing editor lets the user confirm that.
    func testAChangeThatRemovesATweetersHighPassStaysRefused() async throws {
        try requireGraduated(.multiDAC)
        let app = try launch()
        try await prepare(.twoWay, app)
        let before = seen(app)
        XCTAssertThrowsError(try SystemArrangementApplier.apply(
            Self.arrangement(["dac", "other"]), base: app.profiles.captureSystemState(), topologyPreset: app.model.topologyPreset,
            profiles: app.profiles, engine: app.engine)) { error in
            guard case SpeakerSetupRefusal.highPassLowered(let lowering) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(lowering.removesFilter)
        }
        XCTAssertEqual(seen(app), before, "refused before the first write")
    }

    // MARK: S6i, G107: a Cancel that did not work, tried again from its message

    func testTryAgainFinishesACancelOrACloseThatFailed() async throws {
        try requireGraduated(.multiDAC)
        var blocked = 0
        for closes in [false, true] {
            for (start, choice) in [(Start.stereoSub, Choice.group), (.tunedGroup, .oneDevice)] {
                var index = 0, count = 1
                while index < count {
                    try reset()
                    let app = try launch()
                    try await prepare(start, app)
                    let before = seen(app)
                    let leave = { closes ? app.model.closeForLater() : app.model.cancel() }
                    choose(choice, app, "retry")
                    app.model.next()
                    if index == 0 {
                        count = writes(app, leave)
                        app.model.begin(preset: .full)
                        if !closes { app.model.cancel(); choose(choice, app, "retry"); app.model.next() }
                    }
                    let name = failing(index, app, leave)
                    index += 1
                    guard app.model.restoreFailure != nil else { continue }
                    let label = "\(start) to \(choice), \(closes ? "Close" : "Cancel") failing at \(name)"
                    XCTAssertNotNil(app.model.restoreRetry, label)
                    if app.profiles.storedCrossoverBlock != nil { blocked += 1 }
                    // The second attempt fails as well: the alert is there again with the same choice.
                    app.engine.transport.setupWriteObserverForTesting = { _ in throw Injected() }
                    app.model.retryRestore()
                    XCTAssertNil(app.model.restoreFailure, "\(label): the alert closes")
                    await settled(app, label)
                    app.engine.transport.setupWriteObserverForTesting = nil
                    if app.model.restoreFailure != nil {
                        XCTAssertNotNil(app.model.restoreRetry, label)
                        XCTAssertEqual(app.sessionFiles.count, 1, "\(label): still kept")
                        app.model.retryRestore()
                        await settled(app, label)
                    }
                    XCTAssertNil(app.model.restoreFailure, "\(label): \(app.model.restoreFailure ?? "")")
                    XCTAssertNil(app.model.restoreRetry, label)
                    XCTAssertNil(app.profiles.storedCrossoverBlock, label)
                    XCTAssertEqual(seen(app), before, label)
                    XCTAssertEqual(app.sessionFiles.count, closes ? 1 : 0, label)
                }
            }
        }
        XCTAssertGreaterThan(blocked, 0, "a missing part was among them")
    }

    func testTryAgainFinishesASetAsideRunAndTheOtherSetupStarts() async throws {
        try requireGraduated(.multiDAC)
        let first = try launch()
        try await prepare(.tunedGroup, first)
        let before = seen(first)
        choose(.oneDevice, first, "set aside")
        first.model.next()
        let app = try launch()
        app.engine.transport.setupWriteObserverForTesting = { step in if step == "profile file" { throw Injected() } }
        app.model.begin(preset: .simple)
        app.engine.transport.setupWriteObserverForTesting = nil
        XCTAssertNotNil(app.model.restoreFailure)
        XCTAssertFalse(app.model.isRunning)
        app.model.retryRestore()
        await wait("set aside") { app.model.isRunning }
        XCTAssertNil(app.model.restoreFailure)
        XCTAssertEqual(seen(app).setup, before.setup)
        XCTAssertEqual(seen(app).stored, before.stored)
        app.model.cancel()
    }

    // MARK: G109: what a run stored beside the speakers

    func testCancelAndCloseGiveBackTheFeedCalibrationAndTheStrength() async throws {
        for multiDAC in [true, false] {
            for closes in [false, true] {
                for away in multiDAC ? [false, true] : [false] {
                    try reset()
                    flags.setEnabled(multiDAC, for: .multiDAC)
                    let label = "flag \(multiDAC), closes \(closes), another system \(away)"
                    let app = try launch()
                    app.model.outputGroupsEnabled = multiDAC
                    try await prepare(.stereoSub, app)
                    let id = try XCTUnwrap(app.profiles.selectedSystemProfileID)
                    let own = { app.profiles.systemProfiles.first { $0.id == id }?.state }
                    var record = SystemCalibrationRecord()
                    record.verifiedDate = Date(timeIntervalSince1970: 1_000)
                    var state = try XCTUnwrap(own())
                    state.calibrationRecord = record
                    state.correctionStrength = 0.4
                    try app.profiles.storeSelectedSystemState(state)
                    let other = away ? app.profiles.saveCurrentSystemProfile(named: "Other") : nil
                    if away { XCTAssertEqual(app.profiles.selectSystemProfile(id), .applied, label) }
                    choose(.oneDevice, app, label)
                    app.model.next()
                    XCTAssertEqual(app.model.step, .microphone, "\(label): \(app.model.message ?? "")")
                    var changed = try XCTUnwrap(own())
                    changed.calibrationRecord?.verifiedDate = Date(timeIntervalSince1970: 2_000)
                    changed.calibrationRecord?.movedDate = Date(timeIntervalSince1970: 3_000)
                    changed.correctionStrength = 0.9
                    try app.profiles.storeSelectedSystemState(changed)
                    if let other { XCTAssertEqual(app.profiles.selectSystemProfile(other), .applied, label) }
                    if closes { app.model.closeForLater() } else { app.model.cancel() }
                    await settled(app, label)
                    XCTAssertNil(app.model.restoreFailure, label)
                    XCTAssertEqual(own()?.correctionStrength, 0.4, label)
                    XCTAssertEqual(own()?.calibrationRecord?.verifiedDate, record.verifiedDate, label)
                    XCTAssertEqual(own()?.calibrationRecord?.movedDate, Date(timeIntervalSince1970: 3_000), "\(label): pressed since, it stays")
                    let file = try launch()
                    XCTAssertEqual(file.profiles.systemProfiles.first { $0.id == id }?.state.correctionStrength, 0.4, label)
                }
            }
        }
    }

    // MARK: G114: Full setup leaves an active crossover behind only when the user says so

    private func chooseOther(_ app: App, _ label: String) {
        app.model.begin(preset: .full)
        XCTAssertEqual(app.model.step, .output, label)
        app.model.chooseOutput(uid: "other")
        app.model.chooseChannelCount(2)
        app.model.next()
        XCTAssertEqual(app.model.step, .topology, "\(label): \(app.model.message ?? "")")
    }

    func testMovingToADeviceWithoutTheCrossoverAsksFirst() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        for playing in [false, true] {
            for confirms in [false, true] {
                try reset()
                let label = "playing \(playing), confirms \(confirms)"
                let app = try launch()
                try await prepare(.twoWay, app)
                let before = seen(app)
                if playing { try app.engine.start(); _ = installStart(app) }
                // The test's engine plays only what a routing plays, so the playing case leaves for a group led by the other
                // device.
                if playing { choose(.otherLeader, app, label) } else { chooseOther(app, label) }
                app.engine.transport.setupWriteObserverForTesting = { XCTFail("\(label): wrote \($0) before the answer") }
                app.model.next()
                app.engine.transport.setupWriteObserverForTesting = nil
                let asked = try XCTUnwrap(app.model.pendingLowering, "\(label): \(app.model.message ?? "")")
                XCTAssertEqual(asked.kind, .crossover(from: "dac", to: "other"), label)
                XCTAssertTrue(asked.message.contains(asked.driver) && asked.driver.contains("Left"), asked.message)
                XCTAssertNil(app.model.message, label)
                XCTAssertEqual(seen(app), before, label)
                XCTAssertEqual(app.engine.lifecycleState == .running, playing, label)
                app.model.pendingLowering = nil
                guard confirms else {
                    XCTAssertEqual(app.model.step, .topology, label)
                    app.model.open(.microphone)
                    XCTAssertEqual(app.model.step, .topology, "\(label): declined, so no later step opens")
                    XCTAssertEqual(seen(app), before, label)
                    app.model.cancel()
                    await settled(app, label)
                    XCTAssertEqual(seen(app), before, label)
                    app.engine.stop()
                    continue
                }
                app.model.confirmLowering()
                await settled(app, label)
                XCTAssertEqual(app.model.step, .microphone, "\(label): \(app.model.message ?? "")")
                XCTAssertEqual(app.engine.selectedOutputDevice?.uid, "other", label)
                let after = seen(app)
                app.model.closeForLater()
                await settled(app, label)
                XCTAssertEqual(seen(app), before, label)
                app.engine.stop()
                // The resume uses the answer that was given.
                let later = try launch()
                later.model.begin(preset: .full)
                XCTAssertNil(later.model.pendingLowering, label)
                XCTAssertEqual(later.model.step, .microphone, "\(label): \(later.model.message ?? "")")
                XCTAssertEqual(Self.sameButIDs(seen(later).setup), Self.sameButIDs(after.setup), label)
                later.model.cancel()
                XCTAssertEqual(seen(later).setup, before.setup, label)
            }
        }
    }

    /// G140: a run that ended on another device left the crossover behind. A later run that goes back to the first device
    /// asks before its outputs play the full range.
    func testGoingBackToADeviceWhoseCrossoverWasLeftAsks() async throws {
        try requireGraduated(.multiDAC)
        let app = try launch()
        try await prepare(.twoWay, app)
        chooseOther(app, "first run")
        app.model.next()
        app.model.pendingLowering = nil
        app.model.confirmLowering()
        await settled(app, "first run")
        let moved = seen(app).setup
        app.model.closeForLater()
        await settled(app, "closed")
        // What a finished run leaves: the setup on the other device and no saved session.
        try FileManager.default.removeItem(at: root.appendingPathComponent("app/sessions"))
        let written = await app.profiles.commit(moved)
        XCTAssertEqual(written.outcome, .committed)
        await settled(app, "written")

        let later = try launch()
        later.model.begin(preset: .full)
        XCTAssertEqual(later.model.step, .output, later.model.message ?? "")
        later.model.chooseOutput(uid: "dac")
        later.model.chooseChannelCount(2)
        later.model.next()
        XCTAssertEqual(later.model.step, .topology, later.model.message ?? "")
        let before = seen(later)
        later.model.next()
        let asked = try XCTUnwrap(later.model.pendingLowering, later.model.message ?? "")
        XCTAssertEqual(asked.kind, .earlierCrossover)
        XCTAssertEqual(asked.toUIDs, ["dac"])
        XCTAssertTrue(asked.message.contains("of dac") && asked.message.contains("2000 Hz"), asked.message)
        XCTAssertEqual(seen(later), before, "nothing was written before the answer")
        later.model.pendingLowering = nil
        later.model.confirmLowering()
        await settled(app, "second run")
        XCTAssertEqual(later.model.step, .microphone, later.model.message ?? "")
        XCTAssertEqual(later.engine.selectedOutputDevice?.uid, "dac")
        later.model.cancel()
        await settled(app, "end")
    }

    /// The answer outlasts a second Next, which has nothing to ask, so a resume does not lose the run.
    func testASecondNextKeepsTheAnswerForTheResume() async throws {
        let app = try launch()
        try await prepare(.twoWay, app)
        chooseOther(app, "second Next")
        app.model.next()
        app.model.pendingLowering = nil
        app.model.confirmLowering()
        app.model.open(.topology)
        app.model.next()
        XCTAssertNil(app.model.pendingLowering, "nothing is left behind any more")
        XCTAssertEqual(app.model.step, .microphone, app.model.message ?? "")
        app.model.closeForLater()
        let later = try launch()
        later.model.begin(preset: .full)
        XCTAssertEqual(later.model.step, .microphone, later.model.message ?? "")
        later.model.cancel()
    }

    /// G108 with G114: the question of a run that waited for its device is answered, and the run still goes on, although the
    /// levels in use have changed.
    func testAWaitingRunGoesOnAfterItsQuestion() async throws {
        try requireGraduated(.multiDAC)
        let app = try launch()
        try await prepare(.twoWay, app)
        chooseOther(app, "waits")
        app.model.next()
        app.model.pendingLowering = nil
        app.model.confirmLowering()
        app.model.closeForLater()
        let step = SystemSetupStep.measure
        try setSavedStep(app, step)

        let without = try launch(devices: ["dac", "third"])
        var quieter = try XCTUnwrap(without.engine.speakerRoutingConfiguration)
        for s in quieter.speakers.indices { for w in quieter.speakers[s].ways.indices { quieter.speakers[s].ways[w].trimDB = -6 } }
        try without.profiles.replaceSelectedSystemSpeakerRouting(quieter)
        without.model.begin(preset: .full)
        XCTAssertNotNil(without.model.parkedRun, without.model.message ?? "")
        without.catalog.devices.append(AudioOutputDevice(
            deviceID: 71, uid: "other", name: "other", nominalSampleRate: 48_000,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: 8))
        _ = try without.engine.refreshOutputDevices()
        without.model.next()
        if without.model.pendingLowering == nil { without.model.next() }
        XCTAssertNotNil(without.model.pendingLowering, without.model.message ?? "")
        XCTAssertNotNil(without.model.parkedRun, "it waits for the answer")
        without.model.pendingLowering = nil
        without.model.confirmLowering()
        XCTAssertEqual(without.model.step, step, without.model.message ?? "")
        XCTAssertNil(without.model.parkedRun)
        XCTAssertTrue(levels(without).allSatisfy { $0.hasPrefix("-6.0 dB") }, "\(levels(without))")
        without.model.cancel()
        XCTAssertEqual(without.engine.speakerRoutingConfiguration, quieter)
    }

    /// Two-way on "dac", then the plain "other" with the answer given.
    private func movedToOther(_ app: App, limiter: Bool = false, _ label: String) async throws -> SpeakerRoutingConfiguration {
        try await prepare(.twoWay, app)
        var routing = Self.twoWay()
        if limiter {
            for s in routing.speakers.indices { for w in routing.speakers[s].ways.indices {
                routing.speakers[s].ways[w].limiter = RoutingLimiter(ceilingDB: -6)
            } }
            try app.profiles.replaceSelectedSystemSpeakerRouting(routing)
        }
        let first = try XCTUnwrap(app.engine.speakerRoutingConfiguration)
        chooseOther(app, label)
        app.model.next()
        XCTAssertNotNil(app.model.pendingLowering, "\(label): \(app.model.message ?? "")")
        app.model.pendingLowering = nil
        app.model.confirmLowering()
        await settled(app, label)
        XCTAssertEqual(app.model.step, .microphone, "\(label): \(app.model.message ?? "")")
        XCTAssertNil(SpeakerSetupPlanner.unfilteredDriver(from: app.engine.speakerRoutingConfiguration, to: nil), label)
        return first
    }

    /// The answer was for the speakers on the other device: back on the first one its crossover is there again.
    func testGoingBackToTheFirstDeviceBringsItsCrossoverBack() async throws {
        try requireGraduated(.multiDAC)
        for limiter in [false, true] {
            for detour in [false, true] {
                try reset()
                let label = "limiter \(limiter), detour \(detour)"
                let app = try launch()
                let first = try await movedToOther(app, limiter: limiter, label)
                for uid in detour ? ["third", "dac"] : ["dac"] {
                    app.model.open(.output)
                    app.model.chooseOutput(uid: uid)
                    app.model.next()
                    app.model.next()
                    await settled(app, label)
                    XCTAssertEqual(app.model.step, .microphone, "\(label): \(app.model.message ?? "")")
                    XCTAssertEqual(app.engine.selectedOutputDevice?.uid, uid, label)
                }
                XCTAssertNil(app.model.pendingLowering, label)
                XCTAssertEqual(Self.wiring(app.engine.speakerRoutingConfiguration), Self.wiring(first), label)
                XCTAssertEqual(app.profiles.selectedSystemProfile?.state.speakerRouting, app.engine.speakerRoutingConfiguration, label)
                app.model.cancel()
                await settled(app, label)
                XCTAssertEqual(app.engine.speakerRoutingConfiguration, first, label)
            }
        }
    }

    /// The same by way of a group that would play the first device's tweeter outputs without a filter.
    func testAGroupWithTheFirstDeviceAfterAnotherOneIsRefused() async throws {
        try requireGraduated(.multiDAC)
        let app = try launch()
        _ = try await movedToOther(app, "group")
        app.model.open(.output)
        app.model.addOutputDevice(uid: "dac")
        app.model.setOutputLeader(uid: "dac")
        app.model.next()
        XCTAssertEqual(app.model.step, .topology, app.model.message ?? "")
        app.model.chooseBass(.dspToSubOutputs)
        let before = seen(app)
        let mains = app.model.choices.arrangement?.speakers ?? []
        XCTAssertTrue(mains.contains { if case .direct(let output) = $0.feed { output.deviceUID == "dac" } else { false } }, "\(mains)")
        app.model.next()
        await settled(app, "group")
        XCTAssertEqual(app.model.step, .topology)
        XCTAssertTrue(app.model.message?.contains("without its crossover") == true, app.model.message ?? "")
        XCTAssertEqual(seen(app), before)
        app.model.cancel()
    }

    private func go(to uid: String, _ app: App, _ label: String) async {
        app.model.open(.output)
        for other in (app.model.outputGroup?.deviceUIDs ?? []) where other != uid { app.model.removeOutputDevice(uid: other) }
        app.model.chooseOutput(uid: uid)
        app.model.chooseChannelCount(2)
        app.model.next()
        app.model.next()
        if app.model.pendingLowering != nil {
            app.model.pendingLowering = nil
            app.model.confirmLowering()
        }
        await settled(app, label)
    }

    /// Several round trips, with a refused group in between: the crossover comes back every time, and Cancel ends it.
    func testSeveralRoundTripsBringTheCrossoverBackEveryTime() async throws {
        try requireGraduated(.multiDAC)
        let app = try launch()
        let first = try await movedToOther(app, limiter: true, "trips")
        for (trip, away) in ["third", "other", "third", "other", "third"].enumerated() {
            await go(to: "dac", app, "trip \(trip)")
            XCTAssertEqual(app.model.step, .microphone, "trip \(trip): \(app.model.message ?? "")")
            XCTAssertEqual(Self.wiring(app.engine.speakerRoutingConfiguration), Self.wiring(first), "trip \(trip)")
            await go(to: away, app, "trip \(trip) away")
            XCTAssertEqual(app.engine.selectedOutputDevice?.uid, away, "trip \(trip): \(app.model.message ?? "")")
            guard trip % 2 == 0 else { continue }
            let before = seen(app)
            app.model.open(.output)
            app.model.addOutputDevice(uid: "dac")
            app.model.setOutputLeader(uid: "dac")
            app.model.next()
            app.model.chooseBass(.dspToSubOutputs)
            app.model.next()
            await settled(app, "trip \(trip) group")
            XCTAssertTrue(app.model.message?.contains("without its crossover") == true, "trip \(trip): \(app.model.message ?? "")")
            XCTAssertTrue(app.model.message?.contains("cancel the setup") == true, "the way forward")
            XCTAssertEqual(seen(app), before, "trip \(trip)")
        }
        await go(to: "dac", app, "the way forward")
        XCTAssertEqual(app.model.step, .microphone, app.model.message ?? "")
        XCTAssertEqual(Self.wiring(app.engine.speakerRoutingConfiguration), Self.wiring(first))
        app.model.cancel()
        await settled(app, "cancel")
        XCTAssertEqual(app.engine.speakerRoutingConfiguration, first)
    }

    /// The user changes the first device's crossover, or takes it away, while the run is open. That choice is what comes back,
    /// by way of any number of other devices or of a group; the crossover from before the run is not.
    func testANewerChoiceOnADeviceIsNotReplacedByItsOlderCrossover() async throws {
        try requireGraduated(.multiDAC)
        for removes in [false, true] {
            for detour in [["other"], ["other", "third", "fourth", "fifth", "sixth"], ["group"]] where removes || detour != ["group"] {
                try reset()
                let label = "removes \(removes), \(detour)"
                let app = try launch(devices: ["dac", "other", "third", "fourth", "fifth", "sixth"])
                let first = try await movedToOther(app, label)
                await go(to: "dac", app, label)
                XCTAssertEqual(Self.wiring(app.engine.speakerRoutingConfiguration), Self.wiring(first), label)
                let newer: SpeakerRoutingConfiguration? = removes ? nil : Self.twoWay(crossover: 3_000)
                try app.profiles.replaceSelectedSystemSpeakerRouting(newer, lowerHighPass: .confirmed)
                for uid in detour {
                    if uid == "group" {
                        app.model.open(.output)
                        app.model.addOutputDevice(uid: "other")
                        app.model.next()
                        app.model.next()
                        await settled(app, label)
                        XCTAssertNotNil(app.engine.activeOutputGroup, "\(label): \(app.model.message ?? "")")
                    } else {
                        await go(to: uid, app, label)
                        XCTAssertEqual(app.engine.selectedOutputDevice?.uid, uid, "\(label): \(app.model.message ?? "")")
                    }
                }
                await go(to: "dac", app, label)
                XCTAssertEqual(app.model.step, .microphone, "\(label): \(app.model.message ?? "")")
                XCTAssertEqual(app.engine.selectedOutputDevice?.uid, "dac", label)
                if removes {
                    XCTAssertNil(app.engine.speakerRoutingConfiguration.flatMap { SpeakerSetupPlanner.filteredDriver(in: $0) }, label)
                } else {
                    XCTAssertEqual(Self.wiring(app.engine.speakerRoutingConfiguration), Self.wiring(newer), label)
                }
                app.model.cancel()
                await settled(app, label)
                XCTAssertEqual(app.engine.speakerRoutingConfiguration, first, "\(label): Cancel goes back to before the run")
            }
        }
    }

    /// The output is picked elsewhere in the app during the run: the crossover that is still in place is the newest one.
    func testACrossoverStillInPlaceIsNotReplacedByAnOlderOneOfTheRun() async throws {
        try requireGraduated(.multiDAC)
        let app = try launch()
        _ = try await movedToOther(app, "picker")
        await go(to: "dac", app, "picker")
        let newer = Self.twoWay(crossover: 3_000)
        try app.profiles.replaceSelectedSystemSpeakerRouting(newer, lowerHighPass: .confirmed)
        try app.engine.selectOutput(uid: "other")
        XCTAssertEqual(app.engine.speakerRoutingConfiguration, newer)
        await go(to: "dac", app, "picker")
        XCTAssertEqual(app.engine.selectedOutputDevice?.uid, "dac", app.model.message ?? "")
        XCTAssertEqual(Self.wiring(app.engine.speakerRoutingConfiguration), Self.wiring(newer))
        app.model.cancel()
        await settled(app, "picker")
    }

    /// G141: a crossover the user removes during the run stays removed, also when the output is then picked elsewhere in
    /// the app before the run changes anything. An edit that only goes back to an earlier setup says nothing about what the
    /// user wants, so then the filters come back.
    func testACrossoverRemovedOnPurposeStaysRemovedAfterTheOutputIsPickedOutsideTheSetup() async throws {
        try requireGraduated(.multiDAC)
        for consent in [HighPassConsent.confirmed, .goingBack] {
            try reset()
            let label = "\(consent)"
            let app = try launch()
            let first = try await movedToOther(app, label)
            await go(to: "dac", app, label)
            XCTAssertEqual(Self.wiring(app.engine.speakerRoutingConfiguration), Self.wiring(first), label)
            try app.profiles.replaceSelectedSystemSpeakerRouting(nil, lowerHighPass: consent)
            try app.engine.selectOutput(uid: "other")
            await go(to: "dac", app, label)
            XCTAssertEqual(app.engine.selectedOutputDevice?.uid, "dac", "\(label): \(app.model.message ?? "")")
            let filtered = app.engine.speakerRoutingConfiguration.flatMap { SpeakerSetupPlanner.filteredDriver(in: $0) }
            if consent == .confirmed {
                XCTAssertNil(filtered, label)
                XCTAssertEqual(app.model.step, .microphone, "\(label): \(app.model.message ?? "")")
            } else {
                XCTAssertNotNil(filtered, "\(label): \(app.model.message ?? "")")
            }
            app.model.cancel()
            await settled(app, label)
            XCTAssertEqual(app.engine.speakerRoutingConfiguration, first, "\(label): Cancel goes back to before the run")
        }
    }

    /// The last setup on one device alone stays, also when a newer group has the device in it.
    func testTheLastSetupOfADeviceAloneOutlastsAGroupWithIt() {
        var earlier = SystemSetupEarlierSetup(setup: SpeakerSetupState(), inEffect: true)
        func setup(_ uids: [String]) -> SpeakerSetupState {
            var state = SpeakerSetupState()
            var routing = Self.twoWay()
            for s in routing.speakers.indices {
                for w in routing.speakers[s].ways.indices { routing.speakers[s].ways[w].endpoint.deviceUID = uids[w % uids.count] }
            }
            state.routing = .captured(routing)
            return state
        }
        for uids in [["a"], ["a", "b"], ["c"], ["d"], ["e"], ["b", "c"]] { earlier.notePlayed(setup(uids)) }
        XCTAssertEqual(earlier.played?.contains { $0.playedDeviceUIDs == ["a"] }, true)
    }

    /// Coming back fails at each write: the other device plays on as it did, and never the first one without its crossover.
    func testComingBackThatFailsAnywhereLeavesNoTweeterWithoutItsCrossover() async throws {
        try requireGraduated(.multiDAC)
        var index = 0, count = 1
        while index <= count {
            try reset()
            let app = try launch()
            let first = try await movedToOther(app, "failing")
            app.model.open(.output)
            app.model.chooseOutput(uid: "dac")
            app.model.next()
            if index == 0 {
                count = writes(app) { app.model.next() }
                XCTAssertGreaterThan(count, 0)
                index += 1
                continue
            }
            let before = seen(app)
            let name = failing(index - 1, app) { app.model.next() }
            await settled(app, name)
            let live = seen(app)
            let playsFirst = app.engine.selectedOutputDevice?.uid == "dac"
            if playsFirst {
                XCTAssertEqual(Self.wiring(app.engine.speakerRoutingConfiguration), Self.wiring(first), name)
            } else {
                XCTAssertEqual(live, before, name)
            }
            index += 1
            app.model.cancel()
            await settled(app, name)
            XCTAssertEqual(app.engine.speakerRoutingConfiguration, first, name)
        }
    }

    /// G116 in Full setup: a much higher low-pass is asked like a much lower high-pass, and the answer is enough.
    func testFullSetupAsksBeforeALowPassGoesUpAlot() async throws {
        try requireGraduated(.multiDAC)
        let app = try launch()
        func routing(_ hz: Double) -> SpeakerRoutingConfiguration {
            var routing = Self.twoWay(crossover: 4_000)
            for s in routing.speakers.indices { for w in routing.speakers[s].ways.indices { routing.speakers[s].ways[w].lowPass?.cornerHz = hz } }
            return routing
        }
        try app.profiles.replaceSelectedSystemSpeakerRouting(routing(4_000))
        choose(.oneDevice, app, "G116")
        var state = SpeakerSetupState()
        state.group = .captured(Self.group(["dac", "other"]))
        state.routing = .captured(routing(1_000))
        let lower = await app.profiles.commit(state)
        XCTAssertEqual(lower.outcome, .committed)
        let before = seen(app)
        app.model.next()
        XCTAssertEqual(app.model.pendingLowering?.title, "Raise the low-pass?", app.model.message ?? "")
        XCTAssertEqual(seen(app), before, "nothing before the answer")
        app.model.pendingLowering = nil
        app.model.confirmLowering()
        await settled(app, "G116")
        XCTAssertEqual(app.model.step, .microphone, app.model.message ?? "")
        XCTAssertEqual(Self.wiring(app.engine.speakerRoutingConfiguration), Self.wiring(routing(4_000)))
        app.model.cancel()
    }

    /// Dac to other (answered) to third: the resume has another question. One answer is enough to go on with the measurements.
    func testAResumeThatHasToAskKeepsTheMeasurements() async throws {
        try requireGraduated(.multiDAC)
        let app = try launch()
        _ = try await movedToOther(app, "third")
        app.model.open(.output)
        app.model.chooseOutput(uid: "third")
        app.model.next()
        app.model.next()
        XCTAssertEqual(app.model.step, .microphone, app.model.message ?? "")
        app.model.closeForLater()
        try setSavedStep(app, .measure)

        let later = try launch()
        let before = seen(later)
        later.model.begin(preset: .full)
        XCTAssertEqual(later.model.step, .topology)
        XCTAssertNotNil(later.model.parkedRun)
        XCTAssertTrue(later.model.message?.contains("press Next to answer") == true, later.model.message ?? "")
        XCTAssertEqual(seen(later), before)
        later.model.next()
        XCTAssertEqual(later.model.pendingLowering?.kind, .crossover(from: "dac", to: "third"), later.model.message ?? "")
        later.model.pendingLowering = nil
        later.model.confirmLowering()
        XCTAssertEqual(later.model.step, .measure, later.model.message ?? "")
        XCTAssertNil(later.model.parkedRun)
        later.model.cancel()
        XCTAssertEqual(seen(later).setup, before.setup)
    }

    /// No microphone here, so the file says how far the run was: Next alone could not get there.
    private func setSavedStep(_ app: App, _ step: SystemSetupStep) throws {
        let url = app.directory.appendingPathComponent("sessions").appendingPathComponent(try XCTUnwrap(app.sessionFiles.first))
        var json = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var run = try XCTUnwrap(json["flow"] as? [String: Any])
        XCTAssertEqual(run["step"] as? String, SystemSetupStep.microphone.rawValue)
        run["step"] = step.rawValue
        json["flow"] = run
        try JSONSerialization.data(withJSONObject: json).write(to: url)
    }

    /// Another question by the time of the answer, or of the resume, is asked again.
    func testAnAnswerCountsOnlyForTheQuestionThatWasShown() async throws {
        try requireGraduated(.multiDAC)
        let app = try launch()
        try await prepare(.twoWay, app)
        chooseOther(app, "answer")
        app.model.next()
        XCTAssertNotNil(app.model.pendingLowering)
        try app.profiles.replaceSelectedSystemSpeakerRouting(Self.twoWay(crossover: 3_000))
        let now = seen(app)
        app.model.pendingLowering = nil
        app.model.confirmLowering()
        XCTAssertNotNil(app.model.pendingLowering, "the crossover changed since")
        XCTAssertEqual(seen(app), now)
        app.model.pendingLowering = nil
        app.model.confirmLowering()
        XCTAssertEqual(app.model.step, .microphone, app.model.message ?? "")
        app.model.closeForLater()

        let later = try launch()
        try later.profiles.replaceSelectedSystemSpeakerRouting(Self.twoWay(crossover: 2_500))
        let changed = seen(later)
        later.model.begin(preset: .full)
        XCTAssertEqual(later.model.step, .topology)
        XCTAssertEqual(seen(later), changed, "nothing is dropped by a resume")
        later.model.cancel()
        XCTAssertEqual(seen(later), changed)
    }

    /// With `e39.multi-dac` off Next does not touch the wiring, so nothing can be dropped: a start on the other device is
    /// refused while the crossover belongs to the first one.
    func testWithTheFlagOffAMoveToAnotherDeviceNeverDropsTheCrossover() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        flags.setEnabled(false, for: .multiDAC)
        let app = try launch()
        app.model.outputGroupsEnabled = false
        try await prepare(.twoWay, app)
        let stored = app.profiles.selectedSystemProfile?.state.speakerRouting
        chooseOther(app, "flag off")
        app.model.next()
        XCTAssertEqual(app.engine.speakerRoutingConfiguration, stored)
        XCTAssertEqual(app.profiles.selectedSystemProfile?.state.speakerRouting, app.engine.speakerRoutingConfiguration)
        XCTAssertTrue(app.engine.speakerRoutingConfiguration?.speakers.allSatisfy { $0.ways.contains { $0.highPass != nil } } == true)
        XCTAssertThrowsError(try app.engine.start())
        XCTAssertNotEqual(app.engine.lifecycleState, .running)
        app.model.cancel()
        XCTAssertTrue(app.engine.speakerRoutingConfiguration?.enabled == true)
        try app.engine.selectOutput(uid: "dac")
        XCTAssertNoThrow(try app.engine.start())
    }

    // MARK: G108: a run that waits for its device

    func testAResumeWithoutItsDeviceWaitsAndGoesOnWhenTheDeviceIsBack() async throws {
        try requireGraduated(.multiDAC)
        for how in ["the next resume", "Next in the same window", "Close and resume"] {
            try reset()
            let app = try launch()
            try await prepare(.stereoSub, app)
            let before = seen(app)
            choose(.group, app, how)
            app.model.next()
            app.model.next()
            let step = app.model.step, after = seen(app)
            app.model.closeForLater()

            let without = try launch(devices: ["dac"])
            without.model.begin(preset: .full)
            XCTAssertLessThanOrEqual(without.model.step.index, SystemSetupStep.topology.index, how)
            XCTAssertTrue(without.model.message?.contains("Your measurements are kept") == true, without.model.message ?? "")
            XCTAssertTrue(without.model.cancelNeedsConfirmation, how)
            XCTAssertEqual(seen(without).setup, before.setup, how)
            var goesOn = without
            if how == "Next in the same window" {
                without.catalog.devices = app.catalog.devices
                _ = try without.engine.refreshOutputDevices()
                without.model.next()
                if without.model.step == .topology { without.model.next() }
            } else {
                if how == "Close and resume" { without.model.closeForLater() }
                goesOn = try launch()
                goesOn.model.begin(preset: .full)
            }
            XCTAssertEqual(goesOn.model.step, step, "\(how): \(goesOn.model.message ?? "")")
            XCTAssertEqual(Self.sameButIDs(seen(goesOn).setup), Self.sameButIDs(after.setup), how)
            XCTAssertNil(goesOn.model.parkedRun, how)
            goesOn.model.cancel()
            XCTAssertEqual(seen(goesOn).setup, before.setup, how)
            XCTAssertEqual(goesOn.sessionFiles, [], how)
        }
    }

    func testOtherSpeakersEndTheWaitingRun() async throws {
        try requireGraduated(.multiDAC)
        let app = try launch()
        try await prepare(.stereoSub, app)
        choose(.group, app, "other speakers")
        app.model.next()
        app.model.closeForLater()
        let without = try launch(devices: ["dac"])
        let before = seen(without)
        without.model.begin(preset: .full)
        XCTAssertNotNil(without.model.parkedRun)
        without.model.open(.output)
        without.model.removeOutputDevice(uid: "other")
        without.model.chooseOutput(uid: "dac")
        without.model.chooseChannelCount(3)
        without.model.next()
        without.model.chooseBass(.dspToSubOutputs)
        without.model.next()
        XCTAssertEqual(without.model.step, .microphone, without.model.message ?? "")
        XCTAssertNil(without.model.parkedRun)
        without.model.cancel()
        XCTAssertEqual(seen(without), before)
    }

    /// A session file from before S6i has none of the new fields.
    func testASessionWithoutTheNewFieldsStillResumes() async throws {
        try requireGraduated(.multiDAC)
        let app = try launch()
        try await prepare(.stereoSub, app)
        let before = seen(app)
        choose(.group, app, "old session")
        app.model.next()
        app.model.closeForLater()
        let name = try XCTUnwrap(app.sessionFiles.first)
        let url = app.directory.appendingPathComponent("sessions").appendingPathComponent(name)
        var json = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        json["parked"] = nil
        var earlier = try XCTUnwrap(json["before"] as? [String: Any])
        XCTAssertNotNil(earlier["played"], "the field is there to remove")
        earlier["played"] = nil
        json["before"] = earlier
        try JSONSerialization.data(withJSONObject: json).write(to: url)
        let later = try launch()
        later.model.begin(preset: .full)
        XCTAssertEqual(later.model.step, .microphone, later.model.message ?? "")
        later.model.cancel()
        XCTAssertEqual(seen(later).setup, before.setup)
    }
}
