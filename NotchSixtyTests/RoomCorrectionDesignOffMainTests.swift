import Foundation
import XCTest
@testable import NotchSixty

/// E38 S22 (I9): the room-correction target, preview and FIR design run off the main actor. A main-thread stall probe
/// fails the test when the main thread is blocked longer than `MainThreadStallProbe.budget` while they run.
@MainActor
final class RoomCorrectionDesignOffMainTests: XCTestCase {
    private struct OutputCatalogFixture: OutputDeviceCataloging {
        func outputDevices() throws -> [AudioOutputDevice] { [] }
    }

    private static let standardRates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private static let tapCount = 32_768

    private var roots: [URL] = []

    override func tearDown() async throws {
        for root in roots { try? FileManager.default.removeItem(at: root) }
        roots = []
    }

    /// A controller with one retained position at `rate`: a smooth room curve on a log grid from 20 Hz to the
    /// sweep's top, and the Flat target.
    private func makeController(rate: Double) throws -> RoomCorrectionProjectController {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("NotchSixty-I9-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        roots.append(root)
        let profiles = ProductProfileController(
            engine: AudioIOEngine(deviceCatalog: OutputCatalogFixture()),
            storageURL: root.appendingPathComponent("profiles-v1.json"))
        let controller = RoomCorrectionProjectController(
            profiles: profiles,
            store: RoomCorrectionProjectStore(rootDirectory: root.appendingPathComponent("Room Correction")))
        let top = min(20_000, rate * 0.45)
        let frequencies = (0..<256).map { 20 * pow(top / 20, Double($0) / 255) }
        let left = frequencies.map { 4 * sin(log2($0 / 20) * 1.7) - 1 }
        let right = frequencies.map { 3 * cos(log2($0 / 20) * 1.3) }
        _ = try controller.retainMeasurement(
            analysis(rate: rate, frequencies: frequencies, left: left, right: right),
            sweep: RoomCorrectionSweepSettings(
                sampleRate: rate, startFrequencyHz: 20, endFrequencyHz: top, durationSeconds: 5, levelDBFS: -18,
                leadInSeconds: 0.5, tailSeconds: 1, fadeSeconds: 0.02),
            microphone: RoomCorrectionMicrophone(
                stableID: "mic-1", displayName: "Measurement Mic", manufacturer: nil, inputChannelIndex: 0,
                calibration: nil))
        try controller.setTarget(RoomCorrectionBuiltInTarget.flat.curve)
        return controller
    }

    private func analysis(
        rate: Double, frequencies: [Double], left: [Double], right: [Double]
    ) -> RoomCorrectionMeasurementAnalysis {
        let quality = RoomCorrectionMeasurementQuality(
            clipped: false, playbackPeakDBFS: -18, capturePeakDBFS: -12, estimatedNoiseFloorDBFS: -70,
            estimatedSNRDB: 60, sweepComplete: true, directArrivalSeconds: 0.01,
            usableLowHz: frequencies.first, usableHighHz: frequencies.last, warnings: [])
        func channel(_ magnitude: [Double]) -> RoomCorrectionChannelMeasurement {
            RoomCorrectionChannelMeasurement(
                capturedAt: Date(timeIntervalSince1970: 1), rawCapture: [0, 0.25], impulseResponse: [1, 0],
                transferFunction: RoomCorrectionFrequencyResponse(
                    frequenciesHz: frequencies, magnitudeDB: magnitude,
                    phaseRadians: frequencies.map { _ in 0 }),
                quality: quality)
        }
        return RoomCorrectionMeasurementAnalysis(sampleRate: rate, left: channel(left), right: channel(right))
    }

    private func parameters(rate: Double) -> RoomCorrectionDesignParameters {
        RoomCorrectionDesignParameters(
            correctionLowHz: 30, correctionHighHz: min(20_000, rate * 0.45), smoothingOctaves: 1.0 / 6.0,
            maximumBoostDB: 4, maximumCutDB: 8, requestedTapCount: Self.tapCount)
    }

    /// The probe itself: a main thread blocked for 400 ms is reported as a gap, and 400 ms of computing on the main
    /// thread as CPU time, so a pass below the budgets means something.
    func testProbeReportsABlockedMainThread() {
        let probe = MainThreadStallProbe()
        probe.start()
        Thread.sleep(forTimeInterval: 0.4)
        XCTAssertLessThan(probe.stop(), 0.1, "sleeping is not computing")
        XCTAssertGreaterThanOrEqual(probe.longestGap, 0.35)
    }

    /// E38 S23 (G89): the probe measures the work, not the host. Three seconds of an idle main actor (awaiting, as a
    /// test does while the design runs off it) has no long CPU stretch, though the test host's own main-thread work
    /// adds up (about 0.1 s over 3 s locally, several times that on CI).
    ///
    /// E40 S5 (G13): the measured window must have no device coming or going, since the host then redraws its window
    /// (0.10 to 0.24 s in one stretch). A window with a change is measured again; the pass mark is unchanged.
    func testProbeCostsNoCPUWhileTheMainActorWaits() async throws {
        let probe = MainThreadStallProbe()
        for attempt in 1...8 {
            try await DeviceListWatch.waitForQuiet(1.5)
            probe.start()
            try await Task.sleep(nanoseconds: 3_000_000_000)
            probe.stop()
            if probe.deviceListChanges > 0 {
                print("idle window \(attempt): \(probe.deviceListChanges) device list changes, longest stretch "
                    + "\(probe.longestBurst) s; measuring again")
                continue
            }
            XCTAssertLessThan(probe.longestBurst, 0.1, "idle main thread: longest stretch \(probe.longestBurst) s")
            XCTAssertGreaterThan(probe.beats, 10)
            XCTAssertNil(probe.failure("idle"))
            print("idle window \(attempt): longest stretch \(probe.longestBurst) s")
            return
        }
        XCTFail("the Core Audio device list changed during every idle window; unplug or wake the device that drops")
    }

    /// E38 S23 (G89): the CPU pass mark. Spinning until the main thread has used 400 ms of CPU is reported as at least
    /// that, whatever the host load (a loaded host only makes the spin take longer).
    func testProbeReportsComputingOnTheMainThread() {
        let probe = MainThreadStallProbe()
        probe.start()
        let start = MainThreadStallProbe.threadCPUNanoseconds()
        var x = 0.0
        while MainThreadStallProbe.threadCPUNanoseconds() - start < 400_000_000 { x += sin(x + 1) }
        XCTAssertGreaterThanOrEqual(probe.stop(), 0.4)
        XCTAssertNotNil(probe.failure("spin"))
        XCTAssertFalse(x.isNaN)
    }

    /// The FIR design and its verification at each standard rate keep the main thread responsive (before S22 the
    /// verification alone blocked it about 3 s per design), store the same filter as the synchronous design, and
    /// clear the in-flight count.
    func testGenerateDesignOffMainKeepsMainThreadResponsiveAtStandardRates() async throws {
        for rate in Self.standardRates {
            let controller = try makeController(rate: rate)
            let created = Date(timeIntervalSince1970: 900)
            let probe = MainThreadStallProbe()
            probe.start()
            let design = try await controller.generateDesignOffMain(
                parameters: parameters(rate: rate), name: "Off main", createdAt: created)
            probe.stop()
            XCTAssertNil(probe.failure("\(rate) Hz"))
            XCTAssertGreaterThan(probe.beats, 1, "\(rate) Hz")
            XCTAssertFalse(controller.isDesigning)
            XCTAssertEqual(design.filter.sampleRate, rate)
            XCTAssertEqual(design.filter.leftTaps.count, Self.tapCount)
            XCTAssertEqual(controller.selectedDesign?.id, design.id)
            XCTAssertEqual(try controller.store.load(XCTUnwrap(controller.project?.id)).designs, [design])
            // The verification made off the main actor is the one a fresh verifier gives.
            XCTAssertEqual(
                controller.selectedDesignVerification,
                try RoomCorrectionDesignPredictionVerifier().verify(
                    design: design, positions: XCTUnwrap(controller.project).measurements), "\(rate) Hz")

            // Parity with the synchronous design at the lowest and highest rate (each costs a design on main).
            guard rate == Self.standardRates.first || rate == Self.standardRates.last else { continue }
            let reference = try controller.generateDesign(
                parameters: parameters(rate: rate), name: "Off main", createdAt: created)
            XCTAssertEqual(reference.filter.leftTaps, design.filter.leftTaps, "\(rate) Hz")
            XCTAssertEqual(reference.filter.rightTaps, design.filter.rightTaps, "\(rate) Hz")
            XCTAssertEqual(reference.recommendedHeadroomDB, design.recommendedHeadroomDB, "\(rate) Hz")
        }
    }

    func testPreviewAndIntelligentTargetOffMainKeepMainThreadResponsive() async throws {
        for rate in [48_000.0, 384_000.0] {
            let controller = try makeController(rate: rate)
            let probe = MainThreadStallProbe()
            probe.start()
            let preview = try await controller.previewDesignOffMain(parameters: parameters(rate: rate))
            let report = try await controller.generateIntelligentTargetOffMain(
                preference: .neutral, parameters: parameters(rate: rate), modifiedAt: Date(timeIntervalSince1970: 50))
            probe.stop()
            XCTAssertNil(probe.failure("\(rate) Hz"))
            XCTAssertFalse(controller.isDesigning)
            XCTAssertEqual(controller.target, report.target)
            XCTAssertEqual(controller.lastGeneratedTargetReport, report)

            let controllerB = try makeController(rate: rate)
            XCTAssertEqual(try controllerB.previewDesign(parameters: parameters(rate: rate)), preview, "\(rate) Hz")
            XCTAssertEqual(
                try controllerB.generateIntelligentTarget(
                    preference: .neutral, parameters: parameters(rate: rate),
                    modifiedAt: Date(timeIntervalSince1970: 50)),
                report, "\(rate) Hz")
        }
    }

    /// A target change while the design runs off the main actor: the design is not stored and the error says why.
    func testProjectChangeDuringOffMainDesignStoresNothing() async throws {
        let controller = try makeController(rate: 96_000)
        let task = Task { @MainActor in
            try await controller.generateDesignOffMain(parameters: parameters(rate: 96_000))
        }
        while !controller.isDesigning { await Task.yield() }
        try controller.setTarget(RoomCorrectionBuiltInTarget.gentleDownwardTilt.curve, modifiedAt: Date(timeIntervalSince1970: 7))
        do {
            _ = try await task.value
            XCTFail("a design of changed inputs was stored")
        } catch {
            XCTAssertEqual(error as? RoomCorrectionProjectControllerError, .designInputsChanged)
        }
        XCTAssertTrue(controller.designs.isEmpty)
        XCTAssertFalse(controller.isDesigning)
        XCTAssertNotNil(RoomCorrectionProjectControllerError.designInputsChanged.errorDescription)
    }
}
