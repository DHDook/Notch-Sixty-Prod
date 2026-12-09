import CoreAudio
import XCTest
@testable import NotchSixty

/// E23 S9 part 7: `e23.idle-render` and `e23.overload-step-down` graduated. These tests use no flag override: they build the
/// production `ProductController` (which reads the flags and posts the idle switch), then drive the production stereo graph
/// host at the eight rates. With the nightly flags-off matrix (`NOTCHSIXTY_GRADUATED_FLAGS_OFF`) the default-on cases skip;
/// the flags-off path is covered by `IdleRenderWiringTests` (flag off never idles) and
/// `OverloadStepDownWiringTests.testFlagOffNeverShedsOrDisarms`.
@MainActor
final class E23GraduationTests: XCTestCase {
    private let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private let block = 512

    override func tearDown() {
        IdleRenderPolicy.setEnabledForTesting(FeatureFlags.isEnabledProcessWide(.idleRender))
        super.tearDown()
    }

    private func skipIfGraduatedFlagsAreForcedOff() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "the flags-off matrix switches graduated flags off")
    }

    private func engine(rate: Double, shedStages: Bool) throws -> AudioIOEngine {
        let output = AudioOutputDevice(
            deviceID: 9_523, uid: "e23grad-out", name: "Out", nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: 2)
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: [output]))
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: "e23grad-out")
        if shedStages {
            var dynamics = DynamicsConfiguration()
            dynamics.spectralDenoiser.enabled = true
            dynamics.multibandCompressor.enabled = true
            dynamics.deEsser.enabled = true
            try engine.replaceDynamicsConfiguration(dynamics)
        }
        return engine
    }

    private func stereoSpec(_ engine: AudioIOEngine, rate: Double) throws -> UnifiedGraphSpec {
        var snapshot = try engine.stereoTransportStartGraph(sampleRate: rate)
        return try XCTUnwrap(UnifiedGraphTranslator.stereoConfiguration(snapshot: &snapshot, sampleRate: rate)).makeSpec()
    }

    private final class LateTarget: OverloadShedTarget {
        let host: UnifiedGraphHost
        var lateBlocks: UInt64 = 0
        init(host: UnifiedGraphHost) { self.host = host }
        var instanceID: GraphHostInstanceID { host.instanceID }
        func renderLoad() -> UnifiedGraphRenderLoad? {
            UnifiedGraphRenderLoad(windowBlocks: 0, meanLoad: 0, peakLoad: 0, lateBlocks: lateBlocks, lateBlocksInRebuild: 0)
        }
        func setShedKinds(_ kinds: Set<UInt32>) throws { try host.setShedKinds(kinds) }
        func repairShed(confirming previous: Set<UInt32>) -> Set<UInt32> { host.repairShed(confirming: previous) }
        var currentShedKinds: Set<UInt32> { host.currentShedKinds }
        var stageKinds: Set<UInt32> { host.stageKinds }
    }

    private final class Environment: OverloadStepDownEnvironment {
        var overloadTarget: OverloadShedTarget?
        var overloadContext: OverloadContextKey?
        var measurementActive = false
        var overloadOutputDevice: AudioObjectID?
    }

    func testBothFlagsAreGraduatedAndStayRegistered() {
        for flag in [FeatureFlag.idleRender, .overloadStepDown] {
            XCTAssertTrue(FeatureFlag.all.contains(flag), flag.id)
            XCTAssertTrue(flag.graduated, flag.id)
            XCTAssertTrue(flag.resolvedDefault, flag.id)
        }
    }

    func testReleaseUserGetsBothOnAndCanSwitchEachOffAndOnAgain() {
        let defaults = UserDefaults(suiteName: "e23grad.\(UUID().uuidString)")!
        func store(_ arguments: [String]) -> FeatureFlags {
            FeatureFlags(known: FeatureFlag.all, defaults: defaults, policy: .launchArgumentOnly,
                         arguments: arguments, environment: [:])
        }
        for flag in [FeatureFlag.idleRender, .overloadStepDown] {
            XCTAssertTrue(store([]).isEnabled(flag), flag.id)
            XCTAssertFalse(store(["-NotchSixtyFeatures", "-\(flag.id)"]).isEnabled(flag), flag.id)
            XCTAssertFalse(store(["-NotchSixtyFeatures", "\(flag.id)=off"]).isEnabled(flag), flag.id)
            XCTAssertTrue(store(["-NotchSixtyFeatures", "\(flag.id)=on"]).isEnabled(flag), flag.id)
        }
    }

    /// Production wiring with defaults: `ProductController` posts the idle switch and builds an enabled step-down; the
    /// production stereo host then idles on silence and wakes on programme, and the step-down sheds on late blocks.
    func testDefaultsReachTheLiveStereoGraphAtEveryRate() throws {
        try skipIfGraduatedFlagsAreForcedOff()
        let product = ProductController(audioEngine: try engine(rate: 48_000, shedStages: false))
        XCTAssertTrue(IdleRenderPolicy.isEnabled, "the product controller posts the idle switch from the graduated flag")
        XCTAssertEqual(product.overloadStepDown?.enabled, true, "production builds an enabled step-down")

        for rate in rates {
            // Idle: the host a live stereo session builds opts in, and silence stops rendering.
            let idleHost = try UnifiedGraphHost(spec: try stereoSpec(try engine(rate: rate, shedStages: false), rate: rate))
            defer { idleHost.release() }
            idleHost.enableIdleRender()
            XCTAssertTrue(idleHost.idlePolicyOn, "\(rate)")
            let zeros = [[Float]](repeating: [Float](repeating: 0, count: block), count: Int(idleHost.inputChannels))
            let tone = (0..<Int(idleHost.inputChannels)).map { lane in
                (0..<block).map { 0.25 * Float(sin(2 * Double.pi * (220 + 130 * Double(lane)) * Double($0) / rate)) }
            }
            for _ in 0..<4 { _ = try idleHost.processOffline(input: tone, frames: block) }
            let hold = try XCTUnwrap(idleHost.idleStatus()).holdFrames
            for _ in 0..<(Int(Double(hold) / Double(block)) + Int(rate / Double(block)) + 4) {
                _ = try idleHost.processOffline(input: zeros, frames: block)
            }
            let idle = try XCTUnwrap(idleHost.idleStatus())
            XCTAssertEqual(idle.idle, 1, "silence idles by default at \(rate)")
            XCTAssertGreaterThan(idle.idleBlocks, 0, "\(rate)")
            XCTAssertEqual(idle.refusedTail, 0, "\(rate)")
            _ = try idleHost.processOffline(input: tone, frames: block)
            XCTAssertEqual(try XCTUnwrap(idleHost.idleStatus()).idle, 0, "programme wakes it at \(rate)")

            // Step-down: the coordinator, enabled as the product built it, sheds on late blocks.
            let shedHost = try UnifiedGraphHost(spec: try stereoSpec(try engine(rate: rate, shedStages: true), rate: rate))
            defer { shedHost.release() }
            let target = LateTarget(host: shedHost)
            let environment = Environment()
            environment.overloadTarget = target
            environment.overloadContext = OverloadContextKey(outputDeviceUID: "o", sampleRate: rate, layout: "stereo")
            let coordinator = OverloadStepDownCoordinator(
                enabled: try XCTUnwrap(product.overloadStepDown).enabled, environment: environment, treatments: nil)
            coordinator.poll()
            for _ in 0..<3 { target.lateBlocks += 3; coordinator.poll() }
            XCTAssertFalse(shedHost.currentShedKinds.isEmpty, "late blocks shed optional stages by default at \(rate)")
            coordinator.restoreAll()
            XCTAssertTrue(shedHost.currentShedKinds.isEmpty, "Restore all brings them back at \(rate)")
        }
    }
}
