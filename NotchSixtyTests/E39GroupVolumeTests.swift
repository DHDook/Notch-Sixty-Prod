import AudioToolbox
import CoreAudio
import XCTest
@testable import NotchSixty

/// E39 S8 (G145): a device group plays at the app's own volume and Mute, every device's own volume stays where it is, and
/// neither forming nor leaving a group makes anything louder. Production engine paths on fake devices.
@MainActor
final class E39GroupVolumeTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private static let main: AudioDeviceID = 10, sat: AudioDeviceID = 11, other: AudioDeviceID = 12
    private let flags = FeatureFlags()
    private var suites: [String] = []

    override func setUp() async throws { flags.setEnabled(true, for: .multiDAC) }

    override func tearDown() async throws {
        flags.resetOverrides()
        suites.forEach { UserDefaults.standard.removePersistentDomain(forName: $0) }
    }

    // MARK: Fakes

    private final class Catalog: OutputDeviceCataloging {
        var devices: [AudioOutputDevice]
        init(_ devices: [AudioOutputDevice]) { self.devices = devices }
        func outputDevices() throws -> [AudioOutputDevice] { devices }
    }

    /// Devices with a volume of their own, 60 dB from bottom to top.
    private final class Volume: MasterVolumeDeviceControlling {
        struct Device {
            var level = 0.7
            var muted = false
            var hasVolume = true
            var refuses = false
            /// The bottom of its range in dB; nil: it reports no decibels.
            var rangeDB: Double? = 60
            /// It moves no lower than this.
            var floor = 0.0
        }
        var onExternalChange: (() -> Void)?
        var devices: [AudioDeviceID: Device] = [:]
        var levelWrites: [(id: AudioDeviceID, level: Double, gain: Float)] = []
        var muteWrites: [(id: AudioDeviceID, muted: Bool)] = []
        var gain: () -> Float = { 1 }

        func inspect(deviceID: AudioDeviceID) throws -> MasterVolumeDeviceSnapshot {
            let device = devices[deviceID] ?? Device()
            return MasterVolumeDeviceSnapshot(
                capabilities: MasterVolumeDeviceCapabilities(
                    volumeReadable: device.hasVolume, volumeWritable: device.hasVolume,
                    muteReadable: true, muteWritable: true),
                level: device.hasVolume ? device.level : nil, muted: device.muted,
                levelDB: device.hasVolume ? device.rangeDB.map { (device.level - 1) * $0 } : nil)
        }
        func volumeLevel(forDecibels decibels: Double, deviceID: AudioDeviceID) -> Double? {
            (devices[deviceID] ?? Device()).rangeDB.map { max(0, 1 + decibels / $0) }
        }
        func setVolume(_ level: Double, deviceID: AudioDeviceID) throws {
            levelWrites.append((deviceID, level, gain()))
            if devices[deviceID]?.refuses != true { devices[deviceID, default: Device()].level = max(level, devices[deviceID]?.floor ?? 0) }
        }
        func setMuted(_ muted: Bool, deviceID: AudioDeviceID) throws {
            muteWrites.append((deviceID, muted))
            devices[deviceID, default: Device()].muted = muted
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
        func bufferFrameSizeRange(deviceID: AudioDeviceID) throws -> ClosedRange<UInt32> { 14...4_096 }
        func bufferFrameSize(deviceID: AudioDeviceID) throws -> UInt32 { 480 }
        func setBufferFrameSize(_ value: UInt32, deviceID: AudioDeviceID) throws {}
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

    private final class Reader: DefaultOutputDeviceReading, @unchecked Sendable {
        private let lock = NSLock()
        private var value: String? = "built-in"
        var uid: String? {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
        func defaultOutputDeviceUID() -> String? { uid }
    }

    private final class Observer: DefaultOutputChangeObserving {
        func start(onChange: @escaping @Sendable () -> Void) {}
        func stop() {}
    }

    private struct Rig {
        let engine: AudioIOEngine
        let catalog: Catalog
        let volume: Volume
        let store: UserDefaultsMasterVolumeStore
        let system: Reader
        let sessions: Sessions

        @MainActor var level: Double { engine.masterVolumeConfiguration.level }
        @MainActor var gain: Float { engine.currentMasterSoftwareGain }
    }

    private final class Sessions {
        /// Each built session: the gain it was built at and the leader's own volume then.
        var built: [(gain: Float, leaderLevel: Double)] = []
    }

    // MARK: Fixtures

    private static func taper(_ level: Double) -> Float { Float(MasterVolumeConfiguration.softwareTaperGain(forLevel: level)) }

    /// The device level that sounds like `level` with the app volume `app` on top, on the fake's curve.
    private static func handedOver(_ level: Double, app: Double) -> Double {
        1 + ((level - 1) * 60 + MasterVolumeConfiguration.softwareTaperDB(forLevel: app)!) / 60
    }

    private static func routing(tweeters: String) -> SpeakerRoutingConfiguration {
        let low: UInt32 = 0, high: UInt32 = tweeters == "main" ? 2 : 0
        return SpeakerRoutingTemplate.twoWay.build(
            mains: [.init(lane: 0, name: "Left", endpoints: [PhysicalOutputEndpoint(deviceUID: "main", channelIndex: low),
                                                             PhysicalOutputEndpoint(deviceUID: tweeters, channelIndex: high)]),
                    .init(lane: 1, name: "Right", endpoints: [PhysicalOutputEndpoint(deviceUID: "main", channelIndex: low + 1),
                                                              PhysicalOutputEndpoint(deviceUID: tweeters, channelIndex: high + 1)])],
            crossoverHz: [2_000])!
    }

    private static let group = group(["main", "sat"])
    private static func group(_ uids: [String]) -> OutputGroup {
        OutputGroup(
            members: uids.map { OutputGroupMember(deviceUID: $0, detectedChannelCount: 4, channelsInUse: 4) },
            leaderUID: "main")
    }

    /// "main" at 0.7 and "sat" at 0.5 on their own volumes, "main" selected and not yet in a group.
    private func makeRig(rate: Double = 48_000, stored: Double? = nil) async throws -> Rig {
        let catalog = Catalog([(Self.main, "main"), (Self.sat, "sat"), (Self.other, "other")].map {
            AudioOutputDevice(
                deviceID: $0.0, uid: $0.1, name: $0.1, nominalSampleRate: rate,
                availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: 4)
        })
        let volume = Volume()
        volume.devices = [Self.main: .init(), Self.sat: .init(level: 0.5), Self.other: .init(level: 0.3)]
        let suite = "E39GroupVolumeTests.\(UUID().uuidString)"
        suites.append(suite)
        let store = UserDefaultsMasterVolumeStore(defaults: UserDefaults(suiteName: suite)!)
        if let stored { store.storeSoftwareVolume(MasterVolumeConfiguration(level: stored, muted: false), forOutputUID: "main") }
        let engine = AudioIOEngine(
            deviceCatalog: catalog, initialRouteConfiguration: AudioRouteConfiguration(selectedOutputUID: "main"),
            eventMonitor: Monitor(), masterVolumeController: volume, masterVolumeStore: store,
            outputBufferSizeController: Buffers())
        volume.gain = { [weak engine] in engine?.currentMasterSoftwareGain ?? 1 }
        engine.volumeSafety.isEnabled = true
        let system = Reader()
        engine.volumeSafety.monitor = DefaultOutputMonitor(reader: system, observer: Observer())
        engine.volumeSafety.membersOfOutput = { _ in [] }
        engine.recovery.groupRateController = Rates(catalog)
        _ = try engine.refreshOutputDevices()
        try engine.syncMasterVolumeMonitorToSelectedOutput()
        await engine.volumeSafety.monitor.refresh()
        let driver = FakeSatelliteDriver()
        driver.devices = catalog.devices
        driver.buffer = 480
        let sessions = Sessions()
        engine.transport.routedSessionFactoryForTesting = { request in
            sessions.built.append((request.outputGain, volume.devices[Self.main]!.level))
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
        return Rig(engine: engine, catalog: catalog, volume: volume, store: store, system: system, sessions: sessions)
    }

    private func finish(_ rig: Rig) {
        rig.engine.stop(cause: .stop)
        rig.engine.transport.routedSessionFactoryForTesting = nil
    }

    private func setMuted(_ muted: Bool, _ engine: AudioIOEngine) throws {
        var configuration = engine.masterVolumeConfiguration
        configuration.muted = muted
        try engine.applyMasterVolumeConfiguration(configuration, writeDevice: true)
    }

    // MARK: In a group

    func testAGroupPlaysAtAppVolumeAndLeavesEveryDeviceWhereItIsAtEveryRate() async throws {
        for rate in Self.rates {
            let rig = try await makeRig(rate: rate, stored: 0.5)
            try rig.engine.replaceSpeakerRoutingConfiguration(Self.routing(tweeters: "sat"))
            XCTAssertTrue(rig.engine.usesAppVolumeForGroup, "\(rate)")
            try rig.engine.start()
            defer { finish(rig) }
            XCTAssertEqual(rig.engine.lifecycleState, .running, "\(rate)")
            XCTAssertEqual(rig.sessions.built.map(\.gain), [Self.taper(0.5)], "\(rate): built at app volume")
            try rig.engine.setMasterVolumeLevel(0.4)
            XCTAssertEqual(rig.gain, Self.taper(0.4), "\(rate)")
            try setMuted(true, rig.engine)
            XCTAssertEqual(rig.gain, 0, "\(rate): Mute is a gain every device plays through")
            try setMuted(false, rig.engine)
            XCTAssertTrue(rig.volume.levelWrites.isEmpty, "\(rate)")
            XCTAssertTrue(rig.volume.muteWrites.isEmpty, "\(rate)")
            XCTAssertEqual(rig.store.restoredSoftwareVolume(forOutputUID: "main")?.level, 0.4, "\(rate)")
        }
    }

    // MARK: Forming a group

    func testAFirstGroupStartsWhereItAlreadyPlays() async throws {
        let rig = try await makeRig()
        XCTAssertEqual(rig.level, 0.7)
        rig.engine.setOutputGroup(Self.group)
        XCTAssertTrue(rig.engine.usesAppVolumeForGroup)
        XCTAssertEqual(rig.level, 1)
        XCTAssertEqual(rig.gain, 1, "nothing changes: every device keeps its own volume")
        XCTAssertEqual(rig.engine.masterVolumeCapabilities.controlMode, .softwareDSP)
        XCTAssertTrue(rig.volume.levelWrites.isEmpty)
    }

    func testAGroupComesBackAtItsStoredLevelLaunchAfterLaunch() async throws {
        let rig = try await makeRig(stored: 0.9)  // above the leader's own 0.7: the two do not limit each other
        rig.engine.setOutputGroup(Self.group)
        XCTAssertEqual(rig.level, 0.9)
        XCTAssertEqual(rig.store.restoredSoftwareVolume(forOutputUID: "main")?.level, 0.9)
    }

    func testAMutedOutputStaysMutedInAGroupUntilTheAppUnmutesIt() async throws {
        let rig = try await makeRig()
        try setMuted(true, rig.engine)
        XCTAssertEqual(rig.volume.devices[Self.main]?.muted, true)
        rig.engine.setOutputGroup(Self.group)
        XCTAssertTrue(rig.engine.masterVolumeConfiguration.muted)
        XCTAssertEqual(rig.gain, 0)
        try setMuted(false, rig.engine)
        XCTAssertEqual(rig.volume.devices[Self.main]?.muted, false, "otherwise the leader could not be unmuted")
        XCTAssertEqual(rig.gain, 1)
    }

    func testALeaderMutedElsewhereJoinsMuted() async throws {
        let rig = try await makeRig()
        rig.volume.devices[Self.main]?.muted = true
        rig.engine.setOutputGroup(Self.group)
        XCTAssertTrue(rig.engine.masterVolumeConfiguration.muted)
    }

    // MARK: Leaving a group

    func testLeavingAGroupTurnsTheDeviceDownBeforeTheGainRises() async throws {
        let rig = try await makeRig()
        rig.engine.setOutputGroup(Self.group)
        try rig.engine.setMasterVolumeLevel(0.5)
        rig.engine.setOutputGroup(nil)
        let expected = Self.handedOver(0.7, app: 0.5)
        XCTAssertEqual(rig.volume.devices[Self.main]!.level, expected, accuracy: 1e-9)
        XCTAssertEqual(rig.level, expected, accuracy: 1e-9)
        XCTAssertFalse(rig.engine.usesAppVolumeForGroup)
        XCTAssertEqual(rig.engine.masterVolumeCapabilities.controlMode, .device)
        XCTAssertEqual(rig.gain, 1)
        XCTAssertEqual(rig.volume.levelWrites.map(\.gain), [Self.taper(0.5)], "written while the app gain was still on")
    }

    func testLeavingAGroupAtFullLevelWritesNothing() async throws {
        let rig = try await makeRig()
        rig.engine.setOutputGroup(Self.group)
        rig.engine.setOutputGroup(nil)
        XCTAssertEqual(rig.level, 0.7)
        XCTAssertTrue(rig.volume.levelWrites.isEmpty)
    }

    func testLeavingAMutedGroupStaysMuted() async throws {
        let rig = try await makeRig()
        rig.engine.setOutputGroup(Self.group)
        try setMuted(true, rig.engine)
        rig.engine.setOutputGroup(nil)
        XCTAssertTrue(rig.engine.masterVolumeConfiguration.muted)
        XCTAssertEqual(rig.volume.devices[Self.main]?.muted, true)
    }

    func testADeviceThatDoesNotTakeTheLowerVolumeKeepsAppVolume() async throws {
        let rig = try await makeRig()
        rig.engine.setOutputGroup(Self.group)
        try rig.engine.setMasterVolumeLevel(0.5)
        rig.volume.devices[Self.main]?.refuses = true
        rig.engine.setOutputGroup(nil)
        XCTAssertEqual(rig.engine.masterVolumeCapabilities.controlMode, .softwareDSP)
        XCTAssertEqual(rig.gain, Self.taper(0.5), "no jump")
        XCTAssertEqual(rig.level, 0.5)
        XCTAssertEqual(rig.engine.lastErrorDescription?.contains("could not turn main itself down"), true)

        rig.volume.devices[Self.main]?.refuses = false
        rig.engine.handleMasterVolumeDeviceChange()
        XCTAssertEqual(rig.engine.masterVolumeCapabilities.controlMode, .device)
        XCTAssertEqual(rig.level, Self.handedOver(0.7, app: 0.5), accuracy: 1e-9)
    }

    func testChangingFromAGroupToOneDeviceWhilePlayingNeverBuildsLouder() async throws {
        let rig = try await makeRig()
        try rig.engine.replaceSpeakerRoutingConfiguration(Self.routing(tweeters: "sat"))
        try rig.engine.start()
        defer { finish(rig) }
        try rig.engine.setMasterVolumeLevel(0.5)
        try rig.engine.replaceSpeakerRoutingConfiguration(Self.routing(tweeters: "main"))
        let deadline = Date().addingTimeInterval(3)
        while rig.sessions.built.count < 2, Date() < deadline { try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(rig.sessions.built.count, 2)
        // The device is muted for the crossover while the session is built: it is built at the app's level, and the device
        // is turned down before that level is let go.
        XCTAssertEqual(rig.sessions.built.last?.gain, Self.taper(0.5))
        while rig.gain < 1, Date() < deadline { try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(rig.gain, 1)
        XCTAssertEqual(rig.level, Self.handedOver(0.7, app: 0.5), accuracy: 1e-9)
        XCTAssertTrue(rig.volume.levelWrites.filter { $0.0 == Self.main }.allSatisfy { $0.2 <= Self.taper(0.5) })
        XCTAssertFalse(rig.engine.usesAppVolumeForGroup)
    }

    func testAnotherOutputAfterAGroupKeepsItsOwnVolume() async throws {
        let rig = try await makeRig()
        rig.engine.setOutputGroup(Self.group)
        try rig.engine.setMasterVolumeLevel(0.5)
        rig.engine.setOutputGroup(nil)
        try rig.engine.selectOutput(uid: "other")
        XCTAssertEqual(rig.level, 0.3)
        XCTAssertFalse(rig.engine.usesAppVolumeForGroup)
    }

    func testAFormerMemberPlayedLaterIsNoLouderThanInTheGroup() async throws {
        let rig = try await makeRig()
        rig.engine.setOutputGroup(Self.group)
        try rig.engine.setMasterVolumeLevel(0.5)
        try setMuted(true, rig.engine)
        rig.engine.setOutputGroup(nil)
        XCTAssertEqual(rig.volume.devices[Self.sat]?.level, 0.5, "untouched until it is played")
        try rig.engine.selectOutput(uid: "sat")
        XCTAssertEqual(rig.volume.devices[Self.sat]!.level, Self.handedOver(0.5, app: 0.5), accuracy: 1e-9)
        XCTAssertEqual(rig.volume.devices[Self.sat]?.muted, true)
        XCTAssertTrue(rig.engine.masterVolumeConfiguration.muted)
    }

    func testADeviceThatCannotBeShownToBeAsQuietKeepsAppVolume() async throws {
        for range in [nil, 10.0] as [Double?] {  // no decibels, or a range that ends above the level
            let rig = try await makeRig()
            rig.volume.devices[Self.main]?.rangeDB = range
            rig.engine.setOutputGroup(Self.group)
            try rig.engine.setMasterVolumeLevel(0.2)
            rig.engine.setOutputGroup(nil)
            XCTAssertEqual(rig.gain, Self.taper(0.2), "\(String(describing: range))")
            XCTAssertEqual(rig.engine.masterVolumeCapabilities.controlMode, .softwareDSP)
        }
    }

    func testAMuteWrittenByARefusedHandoverComesOffAgain() async throws {
        let rig = try await makeRig()
        rig.engine.setOutputGroup(Self.group)
        try rig.engine.setMasterVolumeLevel(0.5)
        try setMuted(true, rig.engine)
        rig.volume.devices[Self.main]?.refuses = true
        rig.engine.setOutputGroup(nil)
        XCTAssertEqual(rig.volume.devices[Self.main]?.muted, true)
        rig.engine.handleMasterVolumeDeviceChange()
        XCTAssertEqual(rig.engine.lastErrorDescription?.contains("could not turn main itself down"), true)
        try setMuted(false, rig.engine)
        XCTAssertEqual(rig.volume.devices[Self.main]?.muted, false)
    }

    func testAMemberDroppedFromAGroupThatStaysOneIsOwedTheLevel() async throws {
        let rig = try await makeRig()
        rig.engine.setOutputGroup(Self.group(["main", "sat", "other"]))
        try rig.engine.setMasterVolumeLevel(0.5)
        rig.engine.setOutputGroup(Self.group)
        try rig.engine.setMasterVolumeLevel(0.9)
        rig.engine.setOutputGroup(nil)
        try rig.engine.selectOutput(uid: "other")
        XCTAssertEqual(rig.volume.devices[Self.other]!.level, Self.handedOver(0.3, app: 0.5), accuracy: 1e-9)
    }

    func testARetryNeverTakesTheLevelOffTwice() async throws {
        let rig = try await makeRig()
        rig.engine.setOutputGroup(Self.group)
        try rig.engine.setMasterVolumeLevel(0.5)
        rig.volume.devices[Self.main]?.floor = 0.6
        rig.engine.setOutputGroup(nil)
        XCTAssertEqual(rig.engine.masterVolumeCapabilities.controlMode, .softwareDSP)
        rig.volume.devices[Self.main]?.floor = 0
        rig.engine.handleMasterVolumeDeviceChange()
        XCTAssertEqual(rig.level, Self.handedOver(0.7, app: 0.5), accuracy: 1e-9)
    }

    // MARK: E30 volume safety on a group

    func testAMemberThatIsAMacOSOutputLocksTheGroupVolume() async throws {
        let rig = try await makeRig(stored: 0.5)
        rig.system.uid = "sat"
        await rig.engine.volumeSafety.monitor.refresh()
        rig.engine.setOutputGroup(Self.group)
        await rig.engine.volumeSafety.monitor.refresh()
        XCTAssertNotNil(rig.engine.volumeLockReason)
        XCTAssertEqual(rig.level, 0.5, "held, not moved to 0 dB")
        XCTAssertThrowsError(try rig.engine.setMasterVolumeLevel(0.8))
        XCTAssertEqual(rig.gain, Self.taper(0.5))
    }

    func testTheMaximumLevelHoldsForTheWholeGroup() async throws {
        let rig = try await makeRig()
        rig.engine.setOutputGroup(Self.group)
        try rig.engine.setVolumeLimit(-20)
        let limit = MasterVolumeConfiguration.level(forSoftwareTaperDB: -20)
        XCTAssertEqual(rig.level, limit, accuracy: 1e-9)
        try rig.engine.setMasterVolumeLevel(1)
        XCTAssertEqual(rig.level, limit, accuracy: 1e-9)
        XCTAssertTrue(rig.volume.levelWrites.isEmpty)
    }
}
