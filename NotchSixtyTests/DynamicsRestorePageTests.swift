import SwiftUI
import XCTest
@testable import NotchSixty

/// E38 S14 (I7; owner decisions of 8 Dec 2026): the Transients & Contrast module behind `e38.dynamics-restore`. The configuration,
/// the translator's stage at the eight rates, flag off and module off, live edits, the 5.1 detector exclusion, the latency, the page
/// listing, the notice, the words and the screen fit. Reachable from the Dynamics page. E38 S20: the separation engine is the only
/// engine (the gain engine, kind 58, is retired in graph ABI v65), so these run with both flags on.
@MainActor
final class DynamicsRestorePageTests: XCTestCase {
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

    private func engine(rate: Double) throws -> AudioIOEngine {
        let output = AudioOutputDevice(
            deviceID: 9_438, uid: "restore-out", name: "Out", nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: 2)
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: [output]))
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: "restore-out")
        return engine
    }

    /// What the stereo session publishes: the engine's stored configuration, the session's extras built as the engine builds
    /// them, and the production translator.
    private func published(_ engine: AudioIOEngine, rate: Double) throws -> UnifiedGraphConfiguration {
        var snapshot = try engine.stereoTransportStartGraph(sampleRate: rate)
        let extras = DynamicsGraphExtras.make(engine.dynamicsConfiguration, sampleRate: rate, flagOn: false)
        return try UnifiedGraphTranslator.stereoEligibility(
            snapshot: &snapshot, sampleRate: rate,
            compressorExtras: extras?.compressor, expanderExtras: extras?.expander, multibandExtras: extras?.multiband,
            restoreParams: extras?.restore
        ).get()
    }

    private func restoreStages(_ spec: UnifiedGraphSpec) -> [UnifiedGraphStageSpec] {
        spec.stages.filter { $0.kind == N60_STAGE_DYN_RESTORE_HPR.rawValue }
    }

    // MARK: Configuration

    func testDefaultsRangesAndCodableRoundTrip() throws {
        let c = DynamicsRestoreConfiguration()
        XCTAssertFalse(c.enabled)
        XCTAssertEqual(c.attacksPercent, 25)
        XCTAssertEqual(c.contrastPercent, 25)
        for rate in rates { XCTAssertNoThrow(try c.validate(sampleRate: rate)) }
        var bad = c
        bad.attacksPercent = 101
        XCTAssertThrowsError(try bad.validate())
        bad = c
        bad.highCornerHz = bad.lowCornerHz * 1.2  // closer than half an octave
        XCTAssertThrowsError(try bad.validate())
        var custom = c
        custom.enabled = true
        custom.attacksPercent = -60
        custom.lowBandPercent = 120
        let data = try JSONEncoder().encode(custom)
        XCTAssertEqual(try JSONDecoder().decode(DynamicsRestoreConfiguration.self, from: data), custom)
    }

    func testOldProfilesAndBackupsDecodeWithTheModuleOff() throws {
        let encoded = try JSONEncoder().encode(DynamicsConfiguration())
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertNil(object["dynamicsRestoreStored"], "the defaults store nothing, so old files and new files are alike")
        let decoded = try JSONDecoder().decode(DynamicsConfiguration.self, from: encoded)
        XCTAssertFalse(decoded.dynamicsRestore.enabled)
        XCTAssertEqual(decoded, DynamicsConfiguration())
        var on = DynamicsConfiguration()
        on.dynamicsRestore.enabled = true
        let round = try JSONDecoder().decode(DynamicsConfiguration.self, from: try JSONEncoder().encode(on))
        XCTAssertTrue(round.dynamicsRestore.enabled)
    }

    // MARK: Translator at the eight rates

    func testFlagOffOrModuleOffPublishesTodaysGraphAtEveryRate() throws {
        for rate in rates {
            let e = try engine(rate: rate)
            var d = e.dynamicsConfiguration
            d.compressor.enabled = true
            try e.replaceDynamicsConfiguration(d)
            let baseline = try published(e, rate: rate)
            XCTAssertNil(baseline.stereoStages.restore)
            // Flag on, module off.
            XCTAssertEqual(try published(e, rate: rate).stereoStages, baseline.stereoStages, "module off at \(rate)")
            XCTAssertTrue(restoreStages(try baseline.makeSpec()).isEmpty)
            // Module on, flag off: nothing is published.
            d.dynamicsRestore.enabled = true
            try e.replaceDynamicsConfiguration(d)
            flags.setEnabled(false, for: .dynamicsRestore)
            let off = try published(e, rate: rate)
            XCTAssertEqual(off.stereoStages, baseline.stereoStages, "flag off at \(rate)")
            XCTAssertEqual(try off.makeSpec(), try baseline.makeSpec(), "flag off publishes today's graph at \(rate)")
            flags.setEnabled(true, for: .dynamicsRestore)
        }
    }

    func testOnPublishesTheStageWithMappedParametersAtEveryRate() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "needs a graduated flag on; the nightly flags-off matrix (FC1) covers the flags-off path elsewhere")
        for rate in rates {
            let e = try engine(rate: rate)
            var d = e.dynamicsConfiguration
            d.dynamicsRestore.enabled = true
            d.dynamicsRestore.attacksPercent = -40
            d.dynamicsRestore.contrastPercent = 60
            d.dynamicsRestore.rangeDB = 9
            d.dynamicsRestore.lowBandPercent = 80
            try e.replaceDynamicsConfiguration(d)
            let expected = try XCTUnwrap(d.dynamicsRestore.coreParamsHPR(sampleRate: rate))
            XCTAssertEqual(expected.count, Int(N60_RESTORE_HPR_PARAM_COUNT))
            XCTAssertEqual(expected[0], -0.4, accuracy: 1e-6)
            XCTAssertEqual(expected[1], 0.6, accuracy: 1e-6)
            XCTAssertEqual(expected[2], 9, accuracy: 1e-6)
            XCTAssertEqual(expected[5], 80, accuracy: 1e-6)
            let spec = try published(e, rate: rate).makeSpec()
            let stages = restoreStages(spec)
            XCTAssertEqual(stages.count, 1, "\(rate)")
            XCTAssertEqual(stages.first?.stageId, UnifiedGraphConfiguration.restoreStageId)
            XCTAssertEqual(stages.first?.params, expected, "\(rate)")
            XCTAssertNoThrow(try UnifiedGraphHost(spec: spec), "the core accepts the stage at \(rate)")
        }
    }

    func testLiveEditsPostWithoutARebuild() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "needs a graduated flag on; the nightly flags-off matrix (FC1) covers the flags-off path elsewhere")
        let e = try engine(rate: 48_000)
        var d = e.dynamicsConfiguration
        d.dynamicsRestore.enabled = true
        try e.replaceDynamicsConfiguration(d)
        let host = try UnifiedGraphHost(spec: try published(e, rate: 48_000).makeSpec())
        d.dynamicsRestore.attacksPercent = -50
        d.dynamicsRestore.contrastPercent = 80
        d.dynamicsRestore.lowBandPercent = 60
        try e.replaceDynamicsConfiguration(d)
        let result = try host.apply(try published(e, rate: 48_000).makeSpec())
        guard case .posted(let count) = result else { return XCTFail("expected a live post, got \(result)") }
        XCTAssertGreaterThanOrEqual(count, 3)
    }

    func testTheLipSyncTotalGrowsByTheStageLatencyOnlyWhileOn() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "needs a graduated flag on; the nightly flags-off matrix (FC1) covers the flags-off path elsewhere")
        for rate in rates {
            let e = try engine(rate: rate)
            let off = try UnifiedGraphHost(spec: try published(e, rate: rate).makeSpec()).latencyFrames
            var d = e.dynamicsConfiguration
            d.dynamicsRestore.enabled = true
            try e.replaceDynamicsConfiguration(d)
            let on = try UnifiedGraphHost(spec: try published(e, rate: rate).makeSpec()).latencyFrames
            XCTAssertEqual(Int(on) - Int(off), Int(n60_restore_hpr_latency_frames(rate)), "\(rate)")
        }
    }

    func testAFiveOneProgramExcludesTheLFEFromTheDetector() throws {
        let roles = OutputProgramLayout.fiveOne.roles
        let shape = try XCTUnwrap(UnifiedGraphLayoutShape(roles: roles))
        let lfe = try XCTUnwrap(shape.lfeLane)
        XCTAssertFalse(DynamicsSessionMapping.mapping(for: .transientsContrast, shape: shape, virtualSpeakers: false, surroundDetector: false)
            .detectorLanes.contains(lfe), "the LFE never feeds the detector, whatever the surround flag says")
        var snapshot = try engine(rate: 48_000).stereoTransportStartGraph(sampleRate: 48_000)
        var stereo = try XCTUnwrap(UnifiedGraphTranslator.stereoConfiguration(snapshot: &snapshot, sampleRate: 48_000))
        stereo.stereoStages.restore = try XCTUnwrap(DynamicsRestoreConfiguration().coreParamsHPR(sampleRate: 48_000))
        var configuration = UnifiedGraphTranslator.multichannelConfiguration(sampleRate: 48_000, programChannels: roles.count, subwoofers: [])
        configuration.orderPolicy = .canonical
        configuration.programDSP = UnifiedGraphProgramDSP(stereo: stereo, shape: shape, eqMode: .linked)
        let spec = try configuration.makeSpec()
        let stage = try XCTUnwrap(restoreStages(spec).first)
        XCTAssertEqual(stage.params[UnifiedGraphRestoreEngine.excludedLaneIndex(kind: N60_STAGE_DYN_RESTORE_HPR)], Float(lfe + 1),
                       "the LFE lane is the excluded lane")
        XCTAssertNotEqual(stage.laneMask & (1 << UInt64(lfe)), 0, "the LFE still takes the group's gain")
        XCTAssertNoThrow(try UnifiedGraphHost(spec: spec))
    }

    // MARK: Page

    func testTheModuleIsListedJustBeforeTheLimiterAndHiddenWithTheFlagOff() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "needs a graduated flag on; the nightly flags-off matrix (FC1) covers the flags-off path elsewhere")
        let on = ProductionDynamicsLayout.groups(restoreOn: true).flatMap(\.modules)
        let index = try? XCTUnwrap(on.firstIndex(of: .transientsContrast))
        XCTAssertEqual(index.map { on[$0 + 1] }, .limiter)
        XCTAssertEqual(Set(on), Set(ProductionDynamicsModule.allCases))
        XCTAssertFalse(ProductionDynamicsLayout.groups(restoreOn: false).flatMap(\.modules).contains(.transientsContrast))
        flags.setEnabled(false, for: .dynamicsRestore)
        XCTAssertFalse(ProductionDynamicsLayout.groups.flatMap(\.modules).contains(.transientsContrast))
        flags.setEnabled(true, for: .dynamicsRestore)
        XCTAssertTrue(ProductionDynamicsLayout.groups.flatMap(\.modules).contains(.transientsContrast))
        XCTAssertEqual(ProductionDynamicsModule.transientsContrast.title, "Transients & Contrast")
    }

    func testTheNoticeAppearsWithCompressorMultibandLevelerOrGainRiderOn() {
        var d = DynamicsConfiguration()
        XCTAssertTrue(TransientsContrastText.notices(for: d).isEmpty)
        d.compressor.enabled = true
        let one = TransientsContrastText.notices(for: d)
        XCTAssertEqual(one.count, 1)
        XCTAssertTrue(one[0].contains("Compressor"), one[0])
        d.multibandCompressor.enabled = true
        d.dialogueRelativeLeveler.enabled = true
        d.gainRider.enabled = true
        let all = TransientsContrastText.notices(for: d)[0]
        for name in ["Compressor", "Multiband Compressor", "Dialogue Leveler", "Dynamic Gain Rider"] {
            XCTAssertTrue(all.contains(name), all)
        }
        d.expander.enabled = true
        XCTAssertEqual(DynamicsRestoreConfiguration.conflictingModules(in: d).count, 4, "the downward Expander is its own module")
    }

    func testHelpTextAndSearchKeywordsMentionTheTransientShaperAndRestoringMasters() {
        for text in [TransientsContrastText.attacksHelp, ProductionDynamicsModule.transientsContrast.longDescription] {
            XCTAssertTrue(text.lowercased().contains("transient shaper"), text)
            XCTAssertTrue(text.contains("Punch"), text)
            XCTAssertTrue(text.contains("restore over-compressed masters"), text)
        }
        XCTAssertTrue(TransientsContrastText.limits.contains("never make the sound quieter"))
        XCTAssertTrue(TransientsContrastText.limits.contains("Soften"))
    }

    func testTheMeterLineSaysOffStoppedOrTheAverageLift() {
        XCTAssertEqual(TransientsContrastText.averageLiftLine(nil, isOn: false, isRunning: true), "Off.")
        XCTAssertTrue(TransientsContrastText.averageLiftLine(nil, isOn: true, isRunning: false).contains("Start processing"))
        let reading = UnifiedGraphRestoreReading(liftNowDB: [0, 1, 2], liftMaxDB: [0, 1, 2], ceilingNowDB: 0, averageLiftDB: 1.26, latencyFrames: 48)
        XCTAssertEqual(TransientsContrastText.averageLiftLine(reading, isOn: true, isRunning: true), "Average lift +1.3 dB, Contrast gain +0.0 dB")
    }

    func testEveryAdvancedRowReachesTheStoredConfiguration() throws {
        for spec in [DynamicsParameterSpec.restoreAttacks, .restoreContrast] + DynamicsParameterSpec.restoreAdvanced {
            var d = DynamicsConfiguration()
            let value = spec.clamped(spec.slider.lowerBound + (spec.slider.upperBound - spec.slider.lowerBound) * 0.4)
            spec.apply(value, to: &d)
            XCTAssertEqual(d[keyPath: spec.keyPath], value, accuracy: 1e-9, spec.id)
            XCTAssertNotEqual(d.dynamicsRestoreStored, nil, spec.id)
            XCTAssertNoThrow(try d.makeSnapshot(sampleRate: 48_000), spec.id)
        }
        // The crossovers stay half an octave apart whichever one the user drags.
        var d = DynamicsConfiguration()
        DynamicsParameterSpec.restoreLowCornerHz.apply(7_000, to: &d)
        XCTAssertNoThrow(try d.dynamicsRestore.validate())
        DynamicsParameterSpec.restoreHighCornerHz.apply(40, to: &d)
        XCTAssertNoThrow(try d.dynamicsRestore.validate())
    }

    func testThePageFitsAtBothReferenceSizesWithAdvancedOpen() throws {
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            let e = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: []))
            var d = e.dynamicsConfiguration
            d.dynamicsRestore.enabled = true
            d.compressor.enabled = true  // the notice row is on screen too
            try e.replaceDynamicsConfiguration(d)
            let page = HostedPage(
                ProductionDynamicsView(engine: e, initialModule: .transientsContrast, restoreAdvancedOpen: true), size: size)
            let controls = page.controls.filter { [.popup, .segmented, .toggle, .textField, .button].contains($0.kind) }
            XCTAssertFalse(controls.isEmpty, page.outline)
            for control in controls {
                let frame = control.view.convert(control.view.bounds, to: page.hosting)
                XCTAssertGreaterThanOrEqual(frame.minX, -0.5, "\(control.label) starts left of the page (\(size.width))")
                XCTAssertLessThanOrEqual(frame.maxX, size.width + 0.5, "\(control.label) ends past the page (\(size.width))")
            }
        }
    }
}
