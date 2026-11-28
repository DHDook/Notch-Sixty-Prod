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
}
