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
        init(_ catalog: Catalog) { self.catalog = catalog }
        func availableRates(deviceID: AudioDeviceID) throws -> [Double] { [] }
        func nominalRate(deviceID: AudioDeviceID) throws -> Double {
            catalog.devices.first { $0.deviceID == deviceID }?.nominalSampleRate ?? 0
        }
        func setNominalRate(_ rate: Double, deviceID: AudioDeviceID) throws {
            calls.append((deviceID, rate))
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

    nonisolated private static func device(_ id: AudioDeviceID, _ uid: String, rate: Double, ranges: [AudioSampleRateRange] = wide) -> AudioOutputDevice {
        AudioOutputDevice(
            deviceID: id, uid: uid, name: uid, nominalSampleRate: rate, availableSampleRateRanges: ranges, outputChannelCount: 4)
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

    // MARK: Start (G5, G7)

    func testStartSetsTheCommonRateAndBufferOnEveryMemberAtEveryRate() throws {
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
        let rig = try makeRig(devices: [Self.device(10, "main", rate: 96_000), Self.device(11, "sat", rate: 48_000)])
        rig.rateController.refuse = true
        XCTAssertThrowsError(try rig.engine.start())
        XCTAssertEqual(rig.engine.lifecycleState, .failed)
        XCTAssertTrue((rig.engine.lastErrorDescription ?? "").contains("sat did not switch to 96 kHz"))
    }

    func testStartWithAMemberMissingRefusesNamingIt() throws {
        let rig = try makeRig(devices: [Self.device(10, "main", rate: 48_000)])
        XCTAssertThrowsError(try rig.engine.start())
        XCTAssertTrue((rig.engine.lastErrorDescription ?? "").contains("sat"))
        XCTAssertNil(rig.engine.nChannelTransportSession)
    }

    // MARK: Unplug (decision 5)

    func testUnplugOfAnyMemberStopsTheWholeGroupAndRestartsOnlyWhenEveryUIDReturns() async throws {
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
    }

    // MARK: Leaving a group while it plays (S6b, G31 and G33)

    private static func stereoRouting(on uid: String) -> SpeakerRoutingConfiguration {
        SpeakerRoutingTemplate.mainsPlusSub.build(
            mains: [.init(lane: 0, name: "Left", endpoints: [PhysicalOutputEndpoint(deviceUID: uid, channelIndex: 0)]),
                    .init(lane: 1, name: "Right", endpoints: [PhysicalOutputEndpoint(deviceUID: uid, channelIndex: 1)])],
            subs: [])!
    }

    private func removing(_ uid: String, _ profiles: ProductProfileController) throws {
        var document = try XCTUnwrap(profiles.selectedOutputSetupDocument())
        document.group = document.group.removing(uid)
        try profiles.replaceSelectedOutputSetupDocument(document)
    }

    func testLeavingAPlayingGroupRebuildsOnTheDeviceLeftOrIsRefused() async throws {
        for leader in ["main", "sat"] {
            let rig = try makeRig(
                devices: [Self.device(10, "main", rate: 48_000), Self.device(11, "sat", rate: 48_000)], leader: leader)
            defer { finish(rig) }
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("E39-leave-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let profiles = ProductProfileController(engine: rig.engine, storageURL: root.appendingPathComponent("p.json"))
            var routing = Self.stereoRouting(on: leader)
            routing.outputGroup = Self.group(["main", "sat"], leader: leader)
            try rig.engine.replaceSpeakerRoutingConfiguration(routing)
            rig.engine.setOutputGroup(routing.outputGroup)
            try rig.engine.start()
            XCTAssertEqual(rig.engine.outputGroupReferenceUID, leader)
            let other = leader == "main" ? "sat" : "main"
            if leader == "sat" {
                XCTAssertThrowsError(try removing(other, profiles)) { XCTAssertEqual($0 as? RemainingOutputIssue, .stopFirst("sat")) }
                XCTAssertEqual(rig.engine.outputGroupReferenceUID, leader, "nothing changed")
                XCTAssertEqual(rig.engine.speakerRoutingConfiguration, routing)
                try? await Task.sleep(for: .milliseconds(120))
                XCTAssertEqual(rig.requests.all.count, 1, "and the group keeps playing")
                XCTAssertEqual(rig.engine.lifecycleState, .running)
                rig.engine.stop(cause: .stop)
                try removing(other, profiles)
                try rig.engine.start()
            } else {
                try removing(other, profiles)
                await until("rebuilt") { rig.requests.all.count == 2 && rig.engine.lifecycleState == .running }
            }
            XCTAssertNil(rig.engine.activeOutputGroup, leader)
            XCTAssertEqual(rig.engine.routeConfiguration.selectedOutputUID, leader)
            XCTAssertEqual(rig.requests.all.last?.output.uid, leader)
        }
    }

    /// A playing group refuses a change of its bass switch; the applier then leaves everything as it was, and stopping
    /// first works.
    func testARefusedLeaveWhilePlayingChangesNothingAndARetryAfterStoppingWorks() throws {
        let rig = try makeRig(devices: [Self.device(10, "main", rate: 48_000), Self.device(11, "sat", rate: 48_000)])
        defer { finish(rig) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("E39-leave-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let profiles = ProductProfileController(engine: rig.engine, storageURL: root.appendingPathComponent("p.json"))
        let speakers = [ArrangedSpeaker(role: .frontLeft, feed: .direct(PhysicalOutputEndpoint(deviceUID: "main", channelIndex: 0))),
                        ArrangedSpeaker(role: .frontRight, feed: .direct(PhysicalOutputEndpoint(deviceUID: "main", channelIndex: 1)))]
        let one = SystemArrangement(outputs: SystemOutputs(deviceUID: "main", detectedChannelCount: 4, channelsInUse: 2), speakers: speakers)
        var both = one
        both.outputs.group = Self.group(["main", "sat"], leader: "main")
        both.bass = .dspToSubOutputs
        both.subwooferCount = 1
        both.subOutputs = [PhysicalOutputEndpoint(deviceUID: "sat", channelIndex: 0)]
        func apply(_ arrangement: SystemArrangement) throws {
            let base = profiles.captureSystemState()
            try SystemArrangementApplier.apply(
                arrangement, base: base, topologyPreset: SystemSetupTopologyPreset.current(from: base), profiles: profiles, engine: rig.engine)
        }
        try rig.engine.replaceSpeakerRoutingConfiguration(nil)
        try apply(both)
        try rig.engine.start()
        let wiring = rig.engine.wiringRecord
        let bass = rig.engine.bassManagementConfiguration
        XCTAssertThrowsError(try apply(one))
        XCTAssertEqual(rig.engine.wiringRecord, wiring)
        XCTAssertEqual(rig.engine.bassManagementConfiguration, bass)
        XCTAssertEqual(profiles.selectedSystemProfile?.state.systemArrangement, both)
        XCTAssertEqual(rig.engine.lifecycleState, .running)
        rig.engine.stop(cause: .stop)
        try apply(one)
        XCTAssertNil(rig.engine.activeOutputGroup)
        XCTAssertNil(rig.engine.speakerRoutingConfiguration)
    }

    // MARK: Flags off

    func testFlagOffKeepsE37KeepPlayingAndTheSelectedOutputAsReference() throws {
        flags.setEnabled(false, for: .multiDAC)
        let rig = try makeRig(
            devices: [Self.device(10, "main", rate: 96_000), Self.device(11, "sat", rate: 48_000)], leader: "sat")
        XCTAssertNil(rig.engine.activeOutputGroup)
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
