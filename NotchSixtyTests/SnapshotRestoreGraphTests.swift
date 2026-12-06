import CoreAudio
import XCTest
@testable import NotchSixty

/// E31 S7 (G19): a snapshot restore on a running graph session (the hardware-free session behind the engine's test seam)
/// publishes a graph whose spec is byte-equal to the one live when the snapshot was taken, through the live setters: the
/// session is never restarted or replaced, and the engine stays running.
@MainActor
final class SnapshotRestoreGraphTests: XCTestCase {
    private static let labels: [AudioChannelLabel] = [
        kAudioChannelLabel_Left, kAudioChannelLabel_Right, kAudioChannelLabel_Center,
        kAudioChannelLabel_LFEScreen, kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RightSurround,
    ]

    private var bassOn: BassManagementConfiguration {
        var bass = BassManagementConfiguration()
        bass.enabled = true
        return bass
    }

    private func makeEngine(rate: Double) throws -> (AudioIOEngine, CoreAudioNChannelTransportSession) {
        let plan = LiveNChannelOutputRoutePlan(
            programLayout: .fiveOne, orderedDeviceUIDs: ["fixture"], referenceDeviceUID: "fixture",
            physicalChannelCount: 7, programPhysicalChannels: [5, 4, 3, N60_LIVE_PHYSICAL_CHANNEL_UNMAPPED, 1, 0],
            subwooferPhysicalChannels: [6], subwooferCount: 1, bassManagementEnabled: true,
            speakerCalibrations: [:], subwooferCalibrations: [nil])
        let renderGraph = try LiveNChannelRenderGraphCompiler.makeGraph(
            routePlan: plan, sampleRate: rate, gainConfiguration: DSPGainConfiguration(), bassManagementConfiguration: bassOn)
        let descriptions = Self.labels.map { AudioChannelDescription(mChannelLabel: $0, mChannelFlags: [], mCoordinates: (0, 0, 0)) }
        var inputMap = N60ProgramInputMap()
        XCTAssertTrue(descriptions.withUnsafeBufferPointer {
            N60ProgramInputMapCompile($0.baseAddress!, UInt32($0.count), renderGraph.programLayout, &inputMap)
        })
        let configuration = try XCTUnwrap(UnifiedGraphTranslator.nChannelConfiguration(
            routePlan: plan, sampleRate: rate, gainConfiguration: DSPGainConfiguration(), bassManagementConfiguration: bassOn))
        let device = AudioOutputDevice(
            deviceID: 77, uid: "fixture", name: "Fixture", nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)])
        let session = try CoreAudioNChannelTransportSession(
            testingSelectedOutput: device, routePlan: plan, renderGraph: renderGraph, inputMap: inputMap,
            sampleRate: rate, unifiedGraphConfiguration: configuration)
        let engine = AudioIOEngine()
        try engine.replaceBassManagementConfiguration(bassOn)
        try engine.installTestingNChannelSession(session)
        return (engine, session)
    }

    private func edit(_ engine: AudioIOEngine, profiles: ProductProfileController, crossover: Double, outputDB: Double) throws {
        var bass = engine.bassManagementConfiguration
        bass.frequencyHz = crossover
        try profiles.replaceSelectedSystemBassManagement(bass)
        var gain = engine.gainConfiguration
        gain.outputGainDB = outputDB
        try engine.replaceGainConfiguration(gain)
    }

    func testRestorePublishesTheSavedSpecLiveWithoutRestartingAtEveryRate() throws {
        for rate in SignalPathFixtures.rates {
            let (engine, session) = try makeEngine(rate: rate)
            defer { engine.removeTestingNChannelSession() }
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("E31S7-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let profiles = ProductProfileController(engine: engine, storageURL: root.appendingPathComponent("profiles.json"))
            let store = ConfigurationSnapshotStore(url: root.appendingPathComponent("snapshots.json"))
            let service = ConfigurationSnapshotService(engine: engine, profiles: profiles, store: store)
            let host = try XCTUnwrap(session.unifiedGraphReadback, "rate \(rate)")

            try edit(engine, profiles: profiles, crossover: 90, outputDB: -3)
            XCTAssertTrue(host.waitForDeferredBuilds())
            let saved = service.save(named: "A")
            let specAtSave = host.spec

            try edit(engine, profiles: profiles, crossover: 120, outputDB: -8)
            XCTAssertTrue(host.waitForDeferredBuilds())
            XCTAssertNotEqual(host.spec, specAtSave, "the edit moved the graph at \(rate)")

            try service.restore(saved.id)
            XCTAssertTrue(host.waitForDeferredBuilds())
            XCTAssertEqual(host.spec, specAtSave, "the restored graph is the saved one, parameter for parameter, at \(rate)")
            XCTAssertTrue(engine.nChannelTransportSession === session, "the session was not replaced at \(rate)")
            XCTAssertTrue(session.unifiedGraphReadback === host, "the graph host was not rebuilt at \(rate)")
            XCTAssertEqual(engine.lifecycleState, .running, "rate \(rate)")
        }
    }
}
