import AppKit
import SwiftUI
import XCTest
@testable import NotchSixty

/// E39 S4 (`e39.multi-dac`): Full setup adds output devices and offers "Sub on another output device"; Simple setup points to
/// Full setup; the Routing page edits the same speakers; production callers pass the flag (G2); a routing that reads sub
/// lanes turns bass management on in the same publish (G3).
@MainActor
final class E39SetupFlowGroupTests: XCTestCase {
    private static let second = "e39-second-dac"
    private static let extras: [(uid: String, name: String, channels: Int, rates: [Double]?)] = [
        (uid: second, name: "Second DAC", channels: 2, rates: nil)]

    private let flags = FeatureFlags()

    override func setUp() async throws { flags.setEnabled(true, for: .multiDAC) }
    override func tearDown() async throws { flags.resetOverrides() }

    private func rig(
        extras: [(uid: String, name: String, channels: Int, rates: [Double]?)]? = nil
    ) throws -> OfflineSetupRig {
        try OfflineSetupRig(rate: 48_000, seats: 1, outputChannels: 2, extraOutputs: extras ?? Self.extras)
    }

    private func beginFull(_ rig: OfflineSetupRig, groups: Bool = true) {
        rig.model.outputGroupsEnabled = groups
        rig.model.begin(preset: .full)
        rig.model.chooseOutput(uid: OfflineSetupRig.outputUID)
    }

    // MARK: Outputs step

    /// E36 S14 (G81): picking one DAC of a system whose speakers are split over two names what is left out.
    func testChoosingPartOfASpeakerNamesTheDriversLeftOut() throws {
        let rig = try rig()
        defer { rig.tearDown() }
        let first = OfflineSetupRig.outputUID
        func ep(_ uid: String, _ channel: UInt32) -> PhysicalOutputEndpoint {
            PhysicalOutputEndpoint(deviceUID: uid, channelIndex: channel)
        }
        var routing = try XCTUnwrap(SpeakerRoutingTemplate.twoWay.build(
            mains: [.init(lane: 0, name: "Left", endpoints: [ep(first, 0), ep(Self.second, 0)]),
                    .init(lane: 1, name: "Right", endpoints: [ep(first, 1), ep(Self.second, 1)])], crossoverHz: [2_000]))
        try rig.engine.replaceSpeakerRoutingConfiguration(routing)
        beginFull(rig)
        let warning = try XCTUnwrap(rig.model.driverCoverageWarning)
        for side in routing.speakers {
            let tweeter = try XCTUnwrap(side.ways.first { $0.endpoint.deviceUID == Self.second })
            XCTAssertTrue(warning.contains("The \(SpeakerSetupPlanner.driverName(side, tweeter)) is on Second DAC, "
                + "which is not selected."), warning)
        }
        XCTAssertFalse(warning.contains(DriverCoverage.unnamedNote), warning)

        routing.speakers[0].ways[0].role = nil
        try rig.engine.replaceSpeakerRoutingConfiguration(routing)
        XCTAssertTrue(rig.model.driverCoverageWarning?.hasSuffix(DriverCoverage.unnamedNote) == true)

        rig.model.addOutputDevice(uid: Self.second)
        XCTAssertNil(rig.model.driverCoverageWarning, "both DACs chosen")
    }

    func testOneTwoAndEightDevicesAndANinthRefused() throws {
        let extras = (1..<9).map { (uid: "dac-\($0)", name: "DAC \($0)", channels: 2, rates: nil as [Double]?) }
        let rig = try rig(extras: extras)
        defer { rig.tearDown() }
        let model = rig.model
        beginFull(rig)
        XCTAssertFalse(model.outputGroupIsMulti)
        XCTAssertEqual(model.outputGroupRows.count, 1)
        model.addOutputDevice(uid: "dac-1")
        XCTAssertTrue(model.outputGroupIsMulti)
        XCTAssertEqual(model.outputGroupRows.map(\.uid), [OfflineSetupRig.outputUID, "dac-1"])
        for index in 2..<8 { model.addOutputDevice(uid: "dac-\(index)") }
        XCTAssertEqual(model.outputGroupRows.count, 8)
        XCTAssertTrue(model.addableOutputDevices.isEmpty, "a ninth device is not offered")
        model.addOutputDevice(uid: "dac-8")
        XCTAssertEqual(model.outputGroupRows.count, 8)
        model.removeOutputDevice(uid: "dac-8")
        XCTAssertEqual(model.outputGroupRows.count, 8)
    }

    func testFlagOffOffersNoGroup() throws {
        let rig = try rig()
        defer { rig.tearDown() }
        beginFull(rig, groups: false)
        XCTAssertTrue(rig.model.addableOutputDevices.isEmpty)
        rig.model.addOutputDevice(uid: Self.second)
        XCTAssertEqual(rig.model.outputGroupRows.count, 1)
    }

    func testNoCommonRateIsRefusedWithTheReasonAndBlocksNext() throws {
        let rig = try rig(extras: [
            (uid: "low-a", name: "Low A", channels: 2, rates: [44_100]),
            (uid: "low-b", name: "Low B", channels: 2, rates: [48_000]),
        ])
        defer { rig.tearDown() }
        let model = rig.model
        beginFull(rig)
        model.addOutputDevice(uid: "low-a")
        model.addOutputDevice(uid: "low-b")
        XCTAssertTrue(model.outputGroupIsMulti)
        let reason = try XCTUnwrap(model.groupBlockedReason)
        XCTAssertTrue(reason.contains("share no sample rate"), reason)
        XCTAssertEqual(model.outputGroupRateText, reason)
        XCTAssertEqual(model.nextBlockedReason, reason)
    }

    func testCommonRateIsShownAndLeaderCanMove() throws {
        let rig = try rig()
        defer { rig.tearDown() }
        let model = rig.model
        beginFull(rig)
        model.addOutputDevice(uid: Self.second)
        XCTAssertNil(model.groupBlockedReason)
        XCTAssertNotNil(model.outputGroupRateText)
        model.setOutputLeader(uid: Self.second)
        XCTAssertEqual(model.outputGroup?.leaderUID, Self.second)
        model.removeOutputDevice(uid: Self.second)
        XCTAssertEqual(model.outputGroupRows.count, 1)
    }

    // MARK: Speakers step

    func testMonoBassStaysOnATwoChannelDacAndSubOnAnotherDeviceIsOfferedBesideIt() throws {
        let choices = SystemSetupArrangementPlanner.bassChoices(
            channelsInUse: 2, layout: .stereo, allowsSubOnAnotherDevice: true)
        XCTAssertTrue(choices.contains(.dspMonoToMains))
        XCTAssertTrue(choices.contains(.dspToSubOutputs))
        XCTAssertEqual(
            SystemSetupArrangementPlanner.title(.dspToSubOutputs, leaderChannels: 2), "Sub on another output device")
        let off = SystemSetupArrangementPlanner.bassChoices(channelsInUse: 2, layout: .stereo)
        XCTAssertFalse(off.contains(.dspToSubOutputs), "the flag-off list is unchanged")
        XCTAssertTrue(off.contains(.dspMonoToMains))
    }

    func testSubOnAnotherDeviceBuildsSubEndpointsOnTheSecondDeviceAndAppliesRoutingWithBassManagement() throws {
        try requireGraduated(.multiDAC)
        let rig = try rig()
        defer { rig.tearDown() }
        let model = rig.model
        beginFull(rig)
        XCTAssertNotNil(model.subOnAnotherDeviceHint, "one device: the choice points at the Outputs step")
        model.addOutputDevice(uid: Self.second)
        XCTAssertNil(model.subOnAnotherDeviceHint)
        model.next()
        XCTAssertEqual(model.step, .topology)
        model.chooseBass(.dspToSubOutputs)
        let arrangement = try XCTUnwrap(model.arrangement)
        XCTAssertEqual(arrangement.bass, .dspToSubOutputs)
        XCTAssertEqual(arrangement.subOutputs.first?.deviceUID, Self.second)
        let labels = model.subOutputChoices(subIndex: 0).map(\.label)
        XCTAssertTrue(labels.contains("Second DAC · channel 1"), "\(labels)")
        model.chooseSubOutput(index: 0, endpoint: PhysicalOutputEndpoint(deviceUID: Self.second, channelIndex: 1))
        XCTAssertEqual(model.arrangement?.subOutputs.first, PhysicalOutputEndpoint(deviceUID: Self.second, channelIndex: 1))
        model.next()
        XCTAssertNil(model.message)
        // G3: the routing that reads sub lanes and bass management arrive in the same apply.
        let routing = try XCTUnwrap(rig.engine.speakerRoutingConfiguration)
        XCTAssertGreaterThan(routing.subwooferSourceCount, 0)
        XCTAssertTrue(rig.engine.bassManagementConfiguration.enabled)
    }

    func testMonoBassWithAGroupIsRefusedWithTheCompilersReason() throws {
        let rig = try rig()
        defer { rig.tearDown() }
        let model = rig.model
        beginFull(rig)
        model.addOutputDevice(uid: Self.second)
        model.next()
        model.chooseBass(.dspMonoToMains)
        model.next()
        XCTAssertNotNil(model.message)
        XCTAssertEqual(model.step, .topology)
    }

    // MARK: Simple setup

    func testSimpleSetupShowsThePointerOnlyWhenAGroupExists() throws {
        let rig = try rig()
        defer { rig.tearDown() }
        let model = rig.model
        beginFull(rig)
        model.addOutputDevice(uid: Self.second)
        XCTAssertEqual(model.simpleGroupPointer, "Use Full setup for more than one output device")
        model.removeOutputDevice(uid: Self.second)
        XCTAssertNil(model.simpleGroupPointer)
    }

    // MARK: G2 production callers

    func testProductionCallersPassTheFlagAndAStoredGroupCompilesOnlyWhenOn() throws {
        let group = OutputGroup(
            members: [
                OutputGroupMember(deviceUID: "A", detectedChannelCount: 2, channelsInUse: 2),
                OutputGroupMember(deviceUID: "B", detectedChannelCount: 2, channelsInUse: 2),
            ], leaderUID: "A")
        let planned = SystemSetupArrangementPlanner.arrangement(
            deviceUID: "A", detectedChannelCount: 2, channelsInUse: 2,
            choices: { var c = SystemSetupSpeakerChoices(); c.bass = .dspToSubOutputs; return c }(), group: group)
        XCTAssertEqual(planned.subOutputs.first?.deviceUID, "B")
        XCTAssertNotNil(SystemSetupArrangementPlanner.refusal(planned, preserving: nil, allowsOutputGroups: false))
        XCTAssertNil(SystemSetupArrangementPlanner.refusal(planned, preserving: nil, allowsOutputGroups: true))
    }

    // MARK: G3 and G6 through the shared document

    func testRoutingThatReadsSubsTurnsBassManagementOnInTheSameWrite() throws {
        let rig = try rig()
        defer { rig.tearDown() }
        beginFull(rig)
        // The page model writes through the production controller; the routing's sub lane needs bass management.
        let page = OutputRoutingPageModel(
            load: { rig.profiles.selectedOutputSetupDocument(groupsEnabled: true) },
            store: { try rig.profiles.replaceSelectedOutputSetupDocument($0, groupsEnabled: true) })
        page.reload(devices: rig.engine.outputDevices)
        page.addSpeaker(type: .fullRange, position: .left)
        page.addSpeaker(type: .fullRange, position: .right)
        page.addDevice(Self.second)
        XCTAssertNil(page.errorText)
        XCTAssertFalse(rig.engine.bassManagementConfiguration.enabled)
        page.addSpeaker(type: .subwoofer, position: .sub)
        XCTAssertNil(page.errorText)
        XCTAssertTrue(rig.engine.bassManagementConfiguration.enabled)
        XCTAssertGreaterThan(rig.engine.speakerRoutingConfiguration?.subwooferSourceCount ?? 0, 0)
    }

    func testRoutingPageAddsAndRemovesSubsOnAnArrangementBackedSystem() throws {
        let group = OutputGroup(
            members: [
                OutputGroupMember(deviceUID: "A", detectedChannelCount: 2, channelsInUse: 2),
                OutputGroupMember(deviceUID: "B", detectedChannelCount: 2, channelsInUse: 2),
            ], leaderUID: "A")
        let arrangement = SystemArrangement(outputs: SystemOutputs(group: group))
        var stored: OutputSetupDocument? = OutputSetupDocument(
            group: group, arrangement: arrangement, routing: nil, groupSource: .arrangement)
        let model = OutputRoutingPageModel(load: { stored }, store: { stored = $0 })
        model.reload(devices: [])
        XCTAssertTrue(model.canEditSpeakers)
        XCTAssertTrue(model.arrangementBacked)
        XCTAssertEqual(model.addableTypes, [.subwoofer])
        let before = model.speakerRows.count
        model.addSpeaker(type: .subwoofer, position: .sub)
        XCTAssertNil(model.errorText)
        XCTAssertEqual(stored?.arrangement?.subOutputs.count, 1)
        XCTAssertEqual(stored?.arrangement?.bass, .dspToSubOutputs)
        XCTAssertEqual(model.speakerRows.count, before + 1)
        // The mains follow the layout: other types and edits are refused with a pointer to Full setup.
        model.addSpeaker(type: .twoWay, position: .left)
        XCTAssertNotNil(model.errorText)
        let subRow = try XCTUnwrap(model.speakerRows.last)
        model.removeSpeaker(subRow.id)
        XCTAssertEqual(stored?.arrangement?.subOutputs.count, 0)
        XCTAssertEqual(stored?.arrangement?.bass, .fullRange)
    }

    // MARK: Screen fit

    func testOutputStepFitsAtBothScreenSizes() throws {
        let rig = try rig()
        defer { rig.tearDown() }
        beginFull(rig)
        rig.model.addOutputDevice(uid: Self.second)
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            let host = NSHostingView(rootView: SystemSetupOutputStep(model: rig.model).frame(width: size.width - 80))
            host.frame = CGRect(origin: .zero, size: CGSize(width: size.width - 80, height: size.height))
            host.layoutSubtreeIfNeeded()
            XCTAssertLessThanOrEqual(host.fittingSize.width, size.width, "\(size)")
        }
    }
}
