import XCTest
@testable import NotchSixty

/// E21 S16 part 2 (G126): the Swift call sites read the core helpers; these pin the values the old Swift maths gave.
final class CoreMathsCloseoutPart2Tests: XCTestCase {
    func testSurroundGainIsMinusThreeDB() {
        XCTAssertEqual(ProgramFoldDown.surroundGain, 0.5.squareRoot(), accuracy: 0)
    }

    func testFlooredDBMatchesTheOldSwiftLine() {
        for level in [0.0, 1e-7, 1e-6, 2e-6, 0.01, 0.5, 1.0, 1.9] {
            let old = level > 1.0e-6 ? 20 * log10(level) : -120
            XCTAssertEqual(n60_measure_floored_db(level, 1.0e-6, -120), old, accuracy: 1e-12)
        }
    }

    func testHeadPoseSmoothingMatchesTheOldSwiftMaths() {
        let previous = N60HeadPose(yawDegrees: 170, pitchDegrees: 80, rollDegrees: -175)
        let target = N60HeadPose(yawDegrees: -170, pitchDegrees: 100, rollDegrees: 175)
        let alpha = 0.35
        let r = N60HeadPoseSmooth(previous, target, alpha)
        XCTAssertEqual(r.yawDegrees, N60HeadPoseWrap180(previous.yawDegrees + N60HeadPoseWrap180(target.yawDegrees - previous.yawDegrees) * alpha), accuracy: 1e-12)
        XCTAssertEqual(r.pitchDegrees, max(-90, min(90, previous.pitchDegrees + (target.pitchDegrees - previous.pitchDegrees) * alpha)), accuracy: 1e-12)
        XCTAssertEqual(r.rollDegrees, N60HeadPoseWrap180(previous.rollDegrees + N60HeadPoseWrap180(target.rollDegrees - previous.rollDegrees) * alpha), accuracy: 1e-12)
    }

    func testHeadPosePredictionLeadsAndGuards() {
        let prev = N60HeadPose(yawDegrees: 0, pitchDegrees: 0, rollDegrees: 0)
        let cur = N60HeadPose(yawDegrees: 2, pitchDegrees: 1, rollDegrees: -1)
        let p = N60HeadPosePredict(cur, prev, 0.02, 0.05)
        XCTAssertEqual(p.yawDegrees, 2 + 100 * 0.05, accuracy: 1e-9)
        XCTAssertEqual(p.pitchDegrees, 1 + 50 * 0.05, accuracy: 1e-9)
        XCTAssertEqual(p.rollDegrees, -1 - 50 * 0.05, accuracy: 1e-9)
        XCTAssertEqual(N60HeadPosePredict(cur, prev, 0.02, 0).yawDegrees, 2)
        XCTAssertEqual(N60HeadPosePredict(cur, prev, 0.6, 0.05).yawDegrees, 2)
    }
}
