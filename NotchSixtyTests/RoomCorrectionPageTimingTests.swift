import Foundation
import XCTest
@testable import NotchSixty

/// E38 S6 (I3, notes 2 and 3): the Room Correction page keeps each position's impulse responses and arrivals and designs
/// the lane kinds from them, built dark behind `e38.page-timing-correction`. Real core design and synthesis at the eight
/// standard rates through the production controller, store and profile install.
@MainActor
final class RoomCorrectionPageTimingTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    private struct OutputCatalogFixture: OutputDeviceCataloging {
        func outputDevices() throws -> [AudioOutputDevice] { [] }
    }

    private struct Fixture {
        let root: URL
        let profiles: ProductProfileController
        let controller: RoomCorrectionProjectController
        let cache = RoomCorrectionRateCache()
    }

    private func makeFixture(rates: [Double] = [48_000], flag: Bool = true) throws -> Fixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("NotchSixty-E38S6-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let engine = AudioIOEngine(deviceCatalog: OutputCatalogFixture())
        let profiles = ProductProfileController(engine: engine, storageURL: root.appendingPathComponent("profiles-v1.json"))
        let store = RoomCorrectionProjectStore(rootDirectory: root.appendingPathComponent("Room Correction", isDirectory: true))
        let controller = RoomCorrectionProjectController(profiles: profiles, store: store)
        controller.pageTimingEnabled = flag
        let fixture = Fixture(root: root, profiles: profiles, controller: controller)
        let cache = fixture.cache
        controller.laneEnvironment = {
            RoomCorrectionPageLaneEnvironment(
                frontLeftLane: 0, frontRightLane: 1, programLaneCount: 2, subwooferCount: 0, sampleRates: rates,
                plan: { design, rate in try cache.plan(for: design, sampleRate: rate) })
        }
        return fixture
    }

    private func sweep(rate: Double) -> RoomCorrectionSweepSettings {
        RoomCorrectionSweepSettings(
            sampleRate: rate, startFrequencyHz: 20, endFrequencyHz: min(20_000, rate * 0.45), durationSeconds: 5,
            levelDBFS: -18, leadInSeconds: 0.5, tailSeconds: 1, fadeSeconds: 0.02)
    }

    private let microphone = RoomCorrectionMicrophone(
        stableID: "mic-1", displayName: "Measurement Mic", manufacturer: nil, inputChannelIndex: 0, calibration: nil)

    /// A coherent seat: a weak direct sound, a stronger reflection 1 ms later (excess phase) and a decaying mode.
    /// Each seat arrives a little later than the last, and the right speaker is a little later than the left.
    private func impulse(rate: Double, seat: Int, right: Bool) -> (ir: [Float], arrivalFrames: Int) {
        let frames = Int(0.5 * rate)
        var ir = [Float](repeating: 0, count: frames)
        let arrival = Int(0.004 * rate) + seat * Int(0.0002 * rate) + (right ? Int(0.0001 * rate) : 0)
        ir[arrival] = 0.6
        ir[arrival + Int(0.001 * rate)] = 1.0
        let mode = 52.0 + Double(seat) + (right ? 3 : 0)
        for n in 0..<Int(0.3 * rate) {
            let t = Double(n) / rate
            ir[arrival + Int(0.003 * rate) + n] += Float(0.08 * exp(-t / 0.06) * sin(2 * .pi * mode * t))
        }
        return (ir, arrival)
    }

    private func analysis(
        rate: Double, seat: Int, capturedAt: TimeInterval, withInputs: Bool = true
    ) -> RoomCorrectionMeasurementAnalysis {
        func channel(right: Bool) -> RoomCorrectionChannelMeasurement {
            let measured = impulse(rate: rate, seat: seat, right: right)
            let quality = RoomCorrectionMeasurementQuality(
                clipped: false, playbackPeakDBFS: -18, capturePeakDBFS: -12, estimatedNoiseFloorDBFS: -70,
                estimatedSNRDB: 45, sweepComplete: true,
                directArrivalSeconds: withInputs ? Double(measured.arrivalFrames) / rate : nil,
                usableLowHz: 100, usableHighHz: 1_000, warnings: [])
            return RoomCorrectionChannelMeasurement(
                capturedAt: Date(timeIntervalSince1970: capturedAt), rawCapture: [Float(capturedAt), 0.25],
                impulseResponse: withInputs ? measured.ir : [],
                transferFunction: RoomCorrectionFrequencyResponse(
                    frequenciesHz: [100, 1_000], magnitudeDB: [0, 0], phaseRadians: [0.1, 0.2]),
                quality: quality)
        }
        return RoomCorrectionMeasurementAnalysis(sampleRate: rate, left: channel(right: false), right: channel(right: true))
    }

    @discardableResult
    private func retainSeats(_ fixture: Fixture, rate: Double, count: Int = 3, withInputs: Bool = true) throws -> [UUID] {
        let ids = try (0..<count).map { seat in
            try fixture.controller.retainMeasurement(
                analysis(rate: rate, seat: seat, capturedAt: Double(seat + 1), withInputs: withInputs),
                sweep: sweep(rate: rate), microphone: microphone, name: "Seat \(seat + 1)")
        }
        try fixture.controller.setTarget(RoomCorrectionBuiltInTarget.flat.curve)
        return ids
    }

    private let pageParameters = RoomCorrectionDesignParameters(
        correctionLowHz: 100, correctionHighHz: 1_000, smoothingOctaves: 1.0 / 6.0, maximumBoostDB: 4, maximumCutDB: 6,
        requestedTapCount: 1_024)

    /// The core's own defaults as page parameters, so the page and the guided step design with the same settings.
    private let coreDefaultParameters = RoomCorrectionDesignParameters(
        correctionLowHz: 20, correctionHighHz: 20_000, smoothingOctaves: 1.0 / 6.0, maximumBoostDB: 6, maximumCutDB: 12,
        requestedTapCount: 1_024)

    private func seats(_ fixture: Fixture, right: Bool) -> [RoomCorrectionCore.SeatImpulseResponse] {
        RoomCorrectionPageTiming.seats(fixture.controller.positions, pass: right ? .right : .left)
    }

    // MARK: Inputs kept (note 2)

    func testImpulseResponsesAndArrivalsSurviveSaveRetakeCompactionAndReload() throws {
        let rate = 48_000.0
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let ids = try retainSeats(fixture, rate: rate)
        let before = fixture.controller.positions
        XCTAssertNil(RoomCorrectionPageTiming.inputRefusal(before))

        // A retake: another position is retained and the first is dropped from the design.
        _ = try fixture.controller.retainMeasurement(
            analysis(rate: rate, seat: 3, capturedAt: 9), sweep: sweep(rate: rate), microphone: microphone, name: "Retake")
        try fixture.controller.setMeasurementIncluded(id: ids[0], included: false)

        let projectID = try XCTUnwrap(fixture.controller.project?.id)
        let reloaded = try fixture.controller.store.load(projectID)
        XCTAssertEqual(reloaded.measurements.count, 4)
        for (stored, original) in zip(reloaded.measurements, before) {
            XCTAssertEqual(stored.left.impulseResponse, original.left.impulseResponse)
            XCTAssertEqual(stored.right.impulseResponse, original.right.impulseResponse)
            XCTAssertEqual(stored.left.quality.directArrivalSeconds, original.left.quality.directArrivalSeconds)
            XCTAssertEqual(stored.right.quality.directArrivalSeconds, original.right.quality.directArrivalSeconds)
        }

        // Compaction: saving again drops unreferenced sidecars and keeps every referenced one.
        let samples = fixture.controller.store.rootDirectory.appendingPathComponent(projectID.uuidString.lowercased())
            .appendingPathComponent("samples")
        try Data([1, 2, 3]).write(to: samples.appendingPathComponent("orphan.f32"))
        try fixture.controller.store.save(reloaded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: samples.appendingPathComponent("orphan.f32").path))
        XCTAssertEqual(try fixture.controller.store.load(projectID).measurements, reloaded.measurements)
    }

    func testAnOldProjectWithInlineArraysLoadsAndPositionsWithoutInputsAreLevelOnly() throws {
        let rate = 48_000.0
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try retainSeats(fixture, rate: rate, count: 2, withInputs: false)
        var project = try XCTUnwrap(fixture.controller.project)
        project.measurements[0].left.impulseResponse = [1, 0, 0]
        let legacyDirectory = fixture.controller.store.projectDirectory(for: project.id)
        try FileManager.default.removeItem(at: fixture.controller.store.projectURL(for: project.id))
        try JSONEncoder().encode(project).write(to: fixture.controller.store.legacyProjectURL(for: project.id))
        _ = legacyDirectory
        let loaded = try fixture.controller.store.load(project.id)
        XCTAssertEqual(loaded.measurements[0].left.impulseResponse, [1, 0, 0])
        XCTAssertTrue(loaded.designs.isEmpty)

        let refusal = RoomCorrectionPageTiming.inputRefusal(loaded.measurements)
        XCTAssertNotNil(refusal, "a position without its impulse response allows level only")
        XCTAssertNotNil(RoomCorrectionPageTiming.refusal(kind: .levelAndTiming, positions: loaded.measurements, hasLanes: true))
        XCTAssertNil(RoomCorrectionPageTiming.refusal(kind: .levelOnly, positions: loaded.measurements, hasLanes: true))
    }

    // MARK: Level only is unchanged

    func testLevelOnlyIsBitIdenticalToTodaysDesignAndOldDesignsDecode() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try retainSeats(fixture, rate: 48_000)
        let today = try fixture.controller.generateDesign(parameters: pageParameters, name: "Today")
        let page = try await fixture.controller.generateKindDesign(kind: .levelOnly, parameters: pageParameters, name: "Today")
        XCTAssertEqual(page.filter, today.filter)
        XCTAssertEqual(page.predictedLeftResponse, today.predictedLeftResponse)
        XCTAssertNil(page.kind)
        XCTAssertNil(page.laneInstall)
        XCTAssertEqual(page.effectiveKind, .levelOnly)
        XCTAssertNil(fixture.controller.laneDesignNotice)

        // An old design (no kind, no lanes) encodes without the new keys and decodes as level only.
        let encoded = try JSONEncoder().encode(page)
        let text = String(decoding: encoded, as: UTF8.self)
        XCTAssertFalse(text.contains("laneInstall"))
        XCTAssertFalse(text.contains("\"kind\""))
        XCTAssertEqual(try JSONDecoder().decode(RoomCorrectionDesign.self, from: encoded), page)

        // Flag off: a lane kind designs level only, as before.
        fixture.controller.pageTimingEnabled = false
        let off = try await fixture.controller.generateKindDesign(kind: .timingOnly, parameters: pageParameters)
        XCTAssertNil(off.kind)
        XCTAssertNil(off.laneInstall)
    }

    // MARK: Lane kinds (note 3)

    func testLevelAndTimingEqualsTheGuidedGridsAndStaysNearLevelOnlyAtEveryRate() async throws {
        for rate in Self.rates {
            let fixture = try makeFixture(rates: [rate])
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            try retainSeats(fixture, rate: rate)
            let design = try await fixture.controller.generateKindDesign(
                kind: .levelAndTiming, parameters: coreDefaultParameters, name: "Mixed")
            let label = "\(rate) Hz"
            XCTAssertEqual(design.kind, .levelAndTiming, "\(label): \(fixture.controller.laneDesignNotice ?? "")")
            let install = try XCTUnwrap(design.laneInstall, label)
            XCTAssertEqual(install.design.latencyMode, .music50ms, label)
            XCTAssertEqual(install.design.correctionKind, .levelAndTiming, label)
            XCTAssertEqual(install.design.lanes.map(\.lane), [0, 1], label)
            XCTAssertEqual(install.programLaneCount, 2, label)

            for (lane, right) in zip(install.design.lanes, [false, true]) {
                let guided = try RoomCorrectionCore.designGrid(
                    seats: seats(fixture, right: right), sampleRate: rate, mainSeat: 0, mode: .music50ms)
                XCTAssertEqual(lane.grid, guided, "\(label): the page's grid is the guided step's grid")

                // Mixed magnitude within 1 dB of the level-only (minimum-phase) design at 1/3 octave, 30 Hz to 10 kHz.
                let levelOnly = try RoomCorrectionCore.designGrid(
                    seats: seats(fixture, right: right), sampleRate: rate, mainSeat: 0, mode: .video)
                let frequencies = try RoomCorrectionCore.gridFrequencies()
                var centre = 31.5
                while centre <= 10_000 {
                    let index = frequencies.indices.min { abs(log(frequencies[$0] / centre)) < abs(log(frequencies[$1] / centre)) }!
                    XCTAssertEqual(
                        lane.grid.correctionDB[index], levelOnly.correctionDB[index], accuracy: 1.0,
                        "\(label): mixed against level only at \(centre) Hz")
                    centre *= pow(2, 1.0 / 3.0)
                }
            }
            XCTAssertEqual(fixture.controller.selectedDesign?.id, design.id, label)
            XCTAssertTrue(fixture.controller.designs.contains { $0.id == design.id }, label)
        }
    }

    func testTheCoreOptionsReachTheDesignAndTheDefaultsChangeNothing() throws {
        let rate = 48_000.0
        let s = (0..<3).map { seat -> RoomCorrectionCore.SeatImpulseResponse in
            let measured = impulse(rate: rate, seat: seat, right: false)
            return .init(samples: measured.ir, arrivalFrames: Double(measured.arrivalFrames), weight: 1)
        }
        let plain = try RoomCorrectionCore.designGrid(seats: s, sampleRate: rate, mainSeat: 0, mode: .music50ms)
        let defaults = try RoomCorrectionCore.designGrid(
            seats: s, sampleRate: rate, mainSeat: 0, mode: .music50ms,
            pageOptions: .init(correctionLowHz: 20, correctionHighHz: 20_000, smoothingOctaves: 1.0 / 6.0, maximumBoostDB: 6, maximumCutDB: 12))
        XCTAssertEqual(plain, defaults)
        let narrow = try RoomCorrectionCore.designGrid(
            seats: s, sampleRate: rate, mainSeat: 0, mode: .music50ms,
            pageOptions: .init(correctionLowHz: 60, correctionHighHz: 300, maximumBoostDB: 2, maximumCutDB: 3))
        let frequencies = try RoomCorrectionCore.gridFrequencies()
        let high = frequencies.indices.filter { frequencies[$0] > 2_000 }
        XCTAssertTrue(high.allSatisfy { abs(narrow.correctionDB[$0]) < 0.01 }, "nothing is corrected above the page's limit")
        XCTAssertLessThanOrEqual(narrow.correctionDB.max() ?? 0, 2.0001)
        XCTAssertGreaterThanOrEqual(narrow.correctionDB.min() ?? 0, -3.0001)
        let tilted = try RoomCorrectionCore.designGrid(
            seats: s, sampleRate: rate, mainSeat: 0, mode: .music50ms,
            pageOptions: .init(target: [.init(frequencyHz: 20, gainDB: 6), .init(frequencyHz: 20_000, gainDB: -6)]))
        XCTAssertNotEqual(tilted.correctionDB, plain.correctionDB, "the target changes the design")
    }

    func testTimingOnlyIsZeroDBWithTheMixedPhaseAndInstallsThroughLanesAtEveryRate() async throws {
        for rate in Self.rates {
            let fixture = try makeFixture(rates: [rate])
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            try retainSeats(fixture, rate: rate)
            let label = "\(rate) Hz"
            let design = try await fixture.controller.generateKindDesign(
                kind: .timingOnly, parameters: coreDefaultParameters, name: "Timing")
            XCTAssertEqual(design.kind, .timingOnly, label)
            let install = try XCTUnwrap(design.laneInstall, label)
            XCTAssertEqual(install.design.correctionKind, .timingOnly, label)
            XCTAssertEqual(install.design.latencyMode, .music50ms, label)
            XCTAssertNil(fixture.controller.selectedDesignVerification, label)
            for (lane, right) in zip(install.design.lanes, [false, true]) {
                XCTAssertTrue(lane.grid.correctionDB.allSatisfy { $0 == 0 }, "\(label): 0 dB")
                let mixed = try RoomCorrectionCore.designGrid(
                    seats: seats(fixture, right: right), sampleRate: rate, mainSeat: 0, mode: .music50ms)
                XCTAssertEqual(lane.grid.correctionPhaseRadians, mixed.correctionPhaseRadians, "\(label): the mixed design's phase")
                XCTAssertTrue(lane.grid.correctionPhaseRadians.contains { abs($0) > 0.05 }, "\(label): corrects timing")
            }

            try fixture.controller.deploySelectedDesign()
            let config = try XCTUnwrap(fixture.profiles.selectedSystemProfile?.state.roomCorrection, label)
            XCTAssertTrue(config.enabled, label)
            XCTAssertNil(config.filter, label)
            XCTAssertEqual(config.lanes, install, label)
        }
    }

    func testLevelAndTimingDeploysThroughLanes() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try retainSeats(fixture, rate: 48_000)
        let design = try await fixture.controller.generateKindDesign(kind: .levelAndTiming, parameters: pageParameters)
        XCTAssertEqual(design.kind, .levelAndTiming, fixture.controller.laneDesignNotice ?? "")
        try fixture.controller.deploySelectedDesign()
        XCTAssertEqual(fixture.profiles.selectedSystemProfile?.state.roomCorrection.lanes, design.laneInstall)
        // The stored design survives a reload with its kind and lanes.
        let projectID = try XCTUnwrap(fixture.controller.project?.id)
        XCTAssertEqual(try fixture.controller.store.load(projectID).designs, [design])
    }

    // MARK: Refusals and fallbacks

    func testTimingOnlyRefusesFewerThanThreePositionsAndAMissingImpulseResponse() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try retainSeats(fixture, rate: 48_000, count: 2)
        do {
            _ = try await fixture.controller.generateKindDesign(kind: .timingOnly, parameters: pageParameters)
            XCTFail("two positions must refuse")
        } catch {
            XCTAssertEqual(error as? RoomCorrectionTimingOnlyError, .needsThreeSeats(included: 2))
        }
        XCTAssertTrue(fixture.controller.designs.isEmpty, "nothing is stored on a refusal")
        XCTAssertNotNil(RoomCorrectionPageTiming.refusal(kind: .timingOnly, positions: fixture.controller.positions, hasLanes: true))

        // G21: level and timing needs three positions too and falls back to level only with the reason.
        XCTAssertNotNil(RoomCorrectionPageTiming.refusal(kind: .levelAndTiming, positions: fixture.controller.positions, hasLanes: true))
        let two = try await fixture.controller.generateKindDesign(kind: .levelAndTiming, parameters: pageParameters)
        XCTAssertNil(two.kind)
        XCTAssertNil(two.laneInstall)
        XCTAssertTrue(fixture.controller.laneDesignNotice?.contains("at least three") == true, fixture.controller.laneDesignNotice ?? "nil")

        let bare = try makeFixture()
        defer { try? FileManager.default.removeItem(at: bare.root) }
        try retainSeats(bare, rate: 48_000, count: 3, withInputs: false)
        do {
            _ = try await bare.controller.generateKindDesign(kind: .timingOnly, parameters: pageParameters)
            XCTFail("a missing impulse response must refuse")
        } catch {
            XCTAssertEqual(error as? RoomCorrectionPageTimingError, .missingImpulseResponse(position: "Seat 1"))
        }
        // Level and timing falls back to level only with the reason.
        let fallback = try await bare.controller.generateKindDesign(kind: .levelAndTiming, parameters: pageParameters)
        XCTAssertNil(fallback.kind)
        XCTAssertNotNil(fallback.filter.leftTaps.first)
        XCTAssertTrue(bare.controller.laneDesignNotice?.contains("Seat 1") == true, bare.controller.laneDesignNotice ?? "nil")
    }

    func testNoLaneEnvironmentRefusesTimingOnlyAndFallsBackForLevelAndTiming() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try retainSeats(fixture, rate: 48_000)
        fixture.controller.laneEnvironment = { nil }
        do {
            _ = try await fixture.controller.generateKindDesign(kind: .timingOnly, parameters: pageParameters)
            XCTFail("timing only needs room lanes")
        } catch {
            XCTAssertEqual(error as? RoomCorrectionPageTimingError, .needsRoomLanes)
        }
        let fallback = try await fixture.controller.generateKindDesign(kind: .levelAndTiming, parameters: pageParameters)
        XCTAssertNil(fallback.kind)
        XCTAssertNotNil(fixture.controller.laneDesignNotice)
    }

    func testAPlanThatDoesNotFitFallsBackForMixedAndRefusesTimingOnly() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try retainSeats(fixture, rate: 48_000)
        // A plan source whose every plan declares more than the 50 ms budget.
        let cache = fixture.cache
        fixture.controller.laneEnvironment = {
            RoomCorrectionPageLaneEnvironment(
                frontLeftLane: 0, frontRightLane: 1, programLaneCount: 2, subwooferCount: 0, sampleRates: [48_000],
                plan: { design, rate in
                    var plan = try cache.plan(for: design, sampleRate: rate)
                    plan.declaredLatencyFrames = UInt32(0.2 * rate)
                    return plan
                })
        }
        do {
            _ = try await fixture.controller.generateKindDesign(kind: .timingOnly, parameters: pageParameters)
            XCTFail("timing only has no fallback")
        } catch {
            XCTAssertEqual(error as? RoomCorrectionTimingOnlyError, .doesNotFit(sampleRate: 48_000))
        }
        XCTAssertTrue(fixture.controller.designs.isEmpty)
        let fallback = try await fixture.controller.generateKindDesign(kind: .levelAndTiming, parameters: pageParameters)
        XCTAssertNil(fallback.kind, "falls back to level only")
        XCTAssertTrue(fixture.controller.laneDesignNotice?.contains("50 ms") == true, fixture.controller.laneDesignNotice ?? "nil")
    }

    func testDeployRefusesAStaleDesignAChangedLayoutAndTheFlagOff() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let ids = try retainSeats(fixture, rate: 48_000)
        let design = try await fixture.controller.generateKindDesign(kind: .timingOnly, parameters: pageParameters)

        let environment = try XCTUnwrap(fixture.controller.laneEnvironment())
        fixture.controller.laneEnvironment = {
            RoomCorrectionPageLaneEnvironment(
                frontLeftLane: 0, frontRightLane: 1, programLaneCount: 2, subwooferCount: 1,
                sampleRates: environment.sampleRates, plan: environment.plan)
        }
        XCTAssertThrowsError(try fixture.controller.deployLaneDesign(design)) {
            XCTAssertEqual($0 as? RoomCorrectionPageTimingError, .layoutChanged)
        }
        fixture.controller.laneEnvironment = { environment }

        fixture.controller.pageTimingEnabled = false
        XCTAssertThrowsError(try fixture.controller.deployLaneDesign(design)) {
            XCTAssertEqual($0 as? RoomCorrectionPageTimingError, .flagOff)
        }
        fixture.controller.pageTimingEnabled = true

        // A changed weight makes the design stale; nothing is installed.
        try fixture.controller.setMeasurementWeight(id: ids[0], weight: 2)
        XCTAssertThrowsError(try fixture.controller.deployLaneDesign(design)) {
            XCTAssertEqual($0 as? RoomCorrectionPageTimingError, .stale)
        }
        XCTAssertNil(fixture.profiles.selectedSystemProfile?.state.roomCorrection.lanes)
        XCTAssertThrowsError(try fixture.controller.verification(for: design))
    }

    func testFlagIsListedAndGraduated() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "the flags-off matrix forces graduated flags off")
        XCTAssertTrue(FeatureFlag.all.contains(.pageTimingCorrection))
        XCTAssertTrue(FeatureFlag.pageTimingCorrection.graduated)
        XCTAssertEqual(FeatureFlag.pageTimingCorrection.id, "e38.page-timing-correction")
        XCTAssertTrue(FeatureFlags().isEnabled(.pageTimingCorrection))
    }

    // MARK: E38 S7: the page's picker, reasons and end-to-end designs (G20, G21, G22)

    func testEveryKindDesignsAndDeploysAtEveryRate() async throws {
        for rate in Self.rates {
            for kind in RoomCorrectionDesignKind.allCases {
                let fixture = try makeFixture(rates: [rate])
                defer { try? FileManager.default.removeItem(at: fixture.root) }
                try retainSeats(fixture, rate: rate)
                let label = "\(kind.rawValue) at \(rate) Hz"
                let design = try await fixture.controller.generateKindDesign(kind: kind, parameters: pageParameters)
                XCTAssertEqual(design.effectiveKind, kind, "\(label): \(fixture.controller.laneDesignNotice ?? "")")
                guard kind.isLaneKind else { continue }  // level only deploys through the verifier (existing tests)
                try fixture.controller.deploySelectedDesign()
                let installed = fixture.profiles.selectedSystemProfile?.state.roomCorrection
                if kind.isLaneKind {
                    XCTAssertEqual(installed?.lanes, design.laneInstall, label)
                    XCTAssertEqual(installed?.lanes?.design.correctionKind, kind.correctionKind, label)
                    XCTAssertNotNil(RoomCorrectionPageTimingPresentation.installedKindLine(try XCTUnwrap(installed)), label)
                } else {
                    XCTAssertNil(installed?.lanes, label)
                    XCTAssertNotNil(installed?.filter, label)
                    XCTAssertNil(RoomCorrectionPageTimingPresentation.installedKindLine(try XCTUnwrap(installed)), label)
                }
            }
        }
    }

    func testTimingOnlyLeavesLevelAloneAndShowsItsGroupDelay() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try retainSeats(fixture, rate: 48_000)
        let design = try await fixture.controller.generateKindDesign(kind: .timingOnly, parameters: pageParameters)
        for lane in try XCTUnwrap(design.laneInstall).design.lanes {
            XCTAssertEqual(lane.grid.correctionDB.map { abs($0) }.max() ?? 1, 0, accuracy: 1.0e-9, "timing only is 0 dB")
        }
        let latency = try XCTUnwrap(RoomCorrectionPageTimingPresentation.latencyMilliseconds(design))
        XCTAssertEqual(latency, RoomCorrectionLatencyMode.defaultMusic.budgetSeconds * 1_000, accuracy: 1.0e-9)
        let series = try XCTUnwrap(RoomCorrectionPageTimingPresentation.groupDelay(design))
        XCTAssertEqual(series.x.count, series.y.count)
        XCTAssertGreaterThan(series.x.count, 8)
        XCTAssertTrue(series.y.allSatisfy(\.isFinite))
        XCTAssertLessThanOrEqual(series.x.max() ?? .infinity, SystemSetupGraphBuilder.timingHighHz)
        XCTAssertGreaterThan(series.y.map { abs($0) }.max() ?? 0, 0, "the excess-phase seats leave a group-delay curve")

        let levelOnly = try await fixture.controller.generateKindDesign(kind: .levelOnly, parameters: pageParameters)
        XCTAssertNil(RoomCorrectionPageTimingPresentation.latencyMilliseconds(levelOnly))
        XCTAssertNil(RoomCorrectionPageTimingPresentation.groupDelay(levelOnly))
    }

    func testAvailabilityGivesTheReasonForEachKind() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try retainSeats(fixture, rate: 48_000, count: 3)
        var rows = RoomCorrectionPageTimingPresentation.availability(positions: fixture.controller.positions, hasLanes: true)
        XCTAssertEqual(rows.map(\.kind), RoomCorrectionDesignKind.allCases)
        XCTAssertTrue(rows.allSatisfy { $0.reason == nil }, "three positions with inputs allow every kind")

        // G21: two positions allow level only, with the reason on both lane kinds.
        let two = try makeFixture()
        defer { try? FileManager.default.removeItem(at: two.root) }
        try retainSeats(two, rate: 48_000, count: 2)
        rows = RoomCorrectionPageTimingPresentation.availability(positions: two.controller.positions, hasLanes: true)
        XCTAssertNil(rows.first { $0.kind == .levelOnly }?.reason)
        XCTAssertTrue(rows.first { $0.kind == .levelAndTiming }?.reason?.contains("three") == true)
        XCTAssertTrue(rows.first { $0.kind == .timingOnly }?.reason?.contains("three") == true)

        // No enabled speaker profile: the lane kinds say so.
        rows = RoomCorrectionPageTimingPresentation.availability(positions: fixture.controller.positions, hasLanes: false)
        XCTAssertNil(rows.first { $0.kind == .levelOnly }?.reason)
        XCTAssertEqual(rows.first { $0.kind == .timingOnly }?.reason, RoomCorrectionPageTimingError.needsRoomLanes.errorDescription)
    }

    func testProductionEnvironmentIsNilWithoutAnEnabledProfileOnTheSelectedOutput() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let engine = AudioIOEngine(deviceCatalog: OutputCatalogFixture())
        XCTAssertNil(RoomCorrectionPageLaneEnvironment.current(profiles: fixture.profiles, engine: engine))
    }
}
