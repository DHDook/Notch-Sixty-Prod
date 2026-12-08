import SwiftUI
import XCTest
@testable import NotchSixty

/// E35 S3: `e35.speaker-3d` graduated. End to end through production wiring with no flag override: the sidebar row, the
/// hosted page's switch, the engine and the stored profile, a relaunch restoring it, the stereo start graph and a running
/// stereo session carrying the CROSSTALK stage at the eight standard rates, and "Surround from two speakers" offered on the
/// Program source card; plus the flags-off path. Graduated means available: nothing here arms anything (no microphone
/// is in the loop while playing).
@MainActor
final class Speaker3DGraduationTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private let flags = FeatureFlags()

    override func setUp() {
        super.setUp()
        flags.resetOverrides()
    }

    override func tearDown() {
        flags.resetOverrides()
        super.tearDown()
    }

    private func skipWhenGraduatedFlagsAreForcedOff() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "the nightly flags-off matrix forces graduated flags off; testFlagsOffPath covers that path")
    }

    private func stereoArrangement() -> SystemArrangement {
        let uid = "speaker3d-graduation-dac"
        return SystemArrangement(
            outputs: SystemOutputs(deviceUID: uid, detectedChannelCount: 2, channelsInUse: 2),
            layout: .stereo, bass: .fullRange, subwooferCount: 0,
            speakers: [ArrangedSpeaker(role: .frontLeft, feed: .direct(PhysicalOutputEndpoint(deviceUID: uid, channelIndex: 0))),
                       ArrangedSpeaker(role: .frontRight, feed: .direct(PhysicalOutputEndpoint(deviceUID: uid, channelIndex: 1)))])
    }

    private func tempRoot() -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("speaker3d-grad-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func playbackRows() -> [ProductionSection] {
        // The argument the shell's sidebar passes (ProductionRootView), read from the production flag store.
        ProductionSection.sidebarGroups(speaker3D: FeatureFlags().isEnabled(.speaker3D))
            .first { $0.title == "Playback" }?.sections ?? []
    }

    func testFlagIsGraduatedInReleaseAndDebugAndALaunchArgumentTurnsItOff() {
        XCTAssertTrue(FeatureFlag.all.contains(.speaker3D))
        XCTAssertTrue(FeatureFlag.speaker3D.graduated)
        let release = FeatureFlags(policy: .launchArgumentOnly, arguments: ["App"], environment: [:])
        XCTAssertTrue(release.isEnabled(.speaker3D))
        let off = FeatureFlags(policy: .launchArgumentOnly, arguments: ["App", "-NotchSixtyFeatures", "-e35.speaker-3d"], environment: [:])
        XCTAssertFalse(off.isEnabled(.speaker3D))
    }

    /// A user opens the 3D sound page from the sidebar, switches it on, the engine and the profile take it, a relaunch
    /// restores it, and the stereo session plays with the canceller at every standard rate. No flag is set in this test.
    func testPageEngineProfileAndStereoSessionWithNoFlagOverride() throws {
        try skipWhenGraduatedFlagsAreForcedOff()
        XCTAssertTrue(flags.isEnabled(.speaker3D), "default on")
        XCTAssertTrue(playbackRows().contains(.speaker3D), "the sidebar shows the 3D sound row")
        XCTAssertTrue(InterfaceMode.simple.shows(.speaker3D))

        let url = tempRoot().appendingPathComponent("profiles.json")
        let engine = AudioIOEngine()
        let profiles = ProductProfileController(engine: engine, storageURL: url)
        try profiles.replaceSelectedSystemArrangement(stereoArrangement())

        // The page's switch, hosted as the shell hosts it.
        let page = HostedPage(ProductionSpeaker3DView(engine: engine, profiles: profiles), size: CGSize(width: 1_280, height: 800))
        var switchedOn = false
        for index in page.controls(of: .toggle).indices {
            guard page.flip(page.controls(of: .toggle)[index]) else { continue }
            if engine.speaker3DSettings.enabled { switchedOn = true; break }
            page.flip(page.controls(of: .toggle)[index])
        }
        XCTAssertTrue(switchedOn, "the page's switch turns 3D sound on: \(page.outline)")
        let stored = try XCTUnwrap(profiles.selectedSystemProfile?.state.systemArrangement?.speaker3D)
        XCTAssertTrue(stored.enabled)
        XCTAssertEqual(engine.speaker3DSettings, stored)

        // Relaunch: the stored settings reach a fresh engine through the launch restore (it reads the flag, no override).
        let relaunchedEngine = AudioIOEngine()
        let relaunched = ProductProfileController(engine: relaunchedEngine, storageURL: url)
        relaunched.restoreSelectedLayers()
        XCTAssertEqual(relaunchedEngine.speaker3DSettings, stored, "launch restore applies it")

        for rate in Self.rates {
            // The stereo start graph, as `buildStereoTransport` builds it.
            let parameters = try XCTUnwrap(relaunchedEngine.speaker3DStereoParameters(sampleRate: rate), "\(rate)")
            var snapshot = try relaunchedEngine.stereoTransportStartGraph(sampleRate: rate)
            var configuration = try UnifiedGraphTranslator.stereoEligibility(snapshot: &snapshot, sampleRate: rate).get()
            configuration.stereoStages.crosstalk = parameters
            let spec = try configuration.makeSpec()
            XCTAssertEqual(spec.stages.first { $0.kind == N60_STAGE_CROSSTALK.rawValue }?.params, parameters, "\(rate)")

            // A running hardware-free stereo session takes it on its graph.
            let device = AudioOutputDevice(
                deviceID: 1, uid: "speaker3d-graduation-dac", name: "dac", nominalSampleRate: rate,
                availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: 2)
            let session = try CoreAudioTransportSession(testingSelectedOutput: device, sampleRate: rate)
            defer { session.stop(fadeOut: false) }
            XCTAssertTrue(session.publishForTesting(DSPGraphSnapshotStorage(unityAt: rate)), "\(rate)")
            let host = try XCTUnwrap(session.unifiedGraphHostForTesting, "\(rate)")
            try session.applyCrosstalk(parameters)
            let crosstalk = { host.spec.stages.first { $0.kind == N60_STAGE_CROSSTALK.rawValue } }
            let deadline = Date().addingTimeInterval(10)
            while crosstalk()?.params != parameters, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            XCTAssertEqual(crosstalk()?.params, parameters, "the running session carries the canceller at \(rate)")
        }

        // "Surround from two speakers" is offered beside the fold on the Program source card.
        XCTAssertTrue(ProgramSourceController(engine: AudioIOEngine(), profiles: relaunched).surroundOffered)
    }

    /// `-NotchSixtyFeatures -e35.speaker-3d`: no sidebar row, stored settings stay unapplied, no surround choice.
    func testFlagsOffPath() throws {
        flags.setEnabled(false, for: .speaker3D)
        XCTAssertFalse(playbackRows().contains(.speaker3D))
        let url = tempRoot().appendingPathComponent("profiles.json")
        var arrangement = stereoArrangement()
        arrangement.speaker3D = Speaker3DSettings(enabled: true, strength: 0.8, halfAngleDegrees: 30, distanceMeters: 2)
        let first = ProductProfileController(engine: AudioIOEngine(), storageURL: url)
        try first.replaceSelectedSystemArrangement(arrangement)
        let engine = AudioIOEngine()
        let profiles = ProductProfileController(engine: engine, storageURL: url)
        profiles.restoreSelectedLayers()
        XCTAssertEqual(engine.speaker3DSettings, Speaker3DSettings(), "flag off: stays off whatever the file says")
        XCTAssertNil(engine.speaker3DStereoParameters(sampleRate: 48_000))
        XCTAssertFalse(ProgramSourceController(engine: AudioIOEngine(), profiles: profiles).surroundOffered)
    }
}
