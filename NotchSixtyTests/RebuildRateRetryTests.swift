import CoreAudio
import XCTest
@testable import NotchSixty

/// E40 S4 (G8): a rebuild that fails because a device changed its rate after the device list was read is tried once more at
/// the new rate. Any other failure still ends in `.failed`. The production engine and lifecycle on fake devices; what a real
/// DAC does while a player changes its rate is a bench check (E22).
@MainActor
final class RebuildRateRetryTests: XCTestCase {
    override func tearDown() async throws {
        DriverPathForTests.release()
    }

    nonisolated static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private struct BuildFailed: Error {}

    private final class Catalog: OutputDeviceCataloging {
        var devices: [AudioOutputDevice] = []
        func outputDevices() throws -> [AudioOutputDevice] { devices }
    }

    private final class Monitor: AudioHardwareEvents {
        let catalog: Catalog
        var onDeviceListChanged: (() -> Void)?
        var onSelectedOutputSampleRateChanged: (() -> Void)?
        var onWillSleep: (() -> Void)?
        var onDidWake: (() -> Void)?
        /// False: the device's rate cannot be read.
        var readable = true
        init(_ catalog: Catalog) { self.catalog = catalog }
        func start() throws {}
        func monitorSampleRate(of deviceID: AudioDeviceID?) throws {}
        func monitorMemberSampleRates(of deviceIDs: [AudioDeviceID]) throws {}
        func removeSelectedOutputSampleRateMonitor() {}
        func nominalSampleRate(of deviceID: AudioDeviceID) -> Double? {
            readable ? catalog.devices.first { $0.deviceID == deviceID }?.nominalSampleRate : nil
        }
        func stop() {}
    }

    private final class Volume: MasterVolumeDeviceControlling {
        var onExternalChange: (() -> Void)?
        private(set) var muted = false
        func inspect(deviceID: AudioDeviceID) throws -> MasterVolumeDeviceSnapshot {
            MasterVolumeDeviceSnapshot(
                capabilities: MasterVolumeDeviceCapabilities(
                    volumeReadable: true, volumeWritable: true, muteReadable: true, muteWritable: true),
                level: 0.5, muted: muted)
        }
        func setVolume(_ level: Double, deviceID: AudioDeviceID) throws {}
        func setMuted(_ muted: Bool, deviceID: AudioDeviceID) throws { self.muted = muted }
        func monitor(deviceID: AudioDeviceID?) throws {}
        func stopMonitoring() {}
    }

    @MainActor
    private final class Rig {
        let catalog = Catalog()
        let volume = Volume()
        let monitor: Monitor
        let engine: AudioIOEngine
        /// The rate of every build after `begin`, and what each does (it may move the rate and throw).
        var builds: [Double] = []
        var atBuild: (Int) throws -> Void = { _ in }

        init(rate: Double) throws {
            monitor = Monitor(catalog)
            engine = AudioIOEngine(deviceCatalog: catalog, eventMonitor: monitor, masterVolumeController: volume)
            move(to: rate)
            _ = try engine.refreshOutputDevices()
            try engine.selectOutput(uid: "dac")
            func ep(_ channel: UInt32) -> PhysicalOutputEndpoint { PhysicalOutputEndpoint(deviceUID: "dac", channelIndex: channel) }
            try engine.replaceSpeakerRoutingConfiguration(SpeakerRoutingTemplate.twoWay.build(
                mains: [.init(lane: 0, name: "Left", endpoints: [ep(0), ep(1)]),
                        .init(lane: 1, name: "Right", endpoints: [ep(2), ep(3)])],
                crossoverHz: [2_000])!)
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
                    testingSelectedOutput: request.output, routePlan: request.routePlan,
                    renderGraph: request.renderGraph.value, inputMap: inputMap,
                    sampleRate: request.output.nominalSampleRate, unifiedGraphConfiguration: request.configuration,
                    satelliteDriver: FakeSatelliteDriver())
            }
            try engine.start()
            engine.transport.buildTransportInterceptorForTesting = { [unowned self] output in
                builds.append(output.nominalSampleRate)
                try atBuild(builds.count)
            }
        }

        func move(to rate: Double) {
            catalog.devices = [AudioOutputDevice(
                deviceID: 41, uid: "dac", name: "DAC", nominalSampleRate: rate,
                availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: 4)]
        }

        func reconfigure() { engine.scheduleSampleRateReconfiguration(settleDelay: 0.01) }

        func finish() {
            engine.stop()
            engine.transport.routedSessionFactoryForTesting = nil
            engine.transport.buildTransportInterceptorForTesting = nil
        }
    }

    private func until(_ what: String, _ done: () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while !done(), Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(done(), what)
    }

    /// Long enough for another attempt to have run, had one been scheduled.
    private func waitOutAnotherAttempt() async throws {
        try await Task.sleep(for: .seconds(AudioIOEngine.rateSettleDelay * 3))
    }

    func testARateThatMovesDuringTheBuildIsRetriedOnceAndPlaysAtEveryRate() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        for rate in Self.rates {
            let first = rate == 48_000 ? 96_000.0 : 48_000.0
            let rig = try Rig(rate: first)
            rig.atBuild = { [unowned rig] build in
                guard build == 1 else { return }
                rig.move(to: rate)
                throw BuildFailed()
            }
            rig.reconfigure()
            await until("\(rate): running") { rig.engine.lifecycleState == .running }
            XCTAssertEqual(rig.builds, [first, rate], "\(rate): one retry, at the new rate")
            XCTAssertEqual(rig.engine.nChannelTransportSession?.outputFormat.sampleRate, rate)
            XCTAssertNil(rig.engine.lastErrorDescription)
            rig.finish()
        }
    }

    func testASecondFailureFailsEvenWhenTheRateMovedAgain() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let rig = try Rig(rate: 48_000)
        defer { rig.finish() }
        rig.atBuild = { [unowned rig] build in
            rig.move(to: build == 1 ? 96_000 : 192_000)
            throw BuildFailed()
        }
        rig.reconfigure()
        await until("failed") { rig.engine.lifecycleState == .failed }
        try await waitOutAnotherAttempt()
        XCTAssertEqual(rig.builds, [48_000, 96_000], "never a third build")
        XCTAssertEqual(rig.engine.lifecycleState, .failed)
        XCTAssertFalse(rig.volume.muted, "a rebuild that gave up leaves the device as a Stop does")
    }

    func testAFailureWithoutARateMoveIsNotRetried() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        for readable in [true, false] {
            let rig = try Rig(rate: 48_000)
            defer { rig.finish() }
            rig.atBuild = { [unowned rig] _ in
                rig.monitor.readable = readable
                if !readable { rig.move(to: 96_000) }
                throw BuildFailed()
            }
            rig.reconfigure()
            await until("failed") { rig.engine.lifecycleState == .failed }
            try await waitOutAnotherAttempt()
            XCTAssertEqual(rig.builds, [48_000], "readable: \(readable)")
        }
    }

    /// The drivers behind the crossover never get another app's full-range audio between the two builds.
    func testTheDeviceBehindACrossoverStaysSilentUntilTheRetryRuns() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let rig = try Rig(rate: 48_000)
        defer { rig.finish() }
        XCTAssertFalse(rig.volume.muted)
        rig.atBuild = { [unowned rig] build in
            XCTAssertTrue(rig.volume.muted, "build \(build)")
            guard build == 1 else { return }
            rig.move(to: 96_000)
            throw BuildFailed()
        }
        rig.reconfigure()
        var audible = 0
        await until("running") {
            if rig.engine.lifecycleState == .reconfiguring, !rig.volume.muted { audible += 1 }
            return rig.engine.lifecycleState == .running
        }
        XCTAssertEqual(audible, 0)
        XCTAssertEqual(rig.builds, [48_000, 96_000])
        XCTAssertFalse(rig.volume.muted, "back once the retry plays")
    }

    func testStopBetweenTheTwoTriesCancelsTheRetry() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let rig = try Rig(rate: 48_000)
        defer { rig.finish() }
        rig.atBuild = { [unowned rig] _ in
            rig.move(to: 96_000)
            throw BuildFailed()
        }
        rig.reconfigure()
        await until("the first build") { rig.builds.count == 1 }
        XCTAssertEqual(rig.engine.lifecycleState, .reconfiguring)
        rig.engine.stop()
        try await waitOutAnotherAttempt()
        XCTAssertEqual(rig.builds, [48_000])
        XCTAssertEqual(rig.engine.lifecycleState, .idle)
        XCTAssertFalse(rig.volume.muted)
    }

    func testADeviceThatLeavesBetweenTheTwoTriesIsWaitedFor() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let rig = try Rig(rate: 48_000)
        defer { rig.finish() }
        rig.atBuild = { [unowned rig] _ in
            rig.move(to: 96_000)
            throw BuildFailed()
        }
        rig.reconfigure()
        await until("the first build") { rig.builds.count == 1 }
        rig.catalog.devices = []
        await until("waiting for it") { rig.engine.lifecycleState == .recoveringOutput }
        XCTAssertEqual(rig.builds, [48_000])
    }

    /// A refusal that comes before the build notes any rate is never taken for a moved rate, even after a session at another.
    func testARefusalBeforeTheBuildIsNotRetried() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let rig = try Rig(rate: 48_000)
        defer { rig.finish() }
        var headphones = HeadphoneDeviceProfileConfiguration()
        headphones.enabled = true
        headphones.outputDeviceUID = "dac"
        // Refused at the build: headphones never play through a crossover's output.
        rig.engine.commitHeadphoneDeviceProfileConfiguration(
            headphones, after: rig.engine.publishingNothing(because: "the scheduled rebuild reads it"))
        rig.reconfigure()
        rig.move(to: 96_000)
        await until("failed") { rig.engine.lifecycleState == .failed }
        try await waitOutAnotherAttempt()
        XCTAssertTrue(rig.builds.isEmpty)
    }
}
