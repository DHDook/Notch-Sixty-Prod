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
    override func tearDown() async throws {
        DriverPathForTests.release()
        flags.resetOverrides()
    }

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
                    return try rig.transports.make(program: program, inputChannel: inputChannel, outputChannel: channel)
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
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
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
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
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
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        for rate in Self.rates {
            let (rig, left) = try activeGroupRig(rate: rate)
            defer { rig.tearDown() }
            let acquisition = try rig.calibration.prepareWayPass(wayID: left.ways[1].id)
            XCTAssertEqual(acquisition.binding.physicalOutputChannelIndex, 3, "\(rate)")
            XCTAssertEqual(acquisition.binding.carrierRoutePlan.referenceDeviceUID, Self.first, "\(rate)")
        }
    }

    func testTheOptimizerMeasuresAGroupsSpeakersAndRefusesAnActiveOne() async throws {
        try requireGraduated(.multiDAC)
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
    private func survey(_ rig: OfflineSetupRig, log: PassLog, latency: Double?, transport: StuckTransport? = nil) throws -> (QuietZoneFeedForwardSurveyController, ActiveQuietZoneController) {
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
            defaults: try XCTUnwrap(UserDefaults(suiteName: testSuiteName("E39S6c-\(UUID().uuidString)"))),
            multibusTransportFactory: { route, _, _, _, _, primary, samples, lanes in
                log.add(.init(reference: route.referenceDeviceUID, primary: primary, peak: samples.map(abs).max() ?? 0, lanes: lanes))
                return transport ?? FinishedTransport()
            },
            multibusAnalysisOperation: { _, _, _ in channel }, settlingSecondsOverride: 0)
        survey.groupLatencySeconds = { $0.uid == Self.second ? latency : 0 }
        return (survey, quietZone)
    }

    func testTheQuietZoneSurveyMeasuresAGroupInStepAndArmsNothingAtEveryRate() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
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

    // MARK: G23: a layout with an LFE

    /// 5.1 on two six-channel devices: the first four roles on the first device, the surrounds on the second. With `managed`
    /// the LFE goes to a subwoofer on the second device's last channel; otherwise it has a speaker of its own.
    private func fiveOne(managed: Bool) -> SystemArrangement {
        let layout = OutputProgramLayout.fiveOne
        let subs = managed ? [ep(Self.second, 5)] : []
        let speakers = layout.roles.enumerated().filter { !managed || $0.element != .lowFrequencyEffects }.map { index, role in
            ArrangedSpeaker(role: role, feed: .direct(
                index < 4 ? ep(Self.first, UInt32(index)) : ep(Self.second, UInt32(index - 4))))
        }
        return SystemArrangement(
            outputs: SystemOutputs(group: group([Self.first, Self.second], leader: Self.first, channels: 6)), layout: layout,
            bass: managed ? .dspToSubOutputs : .fullRange, subwooferCount: subs.count, subOutputs: subs, speakers: speakers)
    }

    func testAFiveOneGroupIsSweptOnTheSpeakerAskedForAtEveryRate() throws {
        try requireGraduated(.multiDAC)
        for rate in Self.rates {
            for managed in [true, false] {
                let label = "\(rate) Hz, managed \(managed)"
                let rig = try setupRig(rate: rate, channels: 6)
                defer { rig.tearDown() }
                let arrangement = fiveOne(managed: managed)
                let compiled = try SystemArrangementCompiler.compile(arrangement, allowsOutputGroups: true).get()
                let routing = try XCTUnwrap(compiled.speakerRouting)
                XCTAssertEqual(routing.programLayout, .fiveOne, label)
                XCTAssertEqual(routing.speakers.filter { $0.source.kind == .program }.map(\.source.index).sorted(),
                               managed ? [0, 1, 2, 4, 5] : [0, 1, 2, 3, 4, 5], label)
                try enableBassManagement(compiled.bassManagementEnabled, in: rig.engine)
                rig.engine.setOutputGroup(arrangement.outputs.group)
                try rig.engine.replaceSpeakerRoutingConfiguration(routing)
                let plan = try XCTUnwrap(try rig.engine.measurementRoutePlan(), label)
                XCTAssertEqual(plan.programLayout, .fiveOne, label)
                for speaker in arrangement.speakers {
                    guard case .direct(let endpoint) = speaker.feed,
                          let lane = OutputProgramLayout.fiveOne.roles.firstIndex(of: speaker.role) else { return XCTFail(label) }
                    let physical = endpoint.channelIndex + (endpoint.deviceUID == Self.second ? 6 : 0)
                    XCTAssertEqual(plan.programPhysicalChannels[lane], physical, "\(label) \(speaker.role)")
                    let lab = try rig.engine.measurementLabRoutePlan(for: .speaker(speaker.role))
                    XCTAssertEqual(lab?.programPhysicalChannels[lane], physical, "\(label) \(speaker.role)")
                }
                if managed { XCTAssertEqual(plan.subwooferPhysicalChannels.first, 11, label) }

                // A calibration goes back to the speaker it was measured on, and its summary counts the same speakers.
                var profile = try XCTUnwrap(try rig.engine.measurementGroupProfile(), label)
                let left = try XCTUnwrap(profile.speakerAssignments.firstIndex { $0.role == .sideLeft })
                var calibration = profile.speakerAssignments[left].calibration ?? SemanticSpeakerCalibration()
                calibration.trimDB = -4
                profile.speakerAssignments[left].calibration = calibration
                profile.calibrationSummary = summary(speakers: profile.speakerAssignments.count, subs: managed ? 1 : 0)
                let written = try OutputGroupMeasurement.writing(profile, into: routing)
                XCTAssertEqual(written.speakers.filter { $0.ways[0].trimDB == -4 }.map(\.ways[0].endpoint), [ep(Self.second, 0)], label)
                try rig.engine.replaceSpeakerRoutingConfiguration(written)
                XCTAssertNotNil(rig.engine.groupCalibrationSummary, label)
            }
        }
    }

    /// Setups stored before the numbering changed: a 5.1 routing counted its lanes without the LFE.
    func testAStoredFiveOneRoutingIsReadInTodaysNumbersAndOthersAreUntouched() throws {
        var old = SpeakerRoutingConfiguration(speakers: try [
            (OutputSpeakerPosition.left, 0), (.right, 1), (.center, 2), (.left, 3), (.right, 4),
        ].map { position, index in
            var one = try speaker(.fullRange, position, [ep("A", UInt32(index))])
            one.source = RoutingSource(kind: .program, index: index)
            return one
        })
        let read = old.numberedWithLFE(in: .fiveOne, profile: nil)
        XCTAssertEqual(read.speakers.map(\.source.index), [0, 1, 2, 4, 5])
        XCTAssertEqual(read.programLayout, .fiveOne)
        XCTAssertEqual(read.speakers.map(\.ways), old.speakers.map(\.ways))
        XCTAssertEqual(read.numberedWithLFE(in: .fiveOne, profile: nil), read, "once only")
        XCTAssertEqual(old.numberedWithLFE(in: .stereo, profile: nil), old)
        XCTAssertEqual(old.numberedWithLFE(in: nil, profile: nil), old)
        old.speakers.removeLast(3)
        XCTAssertEqual(old.numberedWithLFE(in: .fiveOne, profile: nil), old, "not a routing the compiler wrote")
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(old), as: UTF8.self).contains("programLayout"), "stereo adds no key")
    }

    /// 7.1 on two eight-channel devices: every speaker's lane is its place in the layout, LFE included, and the older
    /// numbers are read as today's, also in a saved setup run.
    func testSevenOneLanesAreNumberedWithTheLFE() throws {
        let layout = OutputProgramLayout.sevenOne, last = layout.roles.count - 1
        let arrangement = SystemArrangement(
            outputs: SystemOutputs(group: group([Self.first, Self.second], leader: Self.first, channels: 8)), layout: layout,
            bass: .dspToSubOutputs, subwooferCount: 1, subOutputs: [ep(Self.second, 7)],
            speakers: layout.roles.enumerated().filter { $0.element != .lowFrequencyEffects }.map { index, role in
                ArrangedSpeaker(role: role, feed: .direct(ep(index < 4 ? Self.first : Self.second, UInt32(index % 4))))
            })
        let compiled = try SystemArrangementCompiler.compile(arrangement, allowsOutputGroups: true).get()
        let routing = try XCTUnwrap(compiled.speakerRouting)
        let lanes = layout.roles.indices.filter { layout.roles[$0] != .lowFrequencyEffects }
        XCTAssertEqual(lanes, [0, 1, 2] + Array(4...last))
        XCTAssertEqual(routing.speakers.filter { $0.source.kind == .program }.map(\.source.index).sorted(), lanes)
        for speaker in routing.speakers where speaker.source.kind == .program {
            XCTAssertEqual(speaker.ways[0].endpoint.channelIndex, UInt32(speaker.source.index % 4))
        }

        var old = routing
        old.programLayout = nil
        for index in old.speakers.indices where old.speakers[index].source.kind == .program {
            old.speakers[index].source.index = try XCTUnwrap(lanes.firstIndex(of: old.speakers[index].source.index))
        }
        var stored = SpeakerSetupState()
        stored.arrangement = .captured(arrangement)
        stored.routing = .captured(old)
        XCTAssertEqual(stored.numberingLanesWithLFE.routing.value ?? nil, routing)
        let rig = try setupRig(rate: 48_000)
        defer { rig.tearDown() }
        var state = rig.profiles.captureSystemState()
        state.systemArrangement = arrangement
        state.outputDeviceProfile = nil
        state.speakerRouting = old
        let sessions = SystemSetupSessionStore(directory: rig.root.appendingPathComponent("old-sessions"))
        var flow = SystemSetupFlow()
        try flow.start(snapshot: state)
        try sessions.save(SystemSetupSession(
            playbackSystemKey: "old", updatedAt: Date(), flow: flow,
            before: SystemSetupEarlierSetup(setup: stored, stored: stored, inEffect: false, played: [stored])))
        let read = try XCTUnwrap(sessions.load(key: "old"))
        XCTAssertEqual(read.flow.snapshot?.speakerRouting, routing)
        for one in [read.before?.setup, read.before?.stored, read.before?.played?.first] {
            XCTAssertEqual(one?.routing.value ?? nil, routing)
        }
    }

    /// A configuration snapshot saved with the older numbers plays every speaker on its own output.
    func testAnOlderSnapshotOfAWideGroupIsRestoredInTodaysNumbers() throws {
        try requireGraduated(.multiDAC)
        let arrangement = fiveOne(managed: true)
        let compiled = try SystemArrangementCompiler.compile(arrangement, allowsOutputGroups: true).get()
        let routing = try XCTUnwrap(compiled.speakerRouting)
        var old = routing
        old.programLayout = nil
        for index in old.speakers.indices where old.speakers[index].source.kind == .program && old.speakers[index].source.index > 3 {
            old.speakers[index].source.index -= 1
        }
        let rig = try setupRig(rate: 48_000, channels: 6)
        defer { rig.tearDown() }
        walkToMeasure(rig)
        let store = ConfigurationSnapshotStore(url: rig.root.appendingPathComponent("wide-snapshots.json"))
        let snapshots = ConfigurationSnapshotService(engine: rig.engine, profiles: rig.profiles, store: store)
        var saved = snapshots.capture(name: "Old 5.1")
        saved.system.systemArrangement = arrangement
        saved.system.speakerRouting = old
        saved.system.outputDeviceProfile = nil
        saved.system.bassManagement.enabled = compiled.bassManagementEnabled
        store.add(saved)
        _ = try snapshots.restore(saved.id)
        var ignored: AuditionOverride?
        XCTAssertEqual(rig.engine.speakerRoutingConfiguration, routing)
        XCTAssertEqual(rig.profiles.selectedSystemProfile?.state.speakerRouting, routing)

        // Compared without restoring, it is read in the same numbers.
        let context = SystemAuditionContext(
            running: try XCTUnwrap(rig.profiles.selectedSystemProfile?.state), speakerRouting: routing,
            programLanes: 6, subwoofers: 1, refusal: nil)
        let side = SnapshotSideEligibility.reason(
            saved, context: context, outputUID: saved.outputDeviceUID, rack: saved.content.audioUnitRack,
            resolve: { _ in nil }, override: &ignored)
        XCTAssertNil(side)

        // A run that waits for a device keeps its own snapshot, read in today's numbers too.
        var state = saved.system
        state.speakerRouting = old
        var waiting = SystemSetupFlow()
        waiting.rebase(on: state)
        let sessions = SystemSetupSessionStore(directory: rig.root.appendingPathComponent("parked"))
        try sessions.save(SystemSetupSession(playbackSystemKey: "wide", updatedAt: Date(), flow: waiting, parked: waiting))
        XCTAssertEqual(sessions.load(key: "wide")?.parked?.snapshot?.speakerRouting, routing)
    }

    /// A file imported while a wide layout is edited keeps that layout; its lanes were read by it.
    func testAnImportedRoutingKeepsTheLayoutItsLanesWereReadBy() throws {
        let wide = try XCTUnwrap(SystemArrangementCompiler.compile(fiveOne(managed: true), allowsOutputGroups: true).get().speakerRouting)
        let model = SpeakerRoutingEditorModel(
            configuration: wide, context: SpeakerRoutingContext(programLanes: 6, subwoofers: 1, sampleRate: 48_000))
        var imported = wide
        imported.programLayout = nil
        XCTAssertNil(model.applyImportedRouting(imported))
        XCTAssertEqual(model.configuration.programLayout, .fiveOne)
    }

    // MARK: G24: the EQ a speaker keeps

    func testAKeptShelfIsInWhatTheCorrectionIsDesignedFromAndNotInTheSweepAtEveryRate() async throws {
        try requireGraduated(.multiDAC)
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
        try requireGraduated(.multiDAC)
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

    // MARK: G126: the crossover and driver filters a speaker keeps

    private func flatFIR(rate: Double, delay: Int) -> RoutingImportedFIR {
        var taps = [Float](repeating: 0, count: 65)
        taps[delay] = 0.5
        return RoutingImportedFIR(name: "Half", sampleRate: rate, taps: taps, gridDB: [])
    }

    /// The filters are in what the design sees, at the level playback gives them and at the time they have between speakers:
    /// a filter's block latency is no delay, because playback holds every other output back by the same amount.
    func testKeptCrossoverAndDriverFiltersAreInTheDesignInTheirPlaceAtEveryRate() throws {
        let highPass = CrossoverCore.FilterSpec(family: .linkwitzRiley, order: 4, cornerHz: 200)
        for rate in Self.rates {
            let arrival = Int(rate * 0.02)
            var pulse = [Float](repeating: 0, count: Int(rate * 0.5))
            pulse[arrival] = 1
            func filtered(_ sub: Bool, _ edit: (inout RoutedWay) -> Void) throws -> [Float] {
                var one = try speaker(sub ? .subwoofer : .fullRange, sub ? .sub : .left, [ep(Self.first, 0)])
                one.ways[0].highPass = nil
                one.ways[0].linkwitz = nil
                one.ways[0].lowPass = nil
                one.ways[0].eq = []
                edit(&one.ways[0])
                let kept = try XCTUnwrap(OutputGroupMeasurement.keptEQ(of: one), "\(rate)")
                return try kept.applying(to: pulse, sampleRate: rate)
            }
            func db(_ samples: [Float], _ hz: Double) -> Double { level(samples, hz: hz, rate: rate) }
            func peak(_ samples: [Float]) -> Int { samples.indices.max { abs(samples[$0]) < abs(samples[$1]) } ?? -1 }

            let crossed = try filtered(true) { $0.highPass = highPass }
            XCTAssertEqual(db(crossed, 200), -6, accuracy: 0.2, "\(rate): LR4 is -6 dB at its corner")
            XCTAssertLessThan(db(crossed, 50), -45, "\(rate)")
            XCTAssertEqual(db(crossed, 3_000), 0, accuracy: 0.2, "\(rate)")
            XCTAssertEqual(Double(peak(crossed)), Double(arrival), accuracy: 2, "\(rate)")

            let imported = try filtered(true) { $0.importedFIR = flatFIR(rate: rate, delay: 40) }
            XCTAssertEqual(peak(imported), arrival, "\(rate): without the filter's latency")
            XCTAssertEqual(db(imported, 1_000), 20 * log10(0.5), accuracy: 0.1, "\(rate)")

            let grid = (0...400).map { 20 * pow(1_000, Double($0) / 400) }
            let line = CrossoverCore.ResponseCapture(
                frequenciesHz: grid, levelsDB: grid.map { 6 * exp(-pow(log2($0 / 1_000) / 0.5, 2)) })
            // A driver is linearised within its band, so it needs a crossover.
            let edge = CrossoverCore.FilterSpec(family: .linkwitzRiley, order: 4, cornerHz: 8_000)
            let corrected = try filtered(false) {
                $0.lowPass = edge
                $0.linearisation = RoutedWayLinearisation(nearField: line)
            }
            XCTAssertLessThan(db(corrected, 1_000), db(corrected, 200) - 2, "\(rate): the driver's peak is taken down")
            XCTAssertEqual(Double(peak(corrected)), Double(arrival), accuracy: rate * 0.000_1, "\(rate)")

            let limited = try filtered(false) { $0.lowPass = highPass }
            XCTAssertEqual(db(limited, 200), -6, accuracy: 0.2, "\(rate)")
            XCTAssertLessThan(db(limited, 3_000), -45, "\(rate)")
        }
        // A main with a protecting filter may be a bare tweeter: it is not swept whole, so there is nothing to design from.
        for edit: (inout RoutedWay) -> Void in [
            { $0.highPass = highPass }, { $0.importedFIR = self.flatFIR(rate: 48_000, delay: 40) },
        ] {
            var guarded = try speaker(.fullRange, .left, [ep(Self.first, 0)])
            edit(&guarded.ways[0])
            XCTAssertNil(OutputGroupMeasurement.keptEQ(of: guarded))
        }
    }

    /// A phase-compensated high-pass plays with its delay constant over frequency; the design must see that, and must not
    /// when playback leaves the compensation out (Video mode).
    func testAPhaseCompensatedHighPassIsDesignedAsItPlaysAtEveryRate() throws {
        for rate in Self.rates {
            var one = try speaker(.subwoofer, .sub, [ep(Self.first, 0)])
            one.ways[0].lowPass = nil
            one.ways[0].eq = []
            one.ways[0].highPass = CrossoverCore.FilterSpec(family: .linkwitzRiley, order: 4, cornerHz: 80)
            one.ways[0].realisation = .phaseCompensated
            let arrival = Int(rate * 0.1)
            var pulse = [Float](repeating: 0, count: Int(rate * 0.5))
            pulse[arrival] = 1
            var kept = try XCTUnwrap(OutputGroupMeasurement.keptEQ(of: one))
            func phase(_ samples: [Float], _ hz: Double) -> Double {
                var re = 0.0, im = 0.0
                for (i, x) in samples.enumerated() where x != 0 {
                    let w = 2 * Double.pi * hz * Double(i - arrival) / rate
                    re += Double(x) * cos(w)
                    im -= Double(x) * sin(w)
                }
                return atan2(im, re) * 180 / .pi
            }
            let minimum = try kept.applying(to: pulse, sampleRate: rate)
            kept.phase = KeptWayEQ.Phase(budget: .musicOnly, restoreFrames: 0)
            let compensated = try kept.applying(to: pulse, sampleRate: rate)
            XCTAssertEqual(level(minimum, hz: 80, rate: rate), level(compensated, hz: 80, rate: rate), accuracy: 0.5, "\(rate)")
            XCTAssertGreaterThan(abs(phase(minimum, 120)), 60, "\(rate)")
            XCTAssertLessThan(abs(phase(compensated, 120)), 15, "\(rate)")
        }
    }

    // MARK: G25: the summary

    private func summary(speakers: Int = 2, subs: Int = 1) -> MultichannelCalibrationDeploymentSummary {
        MultichannelCalibrationDeploymentSummary(
            measuredAt: Date(timeIntervalSince1970: 1_000), deployedAt: Date(timeIntervalSince1970: 2_000), seatCount: 3,
            speakerCount: speakers, subwooferCount: subs, targetName: "Harman", sampleRate: 48_000)
    }

    func testTheCalibrationSummaryIsStoredWithTheGroupShownAndDroppedWhenItNoLongerFits() throws {
        try requireGraduated(.multiDAC)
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
        try requireGraduated(.multiDAC)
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
            // Without the group's permission a selected output that drives nothing is refused (one device, G119).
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
        try requireGraduated(.multiDAC)
        let suite = testSuiteName("E39S6c-\(UUID().uuidString)")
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
        let suite = testSuiteName("E39S6c-\(UUID().uuidString)")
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
                  inputs: [.init(uid: "mic", name: "UMIK")], now: 0)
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
    private final class StuckTransport: MultichannelCalibrationTransporting, @unchecked Sendable {
        var cursor: UInt64 = 0
        private(set) var cancelled = false
        var whenStarted: () -> Void = {}
        func start() throws { whenStarted() }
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
        try requireGraduated(.multiDAC)
        let suite = testSuiteName("E39S6c-\(UUID().uuidString)")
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

    /// The same on every other page that sweeps (G122): two seconds without audio end the take, with the device's name.
    private func assertNamesTheLostDevice(
        _ rig: OfflineSetupRig, _ transport: StuckTransport, _ label: String, wanted: MeasurementInterruption = .outputGone("Second DAC"),
        begin: () throws -> Void, finish: () async throws -> Bool
    ) async throws {
        var now = 100.0
        rig.microphone.measurementClock = { now }
        try begin()
        transport.cursor = 48_000
        now += 1
        var finished = try await finish()
        XCTAssertFalse(finished, label)
        if case .outputGone = wanted { rig.unplugged.uids.insert(Self.second) }
        now += 1.9
        finished = try await finish()
        XCTAssertFalse(finished, label)
        now += 0.2
        do {
            _ = try await finish()
            XCTFail("\(label): still waiting")
        } catch { XCTAssertEqual(error as? MeasurementInterruption, wanted, label) }
        XCTAssertTrue(transport.cancelled, label)
    }

    func testTheLabAndTheOptimizerEndATakeWithTheNameOfTheDeviceThatWentAway() async throws {
        try requireGraduated(.multiDAC)
        func stuckLab(_ rig: OfflineSetupRig, _ transport: StuckTransport) throws -> SpeakerMeasurementLabController {
            let lab = SpeakerMeasurementLabController(
                engine: rig.engine, profiles: rig.profiles, microphone: rig.microphone,
                store: SpeakerMeasurementLabSessionStore(rootDirectory: rig.root.appendingPathComponent("lab")),
                transportFactory: { _, _, _, _, _, _ in transport },
                protectedTransportFactory: { _, _, _, _, _, _, _ in transport })
            lab.groupLatencySeconds = { _ in nil }
            try lab.startNewSession(protocols: [wholeProtocol(.frontLeft)])
            return lab
        }
        do {
            let rig = try setupRig(rate: 48_000)
            defer { rig.tearDown() }
            walkToMeasure(rig)
            let transport = StuckTransport(), lab = try stuckLab(rig, transport)
            try await assertNamesTheLostDevice(
                rig, transport, "lab", begin: lab.beginNextMeasurement, finish: lab.finishMeasurementIfComplete)
            XCTAssertEqual(lab.lastErrorDescription, MeasurementInterruption.outputGone("Second DAC").errorDescription)
            XCTAssertNotEqual(lab.state, .measuring)
        }
        do {
            let rig = try setupRig(rate: 48_000)
            defer { rig.tearDown() }
            walkToMeasure(rig)
            let transport = StuckTransport()
            let optimizer = SpeakerOptimizerMeasurementController(
                engine: rig.engine, profiles: rig.profiles, microphone: rig.microphone,
                store: SpeakerOptimizerMeasurementSetStore(rootDirectory: rig.root.appendingPathComponent("optimizer")),
                transportFactory: { _, _, _, _, _, _ in transport })
            optimizer.groupLatencySeconds = { _ in nil }
            try optimizer.startOrResumeBaselineSession(positions: [MultichannelCalibrationSeat(name: "Seat")])
            try await assertNamesTheLostDevice(
                rig, transport, "optimizer", begin: optimizer.beginNextMeasurement, finish: optimizer.finishMeasurementIfComplete)
            XCTAssertEqual(optimizer.lastErrorDescription, MeasurementInterruption.outputGone("Second DAC").errorDescription)
        }
        // One device, flag off: a sweep whose audio stopped ends too, instead of waiting for ever.
        flags.setEnabled(false, for: .multiDAC)
        let rig = try OfflineSetupRig(rate: 48_000, seats: 1)
        defer { rig.tearDown() }
        rig.model.outputGroupsEnabled = false
        rig.chooseTwoPointOneThroughWizard()
        let transport = StuckTransport(), lab = try stuckLab(rig, transport)
        try await assertNamesTheLostDevice(
            rig, transport, "one device", wanted: .stalled, begin: lab.beginNextMeasurement, finish: lab.finishMeasurementIfComplete)
    }

    /// Full setup's seats, moved or each with a microphone, the per-driver sweeps and the Quiet Zone survey.
    func testTheSetupPassesAndTheQuietZoneSurveyNameTheDeviceThatWentAway() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.clockSync)
        for perSeat in [false, true] {
            let rig = try setupRig(rate: 48_000)
            defer { rig.tearDown() }
            walkToMeasure(rig)
            let transport = StuckTransport()
            transport.cursor = 48_000
            var now = 0.0
            rig.microphone.measurementClock = { now += 0.5; return now }
            if perSeat {
                try rig.calibration.setSeatMicrophoneMode(.perSeat)
                try rig.calibration.setSeatMicrophone(
                    rig.calibration.seats[0].id, .init(deviceUID: OfflineSetupRig.inputUID, channelIndex: 0))
            }
            let calibration = MultichannelCalibrationController(
                engine: rig.engine, profiles: rig.profiles, microphone: rig.microphone,
                store: MultichannelCalibrationCampaignStore(rootDirectory: rig.root.appendingPathComponent("stuck")),
                transportFactory: { _, _, _, _, _, _ in transport })
            calibration.groupLatencySeconds = { _ in nil }
            calibration.prepareForUse()
            let used = perSeat ? rig.calibration : calibration
            let measurer = CalibrationSeatMeasurer(
                calibration: used, pollSeconds: 0.005, transport: { _ in { _, _ in transport } })
            transport.whenStarted = { rig.unplugged.uids.insert(Self.second) }
            do {
                _ = try await measurer.measureSeat(index: 0, sampleRate: 48_000)
                XCTFail("still waiting")
            } catch { XCTAssertEqual(error as? MeasurementInterruption, .outputGone("Second DAC"), "\(perSeat): \(error)") }
            XCTAssertTrue(transport.cancelled)
            XCTAssertEqual(used.lastErrorDescription, MeasurementInterruption.outputGone("Second DAC").errorDescription)
        }
        do {
            let (rig, _) = try activeGroupRig(rate: 48_000)
            defer { rig.tearDown() }
            let transport = StuckTransport()
            transport.cursor = 48_000
            var now = 0.0
            rig.microphone.measurementClock = { now += 0.5; return now }
            let measurer = CalibrationSeatMeasurer(
                calibration: rig.calibration, pollSeconds: 0.005, wayTransport: { _, _ in { _, _ in transport } })
            transport.whenStarted = { rig.unplugged.uids.insert(Self.second) }
            do {
                _ = try await measurer.measureWays(seatIDs: [rig.calibration.seats[0].id])
                XCTFail("still waiting")
            } catch { XCTAssertEqual(error as? MeasurementInterruption, .outputGone("Second DAC"), "ways: \(error)") }
            XCTAssertTrue(transport.cancelled)
        }
        let rig = try setupRig(rate: 48_000)
        defer { rig.tearDown() }
        walkToMeasure(rig)
        let transport = StuckTransport()
        transport.cursor = 48_000
        var now = 0.0
        rig.microphone.measurementClock = { now += 0.5; return now }
        transport.whenStarted = { rig.unplugged.uids.insert(Self.second) }
        let (survey, quietZone) = try survey(rig, log: PassLog(), latency: nil, transport: transport)
        survey.measureSubPath()
        for _ in 0..<400 where survey.activity != .idle { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertEqual(survey.activity, .idle)
        XCTAssertTrue(survey.message.contains("Second DAC"), survey.message)
        XCTAssertTrue(transport.cancelled)
        XCTAssertFalse(quietZone.arm.isArmed)
    }

    // MARK: G125: the Lab on one device

    /// One device, a two-way Left with nobody's word for its tweeter: the Lab refuses it by name, whole or by itself, shows
    /// the card and measures once it is named. The same with the flag off.
    func testTheLabRefusesAnUnnamedDriverOnOneDeviceAndLetsItBeNamedOnTheSpot() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        for flag in [true, false] {
            flags.setEnabled(flag, for: .multiDAC)
            let rig = try OfflineSetupRig(rate: 48_000, seats: 1)
            defer { rig.tearDown() }
            rig.model.outputGroupsEnabled = flag
            rig.chooseTwoPointOneThroughWizard()
            XCTAssertNil(rig.engine.activeOutputGroup)
            var left = try speaker(.twoWay, .left, [ep(Self.first, 0), ep(Self.first, 3)])
            left.ways[1].role = nil
            left.ways[0].roleInferred = true
            let right = try speaker(.fullRange, .right, [ep(Self.first, 1)])
            try rig.profiles.replaceSelectedSystemSpeakerRouting(SpeakerRoutingConfiguration(speakers: [
                left, right, speaker(.subwoofer, .sub, [ep(Self.first, 2)]),
            ]))
            let label = "flag \(flag)"
            XCTAssertEqual(rig.profiles.labUnnamedDrivers.map(\.wayID), left.ways.map(\.id), label)
            XCTAssertEqual(rig.profiles.unnamedGroupDrivers, [], label)
            let log = PlayLog(), lab = lab(rig, log)
            for wanted in [wayProtocol(left.ways[1].id), wayProtocol(left.ways[0].id), wholeProtocol(.frontLeft)] {
                try lab.startNewSession(protocols: [wanted])
                XCTAssertThrowsError(try lab.beginNextMeasurement(), label) {
                    let reason = $0.localizedDescription
                    XCTAssertTrue(reason.contains("The driver type of \(left.name)"), "\(label): \(reason)")
                }
                XCTAssertNotNil(lab.lastErrorDescription, label)
            }
            XCTAssertTrue(log.delegated.isEmpty && log.protected.isEmpty, "\(label): nothing was played")
            // A speaker with a known driver is swept as before.
            try lab.startNewSession(protocols: [wholeProtocol(.frontRight)])
            try lab.beginNextMeasurement()
            XCTAssertEqual(log.delegated, [1], label)
            lab.cancelMeasurement()

            for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
                let page = HostedPage(labPage(rig), size: size)
                let before = page.drawnControls.count
                assertFits(page, size, label)
                XCTAssertGreaterThan(before, 3, label)
            }
            let drivers = rig.profiles.labUnnamedDrivers
            try rig.profiles.nameDriver(drivers[0], as: .woofer)
            try rig.profiles.nameDriver(drivers[1], as: .tweeter)
            XCTAssertEqual(rig.profiles.labUnnamedDrivers, [], label)
            try lab.startNewSession(protocols: [wayProtocol(left.ways[1].id)])
            try lab.beginNextMeasurement()
            XCTAssertEqual(log.protected.count, 1, "\(label): in its own band, through its protection")
            lab.cancelMeasurement()
            // The left output is a named woofer's now, so an ordinary sweep reaches it as before; never the tweeter's.
            try lab.startNewSession(protocols: [wholeProtocol(.frontLeft)])
            try lab.beginNextMeasurement()
            XCTAssertEqual(log.delegated, [1, 0], label)
            lab.cancelMeasurement()
        }
    }

    /// G143: Room Correction's two sweeps go to the first two channels, so it asks the Lab's rule about those, and shows
    /// the card where the drivers can be named. The same with the flag off.
    func testRoomCorrectionRefusesAnUnnamedDriverOnOneDeviceAndLetsItBeNamedThere() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        for flag in [true, false] {
            flags.setEnabled(flag, for: .multiDAC)
            let rig = try OfflineSetupRig(rate: 48_000, seats: 1)
            defer { rig.tearDown() }
            rig.model.outputGroupsEnabled = flag
            rig.chooseTwoPointOneThroughWizard()
            var left = try speaker(.twoWay, .left, [ep(Self.first, 0), ep(Self.first, 3)])
            left.ways[0].roleInferred = true
            let right = try speaker(.fullRange, .right, [ep(Self.first, 1)])
            try rig.profiles.replaceSelectedSystemSpeakerRouting(SpeakerRoutingConfiguration(speakers: [
                left, right, speaker(.subwoofer, .sub, [ep(Self.first, 2)]),
            ]))
            let label = "flag \(flag)"
            let mic = AudioInputDevice(
                deviceID: 3, uid: "mic", name: "UMIK", nominalSampleRate: 48_000,
                availableSampleRateRanges: [.init(minimum: 44_100, maximum: 384_000)])
            var played = 0
            let correction = RoomCorrectionCalibrationController(
                engine: rig.engine, inputCatalog: Inputs([mic]),
                permissionClient: OfflinePermission(status: .authorized),
                transportFactory: { _, _, _, _ in
                    played += 1
                    throw CocoaError(.fileNoSuchFile)
                })
            correction.prepareForUse()
            _ = try correction.refreshInputDevices()
            correction.selectInput(uid: "mic")
            XCTAssertThrowsError(try correction.beginMeasurement(), label) {
                let reason = $0.localizedDescription
                XCTAssertTrue(reason.contains("The driver type of \(left.name)"), "\(label): \(reason)")
            }
            XCTAssertEqual(played, 0, "\(label): nothing was played")

            func page(_ size: CGSize) -> HostedPage {
                HostedPage(ProductionRoomCorrectionWorkspace(
                    engine: rig.engine, calibration: correction, projects: RoomCorrectionProjectController(profiles: rig.profiles),
                    profiles: rig.profiles), size: size)
            }
            for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
                assertFits(page(size), size, label)
            }
            let tall = CGSize(width: 1_280, height: 4_000)
            let withCard = page(tall).drawnControls.count
            try rig.profiles.nameDriver(try XCTUnwrap(rig.profiles.labUnnamedDrivers.first), as: .woofer)
            XCTAssertLessThan(page(tall).drawnControls.count, withCard, "\(label): the card is gone")
            XCTAssertThrowsError(try correction.beginMeasurement(), label) { XCTAssertTrue($0 is CocoaError, "\($0)") }
            XCTAssertEqual(played, 1, "\(label): a named woofer is swept")
        }
    }

    /// G153: the level noise and multichannel calibration go straight to the outputs too, so they ask the same rule.
    func testTheOtherOneDeviceToolsRefuseAnUnnamedOrTweeterDriver() throws {
        for flag in [true, false] {
            flags.setEnabled(flag, for: .multiDAC)
            let rig = try OfflineSetupRig(rate: 48_000, seats: 1)
            defer { rig.tearDown() }
            rig.model.outputGroupsEnabled = flag
            rig.chooseTwoPointOneThroughWizard()
            var left = try speaker(.twoWay, .left, [ep(Self.first, 0), ep(Self.first, 3)])
            left.ways[0].roleInferred = true
            let right = try speaker(.fullRange, .right, [ep(Self.first, 1)])
            try rig.profiles.replaceSelectedSystemSpeakerRouting(SpeakerRoutingConfiguration(speakers: [
                left, right, speaker(.subwoofer, .sub, [ep(Self.first, 2)]),
            ]))
            let microphone = RoomCorrectionCalibrationController(
                engine: rig.engine,
                inputCatalog: Inputs([AudioInputDevice(
                    deviceID: 3, uid: "mic", name: "UMIK", nominalSampleRate: 48_000,
                    availableSampleRateRanges: [.init(minimum: 44_100, maximum: 384_000)])]),
                permissionClient: OfflinePermission(status: .authorized))
            microphone.prepareForUse()
            _ = try microphone.refreshInputDevices()
            microphone.selectInput(uid: "mic")
            let level = EngineLevelSessionEnvironment(engine: rig.engine, profiles: rig.profiles, microphone: microphone)
            XCTAssertThrowsError(try level.makeRequest(), "flag \(flag)") {
                XCTAssertTrue($0.localizedDescription.contains("The driver type of \(left.name)"), "\($0)")
            }
            try rig.profiles.nameDriver(try XCTUnwrap(rig.profiles.labUnnamedDrivers.first), as: .woofer)
            XCTAssertNoThrow(try level.makeRequest(), "flag \(flag): named woofers and full-range speakers take the noise")
            let named = try XCTUnwrap(rig.engine.speakerRoutingConfiguration)
            var tweeter = named
            tweeter.speakers[0].ways[0].role = .tweeter
            rig.engine.restoreSpeakerRoutingConfiguration(tweeter)
            XCTAssertThrowsError(try level.makeRequest(), "flag \(flag)") {
                XCTAssertTrue($0.localizedDescription.contains("through the crossover"), "\($0)")
            }
        }
    }

    private final class Swept { var channels: [UInt32] = [] }

    private func brir(_ rig: OfflineSetupRig, _ swept: Swept) -> BRIRLiveCaptureEnvironment {
        BRIRLiveCaptureEnvironment(
            calibration: rig.calibration,
            store: BinauralProfileAssetStore(rootURL: rig.root.appendingPathComponent("brir")),
            transport: { _, _, _, channel in
                swept.channels.append(channel)
                return Self.noPass()
            })
    }

    private nonisolated static func noPass() -> sending MultiMicTransportFactory {
        { _, _ in throw CocoaError(.featureUnsupported) }
    }

    private func brirPlan(rate: Double) -> BRIRCapturePlan {
        let ear = AudioInputDevice(
            deviceID: 3, uid: OfflineSetupRig.inputUID, name: "Ears", nominalSampleRate: rate,
            availableSampleRateRanges: [.init(minimum: 44_100, maximum: 384_000)])
        return BRIRCapturePlan(
            speakers: [.frontLeft, .frontRight], sampleRate: rate, tapCount: 4_096,
            leftEar: MeasurementSeat(device: ear, channelIndex: 0), rightEar: MeasurementSeat(device: ear, channelIndex: 1))
    }

    /// G153: every tool that sweeps a speaker, refused on one device before anything plays.
    func testEveryOneDeviceSweepToolRefusesAnUnnamedDriver() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        flags.setEnabled(false, for: .multiDAC)
        let rig = try OfflineSetupRig(rate: 48_000, seats: 1)
        defer { rig.tearDown() }
        rig.model.outputGroupsEnabled = false
        rig.chooseTwoPointOneThroughWizard()
        var left = try speaker(.twoWay, .left, [ep(Self.first, 0), ep(Self.first, 3)])
        left.ways[0].roleInferred = true
        let right = try speaker(.fullRange, .right, [ep(Self.first, 1)])
        try rig.profiles.replaceSelectedSystemSpeakerRouting(SpeakerRoutingConfiguration(speakers: [
            left, right, speaker(.subwoofer, .sub, [ep(Self.first, 2)]),
        ]))
        let wanted = "The driver type of \(left.name)"
        func refused(_ label: String, _ body: () throws -> Void) {
            XCTAssertThrowsError(try body(), label) {
                XCTAssertTrue($0.localizedDescription.contains(wanted), "\(label): \($0)")
            }
        }

        refused("multichannel") { _ = try rig.calibration.prepareSeatPass(for: .speaker(.frontLeft)) }
        refused("way measurer") { _ = try rig.calibration.prepareWayPass(wayID: left.ways[0].id) }

        let swept = Swept(), environment = brir(rig, swept), plan = brirPlan(rate: 48_000)
        do {
            _ = try await environment.speakerPass(plan: plan, step: BRIRCaptureStep(role: .frontLeft, headYawDegrees: 0))
            XCTFail("BRIR speaker pass")
        } catch { XCTAssertTrue(error.localizedDescription.contains(wanted), "BRIR speaker: \(error)") }
        do {
            _ = try await environment.headphonePass(plan: plan, channel: 0)
            XCTFail("BRIR headphone pass")
        } catch { XCTAssertTrue(error.localizedDescription.contains(wanted), "BRIR headphone: \(error)") }
        XCTAssertTrue(swept.channels.isEmpty, "nothing was played")

        var played: [UInt32] = []
        let optimizer = SpeakerOptimizerMeasurementController(
            engine: rig.engine, profiles: rig.profiles, microphone: rig.microphone,
            store: SpeakerOptimizerMeasurementSetStore(rootDirectory: rig.root.appendingPathComponent("optimizer")),
            transportFactory: { _, _, _, _, _, channel in
                MainActor.assumeIsolated { played.append(channel) }
                throw CocoaError(.featureUnsupported)
            })
        try optimizer.startOrResumeBaselineSession(positions: [MultichannelCalibrationSeat(name: "Seat")])
        refused("optimizer") { try optimizer.beginNextMeasurement() }
        XCTAssertTrue(played.isEmpty, "\(played)")

        let log = PassLog(), (survey, _) = try survey(rig, log: log, latency: nil)
        survey.measureSubPath()
        XCTAssertTrue(survey.message.contains(wanted), survey.message)
        XCTAssertEqual(survey.activity, .idle)
        XCTAssertTrue(log.passes.isEmpty)
    }

    /// G153: the headphone pass plans its own route on the selected output, so a group leader's drivers are asked there.
    func testTheBRIRHeadphonePassAsksTheDriverRuleWithAGroupToo() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        try requireGraduated(.multiDAC)
        let rig = try setupRig(rate: 48_000)
        defer { rig.tearDown() }
        walkToMeasure(rig)
        var routing = try XCTUnwrap(rig.engine.speakerRoutingConfiguration)
        routing.speakers[0].ways[0].role = .tweeter
        rig.engine.restoreSpeakerRoutingConfiguration(routing)
        XCTAssertNotNil(rig.engine.activeOutputGroup)
        let swept = Swept(), environment = brir(rig, swept), plan = brirPlan(rate: 48_000)
        do {
            _ = try await environment.headphonePass(plan: plan, channel: 0)
            XCTFail("a named tweeter on the leader")
        } catch {
            XCTAssertEqual(
                error.localizedDescription,
                OutputGroupMeasurementIssue.activeSpeaker(routing.speakers[0].name).localizedDescription)
        }
        XCTAssertTrue(swept.channels.isEmpty)
        _ = try? await environment.headphonePass(plan: plan, channel: 1)
        XCTAssertEqual(swept.channels, [1], "the other output drives a full-range speaker")
    }

    /// The rule itself: only the outputs swept, never a driver named as a tweeter or midrange.
    func testTheSweepRuleLooksOnlyAtTheOutputsSwept() throws {
        var left = try speaker(.twoWay, .left, [ep(Self.first, 0), ep(Self.first, 3)])
        let routing = { SpeakerRoutingConfiguration(speakers: [left]) }
        XCTAssertNil(DriverSweepRule.refusal(behind: [ep(Self.first, 0), ep(Self.first, 1)], routing: routing()))
        XCTAssertEqual(
            DriverSweepRule.refusal(behind: [ep(Self.first, 3)], routing: routing())?.localizedDescription,
            OutputGroupMeasurementIssue.activeSpeaker(left.name).localizedDescription)
        left.ways[1].role = nil
        XCTAssertNil(DriverSweepRule.refusal(behind: [ep(Self.first, 0), ep(Self.first, 1)], routing: routing()))
        XCTAssertNotNil(DriverSweepRule.refusal(behind: [ep(Self.first, 3)], routing: routing()))
        var off = routing()
        off.enabled = false
        XCTAssertNil(DriverSweepRule.refusal(behind: [ep(Self.first, 3)], routing: off))
    }

    private func labPage(_ rig: OfflineSetupRig) -> ProductionSpeakerMeasurementLabWorkspace {
        ProductionSpeakerMeasurementLabWorkspace(engine: rig.engine, microphone: rig.microphone, profiles: rig.profiles)
    }

    private func assertFits(_ page: HostedPage, _ size: CGSize, _ label: String) {
        for frame in page.drawnControls.map(page.frame) + page.controls.map({ page.frame($0.view) }) {
            XCTAssertGreaterThanOrEqual(frame.minX, 0, "\(label) at \(size)")
            XCTAssertLessThanOrEqual(frame.maxX, size.width, "\(label) at \(size)")
        }
    }

    // MARK: G124: Full setup's Measure step

    func testFullSetupShowsTheDriverTypesAndCanMeasureOnceTheyAreNamed() throws {
        try requireGraduated(.multiDAC)
        let rig = try setupRig(rate: 48_000)
        defer { rig.tearDown() }
        walkToMeasure(rig)
        var routing = try XCTUnwrap(rig.engine.speakerRoutingConfiguration)
        routing.speakers[0].ways[0].role = nil
        try rig.profiles.replaceSelectedSystemSpeakerRouting(routing)
        rig.model.prepareMeasure()
        XCTAssertEqual(rig.profiles.unnamedGroupDrivers.count, 1)
        XCTAssertTrue(rig.calibration.sources.isEmpty, "nothing can be measured yet")
        for size in [CGSize(width: 760, height: 900), CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            assertFits(HostedPage(ScrollView { SystemSetupMeasureStep(model: rig.model) }, size: size), size, "measure step")
        }
        let page = HostedPage(ScrollView { SystemSetupMeasureStep(model: rig.model) }, size: CGSize(width: 1_280, height: 1_600))
        let withCard = page.drawnControls.count
        try rig.profiles.nameDriver(try XCTUnwrap(rig.profiles.unnamedGroupDrivers.first), as: .fullRange)
        rig.model.prepareMeasure()
        page.settle()
        XCTAssertLessThan(page.drawnControls.count, withCard, "the card is gone")
        XCTAssertFalse(rig.calibration.sources.isEmpty, "the step can measure")
    }

    // MARK: G121: what cannot be tuned on a group is said before anything is measured

    func testTheTuningPagesSayWhatAGroupCannotDoAndOneDeviceSeesNothingNew() throws {
        try requireGraduated(.multiDAC)
        for grouped in [true, false] {
            let rig = grouped ? try setupRig(rate: 48_000) : try OfflineSetupRig(rate: 48_000, seats: 1)
            defer { rig.tearDown() }
            if grouped { walkToMeasure(rig) } else { rig.chooseTwoPointOneThroughWizard() }
            for width in [1_280.0, 1_920] {
                let size = CGSize(width: width, height: 7_000)
                func texts(_ page: HostedPage) -> [String] {
                    assertFits(page, size, "grouped \(grouped)")
                    return page.selectableTexts.map(\.text)
                }
                for mode in [CalibrationWorkspaceMode.designOnly, .full] {
                    let page = HostedPage(ProductionMultichannelCalibrationWorkspace(
                        engine: rig.engine, calibration: rig.calibration, microphone: rig.microphone,
                        profiles: rig.profiles, mode: mode), size: size)
                    XCTAssertEqual(
                        texts(page).contains(ProductionMultichannelCalibrationWorkspace.groupTuningNotice), grouped, "\(mode)")
                }
                let lab = HostedPage(labPage(rig), size: size)
                XCTAssertEqual(texts(lab).contains(ProductionSpeakerMeasurementLabWorkspace.groupAlignmentNotice), grouped)
                XCTAssertTrue(lab.selectSegment("Advanced"))
                XCTAssertEqual(texts(lab).contains(ProductionSpeakerMeasurementLabWorkspace.groupDraftNotice), grouped)
            }
        }
    }

    // MARK: G51: naming the driver beside the measurement

    func testNamingADriverBesideTheMeasurementLetsItBeMeasured() throws {
        try requireGraduated(.multiDAC)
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
        try rig.profiles.nameDriver(unnamed[0], as: .fullRange)
        XCTAssertThrowsError(try rig.engine.measurementRoutePlan(), "one is still a guess")
        try rig.profiles.nameDriver(unnamed[1], as: try XCTUnwrap(unnamed[1].suggestion))
        XCTAssertNotNil(try rig.engine.measurementRoutePlan())
        XCTAssertEqual(rig.profiles.unnamedGroupDrivers, [])
        // A tweeter named here is refused for a full-range sweep, not measured.
        var tweeter = try XCTUnwrap(rig.engine.speakerRoutingConfiguration)
        tweeter.speakers[0].ways[0].role = nil
        try rig.profiles.replaceSelectedSystemSpeakerRouting(tweeter)
        try? rig.profiles.nameDriver(try XCTUnwrap(rig.profiles.unnamedGroupDrivers.first), as: .tweeter)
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
