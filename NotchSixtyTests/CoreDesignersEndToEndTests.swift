import XCTest
@testable import NotchSixty

/// E21 S14 part 2 (G79, G8): the controller workflows run again with `e21.core-designers` on, so measure, room-correction
/// design, multi-seat and multi-sub measurement, the speaker optimiser (PEQ and FIR), the Quiet Zone feed-forward survey
/// and ambient analysis reach libn60core from their production controllers. Each class below inherits every test of its
/// flag-off parent and only switches the flag on (process-wide override, restored after each test); the parents' own
/// assertions are the tolerances (G8: measured, not derived, and they hold on the core path too).
enum CoreDesignersOverride {
    static func enable(_ testCase: XCTestCase) {
        let key = FeatureFlags.key(for: .coreDesigners)
        let saved = FeatureFlags.overrideDefaults.object(forKey: key)
        FeatureFlags.overrideDefaults.set(true, forKey: key)
        testCase.addTeardownBlock {
            if let saved { FeatureFlags.overrideDefaults.set(saved, forKey: key) } else { FeatureFlags.overrideDefaults.removeObject(forKey: key) }
        }
    }
}

/// The production defaults follow the flag: with it on, the designers the controllers build take the core path.
final class CoreDesignersDefaultsTests: XCTestCase {
    func testProductionDesignersTakeTheCorePathWhenTheFlagIsOn() {
        CoreDesignersOverride.enable(self)
        XCTAssertTrue(FeatureFlags.isEnabledProcessWide(.coreDesigners))
        XCTAssertTrue(RoomCorrectionMeasurementAnalyzer().useCoreMaths)
        XCTAssertTrue(MultichannelCalibrationDesigner().useCoreMaths)
    }
}

/// Measure: the calibration controller analyses the capture with the default analyser.
final class RoomCorrectionCalibrationControllerCoreTests: RoomCorrectionCalibrationControllerTests {
    override func setUp() {
        super.setUp()
        CoreDesignersOverride.enable(self)
    }
}

/// Room-correction design: target preview and generated design through the project controller.
final class RoomCorrectionProjectControllerCoreTests: RoomCorrectionProjectControllerTests {
    override func setUp() {
        super.setUp()
        CoreDesignersOverride.enable(self)
    }
}

/// Multi-seat and multi-sub measurement through the production seat measurer on the synthetic 2.1 reference room.
final class SeatMeasurerCoreTests: SeatMeasurerTests {
    override func setUp() {
        super.setUp()
        CoreDesignersOverride.enable(self)
    }
}

/// Speaker optimiser: guided PEQ review and apply.
final class SpeakerOptimizerGuidedWorkflowCoreTests: SpeakerOptimizerGuidedWorkflowTests {
    override func setUp() {
        super.setUp()
        CoreDesignersOverride.enable(self)
    }
}

/// Speaker optimiser: guided FIR candidate.
final class SpeakerOptimizerGuidedFIRWorkflowCoreTests: SpeakerOptimizerGuidedFIRWorkflowTests {
    override func setUp() {
        super.setUp()
        CoreDesignersOverride.enable(self)
    }
}

/// Quiet Zone design: the feed-forward noise survey flow at the eight standard rates.
final class QuietZoneFeedForwardSurveyFlowCoreTests: QuietZoneFeedForwardSurveyFlowTests {
    override func setUp() {
        super.setUp()
        CoreDesignersOverride.enable(self)
    }
}

/// Ambient analysis: the ambient compensation controller and its field analysis.
final class AmbientCompensationCoreTests: AmbientCompensationTests {
    override func setUp() {
        super.setUp()
        CoreDesignersOverride.enable(self)
    }
}
