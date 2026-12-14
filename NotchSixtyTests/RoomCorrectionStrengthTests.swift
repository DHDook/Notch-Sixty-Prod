import Foundation
import XCTest
@testable import NotchSixty

/// E30 S2 (`e30.everyday`): correction strength. The core scales the correction (C harness `test_correct`,
/// `test_room_design`, eight rates); these tests cover the wiring: the value on the playback system and its snapshot
/// field, designs made with it, the off-main re-synthesis that installs the result, parking at 0, and flag off.
@MainActor
final class RoomCorrectionStrengthTests: XCTestCase {
    private struct OutputCatalogFixture: OutputDeviceCataloging {
        func outputDevices() throws -> [AudioOutputDevice] { [] }
    }

    private static let tapCount = 32_768
    private var roots: [URL] = []

    override func tearDown() {
        for root in roots { try? FileManager.default.removeItem(at: root) }
        roots = []
        super.tearDown()
    }

    private func makeController(rate: Double, everyday: Bool = true) throws -> RoomCorrectionProjectController {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("NotchSixty-E30S2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        roots.append(root)
        let profiles = ProductProfileController(
            engine: AudioIOEngine(deviceCatalog: OutputCatalogFixture()),
            storageURL: root.appendingPathComponent("profiles-v1.json"))
        let controller = RoomCorrectionProjectController(
            profiles: profiles,
            store: RoomCorrectionProjectStore(rootDirectory: root.appendingPathComponent("Room Correction")))
        controller.everydayEnabled = everyday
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
        return controller
    }

    private func parameters(rate: Double) -> RoomCorrectionDesignParameters {
        RoomCorrectionDesignParameters(
            correctionLowHz: 30, correctionHighHz: min(20_000, rate * 0.45), smoothingOctaves: 1.0 / 6.0,
            maximumBoostDB: 4, maximumCutDB: 8, requestedTapCount: Self.tapCount)
    }

    // MARK: the snapshot field

    func testStrengthIsAFieldOfThePlaybackSystemStateAndOldStateDecodesAsOne() throws {
        var state = PlaybackSystemState()
        XCTAssertNil(state.correctionStrength)
        XCTAssertEqual(state.effectiveCorrectionStrength, 1)
        let plain = try JSONEncoder().encode(state)
        XCTAssertFalse(String(decoding: plain, as: UTF8.self).contains("correctionStrength"), "unset leaves the stored profile as before")
        XCTAssertEqual(try JSONDecoder().decode(PlaybackSystemState.self, from: plain), state)
        state.correctionStrength = 0.4
        let data = try JSONEncoder().encode(state)
        XCTAssertEqual(try JSONDecoder().decode(PlaybackSystemState.self, from: data).correctionStrength, 0.4)
    }

    func testTheProfileStoresClampsAndPersistsTheStrength() throws {
        let controller = try makeController(rate: 48_000)
        let profiles = controller.profiles
        XCTAssertEqual(controller.correctionStrength, 1)
        profiles.setSelectedSystemCorrectionStrength(0.5)
        XCTAssertEqual(controller.correctionStrength, 0.5)
        profiles.setSelectedSystemCorrectionStrength(7)
        XCTAssertNil(profiles.selectedSystemProfile?.state.correctionStrength, "1 is stored as unset")
        profiles.setSelectedSystemCorrectionStrength(-3)
        XCTAssertEqual(controller.correctionStrength, 0)
        profiles.setSelectedSystemCorrectionStrength(.nan)
        XCTAssertEqual(controller.correctionStrength, 0, "a non-finite value changes nothing")
        profiles.setSelectedSystemCorrectionStrength(0.25)
        XCTAssertEqual(profiles.selectedSystemProfile?.state.correctionStrength, 0.25)
    }

    // MARK: designs carry the strength

    /// At the standard rates a preview with strength 1 equals today's, 0.5 is half the dB, 0 is exactly 0 dB.
    func testPreviewScalesInTheCoreAtTheStandardRates() throws {
        for rate in [44_100.0, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000] {
            let label = "\(rate) Hz"
            let controller = try makeController(rate: rate)
            let params = parameters(rate: rate)
            let base = try controller.previewDesign(parameters: params)
            controller.profiles.setSelectedSystemCorrectionStrength(1)
            let full = try controller.previewDesign(parameters: params)
            XCTAssertEqual(full, base, label)
            XCTAssertGreaterThan(base.maximumPositiveCorrectionDB, 0.5, label)
            controller.profiles.setSelectedSystemCorrectionStrength(0.5)
            let half = try controller.previewDesign(parameters: params)
            for (h, f) in zip(half.leftCorrectionResponse.magnitudeDB, full.leftCorrectionResponse.magnitudeDB) {
                XCTAssertEqual(h, 0.5 * f, accuracy: 1e-9, label)
            }
            controller.profiles.setSelectedSystemCorrectionStrength(0)
            let zero = try controller.previewDesign(parameters: params)
            XCTAssertTrue(zero.leftCorrectionResponse.magnitudeDB.allSatisfy { $0 == 0 }, label)
            XCTAssertTrue(zero.rightCorrectionResponse.magnitudeDB.allSatisfy { $0 == 0 }, label)
            XCTAssertEqual(zero.estimatedHeadroomDB, 0, label)
        }
    }

    func testFlagOffIgnoresTheStrength() async throws {
        let controller = try makeController(rate: 48_000, everyday: false)
        let params = parameters(rate: 48_000)
        let base = try controller.previewDesign(parameters: params)
        controller.profiles.setSelectedSystemCorrectionStrength(0.5)
        XCTAssertEqual(try controller.previewDesign(parameters: params), base)
        let design = try await controller.generateDesignOffMain(parameters: params)
        XCTAssertNil(design.parameters.strength)
        try await controller.setCorrectionStrength(0.2)
        XCTAssertEqual(controller.correctionStrength, 0.5, "off: the call does nothing")
    }

    // MARK: re-synthesis

    func testChangingTheStrengthResynthesisesTheInstalledDesignOffMainAndFullStrengthComesBackBitIdentical() async throws {
        for rate in [48_000.0, 384_000] {
            let label = "\(rate) Hz"
            let controller = try makeController(rate: rate)
            let original = try await controller.generateDesignOffMain(parameters: parameters(rate: rate))
            try await controller.deploySelectedDesignOffMain()
            XCTAssertEqual(controller.installedDesign?.id, original.id, label)
            let count = controller.designs.count

            let probe = MainThreadStallProbe()
            probe.start()
            try await controller.setCorrectionStrength(0.5)
            probe.stop()
            XCTAssertNil(probe.failure("strength 0.5 at \(label)"))
            let half = try XCTUnwrap(controller.installedDesign)
            XCTAssertNotEqual(half.id, original.id, label)
            XCTAssertEqual(half.parameters.strength, 0.5, label)
            XCTAssertNotEqual(half.filter.leftTaps, original.filter.leftTaps, label)
            XCTAssertEqual(controller.designs.count, count, "the control edits the installed design in place, \(label)")
            XCTAssertEqual(controller.profiles.selectedSystemProfile?.state.roomCorrection.enabled, true, label)
            XCTAssertEqual(controller.profiles.selectedSystemProfile?.state.correctionStrength, 0.5, label)

            // 0 parks the stage; the filter stays stored.
            try await controller.setCorrectionStrength(0)
            XCTAssertEqual(controller.profiles.selectedSystemProfile?.state.roomCorrection.enabled, false, label)
            XCTAssertNotNil(controller.profiles.selectedSystemProfile?.state.roomCorrection.filter, label)

            // Back to 1: re-synthesised, switched on, and the filter is the original's bit for bit.
            try await controller.setCorrectionStrength(1)
            let full = try XCTUnwrap(controller.installedDesign)
            XCTAssertNil(full.parameters.strength, label)
            XCTAssertEqual(full.filter.leftTaps, original.filter.leftTaps, label)
            XCTAssertEqual(full.filter.rightTaps, original.filter.rightTaps, label)
            XCTAssertEqual(controller.profiles.selectedSystemProfile?.state.roomCorrection.enabled, true, label)
        }
    }

    func testAnUserSwitchedOffCorrectionStaysOffWhenTheStrengthChanges() async throws {
        let controller = try makeController(rate: 48_000)
        let original = try await controller.generateDesignOffMain(parameters: parameters(rate: 48_000))
        try await controller.deploySelectedDesignOffMain()
        try controller.profiles.setSelectedSystemRoomCorrectionEnabled(false)
        try await controller.setCorrectionStrength(0.6)
        XCTAssertEqual(controller.installedDesign?.id, original.id, "nothing was re-synthesised")
        XCTAssertEqual(controller.profiles.selectedSystemProfile?.state.roomCorrection.enabled, false)
        XCTAssertEqual(controller.correctionStrength, 0.6, "the next design uses it")
        let next = try await controller.generateDesignOffMain(parameters: parameters(rate: 48_000))
        XCTAssertEqual(next.parameters.strength, 0.6)
    }

    func testALaterChangeReplacesOneStillRunning() async throws {
        let controller = try makeController(rate: 48_000)
        _ = try await controller.generateDesignOffMain(parameters: parameters(rate: 48_000))
        try await controller.deploySelectedDesignOffMain()
        // Start the first call and let it reach its off-main design before the second begins (two `async let`s may
        // start in either order, which would make 0.3 the later call).
        let first = Task { @MainActor in try await controller.setCorrectionStrength(0.3) }
        for _ in 0..<100_000 where controller.correctionStrength != 0.3 { await Task.yield() }
        XCTAssertEqual(controller.correctionStrength, 0.3)
        try await controller.setCorrectionStrength(0.7)
        try await first.value
        XCTAssertEqual(controller.correctionStrength, 0.7)
        XCTAssertEqual(controller.installedDesign?.parameters.strength, 0.7)
        XCTAssertEqual(controller.designs.count, 1, "no stray designs are left behind")
    }

    // MARK: text

    func testTheControlTextIsHonestAboutWhatIsScaled() {
        XCTAssertEqual(RoomCorrectionStrengthText.percent(0.55), "55 %")
        XCTAssertTrue(RoomCorrectionStrengthText.detail(1).contains("never scaled"))
        XCTAssertTrue(RoomCorrectionStrengthText.detail(0.5).contains("50 %"))
        XCTAssertTrue(RoomCorrectionStrengthText.detail(0).contains("switched off"))
    }
    // MARK: E30 S3 measurement context

    /// A new design records the live context while `e30.everyday` is on, the deployed summary copies it, and a
    /// rate-adapted or strength-resynthesised design is stamped again; flag off stamps nothing.
    func testNewDesignsRecordTheMeasurementContextAndTheSummaryCopiesIt() async throws {
        let live = MeasurementContext(outputUID: "dac-1", routing: 11, arrangement: 22)
        let on = try makeController(rate: 48_000)
        on.measurementContextProvider = { live }
        let design = try await on.generateDesignOffMain(parameters: parameters(rate: 48_000))
        XCTAssertEqual(design.measurementContext, live)
        XCTAssertEqual(on.project?.designs.first { $0.id == design.id }?.measurementContext, live)
        XCTAssertEqual(try on.deploymentSummary(for: design).measurementContext, live)

        let off = try makeController(rate: 48_000, everyday: false)
        off.measurementContextProvider = { live }
        let plain = try await off.generateDesignOffMain(parameters: parameters(rate: 48_000))
        XCTAssertNil(plain.measurementContext)
        XCTAssertNil(try off.deploymentSummary(for: plain).measurementContext)
    }
}
