import XCTest
@testable import NotchSixty

/// E38 S19: the separation engine (`DYN_RESTORE_HPR`) behind `e38.dynamics-restore` and `e38.restore-separation`, through the
/// production translator at the eight rates: the published kind and parameters, Video mode and the low-latency profile, the lip-sync
/// total, the Music-only crossover budget, old profiles, the always-faded rebuild (G76) and the Advanced rows.
@MainActor
final class RestoreHPRWiringTests: XCTestCase {
    private let flags = FeatureFlags()
    private let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    override func setUp() {
        super.setUp()
        flags.setEnabled(true, for: .dynamicsRestore)
        flags.setEnabled(true, for: .restoreSeparation)
    }

    override func tearDown() {
        flags.resetOverrides()
        super.tearDown()
    }

    private func dynamicsOn() -> DynamicsConfiguration {
        var d = DynamicsConfiguration()
        d.dynamicsRestore.enabled = true
        d.dynamicsRestore.attacksPercent = -30
        d.dynamicsRestore.contrastPercent = 50
        d.dynamicsRestore.contrastReferenceSeconds = 12
        return d
    }

    private func graph(_ d: DynamicsConfiguration, rate: Double, context: RestoreEngineContext = RestoreEngineContext()) throws -> UnifiedGraphSpec {
        let output = AudioOutputDevice(
            deviceID: 9_439, uid: "hpr-out", name: "Out", nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: 2)
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: [output]))
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: "hpr-out")
        var snapshot = try engine.stereoTransportStartGraph(sampleRate: rate)
        let extras = DynamicsGraphExtras.make(d, sampleRate: rate, flagOn: false, restoreContext: context)
        return try UnifiedGraphTranslator.stereoEligibility(
            snapshot: &snapshot, sampleRate: rate,
            compressorExtras: extras?.compressor, expanderExtras: extras?.expander, multibandExtras: extras?.multiband,
            restoreParams: extras?.restore).get().makeSpec()
    }

    private func stages(_ spec: UnifiedGraphSpec, kind: n60_stage_kind) -> [UnifiedGraphStageSpec] {
        spec.stages.filter { $0.kind == kind.rawValue }
    }

    func testBothFlagsOnPublishTheSeparationStageWithMappedParametersAtEveryRate() throws {
        for rate in rates {
            let d = dynamicsOn()
            let spec = try graph(d, rate: rate)
            XCTAssertTrue(stages(spec, kind: N60_STAGE_DYN_RESTORE).isEmpty, "\(rate)")
            let found = stages(spec, kind: N60_STAGE_DYN_RESTORE_HPR)
            XCTAssertEqual(found.count, 1, "\(rate)")
            XCTAssertEqual(found.first?.params.count, Int(N60_RESTORE_HPR_PARAM_COUNT))
            XCTAssertEqual(found.first?.params[0] ?? 0, -0.3, accuracy: 1e-6)
            XCTAssertEqual(found.first?.params[1] ?? 0, 0.5, accuracy: 1e-6)
            XCTAssertEqual(found.first?.params[3] ?? 0, 12, accuracy: 1e-6)
            XCTAssertNoThrow(try UnifiedGraphHost(spec: spec), "\(rate)")
        }
    }

    func testSeparationFlagOffKeepsTheGainEngine() throws {
        flags.setEnabled(false, for: .restoreSeparation)
        for rate in rates {
            let spec = try graph(dynamicsOn(), rate: rate)
            XCTAssertEqual(stages(spec, kind: N60_STAGE_DYN_RESTORE).count, 1, "\(rate)")
            XCTAssertTrue(stages(spec, kind: N60_STAGE_DYN_RESTORE_HPR).isEmpty, "\(rate)")
        }
    }

    func testVideoModeLowLatencyAndTheLaneCapPublishNoStageAndGiveAReason() throws {
        let video = RestoreEngineContext(videoMode: true)
        let low = RestoreEngineContext(lowLatency: true)
        XCTAssertEqual(DynamicsRestoreConfiguration.unavailableReason(context: video, sampleRate: 48_000), .videoMode)
        XCTAssertEqual(DynamicsRestoreConfiguration.unavailableReason(context: low, sampleRate: 48_000), .lowLatency)
        XCTAssertEqual(DynamicsRestoreConfiguration.unavailableReason(context: RestoreEngineContext(laneCount: 9), sampleRate: 384_000), .laneCap)
        XCTAssertNil(DynamicsRestoreConfiguration.unavailableReason(context: RestoreEngineContext(laneCount: 8), sampleRate: 384_000))
        for rate in rates {
            for context in [video, low] {
                let spec = try graph(dynamicsOn(), rate: rate, context: context)
                XCTAssertTrue(stages(spec, kind: N60_STAGE_DYN_RESTORE_HPR).isEmpty, "\(rate)")
                XCTAssertTrue(stages(spec, kind: N60_STAGE_DYN_RESTORE).isEmpty, "no silent fallback to the gain engine at \(rate)")
            }
        }
        for reason in [RestoreUnavailableReason.videoMode, .lowLatency, .laneCap] { XCTAssertFalse(reason.message.isEmpty) }
    }

    func testTheLipSyncTotalGrowsByTheSeparationLatencyOnlyWhilePlaying() throws {
        for rate in rates {
            let off = try UnifiedGraphHost(spec: try graph(DynamicsConfiguration(), rate: rate)).latencyFrames
            let on = try UnifiedGraphHost(spec: try graph(dynamicsOn(), rate: rate)).latencyFrames
            XCTAssertEqual(Int(on) - Int(off), Int(n60_restore_hpr_latency_frames(rate)), "\(rate)")
            let video = try UnifiedGraphHost(spec: try graph(dynamicsOn(), rate: rate, context: RestoreEngineContext(videoMode: true))).latencyFrames
            XCTAssertEqual(video, off, "\(rate)")
        }
    }

    func testTheMusicOnlyCrossoverBudgetShrinksByTheStageLatency() {
        for rate in rates {
            let restore = Int(n60_restore_hpr_latency_frames(rate))
            let full = CrossoverLatencyBudget.musicOnly.frames(sampleRate: rate, restoreFrames: 0)
            XCTAssertEqual(CrossoverLatencyBudget.musicOnly.frames(sampleRate: rate, restoreFrames: restore), full - restore, "\(rate)")
            XCTAssertEqual(CrossoverLatencyBudget.standard.frames(sampleRate: rate, restoreFrames: restore),
                           CrossoverLatencyBudget.standard.frames(sampleRate: rate, restoreFrames: 0), "Standard is unchanged at \(rate)")
        }
    }

    func testLiveEditsPostWithoutARebuild() throws {
        var d = dynamicsOn()
        let host = try UnifiedGraphHost(spec: try graph(d, rate: 48_000))
        d.dynamicsRestore.attacksPercent = -60
        d.dynamicsRestore.contrastPercent = 80
        d.dynamicsRestore.lowBandPercent = 60
        let result = try host.apply(try graph(d, rate: 48_000))
        guard case .posted(let count) = result else { return XCTFail("expected a live post, got \(result)") }
        XCTAssertGreaterThanOrEqual(count, 3)
    }

    func testAFiveOneProgramPublishesTheLFEAsTheExcludedLane() throws {
        let roles = OutputProgramLayout.fiveOne.roles
        let shape = try XCTUnwrap(UnifiedGraphLayoutShape(roles: roles))
        let lfe = try XCTUnwrap(shape.lfeLane)
        let params = try XCTUnwrap(DynamicsRestoreConfiguration().coreParamsHPR(sampleRate: 48_000, excludedLane: nil))
        var stereoConfig = try {
            var snapshot = try AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: [])).stereoTransportStartGraph(sampleRate: 48_000)
            return try XCTUnwrap(UnifiedGraphTranslator.stereoConfiguration(snapshot: &snapshot, sampleRate: 48_000))
        }()
        stereoConfig.stereoStages.restore = params
        var configuration = UnifiedGraphTranslator.multichannelConfiguration(sampleRate: 48_000, programChannels: roles.count, subwoofers: [])
        configuration.orderPolicy = .canonical
        configuration.programDSP = UnifiedGraphProgramDSP(stereo: stereoConfig, shape: shape, eqMode: .linked)
        let spec = try configuration.makeSpec()
        let stage = try XCTUnwrap(stages(spec, kind: N60_STAGE_DYN_RESTORE_HPR).first)
        XCTAssertEqual(stage.params[UnifiedGraphRestoreEngine.excludedLaneIndex(kind: N60_STAGE_DYN_RESTORE_HPR)], Float(lfe + 1))
        XCTAssertNotEqual(stage.laneMask & (1 << UInt64(lfe)), 0)
        XCTAssertNoThrow(try UnifiedGraphHost(spec: spec))
    }

    func testOldProfilesDecodeWithTheDefaultReference() throws {
        let old = #"{"enabled":true,"attacksPercent":10}"#.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(DynamicsRestoreConfiguration.self, from: old)
        XCTAssertEqual(decoded.contrastReferenceSeconds, 10)
        XCTAssertEqual(decoded.attacksPercent, 10)
        XCTAssertTrue(decoded.enabled)
        var bad = DynamicsRestoreConfiguration()
        bad.contrastReferenceSeconds = 31
        XCTAssertThrowsError(try bad.validate())
    }

    func testEffectiveLowCornerRisesAtLowRatesAndAdvancedHidesTheDetectorRows() {
        let c = DynamicsRestoreConfiguration()
        for rate in rates { XCTAssertGreaterThanOrEqual(c.effectiveLowCornerHz(sampleRate: rate), c.lowCornerHz, "\(rate)") }
        let ids = Set(DynamicsParameterSpec.restoreAdvancedSeparation.map(\.id))
        for hidden in [DynamicsParameterSpec.restorePunchAttackMs, .restorePunchReleaseMs, .restoreContrastWindowS, .restoreDetectorHighPassHz] {
            XCTAssertFalse(ids.contains(hidden.id), hidden.id)
        }
        XCTAssertTrue(ids.contains(DynamicsParameterSpec.restoreContrastReferenceS.id))
        XCTAssertTrue(DynamicsParameterSpec.all.contains { $0.id == DynamicsParameterSpec.restoreContrastReferenceS.id })
    }

    func testRebuildsAlwaysFadeG76() {
        XCTAssertGreaterThan(UnifiedGraphHost.rebuildFadeMs, 0)
    }

    func testThePageFitsWithAdvancedOpenAtBothReferenceSizes() throws {
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            let e = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: []))
            try e.replaceDynamicsConfiguration(dynamicsOn())
            let page = HostedPage(ProductionDynamicsView(engine: e, initialModule: .transientsContrast, restoreAdvancedOpen: true), size: size)
            for control in page.controls.filter({ [.popup, .segmented, .toggle, .textField, .button].contains($0.kind) }) {
                let frame = control.view.convert(control.view.bounds, to: page.hosting)
                XCTAssertLessThanOrEqual(frame.maxX, size.width + 0.5, "\(control.label) (\(size.width))")
            }
        }
    }
}
