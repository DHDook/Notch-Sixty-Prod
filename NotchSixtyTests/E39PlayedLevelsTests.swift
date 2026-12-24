@testable import NotchSixty
import XCTest

/// E39 S6g: the levels an output keeps when Next writes newly compiled speakers. No case may get louder than what plays.
final class E39PlayedLevelsTests: XCTestCase {
    private func ep(_ uid: String, _ channel: UInt32) -> PhysicalOutputEndpoint {
        PhysicalOutputEndpoint(deviceUID: uid, channelIndex: channel)
    }

    private func speaker(_ kind: RoutingSource.Kind, _ index: Int, _ ways: [(PhysicalOutputEndpoint, Double, Double)]) -> RoutedSpeaker {
        RoutedSpeaker(name: "\(kind) \(index)", source: RoutingSource(kind: kind, index: index), ways: ways.map {
            var way = RoutedWay(name: "Way", endpoint: $0.0)
            way.trimDB = $0.1
            way.delayMilliseconds = $0.2
            return way
        })
    }

    private func routing(_ speakers: [RoutedSpeaker]) -> SpeakerRoutingConfiguration {
        SpeakerRoutingConfiguration(enabled: true, speakers: speakers)
    }

    private func setup(_ speakers: [RoutedSpeaker], _ layout: OutputProgramLayout = .stereo) -> SpeakerSetupState {
        var state = SpeakerSetupState()
        state.routing = .captured(routing(speakers))
        state.arrangement = .captured(SystemArrangement(
            outputs: SystemOutputs(deviceUID: "a", detectedChannelCount: 16, channelsInUse: 2), layout: layout, speakers: []))
        return state
    }

    private func kept(
        _ now: SpeakerSetupState, _ before: SpeakerSetupState?, _ speakers: [RoutedSpeaker], _ layout: OutputProgramLayout = .stereo
    ) throws -> [[Double]] {
        let result = try XCTUnwrap(try PlayedLevels(now: now, before: before).keeping(in: routing(speakers), layout))
        return result.speakers.flatMap { $0.ways.map { [$0.trimDB, $0.delayMilliseconds] } }
    }

    func testSwappedSubwoofersTakeTheLowerLevelOfSpeakerAndOutput() throws {
        let now = setup([speaker(.sub, 0, [(ep("a", 2), -9, 1)]), speaker(.sub, 1, [(ep("b", 0), 0, 0)])])
        XCTAssertEqual(try kept(now, nil, [speaker(.sub, 0, [(ep("b", 0), 0, 0)]), speaker(.sub, 1, [(ep("a", 2), 0, 0)])]),
                       [[-9, 0], [-9, 0]])
        XCTAssertEqual(try kept(now, nil, [speaker(.sub, 0, [(ep("b", 0), 0, 0)])]), [[-9, 0]], "the first one removed")
        XCTAssertEqual(try kept(now, nil, [speaker(.sub, 2, [(ep("a", 2), 0, 0)])]), [[-9, 0]], "a new one on a used output")
    }

    func testASubwooferMovedAwayAndBackHasItsDelayAgainButNotAHigherLevel() throws {
        let before = setup([speaker(.sub, 0, [(ep("a", 2), -8, 2)])])
        let now = setup([speaker(.sub, 0, [(ep("b", 0), -14, 0)])])
        XCTAssertEqual(try kept(now, before, [speaker(.sub, 0, [(ep("a", 2), 0, 0)])]), [[-14, 2]])
        let louder = setup([speaker(.sub, 0, [(ep("b", 0), -3, 0)])])
        XCTAssertEqual(try kept(louder, before, [speaker(.sub, 0, [(ep("a", 2), 0, 0)])]), [[-8, 2]])
    }

    /// Two subwoofers, then one, then that one on the other's output: the output's cut from before the run still counts.
    func testAnIdleOutputKeepsItsCutFromBeforeTheRun() throws {
        let before = setup([speaker(.sub, 0, [(ep("a", 2), 0, 0)]), speaker(.sub, 1, [(ep("b", 0), -9, 1)])])
        let now = setup([speaker(.sub, 0, [(ep("a", 2), 0, 0)])])
        XCTAssertEqual(try kept(now, before, [speaker(.sub, 0, [(ep("b", 0), 0, 0)])]), [[-9, 0]])
        XCTAssertEqual(try kept(now, before, [speaker(.sub, 0, [(ep("a", 2), 0, 0)])]), [[0, 0]], "an output that stays")
    }

    func testEveryOutputOfASpeakerCounts() throws {
        let now = setup([speaker(.sub, 0, [(ep("a", 2), -10, 1), (ep("a", 3), -4, 3)])])
        XCTAssertEqual(try kept(now, nil, [speaker(.sub, 0, [(ep("a", 3), 0, 0)])]), [[-4, 3]], "an output that stays")
        XCTAssertEqual(try kept(now, nil, [speaker(.sub, 0, [(ep("b", 0), 0, 0)])]), [[-10, 0]], "a new output takes the lowest")
    }

    func testABoostNeverMovesToAnotherOutput() throws {
        let now = setup([speaker(.program, 0, [(ep("a", 0), 6, 0)])])
        XCTAssertEqual(try kept(now, nil, [speaker(.program, 0, [(ep("b", 0), 0, 0)])]), [[0, 0]])
        XCTAssertEqual(try kept(now, nil, [speaker(.program, 0, [(ep("a", 0), 0, 0)])]), [[6, 0]])
    }

    /// The same lane is another speaker in another layout, so its delay must not travel with the lane number.
    func testALaneIsComparedByItsSpeaker() throws {
        let from = OutputProgramLayout.sevenOne, to = OutputProgramLayout.fiveOneTwo
        let old = from.roles.filter { $0 != .lowFrequencyEffects }, new = to.roles.filter { $0 != .lowFrequencyEffects }
        let lane = try XCTUnwrap(new.indices.first { old.indices.contains($0) && old[$0] != new[$0] })
        let now = setup([speaker(.program, 0, [(ep("a", 0), -2, 1)]), speaker(.program, lane, [(ep("a", 6), -5, 4)])], from)
        XCTAssertEqual(try kept(now, nil, [
            speaker(.program, 0, [(ep("a", 0), 0, 0)]), speaker(.program, lane, [(ep("a", 6), 0, 0)]),
            speaker(.program, lane, [(ep("a", 7), 0, 0)]),
        ], to), [[-2, 1], [-5, 0], [0, 0]])
    }

    func testALevelOrDelayAFormCannotHoldIsRefusedNotChanged() throws {
        let boost = setup([speaker(.program, 0, [(ep("a", 0), 24, 0)]), speaker(.program, 1, [(ep("a", 1), 0, 0)])])
        XCTAssertEqual(try PlayedLevels(now: boost, before: nil).keeping(in: nil, on: "a")?.left.trimDB, 20, "a boost is reduced")
        for (trim, delay) in [(-30.0, 0.0), (0, 80)] {
            let now = setup([speaker(.program, 0, [(ep("a", 0), trim, delay)]), speaker(.program, 1, [(ep("a", 1), 0, 0)])])
            XCTAssertThrowsError(try PlayedLevels(now: now, before: nil).keeping(in: nil, on: "a"))
        }
        let flat = setup([speaker(.program, 0, [(ep("a", 0), 0, 0)]), speaker(.program, 1, [(ep("a", 1), 0, 0)])])
        XCTAssertNil(try PlayedLevels(now: flat, before: nil).keeping(in: nil, on: "a"), "nothing to store")
    }
}
