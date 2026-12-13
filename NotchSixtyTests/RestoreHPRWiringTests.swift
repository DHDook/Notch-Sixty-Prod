import XCTest
@testable import NotchSixty

/// E38 S19: the separation engine (`DYN_RESTORE_HPR`) behind `e38.dynamics-restore` and `e38.restore-separation`, through the
/// production translator at the eight rates: the published kind and parameters, Video mode and the low-latency profile, the lip-sync
/// total, the Music-only crossover budget, old profiles, the always-faded rebuild (G76) and the Advanced rows. E38 S20: one lane-count
/// source (G77), the core's corner and budget arithmetic (G80), and the retired gain engine (graph ABI v65).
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
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "needs a graduated flag on; the nightly flags-off matrix (FC1) covers the flags-off path elsewhere")
        for rate in rates {
            let d = dynamicsOn()
            let spec = try graph(d, rate: rate)
            let found = stages(spec, kind: N60_STAGE_DYN_RESTORE_HPR)
            XCTAssertEqual(found.count, 1, "\(rate)")
            XCTAssertEqual(found.first?.params.count, Int(N60_RESTORE_HPR_PARAM_COUNT))
            XCTAssertEqual(found.first?.params[0] ?? 0, -0.3, accuracy: 1e-6)
            XCTAssertEqual(found.first?.params[1] ?? 0, 0.5, accuracy: 1e-6)
            XCTAssertEqual(found.first?.params[3] ?? 0, 12, accuracy: 1e-6)
            XCTAssertNoThrow(try UnifiedGraphHost(spec: spec), "\(rate)")
        }
    }

    func testSeparationFlagOffPublishesNoStageNowTheGainEngineIsRetired() throws {
        flags.setEnabled(false, for: .restoreSeparation)
        for rate in rates {
            let spec = try graph(dynamicsOn(), rate: rate)
            XCTAssertTrue(stages(spec, kind: N60_STAGE_DYN_RESTORE_HPR).isEmpty, "\(rate)")
            XCTAssertEqual(spec, try graph(DynamicsConfiguration(), rate: rate), "the module-off graph at \(rate)")
        }
        // A 14-value block (the retired gain engine's length) maps to no kind, so the configuration refuses it.
        XCTAssertNil(UnifiedGraphRestoreEngine.kind(paramCount: 14))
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
                XCTAssertTrue(spec.stages.allSatisfy { $0.stageId != UnifiedGraphConfiguration.restoreStageId }, "no other restore stage at \(rate)")
            }
        }
        for reason in [RestoreUnavailableReason.videoMode, .lowLatency, .laneCap] { XCTAssertFalse(reason.message.isEmpty) }
    }

    func testTheLipSyncTotalGrowsByTheSeparationLatencyOnlyWhilePlaying() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "needs a graduated flag on; the nightly flags-off matrix (FC1) covers the flags-off path elsewhere")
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
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "needs a graduated flag on; the nightly flags-off matrix (FC1) covers the flags-off path elsewhere")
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
        let ids = Set(DynamicsParameterSpec.restoreAdvanced.map(\.id))
        for retired in ["restorePunchAttackMs", "restorePunchReleaseMs", "restoreContrastWindowS", "restoreDetectorHighPassHz"] {
            XCTAssertFalse(ids.contains(retired), retired)
            XCTAssertFalse(DynamicsParameterSpec.all.contains { $0.id == retired }, retired)
        }
        XCTAssertEqual(DynamicsParameterSpec.all.filter { $0.id == DynamicsParameterSpec.restoreContrastReferenceS.id }.count, 1)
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

    // MARK: E38 S20

    /// G77: the translator, the crossover budget and the card's reason count the same lanes (program lanes plus subwoofer lanes), so a
    /// layout over the Q32 cap gets no stage, no budget share and the lane-cap reason together.
    func testOneLaneCountSourceForTheTranslatorTheBudgetAndTheReasonG77() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "needs a graduated flag on; the nightly flags-off matrix (FC1) covers the flags-off path elsewhere")
        for layout in [OutputProgramLayout.stereo, .threeOne, .fiveOne, .sevenOne, .sevenOneFour, .nineOneSix] {
            let shape = try XCTUnwrap(UnifiedGraphLayoutShape(roles: layout.roles))
            for subs in 0...2 {
                let lanes = AudioIOEngine.restoreLaneCount(roles: layout.roles, subwooferLanes: subs)
                XCTAssertEqual(lanes, DynamicsRestoreConfiguration.graphLaneCount(programLanes: shape.laneCount, subwooferLanes: subs), "\(layout)")
                for rate in rates {
                    let context = RestoreEngineContext(laneCount: lanes)
                    let fits = n60_restore_hpr_lanes_fit(UInt32(lanes), rate) != 0
                    XCTAssertEqual(DynamicsRestoreConfiguration.unavailableReason(context: context, sampleRate: rate) == .laneCap, !fits)
                    XCTAssertEqual(DynamicsRestoreConfiguration.stageParameters(dynamicsOn(), sampleRate: rate, context: context) == nil, !fits)
                    XCTAssertEqual(DynamicsRestoreConfiguration.budgetFrames(dynamicsOn(), sampleRate: rate, context: context),
                                   fits ? Int(n60_restore_hpr_latency_frames(rate)) : 0, "\(layout) + \(subs) at \(rate)")
                }
            }
        }
        XCTAssertEqual(AudioIOEngine.stereoRestoreLaneCount, 2)
        XCTAssertEqual(AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: [])).restoreLaneCount, 2, "no session: the stereo lanes")
        // 7.1.4 with a subwoofer is 13 lanes: over the cap at 384 kHz, inside it at 48 kHz.
        let big = AudioIOEngine.restoreLaneCount(roles: OutputProgramLayout.sevenOneFour.roles, subwooferLanes: 1)
        XCTAssertEqual(big, 13)
        XCTAssertEqual(DynamicsRestoreConfiguration.unavailableReason(context: RestoreEngineContext(laneCount: big), sampleRate: 384_000), .laneCap)
        XCTAssertNil(DynamicsRestoreConfiguration.unavailableReason(context: RestoreEngineContext(laneCount: big), sampleRate: 48_000))
    }

    /// G77 (routed): a routed build passes its own rate, dynamics and lane count to the phase policy, so the first build (no
    /// applied graph, no session yet), a wide layout over the lane cap and an audition side with the module off all reserve the
    /// right frames; without them the live engine's are used (no applied graph: nothing reserved).
    func testTheRoutedPhasePolicyReservesTheBuiltGraphsRestoreFramesG77() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "needs a graduated flag on; the nightly flags-off matrix (FC1) covers the flags-off path elsewhere")
        flags.setEnabled(true, for: .crossoverPhaseModes)
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: []))
        try engine.replaceDynamicsConfiguration(dynamicsOn())
        let bass = engine.bassManagementConfiguration
        let wide = AudioIOEngine.restoreLaneCount(roles: OutputProgramLayout.sevenOneFour.roles, subwooferLanes: 1)
        for rate in rates {
            let policy = try XCTUnwrap(engine.routedPhasePolicy(bass: bass, sampleRate: rate, dynamics: dynamicsOn(), restoreLanes: 2))
            XCTAssertEqual(policy.restoreFrames, Int(n60_restore_hpr_latency_frames(rate)), "the first build at \(rate)")
            let fits = n60_restore_hpr_lanes_fit(UInt32(wide), rate) != 0
            XCTAssertEqual(engine.routedPhasePolicy(bass: bass, sampleRate: rate, dynamics: dynamicsOn(), restoreLanes: wide)?.restoreFrames,
                           fits ? Int(n60_restore_hpr_latency_frames(rate)) : 0, "7.1.4 + 1 at \(rate)")
            XCTAssertEqual(engine.routedPhasePolicy(bass: bass, sampleRate: rate, dynamics: DynamicsConfiguration(), restoreLanes: 2)?.restoreFrames,
                           0, "an audition side with the module off at \(rate)")
        }
        XCTAssertEqual(engine.routedPhasePolicy(bass: bass)?.restoreFrames, 0, "no applied graph and no rate given")
    }

    /// G82: with `e38.restore-separation` forced off (the escape hatch) a module switched on gives the card a reason, not a silent no-op.
    func testTheSeparationFlagForcedOffGivesTheCardAReasonG82() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "needs a graduated flag on; the nightly flags-off matrix (FC1) covers the flags-off path elsewhere")
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: []))
        try engine.replaceDynamicsConfiguration(dynamicsOn())
        XCTAssertNil(engine.restoreUnavailableReason(sampleRate: 48_000))
        flags.setEnabled(false, for: .restoreSeparation)
        XCTAssertEqual(engine.restoreUnavailableReason(sampleRate: 48_000), .engineOff)
        XCTAssertFalse(RestoreUnavailableReason.engineOff.message.isEmpty)
        try engine.replaceDynamicsConfiguration(DynamicsConfiguration())
        XCTAssertNil(engine.restoreUnavailableReason(sampleRate: 48_000), "a module that is off needs no reason")
    }

    /// G80: the crossover budget's frames and the "corner raised" test are the core's arithmetic.
    func testTheBudgetFramesAndTheRaisedCornerComeFromTheCoreG80() {
        for rate in rates {
            for budget in CrossoverLatencyBudget.allCases {
                let whole = Int((budget.seconds * rate).rounded(.down))
                XCTAssertEqual(budget.frames(sampleRate: rate), whole, "\(budget) at \(rate)")
                XCTAssertEqual(budget.frames(sampleRate: rate, restoreFrames: whole + 10), budget == .musicOnly ? 0 : whole, "never negative")
            }
            var c = DynamicsRestoreConfiguration()
            for corner in [40.0, 120.0, 400.0, 1_000.0] {
                c.lowCornerHz = corner
                let effective = c.effectiveLowCornerHz(sampleRate: rate)
                XCTAssertEqual(c.lowCornerIsRaised(sampleRate: rate), effective > corner + 0.5, "\(corner) at \(rate)")
                let line = TransientsContrastText.effectiveCornerLine(c, sampleRate: rate)
                XCTAssertEqual(line.hasPrefix("At this sample rate"), c.lowCornerIsRaised(sampleRate: rate), line)
            }
        }
        XCTAssertEqual(n60_restore_hpr_crossover_budget_frames(0.25, .nan, 0), 0)
        XCTAssertEqual(n60_restore_hpr_low_corner_raised(48_000, 1_000), 0)
    }
}
