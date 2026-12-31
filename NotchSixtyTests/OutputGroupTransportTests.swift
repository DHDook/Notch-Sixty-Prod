import AudioToolbox
import CoreAudio
import XCTest
@testable import NotchSixty

/// E39 S5: the output group in the live transport, through the production start, recovery and reconfiguration paths on
/// fake devices at the eight standard rates. Start sets the common rate and buffer on every member with the leader as
/// the reference (G5, G7); an unplugged member stops the whole group and waits for every UID; a rate change on any
/// member restarts at the new common rate or refuses; sleep/wake and Stop/Start re-run the same start path; with the
/// flag off E37's keep-playing satellite behaviour is unchanged.
@MainActor
final class OutputGroupTransportTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private let flags = FeatureFlags()

    override func setUp() async throws {
        flags.setEnabled(true, for: .multiDAC)
    }

    override func tearDown() async throws {
        DriverPathForTests.release()
        flags.resetOverrides()
    }

    // MARK: Fakes

    private final class Catalog: OutputDeviceCataloging {
        var devices: [AudioOutputDevice]
        init(_ devices: [AudioOutputDevice]) { self.devices = devices }
        func outputDevices() throws -> [AudioOutputDevice] { devices }
        func remove(_ uid: String) { devices.removeAll { $0.uid == uid } }
        func set(_ uid: String, rate: Double, ranges: [AudioSampleRateRange]? = nil) {
            guard let index = devices.firstIndex(where: { $0.uid == uid }) else { return }
            let old = devices[index]
            devices[index] = AudioOutputDevice(
                deviceID: old.deviceID, uid: old.uid, name: old.name, nominalSampleRate: rate,
                availableSampleRateRanges: ranges ?? old.availableSampleRateRanges,
                outputChannelCount: old.outputChannelCount)
        }
    }

    /// Sets a device's rate in the fake catalog, as the HAL would, and records the call.
    private final class RateController: OutputSampleRateControlling, @unchecked Sendable {
        let catalog: Catalog
        var calls: [(deviceID: AudioDeviceID, rate: Double)] = []
        var refuse = false
        /// Writes made on the main thread, and a gate a write waits at (G14).
        var mainThreadWrites = 0
        var gate: DispatchSemaphore?
        init(_ catalog: Catalog) { self.catalog = catalog }
        func availableRates(deviceID: AudioDeviceID) throws -> [Double] { [] }
        func nominalRate(deviceID: AudioDeviceID) throws -> Double {
            catalog.devices.first { $0.deviceID == deviceID }?.nominalSampleRate ?? 0
        }
        func setNominalRate(_ rate: Double, deviceID: AudioDeviceID) throws {
            calls.append((deviceID, rate))
            if Thread.isMainThread { mainThreadWrites += 1 }
            gate?.wait()
            if refuse { throw OutputSampleRateError.notApplied(requested: rate, actual: 0) }
            if let uid = catalog.devices.first(where: { $0.deviceID == deviceID })?.uid { catalog.set(uid, rate: rate) }
        }
        func observeNominalRate(deviceID: AudioDeviceID, handler: @escaping @Sendable () -> Void) -> OutputSampleRateObservation? { nil }
    }

    private final class BufferSizes: OutputBufferSizeControlling {
        var frames: [AudioDeviceID: UInt32] = [:]
        var writes: [(AudioDeviceID, UInt32)] = []
        func bufferFrameSizeRange(deviceID: AudioDeviceID) throws -> ClosedRange<UInt32> { 14...4_096 }
        func bufferFrameSize(deviceID: AudioDeviceID) throws -> UInt32 { frames[deviceID] ?? 512 }
        func setBufferFrameSize(_ value: UInt32, deviceID: AudioDeviceID) throws {
            frames[deviceID] = value
            writes.append((deviceID, value))
        }
    }

    private final class Monitor: AudioHardwareEvents {
        var onDeviceListChanged: (() -> Void)?
        var onSelectedOutputSampleRateChanged: (() -> Void)?
        var onWillSleep: (() -> Void)?
        var onDidWake: (() -> Void)?
        var leaderMonitored: AudioDeviceID?
        var rateReader: ((AudioDeviceID) -> Double?)?
        func nominalSampleRate(of deviceID: AudioDeviceID) -> Double? { rateReader?(deviceID) }
        var memberMonitored: [AudioDeviceID] = []
        func start() throws {}
        func monitorSampleRate(of deviceID: AudioDeviceID?) throws {
            removeSelectedOutputSampleRateMonitor()
            leaderMonitored = deviceID
        }
        func monitorMemberSampleRates(of deviceIDs: [AudioDeviceID]) throws { memberMonitored = deviceIDs }
        func removeSelectedOutputSampleRateMonitor() { leaderMonitored = nil; memberMonitored = [] }
        func stop() { removeSelectedOutputSampleRateMonitor() }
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

    private struct Rig {
        let engine: AudioIOEngine
        let catalog: Catalog
        let rateController: RateController
        let buffers: BufferSizes
        let monitor: Monitor
        let driver: FakeSatelliteDriver
        var requests: Requests
    }

    private final class Requests { var all: [RoutedSessionRequest] = [] }

    nonisolated private static let wide = [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)]

    nonisolated private static func device(
        _ id: AudioDeviceID, _ uid: String, rate: Double, ranges: [AudioSampleRateRange] = wide, clockDomain: UInt32 = 0
    ) -> AudioOutputDevice {
        AudioOutputDevice(
            deviceID: id, uid: uid, name: uid, nominalSampleRate: rate, availableSampleRateRanges: ranges,
            outputChannelCount: 4, clockDomain: clockDomain)
    }

    /// Woofers on "main", tweeters on "sat" (E37's split fixture).
    private static func splitRouting() -> SpeakerRoutingConfiguration {
        SpeakerRoutingTemplate.twoWay.build(
            mains: [.init(lane: 0, name: "Left", endpoints: [PhysicalOutputEndpoint(deviceUID: "main", channelIndex: 0),
                                                             PhysicalOutputEndpoint(deviceUID: "sat", channelIndex: 0)]),
                    .init(lane: 1, name: "Right", endpoints: [PhysicalOutputEndpoint(deviceUID: "main", channelIndex: 1),
                                                              PhysicalOutputEndpoint(deviceUID: "sat", channelIndex: 1)])],
            crossoverHz: [2_000])!
    }

    private static func group(_ uids: [String], leader: String) -> OutputGroup {
        OutputGroup(
            members: uids.map { OutputGroupMember(deviceUID: $0, detectedChannelCount: 4, channelsInUse: 4) }, leaderUID: leader)
    }

    private func makeRig(
        devices: [AudioOutputDevice], leader: String = "main", members: [String] = ["main", "sat"], published: Bool = true
    ) throws -> Rig {
        let catalog = Catalog(devices)
        let rateController = RateController(catalog)
        let buffers = BufferSizes()
        let monitor = Monitor()
        monitor.rateReader = { id in catalog.devices.first { $0.deviceID == id }?.nominalSampleRate }
        let engine = AudioIOEngine(
            deviceCatalog: catalog, initialRouteConfiguration: AudioRouteConfiguration(selectedOutputUID: "main"),
            eventMonitor: monitor, masterVolumeController: Volume(), outputBufferSizeController: buffers)
        engine.recovery.groupRateController = rateController
        _ = try engine.refreshOutputDevices()
        try engine.replaceSpeakerRoutingConfiguration(Self.splitRouting())
        if published { engine.setOutputGroup(Self.group(members, leader: leader)) }
        let driver = FakeSatelliteDriver()
        driver.devices = devices
        driver.buffer = 480
        let requests = Requests()
        engine.transport.routedSessionFactoryForTesting = { request in
            requests.all.append(request)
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
        return Rig(engine: engine, catalog: catalog, rateController: rateController, buffers: buffers, monitor: monitor,
                   driver: driver, requests: requests)
    }

    private func finish(_ rig: Rig) {
        rig.engine.stop(cause: .stop)
        rig.engine.transport.routedSessionFactoryForTesting = nil
    }

    private func until(_ what: String, timeout: Double = 3, _ done: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !done(), Date() < deadline { try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(done(), what)
    }

    /// E39 S8: the lights are read on a timer by several pages, so their reads must not add drift samples.
    func testReadingTheHealthLightsAgainAtOnceAddsNoDriftSample() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.clockSync)
        final class Counting: DeviceClockSource {
            var reads = 0
            func reading(for device: ClockDriftDevice) -> DeviceClockReading {
                reads += 1
                return .rateScalar(1)
            }
        }
        let rig = try makeRig(devices: [Self.device(10, "main", rate: 48_000), Self.device(11, "sat", rate: 48_000)])
        let watch = SatelliteDriftWatch.shared
        let source = watch.source, now = watch.now
        let counting = Counting()
        watch.source = counting
        watch.now = { 100 }
        watch.reset()
        defer {
            finish(rig)
            watch.source = source
            watch.now = now
            watch.reset()
        }
        try rig.engine.start()
        XCTAssertEqual(rig.engine.outputGroupDeviceHealth.count, 2)
        XCTAssertEqual(counting.reads, 2, "the leader and the satellite, once")
        for _ in 0..<5 { _ = rig.engine.outputGroupDeviceHealth }
        XCTAssertEqual(counting.reads, 2)
    }

    // MARK: Start (G5, G7)

    func testStartSetsTheCommonRateAndBufferOnEveryMemberAtEveryRate() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        for rate in Self.rates {
            let other = rate == 48_000 ? 96_000.0 : 48_000.0
            let rig = try makeRig(devices: [Self.device(10, "main", rate: rate), Self.device(11, "sat", rate: other)])
            rig.engine.setOutputBufferPreference(.fixed(256))
            try rig.engine.start()
            defer { finish(rig) }
            XCTAssertEqual(rig.engine.lifecycleState, .running, "\(rate)")
            XCTAssertEqual(rig.rateController.calls.map(\.deviceID), [11], "\(rate): only the member that differs is changed")
            XCTAssertEqual(rig.rateController.calls.first?.rate, rate, "\(rate): the leader's rate is the common rate")
            XCTAssertEqual(rig.requests.all.first?.output.nominalSampleRate, rate)
            XCTAssertEqual(Set(rig.buffers.writes.map(\.0)), [10, 11], "\(rate): both members get the buffer")
            XCTAssertTrue(rig.buffers.writes.allSatisfy { $0.1 == 256 }, "\(rate)")
            XCTAssertEqual(rig.monitor.leaderMonitored, 10)
            XCTAssertEqual(rig.monitor.memberMonitored, [11], "\(rate): a rate change on the member is watched")
        }
    }

    func testNoCommonRateAboveTheLeaderPicksTheHighestCommonRate() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let low = [AudioSampleRateRange(minimum: 44_100, maximum: 96_000)]
        let rig = try makeRig(devices: [Self.device(10, "main", rate: 192_000), Self.device(11, "sat", rate: 96_000, ranges: low)])
        let leaderIsNotCommon = Self.device(10, "main", rate: 192_000)
        XCTAssertFalse(low.contains { $0.contains(leaderIsNotCommon.nominalSampleRate) })
        try rig.engine.start()
        defer { finish(rig) }
        XCTAssertEqual(rig.requests.all.first?.output.nominalSampleRate, 96_000)
        XCTAssertEqual(rig.rateController.calls.map(\.deviceID), [10], "the leader moves down to the highest common rate")
    }

    func testTheLeaderNotTheSelectedOutputIsTheReferenceDevice() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        for rate in Self.rates {
            let rig = try makeRig(
                devices: [Self.device(10, "main", rate: rate), Self.device(11, "sat", rate: rate)], leader: "sat")
            try rig.engine.start()
            defer { finish(rig) }
            XCTAssertEqual(rig.engine.routeConfiguration.selectedOutputUID, "main")
            XCTAssertEqual(rig.engine.selectedOutputDevice?.uid, "sat", "\(rate)")
            XCTAssertEqual(rig.requests.all.first?.output.uid, "sat")
            XCTAssertEqual(rig.requests.all.first?.routePlan.referenceDeviceUID, "sat", "\(rate)")
            XCTAssertEqual(rig.monitor.leaderMonitored, 11)
        }
    }

    func testNoCommonRateRefusesTheStartNamingTheDevices() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let a = [AudioSampleRateRange(minimum: 44_100, maximum: 44_100)]
        let b = [AudioSampleRateRange(minimum: 96_000, maximum: 96_000)]
        let rig = try makeRig(devices: [Self.device(10, "main", rate: 44_100, ranges: a), Self.device(11, "sat", rate: 96_000, ranges: b)])
        XCTAssertThrowsError(try rig.engine.start())
        XCTAssertEqual(rig.engine.lifecycleState, .failed)
        let message = rig.engine.lastErrorDescription ?? ""
        XCTAssertTrue(message.contains("main") && message.contains("sat") && message.contains("share no sample rate"), message)
        XCTAssertTrue(rig.rateController.calls.isEmpty, "nothing is resampled or changed to hide the mismatch")
    }

    func testAMemberThatRefusesTheRateRefusesTheStart() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let rig = try makeRig(devices: [Self.device(10, "main", rate: 96_000), Self.device(11, "sat", rate: 48_000)])
        rig.rateController.refuse = true
        XCTAssertThrowsError(try rig.engine.start())
        XCTAssertEqual(rig.engine.lifecycleState, .failed)
        XCTAssertTrue((rig.engine.lastErrorDescription ?? "").contains("sat did not switch to 96 kHz"))
    }

    func testStartWithAMemberMissingRefusesNamingIt() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let rig = try makeRig(devices: [Self.device(10, "main", rate: 48_000)])
        XCTAssertThrowsError(try rig.engine.start())
        XCTAssertTrue((rig.engine.lastErrorDescription ?? "").contains("sat"))
        XCTAssertNil(rig.engine.nChannelTransportSession)
    }

    /// E40 S3: the rate listeners are off during a rebuild, so a second change made in that time sends nothing. It is found
    /// when they are back, on the leader or another member, and the rebuild settles at the leader's rate.
    func testARateChangeDuringARebuildIsActedOnAtEveryRate() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        for rate in Self.rates {
            for (uid, settled) in [("main", rate), ("sat", 32_000.0)] {
                let wide = [AudioSampleRateRange(minimum: 32_000, maximum: 384_000)]
                let rig = try makeRig(devices: [Self.device(10, "main", rate: 32_000, ranges: wide),
                                                Self.device(11, "sat", rate: 32_000, ranges: wide)])
                try rig.engine.start()
                defer { finish(rig) }
                var builds = 0
                rig.engine.transport.buildTransportInterceptorForTesting = { _ in
                    builds += 1
                    if builds == 1 { rig.catalog.set(uid, rate: rate) }  // no listener is installed here
                }
                defer { rig.engine.transport.buildTransportInterceptorForTesting = nil }
                rig.monitor.onSelectedOutputSampleRateChanged?()
                XCTAssertNil(rig.monitor.leaderMonitored)
                await until("\(uid) at \(rate)") { builds == 2 && rig.engine.lifecycleState == .running }
                XCTAssertEqual(rig.requests.all.last?.output.nominalSampleRate, settled, "\(uid) at \(rate)")
                XCTAssertTrue(rig.catalog.devices.allSatisfy { $0.nominalSampleRate == settled }, "\(uid) at \(rate)")
                try await Task.sleep(for: .milliseconds(250))
                XCTAssertEqual(builds, 2, "\(uid) at \(rate): it settles")
            }
        }
    }

    // MARK: Unplug (decision 5)

    func testUnplugOfAnyMemberStopsTheWholeGroupAndRestartsOnlyWhenEveryUIDReturns() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        for unplugged in [["sat"], ["main"], ["third"], ["sat", "third"]] {
            let devices = [Self.device(10, "main", rate: 96_000), Self.device(11, "sat", rate: 96_000),
                           Self.device(12, "third", rate: 96_000)]
            let rig = try makeRig(devices: devices, members: ["main", "sat", "third"])
            try rig.engine.start()
            defer { finish(rig) }
            XCTAssertNotNil(rig.engine.nChannelTransportSession)

            for uid in unplugged { rig.catalog.remove(uid) }
            rig.monitor.onDeviceListChanged?()
            XCTAssertEqual(rig.engine.lifecycleState, .recoveringOutput, "\(unplugged)")
            XCTAssertNil(rig.engine.nChannelTransportSession, "\(unplugged): the whole group stops, nothing keeps playing")
            XCTAssertTrue((rig.engine.lastErrorDescription ?? "").isEmpty
                || (rig.engine.lastErrorDescription ?? "").contains("Waiting"), "\(unplugged)")

            // Every one but the last returns: still waiting.
            for uid in unplugged.dropLast() {
                rig.catalog.devices.append(devices.first { $0.uid == uid }!)
                rig.monitor.onDeviceListChanged?()
            }
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertEqual(rig.engine.lifecycleState, .recoveringOutput, "\(unplugged): waits for every member")
            XCTAssertNil(rig.engine.nChannelTransportSession)

            rig.catalog.devices.append(devices.first { $0.uid == unplugged.last! }!)
            rig.monitor.onDeviceListChanged?()
            await until("\(unplugged): restarts when every UID is back") { rig.engine.lifecycleState == .running }
            XCTAssertNotNil(rig.engine.nChannelTransportSession)
            XCTAssertEqual(rig.requests.all.count, 2)
        }
    }

    func testRecoveryNamesTheMemberItWaitsFor() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let rig = try makeRig(devices: [Self.device(10, "main", rate: 48_000), Self.device(11, "sat", rate: 48_000)])
        try rig.engine.start()
        defer { finish(rig) }
        rig.catalog.remove("sat")
        rig.monitor.onDeviceListChanged?()
        await until("recovery attempt ran") { rig.engine.recoveryAttempts > 0 }
        XCTAssertTrue((rig.engine.lastErrorDescription ?? "").contains("Waiting for sat"), rig.engine.lastErrorDescription ?? "")
    }

    // MARK: Member rate change (G5)

    func testAMemberRateChangeRestartsAtTheLeadersRateAtEveryRate() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        for rate in Self.rates {
            let changed = rate == 48_000 ? 96_000.0 : 48_000.0
            let rig = try makeRig(devices: [Self.device(10, "main", rate: rate), Self.device(11, "sat", rate: rate)])
            try rig.engine.start()
            defer { finish(rig) }
            XCTAssertTrue(rig.rateController.calls.isEmpty)
            rig.catalog.set("sat", rate: changed)
            rig.monitor.onSelectedOutputSampleRateChanged?()
            await until("\(rate): rebuilt") { rig.requests.all.count == 2 && rig.engine.lifecycleState == .running }
            XCTAssertEqual(rig.rateController.calls.map(\.deviceID), [11], "\(rate)")
            XCTAssertEqual(rig.rateController.calls.first?.rate, rate)
            XCTAssertEqual(rig.requests.all.last?.output.nominalSampleRate, rate)
        }
    }

    func testALeaderRateChangeMovesTheMemberToTheNewCommonRate() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let rig = try makeRig(devices: [Self.device(10, "main", rate: 48_000), Self.device(11, "sat", rate: 48_000)])
        try rig.engine.start()
        defer { finish(rig) }
        rig.catalog.set("main", rate: 192_000)
        rig.monitor.onSelectedOutputSampleRateChanged?()
        await until("rebuilt at 192 kHz") { rig.requests.all.count == 2 && rig.engine.lifecycleState == .running }
        XCTAssertEqual(rig.requests.all.last?.output.nominalSampleRate, 192_000)
        XCTAssertEqual(rig.rateController.calls.last?.deviceID, 11)
        XCTAssertEqual(rig.rateController.calls.last?.rate, 192_000)
    }

    func testAMemberRateChangeWithNoCommonRateRefuses() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let rig = try makeRig(devices: [Self.device(10, "main", rate: 48_000), Self.device(11, "sat", rate: 48_000)])
        try rig.engine.start()
        defer { finish(rig) }
        rig.catalog.set("sat", rate: 32_000, ranges: [AudioSampleRateRange(minimum: 32_000, maximum: 32_000)])
        rig.monitor.onSelectedOutputSampleRateChanged?()
        await until("refused") { rig.engine.lifecycleState == .failed }
        XCTAssertTrue((rig.engine.lastErrorDescription ?? "").contains("share no sample rate"), rig.engine.lastErrorDescription ?? "")
        XCTAssertNil(rig.engine.nChannelTransportSession)
    }

    // MARK: Sleep/wake and Stop/Start

    func testSleepStopsTheGroupAndWakeWaitsForEveryMember() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let devices = [Self.device(10, "main", rate: 96_000), Self.device(11, "sat", rate: 96_000)]
        let rig = try makeRig(devices: devices)
        try rig.engine.start()
        defer { finish(rig) }
        rig.monitor.onWillSleep?()
        XCTAssertEqual(rig.engine.lifecycleState, .idle)
        XCTAssertNil(rig.engine.nChannelTransportSession)
        XCTAssertTrue(rig.engine.resumeAfterWake)

        rig.catalog.remove("sat")  // a USB member re-enumerates late
        rig.monitor.onDidWake?()
        XCTAssertEqual(rig.engine.lifecycleState, .recoveringOutput)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(rig.engine.lifecycleState, .recoveringOutput, "waits for the same UIDs")
        XCTAssertNil(rig.engine.nChannelTransportSession)

        rig.catalog.devices.append(devices[1])
        rig.monitor.onDeviceListChanged?()
        await until("resumed") { rig.engine.lifecycleState == .running }
        XCTAssertEqual(rig.requests.all.count, 2)
    }

    func testStopStartRunsTheSameStartPathAtEveryRate() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        for rate in Self.rates {
            let rig = try makeRig(devices: [Self.device(10, "main", rate: rate), Self.device(11, "sat", rate: 48_000 == rate ? 96_000 : 48_000)])
            try rig.engine.start()
            rig.engine.stop(cause: .stop)
            XCTAssertEqual(rig.engine.lifecycleState, .idle)
            XCTAssertNil(rig.engine.nChannelTransportSession)
            // Core Audio changed the member again while stopped (the fake catalog holds the last rate).
            rig.catalog.set("sat", rate: 48_000 == rate ? 96_000 : 48_000)
            try rig.engine.start()
            defer { finish(rig) }
            XCTAssertEqual(rig.engine.lifecycleState, .running, "\(rate)")
            XCTAssertEqual(rig.requests.all.count, 2)
            XCTAssertEqual(rig.rateController.calls.filter { $0.deviceID == 11 }.count, 2, "\(rate): the member is set at every start")
        }
    }

    // MARK: Start offset check (E39 S6a)

    func testStartOffsetFirstStoresABaselineThenAMoveStopsTheGroup() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.clockSync)
        let rig = try makeRig(devices: [Self.device(10, "main", rate: 48_000), Self.device(11, "sat", rate: 48_000)])
        try rig.engine.start()
        defer { finish(rig) }
        guard let output = rig.engine.nChannelTransportSession?.satelliteOutput else { return XCTFail("no satellite path") }
        func estimate(_ seconds: Double) -> [SatelliteOffsetEstimate] {
            [SatelliteOffsetEstimate(uid: "sat", status: .ok, offsetSeconds: seconds, residualRmsSeconds: 1e-5)]
        }
        rig.engine.applyOutputGroupOffsetEstimates(estimate(0.012), output: output)
        XCTAssertEqual(rig.engine.outputGroupOffsetStatuses["sat"]?.state, .baselineStored)
        XCTAssertEqual(rig.engine.outputDeviceProfileConfiguration?.deviceOffsets?.startBaselines?.first?.measured, false)
        XCTAssertEqual(rig.engine.lifecycleState, .running)
        rig.engine.applyOutputGroupOffsetEstimates(estimate(0.0122), output: output)
        XCTAssertEqual(rig.engine.outputGroupOffsetStatuses["sat"]?.state, .warn)
        XCTAssertEqual(rig.engine.lifecycleState, .running, "0.1 ms warns and plays on")
        rig.engine.applyOutputGroupOffsetEstimates(estimate(0.0145), output: output)
        XCTAssertEqual(rig.engine.lifecycleState, .idle, "above 1 ms the group stops")
        XCTAssertTrue(rig.engine.lastErrorDescription?.contains("Re-measure offset") == true)
        // E39 S8: the light keeps the reason after the session is gone, until the next start.
        XCTAssertEqual(rig.engine.outputGroupDeviceHealth.map(\.state), [.stopped, .offsetStop])
        try rig.engine.start()
        XCTAssertFalse(rig.engine.outputGroupDeviceHealth.contains { $0.state == .offsetStop })
        XCTAssertEqual(rig.engine.outputGroupDeviceHealth.map(\.uid), ["main", "sat"])
    }

    // MARK: Member rates off the main actor (E39 S8, G14)

    func testMemberRatesAreSetOffTheMainThreadBeforeAStartAtEveryRate() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        for rate in Self.rates {
            let other = rate == 48_000 ? 96_000.0 : 48_000.0
            let rig = try makeRig(devices: [Self.device(10, "main", rate: rate), Self.device(11, "sat", rate: other)])
            let wanted = await rig.engine.prepareOutputGroupRatesForNextStartOffMain()
            XCTAssertTrue(wanted, "\(rate)")
            XCTAssertEqual(rig.rateController.calls.map(\.deviceID), [11], "\(rate)")
            XCTAssertEqual(rig.rateController.mainThreadWrites, 0, "\(rate)")
            try rig.engine.start()
            defer { finish(rig) }
            XCTAssertEqual(rig.rateController.calls.count, 1, "\(rate): the start finds the rate set")
        }
    }

    func testAStopWhileAMemberRateIsBeingSetWins() async throws {
        try requireGraduated(.multiDAC)
        let rig = try makeRig(devices: [Self.device(10, "main", rate: 96_000), Self.device(11, "sat", rate: 48_000)])
        defer { finish(rig) }
        let gate = DispatchSemaphore(value: 0)
        rig.rateController.gate = gate
        let start = Task { await rig.engine.prepareOutputGroupRatesForNextStartOffMain() }
        await until("the write is waiting") { !rig.rateController.calls.isEmpty }
        rig.engine.switchProcessingOff()  // the user's Stop
        gate.signal()
        let wanted = await start.value
        XCTAssertFalse(wanted, "the caller starts nothing")
        XCTAssertNil(rig.engine.nChannelTransportSession)
        XCTAssertEqual(rig.engine.lifecycleState, .idle)
    }

    func testARefusedMemberRateIsReportedByTheStartWithoutASecondWrite() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let rig = try makeRig(devices: [Self.device(10, "main", rate: 96_000), Self.device(11, "sat", rate: 48_000)])
        defer { finish(rig) }
        rig.rateController.refuse = true
        let wanted = await rig.engine.prepareOutputGroupRatesForNextStartOffMain()
        XCTAssertTrue(wanted)
        XCTAssertThrowsError(try rig.engine.start()) { XCTAssertTrue($0.localizedDescription.contains("sat"), "\($0)") }
        XCTAssertEqual(rig.rateController.calls.count, 1)
        XCTAssertNil(rig.engine.nChannelTransportSession)
    }

    func testAStartAfterAFailureAlsoSetsMemberRatesOffTheMainThread() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let rig = try makeRig(devices: [Self.device(10, "main", rate: 96_000), Self.device(11, "sat", rate: 48_000)])
        defer { finish(rig) }
        rig.rateController.refuse = true
        XCTAssertThrowsError(try rig.engine.start())
        XCTAssertEqual(rig.engine.lifecycleState, .failed)
        rig.rateController.refuse = false
        rig.rateController.mainThreadWrites = 0
        let wanted = await rig.engine.prepareOutputGroupRatesForNextStartOffMain()
        XCTAssertTrue(wanted)
        XCTAssertEqual(rig.rateController.calls.last?.deviceID, 11)
        XCTAssertEqual(rig.rateController.mainThreadWrites, 0)
    }

    func testARefusedMemberRateOnAStartAfterAFailureIsNotWrittenAgainOnTheMainThread() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let rig = try makeRig(devices: [Self.device(10, "main", rate: 96_000), Self.device(11, "sat", rate: 48_000)])
        defer { finish(rig) }
        rig.rateController.refuse = true
        XCTAssertThrowsError(try rig.engine.start())
        XCTAssertEqual(rig.engine.lifecycleState, .failed)
        let writes = rig.rateController.calls.count
        rig.rateController.mainThreadWrites = 0
        do {
            try await ProductController(audioEngine: rig.engine).startProcessing()
            XCTFail("the member still refuses its rate")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("sat"), "\(error)")
        }
        XCTAssertEqual(rig.rateController.calls.count, writes + 1)
        XCTAssertEqual(rig.rateController.mainThreadWrites, 0)
    }

    func testAStopWhileIdleForgetsARefusedMemberRate() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let rig = try makeRig(devices: [Self.device(10, "main", rate: 96_000), Self.device(11, "sat", rate: 48_000)])
        defer { finish(rig) }
        rig.rateController.refuse = true
        let wanted = await rig.engine.prepareOutputGroupRatesForNextStartOffMain()
        XCTAssertTrue(wanted)
        rig.engine.stop()
        rig.rateController.refuse = false
        let writes = rig.rateController.calls.count
        try rig.engine.start()
        XCTAssertEqual(rig.rateController.calls.count, writes + 1, "the device is tried again")
        XCTAssertEqual(rig.engine.lifecycleState, .running)
    }

    func testASecondStartLeavesARefusalTheFirstHasNotRead() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let rig = try makeRig(devices: [Self.device(10, "main", rate: 96_000), Self.device(11, "sat", rate: 48_000)])
        defer { finish(rig) }
        rig.rateController.refuse = true
        let first = await rig.engine.prepareOutputGroupRatesForNextStartOffMain()
        XCTAssertTrue(first)
        // The second start is still waiting for its own write when the first one builds.
        let gate = DispatchSemaphore(value: 0)
        rig.rateController.gate = gate
        let writes = rig.rateController.calls.count
        let second = Task { await rig.engine.prepareOutputGroupRatesForNextStartOffMain() }
        await until("the second write is waiting") { rig.rateController.calls.count > writes }
        rig.rateController.mainThreadWrites = 0
        XCTAssertThrowsError(try rig.engine.start()) { XCTAssertTrue($0.localizedDescription.contains("sat"), "\($0)") }
        XCTAssertEqual(rig.rateController.mainThreadWrites, 0)
        gate.signal()
        _ = await second.value
    }

    func testAPlainStartGoesOnWhenASilentStartFinishedFirst() async throws {
        try requireGraduated(.multiDAC)
        let rig = try makeRig(devices: [Self.device(10, "main", rate: 96_000), Self.device(11, "sat", rate: 48_000)])
        defer { finish(rig) }
        rig.engine.transport.processingOffHoldAllowed = true
        let gate = DispatchSemaphore(value: 0)
        rig.rateController.gate = gate
        let start = Task { await rig.engine.prepareOutputGroupRatesForNextStartOffMain() }
        await until("the write is waiting") { !rig.rateController.calls.isEmpty }
        // The silent start builds while the write waits: the device already reports the rate.
        rig.catalog.set("sat", rate: 96_000)
        _ = try rig.engine.refreshOutputDevices()
        XCTAssertTrue(try rig.engine.startSilentWhileOff())
        gate.signal()
        let wanted = await start.value
        XCTAssertTrue(wanted, "the user's Start goes on and resumes the silent session")
        XCTAssertTrue(rig.engine.processingOffHoldBuilt)
    }

    // MARK: Shared-clock gate (E39 S7, G15)

    /// The reason live Quiet Zone and MIMO are refused, read from the engine while the real group transport runs and
    /// while it is stopped. Devices on one clock domain are not refused.
    func testIndependentClocksRefuseTreatmentThroughTheRunningGroup() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        for rate in Self.rates {
            for domains in [(UInt32(0), UInt32(0)), (7, 8), (7, 7)] {
                let label = "\(rate) Hz, domains \(domains)"
                let rig = try makeRig(devices: [Self.device(10, "main", rate: rate, clockDomain: domains.0),
                                                Self.device(11, "sat", rate: rate, clockDomain: domains.1)])
                let shared = domains == (7, 7)
                XCTAssertEqual(rig.engine.outputGroupClockRefusal == nil, shared, label)
                XCTAssertEqual(rig.engine.outputGroupClockRefusal?.contains("start audio") == true, !shared, label)
                try rig.engine.start()
                defer { finish(rig) }
                XCTAssertNotNil(rig.engine.nChannelTransportSession?.satelliteOutput, label)
                XCTAssertEqual(rig.engine.outputGroupClockRefusal == nil, shared, label)
                XCTAssertFalse(rig.engine.outputGroupClockRefusal?.contains("start audio") == true, label)
                XCTAssertEqual(rig.engine.outputGroupClockRefusal?.contains("sat") == true, !shared, label)
                XCTAssertEqual(rig.engine.mimoTreatmentContext().outputGroupClockRefusal, rig.engine.outputGroupClockRefusal)
            }
        }
    }

    // MARK: Flags off

    // MARK: A measured calibration inside a publish batch (E31 S7, S6b)

    /// Left and Right on "main", a sub on "sat": the shape a group measurement writes to.
    private static func subRouting() throws -> SpeakerRoutingConfiguration {
        func speaker(_ type: OutputSpeakerType, _ position: OutputSpeakerPosition, _ uid: String, _ channel: UInt32) throws -> RoutedSpeaker {
            try OutputSpeakerBuilder.make(type: type, position: position, name: nil, subIndex: 0,
                                          endpoints: [PhysicalOutputEndpoint(deviceUID: uid, channelIndex: channel)])
        }
        return SpeakerRoutingConfiguration(speakers: [
            try speaker(.fullRange, .left, "main", 0), try speaker(.fullRange, .right, "main", 1),
            try speaker(.subwoofer, .sub, "sat", 0)])
    }

    func testAGroupsCalibrationAndItsRevertAreOnePublishEachInABatchAtEveryRate() throws {
        try requireGraduated(.multiDAC)
        for rate in Self.rates {
            let rig = try makeRig(devices: [Self.device(10, "main", rate: rate), Self.device(11, "sat", rate: rate)])
            let engine = rig.engine
            try engine.replaceSpeakerRoutingConfiguration(nil)
            var bass = BassManagementConfiguration()
            bass.enabled = true
            try engine.replaceBassManagementConfiguration(bass)
            try engine.replaceSpeakerRoutingConfiguration(try Self.subRouting())
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("E39batch-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let profiles = ProductProfileController(engine: engine, storageURL: root.appendingPathComponent("profiles.json"))
            engine.setOutputGroup(Self.group(["main", "sat"], leader: "main"))
            try engine.start()
            defer { finish(rig) }
            let session = try XCTUnwrap(engine.nChannelTransportSession, "\(rate)")
            let host = try XCTUnwrap(session.unifiedGraphReadback, "\(rate)")
            XCTAssertTrue(host.waitForDeferredBuilds())
            func changes(_ body: () throws -> Void) rethrows -> UInt64 {
                let before = host.graphChangeCount
                try body()
                XCTAssertTrue(host.waitForDeferredBuilds())
                return host.graphChangeCount - before
            }
            // E37 delays the leader's outputs once the satellite is up; the graph compared below has that delay.
            engine.refreshDeviceOffsetCompensation()
            XCTAssertTrue(host.waitForDeferredBuilds())
            let wired = try XCTUnwrap(engine.speakerRoutingConfiguration)
            let specBefore = host.spec
            let snapshot = profiles.measurementCalibrationSnapshot()
            var design = try XCTUnwrap(profiles.measurementProfile, "\(rate)")
            var sub = try XCTUnwrap(design.subwooferAssignments.first?.calibration)
            sub.delayMilliseconds = 3
            sub.gainDB = -4
            design.subwooferAssignments[0].calibration = sub
            var corner = engine.bassManagementConfiguration
            corner.frequencyHz = 110

            let applied = try changes {
                try engine.batchingGraphPublishes {
                    try profiles.applyMeasurementProfile(design)
                    try engine.replaceBassManagementConfiguration(corner)
                }
            }
            XCTAssertEqual(applied, 1, "\(rate): the calibration and the crossover are one publish")
            let way = try XCTUnwrap(engine.speakerRoutingConfiguration?.speakers[2].ways[0])
            XCTAssertEqual(way.delayMilliseconds, 3, "\(rate)")
            XCTAssertEqual(way.trimDB, -4, "\(rate)")
            XCTAssertNotEqual(host.spec, specBefore, "\(rate)")

            let reverted = try changes {
                try engine.batchingGraphPublishes {
                    try profiles.restoreMeasurementCalibration(snapshot)
                    try engine.replaceBassManagementConfiguration(bass)
                }
            }
            XCTAssertEqual(reverted, 1, "\(rate)")
            XCTAssertEqual(engine.speakerRoutingConfiguration, wired, "\(rate)")
            XCTAssertEqual(host.spec, specBefore, "\(rate): the graph is the one before the measurement")
            XCTAssertTrue(engine.nChannelTransportSession === session, "\(rate): no rebuild")
            XCTAssertFalse(host.publishBatchOpen, "\(rate)")

            // A batch that fails after the calibration was written puts it back and plays nothing new.
            struct Refused: Error {}
            let failed = try changes {
                XCTAssertThrowsError(try engine.batchingGraphPublishes {
                    try profiles.applyMeasurementProfile(design)
                    try profiles.restoreMeasurementCalibration(snapshot)
                    throw Refused()
                })
            }
            XCTAssertEqual(failed, 0, "\(rate)")
            XCTAssertEqual(host.spec, specBefore, "\(rate)")
            XCTAssertEqual(engine.lifecycleState, .running, "\(rate)")
        }
    }

    func testFlagOffKeepsE37KeepPlayingAndTheSelectedOutputAsReference() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        flags.setEnabled(false, for: .multiDAC)
        let rig = try makeRig(
            devices: [Self.device(10, "main", rate: 96_000), Self.device(11, "sat", rate: 48_000)], leader: "sat")
        XCTAssertNil(rig.engine.activeOutputGroup)
        XCTAssertTrue(rig.engine.outputGroupDeviceHealth.isEmpty)
        try rig.engine.start()
        defer { finish(rig) }
        XCTAssertEqual(rig.requests.all.first?.output.uid, "main", "the selected output is still the reference")
        XCTAssertTrue(rig.rateController.calls.isEmpty, "no member is retuned")
        XCTAssertEqual(rig.monitor.memberMonitored, [])
        rig.catalog.remove("sat")
        rig.monitor.onDeviceListChanged?()
        XCTAssertEqual(rig.engine.lifecycleState, .running, "a satellite leaving does not stop the master")
        XCTAssertNotNil(rig.engine.nChannelTransportSession)
    }

    func testASingleDeviceNeverUsesTheGroupPath() throws {
        let rig = try makeRig(devices: [Self.device(10, "main", rate: 96_000)], members: ["main"])
        try rig.engine.replaceSpeakerRoutingConfiguration(nil)
        XCTAssertNil(rig.engine.activeOutputGroup)
        XCTAssertTrue(rig.engine.outputGroupDeviceHealth.isEmpty)
    }

    // MARK: Planner

    func testPlannerUsesThePublishedGroupOnlyWhenItCoversTheWiring() {
        let routing = Self.splitRouting()
        let published = Self.group(["main", "sat", "third"], leader: "sat")
        XCTAssertEqual(OutputGroupTransportPlanner.group(published: published, routing: routing, selectedUID: "main"), published)
        let stale = Self.group(["main", "other"], leader: "other")
        let implied = OutputGroupTransportPlanner.group(published: stale, routing: routing, selectedUID: "main")
        XCTAssertEqual(implied?.leaderUID, "main", "a stale group never overrides what the routing wires")
        XCTAssertEqual(Set(implied?.deviceUIDs ?? []), ["main", "sat"])
        XCTAssertNil(OutputGroupTransportPlanner.group(published: nil, routing: nil, selectedUID: "main"))
        XCTAssertNil(OutputGroupTransportPlanner.group(
            published: Self.group(["main"], leader: "main"), routing: nil, selectedUID: "main"))
    }
}
