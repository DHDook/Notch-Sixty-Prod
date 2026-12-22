import XCTest
@testable import NotchSixty

/// E39 S6b (G28, G29): going from an output group to one device and back, through the production setup flow, the one
/// arrangement writer and the output setup document. The removed device is never measured, and a trial made on the old
/// speakers (alignment, bass, correction) leaves nothing behind on the new ones.
@MainActor
final class E39LeaveGroupTests: XCTestCase {
    private nonisolated static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private static let first = OfflineSetupRig.outputUID
    private static let second = "e39-second-dac"
    private static let newCrossoverHz = 110.0
    private let flags = FeatureFlags()

    override func setUp() {
        super.setUp()
        flags.setEnabled(true, for: .multiDAC)
    }

    override func tearDown() {
        flags.resetOverrides()
        super.tearDown()
    }

    private func ep(_ uid: String, _ channel: UInt32) -> PhysicalOutputEndpoint {
        PhysicalOutputEndpoint(deviceUID: uid, channelIndex: channel)
    }

    private func rig(rate: Double = 48_000) throws -> OfflineSetupRig {
        let rig = try OfflineSetupRig(rate: rate, seats: 1, outputChannels: 2,
                                      extraOutputs: [(uid: Self.second, name: "Second DAC", channels: 2, rates: nil)])
        rig.calibration.groupLatencySeconds = { _ in nil }
        rig.model.outputGroupsEnabled = true
        return rig
    }

    private func begin(_ rig: OfflineSetupRig) {
        rig.model.begin(preset: .full)
        rig.model.chooseOutput(uid: Self.first)
    }

    /// From the Output step to the Measure step.
    private func walk(_ rig: OfflineSetupRig, bass: BassHandling, _ label: String) {
        let model = rig.model
        model.next()
        model.chooseBass(bass)
        if bass == .dspToSubOutputs { model.chooseSubOutput(index: 0, endpoint: ep(Self.second, 0)) }
        model.next()
        model.selectMicrophone(uid: OfflineSetupRig.inputUID)
        model.acceptSweepLevel(measuredSPLdBC: 75)
        model.next()
        model.next()
        XCTAssertEqual(model.step, .measure, "\(label): \(model.message ?? "")")
        model.prepareMeasure()
    }

    private func measureAndAlign(_ rig: OfflineSetupRig, _ label: String) async {
        let model = rig.model
        await model.measureAll()
        XCTAssertNil(model.measureProgress.next, "\(label): \(model.message ?? "")")
        model.next()
        await model.computeAlignment()
        model.applyAlignment()
        XCTAssertTrue(model.choices.alignmentApplied, "\(label): \(model.message ?? "")")
        model.next()
        XCTAssertEqual(model.step, .bass, "\(label): \(model.message ?? "")")
    }

    private func applyBass(_ rig: OfflineSetupRig, _ label: String) async {
        rig.model.computeBass()
        await rig.model.applyBass()
        XCTAssertTrue(rig.model.choices.bassApplied, "\(label): \(rig.model.message ?? "")")
    }

    private func applyCorrection(_ rig: OfflineSetupRig, _ label: String) async {
        rig.model.next()
        rig.model.prepareCorrection()
        await rig.model.applyCorrection()
        XCTAssertTrue(rig.model.choices.correctionApplied, "\(label): \(rig.model.message ?? "")")
    }

    private func backToOutput(_ rig: OfflineSetupRig) {
        while rig.model.step != .output { rig.model.back() }
    }

    private func assertOneDevice(_ rig: OfflineSetupRig, _ uid: String, _ label: String) throws {
        XCTAssertNil(rig.engine.activeOutputGroup, label)
        XCTAssertEqual(rig.engine.recovery.publishedOutputGroup?.deviceUIDs, [uid], label)
        XCTAssertNil(rig.engine.speakerRoutingConfiguration, label)
        XCTAssertFalse(rig.calibration.measuresOutputGroup, label)
        XCTAssertNil(try rig.engine.measurementRoutePlan(), label)
        XCTAssertEqual(rig.engine.measurementOutputDevice?.uid, uid, label)
        XCTAssertEqual(rig.profiles.selectedSystemProfile?.state.systemArrangement?.outputs.group.deviceUIDs, [uid], label)
    }

    // MARK: Group to one device

    /// Every way out: either member removed, the group's bass and correction applied or not, full-range or mono bass next.
    func testLeavingAGroupMeasuresOneDeviceAndLeavesNoTrialBehind() async throws {
        for removed in [Self.second, Self.first] {
            for trial in ["none", "bass", "bass and correction"] {
                for bass in [BassHandling.fullRange, .dspMonoToMains] {
                    let label = "remove \(removed), trial \(trial), next \(bass)"
                    let rig = try rig()
                    defer { rig.tearDown() }
                    let model = rig.model
                    let kept = removed == Self.first ? Self.second : Self.first
                    let roomBefore = rig.engine.roomCorrectionConfiguration
                    begin(rig)
                    model.addOutputDevice(uid: Self.second)
                    walk(rig, bass: .dspToSubOutputs, label)
                    XCTAssertTrue(rig.calibration.measuresOutputGroup, label)
                    await measureAndAlign(rig, label)
                    if trial != "none" {
                        await applyBass(rig, label)
                        XCTAssertNotNil(rig.engine.roomCorrectionConfiguration.lanes, label)
                    }
                    if trial == "bass and correction" { await applyCorrection(rig, label) }

                    backToOutput(rig)
                    model.removeOutputDevice(uid: removed)
                    model.next()
                    model.chooseBass(bass)
                    model.topologyPreset.crossoverHz = Self.newCrossoverHz
                    model.next()
                    XCTAssertNotEqual(model.step, .topology, "\(label): \(model.message ?? "")")

                    try assertOneDevice(rig, kept, label)
                    XCTAssertFalse(model.choices.alignmentApplied, label)
                    XCTAssertFalse(model.choices.bassApplied, label)
                    XCTAssertFalse(model.choices.correctionApplied, label)
                    XCTAssertEqual(rig.engine.roomCorrectionConfiguration, roomBefore, "\(label): the old lanes are gone")
                    XCTAssertEqual(rig.engine.bassManagementConfiguration.enabled, bass == .dspMonoToMains, label)
                    if bass == .dspMonoToMains {
                        XCTAssertEqual(rig.engine.bassManagementConfiguration.frequencyHz, Self.newCrossoverHz, label)
                    }

                    // An old snapshot is never written onto the new speakers.
                    let settled = rig.profiles.captureSystemState()
                    model.revertAlignment()
                    model.revertBass()
                    XCTAssertNil(rig.engine.activeOutputGroup, label)
                    XCTAssertNil(rig.engine.speakerRoutingConfiguration, label)
                    XCTAssertEqual(rig.engine.roomCorrectionConfiguration, roomBefore, label)
                    XCTAssertEqual(rig.profiles.captureSystemState().outputDeviceProfile, settled.outputDeviceProfile, label)
                }
            }
        }
    }

    func testTheNewDeviceIsMeasuredAlignedAndGivenMonoBassAtEveryRate() async throws {
        for rate in Self.rates {
            let label = "\(rate) Hz"
            let rig = try rig(rate: rate)
            defer { rig.tearDown() }
            let model = rig.model
            begin(rig)
            model.addOutputDevice(uid: Self.second)
            walk(rig, bass: .dspToSubOutputs, label)
            await measureAndAlign(rig, label)
            await applyBass(rig, label)

            backToOutput(rig)
            model.removeOutputDevice(uid: Self.second)
            walk(rig, bass: .dspMonoToMains, label)
            try assertOneDevice(rig, Self.first, label)
            XCTAssertEqual(rig.calibration.sources, [.speaker(.frontLeft), .speaker(.frontRight)], label)
            await measureAndAlign(rig, label)
            XCTAssertEqual(model.alignment?.rows.map(\.source), [.speaker(.frontLeft), .speaker(.frontRight)], label)
            XCTAssertNil(rig.engine.speakerRoutingConfiguration, "\(label): the feeds carry the alignment")

            let before = rig.engine.bassManagementConfiguration
            await applyBass(rig, label)
            XCTAssertEqual(rig.engine.bassManagementConfiguration.frequencyHz, model.monoBass?.crossoverHz, label)
            model.revertBass()
            XCTAssertFalse(model.choices.bassApplied, "\(label): \(model.message ?? "")")
            XCTAssertEqual(rig.engine.bassManagementConfiguration, before, label)
        }
    }

    // MARK: One device to a group

    func testJoiningAGroupEndsTheOneDeviceTrial() async throws {
        for withBass in [false, true] {
            let label = "mono bass applied: \(withBass)"
            let rig = try rig()
            defer { rig.tearDown() }
            let model = rig.model
            let roomBefore = rig.engine.roomCorrectionConfiguration
            begin(rig)
            walk(rig, bass: .dspMonoToMains, label)
            try assertOneDevice(rig, Self.first, label)
            await measureAndAlign(rig, label)
            if withBass { await applyBass(rig, label) }

            backToOutput(rig)
            model.addOutputDevice(uid: Self.second)
            model.next()
            model.chooseBass(.dspToSubOutputs)
            model.chooseSubOutput(index: 0, endpoint: ep(Self.second, 0))
            model.topologyPreset.crossoverHz = Self.newCrossoverHz
            model.next()
            XCTAssertNotEqual(model.step, .topology, "\(label): \(model.message ?? "")")

            XCTAssertEqual(rig.engine.activeOutputGroup?.deviceUIDs, [Self.first, Self.second], label)
            XCTAssertEqual(rig.engine.recovery.publishedOutputGroup, rig.engine.activeOutputGroup, label)
            XCTAssertTrue(rig.calibration.measuresOutputGroup, label)
            XCTAssertFalse(model.choices.alignmentApplied, label)
            XCTAssertFalse(model.choices.bassApplied, label)
            XCTAssertNil(rig.profiles.selectedSystemProfile?.state.systemArrangement?.stereoAlignment, label)
            XCTAssertEqual(rig.engine.roomCorrectionConfiguration, roomBefore, label)
            let routing = rig.engine.speakerRoutingConfiguration
            model.revertAlignment()
            model.revertBass()
            XCTAssertEqual(rig.engine.speakerRoutingConfiguration, routing, label)
            XCTAssertEqual(rig.engine.bassManagementConfiguration.frequencyHz, Self.newCrossoverHz, label)
            XCTAssertTrue(rig.engine.bassManagementConfiguration.enabled, label)
        }
    }

    // MARK: The same group again

    func testApplyingTheSameGroupAgainKeepsTheCorrectionWithoutTheBassGrids() async throws {
        let rig = try rig()
        defer { rig.tearDown() }
        let model = rig.model
        begin(rig)
        model.addOutputDevice(uid: Self.second)
        walk(rig, bass: .dspToSubOutputs, "same group")
        await measureAndAlign(rig, "same group")
        await applyBass(rig, "same group")
        await applyCorrection(rig, "same group")
        let room = try XCTUnwrap(model.roomOnlyInstall)
        XCTAssertNotEqual(rig.engine.roomCorrectionConfiguration.lanes, room, "bass is composed in")
        while model.step != .topology { model.back() }
        model.next()
        XCTAssertNotEqual(model.step, .topology, model.message ?? "")
        XCTAssertFalse(model.choices.bassApplied)
        XCTAssertTrue(model.choices.correctionApplied)
        XCTAssertEqual(rig.engine.roomCorrectionConfiguration.lanes, room)
    }

    // MARK: Changing the leader of a playing group

    /// The engine still reports the playing group's leader here; what is rebuilt follows the choice made in the setup.
    func testChangingOrRemovingTheLeaderOfAPlayingGroupFollowsTheChoice() throws {
        let third = "e39-third-dac"
        for removes in [false, true] {
            let label = "removes the leader: \(removes)"
            let rig = try OfflineSetupRig(
                rate: 48_000, seats: 1, outputChannels: 2,
                extraOutputs: [(uid: Self.second, name: "Second DAC", channels: 2, rates: nil),
                               (uid: third, name: "Third DAC", channels: 2, rates: nil)])
            defer { rig.tearDown() }
            let model = rig.model
            model.outputGroupsEnabled = true
            begin(rig)
            model.addOutputDevice(uid: Self.second)
            model.addOutputDevice(uid: third)
            walk(rig, bass: .dspToSubOutputs, label)
            XCTAssertEqual(rig.engine.activeOutputGroup?.leaderUID, Self.first, label)

            backToOutput(rig)
            if removes { model.removeOutputDevice(uid: Self.first) } else { model.setOutputLeader(uid: Self.second) }
            XCTAssertEqual(model.chosenOutputDevice?.uid, Self.second, label)
            let left = removes ? [Self.second, third] : [Self.first, Self.second, third]
            XCTAssertEqual(model.outputGroup.map { Set($0.deviceUIDs) }, Set(left), label)
            XCTAssertEqual(model.outputGroup?.leaderUID, Self.second, label)
            model.next()
            model.next()
            XCTAssertNotEqual(model.step, .topology, "\(label): \(model.message ?? "")")
            let playing = try XCTUnwrap(rig.engine.activeOutputGroup, label)
            XCTAssertEqual(Set(playing.deviceUIDs), Set(left), label)
            XCTAssertEqual(playing.leaderUID, Self.second, label)
            XCTAssertEqual(rig.engine.measurementOutputDevice?.uid, Self.second, label)
            let wired = Set(rig.engine.speakerRoutingConfiguration?.speakers.flatMap { $0.ways.map(\.endpoint.deviceUID) } ?? [])
            XCTAssertFalse(wired.isEmpty, label)
            XCTAssertTrue(wired.isSubset(of: left), "\(label): \(wired)")
        }
    }

    // MARK: The other callers of the arrangement writer

    private func stereo(_ uid: String) -> SystemArrangement {
        SystemArrangement(
            outputs: SystemOutputs(deviceUID: uid, detectedChannelCount: 2, channelsInUse: 2),
            speakers: [ArrangedSpeaker(role: .frontLeft, feed: .direct(ep(uid, 0))),
                       ArrangedSpeaker(role: .frontRight, feed: .direct(ep(uid, 1)))])
    }

    func testTheOutputSetupDocumentLeavesTheGroupToo() throws {
        let rig = try rig()
        defer { rig.tearDown() }
        begin(rig)
        rig.model.addOutputDevice(uid: Self.second)
        walk(rig, bass: .dspToSubOutputs, "document")
        XCTAssertNotNil(rig.engine.activeOutputGroup)
        var document = try XCTUnwrap(rig.profiles.selectedOutputSetupDocument())
        document.arrangement = stereo(Self.first)
        document.group = stereo(Self.first).outputs.group
        document.routing = nil
        try rig.profiles.replaceSelectedOutputSetupDocument(document)
        try assertOneDevice(rig, Self.first, "document")
        XCTAssertFalse(rig.engine.bassManagementConfiguration.enabled)
    }

    /// A routing the listener made, on a system whose arrangement never had a group, is not the applier's to clear.
    func testAnArrangementThatNeverHadAGroupKeepsItsOwnRouting() throws {
        for uids in [[Self.first, Self.first], [Self.first, Self.second]] {
            let rig = try rig()
            defer { rig.tearDown() }
            let routing = try XCTUnwrap(SpeakerRoutingTemplate.mainsPlusSub.build(
                mains: [.init(lane: 0, name: "Left", endpoints: [ep(uids[0], 0)]),
                        .init(lane: 1, name: "Right", endpoints: [ep(uids[1], 1)])], subs: []))
            try rig.engine.replaceSpeakerRoutingConfiguration(routing)
            let base = rig.profiles.captureSystemState()
            try SystemArrangementApplier.apply(
                stereo(Self.first), base: base, topologyPreset: SystemSetupTopologyPreset.current(from: base),
                profiles: rig.profiles, engine: rig.engine)
            XCTAssertEqual(rig.engine.speakerRoutingConfiguration, routing)
        }
    }
}
