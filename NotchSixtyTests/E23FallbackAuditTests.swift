import XCTest
@testable import NotchSixty

/// E23 K1b: the fallback audit. The graph is the only renderer, so every `UnifiedGraphFallbackReason` is a named start
/// refusal (or a named live-edit refusal that keeps the running graph). This table classifies each reason and fails when
/// a case is added without a class, so no refusal is introduced silently.
final class E23FallbackAuditTests: XCTestCase {
    private enum Reach {
        /// No shipped configuration produces it: the reason is retired and kept for diagnostics.
        case retired
        /// Only an invalid or out-of-range input produces it; the product's own validators bound the input first.
        case inputGuard
        /// A session-level failure (rate, block size, build, attach) that ends the start in `Failed` by name.
        case sessionStart
        /// A real combination the product can offer, refused by name with the user-visible explanation.
        case namedUserRefusal
    }

    private let table: [UnifiedGraphFallbackReason: Reach] = [
        .optimizerFIR: .namedUserRefusal, .tooManySubs: .inputGuard, .noSubForBassManagement: .inputGuard,
        .subCalibrationMissing: .inputGuard, .noProgramLanes: .inputGuard, .tooManyChannels: .inputGuard,
        .gainOutOfRange: .inputGuard, .laneEQTooLarge: .inputGuard, .subGainOutOfRange: .inputGuard,
        .subEQTooLarge: .inputGuard, .unsupportedKernelStage: .retired, .stageParametersUnreadable: .inputGuard,
        .convolutionProgramUnavailable: .inputGuard, .convolverWithSubwoofer: .retired,
        .crossoverWithSubwoofer: .retired, .snapshotBypassOrAudition: .inputGuard,
        .snapshotMidSideOrMixedPhase: .inputGuard, .snapshotEQSection: .inputGuard, .snapshotSpatial: .inputGuard,
        .snapshotCrossover: .inputGuard, .snapshotDynamics: .inputGuard, .snapshotProtection: .inputGuard,
        .snapshotConvolution: .inputGuard, .snapshotAmbientOrANC: .inputGuard, .snapshotDelay: .inputGuard,
        .snapshotGain: .inputGuard, .protectionCeilingOutOfRange: .inputGuard, .unsupportedRoute: .retired,
        .headphoneDSP: .inputGuard, .alignmentInvalid: .inputGuard, .sampleRateMismatch: .sessionStart,
        .laneCountMismatch: .sessionStart, .blockSizeTooLarge: .sessionStart, .specRejected: .sessionStart,
        .graphBuildFailed: .sessionStart, .attachFailed: .sessionStart, .binauralProfileMissing: .namedUserRefusal,
        .binauralOutputNotStereo: .namedUserRefusal, .binauralBudget: .namedUserRefusal,
        .midSideWithPairCalibration: .namedUserRefusal, .midSideProgramFIR: .namedUserRefusal,
        .midSideGroupEQ: .namedUserRefusal, .latencyAlignment: .inputGuard, .stageBudget: .inputGuard,
        .noFrontPair: .namedUserRefusal, .virtualSpeakersSpeakerStage: .namedUserRefusal,
        .externalStageInUse: .namedUserRefusal,
    ]

    func testEveryReasonIsClassified() {
        for reason in UnifiedGraphFallbackReason.allCases {
            XCTAssertNotNil(table[reason], "\(reason) has no audit class: decide whether a shipped feature reaches it")
        }
        XCTAssertEqual(table.count, UnifiedGraphFallbackReason.allCases.count)
    }

    /// No reason falls back to another renderer: the stereo bridge with no graph is silent, never a kernel.
    func testRefusalNeverRendersThroughAnotherPath() throws {
        let bridge = try XCTUnwrap(N60RealtimeAudioBridgeCreate(4_096))
        defer { N60RealtimeAudioBridgeDestroy(bridge) }
        XCTAssertFalse(N60RealtimeAudioBridgeUnifiedGraphActive(bridge))
        XCTAssertEqual(N60RealtimeAudioBridgeUngraphedOutputCallbacks(bridge), 0)
    }

    /// Witnesses: a stereo configuration for the wrong rate, and an N-channel plan that bass-manages with no sub lane,
    /// each refuse by name rather than render.
    func testWitnessesRefuseByName() {
        let plan = LiveNChannelOutputRoutePlan(
            programLayout: .fiveOne, orderedDeviceUIDs: ["fixture"], referenceDeviceUID: "fixture",
            physicalChannelCount: 6, programPhysicalChannels: [5, 4, 3, N60_LIVE_PHYSICAL_CHANNEL_UNMAPPED, 1, 0],
            subwooferPhysicalChannels: [], subwooferCount: 0, bassManagementEnabled: true,
            speakerCalibrations: [:], subwooferCalibrations: [])
        var bass = BassManagementConfiguration()
        bass.enabled = true
        let result = UnifiedGraphTranslator.nChannelEligibility(
            routePlan: plan, sampleRate: 48_000, gainConfiguration: DSPGainConfiguration(),
            bassManagementConfiguration: bass)
        guard case .failure(let reason) = result else { return XCTFail("bass management with no sub must refuse") }
        XCTAssertEqual(reason, .noSubForBassManagement)
    }

    // MARK: E23 K2b part 2 (G44): per-reason witnesses for the input-guard class

    private func routePlan(
        layout: OutputProgramLayout = .stereo, subCount: UInt32 = 0, subCalibrations: [PhysicalSubwooferCalibration?] = [],
        speakerCalibrations: [OutputProgramRole: SemanticSpeakerCalibration] = [:]
    ) -> LiveNChannelOutputRoutePlan {
        let count = UInt32(layout.roles.count)
        return LiveNChannelOutputRoutePlan(
            programLayout: layout, orderedDeviceUIDs: ["fixture"], referenceDeviceUID: "fixture",
            physicalChannelCount: count + subCount, programPhysicalChannels: Array(0..<count),
            subwooferPhysicalChannels: [], subwooferCount: subCount, bassManagementEnabled: subCount > 0,
            speakerCalibrations: speakerCalibrations, subwooferCalibrations: subCalibrations)
    }

    private func refusal(
        _ plan: LiveNChannelOutputRoutePlan, bass: Bool = false, subGainDB: Double = 0,
        gain: DSPGainConfiguration = DSPGainConfiguration()
    ) -> UnifiedGraphFallbackReason? {
        var config = BassManagementConfiguration()
        config.enabled = bass
        config.subGainDB = subGainDB
        let result = UnifiedGraphTranslator.nChannelEligibility(
            routePlan: plan, sampleRate: 48_000, gainConfiguration: gain, bassManagementConfiguration: config)
        if case .failure(let reason) = result { return reason }
        return nil
    }

    func testNChannelInputGuardsRefuseByName() {
        let calibration = PhysicalSubwooferCalibration()
        XCTAssertEqual(refusal(routePlan(subCount: 9, subCalibrations: Array(repeating: calibration, count: 9)), bass: true), .tooManySubs)
        XCTAssertEqual(refusal(routePlan(subCount: 1, subCalibrations: []), bass: true), .subCalibrationMissing)
        var loud = DSPGainConfiguration()
        loud.outputGainDB = 40
        XCTAssertEqual(refusal(routePlan(), gain: loud), .gainOutOfRange)
        XCTAssertEqual(
            refusal(routePlan(subCount: 1, subCalibrations: [calibration]), bass: true, subGainDB: 40), .subGainOutOfRange)
        var manyBands = PhysicalSubwooferCalibration()
        manyBands.eqBands = Array(repeating: OutputCalibrationEQBand(frequencyHz: 100, gainDB: -1, q: 1), count: 9)
        XCTAssertEqual(refusal(routePlan(subCount: 1, subCalibrations: [manyBands]), bass: true), .subEQTooLarge)
        var heavy = SemanticSpeakerCalibration()
        heavy.eqBands = Array(repeating: OutputCalibrationEQBand(frequencyHz: 100, gainDB: -1, q: 1),
                              count: UnifiedGraphConfiguration.maxPEQSlotsPerLane + 1)
        XCTAssertEqual(refusal(routePlan(speakerCalibrations: [.frontLeft: heavy])), .laneEQTooLarge)
    }

    /// The largest layout plus the most subs fits the graph's channel limit, so `tooManyChannels` has no product input.
    func testTooManyChannelsHasNoReachableInput() {
        let largest = OutputProgramLayout.allCases.map { $0.roles.count }.max() ?? 0
        XCTAssertLessThanOrEqual(largest + UnifiedGraphConfiguration.maxSubwoofers, Int(N60_GRAPH_MAX_CHANNELS))
    }

    func testStereoSnapshotInputGuardsRefuseByName() {
        func reason(_ edit: (inout N60DSPGraphSnapshot) -> Void) -> UnifiedGraphFallbackReason? {
            var snapshot = N60DSPGraphSnapshotMakeUnity(48_000)
            edit(&snapshot)
            if case .failure(let r) = UnifiedGraphTranslator.stereoEligibility(snapshot: &snapshot, sampleRate: 48_000) { return r }
            return nil
        }
        XCTAssertNil(reason { _ in })
        XCTAssertEqual(reason { $0.inputGainLinear = 0 }, .snapshotGain)
        XCTAssertEqual(reason { $0.crossover.enabled = true; $0.crossover.frequencyHz = 0 }, .snapshotCrossover)
        XCTAssertEqual(reason { $0.speakerCrossfeed.enabled = true; $0.speakerCrossfeed.amount = 2 }, .snapshotSpatial)
        XCTAssertEqual(reason { $0.activeQuietZone.enabled = true }, .snapshotAmbientOrANC)
        XCTAssertEqual(reason { $0.protection.softClipperEnabled = true; $0.protection.clipperDriveLinear = 100 }, .snapshotProtection)
        XCTAssertEqual(reason { $0.protection.limiterEnabled = true; $0.protection.limiterCeilingLinear = 4 }, .protectionCeilingOutOfRange)
    }

    // MARK: E23 K3 (G51): the remaining per-reason witnesses
    //
    // `headphoneDSP`: `UnifiedGraphBinauralTests` and `LiveHeadphoneProfileTests`. `stageBudget`:
    // `UnifiedGraphProgramDSPTests.testStageBudgetRejectionKeepsTheRunningGraph`. `alignmentInvalid`:
    // `UnifiedGraphEngineTests.testOutOfRangeAlignmentIsRefusedBeforeTheGraph`. `latencyAlignment`:
    // `UnifiedGraphProgramDSPTests.testLaneDelayOverTheCapacityIsRefusedByName`. `stageParametersUnreadable` is the defensive
    // result after the eligibility check has accepted every parameter list, so no product input reaches it.

    /// An enabled convolver whose taps the control plane no longer holds is refused by name, never rendered without them.
    func testConvolutionProgramUnavailableRefusesByName() {
        var snapshot = N60DSPGraphSnapshotMakeUnity(48_000)
        snapshot.convolution.enabled = true
        snapshot.convolution.programGeneration = 7
        snapshot.convolution.tapCount = 64
        snapshot.convolution.engineLatencyFrames = 256
        let result = UnifiedGraphTranslator.stereoEligibility(
            snapshot: &snapshot, sampleRate: 48_000, programs: { _, _ in nil })
        guard case .failure(let reason) = result else { return XCTFail("a missing convolver program must refuse") }
        XCTAssertEqual(reason, .convolutionProgramUnavailable)
    }

    /// Every snapshot eligibility code maps to its own named reason; an unknown code is the retired kernel-stage name.
    func testSnapshotEligibilityCodesMapToNamedReasons() {
        let expected: [(N60UnifiedGraphUnsupportedReason, UnifiedGraphFallbackReason)] = [
            (N60UnifiedGraphUnsupportedBypassOrAudition, .snapshotBypassOrAudition),
            (N60UnifiedGraphUnsupportedMidSideOrMixedPhase, .snapshotMidSideOrMixedPhase),
            (N60UnifiedGraphUnsupportedEQSection, .snapshotEQSection), (N60UnifiedGraphUnsupportedSpatial, .snapshotSpatial),
            (N60UnifiedGraphUnsupportedCrossover, .snapshotCrossover), (N60UnifiedGraphUnsupportedDynamics, .snapshotDynamics),
            (N60UnifiedGraphUnsupportedProtection, .snapshotProtection),
            (N60UnifiedGraphUnsupportedConvolution, .snapshotConvolution),
            (N60UnifiedGraphUnsupportedAmbientOrANC, .snapshotAmbientOrANC), (N60UnifiedGraphUnsupportedDelay, .snapshotDelay),
            (N60UnifiedGraphUnsupportedGain, .snapshotGain),
        ]
        for (code, reason) in expected { XCTAssertEqual(UnifiedGraphFallbackReason.eligibility(code), reason) }
    }
}
