import Foundation
import XCTest
@testable import NotchSixty

/// E38 S23 (I9, G85–G89): the second half of design off the main actor. The prediction verification on load, select
/// and deploy, Guided Setup's level-only design, and the Speaker Calibration target and design run off the main actor;
/// stale results are refused; the crossover editor's response stays cheap enough for the main actor.
@MainActor
final class DesignOffMainPart2Tests: XCTestCase {
    private struct OutputCatalogFixture: OutputDeviceCataloging {
        func outputDevices() throws -> [AudioOutputDevice] { [] }
    }

    private static let standardRates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private static let tapCount = 32_768

    private struct Room {
        let root: URL
        let profiles: ProductProfileController
        let store: RoomCorrectionProjectStore
        let controller: RoomCorrectionProjectController

        /// A second controller on the same profiles and store, as after a relaunch: nothing remembered.
        @MainActor func fresh() -> RoomCorrectionProjectController {
            RoomCorrectionProjectController(profiles: profiles, store: store)
        }
    }

    private var roots: [URL] = []

    private struct NeverStarted: Error {}

    /// Yields until `condition` holds; throws rather than spinning forever if the work ended without starting.
    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<100_000 where !condition() { await Task.yield() }
        guard condition() else { throw NeverStarted() }
    }

    override func tearDown() {
        for root in roots { try? FileManager.default.removeItem(at: root) }
        roots = []
        super.tearDown()
    }

    /// One retained position at `rate` (a smooth room curve) and the Flat target.
    private func makeRoom(rate: Double) throws -> Room {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("NotchSixty-I9b-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        roots.append(root)
        let profiles = ProductProfileController(
            engine: AudioIOEngine(deviceCatalog: OutputCatalogFixture()),
            storageURL: root.appendingPathComponent("profiles-v1.json"))
        let store = RoomCorrectionProjectStore(rootDirectory: root.appendingPathComponent("Room Correction"))
        let controller = RoomCorrectionProjectController(profiles: profiles, store: store)
        let top = min(20_000, rate * 0.45)
        let frequencies = (0..<256).map { 20 * pow(top / 20, Double($0) / 255) }
        let quality = RoomCorrectionMeasurementQuality(
            clipped: false, playbackPeakDBFS: -18, capturePeakDBFS: -12, estimatedNoiseFloorDBFS: -70,
            estimatedSNRDB: 60, sweepComplete: true, directArrivalSeconds: 0.01,
            usableLowHz: frequencies.first, usableHighHz: frequencies.last, warnings: [])
        func channel(_ magnitude: [Double]) -> RoomCorrectionChannelMeasurement {
            RoomCorrectionChannelMeasurement(
                capturedAt: Date(timeIntervalSince1970: 1), rawCapture: [0, 0.25], impulseResponse: [1, 0],
                transferFunction: RoomCorrectionFrequencyResponse(
                    frequenciesHz: frequencies, magnitudeDB: magnitude, phaseRadians: frequencies.map { _ in 0 }),
                quality: quality)
        }
        _ = try controller.retainMeasurement(
            RoomCorrectionMeasurementAnalysis(
                sampleRate: rate,
                left: channel(frequencies.map { 4 * sin(log2($0 / 20) * 1.7) - 1 }),
                right: channel(frequencies.map { 3 * cos(log2($0 / 20) * 1.3) })),
            sweep: RoomCorrectionSweepSettings(
                sampleRate: rate, startFrequencyHz: 20, endFrequencyHz: top, durationSeconds: 5, levelDBFS: -18,
                leadInSeconds: 0.5, tailSeconds: 1, fadeSeconds: 0.02),
            microphone: RoomCorrectionMicrophone(
                stableID: "mic-1", displayName: "Measurement Mic", manufacturer: nil, inputChannelIndex: 0,
                calibration: nil))
        try controller.setTarget(RoomCorrectionBuiltInTarget.flat.curve)
        return Room(root: root, profiles: profiles, store: store, controller: controller)
    }

    private func parameters(rate: Double, boost: Double = 4) -> RoomCorrectionDesignParameters {
        RoomCorrectionDesignParameters(
            correctionLowHz: 30, correctionHighHz: min(20_000, rate * 0.45), smoothingOctaves: 1.0 / 6.0,
            maximumBoostDB: boost, maximumCutDB: 8, requestedTapCount: Self.tapCount)
    }

    private func expectedVerification(
        _ controller: RoomCorrectionProjectController, _ design: RoomCorrectionDesign
    ) throws -> RoomCorrectionDesignVerificationReport {
        try RoomCorrectionDesignPredictionVerifier().verify(
            design: design, positions: XCTUnwrap(controller.project).measurements)
    }

    // MARK: G86: verification on load, select and deploy

    /// Loading a project with a selected design (a relaunch: nothing remembered) verifies it off the main actor, and
    /// the report shown is the one a fresh verifier gives. Deploying from the fresh controller reuses that report.
    func testLoadVerifiesOffMainAndDeployReusesTheReportAtStandardRates() async throws {
        for rate in Self.standardRates {
            let label = "\(rate) Hz"
            let room = try makeRoom(rate: rate)
            let design = try await room.controller.generateDesignOffMain(parameters: parameters(rate: rate))

            let controller = room.fresh()
            let probe = MainThreadStallProbe()
            probe.start()
            try controller.reloadForSelectedPlaybackSystem()
            XCTAssertNil(controller.selectedDesignVerification, "\(label): not shown before it is made")
            XCTAssertTrue(controller.isVerifying, label)
            await controller.selectedVerificationSettled()
            probe.stop()
            XCTAssertNil(probe.failure("load at \(label)"))
            XCTAssertFalse(controller.isVerifying, label)
            XCTAssertEqual(controller.selectedDesign, design, label)
            XCTAssertEqual(controller.selectedDesignVerification, try expectedVerification(controller, design), label)
            XCTAssertNotNil(controller.knownVerification(for: design), label)

            let deployProbe = MainThreadStallProbe()
            deployProbe.start()
            try await controller.deploySelectedDesignOffMain()
            deployProbe.stop()
            XCTAssertNil(deployProbe.failure("deploy at \(label)"))
            XCTAssertEqual(room.profiles.selectedSystemProfile?.state.roomCorrection.enabled, true, label)
        }
    }

    /// Deploying straight after a relaunch (no report yet) verifies off the main actor and deploys.
    func testDeployWithNoReportVerifiesOffMain() async throws {
        for rate in [48_000.0, 384_000] {
            let room = try makeRoom(rate: rate)
            let design = try await room.controller.generateDesignOffMain(parameters: parameters(rate: rate))
            let controller = room.fresh()
            try controller.reloadForSelectedPlaybackSystem()
            XCTAssertNil(controller.knownVerification(for: design))
            let probe = MainThreadStallProbe()
            probe.start()
            try await controller.deploySelectedDesignOffMain()
            probe.stop()
            XCTAssertNil(probe.failure("\(rate) Hz"))
            XCTAssertEqual(controller.selectedDesignVerification, try expectedVerification(controller, design))
            XCTAssertEqual(room.profiles.selectedSystemProfile?.state.roomCorrection.enabled, true)
        }
    }

    /// Selecting another design shows its remembered report at once; after a relaunch it is verified off the main
    /// actor. A report that finishes after the selection moved on is not shown for the newly selected design.
    func testSelectShowsTheSelectedDesignsReportOnly() async throws {
        let rate = 48_000.0
        let room = try makeRoom(rate: rate)
        let first = try await room.controller.generateDesignOffMain(parameters: parameters(rate: rate, boost: 2), name: "A")
        let second = try await room.controller.generateDesignOffMain(parameters: parameters(rate: rate, boost: 6), name: "B")
        XCTAssertNotEqual(first.id, second.id)

        // Remembered: shown synchronously.
        try room.controller.selectDesign(id: first.id)
        XCTAssertFalse(room.controller.isVerifying)
        XCTAssertEqual(room.controller.selectedDesignVerification, try expectedVerification(room.controller, first))

        // Relaunch: select A (verifying), then B before A's report lands; only B's report is shown.
        let controller = room.fresh()
        try controller.reloadForSelectedPlaybackSystem()
        try controller.selectDesign(id: first.id)
        XCTAssertNil(controller.selectedDesignVerification)
        try controller.selectDesign(id: second.id)
        XCTAssertNil(controller.selectedDesignVerification)
        await controller.selectedVerificationSettled()
        XCTAssertEqual(controller.selectedDesign?.id, second.id)
        XCTAssertEqual(controller.selectedDesignVerification, try expectedVerification(controller, second))
    }

    /// The summary sheet's path: `prepareVerification` makes the report off the main actor so the view's
    /// `knownVerification` finds it; nothing is made for a missing design.
    func testPrepareVerificationFillsKnownVerification() async throws {
        let rate = 96_000.0
        let room = try makeRoom(rate: rate)
        let design = try await room.controller.generateDesignOffMain(parameters: parameters(rate: rate))
        let controller = room.fresh()
        try controller.reloadForSelectedPlaybackSystem()
        await controller.selectedVerificationSettled()
        let other = room.fresh()
        try other.reloadForSelectedPlaybackSystem()
        XCTAssertNil(other.knownVerification(for: design))
        await other.prepareVerification(designID: UUID())
        await other.prepareVerification(designID: design.id)
        XCTAssertEqual(other.knownVerification(for: design), try expectedVerification(other, design))
    }

    /// A project change while the deploy's verification runs deploys nothing.
    func testProjectChangeDuringDeployVerificationDeploysNothing() async throws {
        let rate = 48_000.0
        let room = try makeRoom(rate: rate)
        _ = try await room.controller.generateDesignOffMain(parameters: parameters(rate: rate))
        let controller = room.fresh()
        try controller.reloadForSelectedPlaybackSystem()
        let deploy = Task { @MainActor in try await controller.deploySelectedDesignOffMain() }
        // The selected design's check (started by the load) and the deploy's own are both running.
        try await waitUntil { controller.verificationsInFlight >= 2 }
        try controller.setTarget(RoomCorrectionBuiltInTarget.gentleDownwardTilt.curve)
        do {
            try await deploy.value
            XCTFail("a changed project must not deploy")
        } catch RoomCorrectionProjectControllerError.designInputsChanged {
        } catch {
            XCTFail("unexpected \(error)")
        }
        XCTAssertNotEqual(room.profiles.selectedSystemProfile?.state.roomCorrection.enabled, true)
    }

    // MARK: G89: lane kinds

    /// A target change while a lane (timing) design runs stores nothing.
    func testTargetChangeDuringLaneDesignStoresNothing() async throws {
        let rate = 48_000.0
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("NotchSixty-I9b-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        roots.append(root)
        let profiles = ProductProfileController(
            engine: AudioIOEngine(deviceCatalog: OutputCatalogFixture()),
            storageURL: root.appendingPathComponent("profiles-v1.json"))
        let controller = RoomCorrectionProjectController(
            profiles: profiles,
            store: RoomCorrectionProjectStore(rootDirectory: root.appendingPathComponent("Room Correction")))
        controller.pageTimingEnabled = true
        let cache = RoomCorrectionRateCache()
        controller.laneEnvironment = {
            RoomCorrectionPageLaneEnvironment(
                frontLeftLane: 0, frontRightLane: 1, programLaneCount: 2, subwooferCount: 0, sampleRates: [rate],
                plan: { design, rate in try cache.plan(for: design, sampleRate: rate) })
        }
        for seat in 0..<3 {
            _ = try controller.retainMeasurement(
                seatAnalysis(rate: rate, seat: seat),
                sweep: RoomCorrectionSweepSettings(
                    sampleRate: rate, startFrequencyHz: 20, endFrequencyHz: 20_000, durationSeconds: 5,
                    levelDBFS: -18, leadInSeconds: 0.5, tailSeconds: 1, fadeSeconds: 0.02),
                microphone: RoomCorrectionMicrophone(
                    stableID: "mic-1", displayName: "Measurement Mic", manufacturer: nil, inputChannelIndex: 0,
                    calibration: nil),
                name: "Seat \(seat + 1)")
        }
        try controller.setTarget(RoomCorrectionBuiltInTarget.flat.curve)
        let parameters = RoomCorrectionDesignParameters(
            correctionLowHz: 20, correctionHighHz: 20_000, smoothingOctaves: 1.0 / 6.0, maximumBoostDB: 6,
            maximumCutDB: 12, requestedTapCount: 1_024)

        let designsBefore = controller.project?.designs.count
        let design = Task { @MainActor in
            try await controller.generateKindDesign(kind: .levelAndTiming, parameters: parameters)
        }
        try await waitUntil { controller.isDesigning }
        try controller.setTarget(RoomCorrectionBuiltInTarget.gentleDownwardTilt.curve)
        do {
            _ = try await design.value
            XCTFail("a changed project must not store a lane design")
        } catch RoomCorrectionProjectControllerError.designInputsChanged {
        } catch {
            XCTFail("unexpected \(error)")
        }
        XCTAssertEqual(controller.project?.designs.count, designsBefore)

        // Unchanged, the same design is stored.
        let stored = try await controller.generateKindDesign(kind: .levelAndTiming, parameters: parameters)
        XCTAssertEqual(stored.kind, .levelAndTiming, controller.laneDesignNotice ?? "")
    }

    /// A seat with a direct sound, a reflection and a decaying mode (the page-timing fixture's shape).
    private func seatAnalysis(rate: Double, seat: Int) -> RoomCorrectionMeasurementAnalysis {
        func channel(right: Bool) -> RoomCorrectionChannelMeasurement {
            var ir = [Float](repeating: 0, count: Int(0.5 * rate))
            let arrival = Int(0.004 * rate) + seat * Int(0.0002 * rate) + (right ? Int(0.0001 * rate) : 0)
            ir[arrival] = 0.6
            ir[arrival + Int(0.001 * rate)] = 1.0
            let mode = 52.0 + Double(seat) + (right ? 3 : 0)
            for n in 0..<Int(0.3 * rate) {
                let t = Double(n) / rate
                ir[arrival + Int(0.003 * rate) + n] += Float(0.08 * exp(-t / 0.06) * sin(2 * .pi * mode * t))
            }
            let quality = RoomCorrectionMeasurementQuality(
                clipped: false, playbackPeakDBFS: -18, capturePeakDBFS: -12, estimatedNoiseFloorDBFS: -70,
                estimatedSNRDB: 45, sweepComplete: true, directArrivalSeconds: Double(arrival) / rate,
                usableLowHz: 100, usableHighHz: 1_000, warnings: [])
            return RoomCorrectionChannelMeasurement(
                capturedAt: Date(timeIntervalSince1970: Double(seat + 1)), rawCapture: [Float(seat + 1), 0.25],
                impulseResponse: ir,
                transferFunction: RoomCorrectionFrequencyResponse(
                    frequenciesHz: [100, 1_000], magnitudeDB: [0, 0], phaseRadians: [0.1, 0.2]),
                quality: quality)
        }
        return RoomCorrectionMeasurementAnalysis(sampleRate: rate, left: channel(right: false), right: channel(right: true))
    }

    // MARK: G85 and G88: Guided Setup and Speaker Calibration

    /// A 2.1 campaign measured through the Guided Setup wizard at `rate`.
    private func measuredRig(rate: Double) async throws -> OfflineSetupRig {
        let rig = try OfflineSetupRig(rate: rate)
        rig.chooseTwoPointOneThroughWizard()
        rig.model.selectMicrophone(uid: OfflineSetupRig.inputUID)
        rig.model.acceptSweepLevel(measuredSPLdBC: 75)
        rig.model.next()
        rig.model.next()
        rig.model.prepareMeasure()
        await rig.model.measureAll()
        XCTAssertNil(rig.model.message, "\(rate) Hz")
        return rig
    }

    /// The Speaker Calibration target and design run off the main actor at 48 and 384 kHz, and the target matches
    /// the one made on the main actor.
    func testSpeakerCalibrationTargetAndDesignKeepMainThreadResponsive() async throws {
        for rate in [48_000.0, 384_000] {
            let label = "\(rate) Hz"
            let rig = try await measuredRig(rate: rate)
            defer { rig.tearDown() }
            let calibration = rig.calibration
            XCTAssertTrue(calibration.campaignComplete, label)

            let probe = MainThreadStallProbe()
            probe.start()
            let report = try await calibration.generateIntelligentTargetOffMain(preference: .neutral)
            probe.stop()
            XCTAssertNil(probe.failure("target at \(label)"))
            XCTAssertEqual(calibration.intelligentTargetReport, report, label)
            XCTAssertEqual(try calibration.generateIntelligentTarget(preference: .neutral), report, "\(label): parity")

            let designProbe = MainThreadStallProbe()
            designProbe.start()
            let design = try await calibration.designCalibration()
            designProbe.stop()
            XCTAssertNil(designProbe.failure("design at \(label)"))
            XCTAssertEqual(calibration.latestDesign, design, label)
            XCTAssertFalse(calibration.isDesigning, label)
        }
    }

    /// A campaign change while the target or the design runs keeps neither; the campaign is not marked failed.
    func testCampaignChangeDuringTargetOrDesignKeepsNothing() async throws {
        let rig = try await measuredRig(rate: 48_000)
        defer { rig.tearDown() }
        let calibration = rig.calibration
        XCTAssertTrue(calibration.campaignComplete)

        let target = Task { @MainActor in try await calibration.generateIntelligentTargetOffMain(preference: .warm) }
        try await waitUntil { calibration.isDesigning }
        let seat = try XCTUnwrap(calibration.seats.first)
        try calibration.updateSeat(seat.id, name: "Sofa left", included: seat.included, weight: seat.weight)
        do {
            _ = try await target.value
            XCTFail("a changed campaign must not publish a target")
        } catch MultichannelCalibrationCampaignError.campaignChangedDuringDesign {
        } catch {
            XCTFail("unexpected \(error)")
        }
        XCTAssertNil(calibration.intelligentTargetReport)

        let stateBefore = calibration.state
        let design = Task { @MainActor in try await calibration.designCalibration() }
        try await waitUntil { calibration.isDesigning }
        try calibration.updateSeat(seat.id, name: "Sofa right", included: seat.included, weight: seat.weight)
        do {
            _ = try await design.value
            XCTFail("a changed campaign must not keep a design")
        } catch MultichannelCalibrationCampaignError.campaignChangedDuringDesign {
        } catch {
            XCTFail("unexpected \(error)")
        }
        XCTAssertNil(calibration.latestDesign)
        XCTAssertNotEqual(calibration.state, .failed)
        XCTAssertEqual(calibration.state, stateBefore)
        XCTAssertNotNil(calibration.lastErrorDescription)

        // Unchanged, both are kept.
        _ = try await calibration.generateIntelligentTargetOffMain(preference: .warm)
        _ = try await calibration.designCalibration()
        XCTAssertNotNil(calibration.latestDesign)
    }

    // MARK: G87: crossover design callers

    /// The crossover editor designs its filters and draws the summed response on the main actor; at every standard
    /// rate a three-way template and its response cost far less than the main-thread budget, so they stay there.
    func testCrossoverEditorDesignAndResponseAreCheapAtStandardRates() {
        func ep(_ i: UInt32) -> PhysicalOutputEndpoint { PhysicalOutputEndpoint(deviceUID: "dev", channelIndex: i) }
        for rate in Self.standardRates {
            let probe = MainThreadStallProbe()
            probe.start()
            let model = SpeakerRoutingEditorModel(
                context: SpeakerRoutingContext(programLanes: 2, subwoofers: 0, sampleRate: rate))
            XCTAssertTrue(model.applyTemplate(
                .threeWay,
                mains: [.init(lane: 0, name: "Left", endpoints: [ep(0), ep(1), ep(2)]),
                        .init(lane: 1, name: "Right", endpoints: [ep(3), ep(4), ep(5)])],
                crossoverHz: [300, 3_000]))
            for speaker in model.configuration.speakers {
                XCTAssertNotNil(model.summedMagnitudesDB(speaker, frequencies: model.plotFrequencies()), "\(rate) Hz")
            }
            probe.stop()
            XCTAssertNil(probe.failure("crossover at \(rate) Hz"))
        }
    }
}
