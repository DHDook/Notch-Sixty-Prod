import SwiftUI
import XCTest
@testable import NotchSixty

/// E23 G129: closing the main window and opening it again reruns the window's launch work and the page's appearance work.
/// With nothing changed, none of it may reach the running engine, so a resting engine stays resting. The cause was the
/// stereo publish handing the Quiet Zone feed its disabled tonal snapshot again: the feed counts as busy until it adopts
/// one, which restarted the idle hold although the graph itself was unchanged.
@MainActor
final class ReopenKeepsIdleTests: XCTestCase {
    private var suite = testSuiteName(""), defaults = ProductProcessEnvironment.preferences

    override func setUp() async throws {
        suite = testSuiteName("ReopenKeepsIdleTests-\(UUID().uuidString)")
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDown() async throws { defaults.removePersistentDomain(forName: suite) }

    private final class NoDeviceVolume: MasterVolumeDeviceControlling {
        var onExternalChange: (() -> Void)?
        func inspect(deviceID: AudioDeviceID) throws -> MasterVolumeDeviceSnapshot { .init(capabilities: .softwareOnly, level: nil, muted: nil) }
        func setVolume(_ level: Double, deviceID: AudioDeviceID) throws {}
        func setMuted(_ muted: Bool, deviceID: AudioDeviceID) throws {}
        func monitor(deviceID: AudioDeviceID?) throws {}
        func stopMonitoring() {}
    }

    private func output(rate: Double) -> AudioOutputDevice {
        AudioOutputDevice(
            deviceID: 41, uid: "dac", name: "Desk DAC", nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: 2)
    }

    private func makeEngine(rate: Double) throws -> AudioIOEngine {
        let engine = AudioIOEngine(
            deviceCatalog: OfflineOutputCatalog(devices: [output(rate: rate)]), masterVolumeController: NoDeviceVolume(),
            masterVolumeStore: UserDefaultsMasterVolumeStore(defaults: defaults))
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: "dac")
        return engine
    }

    /// The app's stereo session as a plain speaker setup starts it: the Quiet Zone feed hosted (disarmed), taps installed.
    private func startSession(on engine: AudioIOEngine, rate: Double) throws -> (CoreAudioTransportSession, UnifiedGraphHost) {
        let session = try CoreAudioTransportSession(testingSelectedOutput: output(rate: rate), sampleRate: rate)
        session.markIOStartedForTesting()
        session.hostsQuietZoneFeedRequested = true
        session.setInitialAnalyserTaps(installed: true)
        try engine.installTestingStereoSession(session)
        try engine.publishStereoGraph(to: session, masterGainLinear: engine.currentMasterSoftwareGain)
        let host = try XCTUnwrap(session.unifiedGraphHostForTesting)
        XCTAssertTrue(host.retainedResource is ProfileAncFeed)
        return (session, host)
    }

    private func renderSilence(_ host: UnifiedGraphHost, blocks: Int = 1) throws {
        let zeros = [[Float]](repeating: [Float](repeating: 0, count: 512), count: Int(host.inputChannels))
        for _ in 0..<blocks { _ = try host.processOffline(input: zeros, frames: 512) }
    }

    private func rest(_ host: UnifiedGraphHost, rate: Double) throws {
        try renderSilence(host)  // the hold is known once a block has rendered
        let hold = Double(try XCTUnwrap(host.idleStatus()).holdFrames)
        try renderSilence(host, blocks: Int((hold + 0.25 * rate) / 512) + 1)
        XCTAssertEqual(try XCTUnwrap(host.idleStatus()).idle, 1, "the engine rests after silence at \(rate)")
    }

    private func assertStillResting(_ host: UnifiedGraphHost, after step: String) throws {
        try renderSilence(host)
        let status = try XCTUnwrap(host.idleStatus())
        XCTAssertEqual(status.blockers, 0, step)
        XCTAssertEqual(status.idle, 1, step)
        XCTAssertEqual(status.entries, 1, "the hold never restarted: \(step)")
    }

    func testReopeningTheWindowLeavesARestingEngineResting() async throws {
        try requireGraduated(.idleRender)
        let wasEnabled = IdleRenderPolicy.isEnabled
        IdleRenderPolicy.setEnabledForTesting(true)
        defer { IdleRenderPolicy.setEnabledForTesting(wasEnabled) }
        let rate = 96_000.0
        let engine = try makeEngine(rate: rate)
        let product = ProductController(audioEngine: engine, processingOffSilenceDefaults: defaults)
        let preferences = ApplicationPreferences(defaults: defaults)
        // The main window's content and its launch task (NotchSixtyApp), with the root view's own appearance work.
        func openWindow() async -> HostedPage {
            let page = HostedPage(ProductionRootView(product: product, navigation: ProductionNavigation()),
                                  size: CGSize(width: 1_280, height: 900))
            page.window.orderFront(nil)
            product.prepareForUse()
            preferences.apply(to: product.audioEngine)
            await product.startAtLaunch()
            page.settle(1)
            return page
        }
        var page: HostedPage? = await openWindow()
        let (session, host) = try startSession(on: engine, rate: rate)
        defer { session.stop(fadeOut: false) }
        page?.settle(1)
        try rest(host, rate: rate)
        let changes = host.graphChangeCount

        page?.window.contentView = nil  // closing tears the page down; hiding does not
        page = nil
        try await Task.sleep(nanoseconds: 500_000_000)
        try assertStillResting(host, after: "window closed")

        product.prepareForUse()
        try assertStillResting(host, after: "prepareForUse")
        preferences.apply(to: product.audioEngine)
        try assertStillResting(host, after: "preferences")
        await product.startAtLaunch()
        try assertStillResting(host, after: "startAtLaunch")
        page = await openWindow()
        try assertStillResting(host, after: "window reopened")
        page?.settle(2)
        try assertStillResting(host, after: "reopened page settled")
        XCTAssertEqual(host.graphChangeCount, changes, "nothing was published to the graph")
        page?.window.contentView = nil
    }

    func testRepublishingAnUnchangedGraphKeepsIdleAndARealChangeStillPublishes() throws {
        try requireGraduated(.idleRender)
        let wasEnabled = IdleRenderPolicy.isEnabled
        IdleRenderPolicy.setEnabledForTesting(true)
        defer { IdleRenderPolicy.setEnabledForTesting(wasEnabled) }
        for rate in [44_100.0, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000] {
            let engine = try makeEngine(rate: rate)
            let (session, host) = try startSession(on: engine, rate: rate)
            defer { session.stop(fadeOut: false) }
            try rest(host, rate: rate)
            let changes = host.graphChangeCount

            try engine.publishStereoGraph(to: session, masterGainLinear: engine.currentMasterSoftwareGain)
            try assertStillResting(host, after: "unchanged republish at \(rate)")
            try engine.clearAmbientCompensationRuntimeTarget()
            try assertStillResting(host, after: "ambient clear at \(rate)")
            XCTAssertEqual(host.graphChangeCount, changes)

            try engine.publishStereoGraph(to: session, masterGainLinear: engine.currentMasterSoftwareGain * 0.5)
            XCTAssertGreaterThan(host.graphChangeCount, changes, "a real change still reaches the graph at \(rate)")
        }
    }

    func testTheFeedGetsATonalSnapshotOnlyWhenItSaysSomethingNew() throws {
        let feed = try XCTUnwrap(ProfileAncFeed(stereoSampleRate: 48_000))
        let context = UnsafeMutableRawPointer(feed.pointer)
        var samples = [Float](repeating: 0, count: 4 * 512)
        func render() {
            samples.withUnsafeMutableBufferPointer { buffer in
                let lanes: [UnsafeMutablePointer<Float>?] = (0..<4).map { buffer.baseAddress! + $0 * 512 }
                let outputs = lanes.compactMap { $0 }
                let inputs = outputs.map { UnsafePointer($0) }
                _ = inputs.withUnsafeBufferPointer { input in
                    outputs.withUnsafeBufferPointer { out in
                        N60AncLaneFeedProcess(context, input.baseAddress!, out.baseAddress!, 4, 512)
                    }
                }
            }
        }
        var disabled = N60ActiveQuietZoneSnapshotMakeBypassed()
        var enabled = disabled
        enabled.enabled = true

        XCTAssertTrue(feed.publishTonal(&disabled))
        XCTAssertEqual(N60AncLaneFeedQuiescent(context), 0, "the first one is handed over")
        render()
        XCTAssertEqual(N60AncLaneFeedQuiescent(context), 1)
        XCTAssertTrue(feed.publishTonal(&disabled))
        XCTAssertEqual(N60AncLaneFeedQuiescent(context), 1, "the same again is not")
        for _ in 0..<2 {
            XCTAssertTrue(feed.publishTonal(&enabled))
            XCTAssertEqual(N60AncLaneFeedQuiescent(context), 0, "an enabled one always is")
            render()
        }
        XCTAssertTrue(feed.publishTonal(&disabled))
        render()
        XCTAssertEqual(N60AncLaneFeedQuiescent(context), 1, "switching it off reached the feed")
    }
}
