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

    // MARK: Delay and polarity follow the speaker (G170)

    private func followed(
        _ now: SpeakerSetupState, _ speakers: [RoutedSpeaker], follows: Bool = true,
        moved: [PhysicalOutputEndpoint: PhysicalOutputEndpoint] = [:]
    ) throws -> [[Double]] {
        let levels = PlayedLevels(now: now, before: nil, followsSpeakers: follows, moved: moved)
        return try XCTUnwrap(try levels.keeping(in: routing(speakers), .stereo)).speakers
            .flatMap(\.ways).map { [$0.trimDB, $0.delayMilliseconds, $0.polarityInverted ? 1 : 0] }
    }

    private func inverted(_ speaker: RoutedSpeaker) -> RoutedSpeaker {
        var speaker = speaker
        speaker.ways[0].polarityInverted = true
        return speaker
    }

    func testAMovedOrSwappedSpeakerKeepsItsOwnDelayAndPolarity() throws {
        let now = setup([
            inverted(speaker(.program, 0, [(ep("a", 0), -2, 1)])), speaker(.program, 1, [(ep("a", 1), -5, 3)]),
            inverted(speaker(.sub, 0, [(ep("a", 2), -9, 4)]))])
        let moved = [
            speaker(.program, 0, [(ep("a", 0), 0, 0)]), speaker(.program, 1, [(ep("a", 1), 0, 0)]),
            speaker(.sub, 0, [(ep("b", 0), 0, 0)])]
        XCTAssertEqual(try followed(now, moved), [[-2, 1, 1], [-5, 3, 0], [-9, 4, 1]])
        XCTAssertEqual(try followed(now, moved, follows: false)[2], [-9, 0, 0], "another output device takes neither")
        let swapped = [speaker(.program, 0, [(ep("a", 1), 0, 0)]), speaker(.program, 1, [(ep("a", 0), 0, 0)])]
        XCTAssertEqual(try followed(now, swapped), [[-5, 1, 1], [-5, 3, 0]], "the trim is still the lowest")
        let added = [speaker(.sub, 0, [(ep("a", 2), 0, 0)]), speaker(.sub, 1, [(ep("a", 1), 0, 0)])]
        XCTAssertEqual(try followed(now, added), [[-9, 4, 1], [-5, 0, 0]],
                       "a new speaker takes nothing from the output's old one")
    }

    func testSubwoofersSwapWithTheirValuesWhenTheEditSaysSoAndElseOutputsKeepTheirs() throws {
        let now = setup([inverted(speaker(.sub, 0, [(ep("a", 2), -9, 1)])), speaker(.sub, 1, [(ep("b", 0), 0, 2)])])
        let swapped = [speaker(.sub, 0, [(ep("b", 0), 0, 0)]), speaker(.sub, 1, [(ep("a", 2), 0, 0)])]
        XCTAssertEqual(try followed(now, swapped, moved: [ep("b", 0): ep("a", 2), ep("a", 2): ep("b", 0)]),
                       [[-9, 1, 1], [-9, 2, 0]])
        XCTAssertEqual(try followed(now, swapped), [[-9, 2, 0], [-9, 1, 1]], "the numbers alone say nothing")
        // The first one removed: what is left is number 1 now, but it is the second subwoofer, which did not move.
        XCTAssertEqual(try followed(now, [speaker(.sub, 0, [(ep("b", 0), 0, 0)])]), [[-9, 2, 0]])
    }

    /// A on b0 and B on a2; device b goes, and the planner keeps a2 and takes a3.
    func testASubwooferThatStaysKeepsItsValuesAndTheOtherTakesItsOwnToTheNewOutput() throws {
        let now = setup([
            voiced(inverted(speaker(.sub, 0, [(ep("b", 0), -3, 1)]))), speaker(.sub, 1, [(ep("a", 2), -9, 2)])])
        let compiled = [speaker(.sub, 0, [(ep("a", 2), 0, 0)]), speaker(.sub, 1, [(ep("a", 3), 0, 0)])]
        XCTAssertEqual(try followed(now, compiled), [[-9, 2, 0], [-9, 1, 1]])
        let result = try ways(now, nil, compiled)
        XCTAssertEqual(result.map { $0.linkwitz != nil }, [false, true], "the driver's settings go the same way")
    }

    /// Each subwoofer is known by its delay (A 1, B 2, C 3 ms) and has its own trim. Whatever is removed, moved, swapped or
    /// renumbered, an output gets the delay of the subwoofer that is on it or none, and no trim rises.
    func testNoEditOfTwoOrThreeSubwoofersGivesAnOutputAnothersValuesOrRaisesATrim() throws {
        let a2 = ep("a", 2), a3 = ep("a", 3), b0 = ep("b", 0), b1 = ep("b", 1), c0 = ep("c", 0)
        let values: [Character: (trim: Double, delay: Double)] = ["A": (-3, 1), "B": (-9, 2), "C": (-6, 3)]
        struct Edit {
            var name: String, now: [(Character, PhysicalOutputEndpoint)], new: [PhysicalOutputEndpoint]
            /// What each new output gets; "-" nothing.
            var gets: String
            var moved: [PhysicalOutputEndpoint: PhysicalOutputEndpoint] = [:]
        }
        let two: [(Character, PhysicalOutputEndpoint)] = [("A", a2), ("B", a3)]
        let three = two + [("C", b0)]
        let edits = [
            Edit(name: "two, unchanged", now: two, new: [a2, a3], gets: "AB"),
            Edit(name: "two, the first removed", now: two, new: [a3], gets: "B"),
            Edit(name: "two, the second removed", now: two, new: [a2], gets: "A"),
            Edit(name: "two, renumbered", now: two, new: [a3, a2], gets: "BA"),
            Edit(name: "two, swapped", now: two, new: [a3, a2], gets: "AB", moved: [a3: a2, a2: a3]),
            Edit(name: "two, one moved", now: two, new: [a2, b0], gets: "AB"),
            Edit(name: "two, both moved", now: two, new: [b0, b1], gets: "--"),
            Edit(name: "two, both moved by the edit", now: two, new: [b0, b1], gets: "AB", moved: [b0: a2, b1: a3]),
            Edit(name: "two, one removed and one moved", now: two, new: [b0], gets: "-"),
            Edit(name: "two, one added", now: two, new: [a2, a3, b0], gets: "AB-"),
            Edit(name: "two, one added and one moved", now: two, new: [a2, b0, b1], gets: "A--"),
            Edit(name: "three, unchanged", now: three, new: [a2, a3, b0], gets: "ABC"),
            Edit(name: "three, the first removed", now: three, new: [a3, b0], gets: "BC"),
            Edit(name: "three, the middle removed", now: three, new: [a2, b0], gets: "AC"),
            Edit(name: "three, the last removed", now: three, new: [a2, a3], gets: "AB"),
            Edit(name: "three, one removed and one moved", now: three, new: [a3, b1], gets: "B-"),
            Edit(name: "three, one moved", now: three, new: [a2, b1, b0], gets: "ABC"),
            Edit(name: "three, rotated", now: three, new: [a3, b0, a2], gets: "ABC", moved: [a3: a2, b0: a3, a2: b0]),
            Edit(name: "three, all moved", now: three, new: [b1, c0, ep("c", 1)], gets: "---"),
        ]
        for edit in edits {
            let now = setup(edit.now.enumerated().map { number, sub in
                speaker(.sub, number, [(sub.1, values[sub.0]!.trim, values[sub.0]!.delay)])
            })
            let new = edit.new.enumerated().map { speaker(.sub, $0.offset, [($0.element, 0, 0)]) }
            let result = try followed(now, new, moved: edit.moved)
            for (index, (who, output)) in zip(edit.gets, result).enumerated() {
                let label = "\(edit.name), subwoofer \(index + 1)"
                XCTAssertEqual(output[1], values[who]?.delay ?? 0, label)
                if let own = values[who] { XCTAssertLessThanOrEqual(output[0], own.trim, label) }
                if let there = edit.now.first(where: { $0.1 == edit.new[index] }) {
                    XCTAssertLessThanOrEqual(output[0], values[there.0]!.trim, label)
                } else if who == "-" {
                    let left = edit.now.filter { !edit.new.contains($0.1) }.map { values[$0.0]!.trim }
                    XCTAssertLessThanOrEqual(output[0], left.min() ?? 0, label)
                }
            }
        }
    }

    func testTheNoteNamesOnlyTheSpeakersThatLoseTheirDelayOrPolarity() throws {
        let now = setup([
            speaker(.program, 0, [(ep("a", 0), 0, 1)]), speaker(.program, 1, [(ep("a", 1), 0, 0)]),
            speaker(.sub, 0, [(ep("a", 2), 0, 2)]), speaker(.sub, 1, [(ep("a", 3), 0, 0)])])
        func note(_ new: [RoutedSpeaker], follows: Bool = true) throws -> String? {
            let levels = PlayedLevels(now: now, before: nil, followsSpeakers: follows)
            return levels.resetNote(in: setup(try XCTUnwrap(try levels.keeping(in: routing(new), .stereo)).speakers))
        }
        let left = speaker(.program, 0, [(ep("b", 0), 0, 0)]), right = speaker(.program, 1, [(ep("b", 1), 0, 0)])
        let stay = [speaker(.sub, 0, [(ep("a", 2), 0, 0)]), speaker(.sub, 1, [(ep("a", 3), 0, 0)])]
        XCTAssertNil(try note([left, right] + stay), "moved with their values")
        XCTAssertNil(try note([left, right, speaker(.sub, 0, [(ep("a", 3), 0, 0)])]), "the one with a delay was removed")
        let lost = try XCTUnwrap(try note(
            [left, right, speaker(.sub, 0, [(ep("b", 2), 0, 0)]), speaker(.sub, 1, [(ep("b", 3), 0, 0)])]))
        XCTAssertTrue(lost.contains("Subwoofer 1") && lost.contains("Subwoofer 2"), lost)
        XCTAssertFalse(lost.contains(OutputProgramRole.frontLeft.displayName), lost)
        let other = try XCTUnwrap(try note([left, right] + [speaker(.sub, 0, [(ep("b", 2), 0, 0)])], follows: false))
        XCTAssertTrue(other.contains(OutputProgramRole.frontLeft.displayName), other)
        XCTAssertFalse(other.contains(OutputProgramRole.frontRight.displayName), other)
    }

    /// The stored delay is the alignment alone. What a device adds is measured per device and applied by the transport
    /// (`DeviceOffsetTable`), and taken out of captures before an alignment is designed, so it does not move with a speaker.
    func testAMoveToAnotherDeviceOfTheGroupCarriesTheAlignmentDelayUnchanged() throws {
        let now = setup([speaker(.program, 0, [(ep("a", 0), 0, 1.5)])])
        XCTAssertEqual(try followed(now, [speaker(.program, 0, [(ep("b", 0), 0, 0)])]), [[0, 1.5, 0]])
    }

    func testRemovingOneOfThreeSubwoofersGivesNoOutputTheRemovedOnesValues() throws {
        let now = setup([
            inverted(speaker(.sub, 0, [(ep("a", 2), 0, 1)])), speaker(.sub, 1, [(ep("a", 3), 0, 2)]),
            speaker(.sub, 2, [(ep("b", 0), 0, 3)])])
        XCTAssertEqual(
            try followed(now, [speaker(.sub, 0, [(ep("a", 3), 0, 0)]), speaker(.sub, 1, [(ep("b", 0), 0, 0)])]),
            [[0, 2, 0], [0, 3, 0]])
        XCTAssertEqual(try followed(now, [speaker(.sub, 0, [(ep("b", 1), 0, 0)])]), [[0, 0, 0]], "which one moved is unknown")
    }

    // MARK: Idle speakers and outputs (S6h)

    /// A setup in the stereo form's place: nothing but the way each output plays.
    private func stereo(_ trims: [Double]) -> [RoutedSpeaker] {
        trims.enumerated().map { speaker(.program, $0.offset, [(ep("a", UInt32($0.offset)), $0.element, 0)]) }
    }

    func testAnIdleSpeakerAndAnIdleOutputBothCount() throws {
        let before = setup([
            speaker(.sub, 0, [(ep("a", 2), 0, 0)]), speaker(.sub, 1, [(ep("b", 0), -6, 1)]), speaker(.sub, 2, [(ep("b", 1), -11, 2)])])
        let now = setup([speaker(.sub, 0, [(ep("a", 2), 0, 0)])])
        XCTAssertEqual(try kept(now, before, [speaker(.sub, 1, [(ep("a", 5), 0, 0)])]), [[-6, 0]], "an idle speaker on a new output")
        XCTAssertEqual(try kept(now, before, [speaker(.sub, 1, [(ep("b", 1), 0, 0)])]), [[-11, 0]], "the output's cut is the lower")
        XCTAssertEqual(try kept(now, before, [speaker(.sub, 2, [(ep("b", 0), 0, 0)])]), [[-11, 0]], "the speaker's cut is the lower")
        XCTAssertEqual(try kept(now, before, [speaker(.sub, 1, [(ep("b", 0), 0, 0)])]), [[-6, 1]], "both together as before")
    }

    func testAnIdleOutputCountsInTheProfileAndTheStereoForm() throws {
        let before = setup(stereo([0, 0]) + [speaker(.sub, 0, [(ep("b", 1), -9, 0)]), speaker(.sub, 1, [(ep("b", 0), -7, 0)])])
        let now = setup(stereo([0, 0]))
        let levels = PlayedLevels(now: now, before: before)
        let profile = OutputDeviceProfileConfiguration(
            enabled: true, speakerAssignments: [SemanticSpeakerOutputAssignment(role: .frontLeft, destination: ep("b", 0))],
            subwooferAssignments: [PhysicalSubwooferOutputAssignment(index: 0, destination: ep("a", 2))], referenceDeviceUID: "b")
        let held = try XCTUnwrap(try levels.keeping(in: profile))
        XCTAssertEqual(held.speakerAssignments[0].calibration?.trimDB, -7, "an idle output")
        XCTAssertEqual(held.subwooferAssignments[0].calibration?.gainDB, -9, "an idle subwoofer")
        let pair = try XCTUnwrap(try levels.keeping(in: nil, on: "b"))
        XCTAssertEqual([pair.left.trimDB, pair.right.trimDB], [-7, -9])
    }

    /// The level is not one that plays, so the message says where it comes from.
    func testARefusalForAnIdleOutputNamesTheOutputAndSaysItIsFromBefore() throws {
        let before = setup(stereo([0, 0]) + [speaker(.sub, 0, [(ep("b", 0), -32, 0)])])
        let levels = PlayedLevels(now: setup(stereo([0, 0])), before: before, deviceNames: ["b": "Second DAC"])
        XCTAssertThrowsError(try levels.keeping(in: nil, on: "b")) {
            let text = $0.localizedDescription
            XCTAssertTrue(text.contains("Output 1 of Second DAC played with a level of -32 dB"), text)
            XCTAssertTrue(text.contains("before this setup"), text)
            XCTAssertFalse(text.contains("Left plays with"), text)
        }
    }

    // MARK: Driver protection (G110)

    private func protected(_ speaker: RoutedSpeaker, limiter: Double? = nil, power: Double? = nil) -> RoutedSpeaker {
        var speaker = speaker
        speaker.ways[0].limiter = limiter.map { RoutingLimiter(ceilingDB: $0) }
        speaker.ways[0].powerLimit = power.map { RoutingPowerLimit(levelDB: $0) }
        return speaker
    }

    private func ways(_ now: SpeakerSetupState, _ before: SpeakerSetupState?, _ speakers: [RoutedSpeaker]) throws -> [RoutedWay] {
        try XCTUnwrap(try PlayedLevels(now: now, before: before).keeping(in: routing(speakers), .stereo)).speakers.flatMap(\.ways)
    }

    func testTheStrictestLimiterAndPowerLimitGoWithTheSpeakerAndTheOutput() throws {
        let one = speaker(.program, 0, [(ep("a", 0), 0, 0)]), two = speaker(.program, 1, [(ep("a", 1), 0, 0)])
        let now = setup([protected(one, limiter: -3, power: -10), protected(two, limiter: -8, power: -25)])
        let same = try ways(now, nil, [one, two])
        XCTAssertEqual(same.map(\.limiter?.ceilingDB), [-3, -8])
        XCTAssertEqual(same.map(\.powerLimit?.levelDB), [-10, -25])
        let swapped = try ways(now, nil, [speaker(.program, 0, [(ep("a", 1), 0, 0)]), speaker(.program, 1, [(ep("a", 0), 0, 0)])])
        XCTAssertEqual(swapped.map(\.limiter?.ceilingDB), [-8, -8])
        XCTAssertEqual(swapped.map(\.powerLimit?.levelDB), [-25, -25])
        let moved = try ways(now, nil, [speaker(.program, 0, [(ep("b", 0), 0, 0)])])
        XCTAssertEqual(moved[0].limiter?.ceilingDB, -3)
        // The lowest ceiling, and the true-peak guard of the other one.
        var guarded = now
        if var routing = guarded.routing.value ?? nil {
            routing.speakers[0].ways[0].limiter?.truePeakGuard = true
            guarded.routing = .captured(routing)
        }
        let merged = try ways(guarded, nil, [speaker(.program, 0, [(ep("a", 1), 0, 0)])])[0].limiter
        XCTAssertEqual(merged?.ceilingDB, -8)
        XCTAssertEqual(merged?.truePeakGuard, true)
        // Off now, on again: the protection from before the run.
        let back = try ways(setup([two]), now, [one, two])
        XCTAssertEqual(back[0].limiter?.ceilingDB, -3)
        XCTAssertEqual(back[0].powerLimit?.levelDB, -10)
    }

    func testAnOutputThatStaysKeepsItsWholeWay() throws {
        var own = speaker(.program, 0, [(ep("a", 0), -4, 2)])
        own.ways[0].highPass = SpeakerRoutingTemplate.twoWay.build(
            mains: [.init(lane: 0, name: "L", endpoints: [ep("a", 0), ep("a", 1)])], crossoverHz: [900])!.speakers[0].ways
            .compactMap(\.highPass).first
        XCTAssertNotNil(own.ways[0].highPass)
        XCTAssertEqual(try ways(setup([own]), nil, [speaker(.program, 0, [(ep("a", 0), 0, 0)])]), own.ways)
    }

    func testAFormWithoutLimitersRefusesAnOutputThatHasOne() throws {
        let now = setup([protected(speaker(.program, 0, [(ep("a", 0), 0, 0)]), limiter: -3), speaker(.program, 1, [(ep("a", 1), 0, 0)])])
        let levels = PlayedLevels(now: now, before: nil, deviceNames: ["a": "DAC"])
        XCTAssertThrowsError(try levels.keeping(in: nil, on: "a")) {
            XCTAssertTrue($0.localizedDescription.contains("Output 1 of DAC plays with its own limiter"), $0.localizedDescription)
        }
        XCTAssertThrowsError(try levels.keeping(in: nil, on: "b"), "on another device as well: the speaker plays on")
        // Not playing now, but it was protected before the run.
        let later = PlayedLevels(now: setup([speaker(.program, 1, [(ep("a", 1), 0, 0)])]), before: now, deviceNames: ["a": "DAC"])
        XCTAssertThrowsError(try later.keeping(in: nil, on: "a")) {
            XCTAssertTrue($0.localizedDescription.contains("Output 1 of DAC played with its own limiter"), $0.localizedDescription)
            XCTAssertTrue($0.localizedDescription.contains("Cancel the setup"), $0.localizedDescription)
        }
    }

    // MARK: A routing alone (G111)

    func testARoutingWithoutAnArrangementKeepsTheCutsOfEveryMain() throws {
        var now = SpeakerSetupState()
        now.routing = .captured(routing((0..<5).map { speaker(.program, $0, [(ep("a", UInt32($0)), -Double($0) - 1, 0)]) }))
        // The compiler numbers a 5.1 layout's lanes with the LFE (S6c, G23); what plays was numbered without it.
        let lanes = [0, 1, 2, 4, 5]
        XCTAssertEqual(
            try kept(now, nil, lanes.enumerated().map { speaker(.program, $0.element, [(ep("b", UInt32($0.offset)), 0, 0)]) }, .fiveOne),
            (0..<5).map { [-Double($0) - 1, 0] })
    }

    // MARK: S6i, G110: EQ and the rest, and what the run played before

    private func voiced(_ speaker: RoutedSpeaker) -> RoutedSpeaker {
        var speaker = speaker
        speaker.ways[0].linkwitz = Self.linkwitz
        return speaker
    }

    private static let linkwitz = RoutingLinkwitz()

    func testSubwooferSettingsThatCannotBeToldApartRefuseOrGoToBoth() throws {
        let one = speaker(.sub, 0, [(ep("b", 0), 0, 0)]), two = speaker(.sub, 1, [(ep("b", 1), 0, 0)])
        let elsewhere = [speaker(.sub, 0, [(ep("c", 0), 0, 0)]), speaker(.sub, 1, [(ep("c", 1), 0, 0)])]
        let differing = setup([voiced(one), two])
        func keep(_ now: SpeakerSetupState, _ new: [RoutedSpeaker]) throws {
            _ = try PlayedLevels(now: now, before: nil).keeping(in: routing(new), .stereo)
        }
        XCTAssertThrowsError(try keep(differing, elsewhere), "one subwoofer has settings and either could be either")
        XCTAssertThrowsError(try keep(differing, [elsewhere[0]]), "one removed and one moved")
        XCTAssertThrowsError(try keep(setup([voiced(one)]), elsewhere), "one moved and one added")
        XCTAssertEqual(try ways(setup([voiced(one), voiced(two)]), nil, elsewhere).map { $0.linkwitz != nil }, [true, true])
        XCTAssertEqual(try ways(setup([one, two]), nil, elsewhere).map { $0.linkwitz != nil }, [false, false])
    }

    func testASubwooferSwitchedOffDuringTheRunComesBackWithItsSettings() throws {
        let before = setup([speaker(.sub, 0, [(ep("a", 2), 0, 0)]), voiced(speaker(.sub, 1, [(ep("a", 3), 0, 2)]))])
        let now = setup([speaker(.sub, 0, [(ep("a", 2), 0, 0)])])
        let new = [speaker(.sub, 0, [(ep("a", 2), 0, 0)]), speaker(.sub, 1, [(ep("b", 0), 0, 0)])]
        XCTAssertEqual(try ways(now, before, new).map { $0.linkwitz != nil }, [false, true])
    }

    /// The second subwoofer is off and a main speaker plays on its old output.
    func testAnIdleSubwooferBringsItsProtectionAndIsNamedWhenItCannotBePlaced() throws {
        let kept = protected(voiced(speaker(.sub, 1, [(ep("a", 3), 0, 0)])), limiter: -6, power: -12)
        let before = setup([speaker(.sub, 0, [(ep("a", 2), 0, 0)]), kept])
        let now = setup([speaker(.program, 0, [(ep("a", 3), 0, 0)]), speaker(.sub, 0, [(ep("a", 2), 0, 0)])])
        let new = [speaker(.sub, 0, [(ep("a", 6), 0, 0)]), speaker(.sub, 1, [(ep("a", 2), 0, 0)])]
        let way = try ways(now, before, new)[0]
        XCTAssertNotNil(way.linkwitz)
        XCTAssertEqual(way.limiter?.ceilingDB, -6)
        XCTAssertEqual(way.powerLimit?.levelDB, -12)
        let two = new + [speaker(.sub, 2, [(ep("a", 7), 0, 0)])]
        XCTAssertThrowsError(try PlayedLevels(now: now, before: before).keeping(in: routing(two), .stereo)) {
            XCTAssertTrue($0.localizedDescription.contains("Output 4"), $0.localizedDescription)
            XCTAssertTrue($0.localizedDescription.contains("Cancel the setup"), $0.localizedDescription)
        }
    }

    func testDriverSettingsMoveWithTheirSpeaker() throws {
        let now = setup([voiced(speaker(.program, 0, [(ep("a", 0), -4, 1)])), speaker(.program, 1, [(ep("a", 1), 0, 0)])])
        let moved = try ways(now, nil, [speaker(.program, 0, [(ep("b", 0), 0, 0)]), speaker(.program, 1, [(ep("a", 0), 0, 0)])])
        XCTAssertEqual(moved[0].linkwitz, Self.linkwitz)
        XCTAssertEqual(moved[0].endpoint, ep("b", 0))
        XCTAssertEqual(moved[0].trimDB, -4)
        XCTAssertNil(moved[1].linkwitz, "they are the speaker's, not the output's")
        // A crossover's ways keep their settings way by way.
        var two = speaker(.program, 0, [(ep("a", 0), 0, 0), (ep("a", 1), 0, 0)])
        two.ways[1].linkwitz = Self.linkwitz
        let both = try ways(setup([two]), nil, [speaker(.program, 0, [(ep("b", 0), 0, 0), (ep("b", 1), 0, 0)])])
        XCTAssertEqual(both.map { $0.linkwitz != nil }, [false, true])
    }

    func testAFormWithoutDriverSettingsRefusesASpeakerThatHasThem() throws {
        let plain = speaker(.program, 1, [(ep("a", 1), 0, 0)])
        let now = setup([voiced(speaker(.program, 0, [(ep("a", 0), 0, 0)])), plain])
        for uid in ["a", "b"] {
            XCTAssertThrowsError(try PlayedLevels(now: now, before: nil, deviceNames: ["a": "DAC"]).keeping(in: nil, on: uid)) {
                XCTAssertTrue($0.localizedDescription.contains("Output 1 of DAC plays with its own Linkwitz transform"),
                              $0.localizedDescription)
            }
        }
        // Another speaker that takes over the output has nothing to lose.
        let other = PlayedLevels(now: setup([speaker(.program, 0, [(ep("a", 0), 0, 0)]), plain]), before: now)
        XCTAssertNoThrow(try other.keeping(in: nil, on: "a"), "the speaker plays without them now")
    }

    func testASpeakerAlignedInTheRunAndSwitchedOffKeepsTheAlignedLevel() throws {
        let before = setup([speaker(.sub, 0, [(ep("a", 2), -7, 1)])])
        let aligned = setup([speaker(.sub, 0, [(ep("a", 2), -14, 3)])])
        let now = setup([speaker(.program, 0, [(ep("a", 0), 0, 0)])])
        for output in [ep("a", 2), ep("b", 0)] {
            let back = try XCTUnwrap(try PlayedLevels(now: now, before: before, played: [aligned]).keeping(
                in: routing([speaker(.sub, 0, [(output, 0, 0)])]), .stereo))
            XCTAssertEqual(back.speakers[0].ways[0].trimDB, -14, "\(output)")
        }
    }

    func testTheRunRemembersOnlyTheNewestSetups() {
        var earlier = SystemSetupEarlierSetup(setup: SpeakerSetupState(), stored: nil, inEffect: true)
        let setups = (0..<7).map { setup([speaker(.sub, 0, [(ep("a", 2), -Double($0), 0)])]) }
        for one in setups + [setups[6]] { earlier.notePlayed(one) }
        XCTAssertEqual(earlier.played?.count, SystemSetupEarlierSetup.maximumPlayed)
        XCTAssertEqual(earlier.played?.first?.routing, setups[6].routing)
    }
}
