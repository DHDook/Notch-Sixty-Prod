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
        DriverPathForTests.release()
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
            /// It moves no higher than this.
            var ceiling = 1.0
            /// Its steps end this much above what was asked.
            var roundsUp = 0.0
        }
        var onExternalChange: (() -> Void)?
        var devices: [AudioDeviceID: Device] = [:]
        var levelWrites: [(id: AudioDeviceID, level: Double, gain: Float)] = []
        var muteWrites: [(id: AudioDeviceID, muted: Bool)] = []
        var gain: () -> Float = { 1 }
        var unreadable: Set<AudioDeviceID> = []
        var keepsMute: Set<AudioDeviceID> = []
        var willWriteLevel: (AudioDeviceID) -> Void = { _ in }

        func inspect(deviceID: AudioDeviceID) throws -> MasterVolumeDeviceSnapshot {
            if unreadable.contains(deviceID) { throw CocoaError(.fileReadUnknown) }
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
            willWriteLevel(deviceID)
            levelWrites.append((deviceID, level, gain()))
            let device = devices[deviceID] ?? Device()
            if !device.refuses {
                devices[deviceID, default: Device()].level = min(max(level + device.roundsUp, device.floor), device.ceiling)
            }
        }
        func setMuted(_ muted: Bool, deviceID: AudioDeviceID) throws {
            muteWrites.append((deviceID, muted))
            if !keepsMute.contains(deviceID) { devices[deviceID, default: Device()].muted = muted }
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
        func bufferFrameSizeRange(deviceID: AudioDeviceID) throws -> ClosedRange<UInt32> {
            deviceID == 11 ? 14...1_024 : 14...4_096  // "sat" takes less
        }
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
        var owner: pid_t?
        func exclusiveAccessOwner(of deviceID: AudioDeviceID) -> pid_t? { deviceID == 10 ? owner : nil }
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
        let monitor: Monitor

        @MainActor var level: Double { engine.masterVolumeConfiguration.level }
        @MainActor var gain: Float { engine.currentMasterSoftwareGain }
    }

    private final class Sessions {
        /// Each built session: the gain it was built at and the leader's own volume then.
        var built: [(gain: Float, leaderLevel: Double)] = []
        var fails = false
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
    private func makeRig(
        rate: Double = 48_000, stored: Double? = nil, main: Double = 0.7, sat: Double = 0.5, defaults: String? = nil
    ) async throws -> Rig {
        let catalog = Catalog([(Self.main, "main"), (Self.sat, "sat"), (Self.other, "other")].map {
            AudioOutputDevice(
                deviceID: $0.0, uid: $0.1, name: $0.1, nominalSampleRate: rate,
                availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: 4)
        })
        let volume = Volume()
        volume.devices = [Self.main: .init(level: main), Self.sat: .init(level: sat), Self.other: .init(level: 0.3)]
        let suite = defaults ?? testSuiteName("E39GroupVolumeTests.\(UUID().uuidString)")
        suites.append(suite)
        let store = UserDefaultsMasterVolumeStore(defaults: UserDefaults(suiteName: suite)!)
        if let stored { store.storeSoftwareVolume(MasterVolumeConfiguration(level: stored, muted: false), forOutputUID: "main") }
        let monitor = Monitor()
        let engine = AudioIOEngine(
            deviceCatalog: catalog, initialRouteConfiguration: AudioRouteConfiguration(selectedOutputUID: "main"),
            eventMonitor: monitor, masterVolumeController: volume, masterVolumeStore: store,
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
            if sessions.fails { throw CocoaError(.fileWriteUnknown) }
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
        return Rig(engine: engine, catalog: catalog, volume: volume, store: store, system: system, sessions: sessions, monitor: monitor)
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
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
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

    // MARK: Buffer size

    /// G13: a follower that cannot take the chosen buffer size is named in Settings.
    func testAFollowerThatTakesAnotherBufferSizeIsNamed() async throws {
        try requireGraduated(.multiDAC)
        let rig = try await makeRig()
        rig.engine.setOutputGroup(Self.group)
        rig.engine.setOutputBufferPreference(.fixed(512))
        let first = try XCTUnwrap(rig.catalog.devices.first { $0.uid == "main" })
        _ = try rig.engine.prepareOutputGroup(for: first)
        XCTAssertTrue(rig.engine.outputBufferSettingsState()?.note?.hasSuffix("sat uses 512 frames.") == true)
        rig.engine.setOutputBufferPreference(.fixed(2_048))
        let main = try XCTUnwrap(rig.catalog.devices.first { $0.uid == "main" })
        let leader = try rig.engine.prepareOutputGroup(for: main)
        rig.engine.applyUserOutputBuffer(to: leader)
        let note = try XCTUnwrap(rig.engine.outputBufferSettingsState()?.note)
        XCTAssertEqual(note, "sat: This device takes 14 to 1024 frames, so 1024 is used.")
        rig.engine.setOutputGroup(nil)
        rig.engine.applyUserOutputBuffer(to: main)
        XCTAssertNil(rig.engine.outputBufferSettingsState()?.note)
    }

    // MARK: Forming a group

    func testAFirstGroupStartsWhereItAlreadyPlays() async throws {
        try requireGraduated(.multiDAC)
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
        try requireGraduated(.multiDAC)
        let rig = try await makeRig(stored: 0.9)  // above the leader's own 0.7: the two do not limit each other
        rig.engine.setOutputGroup(Self.group)
        XCTAssertEqual(rig.level, 0.9)
        XCTAssertEqual(rig.store.restoredSoftwareVolume(forOutputUID: "main")?.level, 0.9)
    }

    func testAMutedOutputStaysMutedInAGroupUntilTheAppUnmutesIt() async throws {
        try requireGraduated(.multiDAC)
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
        try requireGraduated(.multiDAC)
        let rig = try await makeRig()
        rig.volume.devices[Self.main]?.muted = true
        rig.engine.setOutputGroup(Self.group)
        XCTAssertTrue(rig.engine.masterVolumeConfiguration.muted)
    }

    // MARK: Leaving a group

    func testLeavingAGroupTurnsTheDeviceDownBeforeTheGainRises() async throws {
        try requireGraduated(.multiDAC)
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
        try requireGraduated(.multiDAC)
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
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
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

    /// The crossover gap mutes the device itself while the session is rebuilt, and takes that mute off again.
    func testLeavingAMutedGroupWhilePlayingStaysSilentThroughTheCrossoverGap() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let rig = try await makeRig()
        try rig.engine.replaceSpeakerRoutingConfiguration(Self.routing(tweeters: "sat"))
        try rig.engine.start()
        defer { finish(rig) }
        try rig.engine.setMasterVolumeLevel(0.5)
        try setMuted(true, rig.engine)
        try rig.engine.replaceSpeakerRoutingConfiguration(Self.routing(tweeters: "main"))
        try await waitForRunning(rig, sessions: 2)
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(rig.engine.masterVolumeConfiguration.muted)
        XCTAssertTrue(rig.gain == 0 || rig.volume.devices[Self.main]?.muted == true)
        XCTAssertTrue(rig.sessions.built.dropFirst().allSatisfy { $0.gain <= Self.taper(0.5) })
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
        try requireGraduated(.multiDAC)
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
        try requireGraduated(.multiDAC)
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
        try requireGraduated(.multiDAC)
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
        try requireGraduated(.multiDAC)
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
        try requireGraduated(.multiDAC)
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

    /// What the fake main device is heard at: its own volume, and the app volume while that is on.
    private func playingDB(_ rig: Rig) -> Double {
        let device = (rig.volume.devices[Self.main]!.level - 1) * 60
        return rig.engine.masterVolumeCapabilities.controlMode == .device
            ? device : device + MasterVolumeConfiguration.softwareTaperDB(forLevel: rig.level)!
    }

    func testARetriedHandoverIsNeverLouderThanJustBeforeIt() async throws {
        try requireGraduated(.multiDAC)
        // How the first try fails, and what the user then does with the device's own volume.
        let cases: [(name: String, refuses: Bool, floor: Double, turnedTo: Double?)] = [
            ("unchanged", true, 0, nil), ("turned down", true, 0, 0.5), ("turned up", true, 0, 0.9),
            ("partial write, turned down", false, 0.6, 0.55), ("partial write, turned up", false, 0.6, 0.9),
            ("turned down to what was asked", true, 0, Self.handedOver(0.7, app: 0.5)),
        ]
        for test in cases {
            for stillRefused in [false, true] {
                let rig = try await makeRig()
                rig.engine.setOutputGroup(Self.group)
                try rig.engine.setMasterVolumeLevel(0.5)
                rig.volume.devices[Self.main]?.refuses = test.refuses
                rig.volume.devices[Self.main]?.floor = test.floor
                rig.engine.setOutputGroup(nil)
                XCTAssertEqual(rig.engine.masterVolumeCapabilities.controlMode, .softwareDSP, test.name)
                if let level = test.turnedTo { rig.volume.devices[Self.main]?.level = level }
                rig.volume.devices[Self.main]?.floor = 0
                rig.volume.devices[Self.main]?.refuses = stillRefused
                let before = playingDB(rig)
                rig.engine.handleMasterVolumeDeviceChange()
                XCTAssertLessThanOrEqual(playingDB(rig), before + 0.5, "\(test.name), refused \(stillRefused)")
                if !stillRefused {
                    XCTAssertEqual(rig.engine.masterVolumeCapabilities.controlMode, .device, test.name)
                    XCTAssertEqual(
                        rig.level, Self.handedOver(test.turnedTo ?? 0.7, app: 0.5), accuracy: 1e-9, test.name)
                }
            }
        }
    }

    // MARK: A group whose volume cannot be taken

    func testAGroupWhoseVolumeCannotBeReadIsNotStarted() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let rig = try await makeRig(stored: 0.5)
        defer { finish(rig) }
        rig.volume.unreadable = [Self.main]
        try? rig.engine.replaceSpeakerRoutingConfiguration(Self.routing(tweeters: "sat"))
        rig.engine.setOutputGroup(Self.group)
        XCTAssertThrowsError(try rig.engine.start())
        XCTAssertTrue(rig.sessions.built.isEmpty, "a session here would play at full app gain")
        rig.volume.unreadable = []
        rig.engine.stop(cause: .stop)  // out of the failed state
        try rig.engine.start()
        XCTAssertEqual(rig.sessions.built.map(\.gain), [Self.taper(0.5)])
    }

    func testANewLeaderThatCannotBeReadOrWasNotThereDoesNotRaiseTheGroup() async throws {
        try requireGraduated(.multiDAC)
        for leaderGoes in [false, true] {
            let rig = try await makeRig()
            rig.store.storeSoftwareVolume(MasterVolumeConfiguration(level: 1, muted: false), forOutputUID: "sat")
            rig.engine.setOutputGroup(Self.group)
            try rig.engine.setMasterVolumeLevel(0.2)
            if leaderGoes {
                rig.catalog.devices = rig.catalog.devices.filter { $0.uid != "main" }
                rig.engine.handleDeviceListChanged()
            } else {
                rig.volume.unreadable = [Self.sat]
            }
            rig.engine.setOutputGroup(OutputGroup(members: Self.group.members, leaderUID: "sat"))
            XCTAssertEqual(rig.level, 0.2, "\(leaderGoes)")
            XCTAssertEqual(rig.gain, Self.taper(0.2), "\(leaderGoes)")
            rig.volume.unreadable = []
            rig.engine.handleMasterVolumeDeviceChange()
            XCTAssertEqual(rig.level, 0.2, "\(leaderGoes)")
        }
    }

    // MARK: Hardware mutes

    func testAMemberStaysOnTheMuteListUntilItReadsUnmuted() async throws {
        try requireGraduated(.multiDAC)
        let rig = try await makeRig()
        try setMuted(true, rig.engine)
        rig.engine.setOutputGroup(Self.group)
        rig.volume.unreadable = [Self.main]
        rig.volume.keepsMute = [Self.main]
        try setMuted(false, rig.engine)
        XCTAssertEqual(rig.volume.devices[Self.main]?.muted, true)
        rig.volume.unreadable = []
        rig.volume.keepsMute = []
        rig.engine.handleDeviceListChanged()
        XCTAssertEqual(rig.volume.devices[Self.main]?.muted, false)
    }

    func testAMemberAwayAtUnmuteIsUnmutedWhenItComesBack() async throws {
        try requireGraduated(.multiDAC)
        let rig = try await makeRig()
        try rig.engine.selectOutput(uid: "sat")
        try setMuted(true, rig.engine)
        rig.engine.setOutputGroup(Self.group)
        XCTAssertEqual(rig.volume.devices[Self.sat]?.muted, true)
        let all = rig.catalog.devices
        rig.catalog.devices = all.filter { $0.uid != "sat" }
        rig.engine.handleDeviceListChanged()
        try setMuted(false, rig.engine)
        XCTAssertEqual(rig.volume.devices[Self.sat]?.muted, true)
        rig.catalog.devices = all
        rig.engine.handleDeviceListChanged()
        XCTAssertEqual(rig.volume.devices[Self.sat]?.muted, false)
    }

    func testAnUnmuteNeverReachesADeviceNoLongerInUse() async throws {
        let rig = try await makeRig()
        rig.engine.setOutputGroup(Self.group)
        try rig.engine.setMasterVolumeLevel(0.5)
        try setMuted(true, rig.engine)
        rig.volume.devices[Self.main]?.refuses = true
        rig.engine.setOutputGroup(nil)
        try rig.engine.selectOutput(uid: "other")
        rig.volume.muteWrites = []
        try setMuted(false, rig.engine)
        rig.engine.handleDeviceListChanged()
        XCTAssertFalse(rig.volume.muteWrites.contains { $0.id == Self.main })
    }

    // MARK: A group that is interrupted or changes

    private func startedGroup() async throws -> Rig {
        let rig = try await makeRig(stored: 0.5)
        try rig.engine.replaceSpeakerRoutingConfiguration(Self.routing(tweeters: "sat"))
        try rig.engine.start()
        XCTAssertEqual(rig.engine.lifecycleState, .running)
        return rig
    }

    private func waitForRunning(_ rig: Rig, sessions: Int) async throws {
        for _ in 0..<500 where rig.engine.lifecycleState != .running || rig.sessions.built.count < sessions {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(rig.engine.lifecycleState, .running)
        XCTAssertEqual(rig.sessions.built.count, sessions)
    }

    private func assertStillAtAppVolume(_ rig: Rig, line: UInt = #line) {
        XCTAssertEqual(rig.level, 0.5, line: line)
        XCTAssertEqual(rig.gain, Self.taper(0.5), line: line)
        XCTAssertEqual(rig.sessions.built.map(\.gain), rig.sessions.built.map { _ in Self.taper(0.5) }, line: line)
        XCTAssertTrue(rig.volume.levelWrites.isEmpty, line: line)
    }

    func testAnUnpluggedLeaderComesBackAtTheSameVolume() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let rig = try await startedGroup()
        defer { finish(rig) }
        let all = rig.catalog.devices
        rig.catalog.devices = all.filter { $0.uid != "main" }
        rig.engine.handleDeviceListChanged()
        XCTAssertEqual(rig.engine.lifecycleState, .recoveringOutput)
        rig.catalog.devices = all
        rig.engine.handleDeviceListChanged()
        try await waitForRunning(rig, sessions: 2)
        assertStillAtAppVolume(rig)
    }

    func testARateRebuildKeepsTheGroupVolume() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let rig = try await startedGroup()
        defer { finish(rig) }
        rig.engine.scheduleSampleRateReconfiguration(settleDelay: 0)
        try await waitForRunning(rig, sessions: 2)
        assertStillAtAppVolume(rig)
    }

    func testAFailedBuildLeavesTheGroupVolumeAndEveryDeviceAlone() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let rig = try await makeRig(stored: 0.5)
        defer { finish(rig) }
        try rig.engine.replaceSpeakerRoutingConfiguration(Self.routing(tweeters: "sat"))
        rig.sessions.fails = true
        XCTAssertThrowsError(try rig.engine.start())
        XCTAssertEqual(rig.level, 0.5)
        XCTAssertEqual(rig.gain, Self.taper(0.5))
        XCTAssertTrue(rig.volume.levelWrites.isEmpty)
        rig.sessions.fails = false
        try rig.engine.start()
        assertStillAtAppVolume(rig)
    }

    func testAnExclusiveHoldGivesTheGroupBackNoLouder() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let rig = try await startedGroup()
        defer { finish(rig) }
        rig.monitor.owner = getppid()
        rig.engine.handleSelectedOutputExclusiveAccessChanged()
        XCTAssertEqual(rig.engine.lifecycleState, .outputHeldByAnotherApp)
        rig.monitor.owner = -1
        rig.engine.handleSelectedOutputExclusiveAccessChanged()
        try await waitForRunning(rig, sessions: 2)
        XCTAssertEqual(rig.level, 0.5)
        XCTAssertEqual(rig.gain, Self.taper(0.5))
        XCTAssertEqual(rig.sessions.built.map(\.gain), [Self.taper(0.5), Self.taper(0.5)])
        XCTAssertEqual(rig.volume.devices[Self.main]?.level, 0.7)
        XCTAssertEqual(rig.volume.devices[Self.main]?.muted, false)
        XCTAssertEqual(rig.volume.devices[Self.sat]?.level, 0.5)
    }

    func testStopAndStartAfterLeavingKeepTheHandedOverVolume() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let rig = try await startedGroup()
        defer { finish(rig) }
        rig.engine.stop(cause: .stop)
        try rig.engine.replaceSpeakerRoutingConfiguration(Self.routing(tweeters: "main"))
        let expected = Self.handedOver(0.7, app: 0.5)
        for _ in 0..<2 {
            try? rig.engine.start()
            rig.engine.stop(cause: .stop)
            XCTAssertEqual(rig.volume.devices[Self.main]!.level, expected, accuracy: 1e-9)
            XCTAssertEqual(rig.gain, 1)
        }
        XCTAssertEqual(rig.volume.levelWrites.count, 1)
    }

    func testALeaderChangeKeepsAppVolumeAndTheOldLeaderIsStillHandedTheLevel() async throws {
        try requireGraduated(.multiDAC)
        let rig = try await makeRig()
        rig.engine.setOutputGroup(Self.group)
        try rig.engine.setMasterVolumeLevel(0.5)
        rig.engine.setOutputGroup(OutputGroup(members: Self.group.members, leaderUID: "sat"))
        XCTAssertEqual(rig.engine.selectedOutputDevice?.uid, "sat")
        XCTAssertEqual(rig.level, 0.5)
        XCTAssertEqual(rig.gain, Self.taper(0.5))
        XCTAssertTrue(rig.volume.levelWrites.isEmpty)
        rig.engine.setOutputGroup(nil)  // "main" is the selection again; "sat" led only while the group stood
        XCTAssertEqual(rig.engine.selectedOutputDevice?.uid, "main")
        XCTAssertEqual(rig.volume.devices[Self.main]!.level, Self.handedOver(0.7, app: 0.5), accuracy: 1e-9)
        XCTAssertEqual(rig.volume.devices[Self.sat]!.level, 0.5, "handed over when it is next selected")
        try rig.engine.selectOutput(uid: "sat")
        XCTAssertEqual(rig.volume.devices[Self.sat]!.level, Self.handedOver(0.5, app: 0.5), accuracy: 1e-9)
    }

    func testALeaderThatPlaysNothingKeepsItsOwnVolumeInARoutedGroup() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let rig = try await makeRig(stored: 0.5)
        defer { finish(rig) }
        rig.engine.setOutputGroup(Self.group(["main", "sat", "other"]))
        let speakers = [("Left", UInt32(0)), ("Right", UInt32(1))].map { name, channel in
            SpeakerRoutingTemplate.Main(lane: Int(channel), name: name, endpoints: [
                PhysicalOutputEndpoint(deviceUID: "sat", channelIndex: channel),
                PhysicalOutputEndpoint(deviceUID: "other", channelIndex: channel)])
        }
        try rig.engine.replaceSpeakerRoutingConfiguration(
            XCTUnwrap(SpeakerRoutingTemplate.twoWay.build(mains: speakers, crossoverHz: [2_000])))
        try rig.engine.start()
        assertStillAtAppVolume(rig)
        XCTAssertEqual(rig.volume.devices[Self.main]?.level, 0.7)
        XCTAssertEqual(rig.volume.devices[Self.main]?.muted, false)
    }

    // MARK: E30 volume safety on a group

    func testAMemberThatIsAMacOSOutputWarnsAndTheGroupVolumeStillMoves() async throws {
        try requireGraduated(.multiDAC)
        let rig = try await makeRig(stored: 0.5)
        rig.system.uid = "sat"
        await rig.engine.volumeSafety.monitor.refresh()
        rig.engine.setOutputGroup(Self.group)
        await rig.engine.volumeSafety.monitor.refresh()
        XCTAssertEqual(rig.engine.softwareVolumeWarningUID, "sat")
        XCTAssertEqual(rig.level, 0.5, "not moved to 0 dB")
        for level in [0.8, 0.3] {
            try rig.engine.setMasterVolumeLevel(level)
            XCTAssertEqual(rig.gain, Self.taper(level))
        }
        XCTAssertTrue(rig.volume.levelWrites.isEmpty, "the devices keep their own volume")
    }

    func testTheMaximumLevelHoldsForTheWholeGroup() async throws {
        try requireGraduated(.multiDAC)
        let rig = try await makeRig()
        rig.engine.setOutputGroup(Self.group)
        try rig.engine.setVolumeLimit(-20)
        let limit = MasterVolumeConfiguration.level(forSoftwareTaperDB: -20)
        XCTAssertEqual(rig.level, limit, accuracy: 1e-9)
        try rig.engine.setMasterVolumeLevel(1)
        XCTAssertEqual(rig.level, limit, accuracy: 1e-9)
        XCTAssertTrue(rig.volume.levelWrites.isEmpty)
    }

    // MARK: The same group again (G148)

    /// main and sat with their tweeters on sat, played at `app`, then taken apart while stopped: main is turned down.
    private func turnedDown(app: Double = 0.5) async throws -> Rig {
        let rig = try await makeRig(stored: 0.5)
        try rig.engine.replaceSpeakerRoutingConfiguration(Self.routing(tweeters: "sat"))
        try rig.engine.setMasterVolumeLevel(app)
        try formApart(rig, grouped: false)
        XCTAssertEqual(rig.volume.devices[Self.main]!.level, Self.handedOver(0.7, app: app), accuracy: 1e-9)
        rig.volume.levelWrites = []
        return rig
    }

    private func formApart(_ rig: Rig, grouped: Bool) throws {
        try rig.engine.replaceSpeakerRoutingConfiguration(Self.routing(tweeters: grouped ? "sat" : "main"))
    }

    private func mainLevel(_ rig: Rig) -> Double { rig.volume.devices[Self.main]!.level }

    func testTheSameGroupFormedAgainPutsTheVolumeBackOnlyOnceItPlays() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let rig = try await turnedDown()
        let lowered = mainLevel(rig)
        try formApart(rig, grouped: true)
        XCTAssertEqual(mainLevel(rig), lowered, "nothing rises before the group plays")
        XCTAssertEqual(rig.level, 0.5)
        try rig.engine.start()
        defer { finish(rig) }
        XCTAssertEqual(mainLevel(rig), 0.7, accuracy: 1e-9)
        XCTAssertEqual(rig.sessions.built.map(\.leaderLevel), [lowered], "written after the session was built")
        XCTAssertEqual(rig.volume.levelWrites.map(\.id), [Self.main])
        XCTAssertEqual(rig.volume.levelWrites.map(\.gain), [Self.taper(0.5)], "under the app level")
        XCTAssertEqual(rig.gain, Self.taper(0.5))
    }

    func testTheContourHearsOfTheLouderVolumeBeforeTheDeviceGetsIt() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let rig = try await turnedDown()
        try formApart(rig, grouped: true)
        var heard: [Double?] = []
        rig.volume.willWriteLevel = { [weak engine = rig.engine] _ in
            MainActor.assumeIsolated { heard.append(engine?.seatDeviceVolumeDB) }
        }
        try rig.engine.start()
        defer { finish(rig) }
        XCTAssertEqual(heard.count, 1)
        XCTAssertEqual(try XCTUnwrap(heard.first ?? nil), (0.7 - 1) * 60, accuracy: 1e-9)
    }

    func testAQuieterAppLevelKeepsTheVolumeComingBackAndALouderOneDoesNot() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        for (level, restored) in [(0.3, true), (0.8, false)] {
            let rig = try await turnedDown()
            let lowered = mainLevel(rig)
            try formApart(rig, grouped: true)
            try rig.engine.setMasterVolumeLevel(level)
            try rig.engine.start()
            XCTAssertEqual(mainLevel(rig), restored ? 0.7 : lowered, accuracy: 1e-9, "\(level)")
            XCTAssertEqual(rig.level, level)
            finish(rig)
        }
    }

    func testTheGroupStartsNoLouderThanTheLevelThatWasTakenOff() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let rig = try await turnedDown()
        rig.store.storeSoftwareVolume(MasterVolumeConfiguration(level: 1, muted: false), forOutputUID: "main")
        try formApart(rig, grouped: true)
        XCTAssertEqual(rig.level, 0.5)
        try rig.engine.start()
        defer { finish(rig) }
        XCTAssertEqual(mainLevel(rig), 0.7, accuracy: 1e-9)
    }

    func testAVolumeSomebodyChangedIsLeftAlone() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        for noticed in [true, false] {
            let rig = try await turnedDown()
            let lowered = mainLevel(rig)
            rig.volume.devices[Self.main]?.level = 0.4
            if noticed {
                rig.engine.handleMasterVolumeDeviceChange()
                rig.volume.devices[Self.main]?.level = lowered  // and back: still somebody's own choice
                rig.engine.handleMasterVolumeDeviceChange()
            }
            let chosen = mainLevel(rig)
            try formApart(rig, grouped: true)
            try rig.engine.start()
            XCTAssertEqual(mainLevel(rig), chosen, "noticed \(noticed)")
            finish(rig)
        }
    }

    func testAVolumeThatDoesNotComeBackExactlyIsPutDownAgain() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let cases: [(name: String, change: (inout Volume.Device) -> Void)] = [
            ("refused", { $0.refuses = true }), ("lands short", { $0.ceiling = 0.65 }),
            ("rounds up", { $0.roundsUp = 0.04 }),
        ]
        for test in cases {
            let rig = try await turnedDown()
            let lowered = mainLevel(rig)
            try formApart(rig, grouped: true)
            test.change(&rig.volume.devices[Self.main]!)
            try rig.engine.start()
            XCTAssertLessThanOrEqual(mainLevel(rig), lowered + 1e-9, test.name)
            // Never tried again.
            rig.volume.devices[Self.main] = .init(level: mainLevel(rig))
            rig.engine.stop(cause: .stop)
            try rig.engine.start()
            XCTAssertLessThanOrEqual(mainLevel(rig), lowered + 1e-9, test.name)
            finish(rig)
        }
    }

    func testAMaximumLevelBelowTheOldVolumeKeepsItDown() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let rig = try await turnedDown()
        let lowered = mainLevel(rig)
        try formApart(rig, grouped: true)
        try rig.engine.setVolumeLimit(-20)  // 0.667 on main, below the 0.7 it had
        try rig.engine.start()
        defer { finish(rig) }
        XCTAssertLessThanOrEqual(mainLevel(rig), lowered + 1e-9)
    }

    func testTakingTheLevelOffTwiceStillGoesBackToTheFirstVolume() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let rig = try await turnedDown()
        try formApart(rig, grouped: true)
        try formApart(rig, grouped: false)
        XCTAssertLessThanOrEqual(mainLevel(rig), Self.handedOver(0.7, app: 0.5) + 1e-9)
        try formApart(rig, grouped: true)
        try rig.engine.start()
        defer { finish(rig) }
        XCTAssertEqual(mainLevel(rig), 0.7, accuracy: 1e-9)
        XCTAssertLessThanOrEqual(rig.level, 0.5)
    }

    func testALevelChosenForTheDeviceReplacesTheOneWaitingToGoBack() async throws {
        try requireGraduated(.multiDAC)
        let rig = try await turnedDown()
        XCTAssertNotNil(rig.engine.masterVolume.turnedDownDevices["main"])
        try rig.engine.setMasterVolumeLevel(0.9)
        XCTAssertNil(rig.engine.masterVolume.turnedDownDevices["main"])
    }

    func testALeaderWithoutAVolumeStoresTheLevelItWasHeldAt() async throws {
        try requireGraduated(.multiDAC)
        let rig = try await makeRig(stored: 1, sat: 0.4)
        rig.store.storeGroupVolumeMemory(GroupVolumeMemory(turnedDown: ["sat": TurnedDownDevice(
            beforeLevel: 0.6, beforeDB: -24, afterLevel: 0.4, afterDB: -36, appLevel: 0.5, group: ["main", "sat"])]))
        rig.volume.devices[Self.main]?.hasVolume = false
        rig.engine.handleMasterVolumeDeviceChange()
        rig.engine.setOutputGroup(Self.group)
        XCTAssertEqual(rig.level, 0.5)
        XCTAssertEqual(rig.store.restoredSoftwareVolume(forOutputUID: "main")?.level, 0.5, "for the next launch too")
    }

    func testAGroupLeftWhileTheOutputCannotBeReadIsStillOwed() async throws {
        try requireGraduated(.multiDAC)
        let rig = try await makeRig()
        rig.engine.setOutputGroup(Self.group)
        try rig.engine.setMasterVolumeLevel(0.5)
        rig.volume.unreadable = [Self.main]
        rig.engine.setOutputGroup(nil)
        XCTAssertEqual(rig.store.storedGroupVolumeMemory().owed["sat"]?.level, 0.5)
    }

    func testARoutedGroupEndedWhileAnotherAppHoldsTheOutputIsStillOwed() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let rig = try await makeRig(stored: 0.5)
        defer { finish(rig) }
        try rig.engine.replaceSpeakerRoutingConfiguration(Self.routing(tweeters: "sat"))
        try rig.engine.setMasterVolumeLevel(0.5)
        try rig.engine.start()
        rig.monitor.owner = getppid()
        rig.engine.handleSelectedOutputExclusiveAccessChanged()
        XCTAssertEqual(rig.engine.lifecycleState, .outputHeldByAnotherApp)
        try formApart(rig, grouped: false)
        XCTAssertEqual(rig.store.storedGroupVolumeMemory().owed["sat"]?.level, 0.5)
    }

    // MARK: A device still owed a level joins a group (G150)

    func testAGroupTakingInADeviceStillOwedALevelStartsNoHigherAtEveryRate() async throws {
        try requireGraduated(.multiDAC)
        for rate in Self.rates {
            for muted in [false, true] {
                let rig = try await makeRig(rate: rate)
                rig.engine.setOutputGroup(Self.group)
                try rig.engine.setMasterVolumeLevel(0.5)
                if muted { try setMuted(true, rig.engine) }
                rig.engine.setOutputGroup(Self.group(["main", "other"]))  // "sat" leaves, still owed
                try setMuted(false, rig.engine)
                try rig.engine.setMasterVolumeLevel(0.9)
                rig.engine.setOutputGroup(Self.group(["main", "other", "sat"]))
                XCTAssertEqual(rig.level, 0.5, "\(rate) \(muted)")
                XCTAssertEqual(rig.engine.masterVolumeConfiguration.muted, muted, "\(rate)")
                XCTAssertNil(rig.store.storedGroupVolumeMemory().owed["sat"], "\(rate)")
            }
        }
    }

    func testANewGroupKeepsItsOwnQuieterLevelOverAnOwedLouderOne() async throws {
        try requireGraduated(.multiDAC)
        for leader in [0.3, 1.0] {
            let rig = try await makeRig()
            rig.engine.setOutputGroup(Self.group)
            try rig.engine.setMasterVolumeLevel(0.5)
            rig.engine.setOutputGroup(nil)
            rig.store.storeSoftwareVolume(MasterVolumeConfiguration(level: leader, muted: false), forOutputUID: "main")
            rig.engine.setOutputGroup(Self.group(["main", "sat", "other"]))
            XCTAssertEqual(rig.level, min(leader, 0.5), "leader \(leader)")
        }
    }

    // MARK: Kept after the app quits (G149)

    func testWhatAFormerMemberIsOwedIsRememberedAfterQuitting() async throws {
        try requireGraduated(.multiDAC)
        let first = try await makeRig()
        first.engine.setOutputGroup(Self.group)
        try first.engine.setMasterVolumeLevel(0.5)
        try setMuted(true, first.engine)
        first.engine.setOutputGroup(nil)
        let next = try await makeRig(main: mainLevel(first), defaults: suites.last!)
        try next.engine.selectOutput(uid: "sat")
        XCTAssertEqual(next.volume.devices[Self.sat]!.level, Self.handedOver(0.5, app: 0.5), accuracy: 1e-9)
        XCTAssertEqual(next.volume.devices[Self.sat]?.muted, true)
        // Taken over once: the run after that leaves it alone.
        let third = try await makeRig(sat: 0.5, defaults: suites.last!)
        try third.engine.selectOutput(uid: "sat")
        XCTAssertEqual(third.volume.devices[Self.sat]?.level, 0.5)
    }

    func testTheOldVolumeIsStillPutBackAfterQuitting() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let first = try await turnedDown()
        let next = try await makeRig(stored: 0.5, main: mainLevel(first), defaults: suites.last!)
        try formApart(next, grouped: true)
        try next.engine.start()
        defer { finish(next) }
        XCTAssertEqual(mainLevel(next), 0.7, accuracy: 1e-9)
    }

    func testAStoredMemoryThatMakesNoSenseIsNeverLouder() async throws {
        let rig = try await makeRig()
        rig.store.storeGroupVolumeMemory(GroupVolumeMemory(
            owed: ["sat": OwedGroupVolume(level: 7, muted: false, group: ["main", "sat"])],
            turnedDown: ["main": TurnedDownDevice(
                beforeLevel: 7, beforeDB: 0, afterLevel: 0.5, afterDB: -30, appLevel: 1, group: ["main", "sat"])]))
        let read = rig.store.storedGroupVolumeMemory()
        XCTAssertEqual(read.owed["sat"]?.level, 0)
        XCTAssertTrue(read.turnedDown.isEmpty)
        rig.store.defaults.set(Data("nonsense".utf8), forKey: UserDefaultsMasterVolumeStore.groupVolumeMemoryKey)
        XCTAssertEqual(rig.store.storedGroupVolumeMemory(), GroupVolumeMemory())
    }

    func testAFailedTryIsForgottenOnceTheDeviceReadsOtherwise() async throws {
        try requireGraduated(.multiDAC)
        let rig = try await makeRig()
        rig.engine.setOutputGroup(Self.group)
        try rig.engine.setMasterVolumeLevel(0.5)
        rig.volume.devices[Self.main]?.floor = 0.6
        rig.engine.setOutputGroup(nil)
        XCTAssertNotNil(rig.engine.masterVolume.failedHandovers["main"])
        rig.volume.devices[Self.main]?.rangeDB = nil  // refused before it gets as far as counting
        rig.engine.handleMasterVolumeDeviceChange()
        XCTAssertNil(rig.engine.masterVolume.failedHandovers["main"])
    }
}
