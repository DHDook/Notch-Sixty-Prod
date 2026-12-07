import XCTest
@testable import NotchSixty

/// E23 (owner bug report, 6 Dec 2026): a test build from before E23 K1b (#749) crashed with "Thread stack size exceeded"
/// on its `dsp-graph-publication` queue while the EQ phase mode and then the preset were switched: the old C publish
/// function put a very large graph description on the stack of a 512 KB dispatch worker. K1b removed that function and
/// queue. The graph now publishes through `UnifiedGraphHost`, whose description holds only pointers to heap arrays, and
/// a heavy rebuild builds on `applyOffCaller`'s GCD queue (512 KB worker threads).
///
/// The same sequence at the worst case (every EQ band in use on both lanes, two lanes of the 340 ms linear-phase FIR,
/// 261,121 taps at 384 kHz, with the dynamics, crossover and protection stages on):
/// - every step that runs off the main actor in production (the linear-phase FIR design, the graph build, the
///   synchronous and the prepared publish, a render block) runs on a 512 KB thread and must use under half of it;
/// - the steps that run on the main actor (the stereo snapshot and its translation to a graph spec) build the 137 KB
///   `N60DSPGraphSnapshot` in heap storage (`DSPGraphSnapshotStorage`, E23 G114, owner 6 Dec 2026: fix now), so they
///   also run on a 512 KB thread and must use under half of it.
/// A frame that outgrows its stack hits the guard page and crashes the test run, as the owner's build did.
final class GraphPublishStackDepthTests: XCTestCase {
    private static let workerStack = 512 * 1_024
    /// Half the worker stack: the headroom left for callers above the publish (the GCD and Swift runtime frames).
    private static let workerBudget = workerStack / 2
    private static let block = 512

    override func setUp() {
        super.setUp()
        GraphStereoRig.suspendOutputProtection()
    }

    override func tearDown() {
        GraphStereoRig.restoreOutputProtection()
        super.tearDown()
    }

    func testPhaseModeAndPresetSwitchPublishFitA512KBWorkerStackAt384kHz() throws {
        try assertSequenceFits(rate: 384_000)
    }

    func testPhaseModeAndPresetSwitchPublishFitA512KBWorkerStackAt44100Hz() throws {
        try assertSequenceFits(rate: 44_100)
    }

    /// The prepared publish that `applyOffCaller` runs on its own GCD queue (a 512 KB worker thread in production), at
    /// the worst-case FIR length and 384 kHz, swaps in without crashing.
    func testOffCallerBuildOfTheLongestLinearPhaseEQSwapsInOnItsQueue() throws {
        let rate = 384_000.0
        let minimum = try spec(Self.presetA(phase: .minimumPhase), program: nil, rate: rate)
        let linearPreset = Self.presetA(phase: .linearPhase)
        let linear = try spec(linearPreset, program: try designFIR(linearPreset, rate: rate), rate: rate)
        let host = try UnifiedGraphHost(spec: minimum)
        defer { host.release() }
        _ = try host.processOffline(input: Self.noise(), frames: Self.block)
        let outcome = OutcomeBox()
        let result = try host.applyOffCaller(linear) { outcome.set($0) }
        XCTAssertEqual(result, .building, "a 261,121-tap FIR pair is a heavy topology change and builds off the caller")
        XCTAssertTrue(host.waitForDeferredBuilds(timeout: 60))
        switch outcome.get() {
        case .success(let applied): XCTAssertEqual(applied, .published)
        case .failure(let error): XCTFail("deferred build failed: \(error)")
        case nil: XCTFail("the deferred build never completed")
        }
        // A twin that took the same change synchronously, as `UnifiedGraphOffCallerPublishTests` checks it.
        let twin = try UnifiedGraphHost(spec: minimum)
        defer { twin.release() }
        _ = try twin.processOffline(input: Self.noise(), frames: Self.block)
        XCTAssertEqual(try twin.apply(linear), .published)
        XCTAssertEqual(host.spec, twin.spec, "the linear-phase graph is the one in place")
        XCTAssertEqual(host.latencyFrames, twin.latencyFrames)
    }

    /// E23 G117: the render thread's depth. `n60::runDsp` inlines the compressor, expander and dynamic EQ, so its frame is
    /// about 71 KB at -O2 as well as in Debug; the IO thread has the same 512 KB. A render block through the
    /// heaviest dynamics (compressor and expander, then the dynamic EQ) must use under a quarter of that stack (4x
    /// headroom), at the highest rate (the longest blocks and sections).
    func testRenderBlockUsesUnderAQuarterOfA512KBStackAt384kHz() throws {
        try assertRenderFits(rate: 384_000)
    }

    func testRenderBlockUsesUnderAQuarterOfA512KBStackAt44100Hz() throws {
        try assertRenderFits(rate: 44_100)
    }

    private func assertRenderFits(rate: Double) throws {
        var dynamicEQ = Self.presetB()
        dynamicEQ.eq.phaseMode = .minimumPhase
        for preset in [Self.presetA(phase: .minimumPhase), dynamicEQ] {
            let built = try spec(preset, program: nil, rate: rate)
            let host = try UnifiedGraphHost(spec: built)
            defer { host.release() }
            _ = try host.processOffline(input: Self.noise(), frames: Self.block)  // allocations and warm-up off the measured thread
            var failure: String?
            let measured = SmallStackThread.run(stackBytes: Self.workerStack) {
                do {
                    for _ in 0..<4 { try self.render(host) }
                } catch {
                    failure = "render: \(error)"
                }
            }
            XCTAssertNil(failure, "at \(rate)")
            print("GraphPublishStackDepthTests: render peak stack at \(rate) Hz: \(measured.peakBytes) bytes")
            XCTAssertLessThan(measured.peakBytes, Self.workerStack / 4, "render block stack at \(rate) Hz")
        }
    }

    // MARK: The sequence

    private func assertSequenceFits(rate: Double) throws {
        // Main actor in production: snapshot, program attach, translation, spec. Measured on a main-sized stack.
        var specs: Specs?
        var failure: String?
        let presetA = Self.presetA(phase: .minimumPhase)
        let presetALinear = Self.presetA(phase: .linearPhase)
        let presetB = Self.presetB()
        // Off the main actor in production: the linear-phase FIR designs (EQ phase switch and preset switch).
        var programs: (a: UnifiedGraphFIRProgram, b: UnifiedGraphFIRProgram)?
        let design = SmallStackThread.run(stackBytes: Self.workerStack) {
            do {
                programs = (try self.designFIR(presetALinear, rate: rate), try self.designFIR(presetB, rate: rate))
            } catch {
                failure = "FIR design: \(error)"
            }
        }
        let designed = try XCTUnwrap(programs, failure ?? "no FIR designed at \(rate)")
        XCTAssertEqual(designed.a.left.count, EQLinearPhaseLength.ms340.tapCount(sampleRate: rate))

        let snapshots = SmallStackThread.run(stackBytes: Self.workerStack) {
            do {
                specs = Specs(
                    minimum: try self.spec(presetA, program: nil, rate: rate),
                    linear: try self.spec(presetALinear, program: designed.a, rate: rate),
                    presetB: try self.spec(presetB, program: designed.b, rate: rate))
            } catch {
                failure = "snapshot to spec: \(error)"
            }
        }
        let built = try XCTUnwrap(specs, failure ?? "no spec at \(rate)")

        var publishes = 0
        let publish = SmallStackThread.run(stackBytes: Self.workerStack) {
            do {
                publishes = try self.phaseModeThenPresetSwitch(built)
            } catch {
                failure = "publish: \(error)"
            }
        }
        XCTAssertNil(failure, "at \(rate)")
        XCTAssertEqual(publishes, 5, "every publish swapped in at \(rate)")

        print("GraphPublishStackDepthTests: peak stack at \(rate) Hz: FIR design \(design.peakBytes), "
            + "snapshot and spec \(snapshots.peakBytes), publish and render \(publish.peakBytes) bytes")
        XCTAssertLessThan(design.peakBytes, Self.workerBudget, "FIR design stack at \(rate) Hz")
        XCTAssertLessThan(publish.peakBytes, Self.workerBudget, "graph build, publish and render stack at \(rate) Hz")
        XCTAssertLessThan(snapshots.peakBytes, Self.workerBudget, "snapshot and spec stack at \(rate) Hz")
    }

    private struct Specs {
        let minimum: UnifiedGraphSpec
        let linear: UnifiedGraphSpec
        let presetB: UnifiedGraphSpec
    }

    /// Minimum phase (preset A); the phase mode switch to 340 ms linear phase (synchronous publish); a preset switch
    /// (preset B, prepared publish, as `applyOffCaller` builds it); back to preset A at minimum phase (prepared); and the
    /// linear-phase preset A again (synchronous). Returns the number of publishes that swapped in.
    private func phaseModeThenPresetSwitch(_ specs: Specs) throws -> Int {
        var publishes = 0
        let host = try UnifiedGraphHost(spec: specs.minimum)
        defer { host.release() }
        try render(host)
        publishes += 1
        try host.apply(specs.linear)
        try render(host)
        publishes += 1
        if try swapPrepared(specs.presetB, into: host) { publishes += 1 }
        try render(host)
        if try swapPrepared(specs.minimum, into: host) { publishes += 1 }
        try render(host)
        try host.apply(specs.linear)
        try render(host)
        publishes += 1
        return publishes
    }

    private func swapPrepared(_ spec: UnifiedGraphSpec, into host: UnifiedGraphHost) throws -> Bool {
        guard let plan = try host.planPreparedPublish(spec) else {
            XCTFail("a preset switch is a topology change and builds a snapshot")
            return false
        }
        let prepared = try UnifiedGraphPreparedPublish(plan)
        let result = try host.applyPrepared(prepared)
        XCTAssertEqual(result, .published)
        return result == .published
    }

    private func render(_ host: UnifiedGraphHost) throws {
        let out = try host.processOffline(input: Self.noise(), frames: Self.block)
        XCTAssertTrue(out.allSatisfy { $0.allSatisfy(\.isFinite) })
    }

    // MARK: Production steps

    /// The off-main FIR design: the production designer (at the stored length when the Equalizer enhancements flag is
    /// on), then both lanes at the longest length, so the worst case is built whatever the flag says.
    private func designFIR(_ preset: Preset, rate: Double) throws -> UnifiedGraphFIRProgram {
        _ = try EQFIRDesigner.design(preset.eq, sampleRate: rate)
        let eq = preset.eq
        let lanes: (EQEditChannel, EQEditChannel) = (.left, .right)
        let left = try EQLinearPhaseDesigner.design(
            bands: eq.linearPhaseBands(for: lanes.0, sampleRate: rate), sampleRate: rate, length: .ms340)
        let right = try EQLinearPhaseDesigner.design(
            bands: eq.linearPhaseBands(for: lanes.1, sampleRate: rate), sampleRate: rate, length: .ms340)
        return UnifiedGraphFIRProgram(
            generation: 7, left: left.taps, right: right.taps, declaredLatencyFrames: left.info.groupDelayFrames)
    }

    /// The main-actor steps: the stereo snapshot, the program attach, the translation and the spec.
    private func spec(_ preset: Preset, program: UnifiedGraphFIRProgram?, rate: Double) throws -> UnifiedGraphSpec {
        let snapshot = try preset.eq.makeGraphSnapshotStorage(
            sampleRate: rate, gainConfiguration: DSPGainConfiguration(),
            bassManagementConfiguration: BassManagementConfiguration(),
            playbackConfiguration: PlaybackControlConfiguration(), dynamicsExtrasEnabled: false)
        preset.extraStages(&snapshot.value, rate)
        if let program {
            let taps = UInt32(program.left.count)
            let info = N60ConvolutionProgramInfo(
                prepared: true, generation: program.generation, tapCount: taps,
                partitionCount: N60ConvolutionPartitionCountForTapCount(taps),
                engineLatencyFrames: N60_CONVOLUTION_PARTITION_FRAMES, declaredLatencyFrames: program.declaredLatencyFrames)
            XCTAssertTrue(N60DSPGraphSnapshotSetConvolutionProgram(&snapshot.value, 0, info, true))
        }
        let configuration = try UnifiedGraphTranslator.stereoEligibility(
            snapshot: &snapshot.value, sampleRate: rate,
            programs: { kind, generation in kind == .convolution && generation == program?.generation ? program : nil },
            firScheme: UnifiedGraphFIRScheme.nonUniform
        ).mapError { StackTestError.refused("\($0)") }.get()
        return try configuration.makeSpec()
    }

    // MARK: Configurations

    private struct Preset {
        var eq: StereoEQConfiguration
        var extraStages: (inout N60DSPGraphSnapshot, Double) -> Void
    }

    /// `count` bands spread geometrically from `low` to `high` Hz.
    private static func spread(_ count: Int, _ low: Double, _ high: Double, _ band: (Int, Double) -> EQBand) -> [EQBand] {
        (0..<count).map { index in band(index, low * pow(high / low, Double(index) / Double(max(count - 1, 1)))) }
    }

    /// Every band in use on both lanes (independent left and right), with the compressor, expander, crossover and
    /// protection on.
    private static func presetA(phase: EQPhaseMode) -> Preset {
        let count = EQConfiguration.maximumBandCount
        let left = spread(count, 30, 16_000) { i, hz in
            EQBand(type: .peaking, frequencyHz: hz, gainDB: i.isMultiple(of: 2) ? 3 : -2, q: 1.2)
        }
        let right = spread(count, 35, 15_000) { i, hz in
            EQBand(type: .peaking, frequencyHz: hz, gainDB: i.isMultiple(of: 3) ? -3 : 1.5, q: 1.4)
        }
        var eq = StereoEQConfiguration(
            channelMode: .independent, phaseMode: phase, leftBands: left, rightBands: right, independentSeeded: true)
        eq.linearPhaseLength = .ms340
        return Preset(eq: eq) { s, rate in
            XCTAssertTrue(N60CrossoverSnapshotMake(
                rate, 90, N60CrossoverTopologyLinkwitzRiley24, N60CrossoverMonitorModeRecombined, 0.9, false, true,
                &s.crossover))
            XCTAssertTrue(N60DynamicsSnapshotSetCompressorAdvanced(
                &s.dynamics, rate, true, -24, 3, 6, 8, 120, 2, N60CompressorTopologyFeedForward, false, 80))
            XCTAssertTrue(N60DynamicsSnapshotSetExpander(&s.dynamics, rate, true, -40, 2, -45, 2, 80))
            XCTAssertTrue(N60ProtectionSnapshotSetLimiterAdvanced(&s.protection, true, -3, 1, 80, 2, false))
        }
    }

    /// A different preset: shelves and bells, linear phase, the dynamic EQ instead of the expander. Left and right
    /// (the graph refuses distinct program FIR taps inside the mid/side pair, `midSideProgramFIR`).
    private static func presetB() -> Preset {
        let count = EQConfiguration.maximumBandCount
        let mid = spread(count, 40, 14_000) { i, hz in
            EQBand(type: i == 0 ? .lowShelf : .peaking, frequencyHz: hz, gainDB: i.isMultiple(of: 3) ? -4 : 2, q: 0.9)
        }
        let side = spread(count, 50, 12_000) { i, hz in
            EQBand(type: i == count - 1 ? .highShelf : .peaking, frequencyHz: hz, gainDB: i.isMultiple(of: 2) ? 1.5 : -1,
                   q: 1.6)
        }
        var eq = StereoEQConfiguration(
            channelMode: .independent, phaseMode: .linearPhase, leftBands: mid, rightBands: side, independentSeeded: true)
        eq.linearPhaseLength = .ms340
        return Preset(eq: eq) { s, rate in
            XCTAssertTrue(N60CrossoverSnapshotMake(
                rate, 110, N60CrossoverTopologyLinkwitzRiley24, N60CrossoverMonitorModeRecombined, 0.8, true, true,
                &s.crossover))
            XCTAssertTrue(N60DynamicsSnapshotSetCompressorAdvanced(
                &s.dynamics, rate, true, -18, 2, 10, 6, 200, 1, N60CompressorTopologyFeedForward, false, 60))
            XCTAssertTrue(N60DynamicsSnapshotSetDynamicEQEnabled(&s.dynamics, true))
            XCTAssertTrue(N60DynamicEQSnapshotSetDomain(&s.dynamics.dynamicEQ, N60DynamicEQDomainLinkedStereo))
            XCTAssertTrue(N60DynamicEQSnapshotSetBandForLane(
                &s.dynamics.dynamicEQ, rate, N60DynamicEQLanePrimary, 0, true, N60DynamicEQShapePeak,
                1_000, 1.4, -2, -40, 4, -12, 5, 80, N60DynamicEQDirectionCutOnly, -30, 2, 6,
                N60DynamicEQDetectorPeak, 50))
            XCTAssertTrue(N60ProtectionSnapshotSetSoftClipperAdvanced(
                &s.protection, true, 6, -2, 0.5, N60ClipperCurveCubic, true, 1.0))
        }
    }

    private static func noise() -> [[Float]] {
        var state: UInt32 = 0x2468_ACE1
        return (0..<2).map { _ in
            (0..<block).map { _ in
                state = state &* 1_664_525 &+ 1_013_904_223
                return 0.25 * (Float(state >> 8) / 8_388_608 - 1)
            }
        }
    }

    private enum StackTestError: Error { case refused(String) }

    private final class OutcomeBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Result<UnifiedGraphApplyResult, Error>?
        func set(_ outcome: Result<UnifiedGraphApplyResult, Error>) { lock.lock(); value = outcome; lock.unlock() }
        func get() -> Result<UnifiedGraphApplyResult, Error>? { lock.lock(); defer { lock.unlock() }; return value }
    }
}
