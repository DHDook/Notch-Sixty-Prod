import XCTest
@testable import NotchSixty

/// E39 S6e: the setup-change model. A table of start state x action x playback x devices, each row with its plan or its
/// exact refusal, plus the invariants every accepted row keeps. Pure: no engine, no store, no flag.
final class SpeakerSetupPlannerTests: XCTestCase {
    // MARK: Fixtures

    private static let wide = [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)]

    private static func device(_ uid: String, channels: UInt32 = 8, ranges: [AudioSampleRateRange] = wide) -> AudioOutputDevice {
        AudioOutputDevice(
            deviceID: UInt32(abs(uid.hashValue % 1000)) + 1, uid: uid, name: uid, nominalSampleRate: 48_000,
            availableSampleRateRanges: ranges, outputChannelCount: channels)
    }

    private static func devices(missing: Set<String> = []) -> [AudioOutputDevice] {
        [device("dac"), device("other"), device("pair", channels: 2)].filter { !missing.contains($0.uid) }
    }

    private static func member(_ uid: String, channels: Int = 8) -> OutputGroupMember {
        OutputGroupMember(deviceUID: uid, detectedChannelCount: channels, channelsInUse: channels)
    }

    private static func group(_ uids: [String], leader: String? = nil) -> OutputGroup {
        OutputGroup(members: uids.map { member($0, channels: $0 == "pair" ? 2 : 8) }, leaderUID: leader ?? uids[0])
    }

    private static func ep(_ uid: String, _ channel: UInt32) -> PhysicalOutputEndpoint {
        PhysicalOutputEndpoint(deviceUID: uid, channelIndex: channel)
    }

    /// A two-way pair on "dac", outputs 1 to 4: Left Woofer, Left Tweeter, Right Woofer, Right Tweeter.
    private static let active: SpeakerRoutingConfiguration = SpeakerRoutingTemplate.twoWay.build(
        mains: [.init(lane: 0, name: "Left", endpoints: [ep("dac", 0), ep("dac", 1)]),
                .init(lane: 1, name: "Right", endpoints: [ep("dac", 2), ep("dac", 3)])],
        crossoverHz: [2_000])!

    /// The same speakers with both tweeters on "other".
    private static let spread: SpeakerRoutingConfiguration = {
        var routing = active
        for s in routing.speakers.indices {
            for w in routing.speakers[s].ways.indices where routing.speakers[s].ways[w].highPass != nil {
                routing.speakers[s].ways[w].endpoint.deviceUID = "other"
            }
        }
        return routing
    }()

    private static func withSub(_ base: SpeakerRoutingConfiguration, on uid: String = "other") -> SpeakerRoutingConfiguration {
        var routing = base
        routing.speakers.append(RoutedSpeaker(name: "Sub 1", source: .sub(0), ways: [
            RoutedWay(name: "Sub 1", endpoint: ep(uid, 6), role: .subwoofer)]))
        return routing
    }

    private static func bass(_ on: Bool) -> BassManagementConfiguration {
        var bass = BassManagementConfiguration()
        bass.enabled = on
        return bass
    }

    /// A fully captured setup.
    private static func setup(
        selected: String = "dac", group: OutputGroup? = nil, routing: SpeakerRoutingConfiguration? = nil, bass on: Bool = false
    ) -> SpeakerSetupState {
        var state = SpeakerSetupState()
        state.selectedOutputUID = .captured(selected)
        state.associatedOutputUID = .captured(selected)
        state.group = .captured(group)
        state.arrangement = .captured(nil)
        state.routing = .captured(routing)
        state.bass = .captured(bass(on))
        state.outputDeviceProfile = .captured(nil)
        state.stereoAlignment = .captured(nil)
        state.roomCorrection = .captured(RoomCorrectionConfiguration())
        state.roomCorrectionCalibration = .captured(nil)
        return state
    }

    private static let oneDAC = setup()
    private static let oneDACActive = setup(routing: active)
    private static let groupPlain = setup(group: group(["dac", "other"]))
    private static let groupActive = setup(group: group(["dac", "other"]), routing: active)
    private static let groupWithSub = setup(group: group(["dac", "other"]), routing: withSub(active), bass: true)
    private static let overTwoDACs = setup(group: group(["dac", "other"]), routing: spread)
    private static let leaderWithoutSpeaker = setup(selected: "other", group: group(["dac", "other"], leader: "other"), routing: active)

    private static func change(_ build: (inout SpeakerSetupState) -> Void) -> SpeakerSetupState {
        var state = SpeakerSetupState()
        build(&state)
        return state
    }

    // MARK: The table

    private enum Expect {
        case accepted(stops: [SpeakerSetupStopReason])
        case refused(SpeakerSetupRefusal)
    }

    private struct Row {
        var name: String
        var from: SpeakerSetupState
        var to: SpeakerSetupState
        /// Devices the target plays through: a missing one refuses the row before anything else.
        var uses: [String]
        var expect: Expect
        var check: ((SpeakerSetupState) -> Void)?
    }

    private static var rows: [Row] { [
        Row(name: "enter a group from one DAC", from: oneDAC,
            to: change { $0.group = .captured(group(["dac", "other"])) }, uses: ["dac", "other"],
            expect: .accepted(stops: [.devicesChanged])) { target in
            XCTAssertEqual(target.selectedOutputUID.value ?? nil, "dac")
            XCTAssertEqual(target.associatedOutputUID.value ?? nil, "dac")
            XCTAssertEqual(target.group.value ?? nil, group(["dac", "other"]))
        },
        Row(name: "enter a group with the crossover kept", from: oneDACActive,
            to: change { $0.group = .captured(group(["dac", "other"])) }, uses: ["dac", "other"],
            expect: .accepted(stops: [.devicesChanged])) { target in
            var kept = active
            kept.outputGroup = group(["dac", "other"])
            XCTAssertEqual(target.routing.value ?? nil, kept, "the group is stored with the wiring")
        },
        Row(name: "enter a group on a different leader", from: oneDAC,
            to: change { $0.group = .captured(group(["dac", "other"], leader: "other")) }, uses: ["dac", "other"],
            expect: .accepted(stops: [.devicesChanged, .leaderChanged])) { target in
            XCTAssertEqual(target.selectedOutputUID.value ?? nil, "other")
            XCTAssertEqual(target.associatedOutputUID.value ?? nil, "other")
        },
        Row(name: "change a device of the group", from: groupPlain,
            to: change { $0.group = .captured(group(["dac", "pair"])) }, uses: ["dac", "pair"],
            expect: .accepted(stops: [.devicesChanged])),
        Row(name: "change a device while a speaker is wired to it", from: overTwoDACs,
            to: change { $0.group = .captured(group(["dac", "pair"])) }, uses: ["dac", "pair", "other"],
            expect: .accepted(stops: [.devicesChanged])),
        Row(name: "leave the group", from: groupPlain,
            to: change { $0.group = .captured(nil) }, uses: ["dac"],
            expect: .accepted(stops: [.devicesChanged])) { target in
            XCTAssertNil(target.group.value ?? nil)
        },
        Row(name: "leave a group and rewire the tweeters", from: overTwoDACs,
            to: change { $0.group = .captured(nil); $0.routing = .captured(active) }, uses: ["dac"],
            expect: .accepted(stops: [.devicesChanged])),
        Row(name: "leave a group and drop the crossover", from: overTwoDACs,
            to: change { $0.group = .captured(nil); $0.routing = .captured(nil) }, uses: ["dac"],
            expect: .refused(.crossoverLost(speaker: "Left Low"))),
        Row(name: "clear the crossover of one DAC", from: oneDACActive,
            to: change { $0.routing = .captured(nil) }, uses: ["dac"],
            expect: .refused(.crossoverLost(speaker: "Left High"))),
        Row(name: "leave a group with the tweeters' device removed", from: overTwoDACs,
            to: change {
                $0.group = .captured(group(["dac"]))
                var woofersOnly = spread
                for s in woofersOnly.speakers.indices { woofersOnly.speakers[s].ways.removeAll { $0.highPass != nil } }
                $0.routing = .captured(woofersOnly)
            }, uses: ["dac"], expect: .accepted(stops: [.devicesChanged])),
        Row(name: "move the leader", from: groupPlain,
            to: change { $0.group = .captured(group(["dac", "other"], leader: "other")) }, uses: ["dac", "other"],
            expect: .accepted(stops: [.leaderChanged])) { target in
            XCTAssertEqual(target.selectedOutputUID.value ?? nil, "other")
        },
        Row(name: "move the leader to the device with a speaker", from: leaderWithoutSpeaker,
            to: change { $0.group = .captured(group(["dac", "other"], leader: "dac")) }, uses: ["dac", "other"],
            expect: .accepted(stops: [.leaderChanged])) { target in
            XCTAssertEqual(target.associatedOutputUID.value ?? nil, "dac")
        },
        Row(name: "remove the leader that has no speaker", from: leaderWithoutSpeaker,
            to: change { $0.group = .captured(group(["dac"])) }, uses: ["dac"],
            expect: .accepted(stops: [.devicesChanged, .leaderChanged])) { target in
            XCTAssertNil(target.group.value ?? nil, "a group of one is no group")
            XCTAssertEqual(target.selectedOutputUID.value ?? nil, "dac")
        },
        Row(name: "add a subwoofer", from: groupActive,
            to: change { $0.routing = .captured(withSub(active)) }, uses: ["dac", "other"],
            expect: .accepted(stops: [.bassSwitchChanged, .subLanesChanged])) { target in
            XCTAssertEqual(target.bass.value?.enabled, true, "the bass switch follows the sub lanes")
        },
        Row(name: "add a subwoofer with bass management left off", from: groupActive,
            to: change { $0.routing = .captured(withSub(active)); $0.bass = .captured(bass(false)) }, uses: [],
            expect: .refused(.bassSwitchOff(subLanes: 1))),
        Row(name: "remove the subwoofer", from: groupWithSub,
            to: change { $0.routing = .captured(active) }, uses: ["dac", "other"],
            expect: .accepted(stops: [.bassSwitchChanged, .subLanesChanged])) { target in
            XCTAssertEqual(target.bass.value?.enabled, false)
        },
        Row(name: "move the subwoofer to the other device", from: groupWithSub,
            to: change { $0.routing = .captured(withSub(active, on: "dac")) }, uses: ["dac", "other"],
            expect: .accepted(stops: [.wiringChanged])),
        Row(name: "a wire past the device's channels", from: oneDAC,
            to: change {
                var routing = active
                routing.speakers[0].ways[0].endpoint = ep("dac", 9)
                $0.routing = .captured(routing)
            }, uses: ["dac"], expect: .refused(.tooFewChannels(device: "dac", needed: 10, available: 8))),
        Row(name: "a group channel count past the device", from: oneDAC,
            to: change {
                $0.group = .captured(OutputGroup(
                    members: [member("dac"), OutputGroupMember(deviceUID: "pair", detectedChannelCount: 2, channelsInUse: 4)],
                    leaderUID: "dac"))
            },
            uses: [], expect: .refused(.group(.channelsExceedDevice(deviceUID: "pair", inUse: 4, detected: 2)))),
        Row(name: "a group channel count past what the device exposes now", from: oneDAC,
            to: change {
                $0.group = .captured(OutputGroup(
                    members: [member("dac"), OutputGroupMember(deviceUID: "pair", detectedChannelCount: 8, channelsInUse: 8)],
                    leaderUID: "dac"))
            }, uses: ["dac", "pair"], expect: .refused(.tooFewChannels(device: "pair", needed: 8, available: 2))),
    ] }

    private static func stateName(_ playback: SpeakerSetupFacts.Playback) -> String {
        switch playback {
        case .idle: return "idle"
        case .running: return "playing"
        case .heldSilent: return "held"
        }
    }

    func testEveryRowAtEveryPlaybackStateAndWithEveryDeviceMissing() {
        for row in Self.rows {
            for playback in [SpeakerSetupFacts.Playback.idle, .running, .heldSilent] {
                for missing in [nil, "dac", "other", "pair"] as [String?] {
                    let label = "\(row.name) / \(Self.stateName(playback)) / missing \(missing ?? "none")"
                    let facts = SpeakerSetupFacts(playback: playback, devices: Self.devices(missing: missing.map { [$0] } ?? []))
                    let result = SpeakerSetupPlanner.plan(from: row.from, to: row.to, facts: facts)
                    if let missing, row.uses.contains(missing) {
                        XCTAssertEqual(result, .failure(.deviceNotConnected(missing)), label)
                        continue
                    }
                    switch row.expect {
                    case .refused(let refusal):
                        XCTAssertEqual(result, .failure(refusal), label)
                    case .accepted(let stops):
                        guard case .success(let plan) = result else { XCTFail("\(label): \(result)"); continue }
                        XCTAssertEqual(plan.stopReasons, stops, label)
                        XCTAssertEqual(plan.playback, stops.isEmpty || playback == .idle ? .keepPlaying : .stopFirst, label)
                        XCTAssertFalse(plan.dropsLiveTreatment, label)
                        XCTAssertTrue(plan.unavailableDevices.isEmpty, label)
                        row.check?(plan.target)
                        Self.assertInvariants(from: row.from, plan.target, label)
                    }
                }
            }
        }
    }

    /// For every accepted row: no driver loses its crossover, the bass switch matches the sub lanes, the target is whole.
    private static func assertInvariants(from: SpeakerSetupState, _ target: SpeakerSetupState, _ label: String) {
        for part in [target.selectedOutputUID.isCaptured, target.associatedOutputUID.isCaptured, target.group.isCaptured,
                     target.routing.isCaptured, target.bass.isCaptured, target.outputDeviceProfile.isCaptured] {
            XCTAssertTrue(part, "\(label): the target is whole")
        }
        // Each kind of filter is kept on its output: a high-pass (an EQ high-pass counts) needs a high-pass, a low-pass any filter.
        let old = (from.routing.value ?? nil)?.speakers.flatMap(\.ways) ?? []
        let new = (target.routing.value ?? nil)?.speakers.flatMap(\.ways) ?? []
        for way in old where way.effectiveHighPassHz != nil || way.lowPass != nil {
            for sameOutput in new where sameOutput.endpoint == way.endpoint {
                if way.effectiveHighPassHz != nil {
                    XCTAssertNotNil(sameOutput.effectiveHighPassHz, "\(label): \(way.name) lost its high-pass")
                } else {
                    XCTAssertTrue(
                        sameOutput.effectiveHighPassHz != nil || sameOutput.lowPass != nil, "\(label): \(way.name) lost its crossover")
                }
            }
        }
        if let routing = target.routing.value ?? nil {
            XCTAssertEqual(
                target.bass.value?.enabled, SpeakerSetupState.subLaneCount(routing) > 0, "\(label): bass follows the sub lanes")
        }
        if let group = target.group.value ?? nil {
            XCTAssertFalse(group.isSingleDevice, "\(label): a group of one is cleared")
            XCTAssertEqual(target.selectedOutputUID.value ?? nil, group.leaderUID, "\(label): the leader is the selected output")
        }
    }

    // MARK: Other refusals and facts

    func testASecondChangeIsRefused() {
        var facts = SpeakerSetupFacts(devices: Self.devices())
        facts.changeRunning = true
        XCTAssertEqual(
            SpeakerSetupPlanner.plan(from: Self.oneDAC, to: Self.groupPlain, facts: facts), .failure(.changeRunning))
    }

    func testAStopDropsLiveTreatmentOnlyWhenPlayingAndOnlyWhenAStopIsNeeded() throws {
        let to = Self.change { $0.group = .captured(Self.group(["dac", "other"])) }
        for (anc, mimo) in [(true, false), (false, true), (false, false)] {
            var facts = SpeakerSetupFacts(playback: .running, devices: Self.devices())
            facts.liveANC = anc
            facts.liveMIMO = mimo
            let plan = try SpeakerSetupPlanner.plan(from: Self.oneDAC, to: to, facts: facts).get()
            XCTAssertEqual(plan.playback, .stopFirst)
            XCTAssertEqual(plan.dropsLiveTreatment, anc || mimo)
        }
        var idle = SpeakerSetupFacts(devices: Self.devices())
        idle.liveANC = true
        XCTAssertFalse(try SpeakerSetupPlanner.plan(from: Self.oneDAC, to: to, facts: idle).get().dropsLiveTreatment)
        var keep = SpeakerSetupFacts(playback: .running, devices: Self.devices())
        keep.liveMIMO = true
        let sameDevices = Self.change { $0.routing = .captured(Self.withSub(Self.active, on: "dac")); $0.bass = .captured(Self.bass(true)) }
        let plan = try SpeakerSetupPlanner.plan(from: Self.groupActive, to: sameDevices, facts: keep).get()
        XCTAssertEqual(plan.stopReasons, [.bassSwitchChanged, .subLanesChanged])
        let trim = Self.change { $0.roomCorrection = .captured(RoomCorrectionConfiguration()) }
        let none = try SpeakerSetupPlanner.plan(from: Self.groupActive, to: trim, facts: keep).get()
        XCTAssertEqual(none.playback, .keepPlaying)
        XCTAssertFalse(none.dropsLiveTreatment)
    }

    func testNoCommonRateRefusesNamingTheDevices() {
        let low = Self.device("dac", ranges: [AudioSampleRateRange(minimum: 44_100, maximum: 48_000)])
        let high = Self.device("other", ranges: [AudioSampleRateRange(minimum: 96_000, maximum: 192_000)])
        let result = SpeakerSetupPlanner.plan(
            from: Self.oneDAC, to: Self.groupPlain, facts: SpeakerSetupFacts(devices: [low, high]))
        guard case .failure(.noCommonRate(let names)) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(names.count, 2)
        XCTAssertTrue(names[0].hasPrefix("dac") && names[1].hasPrefix("other"))
    }

    func testAnArrangementThatCannotCompileIsRefusedWithItsIssue() {
        var arrangement = SystemArrangement(outputs: SystemOutputs(group: Self.group(["dac", "other"])))
        arrangement.outputs.group.members[0].channelsInUse = 0
        let to = Self.change { $0.arrangement = .captured(arrangement) }
        guard case .failure(let refusal) = SpeakerSetupPlanner.plan(
            from: Self.oneDAC, to: to, facts: SpeakerSetupFacts(devices: Self.devices())) else { return XCTFail("accepted") }
        XCTAssertNotNil(refusal.errorDescription)
    }

    func testAPartTheCallerDidNotCaptureIsNeverWritten() throws {
        let to = Self.change { $0.bass = .captured(Self.bass(false)) }
        let plan = try SpeakerSetupPlanner.plan(
            from: Self.groupActive, to: to, facts: SpeakerSetupFacts(devices: Self.devices())).get()
        XCTAssertEqual(plan.target, Self.groupActive, "nothing changed, and the other parts stayed as they were")
        XCTAssertEqual(plan.stopReasons, [])
    }

    // MARK: The engine's own rule and the stored group (S6f)

    func testARoutingTheEngineWouldRefuseIsRefusedBeforeAnythingIsWritten() throws {
        var facts = Self.facts
        // Bass on with no subwoofer lane (G84): a change that asks for it is refused in the engine's words.
        let bassOnly = Self.change { $0.bass = .captured(Self.bass(true)) }
        XCTAssertThrowsError(try Self.active.requireActivation(bassOn: true, headphoneProfileOn: false, legacyRoutingOn: false)) { error in
            XCTAssertEqual(
                SpeakerSetupPlanner.plan(from: Self.oneDACActive, to: bassOnly, facts: facts), .failure(.routing(error.localizedDescription)))
        }
        // Already in effect, it does not stand in the way of a change to something else.
        let odd = Self.setup(routing: Self.active, bass: true)
        let room = Self.change { $0.roomCorrection = .captured(RoomCorrectionConfiguration()) }
        XCTAssertNoThrow(try SpeakerSetupPlanner.plan(from: odd, to: room, facts: facts).get())
        XCTAssertNoThrow(try SpeakerSetupPlanner.plan(from: Self.oneDAC, to: odd, facts: facts, intent: .restore).get())
        for key in [\SpeakerSetupFacts.legacyRoutingOn, \.headphoneProfileOn] {
            facts = Self.facts
            facts[keyPath: key] = true
            guard case .failure(.routing(let reason)) = SpeakerSetupPlanner.plan(
                from: Self.oneDAC, to: Self.change { $0.routing = .captured(Self.active) }, facts: facts) else { return XCTFail("accepted") }
            XCTAssertFalse(reason.isEmpty)
        }
    }

    func testAGroupIsWrittenIntoTheArrangementAndLeavingClearsIt() throws {
        var from = Self.oneDAC
        from.arrangement = .captured(SystemArrangement(outputs: SystemOutputs(group: OutputGroup(single: Self.member("dac")))))
        let pair = Self.group(["dac", "other"])
        let entered = try SpeakerSetupPlanner.plan(
            from: from, to: Self.change { $0.group = .captured(pair) }, facts: Self.facts).get().target
        XCTAssertEqual((entered.arrangement.value ?? nil)?.outputs.group, pair)
        let left = try SpeakerSetupPlanner.plan(
            from: entered, to: Self.change { $0.group = .captured(nil) }, facts: Self.facts).get()
        XCTAssertNil(left.target.group.value ?? nil)
        XCTAssertEqual((left.target.arrangement.value ?? nil)?.outputs.group.deviceUIDs, ["dac"])
        XCTAssertEqual(left.stopReasons, [.devicesChanged])
    }

    // MARK: Restore

    func testARestoreListsAMissingDeviceInsteadOfRefusingAndJudgesNoCrossover() throws {
        let facts = SpeakerSetupFacts(playback: .running, devices: Self.devices(missing: ["other"]))
        // Going back to the setup with the tweeters on the missing device: refused as a change, put back as a restore.
        XCTAssertEqual(
            SpeakerSetupPlanner.plan(from: Self.oneDACActive, to: Self.overTwoDACs, facts: facts), .failure(.deviceNotConnected("other")))
        let plan = try SpeakerSetupPlanner.plan(from: Self.oneDACActive, to: Self.overTwoDACs, facts: facts, intent: .restore).get()
        XCTAssertEqual(plan.unavailableDevices, ["other"])
        // The group is also in the routing, where the profile file keeps it.
        var whole = Self.overTwoDACs
        var routing = try XCTUnwrap(whole.routing.value ?? nil)
        routing.outputGroup = whole.group.value ?? nil
        whole.routing = .captured(routing)
        XCTAssertEqual(plan.target, whole)
        // Going back to a setup with no crossover is a restore, not a user change that drops a crossover.
        let back = try SpeakerSetupPlanner.plan(
            from: Self.oneDACActive, to: Self.oneDAC, facts: SpeakerSetupFacts(devices: Self.devices()), intent: .restore).get()
        XCTAssertNil(back.target.routing.value ?? nil)
        XCTAssertEqual(
            SpeakerSetupPlanner.plan(from: Self.oneDACActive, to: Self.oneDAC, facts: SpeakerSetupFacts(devices: Self.devices())),
            .failure(.crossoverLost(speaker: "Left High")))
    }

    // MARK: Each kind of filter is kept

    private static let facts = SpeakerSetupFacts(devices: devices())

    /// The change `edit` makes to the tweeter and woofer of the active pair, as a one-part target.
    private static func editing(_ edit: (inout SpeakerRoutingConfiguration) -> Void) -> SpeakerSetupState {
        var routing = active
        edit(&routing)
        return change { $0.routing = .captured(routing) }
    }

    private static func tweeterIndex(_ routing: SpeakerRoutingConfiguration) -> Int {
        routing.speakers[0].ways.firstIndex { $0.highPass != nil }!
    }

    func testAHighPassReplacedByALowPassOnlyIsRefusedAndNamesTheDriver() {
        let target = Self.editing { routing in
            let t = Self.tweeterIndex(routing)
            routing.speakers[0].ways[t].highPass = nil
            routing.speakers[0].ways[t].lowPass = routing.speakers[0].ways[1 - t].lowPass
        }
        XCTAssertEqual(
            SpeakerSetupPlanner.plan(from: Self.oneDACActive, to: target, facts: Self.facts), .failure(.crossoverLost(speaker: "Left High")))
    }

    func testAnEQHighPassLostIsRefused() {
        var from = Self.active
        let t = Self.tweeterIndex(from)
        from.speakers[0].ways[t].highPass = nil
        from.speakers[0].ways[t].eq = [RoutingEQSection(type: 4, frequencyHz: 2_000, gainDB: 0, q: 0.7071)]
        let target = Self.editing { routing in
            routing.speakers[0].ways[t].highPass = nil
            routing.speakers[0].ways[t].lowPass = routing.speakers[0].ways[1 - t].lowPass
        }
        XCTAssertEqual(
            SpeakerSetupPlanner.plan(from: Self.setup(routing: from), to: target, facts: Self.facts),
            .failure(.crossoverLost(speaker: "Left High")))
    }

    func testAnEQHighPassReplacingACrossoverHighPassIsAccepted() throws {
        let target = Self.editing { routing in
            let t = Self.tweeterIndex(routing)
            routing.speakers[0].ways[t].highPass = nil
            routing.speakers[0].ways[t].eq = [RoutingEQSection(type: 4, frequencyHz: 2_000, gainDB: 0, q: 0.7071)]
        }
        _ = try SpeakerSetupPlanner.plan(from: Self.oneDACActive, to: target, facts: Self.facts).get()
    }

    func testALowPassKeptIsAccepted() throws {
        let target = Self.editing { routing in
            let w = 1 - Self.tweeterIndex(routing)
            routing.speakers[0].ways[w].lowPass?.cornerHz = 1_500
        }
        _ = try SpeakerSetupPlanner.plan(from: Self.oneDACActive, to: target, facts: Self.facts).get()
    }

    func testAFullRangeMatrixEntryOnAnUnownedTweeterOutputIsRefused() {
        let target = Self.editing { routing in
            let t = Self.tweeterIndex(routing)
            let endpoint = routing.speakers[0].ways[t].endpoint
            routing.speakers[0].ways.remove(at: t)
            routing.matrix.append(RoutingMatrixEntry(source: .program(0), output: endpoint))
        }
        XCTAssertEqual(
            SpeakerSetupPlanner.plan(from: Self.oneDACActive, to: target, facts: Self.facts), .failure(.crossoverLost(speaker: "Left High")))
    }

    /// The compiler sums a matrix entry into the lane of the way that owns the output, then applies that way's filters,
    /// so an entry on a high-passed tweeter's output is filtered and accepted.
    func testAMatrixEntryOnAHighPassedWaysOutputIsFilteredWithIt() throws {
        let target = Self.editing { routing in
            let t = Self.tweeterIndex(routing)
            routing.matrix.append(RoutingMatrixEntry(source: .program(1), output: routing.speakers[0].ways[t].endpoint))
        }
        _ = try SpeakerSetupPlanner.plan(from: Self.oneDACActive, to: target, facts: Self.facts).get()
    }

    /// Two ways on one output: the last owns the lane, so a high-passed way written first does not protect a plain second.
    func testTheLastWayOnAnOutputOwnsItsFilters() {
        let target = Self.editing { routing in
            let t = Self.tweeterIndex(routing)
            let plainWay = RoutedWay(name: "Extra", endpoint: routing.speakers[0].ways[t].endpoint)
            routing.speakers[1].ways.append(plainWay)
        }
        XCTAssertEqual(
            SpeakerSetupPlanner.plan(from: Self.oneDACActive, to: target, facts: Self.facts), .failure(.crossoverLost(speaker: "Left High")))
    }

    // MARK: Value

    func testTheValueRoundTripsAndKeepsNotCapturedApartFromNone() throws {
        var state = Self.groupWithSub
        state.stereoAlignment = .notCaptured
        let data = try JSONEncoder().encode(state)
        let back = try JSONDecoder().decode(SpeakerSetupState.self, from: data)
        XCTAssertEqual(back, state)
        XCTAssertFalse(back.stereoAlignment.isCaptured)
        XCTAssertTrue(back.arrangement.isCaptured)
        XCTAssertNil(back.arrangement.value ?? nil, "captured as none")
        XCTAssertNotEqual(back.arrangement, SetupPart<SystemArrangement?>.notCaptured)
    }

    func testAPartMissingFromTheFileDecodesAsNotCaptured() throws {
        let old = #"{"schemaVersion":1,"selectedOutputUID":{"captured":true,"value":"dac"}}"#
        let state = try JSONDecoder().decode(SpeakerSetupState.self, from: Data(old.utf8))
        XCTAssertEqual(state.selectedOutputUID.value ?? nil, "dac")
        XCTAssertFalse(state.routing.isCaptured)
        XCTAssertFalse(state.bass.isCaptured)
    }

    func testANewerVersionIsRefusedNotReadAsOurOwn() {
        let newer = #"{"schemaVersion":\#(SpeakerSetupState.currentSchemaVersion + 1)}"#
        XCTAssertThrowsError(try JSONDecoder().decode(SpeakerSetupState.self, from: Data(newer.utf8)))
        XCTAssertThrowsError(try JSONDecoder().decode(SpeakerSetupState.self, from: Data(#"{"schemaVersion":0}"#.utf8)))
    }

    func testRefusalTextsNameWhatTheyAreAbout() {
        XCTAssertEqual(
            SpeakerSetupRefusal.crossoverLost(speaker: "Left High").errorDescription,
            "Left High would play without its crossover. Change that speaker's wiring first.")
        XCTAssertTrue(SpeakerSetupRefusal.deviceNotConnected("Studio DAC").errorDescription?.contains("Studio DAC") == true)
        XCTAssertTrue(SpeakerSetupRefusal.bassSwitchOff(subLanes: 2).errorDescription?.contains("2 subwoofer outputs") == true)
    }
}
