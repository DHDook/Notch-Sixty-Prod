import CoreAudio
import XCTest
@testable import NotchSixty

/// E24 S13b: the follow-ups of the dropout retake (owner rule 3 Dec 2026: a sweep with dropouts is retaken once, then kept
/// with a warning). G4 the Verify trial sweep, G5 the MIMO way pass end to end, G6 late-block identity across hosts, G7
/// start-up dropouts, G8 a discarded take is never read in. E24 S13c: G9 the way pass at the default three sweep repeats, G10
/// a Verify check kept with a warning stores it with its report. Driven through the production flows at the standard rates.
@MainActor
final class MeasurementDropoutFollowupTests: XCTestCase {
    static var rates: [Double] { SystemSetupEndToEndTests.rates }

    override func tearDown() async throws { DriverPathForTests.release() }

    // MARK: Fakes

    /// Take `n` adds `perTake[n]` late blocks between its begin and finish readings (reads alternate begin, finish).
    private final class TakeLateBlocks: MeasurementLateBlockReading {
        let perTake: [UInt64]
        private(set) var reads = 0
        private var count: UInt64 = 0
        private var take = 0
        init(_ perTake: [UInt64]) { self.perTake = perTake }
        func measurementLateBlocks() -> MeasurementLateBlockCount? {
            defer { reads += 1 }
            if reads % 2 == 1 {
                count += take < perTake.count ? perTake[take] : 0
                take += 1
            }
            return MeasurementLateBlockCount(graph: self, count: count)
        }
    }

    /// A late-block count that only grows when a transport bumps it (a dropout while its IOProc starts up).
    private final class StartupLateBlocks: MeasurementLateBlockReading, Sendable {
        private let count = Guarded<UInt64>(0)
        nonisolated func bump(_ n: UInt64) { count.update { $0 += n } }
        func measurementLateBlocks() -> MeasurementLateBlockCount? {
            MeasurementLateBlockCount(graph: self, count: count.value)
        }
    }

    private final class OverloadRegistrar {
        var blocks: [AudioObjectID: AudioPropertyListener] = [:]
        private(set) var added = 0, removed = 0
        var registration: ProcessorOverloadListener.Registration {
            ProcessorOverloadListener.Registration(
                add: { [unowned self] device, block, _ in blocks[device] = block; added += 1; return true },
                remove: { [unowned self] device, _, _ in blocks[device] = nil; removed += 1 })
        }
        func notice(_ device: AudioObjectID) {
            var address = AudioObjectPropertyAddress()
            withUnsafePointer(to: &address) { blocks[device]?(1, $0) }
        }
    }

    private func hasDropoutWarning(_ warnings: [String]) -> Bool {
        warnings.contains { $0.hasPrefix("Audio dropped out during this sweep and during its automatic retake") }
    }

    // MARK: G6: late-block identity

    func testReleasedHostIsNeverMistakenForANewOne() {
        var released: NSObject? = NSObject()
        let baseline = MeasurementLateBlockCount(graph: released!, count: 40)
        released = nil
        XCTAssertNil(baseline.graph, "the reading does not keep a replaced host alive")
        let next = NSObject()
        // Whatever address the new host takes, a dead baseline never matches it: its count belongs to the take in full.
        XCTAssertEqual(MeasurementDropoutWatcher.lateBlocks(from: baseline, to: .init(graph: next, count: 7)), 7)
        XCTAssertFalse(baseline.isSameGraph(as: baseline), "a dead reading matches nothing, itself included")
        let live = MeasurementLateBlockCount(graph: next, count: 7)
        XCTAssertEqual(MeasurementDropoutWatcher.lateBlocks(from: live, to: .init(graph: next, count: 12)), 5)
    }

    // MARK: G7 and G8: shared K-input capture (way and BRIR passes)

    private final class StartupTransport: MultichannelCalibrationTransporting, @unchecked Sendable {
        let capture: MultichannelCalibrationCapture
        let ioDeviceID: AudioObjectID?
        private let onStart: () throws -> Void
        private(set) var cancelled = false
        private(set) var materialized = 0
        init(capture: MultichannelCalibrationCapture, ioDeviceID: AudioObjectID? = nil, onStart: @escaping () throws -> Void) {
            self.ioDeviceID = ioDeviceID
            self.capture = capture
            self.onStart = onStart
        }
        func start() throws { try onStart() }
        func snapshot() -> N60TargetedRoomMeasurementBridgeSnapshot? {
            var s = N60TargetedRoomMeasurementBridgeSnapshot()
            s.complete = true
            return s
        }
        func finishAndMaterialize() throws -> MultichannelCalibrationCapture { materialized += 1; return capture }
        func cancel() { cancelled = true }
    }

    func testSharedCaptureCountsStartupDropoutsAndNeverReadsADiscardedTakeAtEveryRate() async throws {
        var plan = MeasurementSeatPlan()
        let device = AudioInputDevice(
            deviceID: 5, uid: "uid-5", name: "Interface", nominalSampleRate: 48_000, availableSampleRateRanges: [])
        for channel in 0..<2 { try plan.add(MeasurementSeat(device: device, channelIndex: channel)) }
        for rate in Self.rates {
            for (label, perTake, takes, warned) in [("clean", [UInt64(0)], 1, false), ("late start once", [2, 0], 2, false),
                                                    ("late start twice", [2, 1], 2, true)] {
                let late = StartupLateBlocks()
                let watcher = MeasurementDropoutWatcher(lateBlocks: late)
                let transports = Guarded<[StartupTransport]>([])
                let samples = [Float](repeating: 0.01, count: Int(rate / 10))
                let take = try await MultiMicMeasurementRunner.captureTake(
                    plan: plan, timeoutSeconds: 2, pollSeconds: 0.001, dropouts: watcher
                ) { @Sendable _, _ in
                    let index = transports.value.count
                    let transport = StartupTransport(
                        capture: MultichannelCalibrationCapture(samples: samples, referenceSamples: nil, seatSamples: [samples]),
                        onStart: { late.bump(index < perTake.count ? perTake[index] : 0) })
                    transports.update { $0.append(transport) }
                    return transport
                }
                let made = transports.value
                let context = "\(label) at \(rate) Hz"
                XCTAssertEqual(made.count, takes, "G7: late blocks while the IOProc starts count (\(context))")
                XCTAssertEqual(take.dropoutWarning != nil, warned, context)
                if takes == 2 {
                    XCTAssertTrue(made[0].cancelled, "G8: the discarded take is cancelled (\(context))")
                    XCTAssertEqual(made[0].materialized, 0, "G8: the discarded take is never read in (\(context))")
                }
                XCTAssertEqual(made.last?.materialized, 1, context)
                XCTAssertFalse(made.last?.cancelled ?? true, context)
            }
        }
    }

    // MARK: G7: room correction (stereo two-pass)

    private final class StartupRoomTransport: RoomCorrectionCalibrationTransporting {
        let ioDeviceID: AudioObjectID?
        private let onStart: () throws -> Void
        init(ioDeviceID: AudioObjectID?, onStart: @escaping () throws -> Void) {
            self.ioDeviceID = ioDeviceID
            self.onStart = onStart
        }
        func start() throws { try onStart() }
        func snapshot() -> N60RoomMeasurementBridgeSnapshot? {
            var s = N60RoomMeasurementBridgeSnapshot()
            s.frameCursor = 10
            s.totalFrameCount = 10
            s.complete = true
            return s
        }
        func finishAndMaterialize() throws -> RoomCorrectionCalibrationCapture { .init(left: [0.1], right: [0.2]) }
        func cancel() {}
    }

    func testRoomMeasurementCountsStartupDropoutsAtEveryRate() async throws {
        for rate in Self.rates {
            for viaOverloadNotice in [false, true] {
                let label = "\(viaOverloadNotice ? "overload notice" : "late blocks") at \(rate) Hz"
                let rig = try OfflineSetupRig(rate: rate)
                defer { rig.tearDown() }
                let late = StartupLateBlocks()
                let registrar = OverloadRegistrar()
                var takes = 0
                let controller = RoomCorrectionCalibrationController(
                    engine: rig.engine,
                    inputCatalog: OfflineInputCatalog(devices: [AudioInputDevice(
                        deviceID: 9_002, uid: OfflineSetupRig.inputUID, name: "Mic", nominalSampleRate: rate,
                        availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)])]),
                    permissionClient: OfflinePermission(status: .authorized),
                    transportFactory: { _, _, _, _ in
                        let first = takes == 0
                        takes += 1
                        return StartupRoomTransport(ioDeviceID: 77) {
                            guard first else { return }
                            if viaOverloadNotice { registrar.notice(77) } else { late.bump(3) }
                        }
                    },
                    analysisOperation: { _, _, _ in throw CancellationError() })
                controller.dropoutWatcher = MeasurementDropoutWatcher(lateBlocks: late, registration: registrar.registration)
                controller.prepareForUse()
                _ = try? controller.refreshInputDevices()
                controller.selectInput(uid: OfflineSetupRig.inputUID)
                try controller.beginMeasurement()
                var finished = false
                for _ in 0..<4 where !finished { finished = try controller.finishMeasurementIfComplete() }
                XCTAssertTrue(finished, label)
                XCTAssertEqual(takes, 2, "a dropout while the first take starts up is counted and retaken (\(label))")
                XCTAssertNil(controller.dropoutWatcher.notice, "the clean retake is kept without a warning (\(label))")
            }
        }
    }

    // MARK: G4: the Verify trial sweep

    private final class FakeTrialControl: TrialPlaybackControlling {
        var liveGraphAvailable = true
        var isIdle = false
        func start() throws { isIdle = false; liveGraphAvailable = true }
        func stop() { isIdle = true; liveGraphAvailable = false }
    }

    private final class FakeGenerator: TrialSweepGeneratorHost {
        private(set) var sweepsStarted = 0
        private(set) var active = false
        var trialGeneratorActive: Bool { active }
        func setLiveGenerator(_ settings: SignalGeneratorSettings?, selection: SignalGeneratorLaneSelection) throws {
            if settings != nil { sweepsStarted += 1 }
            active = settings != nil
        }
    }

    private final class FakeCapture: TrialMicrophoneCapturing {
        let samples: [Float]
        let overrunFrames: UInt64
        private(set) var started = 0, drained = 0, stopped = 0
        init(samples: [Float], overrunFrames: UInt64) { self.samples = samples; self.overrunFrames = overrunFrames }
        var startError: Error?
        func start() throws { started += 1; if let startError { throw startError } }
        func drain() -> [Float] { drained += 1; return samples }
        func stop() { stopped += 1 }
    }

    private struct TrialScenario {
        let label: String
        let late: [UInt64]
        let overruns: [UInt64]
        let takes: Int
        let outcome: RoomCorrectionPostApplyOutcome
        let warned: Bool
    }

    private let trialScenarios = [
        TrialScenario(label: "clean", late: [0], overruns: [0], takes: 1, outcome: .passed, warned: false),
        TrialScenario(label: "late once", late: [4, 0], overruns: [0, 0], takes: 2, outcome: .passed, warned: false),
        TrialScenario(label: "late twice", late: [4, 1], overruns: [0, 0], takes: 2, outcome: .passed, warned: true),
        TrialScenario(label: "overrun once", late: [0, 0], overruns: [64, 0], takes: 2, outcome: .passed, warned: false),
        TrialScenario(label: "overrun twice", late: [0, 0], overruns: [64, 64], takes: 2, outcome: .captureFailed, warned: false),
    ]

    /// The trial sweep through the production Verify chain: `RoomCorrectionDeployController.verify` →
    /// `EngineRoomCorrectionTrialHost` → `EngineTrialSweepPlayer`, with only the Core Audio edges (generator, playback
    /// start, microphone IOProc, waiting) replaced. The microphone hears the candidate through the reference room.
    func testVerifySweepRetakesOnceThenWarnsAtEveryRate() async throws {
        for rate in Self.rates {
            let design = try RoomCorrectionDeployControllerTests.referenceCandidate(rate: rate)
            let heard = try await OfflineGraphTrialHost(room: RoomCorrectionDeployControllerTests.assumedRoom, rate: rate)
                .captureSweep(for: design)
            for scenario in trialScenarios {
                let label = "\(scenario.label) at \(rate) Hz"
                let rig = try OfflineSetupRig(rate: rate)
                defer { rig.tearDown() }
                let late = TakeLateBlocks(scenario.late)
                rig.microphone.dropoutWatcher = MeasurementDropoutWatcher(lateBlocks: late)
                let generator = FakeGenerator()
                var captures: [FakeCapture] = []
                let player = EngineTrialSweepPlayer(
                    engine: rig.engine, microphone: rig.microphone, playback: FakeTrialControl(), generator: generator,
                    makeCapture: { _, _, _ in
                        let index = captures.count
                        let capture = FakeCapture(
                            samples: heard, overrunFrames: index < scenario.overruns.count ? scenario.overruns[index] : 0)
                        captures.append(capture)
                        return capture
                    },
                    sleep: { _ in })
                let report = await RoomCorrectionDeployController().verify(
                    design, host: EngineRoomCorrectionTrialHost(playback: player), timeoutSeconds: 120)
                XCTAssertEqual(report.outcome, scenario.outcome, "\(report.detail) (\(label))")
                XCTAssertEqual(player.takesPlayed, scenario.takes, label)
                XCTAssertEqual(generator.sweepsStarted, scenario.takes, label)
                XCTAssertFalse(generator.trialGeneratorActive, "the generator is off after the check (\(label))")
                XCTAssertEqual(captures.count, scenario.takes, label)
                XCTAssertTrue(captures.allSatisfy { $0.started == 1 && $0.stopped >= 1 }, label)
                if scenario.takes == 2 {
                    XCTAssertEqual(captures[0].drained, 0, "the discarded take is never drained (\(label))")
                }
                XCTAssertEqual(captures.last?.drained, scenario.outcome == .passed ? 1 : 0, label)
                let notice = rig.microphone.dropoutWatcher.notice
                XCTAssertEqual(notice.map { hasDropoutWarning([$0]) } ?? false, scenario.warned, "\(String(describing: notice)) (\(label))")
                // G10: the kept-with-warning result is in the report, not only in the transient notice.
                XCTAssertEqual(report.captureWarning.map { hasDropoutWarning([$0]) } ?? false, scenario.warned, label)
                if scenario.outcome == .captureFailed {
                    XCTAssertTrue(report.detail.contains("overran"), "\(report.detail) (\(label))")
                    XCTAssertNil(notice, "a failed check shows its failure, not a kept-take warning (\(label))")
                }
            }
        }
    }

    // MARK: G5: the MIMO way pass end to end

    /// A bi-amped stereo pair (400 Hz LR24) on the reference interface, so the low ways fall in the treatment band.
    /// The driver types are stored as the Driver types card stores them (G153: a way sweep refuses an unnamed driver).
    private func biAmpRouting(namingDrivers: Bool = true) throws -> SpeakerRoutingConfiguration {
        let buses: [SpeakerOutputBus] = [.leftLow, .rightLow, .leftHigh, .rightHigh]
        var bass = BassManagementConfiguration()
        bass.enabled = true
        bass.physicalOutputMode = .biAmp
        bass.topology = .linkwitzRiley24
        bass.upperTopology = .linkwitzRiley24
        bass.frequencyHz = 400
        let outputs = MultiOutputRoutingConfiguration(
            enabled: true,
            routes: buses.enumerated().map { index, bus in
                SpeakerOutputRoute(
                    name: bus.displayName, bus: bus,
                    destination: PhysicalOutputEndpoint(deviceUID: OfflineSetupRig.outputUID, channelIndex: UInt32(index)))
            })
        let drivers = SpeakerDriverProcessingConfiguration(
            buses: buses.map {
                SpeakerDriverBusProcessingConfiguration(bus: $0, enabled: true, limiterEnabled: true, limiterThresholdDBFS: -6)
            })
        var routing = try XCTUnwrap(
            SpeakerRoutingMigration.migrate(routing: outputs, bassManagement: bass, driverProcessing: drivers).routing)
        for s in routing.speakers.indices {
            for w in routing.speakers[s].ways.indices {
                let way = routing.speakers[s].ways[w]
                // The upper way is high-passed at 400 Hz, above a midrange's lowest safe frequency and below a tweeter's.
                routing.speakers[s].ways[w].role = namingDrivers ? (way.highPass == nil ? .woofer : .midrange) : nil
                routing.speakers[s].ways[w].roleInferred = nil
            }
        }
        return routing
    }

    /// The Room Treatment screen's "Measure drivers" path: `CalibrationTreatmentWayMeasurer` → `CalibrationSeatMeasurer`
    /// → the shared capture, with the protected way excitation played through the reference room. Only the first way's pass
    /// is scripted late.
    func testWayPassRetakesOnceThenWarnsAtEveryRate() async throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        for rate in Self.rates {
            for (label, perTake, takes, warned) in [("clean", [UInt64(0)], 1, false), ("late once", [3, 0], 2, false),
                                                    ("late twice", [3, 2], 2, true)] {
                let context = "\(label) at \(rate) Hz"
                let rig = try OfflineSetupRig(rate: rate)
                defer { rig.tearDown() }
                let late = TakeLateBlocks(perTake)
                rig.microphone.dropoutWatcher = MeasurementDropoutWatcher(lateBlocks: late)
                let ways = try wayMeasurer(on: rig, routing: biAmpRouting())
                XCTAssertFalse(ways.missingWayNotes(overrides: [:], excluded: []).isEmpty, context)
                let stored = try await ways.measureMissingWays(overrides: [:], excluded: [])
                XCTAssertGreaterThan(stored, 0, context)
                // One microphone moved between seats: one pass per way, plus the first way's retake.
                XCTAssertEqual(rig.transports.passCount, stored + takes - 1, context)
                let captures = rig.calibration.wayCaptures
                XCTAssertEqual(captures.count, stored, context)
                // G9: the default three sweeps per pass, all aligned and kept, for every way and seat.
                XCTAssertEqual(rig.microphone.sweepRepeatCount, 3, context)
                for capture in captures {
                    XCTAssertEqual(capture.channel.quality.repeatCount, 3, context)
                    XCTAssertEqual(capture.channel.quality.rejectedRepeats ?? [], [], context)
                }
                let warnedCount = captures.filter { hasDropoutWarning($0.channel.quality.warnings) }.count
                XCTAssertEqual(warnedCount, warned ? 1 : 0, "only the first way's kept retake carries the warning (\(context))")
                if stored > 1 { XCTAssertNil(ways.dropoutWatcher?.notice, "later clean ways clear the notice (\(context))") }
            }
        }
    }

    /// G153: the same path refuses a driver nobody named before any sweep plays.
    func testWayPassRefusesAnUnnamedDriver() async throws {
        let rig = try OfflineSetupRig(rate: 48_000)
        defer { rig.tearDown() }
        let ways = try wayMeasurer(on: rig, routing: biAmpRouting(namingDrivers: false))
        do {
            _ = try await ways.measureMissingWays(overrides: [:], excluded: [])
            XCTFail("an unnamed driver was swept")
        } catch {
            guard case .driverTypeUnknown? = error as? SpeakerMeasurementLabRoutedWayError else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(rig.transports.passCount, 0)
        XCTAssertTrue(rig.calibration.wayCaptures.isEmpty)
    }

    /// The bi-amped pair on the rig, and the Room Treatment screen's way measurer playing into its reference room.
    private func wayMeasurer(
        on rig: OfflineSetupRig, routing: SpeakerRoutingConfiguration
    ) throws -> CalibrationTreatmentWayMeasurer {
        rig.chooseTwoPointOneThroughWizard()
        // The routed pair replaces the 2.1 sub assignment: clear the device profile, then bass management.
        try rig.engine.replaceOutputDeviceProfileConfiguration(nil)
        if rig.engine.bassManagementConfiguration.enabled {
            var bass = rig.engine.bassManagementConfiguration
            bass.enabled = false
            try rig.engine.replaceBassManagementConfiguration(bass)
        }
        try rig.engine.replaceSpeakerRoutingConfiguration(routing)
        rig.calibration.prepareForUse()
        while rig.calibration.seats.count < 2 { try rig.calibration.addSeat() }
        let transports = rig.transports
        let measurer = CalibrationSeatMeasurer(
            calibration: rig.calibration, pollSeconds: 0.005,
            wayTransport: { acquisition, _ in
                { primary, additional in
                    try transports.makeMultiMic(
                        program: acquisition.sweepProgram,
                        outputChannel: acquisition.binding.physicalOutputChannelIndex,
                        primary: primary, additional: additional,
                        outputSweepSamples: acquisition.excitation.renderedSamples)
                }
            })
        return CalibrationTreatmentWayMeasurer(calibration: rig.calibration, measurer: measurer)
    }

    // MARK: G7: the listener begins before start, so it must also go when start fails or the check stops

    private struct StartFailed: Error {}

    func testStartFailureRemovesTheListenerOnEveryPath() async throws {
        let rig = try OfflineSetupRig(rate: 48_000)
        defer { rig.tearDown() }

        // Room correction: the first take, and the retake.
        for failingTake in [0, 1] {
            let registrar = OverloadRegistrar()
            var takes = 0
            let controller = RoomCorrectionCalibrationController(
                engine: rig.engine,
                inputCatalog: OfflineInputCatalog(devices: [AudioInputDevice(
                    deviceID: 9_002, uid: OfflineSetupRig.inputUID, name: "Mic", nominalSampleRate: 48_000,
                    availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)])]),
                permissionClient: OfflinePermission(status: .authorized),
                transportFactory: { _, _, _, _ in
                    let take = takes
                    takes += 1
                    return StartupRoomTransport(ioDeviceID: 88) {
                        if take == 0, failingTake == 1 { registrar.notice(88) }  // forces the retake
                        if take == failingTake { throw StartFailed() }
                    }
                },
                analysisOperation: { _, _, _ in throw CancellationError() })
            controller.dropoutWatcher = MeasurementDropoutWatcher(lateBlocks: nil, registration: registrar.registration)
            controller.prepareForUse()
            _ = try? controller.refreshInputDevices()
            controller.selectInput(uid: OfflineSetupRig.inputUID)
            if failingTake == 0 {
                XCTAssertThrowsError(try controller.beginMeasurement())
            } else {
                try controller.beginMeasurement()
                XCTAssertThrowsError(try controller.finishMeasurementIfComplete())
            }
            XCTAssertEqual(takes, failingTake + 1, "room take \(failingTake)")
            XCTAssertEqual(registrar.added, failingTake + 1, "room take \(failingTake)")
            XCTAssertEqual(registrar.removed, registrar.added, "room take \(failingTake): every listener removed")
            XCTAssertNil(registrar.blocks[88], "room take \(failingTake)")
        }

        // The shared K-input capture.
        var plan = MeasurementSeatPlan()
        try plan.add(MeasurementSeat(
            device: AudioInputDevice(deviceID: 5, uid: "uid-5", name: "Interface", nominalSampleRate: 48_000,
                                     availableSampleRateRanges: []), channelIndex: 0))
        let registrar = OverloadRegistrar()
        let watcher = MeasurementDropoutWatcher(lateBlocks: nil, registration: registrar.registration)
        do {
            _ = try await MultiMicMeasurementRunner.captureTake(
                plan: plan, timeoutSeconds: 2, pollSeconds: 0.001, dropouts: watcher
            ) { @Sendable _, _ in
                StartupTransport(
                    capture: MultichannelCalibrationCapture(samples: [0.1], referenceSamples: nil, seatSamples: []),
                    ioDeviceID: 4_243, onStart: { throw StartFailed() })
            }
            XCTFail("start fails")
        } catch is StartFailed {}
        XCTAssertEqual(registrar.added, 1)
        XCTAssertEqual(registrar.removed, 1, "shared capture: the listener goes when start fails")
    }

    func testTrialSweepStartFailureAndCancelRemoveTheListenerAndTheNotice() async throws {
        let rate = 48_000.0
        let design = try RoomCorrectionDeployControllerTests.referenceCandidate(rate: rate)
        for stopAt in ["capture start", "cancel during retake"] {
            let rig = try OfflineSetupRig(rate: rate)
            defer { rig.tearDown() }
            let registrar = OverloadRegistrar()
            let late = TakeLateBlocks([4, 0])  // the first take is late, so a retake runs
            rig.microphone.dropoutWatcher = MeasurementDropoutWatcher(lateBlocks: late, registration: registrar.registration)
            let generator = FakeGenerator()
            var captures: [FakeCapture] = []
            var sleeps = 0
            let player = EngineTrialSweepPlayer(
                engine: rig.engine, microphone: rig.microphone, playback: FakeTrialControl(), generator: generator,
                makeCapture: { _, _, _ in
                    let capture = FakeCapture(samples: [], overrunFrames: 0)
                    if stopAt == "capture start", !captures.isEmpty { capture.startError = StartFailed() }
                    captures.append(capture)
                    return capture
                },
                sleep: { _ in
                    sleeps += 1
                    // Two sleeps per take: the retake's first sleep is the third.
                    if stopAt == "cancel during retake", sleeps == 3 { throw CancellationError() }
                })
            let report = await RoomCorrectionDeployController().verify(
                design, host: EngineRoomCorrectionTrialHost(playback: player), timeoutSeconds: 120)
            XCTAssertNotEqual(report.outcome, .passed, stopAt)
            XCTAssertEqual(player.takesPlayed, 2, stopAt)
            XCTAssertEqual(registrar.added, 2, stopAt)
            XCTAssertEqual(registrar.removed, 2, "\(stopAt): every take's listener removed")
            XCTAssertNil(rig.microphone.dropoutWatcher.notice, "\(stopAt): no stale \"measuring it again\" notice")
            XCTAssertFalse(generator.trialGeneratorActive, stopAt)
            XCTAssertTrue(captures.allSatisfy { $0.stopped >= 1 }, stopAt)
        }
    }

    // MARK: G9: a repeat train of a band-limited sweep

    /// A passband-limited sweep (the way pass's excitation) delayed by a known fraction of a frame: the period correlation
    /// finds the shift that the onset of its smeared response cannot.
    func testPeriodShiftFindsTheShiftOfABandLimitedRepeatAtEveryRate() throws {
        for rate in Self.rates {
            var settings = RoomCorrectionSweepSettings(sampleRate: rate)
            settings.durationSeconds = 0.5
            settings.startFrequencyHz = 30
            settings.endFrequencyHz = 267
            settings.levelDBFS = -30
            let sweep = try RoomCorrectionSweepGenerator().makeProgram(settings: settings).singleSweep
            let lead = 64
            let period = sweep.count + Int(rate * 0.25)
            let reference = [Float](repeating: 0, count: lead) + sweep + [Float](repeating: 0, count: period - sweep.count - lead)
            for shift in [0.0, 7.0, -12.5, 0.3] {
                let shifted = Self.delayed(reference, frames: shift)
                let found = try XCTUnwrap(RoomCorrectionMeasurementAnalyzer.periodShift(
                    of: shifted, against: reference, sampleRate: rate), "\(shift) at \(rate) Hz")
                XCTAssertEqual(found, shift, accuracy: 0.05, "\(shift) at \(rate) Hz")
            }
            XCTAssertNil(RoomCorrectionMeasurementAnalyzer.periodShift(
                of: Array(reference.dropLast()), against: reference, sampleRate: rate), "periods of unequal length")
        }
    }

    /// `x` delayed by `frames` (fractional allowed) through a Hann-windowed sinc; exact enough for a sweep far below Nyquist.
    private static func delayed(_ x: [Float], frames: Double) -> [Float] {
        let taps = 32
        var out = [Float](repeating: 0, count: x.count)
        for i in x.indices {
            let centre = Double(i) - frames
            let base = Int(centre.rounded(.down))
            var sum = 0.0
            for k in max(0, base - taps + 1)...max(0, min(x.count - 1, base + taps)) {
                let t = centre - Double(k)
                guard abs(t) < Double(taps) else { continue }
                let sinc = abs(t) < 1e-12 ? 1.0 : sin(Double.pi * t) / (Double.pi * t)
                sum += Double(x[k]) * sinc * (0.5 + 0.5 * cos(Double.pi * t / Double(taps)))
            }
            out[i] = Float(sum)
        }
        return out
    }

    // MARK: G10: the Verify warning is stored with the report

    /// The Verify step's production chain, `SystemSetupPostApplyMeasurer` → `RoomCorrectionDeployController` (with its
    /// store) → `EngineRoomCorrectionTrialHost` → `EngineTrialSweepPlayer`: a check kept with a dropout warning returns the
    /// warning in the flow's report and its summary, and the stored report read back from disk still carries it.
    func testVerifyWarningIsStoredWithThePostApplyReportAtEveryRate() async throws {
        for rate in Self.rates {
            let design = try RoomCorrectionDeployControllerTests.referenceCandidate(rate: rate)
            let heard = try await OfflineGraphTrialHost(room: RoomCorrectionDeployControllerTests.assumedRoom, rate: rate)
                .captureSweep(for: design)
            for (label, late, warned) in [("clean", [UInt64(0)], false), ("late twice", [4, 1], true)] {
                let context = "\(label) at \(rate) Hz"
                let rig = try OfflineSetupRig(rate: rate)
                defer { rig.tearDown() }
                let lateBlocks = TakeLateBlocks(late)  // held here: the count refers to its graph weakly
                rig.microphone.dropoutWatcher = MeasurementDropoutWatcher(lateBlocks: lateBlocks)
                let player = EngineTrialSweepPlayer(
                    engine: rig.engine, microphone: rig.microphone, playback: FakeTrialControl(), generator: FakeGenerator(),
                    makeCapture: { _, _, _ in FakeCapture(samples: heard, overrunFrames: 0) }, sleep: { _ in })
                let storeURL = rig.root.appendingPathComponent("post-apply-\(UUID().uuidString).json")
                let measurer = SystemSetupPostApplyMeasurer(
                    host: EngineRoomCorrectionTrialHost(playback: player),
                    controller: RoomCorrectionDeployController(storeURL: storeURL), timeoutSeconds: 120)
                measurer.candidateProvider = { _ in design }
                let report = try await measurer.measureMainSeat(predictedErrorDB: 1, sampleRate: rate)
                XCTAssertTrue(report.passed, context)
                XCTAssertEqual(player.takesPlayed, warned ? 2 : 1, context)
                XCTAssertGreaterThan(lateBlocks.reads, 0, context)
                XCTAssertEqual(report.captureWarning.map { hasDropoutWarning([$0]) } ?? false, warned, context)
                let summary = SystemSetupVerificationSummary.make(report: report, designKind: .mixedPhase)
                XCTAssertEqual(summary.verdict, .verified, context)
                XCTAssertEqual(summary.detail.contains("Audio dropped out during this sweep"), warned, "\(summary.detail) (\(context))")
                let reloaded = try XCTUnwrap(RoomCorrectionDeployController(storeURL: storeURL).storedReport, context)
                XCTAssertEqual(reloaded.captureWarning, report.captureWarning, context)
                // The flow's own report persists with the session: it round-trips too.
                let data = try JSONEncoder().encode(report)
                XCTAssertEqual(try JSONDecoder().decode(SystemSetupVerificationReport.self, from: data), report, context)
            }
        }
    }

    /// Reports stored before S13c have no warning key and still decode.
    func testReportsWithoutTheWarningStillDecode() throws {
        let report = RoomCorrectionPostApplyReport(
            designID: "d", sampleRate: 48_000, outcome: .passed, detail: "", centres: [], predictedDB: [], measuredDB: [],
            maxMagnitudeErrorDB: 0.5, predictedExcessGroupDelaySeconds: 0, measuredExcessGroupDelaySeconds: 0,
            criteria: RoomCorrectionPostApplyCriteria(), date: Date(timeIntervalSince1970: 0), captureWarning: "w")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(report)) as? [String: Any])
        XCTAssertNotNil(object.removeValue(forKey: "captureWarning"))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let old = try decoder.decode(RoomCorrectionPostApplyReport.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(old.captureWarning)
        XCTAssertEqual(old.designID, "d")
        var flow = try XCTUnwrap(JSONSerialization.jsonObject(
            with: JSONEncoder().encode(SystemSetupVerificationReport(postApply: report, predictedErrorDB: 1))) as? [String: Any])
        XCTAssertEqual(flow.removeValue(forKey: "captureWarning") as? String, "w")
        XCTAssertNil(try JSONDecoder().decode(
            SystemSetupVerificationReport.self, from: JSONSerialization.data(withJSONObject: flow)).captureWarning)
    }
}
