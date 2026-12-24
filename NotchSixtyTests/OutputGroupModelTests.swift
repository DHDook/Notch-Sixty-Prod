import XCTest
@testable import NotchSixty

/// E39 S1 (`e39.multi-dac`): the output group model, group-of-one decoding of stored arrangements, the compiler's group
/// output, the common-rate resolver and the `OutputSetupDocument`, including the legacy `outputRouting` migration.
/// Pure value logic, except the last tests, which go through the profile controller and the offline engine.
@MainActor
final class OutputGroupModelTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    private func ep(_ uid: String, _ channel: UInt32) -> PhysicalOutputEndpoint {
        PhysicalOutputEndpoint(deviceUID: uid, channelIndex: channel)
    }

    private func member(_ uid: String, _ channels: Int, detected: Int = 0) -> OutputGroupMember {
        OutputGroupMember(deviceUID: uid, detectedChannelCount: detected, channelsInUse: channels)
    }

    private func device(_ uid: String, channels: UInt32 = 2, nominal: Double = 48_000,
                        ranges: [AudioSampleRateRange]? = nil) -> AudioOutputDevice {
        AudioOutputDevice(
            deviceID: 0, uid: uid, name: "Device \(uid)", nominalSampleRate: nominal,
            availableSampleRateRanges: ranges ?? Self.rates.map { AudioSampleRateRange(minimum: $0, maximum: $0) },
            outputChannelCount: channels)
    }

    private func sortedJSON<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    /// Two two-channel DACs: L and R on the leader, a sub on the second device.
    private func twoDeviceSub() -> SystemArrangement {
        SystemArrangement(
            outputs: SystemOutputs(group: OutputGroup(members: [member("A", 2, detected: 2), member("B", 2, detected: 2)],
                                                      leaderUID: "A")),
            layout: .stereo, bass: .dspToSubOutputs, subwooferCount: 1, subOutputs: [ep("B", 0)],
            speakers: [ArrangedSpeaker(role: .frontLeft, feed: .direct(ep("A", 0))),
                       ArrangedSpeaker(role: .frontRight, feed: .direct(ep("A", 1)))],
            realisation: .routing)
    }

    // MARK: Group of one and stored JSON

    func testPreE39ArrangementJSONDecodesAsAGroupOfOneAndRoundTripsByteIdentical() throws {
        // Built from a real value so the test does not depend on how the layout encodes; the outputs object must be
        // exactly the pre-E39 shape.
        var reference = SystemArrangement(outputs: SystemOutputs(deviceUID: "dac-1", detectedChannelCount: 2, channelsInUse: 2))
        reference.speakers = []
        let referenceBytes = try sortedJSON(reference)
        let referenceText = String(decoding: referenceBytes, as: UTF8.self)
        XCTAssertTrue(referenceText.contains(#""outputs":{"channelsInUse":2,"detectedChannelCount":2,"deviceUID":"dac-1"}"#),
                      "a single device keeps the pre-E39 keys and nothing else: \(referenceText)")
        let decoded = try JSONDecoder().decode(SystemArrangement.self, from: referenceBytes)
        XCTAssertTrue(decoded.outputs.group.isSingleDevice)
        XCTAssertEqual(decoded.outputs.group.leaderUID, "dac-1")
        XCTAssertEqual(decoded.outputs.group.members, [member("dac-1", 2, detected: 2)])
        XCTAssertEqual(try sortedJSON(decoded), referenceBytes)

        // The outputs object alone, exactly as E25 wrote it.
        let outputsJSON = Data(#"{"channelsInUse":6,"detectedChannelCount":8,"deviceUID":"hdmi"}"#.utf8)
        let outputs = try JSONDecoder().decode(SystemOutputs.self, from: outputsJSON)
        XCTAssertEqual(outputs.group, OutputGroup(single: member("hdmi", 6, detected: 8)))
        XCTAssertEqual(outputs.deviceUID, "hdmi")
        XCTAssertEqual(outputs.channelsInUse, 6)
        XCTAssertEqual(outputs.detectedChannelCount, 8)
        XCTAssertEqual(try sortedJSON(outputs), outputsJSON)
    }

    func testGroupJSONRoundTripsAndKeepsTheLeaderReadableByOlderBuilds() throws {
        let arrangement = twoDeviceSub()
        let data = try sortedJSON(arrangement)
        let decoded = try JSONDecoder().decode(SystemArrangement.self, from: data)
        XCTAssertEqual(decoded, arrangement)
        XCTAssertEqual(try sortedJSON(decoded), data)
        // An older build reads only the leader's three keys.
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let outputs = try XCTUnwrap(object["outputs"] as? [String: Any])
        XCTAssertEqual(outputs["deviceUID"] as? String, "A")
        XCTAssertEqual(outputs["channelsInUse"] as? Int, 2)
        XCTAssertEqual((outputs["members"] as? [Any])?.count, 2)
    }

    func testLeaderAccessorsEditTheLeaderOnly() {
        var outputs = SystemOutputs(group: OutputGroup(members: [member("A", 2), member("B", 4)], leaderUID: "B"))
        XCTAssertEqual(outputs.deviceUID, "B")
        XCTAssertEqual(outputs.channelsInUse, 4)
        outputs.channelsInUse = 3
        outputs.deviceUID = "C"
        XCTAssertEqual(outputs.group.members, [member("A", 2), member("C", 3)])
        XCTAssertEqual(outputs.group.leaderUID, "C")
        XCTAssertEqual(outputs.group.orderedForTransport.map(\.deviceUID), ["C", "A"])
        XCTAssertEqual(outputs.group.totalChannelsInUse, 5)
    }

    func testPlaybackSystemStatesRoundTripUnchanged() throws {
        let single = PlaybackSystemState(
            associatedOutputUID: "dac-1",
            systemArrangement: SystemArrangement(
                outputs: SystemOutputs(deviceUID: "dac-1", detectedChannelCount: 2, channelsInUse: 2),
                speakers: [ArrangedSpeaker(role: .frontLeft, feed: .direct(ep("dac-1", 0))),
                           ArrangedSpeaker(role: .frontRight, feed: .direct(ep("dac-1", 1)))]))
        let legacy = legacyState(mode: .mainsSub)
        let e8 = PlaybackSystemState(
            associatedOutputUID: "A",
            speakerRouting: SpeakerRoutingTemplate.twoWay.build(
                mains: [.init(lane: 0, name: "Left", endpoints: [ep("A", 0), ep("B", 0)]),
                        .init(lane: 1, name: "Right", endpoints: [ep("A", 1), ep("B", 1)])],
                crossoverHz: [2_000]))
        for state in [single, legacy, e8] {
            let data = try sortedJSON(state)
            let decoded = try JSONDecoder().decode(PlaybackSystemState.self, from: data)
            XCTAssertEqual(decoded, state)
            XCTAssertEqual(try sortedJSON(decoded), data)
            // Building the document never changes the stored state.
            XCTAssertNotNil(OutputSetupDocument(state: decoded))
            XCTAssertEqual(try sortedJSON(decoded), data)
        }
    }

    // MARK: Group rules

    func testNinthDeviceIsRefusedByName() throws {
        var group = OutputGroup(single: member("D0", 2))
        for index in 1..<OutputGroup.maxMembers { group = try group.adding(member("D\(index)", 2)) }
        XCTAssertEqual(group.members.count, 8)
        XCTAssertNoThrow(try group.validate())
        XCTAssertThrowsError(try group.adding(member("D8", 2))) { error in
            XCTAssertEqual(error as? OutputGroupIssue, .tooManyDevices(refused: "D8"))
            XCTAssertTrue((error as? OutputGroupIssue)?.errorDescription?.contains("D8") == true)
        }
        var forced = group
        forced.members.append(member("D8", 2))
        XCTAssertThrowsError(try forced.validate()) { XCTAssertEqual($0 as? OutputGroupIssue, .tooManyDevices(refused: "D8")) }
    }

    func testGroupValidation() {
        XCTAssertThrowsError(try OutputGroup(members: [], leaderUID: "A").validate()) {
            XCTAssertEqual($0 as? OutputGroupIssue, .empty)
        }
        XCTAssertThrowsError(try OutputGroup(members: [member("A", 2), member("A", 2)], leaderUID: "A").validate()) {
            XCTAssertEqual($0 as? OutputGroupIssue, .duplicateDevice("A"))
        }
        XCTAssertThrowsError(try OutputGroup(members: [member("A", 2)], leaderUID: "B").validate()) {
            XCTAssertEqual($0 as? OutputGroupIssue, .leaderNotInGroup("B"))
        }
        XCTAssertThrowsError(try OutputGroup(members: [member("A", 3, detected: 2)], leaderUID: "A").validate()) {
            XCTAssertEqual($0 as? OutputGroupIssue, .channelsExceedDevice(deviceUID: "A", inUse: 3, detected: 2))
        }
        XCTAssertThrowsError(try OutputGroup(members: [member(" ", 2)], leaderUID: " ").validate()) {
            XCTAssertEqual($0 as? OutputGroupIssue, .emptyDeviceUID)
        }
        let group = OutputGroup(members: [member("A", 2), member("B", 1)], leaderUID: "A")
        XCTAssertThrowsError(try group.adding(member("B", 2))) { XCTAssertEqual($0 as? OutputGroupIssue, .duplicateDevice("B")) }
        XCTAssertEqual(group.removing("A").leaderUID, "B")
        XCTAssertEqual(group.removing("A").removing("B").members.count, 1, "the last member stays")
        XCTAssertThrowsError(try group.check(ep("B", 1))) {
            XCTAssertEqual($0 as? OutputGroupIssue, .endpointPastChannels(ep("B", 1), channelsInUse: 1))
        }
        XCTAssertThrowsError(try group.check(ep("C", 0))) {
            XCTAssertEqual($0 as? OutputGroupIssue, .endpointOutsideGroup(ep("C", 0)))
        }
    }

    // MARK: Compiler

    func testSingleDeviceArrangementsCompileExactlyAsBefore() throws {
        // A group of one decoded from stored JSON compiles to the same result whether or not groups are allowed.
        let uid = "dac"
        let cases: [SystemArrangement] = [
            SystemArrangement(outputs: SystemOutputs(deviceUID: uid, detectedChannelCount: 2, channelsInUse: 2),
                              speakers: [ArrangedSpeaker(role: .frontLeft, feed: .direct(ep(uid, 0))),
                                         ArrangedSpeaker(role: .frontRight, feed: .direct(ep(uid, 1)))]),
            SystemArrangement(outputs: SystemOutputs(deviceUID: uid, detectedChannelCount: 2, channelsInUse: 2),
                              bass: .dspMonoToMains),
            SystemArrangement(outputs: SystemOutputs(deviceUID: uid, detectedChannelCount: 4, channelsInUse: 3),
                              bass: .dspToSubOutputs, subwooferCount: 1, subOutputs: [ep(uid, 2)],
                              speakers: [ArrangedSpeaker(role: .frontLeft, feed: .direct(ep(uid, 0))),
                                         ArrangedSpeaker(role: .frontRight, feed: .direct(ep(uid, 1)))],
                              realisation: .routing),
            SystemArrangement(outputs: SystemOutputs(deviceUID: uid, detectedChannelCount: 2, channelsInUse: 2),
                              bass: .dspToSubOutputs, subwooferCount: 1),
        ]
        for arrangement in cases {
            let decoded = try JSONDecoder().decode(SystemArrangement.self, from: try sortedJSON(arrangement))
            let off = stableIDs(SystemArrangementCompiler.compile(decoded))
            let on = stableIDs(SystemArrangementCompiler.compile(decoded, allowsOutputGroups: true))
            XCTAssertEqual(off, on)
            XCTAssertEqual(off, stableIDs(SystemArrangementCompiler.compile(arrangement)))
        }
        // The 2-channel sub refusal is unchanged on one device.
        XCTAssertEqual(SystemArrangementCompiler.compile(cases[3]), .failure(.subFeedNeedsThirdOutput))
        // The routed single-device live plan, at every rate, is the one-device plan of today.
        let routing = try XCTUnwrap(try SystemArrangementCompiler.compile(cases[2]).get().speakerRouting)
        for rate in Self.rates {
            let plan = try routing.makeLivePlan(
                programLayout: .stereo, availableDevices: [device(uid, channels: 4)], sampleRate: rate,
                selectedOutputUID: uid, bassManagementEnabled: true)
            XCTAssertEqual(plan.orderedDeviceUIDs, [uid])
            XCTAssertEqual(plan.routedOutputPhysicalChannels, [0, 1, 2])
            XCTAssertEqual(plan.routedLaneIsSub, [false, false, true])
        }
    }

    /// Template routings mint fresh speaker and way identifiers on every compile; compare everything else.
    private func stableIDs(
        _ result: Result<CompiledArrangement, ArrangementIssue>
    ) -> Result<CompiledArrangement, ArrangementIssue> {
        result.map { compiled in
            var copy = compiled
            if var routing = copy.speakerRouting {
                for s in routing.speakers.indices {
                    routing.speakers[s].id = UUID(uuid: UUID_NULL)
                    for w in routing.speakers[s].ways.indices { routing.speakers[s].ways[w].id = UUID(uuid: UUID_NULL) }
                }
                copy.speakerRouting = routing
            }
            return copy
        }
    }

    func testMultiDeviceArrangementIsRefusedWithTheFlagOff() {
        XCTAssertEqual(SystemArrangementCompiler.compile(twoDeviceSub()), .failure(.outputGroupsUnavailable))
    }

    func testTwoChannelDACPlusSecondDeviceCarriesASub() throws {
        let compiled = try SystemArrangementCompiler.compile(twoDeviceSub(), allowsOutputGroups: true).get()
        XCTAssertEqual(compiled.session, .routed)
        XCTAssertTrue(compiled.bassManagementEnabled)
        XCTAssertNil(compiled.outputDeviceProfile)
        let routing = try XCTUnwrap(compiled.speakerRouting)
        XCTAssertEqual(routing.outputEndpoints, [ep("A", 0), ep("A", 1), ep("B", 0)])
        XCTAssertEqual(twoDeviceSub().arrangementClass, .a)
        let devices = [device("A"), device("B")]
        for rate in Self.rates {
            let plan = try routing.makeLivePlan(
                programLayout: .stereo, availableDevices: devices, sampleRate: rate,
                selectedOutputUID: "A", bassManagementEnabled: true)
            XCTAssertEqual(plan.orderedDeviceUIDs, ["A", "B"])
            XCTAssertEqual(plan.referenceDeviceUID, "A")
            XCTAssertEqual(plan.routedOutputPhysicalChannels, [0, 1, 2], "the sub lands on B's first channel")
            XCTAssertEqual(plan.routedLaneIsSub, [false, false, true])
            XCTAssertEqual(plan.subwooferCount, 1)
        }
    }

    func testGroupCompileRefusals() {
        var outside = twoDeviceSub()
        outside.subOutputs = [ep("C", 0)]
        XCTAssertEqual(SystemArrangementCompiler.compile(outside, allowsOutputGroups: true),
                       .failure(.outputGroup(.endpointOutsideGroup(ep("C", 0)))))
        var past = twoDeviceSub()
        past.subOutputs = [ep("B", 2)]
        XCTAssertEqual(SystemArrangementCompiler.compile(past, allowsOutputGroups: true),
                       .failure(.outputGroup(.endpointPastChannels(ep("B", 2), channelsInUse: 2))))
        var duplicate = twoDeviceSub()
        duplicate.subOutputs = [ep("A", 1)]
        XCTAssertEqual(SystemArrangementCompiler.compile(duplicate, allowsOutputGroups: true),
                       .failure(.duplicateEndpoint(ep("A", 1))))
        var mono = twoDeviceSub()
        mono.bass = .dspMonoToMains
        mono.subwooferCount = 0
        mono.subOutputs = []
        XCTAssertEqual(SystemArrangementCompiler.compile(mono, allowsOutputGroups: true),
                       .failure(.monoBassNeedsTwoChannels))
        var badLeader = twoDeviceSub()
        badLeader.outputs.group.leaderUID = "Z"
        XCTAssertEqual(SystemArrangementCompiler.compile(badLeader, allowsOutputGroups: true),
                       .failure(.outputGroup(.leaderNotInGroup("Z"))))
    }

    func testEightDeviceGroupCompilesAndRoutesASubOnTheLastDevice() throws {
        var group = OutputGroup(single: member("D0", 2))
        for index in 1..<8 { group = try group.adding(member("D\(index)", 2)) }
        let arrangement = SystemArrangement(
            outputs: SystemOutputs(group: group), layout: .stereo, bass: .dspToSubOutputs, subwooferCount: 1,
            subOutputs: [ep("D7", 1)],
            speakers: [ArrangedSpeaker(role: .frontLeft, feed: .direct(ep("D0", 0))),
                       ArrangedSpeaker(role: .frontRight, feed: .direct(ep("D3", 1)))],
            realisation: .routing)
        let routing = try XCTUnwrap(
            try SystemArrangementCompiler.compile(arrangement, allowsOutputGroups: true).get().speakerRouting)
        let plan = try routing.makeLivePlan(
            programLayout: .stereo, availableDevices: (0..<8).map { device("D\($0)") }, sampleRate: 96_000,
            selectedOutputUID: "D0", bassManagementEnabled: true)
        XCTAssertEqual(plan.orderedDeviceUIDs, ["D0", "D3", "D7"])
        XCTAssertEqual(plan.routedOutputPhysicalChannels, [0, 3, 5])
    }

    // MARK: Common rate

    func testResolverAtTheEightRatesWithDiscreteLists() {
        for rate in Self.rates {
            let a = OutputGroupRateCandidate(device("A", nominal: rate))
            let b = OutputGroupRateCandidate(device("B", nominal: 44_100))
            XCTAssertEqual(OutputGroupRateResolver.resolve(members: [a, b], leaderCurrentRate: rate), .success(rate),
                           "the leader's current rate is kept when every member has it")
            // B runs only this rate: the group moves to it.
            let onlyThis = OutputGroupRateCandidate(
                deviceUID: "B", name: "B", availableSampleRateRanges: [AudioSampleRateRange(minimum: rate, maximum: rate)])
            XCTAssertEqual(OutputGroupRateResolver.resolve(members: [a, onlyThis], leaderCurrentRate: 22_050),
                           .success(rate))
        }
    }

    func testResolverWithRanges() {
        let continuous = OutputGroupRateCandidate(
            deviceUID: "A", name: "Range DAC", availableSampleRateRanges: [AudioSampleRateRange(minimum: 8_000, maximum: 384_000)])
        let upTo192 = OutputGroupRateCandidate(
            deviceUID: "B", name: "B", availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 192_000)])
        XCTAssertEqual(OutputGroupRateResolver.commonRates([continuous, upTo192]),
                       [44_100, 48_000, 64_000, 88_200, 96_000, 128_000, 176_400, 192_000])
        // Leader at 384 kHz is not common: highest common not above the source rate.
        XCTAssertEqual(OutputGroupRateResolver.resolve(members: [continuous, upTo192], leaderCurrentRate: 384_000,
                                                       sourceRate: 96_000), .success(96_000))
        XCTAssertEqual(OutputGroupRateResolver.resolve(members: [continuous, upTo192], leaderCurrentRate: 384_000,
                                                       sourceRate: 90_000), .success(88_200))
        // No source rate: the highest common rate.
        XCTAssertEqual(OutputGroupRateResolver.resolve(members: [continuous, upTo192], leaderCurrentRate: 384_000),
                       .success(192_000))
        // Every common rate above the source: the lowest of them.
        XCTAssertEqual(OutputGroupRateResolver.resolve(members: [continuous, upTo192], leaderCurrentRate: 0,
                                                       sourceRate: 32_000), .success(44_100))
        // A non-standard edge of one range inside the other counts.
        let odd = OutputGroupRateCandidate(
            deviceUID: "C", name: "C", availableSampleRateRanges: [AudioSampleRateRange(minimum: 50_000, maximum: 50_000)])
        XCTAssertEqual(OutputGroupRateResolver.commonRates([continuous, odd]), [50_000])
    }

    func testResolverRefusesWithNoCommonRateNamingEveryDevice() {
        let low = OutputGroupRateCandidate(
            deviceUID: "A", name: "Desk DAC",
            availableSampleRateRanges: [44_100, 48_000].map { AudioSampleRateRange(minimum: $0, maximum: $0) })
        let high = OutputGroupRateCandidate(
            deviceUID: "B", name: "Sub DAC",
            availableSampleRateRanges: [88_200, 96_000, 352_800, 384_000].map { AudioSampleRateRange(minimum: $0, maximum: $0) })
        let result = OutputGroupRateResolver.resolve(members: [low, high], leaderCurrentRate: 48_000)
        XCTAssertEqual(result, .failure(.noCommonRate(["Desk DAC (44.1, 48 kHz)", "Sub DAC (88.2, 96, 352.8, 384 kHz)"])))
        guard case .failure(let issue) = result else { return XCTFail() }
        XCTAssertTrue(issue.errorDescription?.contains("does not resample") == true)
    }

    func testResolverFromGroupAndDevices() {
        let group = OutputGroup(members: [member("A", 2), member("B", 2)], leaderUID: "B")
        let devices = [device("A", nominal: 96_000), device("B", nominal: 176_400)]
        XCTAssertEqual(OutputGroupRateResolver.resolve(group: group, devices: devices), .success(176_400))
        XCTAssertEqual(OutputGroupRateResolver.resolve(group: group, devices: [devices[0]]),
                       .failure(.deviceUnavailable("B")))
    }

    // MARK: Document and legacy migration

    private func legacyState(mode: SpeakerCrossoverMode) -> PlaybackSystemState {
        let buses: [SpeakerOutputBus]
        switch mode {
        case .mainsSub: buses = [.leftHigh, .rightHigh, .subMono]
        case .biAmp: buses = [.leftLow, .rightLow, .leftHigh, .rightHigh]
        case .triAmp: buses = [.leftLow, .rightLow, .leftMid, .rightMid, .leftHigh, .rightHigh]
        }
        // Mains on "A"; the sub (mains + sub) or the high ways (bi-amp, tri-amp) on "B". The legacy reference is "B".
        var next: [String: UInt32] = [:]
        let routes = buses.enumerated().map { index, bus -> SpeakerOutputRoute in
            let onB = bus == .subMono || (mode != .mainsSub && (bus == .leftHigh || bus == .rightHigh))
            let uid = onB ? "B" : "A"
            let channel = next[uid, default: 0]
            next[uid] = channel + 1
            return SpeakerOutputRoute(
                id: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", index + 1))!,
                name: bus.displayName, bus: bus, destination: ep(uid, channel))
        }
        var bass = BassManagementConfiguration()
        bass.enabled = true
        bass.physicalOutputMode = mode
        bass.frequencyHz = mode == .mainsSub ? 80 : 400
        bass.upperFrequencyHz = mode == .triAmp ? 3_000 : nil
        bass.subGainDB = -2
        let drivers = SpeakerDriverProcessingConfiguration(
            buses: buses.enumerated().filter { $0.element != .subMono }.map { index, bus in
                SpeakerDriverBusProcessingConfiguration(
                    bus: bus, enabled: true, eqBands: [EQBand(type: .peaking, frequencyHz: 1_000, gainDB: 2, q: 1)],
                    trimDB: -1, polarityInverted: false, delayMilliseconds: 0.25 * Double(index + 1),
                    limiterEnabled: true, limiterThresholdDBFS: -3 - Double(index))
            })
        return PlaybackSystemState(
            associatedOutputUID: "A", bassManagement: bass,
            outputRouting: MultiOutputRoutingConfiguration(enabled: true, routes: routes, referenceDeviceUID: "B"),
            speakerDriverProcessing: drivers)
    }

    func testLegacyRoutingMigratesIntoGroupPlusRoutingKeepingEveryWaySubDelayAndLimiter() throws {
        for mode in SpeakerCrossoverMode.allCases {
            let state = legacyState(mode: mode)
            let routes = try XCTUnwrap(state.outputRouting).enabledRoutes
            let document = try XCTUnwrap(OutputSetupDocument(state: state))
            let routing = try XCTUnwrap(document.routing, "\(mode)")
            XCTAssertEqual(document.groupSource, .routing)
            XCTAssertNil(document.arrangement)
            XCTAssertNil(document.issue)
            // Same routing E8's load migration writes: nothing is lost or invented here.
            XCTAssertEqual(routing, state.migratingSpeakerRouting(enabled: true).speakerRouting)
            let ways = routing.speakers.flatMap(\.ways)
            XCTAssertEqual(ways.count, routes.count, "every route becomes a way (\(mode))")
            for route in routes {
                let way = try XCTUnwrap(ways.first { $0.id == route.id }, "\(route.bus) in \(mode)")
                XCTAssertEqual(way.endpoint, route.destination)
                if route.bus == .subMono {
                    XCTAssertEqual(way.role, .subwoofer)
                    XCTAssertNotNil(way.lowPass)
                    continue
                }
                let driver = try XCTUnwrap(state.speakerDriverProcessing?.configuration(for: route.bus))
                XCTAssertEqual(way.delayMilliseconds, driver.delayMilliseconds)
                XCTAssertEqual(way.limiter?.ceilingDB, driver.limiterThresholdDBFS)
            }
            XCTAssertEqual(mode == .mainsSub, routing.speakers.contains { $0.ways.contains { $0.role == .subwoofer } })
            // Both devices are in the group; the selected output (the transport's reference) leads.
            XCTAssertEqual(Set(document.group.deviceUIDs), ["A", "B"])
            XCTAssertEqual(document.group.leaderUID, "A")
            // The legacy field is untouched when the document is written back.
            let written = document.apply(to: state)
            XCTAssertEqual(written.outputRouting, state.outputRouting)
            XCTAssertEqual(written.speakerRouting, routing)
            XCTAssertNil(written.systemArrangement)
        }
    }

    func testLegacyLeaderFallsBackToTheReferenceDevice() throws {
        var state = legacyState(mode: .mainsSub)
        state.associatedOutputUID = "not-wired"
        XCTAssertEqual(try XCTUnwrap(OutputSetupDocument(state: state)).group.leaderUID, "B")
        state.associatedOutputUID = nil
        XCTAssertEqual(try XCTUnwrap(OutputSetupDocument(state: state)).group.leaderUID, "B")
    }

    func testE8RoutingDocumentDerivesTheGroupFromTheWiring() throws {
        let routing = try XCTUnwrap(SpeakerRoutingTemplate.twoWay.build(
            mains: [.init(lane: 0, name: "Left", endpoints: [ep("A", 0), ep("B", 2)]),
                    .init(lane: 1, name: "Right", endpoints: [ep("A", 1), ep("B", 3)])],
            crossoverHz: [2_000]))
        let state = PlaybackSystemState(associatedOutputUID: "A", speakerRouting: routing)
        let document = try XCTUnwrap(OutputSetupDocument(state: state))
        XCTAssertEqual(document.group, OutputGroup(members: [member("A", 2), member("B", 4)], leaderUID: "A"))
        XCTAssertEqual(document.routing, routing)
        let detected = document.withDetectedChannels(from: [device("A", channels: 2), device("B", channels: 8)])
        XCTAssertEqual(detected.group.members.map(\.detectedChannelCount), [2, 8])
        XCTAssertNil(detected.issue)
        // A disabled routing drives nothing, so only the selected output remains.
        var off = routing
        off.enabled = false
        let idle = try XCTUnwrap(OutputSetupDocument(state: PlaybackSystemState(associatedOutputUID: "A", speakerRouting: off)))
        XCTAssertEqual(idle.groupSource, .selectedOutput)
        XCTAssertEqual(idle.group.deviceUIDs, ["A"])
        XCTAssertNil(OutputSetupDocument(state: PlaybackSystemState()))
    }

    func testArrangementDocumentStoresTheGroupInTheArrangement() throws {
        let arrangement = twoDeviceSub()
        let compiled = try SystemArrangementCompiler.compile(arrangement, allowsOutputGroups: true).get()
        let state = PlaybackSystemState(associatedOutputUID: "A", speakerRouting: compiled.speakerRouting,
                                        systemArrangement: arrangement)
        var document = try XCTUnwrap(OutputSetupDocument(state: state))
        XCTAssertEqual(document.groupSource, .arrangement)
        XCTAssertEqual(document.group, arrangement.outputs.group)
        XCTAssertNil(document.issue)
        document.group.leaderUID = "B"
        let written = document.apply(to: state)
        XCTAssertEqual(written.systemArrangement?.outputs.group.leaderUID, "B")
        XCTAssertEqual(written.systemArrangement?.outputs.deviceUID, "B")
        // An E8 edit that wired a third device joins it to the group; existing members keep their channel counts.
        var wider = compiled.speakerRouting!
        wider.speakers[0].ways[0].endpoint = ep("C", 0)
        let merged = try XCTUnwrap(OutputSetupDocument(state: PlaybackSystemState(
            associatedOutputUID: "A", speakerRouting: wider, systemArrangement: arrangement)))
        XCTAssertEqual(merged.group.deviceUIDs, ["A", "B", "C"])
        XCTAssertEqual(merged.group.member("A")?.channelsInUse, 2)
        // A wired channel past a member's count is reported, not silently widened.
        var past = compiled.speakerRouting!
        past.speakers[0].ways[0].endpoint = ep("A", 3)
        let reported = try XCTUnwrap(OutputSetupDocument(state: PlaybackSystemState(
            associatedOutputUID: "A", speakerRouting: past, systemArrangement: arrangement)))
        XCTAssertEqual(reported.issue, .endpointPastChannels(ep("A", 3), channelsInUse: 2))
    }

    // MARK: Profile controller

    func testControllerOffersNoDocumentAndRefusesWritesWithTheFlagOff() throws {
        let rig = try OfflineSetupRig(rate: 48_000)
        defer { rig.tearDown() }
        XCTAssertNil(rig.profiles.selectedOutputSetupDocument(groupsEnabled: false))
        let document = OutputSetupDocument(group: OutputGroup(single: member("A", 2)), arrangement: nil, routing: nil,
                                           groupSource: .selectedOutput)
        XCTAssertThrowsError(try rig.profiles.replaceSelectedOutputSetupDocument(document, groupsEnabled: false)) {
            XCTAssertEqual($0 as? OutputSetupDocumentError, .unavailable)
        }
    }

    /// The write without the flag; with it the devices must be connected (`E39SetupChangePagesTests`).
    func testControllerWritesTheArrangementGroupAndTheRoutingAndReadsThemBack() throws {
        let flags = FeatureFlags()
        flags.setEnabled(false, for: .multiDAC)
        defer { flags.resetOverrides() }
        let rig = try OfflineSetupRig(rate: 48_000)
        defer { rig.tearDown() }
        let arrangement = twoDeviceSub()
        let routing = try SystemArrangementCompiler.compile(arrangement, allowsOutputGroups: true).get().speakerRouting
        let document = OutputSetupDocument(group: arrangement.outputs.group, arrangement: arrangement, routing: routing,
                                           groupSource: .arrangement)
        // The routing reads a sub lane, so the engine needs bass management on first (S4's apply path sets it).
        var bass = rig.engine.bassManagementConfiguration
        bass.enabled = true
        try rig.profiles.replaceSelectedSystemBassManagement(bass)
        try rig.profiles.replaceSelectedOutputSetupDocument(document, groupsEnabled: true)
        XCTAssertEqual(rig.profiles.selectedSystemProfile?.state.systemArrangement, arrangement)
        XCTAssertEqual(rig.engine.speakerRoutingConfiguration, routing)
        let read = try XCTUnwrap(rig.profiles.selectedOutputSetupDocument(groupsEnabled: true))
        XCTAssertEqual(read.group, arrangement.outputs.group)
        XCTAssertEqual(read.routing, routing)
        XCTAssertEqual(read.arrangement, arrangement)

        // An invalid document changes nothing.
        var bad = document
        bad.group.leaderUID = "Z"
        XCTAssertThrowsError(try rig.profiles.replaceSelectedOutputSetupDocument(bad, groupsEnabled: true)) {
            XCTAssertEqual($0 as? OutputSetupDocumentError, .invalid(.leaderNotInGroup("Z")))
        }
        XCTAssertEqual(rig.profiles.selectedSystemProfile?.state.systemArrangement, arrangement)
        XCTAssertEqual(rig.engine.speakerRoutingConfiguration, routing)

        // With neither an arrangement nor a routing the leader stays the selected output (E39 S2 G1: a routing stores
        // its own group).
        let routingOnly = OutputSetupDocument(
            group: OutputGroup(members: [member("A", 2), member("B", 1)], leaderUID: "B"), arrangement: nil,
            routing: nil, groupSource: .selectedOutput)
        if rig.engine.routeConfiguration.selectedOutputUID != "B" {
            XCTAssertThrowsError(try rig.profiles.replaceSelectedOutputSetupDocument(routingOnly, groupsEnabled: true)) {
                XCTAssertEqual($0 as? OutputSetupDocumentError, .leaderNeedsSelectedOutput("B"))
            }
        }
    }
}
