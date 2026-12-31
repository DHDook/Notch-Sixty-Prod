import AppKit
import XCTest
@testable import NotchSixty

/// E39 S2 (`e39.multi-dac`): the Output Routing page's Devices and Speakers parts. Page-model edits land in the shared
/// document, the speaker type drives ways, crossover and protection defaults, G1 stores a routing-only system's group, and
/// the page fits 1,280 x 800 and 1,920 x 1,000 without a control past the page width.
@MainActor
final class OutputRoutingPageTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    private func device(_ uid: String, channels: UInt32 = 2, domain: UInt32 = 0, rates: [Double]? = nil) -> AudioOutputDevice {
        AudioOutputDevice(
            deviceID: 0, uid: uid, name: "Device \(uid)", nominalSampleRate: 48_000,
            availableSampleRateRanges: (rates ?? Self.rates).map { AudioSampleRateRange(minimum: $0, maximum: $0) },
            outputChannelCount: channels, clockDomain: domain)
    }

    private func member(_ uid: String, _ inUse: Int, detected: Int = 0) -> OutputGroupMember {
        OutputGroupMember(deviceUID: uid, detectedChannelCount: detected, channelsInUse: inUse)
    }

    /// A model over an in-memory document (no engine): `store` keeps what was written.
    private final class Store {
        var document: OutputSetupDocument?
        var refusal: Error?
        init(_ document: OutputSetupDocument?) { self.document = document }
    }

    private func routingOnlyDocument(selected: String = "A") -> OutputSetupDocument {
        OutputSetupDocument(
            group: OutputGroup(single: member(selected, 2)), arrangement: nil, routing: nil, groupSource: .selectedOutput)
    }

    private func makeModel(_ store: Store, devices: [AudioOutputDevice]) -> OutputRoutingPageModel {
        let model = OutputRoutingPageModel(
            load: { store.document },
            store: { document in
                if let refusal = store.refusal { throw refusal }
                store.document = document
            })
        model.reload(devices: devices)
        return model
    }

    // MARK: Speaker types

    func testEachSpeakerTypeSetsWaysCrossoverAndProtectionDefaults() throws {
        let free = (0..<4).map { PhysicalOutputEndpoint(deviceUID: "A", channelIndex: UInt32($0)) }
        for type in OutputSpeakerType.allCases {
            let position: OutputSpeakerPosition = type == .subwoofer ? .sub : .left
            let speaker = try OutputSpeakerBuilder.make(
                type: type, position: position, name: nil, endpoints: Array(free.prefix(type.wayCount)))
            XCTAssertEqual(speaker.ways.count, type.wayCount, "\(type)")
            XCTAssertEqual(OutputSpeakerType.of(speaker), type)
            XCTAssertEqual(OutputSpeakerPosition.of(speaker), position)
            XCTAssertEqual(speaker.ways.map(\.endpoint), Array(free.prefix(type.wayCount)))
            for way in speaker.ways {
                let role = try XCTUnwrap(way.role)
                XCTAssertEqual(way.limiter?.ceilingDB, role.defaultLimiterCeilingDB, "\(type) \(way.name)")
            }
            if let template = type.template {
                // Corners start from E8's template defaults: the low way has no high-pass, the top no low-pass.
                XCTAssertEqual(speaker.ways.compactMap { $0.lowPass?.cornerHz }, Array(template.defaultCrossoverHz))
            }
        }
        let tweeter = try OutputSpeakerBuilder.make(type: .twoWay, position: .right, name: "R", endpoints: Array(free.prefix(2)))
        XCTAssertEqual(tweeter.ways[1].role, .tweeter)
        XCTAssertEqual(tweeter.source, .program(1))
        XCTAssertThrowsError(try OutputSpeakerBuilder.make(type: .subwoofer, position: .left, name: nil, endpoints: [free[0]]))
        XCTAssertThrowsError(try OutputSpeakerBuilder.make(type: .fullRange, position: .sub, name: nil, endpoints: [free[0]]))
    }

    // MARK: Model edits land in the shared document

    func testDeviceEditsLandInTheSharedDocumentAndLeaderIsStoredForARoutingOnlySystem() {
        let store = Store(routingOnlyDocument())
        let devices = [device("A"), device("B", channels: 4)]
        let model = makeModel(store, devices: devices)
        model.addSpeaker(type: .fullRange, position: .left)
        XCTAssertNil(model.errorText)
        XCTAssertEqual(store.document?.routing?.speakers.count, 1)
        XCTAssertEqual(store.document?.routing?.enabled, true)

        model.addDevice("B")
        XCTAssertEqual(store.document?.group.deviceUIDs, ["A", "B"])
        XCTAssertEqual(store.document?.group.member("B")?.channelsInUse, 4)
        model.setLeader("B")
        XCTAssertEqual(store.document?.group.leaderUID, "B")
        XCTAssertEqual(model.deviceRows.first { $0.uid == "B" }?.isLeader, true)

        model.setChannelsInUse("B", 3)
        XCTAssertEqual(store.document?.group.member("B")?.channelsInUse, 3)
        model.removeDevice("B")
        XCTAssertEqual(store.document?.group.deviceUIDs, ["A"])
        XCTAssertEqual(store.document?.group.leaderUID, "A", "removing the leader hands leadership on")
        // The last device cannot be removed.
        model.removeDevice("A")
        XCTAssertNotNil(model.errorText)
        XCTAssertEqual(store.document?.group.deviceUIDs, ["A"])
    }

    func testNinthDeviceRefusedByNameAndWiredDeviceCannotBeRemoved() {
        let uids = (0..<9).map { "D\($0)" }
        let store = Store(OutputSetupDocument(
            group: OutputGroup(members: uids.prefix(8).map { member($0, 2) }, leaderUID: "D0"),
            arrangement: nil, routing: nil, groupSource: .selectedOutput))
        let model = makeModel(store, devices: uids.map { device($0) })
        model.addDevice("D8")
        XCTAssertEqual(model.errorText, OutputGroupIssue.tooManyDevices(refused: "D8").errorDescription)
        XCTAssertEqual(store.document?.group.members.count, 8)

        model.addSpeaker(type: .twoWay, position: .left)
        let wired = store.document?.routing?.speakers[0].ways.map(\.endpoint.deviceUID) ?? []
        XCTAssertEqual(Set(wired), ["D0"])
        // Wire a second speaker onto D1 by filling D0, then try to remove D1.
        model.addSpeaker(type: .twoWay, position: .right)
        model.addSpeaker(type: .fullRange, position: .center)
        XCTAssertNil(model.errorText)
        let onD1 = store.document?.routing?.speakers.flatMap(\.ways).contains { $0.endpoint.deviceUID == "D1" } ?? false
        XCTAssertTrue(onD1)
        model.removeDevice("D1")
        XCTAssertNotNil(model.errorText, "a device with a wired way cannot leave the output")
        XCTAssertNotNil(store.document?.group.member("D1"))
    }

    /// Moving a speaker is not naming its driver: the virtual-driver rule must give the same answer afterwards.
    func testMovingASpeakerKeepsItsDriverTypeAndFilters() throws {
        var document = routingOnlyDocument()
        let highPass = CrossoverCore.FilterSpec(family: .linkwitzRiley, order: 4, cornerHz: 3_000)
        document.routing = SpeakerRoutingConfiguration(speakers: [RoutedSpeaker(
            name: "Left", source: .program(0),
            ways: [RoutedWay(name: "Left", endpoint: PhysicalOutputEndpoint(deviceUID: "A", channelIndex: 0), highPass: highPass)])])
        let store = Store(document)
        let model = makeModel(store, devices: [device("A", channels: 2)])
        let before = try XCTUnwrap(store.document?.routing)
        XCTAssertEqual(ActiveSpeakerFailsafe.separateDriverKinds(before), ["A": .unconfirmed])
        model.changeSpeaker(before.speakers[0].id, type: .fullRange, position: .center)
        XCTAssertNil(model.errorText)
        let after = try XCTUnwrap(store.document?.routing)
        XCTAssertEqual(after.speakers[0].source, .program(2))
        XCTAssertEqual(after.speakers[0].ways, before.speakers[0].ways)
        XCTAssertEqual(ActiveSpeakerFailsafe.separateDriverKinds(after), ["A": .unconfirmed])
    }

    func testSpeakerAddChangeRenameRemoveAndRules() {
        let store = Store(routingOnlyDocument())
        let model = makeModel(store, devices: [device("A", channels: 8)])
        model.setChannelsInUse("A", 8)
        model.addSpeaker(type: .twoWay, position: .left, name: "Main L")
        model.addSpeaker(type: .fullRange, position: .left)
        XCTAssertEqual(model.errorText, OutputSpeakerBuildError.positionTaken(.left).errorDescription)
        model.addSpeaker(type: .subwoofer, position: .sub)
        XCTAssertEqual(model.speakerRows.map(\.type), [.twoWay, .subwoofer])
        XCTAssertEqual(model.speakerRows.map(\.position), [.left, .sub])
        model.addSpeaker(type: .fourWay, position: .right)
        XCTAssertNil(model.errorText)
        // Seven of eight channels used: a 3-way does not fit.
        model.addSpeaker(type: .threeWay, position: .center)
        XCTAssertEqual(model.errorText, OutputSpeakerBuildError.noFreeOutputs(needed: 3, free: 1).errorDescription)

        let left = model.speakerRows[0].id
        model.changeSpeaker(left, type: .threeWay, position: .left)
        XCTAssertNil(model.errorText)
        XCTAssertEqual(model.speakerRows[0].wayCount, 3)
        XCTAssertEqual(model.speakerRows[0].name, "Main L")
        model.renameSpeaker(left, to: "Front left")
        XCTAssertEqual(model.speakerRows[0].name, "Front left")
        model.removeSpeaker(left)
        XCTAssertEqual(model.speakerRows.count, 2)
        model.removeSpeaker(model.speakerRows[0].id)
        model.removeSpeaker(model.speakerRows[0].id)
        XCTAssertEqual(store.document?.routing?.enabled, false, "an empty routing drives nothing")
    }

    func testSubCapAndStoreRefusalLeavesDocumentUnchanged() {
        let store = Store(routingOnlyDocument())
        let model = makeModel(store, devices: [device("A", channels: 16)])
        model.setChannelsInUse("A", 16)
        for _ in 0..<OutputSpeakerBuilder.maxSubs { model.addSpeaker(type: .subwoofer, position: .sub) }
        XCTAssertNil(model.errorText)
        XCTAssertEqual(Set(store.document?.routing?.speakers.map(\.source.index) ?? []), Set(0..<8))
        model.addSpeaker(type: .subwoofer, position: .sub)
        XCTAssertEqual(model.errorText, OutputSpeakerBuildError.tooManySubs.errorDescription)
        let before = store.document
        store.refusal = OutputSetupDocumentError.unavailable
        model.removeSpeaker(model.speakerRows[0].id)
        XCTAssertNotNil(model.errorText)
        XCTAssertEqual(store.document, before)
        XCTAssertEqual(model.speakerRows.count, 8, "the model re-reads the stored document after a refusal")
    }

    func testArrangementSystemsShareTheirSpeakersWithFullSetup() {
        let arrangement = SystemArrangement(outputs: SystemOutputs(deviceUID: "A", detectedChannelCount: 2, channelsInUse: 2))
        let store = Store(OutputSetupDocument(
            group: arrangement.outputs.group, arrangement: arrangement, routing: nil, groupSource: .arrangement))
        let model = makeModel(store, devices: [device("A"), device("B")])
        // E39 S4 (G6): one speaker list. Only subwoofers are added here; the mains follow the Full setup layout.
        XCTAssertTrue(model.canEditSpeakers)
        model.addSpeaker(type: .fullRange, position: .left)
        XCTAssertNil(store.document?.routing)
        XCTAssertNotNil(model.errorText)
        // Devices still edit the arrangement's group.
        model.addDevice("B")
        XCTAssertEqual(store.document?.group.deviceUIDs, ["A", "B"])
    }

    // MARK: Devices part: clocks, rates, columns

    func testClockTextRateWarningAndNotRunningColumns() {
        let store = Store(OutputSetupDocument(
            group: OutputGroup(members: [member("A", 2), member("B", 2), member("C", 2)], leaderUID: "A"),
            arrangement: nil, routing: nil, groupSource: .selectedOutput))
        let model = makeModel(store, devices: [
            device("A", domain: 7), device("B", domain: 7), device("C", domain: 9, rates: [44_100, 48_000]),
        ])
        let rows = Dictionary(uniqueKeysWithValues: model.deviceRows.map { ($0.uid, $0) })
        XCTAssertEqual(rows["A"]?.clockText, "Clock leader")
        XCTAssertEqual(rows["B"]?.clockText, "Shares the leader's clock")
        XCTAssertEqual(rows["C"]?.clockText, "Own clock (follows the leader)")
        XCTAssertFalse(model.allShareLeaderClock)
        XCTAssertNil(model.rateWarning, "44.1 and 48 kHz are common")
        for row in rows.values where row.inGroup {
            XCTAssertEqual(row.driftText, OutputRoutingPageModel.notRunningText)
            XCTAssertEqual(row.delayText, OutputRoutingPageModel.notRunningText)
        }

        // A device with no domain never counts as shared; a device with no common rate warns by name.
        model.reload(devices: [device("A", domain: 0), device("B", domain: 0), device("C", rates: [32_000])])
        XCTAssertEqual(model.deviceRows.first { $0.uid == "B" }?.clockText, "Own clock (follows the leader)")
        XCTAssertTrue(model.rateWarning?.contains("Device C") ?? false, "\(String(describing: model.rateWarning))")
        model.reload(devices: [device("A", domain: 5), device("B", domain: 5), device("C", domain: 5)])
        XCTAssertTrue(model.allShareLeaderClock)
        XCTAssertEqual(model.deviceRows.first { $0.uid == "A" }?.ratesText, "44.1, 48, 88.2, 96, 176.4, 192, 352.8, 384 kHz")
    }

    func testDevicesNotInTheGroupAreOfferedAndDisconnectedMembersShown() {
        let store = Store(routingOnlyDocument())
        let model = makeModel(store, devices: [device("B")])
        let rows = model.deviceRows
        XCTAssertEqual(rows.map(\.uid), ["A", "B"])
        XCTAssertEqual(rows[0].connected, false)
        XCTAssertEqual(rows[1].inGroup, false)
    }

    // MARK: G1: the group of a routing-only system is stored

    func testRoutingOnlyGroupWithAnotherLeaderRoundTripsThroughApplyAndDecode() throws {
        let routing = try XCTUnwrap(SpeakerRoutingTemplate.mainsPlusSub.build(mains: [
            .init(lane: 0, name: "L", endpoints: [PhysicalOutputEndpoint(deviceUID: "A", channelIndex: 0)]),
            .init(lane: 1, name: "R", endpoints: [PhysicalOutputEndpoint(deviceUID: "A", channelIndex: 1)]),
        ]))
        var state = PlaybackSystemState()
        state.associatedOutputUID = "A"
        state.speakerRouting = routing
        var document = try XCTUnwrap(OutputSetupDocument(state: state))
        XCTAssertEqual(document.groupSource, .routing)
        XCTAssertEqual(document.group.leaderUID, "A")
        // Implied group: nothing extra is stored.
        XCTAssertNil(document.apply(to: state).speakerRouting?.outputGroup)
        XCTAssertEqual(document.apply(to: state).speakerRouting, routing)

        document.group = OutputGroup(members: [member("A", 2), member("B", 2)], leaderUID: "B")
        let written = document.apply(to: state)
        XCTAssertEqual(written.speakerRouting?.outputGroup?.leaderUID, "B")
        let data = try JSONEncoder().encode(written)
        let decoded = try JSONDecoder().decode(PlaybackSystemState.self, from: data)
        let reread = try XCTUnwrap(OutputSetupDocument(state: decoded))
        XCTAssertEqual(reread.group.leaderUID, "B")
        XCTAssertEqual(reread.group.deviceUIDs, ["A", "B"])
        // A routing saved before E39 decodes with no stored group.
        let old = try JSONDecoder().decode(SpeakerRoutingConfiguration.self, from: JSONEncoder().encode(routing))
        XCTAssertNil(old.outputGroup)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(routing), as: UTF8.self).contains("outputGroup"))
    }

    /// The write without the flag; with it the devices must be connected (`E39SetupChangePagesTests`).
    func testControllerAcceptsALeaderChangeForARoutingOnlySystem() throws {
        let flags = FeatureFlags()
        flags.setEnabled(false, for: .multiDAC)
        defer { flags.resetOverrides() }
        let rig = try OfflineSetupRig(rate: 48_000)
        defer { rig.tearDown() }
        let selected = OfflineSetupRig.outputUID
        let routing = try XCTUnwrap(SpeakerRoutingTemplate.mainsPlusSub.build(mains: [
            .init(lane: 0, name: "L", endpoints: [PhysicalOutputEndpoint(deviceUID: selected, channelIndex: 0)]),
            .init(lane: 1, name: "R", endpoints: [PhysicalOutputEndpoint(deviceUID: selected, channelIndex: 1)]),
        ]))
        let document = OutputSetupDocument(
            group: OutputGroup(members: [member(selected, 2), member("other", 2)], leaderUID: "other"),
            arrangement: nil, routing: routing, groupSource: .routing)
        try rig.profiles.replaceSelectedOutputSetupDocument(document, groupsEnabled: true)
        let read = try XCTUnwrap(rig.profiles.selectedOutputSetupDocument(groupsEnabled: true))
        XCTAssertEqual(read.group.leaderUID, "other")
        XCTAssertEqual(read.group.deviceUIDs, [selected, "other"])
    }

    // MARK: Screen fit

    func testPageFitsBothScreenSizes() {
        var members = (0..<5).map { member("Interface with a rather long device name \($0)", 8) }
        members[0].detectedChannelCount = 8
        let devices = members.map { device($0.deviceUID, channels: 8, domain: 3) }
        let store = Store(OutputSetupDocument(
            group: OutputGroup(members: members, leaderUID: members[0].deviceUID), arrangement: nil, routing: nil,
            groupSource: .selectedOutput))
        let model = makeModel(store, devices: devices + [device("spare")])
        model.addSpeaker(type: .threeWay, position: .left, name: "A speaker with a long descriptive name")
        model.addSpeaker(type: .threeWay, position: .right)
        model.addSpeaker(type: .subwoofer, position: .sub)
        XCTAssertNil(model.errorText)
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            let page = HostedPage(ProductionOutputRoutingPage(model: model, devices: devices + [device("spare")]), size: size)
            // This SwiftUI draws buttons and pickers into layers, so the harness' control list is empty; walk every
            // view the page hosts instead and read its frame in page coordinates.
            var frames: [CGRect] = []
            func walk(_ view: NSView) {
                let frame = view.convert(view.bounds, to: page.hosting)
                if frame.width > 0, frame.height > 0 { frames.append(frame) }
                view.subviews.forEach(walk)
            }
            walk(page.hosting)
            XCTAssertGreaterThan(frames.count, 20, "the page laid out its controls at \(size.width)")
            XCTAssertLessThanOrEqual(frames.map(\.maxX).max() ?? 0, size.width + 0.5, "a view passes the page width at \(size.width)")
            XCTAssertGreaterThanOrEqual(frames.map(\.minX).min() ?? 0, -0.5)
        }
    }

    func testOutputRoutingTabListedOnlyWithTheFlag() {
        XCTAssertFalse(ProductionSystemAreaView.visibleTabs(multiDAC: false).contains(.outputRouting))
        XCTAssertTrue(ProductionSystemAreaView.visibleTabs(multiDAC: true).contains(.outputRouting))
        XCTAssertEqual(ProductionSystemAreaView.visibleTabs(multiDAC: false), [.overview, .speakers, .room, .measure, .calibrate])
    }
}
