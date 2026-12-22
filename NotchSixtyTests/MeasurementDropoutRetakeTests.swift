import CoreAudio
import XCTest
@testable import NotchSixty

/// E24 S13 (owner decision 3 Dec 2026, E23 G79): a sweep take with dropouts is retaken once automatically; a retake with
/// dropouts too is kept with a warning. Driven through the production measurement flows at the standard rates.
@MainActor
final class MeasurementDropoutRetakeTests: XCTestCase {
    static var rates: [Double] { SystemSetupEndToEndTests.rates }

    /// Scripted late-block source: take `n` adds `perTake[n]` late blocks between its begin and finish readings.
    private final class ScriptedLateBlocks: MeasurementLateBlockReading {
        var perTake: [UInt64]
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

    /// Records listener blocks so a test can deliver Core Audio overload notices.
    /// Unchecked: listeners are added, removed and notified on the main queue only.
    private final class OverloadRegistrar: @unchecked Sendable {
        var blocks: [AudioObjectID: AudioObjectPropertyListenerBlock] = [:]
        var removed = 0
        var registration: ProcessorOverloadListener.Registration {
            ProcessorOverloadListener.Registration(
                add: { [unowned self] device, block, _ in blocks[device] = block; return true },
                remove: { [unowned self] device, _, _ in blocks[device] = nil; removed += 1 })
        }
        func notice(_ device: AudioObjectID) {
            var address = AudioObjectPropertyAddress()
            withUnsafePointer(to: &address) { blocks[device]?(1, $0) }
        }
    }

    private struct Scenario {
        let label: String
        let perTake: [UInt64]
        let takes: Int
        let warned: Bool
    }

    private let scenarios = [
        Scenario(label: "clean", perTake: [0], takes: 1, warned: false),
        Scenario(label: "one late take", perTake: [3, 0], takes: 2, warned: false),
        Scenario(label: "late take and late retake", perTake: [3, 2], takes: 2, warned: true),
    ]

    private func hasDropoutWarning(_ warnings: [String]) -> Bool {
        warnings.contains { $0.hasPrefix("Audio dropped out during this sweep and during its automatic retake") }
    }

    // MARK: Policy

    func testPolicyRetakesOnceThenKeepsWithWarning() {
        XCTAssertEqual(MeasurementTakePolicy.decide(attempt: 0, dropouts: 0), .keep)
        XCTAssertEqual(MeasurementTakePolicy.decide(attempt: 0, dropouts: 4), .retake(dropouts: 4))
        XCTAssertEqual(MeasurementTakePolicy.decide(attempt: 1, dropouts: 0), .keep)
        XCTAssertEqual(MeasurementTakePolicy.decide(attempt: 1, dropouts: 2), .keepWithWarning(dropouts: 2))
        XCTAssertTrue(MeasurementTakePolicy.warning(dropouts: 1).contains("(1 dropout in the retake)"))
        XCTAssertTrue(MeasurementTakePolicy.retakeNotice(dropouts: 2).contains("2 dropouts"))
    }

    func testLateBlockDeltaHandlesRebuildAndStop() {
        let a = ScriptedLateBlocks([]), b = ScriptedLateBlocks([])
        let first = MeasurementLateBlockCount(graph: a, count: 10)
        XCTAssertEqual(MeasurementDropoutWatcher.lateBlocks(from: first, to: .init(graph: a, count: 13)), 3)
        XCTAssertEqual(MeasurementDropoutWatcher.lateBlocks(from: first, to: .init(graph: b, count: 5)), 5,
                       "a graph rebuilt during the take counts from zero")
        XCTAssertEqual(MeasurementDropoutWatcher.lateBlocks(from: nil, to: .init(graph: a, count: 2)), 2)
        XCTAssertEqual(MeasurementDropoutWatcher.lateBlocks(from: first, to: nil), 0, "a stopped graph is not a dropout")
    }

    func testWatcherCountsOverloadNoticesOnTheMeasurementDeviceAndStopsListening() {
        let registrar = OverloadRegistrar()
        let watcher = MeasurementDropoutWatcher(lateBlocks: nil, registration: registrar.registration)
        let watch = watcher.begin(ioDevice: 77)
        XCTAssertNotNil(registrar.blocks[77])
        registrar.notice(77)
        registrar.notice(77)
        XCTAssertEqual(watcher.finish(watch), 2)
        XCTAssertNil(registrar.blocks[77], "finishing a take removes its listener")
        XCTAssertEqual(watcher.finish(watch), 0, "a finished take is read once")
        XCTAssertEqual(watcher.decide(attempt: 0, dropouts: 2), .retake(dropouts: 2))
        XCTAssertEqual(watcher.notice, MeasurementTakePolicy.retakeNotice(dropouts: 2))
        XCTAssertEqual(watcher.decide(attempt: 1, dropouts: 0), .keep)
        XCTAssertNil(watcher.notice)
    }

    func testProductionReaderIsTheEngineAndReadsNothingWithoutARunningGraph() throws {
        let rig = try OfflineSetupRig(rate: 48_000)
        defer { rig.tearDown() }
        XCTAssertNil(rig.engine.measurementLateBlocks(), "no graph renders offline")
        let watch = rig.microphone.dropoutWatcher.begin(ioDevice: nil)
        XCTAssertEqual(rig.microphone.dropoutWatcher.finish(watch), 0)
    }

    // MARK: Multichannel campaign (moved microphone)

    func testMultichannelCampaignRetakesOnceThenWarnsAtEveryRate() async throws {
        for rate in Self.rates {
            for scenario in scenarios {
                let label = "\(scenario.label) at \(rate) Hz"
                let rig = try OfflineSetupRig(rate: rate)
                defer { rig.tearDown() }
                let late = ScriptedLateBlocks(scenario.perTake)
                rig.microphone.dropoutWatcher = MeasurementDropoutWatcher(lateBlocks: late)
                rig.chooseTwoPointOneThroughWizard()
                rig.calibration.prepareForUse()
                try rig.calibration.beginNextMeasurement()
                var finished = false
                for _ in 0..<6 where !finished {
                    finished = try await rig.calibration.finishMeasurementIfComplete()
                }
                XCTAssertTrue(finished, label)
                XCTAssertEqual(rig.transports.made, scenario.takes, label)
                let channel = try XCTUnwrap(rig.calibration.measurements.last?.channel, label)
                XCTAssertEqual(hasDropoutWarning(channel.quality.warnings), scenario.warned, label)
                XCTAssertEqual(rig.microphone.dropoutWatcher.notice != nil, scenario.warned, label)
            }
        }
    }

    // MARK: K-microphone seat pass (System Setup Measure step)

    func testPerSeatPassRetakesOnceThenWarnsAtEveryRate() async throws {
        for rate in Self.rates {
            for scenario in scenarios {
                let label = "\(scenario.label) at \(rate) Hz"
                let rig = try OfflineSetupRig(rate: rate)
                defer { rig.tearDown() }
                let late = ScriptedLateBlocks(scenario.perTake)
                rig.microphone.dropoutWatcher = MeasurementDropoutWatcher(lateBlocks: late)
                rig.chooseTwoPointOneThroughWizard()
                rig.calibration.prepareForUse()
                while rig.calibration.seats.count < 3 { try rig.calibration.addSeat() }
                try rig.calibration.setSeatMicrophoneMode(.perSeat)
                for (index, seat) in rig.calibration.seats.enumerated() {
                    try rig.calibration.setSeatMicrophone(seat.id, MultichannelSeatMicrophone(
                        deviceUID: OfflineSetupRig.inputUID, channelIndex: index, calibration: nil))
                }
                let transports = rig.transports
                let measurer = CalibrationSeatMeasurer(calibration: rig.calibration, pollSeconds: 0.005, transport: { pass in
                    { primary, additional in
                        try transports.makeMultiMic(
                            program: pass.program, outputChannel: pass.physicalOutputChannel, primary: primary,
                            additional: additional, outputSweepSamples: pass.outputSweepSamples,
                            referenceProgram: pass.referenceProgram)
                    }
                })
                _ = try await measurer.measureSeats([0, 1, 2], sampleRate: rate)
                // Three source passes; only the first pass is scripted late.
                XCTAssertEqual(rig.transports.passCount, 3 + scenario.takes - 1, label)
                let firstSource = rig.calibration.sources[0]
                for seat in rig.calibration.seats {
                    let channel = try XCTUnwrap(rig.calibration.measurements.first {
                        $0.seatID == seat.id && $0.source == firstSource
                    }?.channel, label)
                    XCTAssertEqual(hasDropoutWarning(channel.quality.warnings), scenario.warned, label)
                }
                for measurement in rig.calibration.measurements where measurement.source != firstSource {
                    XCTAssertFalse(hasDropoutWarning(measurement.channel.quality.warnings), label)
                }
            }
        }
    }

    // MARK: Shared K-input capture (way and BRIR passes)

    private final class CompletedTransport: MultichannelCalibrationTransporting {
        let capture: MultichannelCalibrationCapture
        let ioDeviceID: AudioObjectID?
        private var onFirstPoll: (() -> Void)?
        init(capture: MultichannelCalibrationCapture, ioDeviceID: AudioObjectID?, onFirstPoll: @escaping () -> Void) {
            self.capture = capture
            self.ioDeviceID = ioDeviceID
            self.onFirstPoll = onFirstPoll
        }
        func start() throws {}
        /// The first poll (after the take's watch began) delivers the take's notices and reports the sweep still running.
        func snapshot() -> N60TargetedRoomMeasurementBridgeSnapshot? {
            var s = N60TargetedRoomMeasurementBridgeSnapshot()
            if let poll = onFirstPoll {
                onFirstPoll = nil
                poll()
            } else {
                s.complete = true
            }
            return s
        }
        func finishAndMaterialize() throws -> MultichannelCalibrationCapture { capture }
        func cancel() {}
    }

    func testSharedCaptureCountsOverloadNoticesAndRetakesAtEveryRate() async throws {
        var plan = MeasurementSeatPlan()
        let device = AudioInputDevice(
            deviceID: 5, uid: "uid-5", name: "Interface", nominalSampleRate: 48_000, availableSampleRateRanges: [])
        for channel in 0..<2 { try plan.add(MeasurementSeat(device: device, channelIndex: channel)) }
        for rate in Self.rates {
            for (label, noticesPerTake, takes, warned) in [("clean", [0], 1, false), ("late once", [1, 0], 2, false),
                                                            ("late twice", [2, 1], 2, true)] {
                let registrar = OverloadRegistrar()
                let watcher = MeasurementDropoutWatcher(lateBlocks: nil, registration: registrar.registration)
                let made = Guarded(0)
                let samples = [Float](repeating: 0.01, count: Int(rate / 10))
                let take = try await MultiMicMeasurementRunner.captureTake(
                    plan: plan, timeoutSeconds: 2, pollSeconds: 0.001, dropouts: watcher
                ) { @Sendable _, _ in
                    let take = made.value
                    made.update { $0 += 1 }
                    let notices = take < noticesPerTake.count ? noticesPerTake[take] : 0
                    return CompletedTransport(
                        capture: MultichannelCalibrationCapture(samples: samples, referenceSamples: nil, seatSamples: [samples]),
                        ioDeviceID: 4_242,
                        // The main queue runs these before the main-actor `finish` that follows the next poll.
                        onFirstPoll: { DispatchQueue.main.async { for _ in 0..<notices { registrar.notice(4_242) } } })
                }
                XCTAssertEqual(made.value, takes, "\(label) at \(rate) Hz")
                XCTAssertEqual(take.dropoutWarning != nil, warned, "\(label) at \(rate) Hz")
                XCTAssertEqual(take.captures.count, 2, "\(label) at \(rate) Hz")
            }
        }
    }

    // MARK: Room correction (stereo two-pass)

    private final class RoomTransport: RoomCorrectionCalibrationTransporting {
        let ioDeviceID: AudioObjectID?
        private(set) var cancelled = false
        init(ioDeviceID: AudioObjectID?) { self.ioDeviceID = ioDeviceID }
        func start() throws {}
        func snapshot() -> N60RoomMeasurementBridgeSnapshot? {
            var s = N60RoomMeasurementBridgeSnapshot()
            s.frameCursor = 10
            s.totalFrameCount = 10
            s.complete = true
            return s
        }
        func finishAndMaterialize() throws -> RoomCorrectionCalibrationCapture { .init(left: [0.1], right: [0.2]) }
        func cancel() { cancelled = true }
    }

    private func analysis(rate: Double) -> RoomCorrectionMeasurementAnalysis {
        let quality = RoomCorrectionMeasurementQuality(
            clipped: false, playbackPeakDBFS: -18, capturePeakDBFS: -12, estimatedNoiseFloorDBFS: -70,
            estimatedSNRDB: 45, sweepComplete: true, directArrivalSeconds: 0.01, usableLowHz: 20, usableHighHz: 20_000,
            warnings: [])
        let channel = RoomCorrectionChannelMeasurement(
            capturedAt: Date(timeIntervalSince1970: 1), rawCapture: [0.1], impulseResponse: [1, 0],
            transferFunction: RoomCorrectionFrequencyResponse(frequenciesHz: [100], magnitudeDB: [0], phaseRadians: [0]),
            quality: quality)
        return RoomCorrectionMeasurementAnalysis(sampleRate: rate, left: channel, right: channel)
    }

    func testRoomCorrectionMeasurementRetakesOnceThenWarnsAtEveryRate() async throws {
        for rate in Self.rates {
            for scenario in scenarios {
                let label = "\(scenario.label) at \(rate) Hz"
                let rig = try OfflineSetupRig(rate: rate)
                defer { rig.tearDown() }
                var transports: [RoomTransport] = []
                let expected = analysis(rate: rate)
                let controller = RoomCorrectionCalibrationController(
                    engine: rig.engine,
                    inputCatalog: OfflineInputCatalog(devices: [AudioInputDevice(
                        deviceID: 9_002, uid: OfflineSetupRig.inputUID, name: "Mic", nominalSampleRate: rate,
                        availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)])]),
                    permissionClient: OfflinePermission(status: .authorized),
                    transportFactory: { _, _, _, _ in
                        let transport = RoomTransport(ioDeviceID: nil)
                        transports.append(transport)
                        return transport
                    },
                    analysisOperation: { _, _, _ in expected })
                let late = ScriptedLateBlocks(scenario.perTake)
                controller.dropoutWatcher = MeasurementDropoutWatcher(lateBlocks: late)
                controller.prepareForUse()
                _ = try? controller.refreshInputDevices()
                controller.selectInput(uid: OfflineSetupRig.inputUID)
                try controller.beginMeasurement()
                var finished = false
                for _ in 0..<4 where !finished { finished = try controller.finishMeasurementIfComplete() }
                XCTAssertTrue(finished, label)
                XCTAssertEqual(transports.count, scenario.takes, label)
                if scenario.takes == 2 { XCTAssertTrue(transports[0].cancelled, "\(label): the late take is discarded") }
                let published = await controller.analyzeLatestCapture()
                XCTAssertTrue(published, label)
                let result = try XCTUnwrap(controller.latestAnalysis, label)
                XCTAssertEqual(hasDropoutWarning(result.left.quality.warnings), scenario.warned, label)
                XCTAssertEqual(hasDropoutWarning(result.right.quality.warnings), scenario.warned, label)
                XCTAssertEqual(controller.dropoutWatcher.notice != nil, scenario.warned, label)
            }
        }
    }

    // MARK: Listener lifecycle

    func testCancelAndFailureRemoveTheOverloadListener() async throws {
        let rig = try OfflineSetupRig(rate: 48_000)
        defer { rig.tearDown() }
        let registrar = OverloadRegistrar()
        let expected = analysis(rate: 48_000)
        let controller = RoomCorrectionCalibrationController(
            engine: rig.engine,
            inputCatalog: OfflineInputCatalog(devices: [AudioInputDevice(
                deviceID: 9_002, uid: OfflineSetupRig.inputUID, name: "Mic", nominalSampleRate: 48_000,
                availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)])]),
            permissionClient: OfflinePermission(status: .authorized),
            transportFactory: { _, _, _, _ in RoomTransport(ioDeviceID: 99) },
            analysisOperation: { _, _, _ in expected })
        controller.dropoutWatcher = MeasurementDropoutWatcher(lateBlocks: nil, registration: registrar.registration)
        controller.prepareForUse()
        _ = try? controller.refreshInputDevices()
        controller.selectInput(uid: OfflineSetupRig.inputUID)

        try controller.beginMeasurement()
        XCTAssertNotNil(registrar.blocks[99])
        registrar.notice(99)
        XCTAssertFalse(try controller.finishMeasurementIfComplete(), "one notice: retake")
        XCTAssertNotNil(registrar.blocks[99], "the retake listens again")
        XCTAssertNotNil(controller.dropoutWatcher.notice)
        controller.cancelMeasurement()
        XCTAssertNil(registrar.blocks[99], "cancel removes the listener")
        XCTAssertNil(controller.dropoutWatcher.notice, "cancel clears the retake notice")

        try controller.beginMeasurement()
        XCTAssertNotNil(registrar.blocks[99])
        controller.resetAfterFailure()
        XCTAssertNil(registrar.blocks[99], "reset removes the listener")

        try controller.beginMeasurement()
        _ = try controller.finishMeasurement()
        XCTAssertNil(registrar.blocks[99], "a direct finish removes the listener")
    }

    func testSharedCaptureTimeoutRemovesTheOverloadListener() async throws {
        var plan = MeasurementSeatPlan()
        let device = AudioInputDevice(
            deviceID: 5, uid: "uid-5", name: "Interface", nominalSampleRate: 48_000, availableSampleRateRanges: [])
        try plan.add(MeasurementSeat(device: device, channelIndex: 0))
        let registrar = OverloadRegistrar()
        let watcher = MeasurementDropoutWatcher(lateBlocks: nil, registration: registrar.registration)
        let never = NeverCompletes()
        do {
            _ = try await MultiMicMeasurementRunner.captureTake(
                plan: plan, timeoutSeconds: 0.05, pollSeconds: 0.005, dropouts: watcher) { @Sendable _, _ in never }
            XCTFail("expected a timeout")
        } catch {
            XCTAssertEqual(error as? MultiMicRunError, .timedOut)
        }
        XCTAssertTrue(never.cancelled)
        XCTAssertNil(registrar.blocks[31], "a timed-out take removes its listener")
        XCTAssertEqual(registrar.removed, 1)
    }

    private final class NeverCompletes: MultichannelCalibrationTransporting, Sendable {
        private let wasCancelled = Guarded(false)
        var cancelled: Bool { wasCancelled.value }
        var ioDeviceID: AudioObjectID? { 31 }
        func start() throws {}
        func snapshot() -> N60TargetedRoomMeasurementBridgeSnapshot? { N60TargetedRoomMeasurementBridgeSnapshot() }
        func finishAndMaterialize() throws -> MultichannelCalibrationCapture {
            MultichannelCalibrationCapture(samples: [], referenceSamples: nil, seatSamples: [])
        }
        func cancel() { wasCancelled.update { $0 = true } }
    }
}
