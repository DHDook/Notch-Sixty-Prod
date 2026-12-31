import CoreAudio
import XCTest
@testable import NotchSixty

/// E40 S5: launch, Start, Stop and Quit through the production objects and actions (`ProductController.startProcessing`,
/// the menu bar's Stop, `shutdownForTermination`), with fake devices and a fake routed transport. Swift 6 mode adds a
/// thread check when a main-actor closure is called, so this walks the wiring those checks sit on. Real hardware is a
/// bench check (E22).
@MainActor
final class LaunchStartStopQuitTests: XCTestCase {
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
        init(_ catalog: Catalog) { self.catalog = catalog }
        func start() throws {}
        func monitorSampleRate(of deviceID: AudioDeviceID?) throws {}
        func monitorMemberSampleRates(of deviceIDs: [AudioDeviceID]) throws {}
        func removeSelectedOutputSampleRateMonitor() {}
        func nominalSampleRate(of deviceID: AudioDeviceID) -> Double? {
            catalog.devices.first { $0.deviceID == deviceID }?.nominalSampleRate
        }
        func stop() {}
    }

    private final class Volume: MasterVolumeDeviceControlling {
        var onExternalChange: (() -> Void)?
        func inspect(deviceID: AudioDeviceID) throws -> MasterVolumeDeviceSnapshot {
            MasterVolumeDeviceSnapshot(
                capabilities: MasterVolumeDeviceCapabilities(
                    volumeReadable: true, volumeWritable: true, muteReadable: true, muteWritable: true),
                level: 0.5, muted: false)
        }
        func setVolume(_ level: Double, deviceID: AudioDeviceID) throws {}
        func setMuted(_ muted: Bool, deviceID: AudioDeviceID) throws {}
        func monitor(deviceID: AudioDeviceID?) throws {}
        func stopMonitoring() {}
    }

    private var defaults: UserDefaults!
    private var suiteName = testSuiteName("")

    override func setUp() async throws {
        suiteName = testSuiteName("LaunchStartStopQuitTests.\(UUID().uuidString)")
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        DriverPathForTests.release()
        defaults.removePersistentDomain(forName: suiteName)
    }

    func testLaunchStartStopStartQuitAtEveryRate() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        for rate in [44_100.0, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000] {
            try await launchStartStopStartQuit(rate: rate)
        }
    }

    private func launchStartStopStartQuit(rate: Double) async throws {
        let catalog = Catalog()
        catalog.devices = [AudioOutputDevice(
            deviceID: 41, uid: "dac", name: "DAC", nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: 4)]
        let engine = AudioIOEngine(
            deviceCatalog: catalog, eventMonitor: Monitor(catalog), masterVolumeController: Volume())
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: "dac")
        func ep(_ channel: UInt32) -> PhysicalOutputEndpoint { PhysicalOutputEndpoint(deviceUID: "dac", channelIndex: channel) }
        try engine.replaceSpeakerRoutingConfiguration(SpeakerRoutingTemplate.twoWay.build(
            mains: [.init(lane: 0, name: "Left", endpoints: [ep(0), ep(1)]),
                    .init(lane: 1, name: "Right", endpoints: [ep(2), ep(3)])],
            crossoverHz: [2_000])!)
        var sessions = 0
        engine.transport.routedSessionFactoryForTesting = { request in
            sessions += 1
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
        defer {
            engine.stop()
            engine.transport.routedSessionFactoryForTesting = nil
        }

        // Launch.
        let product = ProductController(audioEngine: engine, processingOffSilenceDefaults: defaults)
        XCTAssertEqual(engine.lifecycleState, .idle, "\(rate): launch starts nothing")

        // Start.
        try await product.startProcessing()
        XCTAssertEqual(engine.lifecycleState, .running, "\(rate)")
        XCTAssertEqual(engine.nChannelTransportSession?.outputFormat.sampleRate, rate)
        XCTAssertEqual(sessions, 1, "\(rate)")

        // Stop, as the menu bar toggle does.
        engine.switchProcessingOff()
        XCTAssertNotEqual(engine.lifecycleState, .running, "\(rate)")
        XCTAssertNotEqual(engine.lifecycleState, .failed, "\(rate): \(engine.lastErrorDescription ?? "")")

        // Start again, then Quit while playing.
        try await product.startProcessing()
        XCTAssertEqual(engine.lifecycleState, .running, "\(rate)")
        product.shutdownForTermination()
        XCTAssertEqual(engine.lifecycleState, .idle, "\(rate)")
        XCTAssertNil(engine.nChannelTransportSession, "\(rate): Quit leaves no session")
        XCTAssertNil(engine.transportSession, "\(rate)")
    }
}
