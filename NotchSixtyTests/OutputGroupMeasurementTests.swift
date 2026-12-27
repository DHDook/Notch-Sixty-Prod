import CoreAudio
import XCTest
@testable import NotchSixty

/// E39 S6b: measurement and correction through an output group. The profile derived from the routing and its write-back,
/// the member's offset (stored, then reported), one aggregate on the leader's clock, the stereo take, and the guided setup
/// from measurement to a filter on the second device's lane, on the production objects with only Core Audio replaced.
@MainActor
final class OutputGroupMeasurementTests: XCTestCase {
    private nonisolated static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private static let second = "e39-second-dac"
    private let flags = FeatureFlags()

    override func setUp() async throws {
        flags.setEnabled(true, for: .multiDAC)
    }

    override func tearDown() async throws {
        flags.resetOverrides()
    }

    private func ep(_ uid: String, _ channel: UInt32) -> PhysicalOutputEndpoint {
        PhysicalOutputEndpoint(deviceUID: uid, channelIndex: channel)
    }

    private func speaker(
        _ type: OutputSpeakerType, _ position: OutputSpeakerPosition, _ endpoints: [PhysicalOutputEndpoint]
    ) throws -> RoutedSpeaker {
        try OutputSpeakerBuilder.make(type: type, position: position, name: nil, subIndex: 0, endpoints: endpoints)
    }

    private func group(_ uids: [String], leader: String) -> OutputGroup {
        OutputGroup(members: uids.map { OutputGroupMember(deviceUID: $0, detectedChannelCount: 2, channelsInUse: 2) },
                    leaderUID: leader)
    }

    /// Left and Right on A, one sub on B's second channel.
    private func routing() throws -> SpeakerRoutingConfiguration {
        SpeakerRoutingConfiguration(speakers: [
            try speaker(.fullRange, .left, [ep("A", 0)]), try speaker(.fullRange, .right, [ep("A", 1)]),
            try speaker(.subwoofer, .sub, [ep("B", 1)])])
    }

    // MARK: Derived profile and write-back

    func testTheDerivedProfileNamesEverySpeakerAndTheLeader() throws {
        var routing = try routing()
        routing.speakers[2].ways[0].trimDB = -4
        routing.speakers[2].ways[0].delayMilliseconds = 3
        let profile = try OutputGroupMeasurement.profile(group: group(["A", "B"], leader: "B"), routing: routing, layout: .stereo)
        XCTAssertTrue(profile.enabled)
        XCTAssertEqual(profile.referenceDeviceUID, "B")
        XCTAssertEqual(profile.speakerAssignments.map(\.destination), [ep("A", 0), ep("A", 1)])
        XCTAssertEqual(profile.subwooferAssignments.map(\.destination), [ep("B", 1)])
        XCTAssertEqual(profile.subwooferAssignments[0].calibration?.gainDB, -4)
        XCTAssertEqual(profile.subwooferAssignments[0].calibration?.delayMilliseconds, 3)
        XCTAssertEqual(try OutputGroupMeasurement.writing(profile, into: routing), routing, "nothing changed, nothing written")
    }

    func testWriteBackChangesOnlyWhatTheDesignChanged() throws {
        var routing = try routing()
        let shelf = RoutingEQSection(type: 1, frequencyHz: 80, gainDB: 3, q: 0.7)
        routing.speakers[0].ways[0].eq = [shelf, RoutingEQSection(type: 0, frequencyHz: 200, gainDB: -2, q: 2)]
        routing.speakers[1].ways[0].trimDB = 5 // a boost a profile cannot hold
        var profile = try OutputGroupMeasurement.profile(group: group(["A", "B"], leader: "A"), routing: routing, layout: .stereo)
        var left = try XCTUnwrap(profile.speakerAssignments[0].calibration)
        left.eqBands = [OutputCalibrationEQBand(frequencyHz: 120, gainDB: -3, q: 1.5)]
        profile.speakerAssignments[0].calibration = left
        var sub = try XCTUnwrap(profile.subwooferAssignments[0].calibration)
        sub.delayMilliseconds = 6.5
        sub.polarityInverted = true
        profile.subwooferAssignments[0].calibration = sub
        let next = try OutputGroupMeasurement.writing(profile, into: routing)
        XCTAssertEqual(next.speakers[0].ways[0].eq, [shelf, RoutingEQSection(type: 0, frequencyHz: 120, gainDB: -3, q: 1.5)])
        XCTAssertEqual(next.speakers[1], routing.speakers[1], "the boost stays")
        XCTAssertEqual(next.speakers[2].ways[0].delayMilliseconds, 6.5)
        XCTAssertTrue(next.speakers[2].ways[0].polarityInverted)
        XCTAssertEqual(next.speakers[2].ways[0].limiter, routing.speakers[2].ways[0].limiter)
        XCTAssertEqual(next.speakers.map { $0.ways[0].endpoint }, routing.speakers.map { $0.ways[0].endpoint })

        profile.subwooferAssignments[0].destination = ep("B", 0)
        XCTAssertThrowsError(try OutputGroupMeasurement.writing(profile, into: routing)) {
            XCTAssertEqual($0 as? OutputGroupMeasurementIssue, .writeBackMismatch)
        }
    }

    func testAnActiveSpeakerOrAMissingChannelIsRefused() throws {
        let outputs = group(["A", "B"], leader: "A")
        let active = SpeakerRoutingConfiguration(speakers: [
            try speaker(.twoWay, .left, [ep("A", 0), ep("B", 0)]), try speaker(.fullRange, .right, [ep("A", 1)])])
        XCTAssertThrowsError(try OutputGroupMeasurement.profile(group: outputs, routing: active, layout: .stereo)) {
            XCTAssertEqual($0 as? OutputGroupMeasurementIssue, .activeSpeaker(active.speakers[0].name))
        }
        let half = SpeakerRoutingConfiguration(speakers: [try speaker(.fullRange, .left, [ep("A", 0)])])
        XCTAssertThrowsError(try OutputGroupMeasurement.profile(group: outputs, routing: half, layout: .stereo)) {
            XCTAssertEqual($0 as? OutputGroupMeasurementIssue, .missingSpeaker(.frontRight))
        }
        XCTAssertThrowsError(try OutputGroupMeasurement.profile(group: outputs, routing: nil, layout: .stereo)) {
            XCTAssertEqual($0 as? OutputGroupMeasurementIssue, .noRouting)
        }
    }

    func testAMainWhoseDriverIsNotConfirmedOrHasAHighPassIsNeverSwept() throws {
        let outputs = group(["A", "B"], leader: "A")
        let good = try routing()
        XCTAssertNoThrow(try OutputGroupMeasurement.profile(group: outputs, routing: good, layout: .stereo))
        let tweeter = try speaker(.twoWay, .left, [ep("A", 0), ep("B", 0)]).ways[1]
        let edits: [(inout RoutedWay) -> Void] = [
            { $0.role = nil }, { $0.roleInferred = true }, { $0.highPass = tweeter.highPass },
            { $0.eq.append(RoutingEQSection(type: 4, frequencyHz: 2_000, gainDB: 0, q: 0.707)) }, // a high-pass kept as EQ
            { $0.importedFIR = RoutingImportedFIR(name: "tweeter guard", sampleRate: 48_000, taps: [1], gridDB: []) },
        ]
        XCTAssertNotNil(tweeter.highPass)
        for edit in edits {
            var next = good
            edit(&next.speakers[0].ways[0])
            XCTAssertThrowsError(try OutputGroupMeasurement.profile(group: outputs, routing: next, layout: .stereo)) {
                XCTAssertEqual($0 as? OutputGroupMeasurementIssue, .unconfirmedDriver(good.speakers[0].name))
            }
        }
        let subEdits: [(inout RoutedWay) -> Void] = [{ $0.role = nil }, { $0.roleInferred = true }]
        for edit in subEdits {
            var next = good
            edit(&next.speakers[2].ways[0])
            XCTAssertThrowsError(try OutputGroupMeasurement.profile(group: outputs, routing: next, layout: .stereo)) {
                XCTAssertEqual($0 as? OutputGroupMeasurementIssue, .unconfirmedDriver(good.speakers[2].name))
            }
        }
        for role in [DriverRole.tweeter, .midrange] {
            var next = good
            next.speakers[0].ways[0].role = role
            XCTAssertThrowsError(try OutputGroupMeasurement.profile(group: outputs, routing: next, layout: .stereo))
        }
    }

    func testExtraMatrixRoutesAreRefused() throws {
        var routing = try routing()
        routing.matrix = [RoutingMatrixEntry(source: routing.speakers[0].source, output: ep("B", 1))]
        XCTAssertThrowsError(try OutputGroupMeasurement.profile(group: group(["A", "B"], leader: "A"), routing: routing, layout: .stereo)) {
            XCTAssertEqual($0 as? OutputGroupMeasurementIssue, .customMatrix)
        }
    }

    func testApplyingTheSpeakersAgainEndsTheTrialAndItsSnapshot() async throws {
        try requireGraduated(.multiDAC)
        let rig = try setupRig(rate: 48_000, seats: 1)
        defer { rig.tearDown() }
        let model = rig.model
        walkToMeasure(rig, seats: 1)
        await model.measureAll()
        model.next()
        await model.computeAlignment()
        model.applyAlignment()
        XCTAssertTrue(model.choices.alignmentApplied, model.message ?? "")
        while model.step != .topology { model.back() }
        model.next()
        XCTAssertNotEqual(model.step, .topology, model.message ?? "")
        XCTAssertFalse(model.choices.alignmentApplied, "the new speakers carry no alignment")
        let fresh = rig.engine.speakerRoutingConfiguration
        model.revertAlignment()
        XCTAssertEqual(rig.engine.speakerRoutingConfiguration, fresh, "an old snapshot is never written onto new speakers")
    }

    func testRestoringPutsBackCalibrationOnlyAndRefusesMovedWays() throws {
        let earlier = try routing()
        var now = earlier
        now.speakers[2].ways[0].trimDB = -7
        now.speakers[2].ways[0].delayMilliseconds = 4
        now.speakers[2].ways[0].limiter?.ceilingDB = -9
        let restored = try OutputGroupMeasurement.restoringCalibration(of: earlier, in: now)
        XCTAssertEqual(restored.speakers[2].ways[0].trimDB, earlier.speakers[2].ways[0].trimDB)
        XCTAssertEqual(restored.speakers[2].ways[0].delayMilliseconds, 0)
        XCTAssertEqual(restored.speakers[2].ways[0].limiter?.ceilingDB, -9, "a limiter set since then stays")
        var moved = now
        moved.speakers[2].ways[0].endpoint = ep("B", 0)
        XCTAssertThrowsError(try OutputGroupMeasurement.restoringCalibration(of: earlier, in: moved))
        XCTAssertThrowsError(try OutputGroupMeasurement.restoringCalibration(of: earlier, in: try routing()), "new ways")
    }

    func testBandsPastTheProfilesLimitSurviveAWriteBack() throws {
        var routing = try routing()
        let limit = SemanticSpeakerCalibration.maximumEQBandCount
        routing.speakers[0].ways[0].eq = (0...limit).map {
            RoutingEQSection(type: 0, frequencyHz: 100 + 50 * Double($0), gainDB: -2, q: 2)
        }
        let last = try XCTUnwrap(routing.speakers[0].ways[0].eq.last)
        var profile = try OutputGroupMeasurement.profile(group: group(["A", "B"], leader: "A"), routing: routing, layout: .stereo)
        profile.speakerAssignments[0].calibration?.eqBands = []
        XCTAssertEqual(try OutputGroupMeasurement.writing(profile, into: routing).speakers[0].ways[0].eq, [last])
    }

    // MARK: One aggregate, the leader's clock

    func testTwoDevicesMakeOneAggregateOnTheLeadersClock() throws {
        let description = MultichannelCalibrationTransport.aggregateDescription(
            outputUIDs: ["A", "B"], referenceUID: "B", microphoneUIDs: ["mic"], uid: "x")
        let members = try XCTUnwrap(description[kAudioAggregateDeviceSubDeviceListKey] as? [[String: Any]])
        XCTAssertEqual(members.compactMap { $0[kAudioSubDeviceUIDKey] as? String }, ["A", "B", "mic"])
        XCTAssertEqual(members.compactMap { $0[kAudioSubDeviceDriftCompensationKey] as? Bool }, [true, false, true])
        XCTAssertEqual(description[kAudioAggregateDeviceClockDeviceKey] as? String, "B")
        XCTAssertEqual(description[kAudioAggregateDeviceMainSubDeviceKey] as? String, "B")
        XCTAssertEqual(description[kAudioAggregateDeviceIsPrivateKey] as? Bool, true)
    }

    // MARK: Offset

    func testTheOffsetIsTheStoredRecordThenTheReportedLatencyThenAnUncorrectedEstimate() {
        for rate in Self.rates {
            var table = DeviceOffsetTable()
            table.storeAggregate(AggregateOffsetRecord(
                referenceUID: "A", deviceUID: "B", sampleRate: rate, offsetSeconds: 0.004, spreadFrames: 0.1, measuredAt: .distantPast))
            func resolve(_ uid: String, _ table: DeviceOffsetTable?, _ latency: @escaping (String) -> Double?) -> MeasurementOffsetCorrection {
                .resolve(deviceUID: uid, referenceUID: "A", sampleRate: rate, table: table, reportedLatencySeconds: latency)
            }
            let reported: (String) -> Double? = { $0 == "B" ? 0.010 : 0.007 }
            XCTAssertEqual(resolve("A", table, reported), .none)
            XCTAssertEqual(resolve("B", table, reported), .init(offsetSeconds: 0.004, deviceUID: "B"))
            XCTAssertNil(resolve("B", table, reported).warning)
            let estimate = resolve("B", nil, reported)
            XCTAssertEqual(estimate.offsetSeconds, 0.003, accuracy: 1e-12)
            XCTAssertEqual(estimate.warning, MeasurementOffsetCorrection.estimatedWarning)
            XCTAssertEqual(resolve("B", nil) { _ in nil }, .init(offsetSeconds: 0, isEstimated: true, deviceUID: "B"))
            XCTAssertEqual(estimate.relative(to: estimate), .none, "two speakers on one device need no estimate")
            XCTAssertEqual(estimate.relative(to: .none).warning, MeasurementOffsetCorrection.estimatedWarning)
        }
    }

    func testAMarkedCaptureIsShiftedForEveryMicrophoneAndOnce() throws {
        final class Inner: MultichannelCalibrationTransporting {
            func start() throws {}
            func snapshot() -> N60TargetedRoomMeasurementBridgeSnapshot? { nil }
            func cancel() {}
            func finishAndMaterialize() throws -> MultichannelCalibrationCapture {
                var a = [Float](repeating: 0, count: 256), b = a
                a[100] = 1
                b[120] = 1
                return MultichannelCalibrationCapture(samples: a, seatSamples: [b])
            }
        }
        for rate in Self.rates {
            let marked = OffsetMarkingCalibrationTransport.wrapping(
                Inner(), correction: .init(offsetSeconds: 10 / rate), sampleRate: rate)
            let corrected = try marked.finishAndMaterialize().offsetCorrected()
            XCTAssertEqual(corrected.samples[90], 1, accuracy: 1e-3)
            XCTAssertEqual(corrected.seatSamples[0][110], 1, accuracy: 1e-3)
            XCTAssertEqual(try corrected.offsetCorrected(), corrected, "a second correction changes nothing")
        }
        XCTAssertTrue(OffsetMarkingCalibrationTransport.wrapping(Inner(), correction: .none, sampleRate: 48_000) is Inner)
    }

    // MARK: Guided setup, production objects

    private func setupRig(rate: Double, seats: Int = 3) throws -> OfflineSetupRig {
        let rig = try OfflineSetupRig(rate: rate, seats: seats, outputChannels: 2,
                                      extraOutputs: [(uid: Self.second, name: "Second DAC", channels: 2, rates: nil)])
        rig.calibration.groupLatencySeconds = { _ in nil }
        rig.model.outputGroupsEnabled = true
        return rig
    }

    /// Full setup with the sub on the second device's first channel (flattened channel 2), up to the Measure step.
    private func walkToMeasure(_ rig: OfflineSetupRig, seats: Int = 3) {
        let model = rig.model
        model.begin(preset: .full)
        model.chooseOutput(uid: OfflineSetupRig.outputUID)
        model.addOutputDevice(uid: Self.second)
        model.next()
        model.chooseBass(.dspToSubOutputs)
        model.chooseSubOutput(index: 0, endpoint: ep(Self.second, 0))
        model.next()
        model.selectMicrophone(uid: OfflineSetupRig.inputUID)
        model.acceptSweepLevel(measuredSPLdBC: 75)
        model.next()
        model.next()
        XCTAssertEqual(model.step, .measure, model.message ?? "")
        model.prepareMeasure()
        for _ in 1..<seats { model.addSeat() }
    }

    private func storeOffset(_ seconds: Double, rate: Double, in rig: OfflineSetupRig) throws {
        var table = DeviceOffsetTable()
        table.storeAggregate(AggregateOffsetRecord(
            referenceUID: OfflineSetupRig.outputUID, deviceUID: Self.second, sampleRate: rate, offsetSeconds: seconds,
            spreadFrames: 0.1, measuredAt: .distantPast))
        var profile = rig.engine.outputDeviceProfileConfiguration ?? OutputDeviceProfileConfiguration()
        profile.deviceOffsets = table
        try rig.engine.replaceOutputDeviceProfileConfiguration(profile)
    }

    private func arrival(_ source: MultichannelCalibrationSource, _ rig: OfflineSetupRig) throws -> Double {
        try XCTUnwrap(rig.calibration.measurements.first { $0.source == source }?.channel.quality.directArrivalSeconds)
    }

    /// One seat measured with the sub's device `lateFrames` late; returns the sub and left arrivals and the sub's warnings.
    private func measured(
        rate: Double, lateFrames: Int, stored: Bool, reported: Double? = nil
    ) async throws -> (sub: Double, left: Double, warnings: [String]) {
        let rig = try setupRig(rate: rate, seats: 1)
        defer { rig.tearDown() }
        rig.transports.configure = { if $0.outputChannel >= 2 { $0.seatClockOffsetFrames = [lateFrames] } }
        if let reported {
            rig.calibration.groupLatencySeconds = { $0.uid == Self.second ? reported : 0 }
        }
        walkToMeasure(rig, seats: 1)
        if stored { try storeOffset(Double(lateFrames) / rate, rate: rate, in: rig) }
        XCTAssertEqual(rig.calibration.sources, [.speaker(.frontLeft), .speaker(.frontRight), .subwoofer(0)])
        await rig.model.measureAll()
        XCTAssertNil(rig.model.measureProgress.next, rig.model.message ?? "")
        let warnings = rig.calibration.measurements.first { $0.source == .subwoofer(0) }?.channel.quality.warnings ?? []
        return (try arrival(.subwoofer(0), rig), try arrival(.speaker(.frontLeft), rig), warnings)
    }

    func testAStoredOffsetPutsTheSubOnTheLeadersTimelineAtEveryRate() async throws {
        try requireGraduated(.clockSync) // the offset table exists only with it
        for rate in Self.rates {
            let late = Int(rate * 0.005)
            let reference = try await measured(rate: rate, lateFrames: 0, stored: true)
            let stored = try await measured(rate: rate, lateFrames: late, stored: true)
            XCTAssertEqual(stored.sub, reference.sub, accuracy: 2 / rate, "\(rate) Hz")
            XCTAssertEqual(stored.left, reference.left, accuracy: 2 / rate, "\(rate) Hz: the leader is never shifted")
            XCTAssertFalse(stored.warnings.contains(MeasurementOffsetCorrection.estimatedWarning))
        }
    }

    func testTheReportedLatencyStandsInWithItsLabelAtEveryRate() async throws {
        try requireGraduated(.clockSync) // satellite playback, which removes the offset, exists only with it
        let label = MeasurementOffsetCorrection.estimatedWarning
        for rate in Self.rates {
            let late = Int(rate * 0.005)
            let reference = try await measured(rate: rate, lateFrames: 0, stored: false, reported: 0)
            let estimated = try await measured(rate: rate, lateFrames: late, stored: false, reported: Double(late) / rate)
            XCTAssertEqual(estimated.sub, reference.sub, accuracy: 2 / rate, "\(rate) Hz")
            XCTAssertTrue(estimated.warnings.contains(label), "\(rate) Hz: \(estimated.warnings)")
        }
        let blind = try await measured(rate: 48_000, lateFrames: 240, stored: false)
        XCTAssertTrue(blind.warnings.contains(label), "no reading at all still measures, with the label")
    }

    /// With `e37.clock-sync` off a group plays through an aggregate, which has the offset too: it must stay measured, so
    /// that the alignment removes it.
    func testAnAggregatesOffsetStaysInTheCaptureAtEveryRate() async throws {
        try requireGraduated(.multiDAC)
        flags.setEnabled(false, for: .clockSync)
        for rate in Self.rates {
            let late = Int(rate * 0.005)
            let reference = try await measured(rate: rate, lateFrames: 0, stored: false, reported: 0)
            let kept = try await measured(rate: rate, lateFrames: late, stored: false, reported: Double(late) / rate)
            XCTAssertEqual(kept.sub - reference.sub, Double(late) / rate, accuracy: 2 / rate, "\(rate) Hz")
            XCTAssertFalse(kept.warnings.contains(MeasurementOffsetCorrection.estimatedWarning), "\(rate) Hz")
        }
    }

    func testMeasuredToCorrectedOnTheRoutedLanesAtEveryRate() async throws {
        try requireGraduated(.multiDAC)
        for rate in Self.rates {
            let rig = try setupRig(rate: rate)
            defer { rig.tearDown() }
            let model = rig.model
            let label = "\(rate) Hz"
            walkToMeasure(rig)
            let wired = try XCTUnwrap(rig.engine.speakerRoutingConfiguration)
            XCTAssertNil(rig.profiles.selectedSystemOutputDeviceProfile.flatMap { $0.enabled ? $0 : nil }, "a group stores no enabled profile")
            await model.measureAll()
            XCTAssertNil(model.measureProgress.next, "\(label): \(model.message ?? "")")
            model.next()

            await model.computeAlignment()
            let rows = try XCTUnwrap(model.alignment?.rows, "\(label): \(model.message ?? "")")
            model.applyAlignment()
            XCTAssertTrue(model.choices.alignmentApplied, "\(label): \(model.message ?? "")")
            let aligned = try XCTUnwrap(rig.engine.speakerRoutingConfiguration)
            XCTAssertNotEqual(aligned, wired, label)
            let sub = try XCTUnwrap(aligned.speakers.first { $0.source.kind == .sub }?.ways.first)
            let subRow = try XCTUnwrap(rows.first { $0.source == .subwoofer(0) })
            XCTAssertEqual(sub.endpoint, ep(Self.second, 0), label)
            XCTAssertEqual(sub.delayMilliseconds, subRow.delayMilliseconds, accuracy: 1e-6, label)
            model.revertAlignment()
            XCTAssertEqual(rig.engine.speakerRoutingConfiguration, wired, "\(label): Revert restores the routing")
            model.applyAlignment()
            XCTAssertEqual(rig.engine.speakerRoutingConfiguration, aligned, label)
            model.next()

            model.computeBass()
            XCTAssertNotNil(model.bass, "\(label): \(model.message ?? "")")
            await model.applyBass()
            XCTAssertTrue(model.choices.bassApplied, "\(label): \(model.message ?? "")")
            model.revertBass()
            XCTAssertEqual(rig.engine.speakerRoutingConfiguration, aligned, "\(label): Revert restores the routing")
            await model.applyBass()
            model.next()
            XCTAssertEqual(model.step, .correction, "\(label): \(model.message ?? "")")

            model.prepareCorrection()
            await model.applyCorrection()
            XCTAssertTrue(model.choices.correctionApplied, "\(label): \(model.message ?? "")")
            let lanes = try XCTUnwrap(rig.engine.roomCorrectionConfiguration.lanes, "\(label): no lane plan")
            XCTAssertEqual(lanes.design.laneCount, 3, "\(label): left, right and the routed sub lane")
            XCTAssertEqual(lanes.subwooferCount, 1, label)
        }
    }

    func testAGroupIsNeverAFeedSession() throws {
        try requireGraduated(.multiDAC)
        let rig = try setupRig(rate: 48_000, seats: 1)
        defer { rig.tearDown() }
        walkToMeasure(rig, seats: 1)
        XCTAssertFalse(SystemSetupAdaptiveSteps.isFeedSession(rig.model.arrangement, outputGroups: true))
        XCTAssertTrue(rig.calibration.measuresOutputGroup)
        XCTAssertNil(rig.calibration.outputGroupRefusal)
    }

    func testOneDeviceOrTheFlagOffKeepsTheSingleDevicePath() throws {
        try requireGraduated(.multiDAC)
        let rig = try setupRig(rate: 48_000, seats: 1)
        defer { rig.tearDown() }
        XCTAssertFalse(rig.calibration.measuresOutputGroup)
        XCTAssertNil(try rig.engine.measurementRoutePlan())
        XCTAssertEqual(rig.engine.measurementOutputDevice, rig.engine.selectedOutputDevice)
        XCTAssertEqual(rig.engine.measurementCorrectionSampleRates, rig.engine.selectedOutputDevice?.correctionSampleRates)
        walkToMeasure(rig, seats: 1)
        XCTAssertNotNil(try rig.engine.measurementRoutePlan())
        flags.setEnabled(false, for: .multiDAC)
        XCTAssertFalse(rig.calibration.measuresOutputGroup)
        XCTAssertNil(try rig.engine.measurementRoutePlan())
        XCTAssertEqual(rig.engine.measurementOutputDevice, rig.engine.selectedOutputDevice)
    }

    // MARK: Room Correction page: left then right in one take

    func testTheStereoTakePlaysBothSpeakersOnThePlansTimelineAtEveryRate() async throws {
        try requireGraduated(.multiDAC)
        for rate in Self.rates {
            let rig = try setupRig(rate: rate, seats: 1)
            defer { rig.tearDown() }
            // Left on the leader, Right on the second device.
            rig.engine.setOutputGroup(group([OfflineSetupRig.outputUID, Self.second], leader: OfflineSetupRig.outputUID))
            try rig.engine.replaceSpeakerRoutingConfiguration(SpeakerRoutingConfiguration(speakers: [
                try speaker(.fullRange, .left, [ep(OfflineSetupRig.outputUID, 1)]),
                try speaker(.fullRange, .right, [ep(Self.second, 0)])]))
            let lateFrames = Int(rate * 0.004)
            rig.microphone.groupLatencySeconds = { $0.uid == Self.second ? Double(lateFrames) / rate : 0 }
            var requests: [OutputGroupStereoMeasurementTransport.Request] = []
            rig.microphone.groupTransportFactory = { request in
                requests.append(request)
                let transport = try ReferenceRoomTransport(
                    program: request.program, inputChannel: request.inputChannelIndex, outputChannel: request.leftChannel,
                    room: ReferenceRoom(delayFrames: Int(rate * 0.006), resonanceHz: 90, gainDB: 3),
                    outputSweepSamples: request.leftSamples,
                    referenceProgram: MultichannelReferenceProgram(
                        samples: request.right.samples, startFrame: request.right.startFrame,
                        outputChannelIndex: request.right.outputChannelIndex))
                // The second device plays late; the room is otherwise the same distance.
                transport.referenceRooms = [ReferenceRoom(delayFrames: Int(rate * 0.006) + lateFrames, resonanceHz: 90, gainDB: 3)]
                return transport
            }
            try rig.microphone.beginMeasurement()
            let plan = try XCTUnwrap(rig.microphone.activePlan)
            XCTAssertEqual(requests.count, 1)
            XCTAssertEqual([requests[0].leftChannel, requests[0].right.outputChannelIndex], [1, 2], "\(rate)")
            XCTAssertEqual(requests[0].right.startFrame, plan.rightPass.sweepStartFrame)
            _ = try rig.microphone.finishMeasurement()
            let analysed = await rig.microphone.analyzeLatestCapture()
            XCTAssertTrue(analysed)
            let result = try XCTUnwrap(rig.microphone.latestAnalysis)
            let left = try XCTUnwrap(result.left.quality.directArrivalSeconds)
            let right = try XCTUnwrap(result.right.quality.directArrivalSeconds)
            // Without clock sync the group plays through the same aggregate, so its offset stays in the capture.
            let playbackCompensates = flags.isEnabled(.clockSync)
            XCTAssertEqual(right - left, playbackCompensates ? 0 : Double(lateFrames) / rate, accuracy: 2 / rate, "\(rate) Hz")
            XCTAssertEqual(result.right.quality.warnings.contains(MeasurementOffsetCorrection.estimatedWarning),
                           playbackCompensates, "\(rate) Hz")
        }
    }
}
