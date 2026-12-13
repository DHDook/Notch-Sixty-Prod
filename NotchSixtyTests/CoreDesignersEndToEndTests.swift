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
    func testProductionDesignersTakeTheCorePathWhenTheFlagIsOn() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "needs a graduated flag on; the nightly flags-off matrix (FC1) covers the flags-off path elsewhere")
        CoreDesignersOverride.enable(self)
        XCTAssertTrue(FeatureFlags.isEnabledProcessWide(.coreDesigners))
        XCTAssertTrue(RoomCorrectionMeasurementAnalyzer().useCoreMaths)
        XCTAssertTrue(MultichannelCalibrationDesigner().useCoreMaths)
    }
}

/// Graduation (E21 S14 part 5, G80): the flag defaults on with no override, so the shipped controllers build their
/// designers on the core path, and `-e21.core-designers` still turns it off (off wins).
final class CoreDesignersGraduationTests: XCTestCase {
    func testFlagIsGraduatedAndDefaultsOn() {
        XCTAssertTrue(FeatureFlag.coreDesigners.graduated)
        XCTAssertTrue(FeatureFlag.coreDesigners.resolvedDefault)
        XCTAssertTrue(FeatureFlag.all.contains(.coreDesigners))
    }

    func testProductionDesignersDefaultToTheCorePath() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "needs a graduated flag on; the nightly flags-off matrix (FC1) covers the flags-off path elsewhere")
        let key = FeatureFlags.key(for: .coreDesigners)
        let saved = FeatureFlags.overrideDefaults.object(forKey: key)
        FeatureFlags.overrideDefaults.removeObject(forKey: key)
        addTeardownBlock {
            if let saved { FeatureFlags.overrideDefaults.set(saved, forKey: key) }
        }
        XCTAssertTrue(RoomCorrectionMeasurementAnalyzer().useCoreMaths)
        XCTAssertTrue(MultichannelCalibrationDesigner().useCoreMaths)
        XCTAssertTrue(AmbientFieldAnalyzer().useCoreMaths)
    }

    func testOverrideOffStillSelectsTheSwiftPath() {
        let key = FeatureFlags.key(for: .coreDesigners)
        let saved = FeatureFlags.overrideDefaults.object(forKey: key)
        FeatureFlags.overrideDefaults.set(false, forKey: key)
        addTeardownBlock {
            if let saved { FeatureFlags.overrideDefaults.set(saved, forKey: key) } else { FeatureFlags.overrideDefaults.removeObject(forKey: key) }
        }
        XCTAssertFalse(RoomCorrectionMeasurementAnalyzer().useCoreMaths)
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

/// The shell's last DFT users (flag-off paths) run on the core plan (E21 S14 part 5, G90): forward and inverse against a
/// direct DFT, and the unscaled round trip.
final class CoreDFTPlanTests: XCTestCase {
    func testForwardAndInverseMatchDirectDFT() throws {
        let n = 64
        var re = [Float](repeating: 0, count: n), im = [Float](repeating: 0, count: n)
        for i in 0..<n {
            re[i] = Float(sin(Double(i) * 0.37) + 0.25 * cos(Double(i) * 1.9))
            im[i] = Float(0.5 * sin(Double(i) * 0.11))
        }
        let plan = try XCTUnwrap(CoreDFTPlan(size: n))
        for inverse in [false, true] {
            var outRe = [Float](repeating: 0, count: n), outIm = [Float](repeating: 0, count: n)
            re.withUnsafeBufferPointer { ir in im.withUnsafeBufferPointer { ii in
                outRe.withUnsafeMutableBufferPointer { orr in outIm.withUnsafeMutableBufferPointer { oi in
                    if inverse { plan.inverse(ir.baseAddress!, ii.baseAddress!, orr.baseAddress!, oi.baseAddress!) }
                    else { plan.forward(ir.baseAddress!, ii.baseAddress!, orr.baseAddress!, oi.baseAddress!) }
                } }
            } }
            let sign = inverse ? 1.0 : -1.0
            for k in 0..<n {
                var sr = 0.0, si = 0.0
                for j in 0..<n {
                    let a = sign * 2.0 * Double.pi * Double(j * k) / Double(n)
                    sr += Double(re[j]) * cos(a) - Double(im[j]) * sin(a)
                    si += Double(re[j]) * sin(a) + Double(im[j]) * cos(a)
                }
                XCTAssertEqual(Double(outRe[k]), sr, accuracy: 1e-4)
                XCTAssertEqual(Double(outIm[k]), si, accuracy: 1e-4)
            }
        }
    }

    func testRejectsSizesThatAreNotPowersOfTwo() {
        XCTAssertNil(CoreDFTPlan(size: 24))
        XCTAssertNil(CoreDFTPlan(size: 1))
        XCTAssertNotNil(CoreDFTPlan(size: 8192))
    }
}
