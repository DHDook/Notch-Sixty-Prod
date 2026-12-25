import CoreAudio
import SwiftUI
import XCTest
@testable import NotchSixty

/// E39 S6c part 1: everything that measures through an output group. Which driver a sweep may reach and how loud (G21,
/// G22), the lane numbering of a layout with an LFE (G23), the EQ a correction has to include (G24), the stored summary
/// (G25), a leader with no speaker (G26), the offset between the devices (G47, G49), a device that goes away (G48) and
/// naming a driver beside the measurement (G51). Production objects; only Core Audio is replaced.
@MainActor
final class E39GroupMeasurementCallersTests: XCTestCase {
    private nonisolated static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private static let first = OfflineSetupRig.outputUID
    private static let second = "e39-second-dac"
    private let flags = FeatureFlags()

    override func setUp() async throws { flags.setEnabled(true, for: .multiDAC) }
    override func tearDown() async throws { flags.resetOverrides() }

    // MARK: Fixtures

    private func ep(_ uid: String, _ channel: UInt32) -> PhysicalOutputEndpoint {
        PhysicalOutputEndpoint(deviceUID: uid, channelIndex: channel)
    }

    private func speaker(
        _ type: OutputSpeakerType, _ position: OutputSpeakerPosition, _ endpoints: [PhysicalOutputEndpoint]
    ) throws -> RoutedSpeaker {
        try OutputSpeakerBuilder.make(type: type, position: position, name: nil, subIndex: 0, endpoints: endpoints)
    }

    private func group(_ uids: [String], leader: String, channels: Int = 2) -> OutputGroup {
        OutputGroup(
            members: uids.map { OutputGroupMember(deviceUID: $0, detectedChannelCount: channels, channelsInUse: channels) },
            leaderUID: leader)
    }

    private func setupRig(rate: Double, channels: Int = 2) throws -> OfflineSetupRig {
        let rig = try OfflineSetupRig(
            rate: rate, seats: 1, outputChannels: channels,
            extraOutputs: [(uid: Self.second, name: "Second DAC", channels: channels, rates: nil)])
        rig.calibration.groupLatencySeconds = { _ in nil }
        rig.microphone.groupLatencySeconds = { _ in nil }
        rig.model.outputGroupsEnabled = true
        return rig
    }

    /// Full setup with the sub on the second device's first channel, up to the Measure step: a selected Playback System
    /// that plays a group.
    private func walkToMeasure(_ rig: OfflineSetupRig) {
        let model = rig.model
        model.begin(preset: .full)
        model.chooseOutput(uid: Self.first)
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
    }

    /// An active two-way Left with its woofer on the first device and its tweeter on the second, and a passive Right.
    private func activeGroupRig(rate: Double) throws -> (rig: OfflineSetupRig, left: RoutedSpeaker) {
        let rig = try setupRig(rate: rate)
        walkToMeasure(rig)
        let left = try speaker(.twoWay, .left, [ep(Self.first, 0), ep(Self.second, 1)])
        let right = try speaker(.fullRange, .right, [ep(Self.first, 1)])
        var routing = try XCTUnwrap(rig.engine.speakerRoutingConfiguration)
        routing.speakers = [left, right] + routing.speakers.filter { $0.source.kind == .sub }
        try rig.profiles.replaceSelectedSystemSpeakerRouting(routing)
        XCTAssertNotNil(rig.engine.activeOutputGroup)
        return (rig, left)
    }

    private final class MadeTransports: @unchecked Sendable { var all: [ReferenceRoomTransport] = [] }

    private final class PlayLog {
        var delegated: [UInt32] = []
        var protected: [ReferenceRoomTransport] = []
    }

    private func lab(_ rig: OfflineSetupRig, _ log: PlayLog) -> SpeakerMeasurementLabController {
        let rate = rig.rate
        let lab = SpeakerMeasurementLabController(
            engine: rig.engine, profiles: rig.profiles, microphone: rig.microphone,
            store: SpeakerMeasurementLabSessionStore(rootDirectory: rig.root.appendingPathComponent("lab")),
            transportFactory: { _, _, _, inputChannel, program, channel in
                try MainActor.assumeIsolated { () throws -> ReferenceRoomTransport in
                    log.delegated.append(channel)
                    return try XCTUnwrap(
                        rig.transports.make(program: program, inputChannel: inputChannel, outputChannel: channel) as? ReferenceRoomTransport)
                }
            },
            protectedTransportFactory: { _, _, _, inputChannel, program, channel, samples in
                try MainActor.assumeIsolated { () throws -> ReferenceRoomTransport in
                    let transport = try ReferenceRoomTransport(
                        program: program, inputChannel: inputChannel, outputChannel: channel,
                        room: ReferenceRoom(delayFrames: Int(rate * 0.002), resonanceHz: 90, gainDB: 0),
                        outputSweepSamples: samples)
                    log.protected.append(transport)
                    return transport
                }
            })
        lab.groupLatencySeconds = { _ in nil }
        return lab
    }

    private func wayProtocol(_ id: UUID) -> SpeakerMeasurementLabProtocol {
        SpeakerMeasurementLabProtocol(
            name: "Driver", request: SpeakerMeasurementLabRequest(
                mode: .driverNearField, target: .routedWay(id), geometry: .init(distanceMeters: 0.05)),
            excitationLevelDBFS: -30, driverCaptureSource: .speaker(.frontLeft))
    }

    private func wholeProtocol(_ role: OutputProgramRole) -> SpeakerMeasurementLabProtocol {
        SpeakerMeasurementLabProtocol(
            name: "Whole", request: SpeakerMeasurementLabRequest(
                mode: .wholeSpeakerOnAxis, target: .acousticSource(.speaker(role)), geometry: .init(distanceMeters: 1)))
    }

    /// The magnitude of `samples` at `hz`, for comparing one frequency with another.
    private nonisolated func level(_ samples: [Float], hz: Double, rate: Double) -> Double {
        var re = 0.0, im = 0.0
        let step = 2 * Double.pi * hz / rate
        for (i, x) in samples.enumerated() where x != 0 {
            re += Double(x) * cos(step * Double(i))
            im += Double(x) * sin(step * Double(i))
        }
        return 20 * log10(max((re * re + im * im).squareRoot(), 1e-12))
    }

    private func enableBassManagement(_ on: Bool, in engine: AudioIOEngine) throws {
        var bass = engine.bassManagementConfiguration
        bass.enabled = on
        try engine.replaceBassManagementConfiguration(bass)
    }

    // MARK: G21, G22: the Speaker Lab

    func testTheLabSweepsATweeterOnTheSecondDeviceInItsBandAndNoLouderThanAgreedAtEveryRate() async throws {
        for rate in Self.rates {
            let (rig, left) = try activeGroupRig(rate: rate)
            defer { rig.tearDown() }
            let label = "\(rate) Hz"
            let tweeter = left.ways[1]
            let corner = try XCTUnwrap(tweeter.effectiveHighPassHz)
            let log = PlayLog(), lab = lab(rig, log)
            try lab.startNewSession(protocols: [wayProtocol(tweeter.id)])
            XCTAssertNil(rig.profiles.labGroupRefusal(activeDrivers: true), label)
            try lab.beginNextMeasurement()
            XCTAssertTrue(log.delegated.isEmpty, "\(label): never the full-range transport")
            let played = try XCTUnwrap(log.protected.first, label)
            XCTAssertEqual(played.outputChannel, 3, "\(label): the second device's second channel")
            let peak = played.playedSweep.map(abs).max() ?? 1
            XCTAssertLessThanOrEqual(20 * log10(Double(peak)), -30 + 0.1, "\(label): the level the user chose")
            let inBand = level(played.playedSweep, hz: corner * 2, rate: rate)
            for hz in [40.0, 100, 300] where hz < corner / 3 {
                XCTAssertLessThan(level(played.playedSweep, hz: hz, rate: rate), inBand - 40, "\(label) at \(hz)")
            }
            let finished = try await lab.finishMeasurementIfComplete()
            XCTAssertTrue(finished, label)
            XCTAssertEqual(lab.session?.captures.count, 1, label)
        }
    }

    func testTheLabRefusesAFullSweepOfAnActiveSpeakerAndNamesIt() throws {
        let (rig, left) = try activeGroupRig(rate: 48_000)
        defer { rig.tearDown() }
        let log = PlayLog(), lab = lab(rig, log)
        try lab.startNewSession(protocols: [wholeProtocol(.frontLeft)])
        XCTAssertThrowsError(try lab.beginNextMeasurement()) {
            XCTAssertEqual($0 as? OutputGroupMeasurementIssue, .activeSpeaker(left.name))
            XCTAssertTrue($0.localizedDescription.contains(left.name))
        }
        // The passive speaker beside it is swept as before.
        try lab.startNewSession(protocols: [wholeProtocol(.frontRight)])
        try lab.beginNextMeasurement()
        XCTAssertEqual(log.delegated, [1])
        XCTAssertTrue(log.protected.isEmpty)
        lab.cancelMeasurement()
    }

    func testADriverWithNoKnownProtectionIsRefusedByName() throws {
        let devices = [
            AudioOutputDevice(deviceID: 1, uid: "A", name: "A", nominalSampleRate: 48_000,
                              availableSampleRateRanges: [.init(minimum: 44_100, maximum: 384_000)], outputChannelCount: 2),
            AudioOutputDevice(deviceID: 2, uid: "B", name: "B", nominalSampleRate: 48_000,
                              availableSampleRateRanges: [.init(minimum: 44_100, maximum: 384_000)], outputChannelCount: 2)]
        let base = try speaker(.twoWay, .left, [ep("A", 0), ep("B", 0)])
        let right = try speaker(.fullRange, .right, [ep("A", 1)])
        func plan(_ onGroup: Bool, _ way: Int = 1, _ edit: (inout RoutedWay) -> Void) throws {
            var left = base
            edit(&left.ways[way])
            _ = try SpeakerMeasurementLabRoutedWayRoutePlanner().plan(
                wayID: left.ways[way].id, routing: SpeakerRoutingConfiguration(speakers: [left, right]),
                environment: SpeakerMeasurementLabRoutedWayEnvironment(
                    availableOutputs: devices, sampleRate: 48_000, selectedOutputUID: "A", isOutputGroup: onGroup))
        }
        XCTAssertNoThrow(try plan(true) { _ in })
        XCTAssertNoThrow(try plan(true, 0) { _ in }, "the woofer has a low-pass and a limiter")
        XCTAssertThrowsError(try plan(true) { $0.limiter = nil }) {
            guard case .driverUnprotected(let name)? = $0 as? SpeakerMeasurementLabRoutedWayError else { return XCTFail("\($0)") }
            XCTAssertTrue(name.contains(base.name), name)
        }
        // Only a low-pass left: a sweep would start at 30 Hz.
        let lowPassOnly: (inout RoutedWay) -> Void = { way in
            way.highPass = nil
            way.lowPass = base.ways[0].lowPass
        }
        for role in [DriverRole.tweeter, .midrange] {
            XCTAssertThrowsError(try plan(true) { lowPassOnly(&$0); $0.role = role }, "\(role)") {
                guard case .driverNeedsHighPass(let name)? = $0 as? SpeakerMeasurementLabRoutedWayError else { return XCTFail("\($0)") }
                XCTAssertTrue(name.contains(base.name), name)
            }
        }
        // A 20 Hz high-pass protects a full-range speaker's cone, not a tweeter nobody named.
        let subsonic: (inout RoutedWay) -> Void = { way in
            way.lowPass = nil
            way.highPass?.cornerHz = 20
        }
        for (role, guessed) in [(nil, false), (DriverRole.fullRange, true), (.tweeter, true), (.woofer, true)] {
            XCTAssertThrowsError(try plan(true) { subsonic(&$0); $0.role = role; $0.roleInferred = guessed }) {
                guard case .driverTypeUnknown(let name)? = $0 as? SpeakerMeasurementLabRoutedWayError else { return XCTFail("\($0)") }
                XCTAssertTrue(name.contains(base.name), name)
            }
        }
        XCTAssertNoThrow(try plan(true) { subsonic(&$0); $0.role = .fullRange; $0.lowestSafeHz = nil })
        for role in [DriverRole.tweeter, .midrange] {
            XCTAssertThrowsError(try plan(true) { subsonic(&$0); $0.role = role; $0.lowestSafeHz = nil }, "\(role)") {
                guard case .driverNeedsHighPass? = $0 as? SpeakerMeasurementLabRoutedWayError else { return XCTFail("\($0)") }
            }
        }
        XCTAssertThrowsError(try plan(true, 0) { $0.roleInferred = true }, "a guessed driver type is not a known one")
        // One device keeps its rule, except for a named tweeter with no high-pass.
        XCTAssertThrowsError(try plan(false) { lowPassOnly(&$0) })
        XCTAssertNoThrow(try plan(false, 0) { $0.roleInferred = true })
        XCTAssertThrowsError(try plan(false) { $0.limiter = nil }) {
            XCTAssertEqual($0 as? SpeakerMeasurementLabRoutedWayError, .wayNotProtected)
        }
    }

    // MARK: G21, G22: a driver's pass in the setup, the optimizer and the Quiet Zone survey

    func testTheDriverPassRunsOnTheGroupAndRefusesBeforeItStopsPlayback() throws {
        for rate in Self.rates {
            let (rig, left) = try activeGroupRig(rate: rate)
            defer { rig.tearDown() }
            let acquisition = try rig.calibration.prepareWayPass(wayID: left.ways[1].id)
            XCTAssertEqual(acquisition.binding.physicalOutputChannelIndex, 3, "\(rate)")
            XCTAssertEqual(acquisition.binding.carrierRoutePlan.referenceDeviceUID, Self.first, "\(rate)")
        }
    }

    func testTheOptimizerMeasuresAGroupsSpeakersAndRefusesAnActiveOne() async throws {
        for rate in Self.rates {
            let rig = try setupRig(rate: rate)
            defer { rig.tearDown() }
            walkToMeasure(rig)
            let late = Int(rate * 0.004)
            var channels: [UInt32] = []
            let optimizer = SpeakerOptimizerMeasurementController(
                engine: rig.engine, profiles: rig.profiles, microphone: rig.microphone,
                store: SpeakerOptimizerMeasurementSetStore(rootDirectory: rig.root.appendingPathComponent("optimizer")),
                transportFactory: { _, _, _, inputChannel, program, channel in
                    try MainActor.assumeIsolated { () throws -> ReferenceRoomTransport in
                        channels.append(channel)
                        let transport = try ReferenceRoomTransport(
                            program: program, inputChannel: inputChannel, outputChannel: channel,
                            room: ReferenceRoom(
                                delayFrames: Int(rate * 0.006) + (channel >= 2 ? late : 0), resonanceHz: 90, gainDB: 0))
                        return transport
                    }
                })
            optimizer.groupLatencySeconds = { $0.uid == Self.second ? Double(late) / rate : 0 }
            try optimizer.startOrResumeBaselineSession(positions: [MultichannelCalibrationSeat(name: "Seat")])
            while optimizer.nextStep != nil {
                try optimizer.beginNextMeasurement()
                let finished = try await optimizer.finishMeasurementIfComplete()
                XCTAssertTrue(finished)
            }
            XCTAssertEqual(Set(channels), [0, 1, 2], "\(rate): left, right and the sub on the second device")
            let captures = try XCTUnwrap(optimizer.measurementSet?.captures)
            func arrival(_ source: MultichannelCalibrationSource) -> Double {
                captures.first { $0.source == source }?.quality.directArrivalSeconds ?? -1
            }
            let compensated = flags.isEnabled(.clockSync)
            XCTAssertEqual(
                arrival(.subwoofer(0)) - arrival(.speaker(.frontLeft)), compensated ? 0 : Double(late) / rate,
                accuracy: 2 / rate, "\(rate): the sub's device offset is taken out when playback takes it out")
        }
        let (rig, left) = try activeGroupRig(rate: 48_000)
        defer { rig.tearDown() }
        let optimizer = SpeakerOptimizerMeasurementController(
            engine: rig.engine, profiles: rig.profiles, microphone: rig.microphone,
            store: SpeakerOptimizerMeasurementSetStore(rootDirectory: rig.root.appendingPathComponent("optimizer")))
        XCTAssertThrowsError(try optimizer.startOrResumeBaselineSession(positions: [MultichannelCalibrationSeat(name: "Seat")])) {
            XCTAssertEqual($0 as? OutputGroupMeasurementIssue, .activeSpeaker(left.name))
        }
    }

    private final class SilentMonitor: AmbientMonitorTransporting {
        let sampleRate: Double
        init(rate: Double) { sampleRate = rate }
        func start() throws {}
        func stop() {}
        func readAvailableFrames(maximumFrames: Int) throws -> [Float] { [] }
        func discardBufferedFrames() {}
    }

    private final class FinishedTransport: MultichannelCalibrationTransporting {
        func start() throws {}
        func snapshot() -> N60TargetedRoomMeasurementBridgeSnapshot? {
            var s = N60TargetedRoomMeasurementBridgeSnapshot()
            s.frameCursor = 100
            s.totalFrameCount = 100
            s.complete = true
            return s
        }
        func finishAndMaterialize() throws -> MultichannelCalibrationCapture { .init(samples: [Float](repeating: 0, count: 64)) }
        func cancel() {}
    }

    private final class PassLog: @unchecked Sendable {
        struct Pass { var reference: String; var primary: UInt32; var peak: Float; var lanes: [MultichannelLaneProgram] }
        private let lock = NSLock()
        private var stored: [Pass] = []
        var passes: [Pass] { lock.withLock { stored } }
        func add(_ pass: Pass) { lock.withLock { stored.append(pass) } }
    }

    /// The Quiet Zone bass-path survey through a group: the pair on one device, the sub on the other.
    private func survey(_ rig: OfflineSetupRig, log: PassLog, latency: Double?) throws -> (QuietZoneFeedForwardSurveyController, ActiveQuietZoneController) {
        let rate = rig.rate
        let projects = RoomCorrectionProjectController(
            profiles: rig.profiles, store: RoomCorrectionProjectStore(rootDirectory: rig.root.appendingPathComponent(UUID().uuidString)))
        try projects.startNewProject()
        var project = try XCTUnwrap(projects.project)
        project.microphone = RoomCorrectionMicrophone(stableID: OfflineSetupRig.inputUID, displayName: "Mic")
        try projects.adoptProject(project)
        let quietZone = ActiveQuietZoneController(
            engine: rig.engine, profiles: rig.profiles, ambient: AmbientCompensationController(
                engine: rig.engine, profiles: rig.profiles, microphone: rig.microphone, projects: projects,
                transportFactory: { _, _ in SilentMonitor(rate: rate) }))
        quietZone.subAwareAncEnabled = true
        var impulse = [Float](repeating: 0, count: Int(rate * 0.5))
        impulse[Int(rate * 0.004)] = 0.3
        let channel = RoomCorrectionChannelMeasurement(
            capturedAt: Date(), rawCapture: [0], impulseResponse: impulse, transferFunction: nil,
            quality: RoomCorrectionMeasurementQuality(clipped: false, estimatedSNRDB: 45, sweepComplete: true))
        let survey = QuietZoneFeedForwardSurveyController(
            quietZone: quietZone, calibration: rig.microphone,
            defaults: try XCTUnwrap(UserDefaults(suiteName: "E39S6c-\(UUID().uuidString)")),
            multibusTransportFactory: { route, _, _, _, _, primary, samples, lanes in
                log.add(.init(reference: route.referenceDeviceUID, primary: primary, peak: samples.map(abs).max() ?? 0, lanes: lanes))
                return FinishedTransport()
            },
            multibusAnalysisOperation: { _, _, _ in channel }, settlingSecondsOverride: 0)
        survey.groupLatencySeconds = { $0.uid == Self.second ? latency : 0 }
        return (survey, quietZone)
    }

    func testTheQuietZoneSurveyMeasuresAGroupInStepAndArmsNothingAtEveryRate() async throws {
        try requireGraduated(.clockSync)
        for rate in Self.rates {
            var starts: [Double] = []
            for latency in [nil, 0.004] as [Double?] {
                let rig = try setupRig(rate: rate)
                defer { rig.tearDown() }
                walkToMeasure(rig)
                let log = PassLog(), (survey, quietZone) = try survey(rig, log: log, latency: latency)
                survey.measureSubPath()
                XCTAssertEqual(survey.activity, .measuringLeakage(progress: 0), "\(rate): \(survey.message)")
                for _ in 0..<600 where survey.activity != .idle { try await Task.sleep(nanoseconds: 50_000_000) }
                XCTAssertEqual(log.passes.map(\.primary), [0, 1], "\(rate): \(survey.message)")
                XCTAssertTrue(log.passes.allSatisfy { $0.reference == Self.first }, "\(rate)")
                XCTAssertTrue(log.passes.allSatisfy { $0.lanes.map(\.outputChannelIndex) == [2] }, "\(rate): the sub on the second device")
                let limit = pow(10, rig.microphone.sweepLevelDBFS / 20) * 1.001
                for pass in log.passes {
                    XCTAssertLessThanOrEqual(Double(pass.peak), limit, "\(rate): never louder than the agreed sweep")
                    XCTAssertLessThanOrEqual(Double(pass.lanes[0].samples.map(abs).max() ?? 1), limit * 1.01, "\(rate)")
                }
                let lane = log.passes[0].lanes[0]
                // Where the lane's energy sits, so a fractional shift inside the samples counts too.
                let energy = lane.samples.reduce(0.0) { $0 + Double($1 * $1) }
                let centre = lane.samples.enumerated().reduce(0.0) { $0 + Double($1.offset) * Double($1.element * $1.element) } / energy
                starts.append(Double(lane.startFrame) + centre)
                XCTAssertFalse(quietZone.arm.isArmed, "\(rate)")
                XCTAssertEqual(rig.engine.lifecycleState, .idle, "\(rate)")
            }
            // The second device plays 4 ms late, so its lane is sent 4 ms early.
            XCTAssertEqual(starts[1] - starts[0], -0.004 * rate, accuracy: 1, "\(rate)")
        }
        let (rig, left) = try activeGroupRig(rate: 48_000)
        defer { rig.tearDown() }
        let log = PassLog(), (survey, _) = try survey(rig, log: log, latency: nil)
        survey.measureSubPath()
        XCTAssertEqual(survey.activity, .idle)
        XCTAssertTrue(log.passes.isEmpty)
        XCTAssertTrue(survey.message.contains(left.name), survey.message)
    }

    /// The bass split plays the sub louder by its level setting. The sweep starts that much lower, on every output alike.
    func testABoostedSubwooferNeverPlaysTheSurveyAboveTheAgreedLevelAtEveryRate() async throws {
        try requireGraduated(.clockSync)
        for rate in Self.rates {
            var peaks: [Double: (main: Double, sub: Double)] = [:]
            for gain in [0.0, 12] {
                let rig = try setupRig(rate: rate)
                defer { rig.tearDown() }
                walkToMeasure(rig)
                var bass = rig.engine.bassManagementConfiguration
                bass.subGainDB = gain
                try rig.engine.replaceBassManagementConfiguration(bass)
                let log = PassLog(), (survey, _) = try survey(rig, log: log, latency: nil)
                survey.measureSubPath()
                for _ in 0..<600 where survey.activity != .idle { try await Task.sleep(nanoseconds: 50_000_000) }
                XCTAssertEqual(log.passes.count, 2, "\(rate): \(survey.message)")
                let limit = pow(10, rig.microphone.sweepLevelDBFS / 20) * 1.01
                for pass in log.passes {
                    let main = Double(pass.peak), sub = Double(pass.lanes[0].samples.map(abs).max() ?? 1)
                    XCTAssertLessThanOrEqual(main, limit, "\(rate), \(gain) dB")
                    XCTAssertLessThanOrEqual(sub, limit, "\(rate), \(gain) dB")
                    peaks[gain] = (main, sub)
                }
            }
            let flat = try XCTUnwrap(peaks[0]), boosted = try XCTUnwrap(peaks[12])
            XCTAssertEqual(boosted.sub / flat.sub, 1, accuracy: 0.01, "\(rate)")
            XCTAssertEqual(boosted.main / flat.main, pow(10, -12.0 / 20), accuracy: 0.01, "\(rate)")
        }
        let base = RoomCorrectionSweepSettings(sampleRate: 48_000)
        var bass = BassManagementConfiguration()
        bass.subGainDB = 12
        bass.enabled = false
        XCTAssertEqual(ThroughFeedSweepPlanner.keepingAgreedLevel(base, through: bass), base, "no split, nothing to lower")
        bass.enabled = true
        XCTAssertEqual(ThroughFeedSweepPlanner.keepingAgreedLevel(base, through: bass).levelDBFS, base.levelDBFS - 12)
        bass.subGainDB = -12
        XCTAssertEqual(ThroughFeedSweepPlanner.keepingAgreedLevel(base, through: bass), base, "a quieter sub never raises the sweep")
    }

    // MARK: G23 (part 2): a layout with an LFE

    /// The arrangement and the route number the lanes of such a layout differently until part 2, so no sweep may start: it
    /// could reach another speaker than the one asked for.
    func testAFiveOneGroupIsRefusedRatherThanSweptOnTheWrongSpeaker() throws {
        let layout = OutputProgramLayout.fiveOne
        for subs in [[], [ep(Self.second, 5)]] {
            let rig = try setupRig(rate: 48_000, channels: 6)
            defer { rig.tearDown() }
            let speakers = layout.roles.enumerated().filter { subs.isEmpty || $0.element != .lowFrequencyEffects }.map { index, role in
                ArrangedSpeaker(role: role, feed: .direct(
                    index < 4 ? ep(Self.first, UInt32(index)) : ep(Self.second, UInt32(index - 4))))
            }
            let arrangement = SystemArrangement(
                outputs: SystemOutputs(group: group([Self.first, Self.second], leader: Self.first, channels: 6)), layout: layout,
                bass: subs.isEmpty ? .fullRange : .dspToSubOutputs, subwooferCount: subs.count, subOutputs: subs, speakers: speakers)
            let compiled = try SystemArrangementCompiler.compile(arrangement, allowsOutputGroups: true).get()
            try enableBassManagement(compiled.bassManagementEnabled, in: rig.engine)
            rig.engine.setOutputGroup(arrangement.outputs.group)
            try rig.engine.replaceSpeakerRoutingConfiguration(try XCTUnwrap(compiled.speakerRouting))
            XCTAssertThrowsError(try rig.engine.measurementRoutePlan())
            XCTAssertThrowsError(try rig.engine.measurementLabRoutePlan(for: .speaker(.sideLeft)))
        }
    }

    // MARK: G24: the EQ a speaker keeps

    func testAKeptShelfIsInWhatTheCorrectionIsDesignedFromAndNotInTheSweepAtEveryRate() async throws {
        let shelf = RoutingEQSection(type: 1, frequencyHz: 200, gainDB: 6, q: 0.7)
        let calibrationBand = RoutingEQSection(type: 0, frequencyHz: 1_000, gainDB: -6, q: 1)
        for rate in Self.rates {
            var responses: [[Double]] = [], feeds: [[Float]] = []
            for eq in [[], [shelf, calibrationBand]] {
                let rig = try setupRig(rate: rate)
                defer { rig.tearDown() }
                walkToMeasure(rig)
                var routing = try XCTUnwrap(rig.engine.speakerRoutingConfiguration)
                routing.speakers[0].ways[0].eq = eq
                try rig.profiles.replaceSelectedSystemSpeakerRouting(routing)
                let kept = OutputGroupMeasurement.keptEQ(of: routing.speakers[0])
                XCTAssertEqual(kept?.sections, eq.isEmpty ? nil : [shelf], "\(rate): a calibration band is redesigned, not kept")
                let made = MadeTransports()
                rig.transports.configure = { transport in MainActor.assumeIsolated { made.all.append(transport) } }
                await rig.model.measureAll()
                XCTAssertNil(rig.model.measureProgress.next, rig.model.message ?? "")
                let channel = try XCTUnwrap(rig.calibration.measurements.first { $0.source == .speaker(.frontLeft) }?.channel)
                responses.append([60.0, 5_000].map { level(channel.impulseResponse, hz: $0, rate: rate) })
                feeds.append(try XCTUnwrap(made.all.first { $0.outputChannel == 0 }).playedSweep)
            }
            XCTAssertEqual(feeds[0], feeds[1], "\(rate): the sweep itself is unchanged")
            let low = responses[1][0] - responses[0][0], high = responses[1][1] - responses[0][1]
            XCTAssertEqual(low - high, 6, accuracy: 0.6, "\(rate): the shelf's 6 dB is in the measurement")
            XCTAssertEqual(high, 0, accuracy: 0.6, "\(rate)")
        }
    }

    func testOneDeviceAddsNoKeptEQ() throws {
        let rig = try setupRig(rate: 48_000)
        defer { rig.tearDown() }
        walkToMeasure(rig)
        var routing = try XCTUnwrap(rig.engine.speakerRoutingConfiguration)
        routing.speakers[0].ways[0].eq = [RoutingEQSection(type: 1, frequencyHz: 200, gainDB: 6, q: 0.7)]
        try rig.profiles.replaceSelectedSystemSpeakerRouting(routing)
        let plan = try XCTUnwrap(try rig.engine.measurementRoutePlan())
        XCTAssertNotNil(rig.engine.measurementOffset(
            ofPhysicalChannel: 0, routePlan: plan, sampleRate: 48_000, latencySeconds: { _ in 0 }, forDesign: true).keptEQ)
        XCTAssertNil(rig.engine.measurementOffset(
            ofPhysicalChannel: 0, routePlan: plan, sampleRate: 48_000, latencySeconds: { _ in 0 }).keptEQ)
        flags.setEnabled(false, for: .multiDAC)
        XCTAssertEqual(rig.engine.measurementOffset(
            ofPhysicalChannel: 0, routePlan: plan, sampleRate: 48_000, latencySeconds: { _ in 0 }, forDesign: true), .none)
    }

    // MARK: G25: the summary

    private func summary(speakers: Int = 2, subs: Int = 1) -> MultichannelCalibrationDeploymentSummary {
        MultichannelCalibrationDeploymentSummary(
            measuredAt: Date(timeIntervalSince1970: 1_000), deployedAt: Date(timeIntervalSince1970: 2_000), seatCount: 3,
            speakerCount: speakers, subwooferCount: subs, targetName: "Harman", sampleRate: 48_000)
    }

    func testTheCalibrationSummaryIsStoredWithTheGroupShownAndDroppedWhenItNoLongerFits() throws {
        let rig = try setupRig(rate: 48_000)
        defer { rig.tearDown() }
        walkToMeasure(rig)
        XCTAssertNil(rig.engine.groupCalibrationSummary)
        let routing = try XCTUnwrap(rig.engine.speakerRoutingConfiguration)
        var applied = try XCTUnwrap(try rig.engine.measurementGroupProfile())
        applied.subwooferAssignments[0].calibration?.gainDB = -3
        applied.calibrationSummary = summary()
        let calibrated = try OutputGroupMeasurement.writing(applied, into: routing)
        try rig.profiles.replaceSelectedSystemSpeakerRouting(calibrated)
        let shown = try XCTUnwrap(rig.engine.groupCalibrationSummary)
        XCTAssertEqual(shown, summary())
        let line = OutputGroupCalibrationText.line(shown)
        XCTAssertTrue(line.contains("Harman") && line.contains("2 speakers and 1 sub") && line.contains("3 seats"), line)

        let stored = try JSONDecoder().decode(SpeakerRoutingConfiguration.self, from: JSONEncoder().encode(calibrated))
        XCTAssertEqual(stored, calibrated)
        XCTAssertNil(try OutputGroupMeasurement.restoringCalibration(of: routing, in: calibrated).measuredCalibration,
                     "undoing the calibration takes its label away")

        var other = calibrated
        other.measuredCalibration = summary(speakers: 5)
        try rig.profiles.replaceSelectedSystemSpeakerRouting(other)
        XCTAssertNil(rig.engine.groupCalibrationSummary, "a summary for other speakers is not shown")
        flags.setEnabled(false, for: .multiDAC)
        XCTAssertNil(rig.engine.groupCalibrationSummary)
    }

    func testAnOldRoutingLoadsAndAnUnreadableSummaryDoesNotLoseTheSpeakers() throws {
        var routing = SpeakerRoutingConfiguration(speakers: [try speaker(.fullRange, .left, [ep("A", 0)])])
        let before = try JSONEncoder().encode(routing)
        XCTAssertFalse(String(decoding: before, as: UTF8.self).contains("measuredCalibration"))
        XCTAssertEqual(try JSONDecoder().decode(SpeakerRoutingConfiguration.self, from: before), routing)
        routing.measuredCalibration = summary()
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(routing)) as? [String: Any])
        json["measuredCalibration"] = ["schemaVersion": "later"]
        let damaged = try JSONDecoder().decode(SpeakerRoutingConfiguration.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(damaged.measuredCalibration)
        XCTAssertEqual(damaged.speakers, routing.speakers)
    }

    // MARK: G26: a leader with no speaker

    func testALeaderThatDrivesNoSpeakerGivesTheClockAndTheSweepReachesTheOtherDevice() throws {
        for rate in Self.rates {
            let rig = try setupRig(rate: rate)
            defer { rig.tearDown() }
            let outputs = group([Self.first, Self.second], leader: Self.first)
            rig.engine.setOutputGroup(outputs)
            var routing = SpeakerRoutingConfiguration(speakers: [
                try speaker(.fullRange, .left, [ep(Self.second, 0)]), try speaker(.fullRange, .right, [ep(Self.second, 1)])])
            routing.outputGroup = outputs
            try rig.engine.replaceSpeakerRoutingConfiguration(routing)
            let measured = try XCTUnwrap(try rig.engine.measurementRoutePlan())
            XCTAssertEqual(measured.referenceDeviceUID, Self.first, "\(rate)")
            XCTAssertEqual(Array(measured.programPhysicalChannels.prefix(2)), [2, 3], "\(rate)")
            // Only a measurement asks for a silent leader; playback refuses it, whoever holds the group (G119).
            for (silent, own) in [(true, outputs), (true, nil), (false, outputs), (false, nil)] as [(Bool, OutputGroup?)] {
                routing.outputGroup = own
                let plan = try? routing.makeLivePlan(
                    programLayout: .stereo, availableDevices: rig.engine.outputDevices, sampleRate: rate,
                    selectedOutputUID: Self.first, bassManagementEnabled: false, allowsSilentReference: silent)
                XCTAssertEqual(plan != nil, silent, "\(rate)")
            }
            routing.outputGroup = outputs
            flags.setEnabled(false, for: .multiDAC)
            XCTAssertThrowsError(try routing.makeLivePlan(
                programLayout: .stereo, availableDevices: rig.engine.outputDevices, sampleRate: rate,
                selectedOutputUID: Self.first, bassManagementEnabled: false, allowsSilentReference: true), "\(rate): refused with the flag off, as before")
            flags.setEnabled(true, for: .multiDAC)
        }
    }

    // MARK: G47: the measured offset

    private final class Catalog: OutputDeviceCataloging {
        var devices: [AudioOutputDevice]
        init(_ devices: [AudioOutputDevice]) { self.devices = devices }
        func outputDevices() throws -> [AudioOutputDevice] { devices }
    }

    private final class Inputs: InputDeviceCataloging {
        var devices: [AudioInputDevice]
        init(_ devices: [AudioInputDevice]) { self.devices = devices }
        func inputDevices() throws -> [AudioInputDevice] { devices }
    }

    private func device(_ id: UInt32, _ uid: String, _ name: String, rate: Double) -> AudioOutputDevice {
        AudioOutputDevice(
            deviceID: id, uid: uid, name: name, nominalSampleRate: rate,
            availableSampleRateRanges: [.init(minimum: 44_100, maximum: 384_000)], outputChannelCount: 2)
    }

    /// An engine as the app makes it, with the per-Mac store, playing a stereo pair across two devices.
    private func engine(
        _ defaults: UserDefaults, rate: Double, catalog: Catalog? = nil
    ) throws -> AudioIOEngine {
        let engine = AudioIOEngine(
            deviceCatalog: catalog ?? Catalog([device(1, "A", "Desk DAC", rate: rate), device(2, "B", "Second DAC", rate: rate)]),
            masterVolumeStore: UserDefaultsMasterVolumeStore(defaults: defaults))
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: "A")
        engine.setOutputGroup(group(["A", "B"], leader: "A"))
        try engine.replaceSpeakerRoutingConfiguration(SpeakerRoutingConfiguration(speakers: [
            try speaker(.fullRange, .left, [ep("A", 0)]), try speaker(.fullRange, .right, [ep("B", 0)])]))
        return engine
    }

    private func offsets(rate: Double, seconds: Double) -> DeviceOffsetTable {
        var table = DeviceOffsetTable()
        table.storeAggregate(AggregateOffsetRecord(
            referenceUID: "A", deviceUID: "B", sampleRate: rate, offsetSeconds: seconds, spreadFrames: 0.1,
            measuredAt: Date(timeIntervalSince1970: 100)))
        return table
    }

    func testAnOffsetIsKeptWithoutAProfileAndSurvivesApplyingTheSpeakersAndARelaunch() throws {
        let suite = "E39S6c-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for rate in Self.rates {
            let engine = try engine(defaults, rate: rate)
            XCTAssertNil(engine.outputDeviceProfileConfiguration)
            engine.commitDeviceOffsets(offsets(rate: rate, seconds: 0.004), because: "test")
            XCTAssertNil(engine.outputDeviceProfileConfiguration, "\(rate): no profile is made for it")
            func stored(_ engine: AudioIOEngine) -> Double? {
                engine.storedDeviceOffsets?.aggregateOffsetSeconds(referenceUID: "A", deviceUID: "B", sampleRate: rate)
            }
            XCTAssertEqual(stored(engine) ?? 0, 0.004, accuracy: 1e-9, "\(rate)")
            // What applying the speakers of a group does: the profile goes, the routing is replaced.
            try engine.replaceSpeakerRoutingConfiguration(SpeakerRoutingConfiguration(speakers: [
                try speaker(.fullRange, .left, [ep("A", 1)]), try speaker(.fullRange, .right, [ep("B", 1)])]))
            XCTAssertEqual(stored(engine) ?? 0, 0.004, accuracy: 1e-9, "\(rate)")
            XCTAssertEqual(stored(try self.engine(defaults, rate: rate)) ?? 0, 0.004, accuracy: 1e-9, "\(rate): after a relaunch")
        }
        // The other rates' records are all still there.
        let kept = try XCTUnwrap(UserDefaultsMasterVolumeStore(defaults: defaults).deviceOffsetTable())
        XCTAssertEqual(kept.aggregateRecords?.count, Self.rates.count)
    }

    func testOneDeviceOrTheFlagOffKeepsTheOffsetInTheProfile() throws {
        let suite = "E39S6c-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        flags.setEnabled(false, for: .multiDAC)
        let engine = try engine(defaults, rate: 48_000)
        engine.commitDeviceOffsets(offsets(rate: 48_000, seconds: 0.004), because: "test")
        XCTAssertEqual(engine.outputDeviceProfileConfiguration?.deviceOffsets, offsets(rate: 48_000, seconds: 0.004))
        XCTAssertNil(UserDefaultsMasterVolumeStore(defaults: defaults).deviceOffsetTable(), "nothing written with the flag off")
    }

    func testANewerOffsetWinsWhenTwoTablesMeet() {
        var old = offsets(rate: 48_000, seconds: 0.001), new = DeviceOffsetTable()
        new.storeAggregate(AggregateOffsetRecord(
            referenceUID: "A", deviceUID: "B", sampleRate: 48_000, offsetSeconds: 0.002, spreadFrames: 0.1,
            measuredAt: Date(timeIntervalSince1970: 200)))
        old.storeStartBaseline(StartOffsetBaseline(
            leaderUID: "A", leaderRate: 48_000, memberUID: "B", memberRate: 48_000, seconds: 0.003, measured: true,
            storedAt: Date(timeIntervalSince1970: 5)))
        for merged in [old.merged(with: new), new.merged(with: old)] {
            XCTAssertEqual(merged.aggregateOffsetSeconds(referenceUID: "A", deviceUID: "B", sampleRate: 48_000), 0.002)
            XCTAssertEqual(merged.startBaselines?.count, 1)
        }
    }

    // MARK: G49: the path that plays

    func testChangingHowTheDevicesAreKeptInTimeMarksTheAlignmentStale() throws {
        try requireGraduated(.clockSync)
        let rig = try setupRig(rate: 48_000)
        defer { rig.tearDown() }
        walkToMeasure(rig)
        func stamp() -> SystemCalibrationStamp {
            SystemCalibrationStamp(
                outputUID: Self.first, arrangement: rig.model.arrangement, outputRouting: nil,
                speakerRouting: rig.engine.speakerRoutingConfiguration, bass: rig.engine.bassManagementConfiguration)
        }
        flags.setEnabled(true, for: .clockSync)
        let recorded = stamp()
        XCTAssertEqual(recorded.clockPath, .satellites)
        XCTAssertEqual(stamp().changes(from: recorded), [])
        flags.setEnabled(false, for: .clockSync)
        XCTAssertEqual(stamp().clockPath, .aggregate)
        XCTAssertEqual(stamp().changes(from: recorded), [.clockPath])
        XCTAssertFalse(SystemCalibrationChange.clockPath.reason.isEmpty)
        var older = recorded
        older.clockPath = nil
        XCTAssertEqual(stamp().changes(from: older), [], "a stamp from before says nothing about the path")
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(older), as: UTF8.self).contains("clockPath"))
        flags.setEnabled(false, for: .multiDAC)
        XCTAssertNil(stamp().clockPath)
        // The label of a calibration is not a change of the speakers.
        flags.setEnabled(true, for: .multiDAC)
        flags.setEnabled(true, for: .clockSync)
        var labelled = try XCTUnwrap(rig.engine.speakerRoutingConfiguration)
        labelled.measuredCalibration = summary()
        try rig.profiles.replaceSelectedSystemSpeakerRouting(labelled)
        XCTAssertEqual(stamp().changes(from: recorded), [])
    }

    func testAGroupTooLargeForSatellitesKeepsItsOffsetInTheCapture() throws {
        try requireGraduated(.clockSync)
        flags.setEnabled(true, for: .clockSync)
        let count = Int(N60_SATELLITE_MAX_SLOTS) + 2
        let rig = try OfflineSetupRig(
            rate: 48_000, seats: 1, outputChannels: 2,
            extraOutputs: (1..<count).map { (uid: "extra-\($0)", name: "Extra \($0)", channels: 2, rates: nil) })
        defer { rig.tearDown() }
        func correction(members: Int) throws -> MeasurementOffsetCorrection {
            let uids = [Self.first] + (1..<members).map { "extra-\($0)" }
            try enableBassManagement(members > 2, in: rig.engine)
            rig.engine.setOutputGroup(group(uids, leader: Self.first))
            var speakers = [try speaker(.fullRange, .left, [ep(Self.first, 0)]), try speaker(.fullRange, .right, [ep("extra-1", 0)])]
            for (index, uid) in uids.dropFirst(2).enumerated() {
                speakers.append(try OutputSpeakerBuilder.make(
                    type: .subwoofer, position: .sub, name: nil, subIndex: index, endpoints: [ep(uid, 0)]))
            }
            try rig.engine.replaceSpeakerRoutingConfiguration(SpeakerRoutingConfiguration(speakers: speakers))
            let plan = try XCTUnwrap(try rig.engine.measurementRoutePlan())
            return rig.engine.measurementOffset(
                ofPhysicalChannel: 2, routePlan: plan, sampleRate: 48_000, latencySeconds: { $0.uid == Self.first ? 0 : 0.003 })
        }
        XCTAssertEqual(try correction(members: 2).offsetSeconds, 0.003, accuracy: 1e-9)
        XCTAssertEqual(try correction(members: count), .none)
    }

    // MARK: G48: a device goes away

    func testTheWatchNamesWhatStoppedAndNeverInterruptsARunningTake() {
        func fresh() -> MeasurementProgressWatch {
            .init(outputs: [.init(uid: "A", name: "Desk DAC"), .init(uid: "B", name: "Second DAC")],
                  input: .init(uid: "mic", name: "UMIK"), now: 0)
        }
        func check(
            _ watch: inout MeasurementProgressWatch, _ cursor: UInt64, _ time: Double, listed: Set<String> = ["A", "B"],
            present: Set<String>? = ["A", "B"], inputs: Set<String>? = ["mic"]
        ) -> MeasurementInterruption? {
            watch.check(cursor: cursor, at: time, outputUIDs: listed, freshOutputUIDs: { present }, inputUIDs: { inputs })
        }
        var watch = fresh()
        XCTAssertNil(check(&watch, 0, 5.9), "an aggregate may take a while to start")
        XCTAssertEqual(check(&watch, 0, 6.1), .stalled)
        watch = fresh()
        for step in 1...100 { XCTAssertNil(check(&watch, UInt64(step * 512), Double(step))) }
        XCTAssertNil(check(&watch, 51_200, 101.9))
        XCTAssertEqual(check(&watch, 51_200, 102.1, present: ["A"]), .outputGone("Second DAC"))
        XCTAssertEqual(check(&watch, 51_200, 102.1, inputs: []), .microphoneGone("UMIK"))
        XCTAssertEqual(check(&watch, 51_200, 102.1, present: nil, inputs: nil), .stalled)
        XCTAssertEqual(check(&watch, 60_000, 102.2, listed: ["B"]), .outputGone("Desk DAC"), "the app already knows: at once")
        for reason in [MeasurementInterruption.outputGone("Second DAC"), .microphoneGone("UMIK"), .stalled] {
            XCTAssertTrue(reason.errorDescription?.contains("measure again") == true)
        }
        watch.restart(now: 200)
        XCTAssertNil(check(&watch, 0, 205))
    }

    /// A take whose audio stops after `frames`.
    private final class StuckTransport: MultichannelCalibrationTransporting {
        var cursor: UInt64 = 0
        private(set) var cancelled = false
        func start() throws {}
        func snapshot() -> N60TargetedRoomMeasurementBridgeSnapshot? {
            var s = N60TargetedRoomMeasurementBridgeSnapshot()
            s.frameCursor = UInt32(cursor)
            s.totalFrameCount = 100_000
            return s
        }
        func finishAndMaterialize() throws -> MultichannelCalibrationCapture { .init(samples: [0]) }
        func cancel() { cancelled = true }
    }

    func testARoomCorrectionTakeEndsWithTheNameOfTheDeviceThatWentAway() throws {
        let suite = "E39S6c-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let all = [device(1, "A", "Desk DAC", rate: 48_000), device(2, "B", "Second DAC", rate: 48_000)]
        let mic = AudioInputDevice(
            deviceID: 3, uid: "mic", name: "UMIK", nominalSampleRate: 48_000,
            availableSampleRateRanges: [.init(minimum: 44_100, maximum: 384_000)])
        enum Loss { case output, microphone, nothing }
        for (loss, wanted) in [(Loss.output, MeasurementInterruption.outputGone("Second DAC")),
                               (.microphone, .microphoneGone("UMIK")), (.nothing, .stalled)] {
            let catalog = Catalog(all), inputs = Inputs([mic])
            let engine = try engine(defaults, rate: 48_000, catalog: catalog)
            let page = RoomCorrectionCalibrationController(
                engine: engine, inputCatalog: inputs, permissionClient: OfflinePermission(status: .authorized))
            page.prepareForUse()
            _ = try page.refreshInputDevices()
            page.selectInput(uid: "mic")
            page.groupLatencySeconds = { _ in nil }
            var now = 100.0
            page.measurementClock = { now }
            let transport = StuckTransport()
            page.groupTransportFactory = { _ in transport }
            try page.beginMeasurement()
            transport.cursor = 48_000
            now += 1
            XCTAssertFalse(try page.finishMeasurementIfComplete())
            switch loss {
            case .output: catalog.devices.removeLast()
            case .microphone: inputs.devices = []
            case .nothing: break
            }
            now += 1.9
            XCTAssertFalse(try page.finishMeasurementIfComplete(), "two seconds without audio, not one missed poll")
            now += 0.2
            XCTAssertThrowsError(try page.finishMeasurementIfComplete()) { XCTAssertEqual($0 as? MeasurementInterruption, wanted) }
            XCTAssertTrue(transport.cancelled)
            XCTAssertNotEqual(page.state, .measuring)
            XCTAssertEqual(page.lastErrorDescription, wanted.errorDescription)
        }
    }

    // MARK: G51: naming the driver beside the measurement

    func testNamingADriverBesideTheMeasurementLetsItBeMeasured() throws {
        let rig = try setupRig(rate: 48_000)
        defer { rig.tearDown() }
        walkToMeasure(rig)
        XCTAssertEqual(rig.profiles.unnamedGroupDrivers, [], "the setup names what it wires")
        var routing = try XCTUnwrap(rig.engine.speakerRoutingConfiguration)
        routing.speakers[0].ways[0].role = nil
        routing.speakers[1].ways[0].roleInferred = true
        try rig.profiles.replaceSelectedSystemSpeakerRouting(routing)
        XCTAssertThrowsError(try rig.engine.measurementRoutePlan())
        let unnamed = rig.profiles.unnamedGroupDrivers
        XCTAssertEqual(unnamed.map(\.wayID), [routing.speakers[0].ways[0].id, routing.speakers[1].ways[0].id])

        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            let page = HostedPage(
                ProductionMultichannelCalibrationWorkspace(
                    engine: rig.engine, calibration: rig.calibration, microphone: rig.microphone,
                    profiles: rig.profiles, mode: .captureOnly), size: size)
            let card = HostedPage(
                ProductionMeasurementDriverTypeCard(profiles: rig.profiles).frame(width: size.width - 260), size: size)
            XCTAssertEqual(card.drawnControls.count, 3, "two type menus and one Confirm at \(size)")
            XCTAssertGreaterThan(page.drawnControls.count, 3, "\(size)")
            for hosted in [page, card] {
                for frame in hosted.drawnControls.map(hosted.frame) + hosted.controls.map({ hosted.frame($0.view) }) {
                    XCTAssertGreaterThanOrEqual(frame.minX, 0, "\(size)")
                    XCTAssertLessThanOrEqual(frame.maxX, size.width, "\(size)")
                }
            }
        }
        try rig.profiles.nameGroupDriver(unnamed[0], as: .fullRange)
        XCTAssertThrowsError(try rig.engine.measurementRoutePlan(), "one is still a guess")
        try rig.profiles.nameGroupDriver(unnamed[1], as: try XCTUnwrap(unnamed[1].suggestion))
        XCTAssertNotNil(try rig.engine.measurementRoutePlan())
        XCTAssertEqual(rig.profiles.unnamedGroupDrivers, [])
        // A tweeter named here is refused for a full-range sweep, not measured.
        var tweeter = try XCTUnwrap(rig.engine.speakerRoutingConfiguration)
        tweeter.speakers[0].ways[0].role = nil
        try rig.profiles.replaceSelectedSystemSpeakerRouting(tweeter)
        try? rig.profiles.nameGroupDriver(try XCTUnwrap(rig.profiles.unnamedGroupDrivers.first), as: .tweeter)
        XCTAssertThrowsError(try rig.engine.measurementRoutePlan())

        flags.setEnabled(false, for: .multiDAC)
        XCTAssertEqual(rig.profiles.unnamedGroupDrivers, [], "nothing appears for one device")
    }

    // MARK: Lanes on several devices

    func testALaneOnAnotherDeviceStartsWithTheSweepAtEveryRate() throws {
        for rate in Self.rates {
            var pulse = [Float](repeating: 0, count: 256)
            pulse[100] = 1
            let lane = MultichannelLaneProgram(samples: pulse, startFrame: 1_000, outputChannelIndex: 2)
            // The sweep's device plays 4 ms late, the lane's 1 ms: the lane waits the other 3 ms.
            let moved = try lane.aligned(
                from: .init(offsetSeconds: 0.001), to: .init(offsetSeconds: 0.004), sampleRate: rate)
            let peak = try XCTUnwrap(moved.samples.indices.max { abs(moved.samples[$0]) < abs(moved.samples[$1]) })
            XCTAssertEqual(Double(moved.startFrame + peak), 1_100 + 0.003 * rate, accuracy: 0.51, "\(rate)")
            XCTAssertEqual(moved.outputChannelIndex, 2)
            XCTAssertEqual(try lane.aligned(from: .none, to: .none, sampleRate: rate).startFrame, 1_000)
        }
        let lane = MultichannelLaneProgram(samples: [1], startFrame: 10, outputChannelIndex: 0)
        XCTAssertThrowsError(try lane.aligned(from: .init(offsetSeconds: 1), to: .none, sampleRate: 48_000)) {
            XCTAssertEqual($0 as? OutputGroupMeasurementIssue, .offsetTooLarge)
        }
    }
}
