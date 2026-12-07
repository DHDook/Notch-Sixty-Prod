import SwiftUI
import XCTest
@testable import NotchSixty

/// E38 S3 (design note 10, Q2): a moving-mic pair as the Room Correction magnitude source. The split, the one-octave
/// crossfade and the level warning; the source policy; the sidecar; staleness; designs from the source on the page and
/// in the guided setup's multi-seat lanes (G3, G4); the flag-off path and the card's screen fit.
@MainActor
final class MovingMicSourceTests: XCTestCase {
    private let flags = FeatureFlags()
    private var roots: [URL] = []

    override func tearDown() {
        flags.resetOverrides()
        roots.forEach { try? FileManager.default.removeItem(at: $0) }
        super.tearDown()
    }

    // MARK: Fixtures

    /// Flag-on checks skip under the nightly flags-off matrix, which forces every graduated flag off.
    private func skipUnderFlagsOffMatrix() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "the flags-off matrix forces graduated flags off")
    }

    private static let grid: [Double] = (0..<96).map { 20 * pow(1_000, Double($0) / 95) }  // 20 Hz to 20 kHz

    private func pair(
        rate: Double = 48_000, leftDB: @escaping (Double) -> Double = { _ in 0 }, rightDB: ((Double) -> Double)? = nil,
        stamp: RoomCaptureStamp? = nil, usable: ClosedRange<Double> = 30...18_000
    ) -> (left: MeasurementRecord, right: MeasurementRecord) {
        let pairID = UUID()
        func record(_ channel: String, _ db: (Double) -> Double) -> MeasurementRecord {
            var record = MeasurementRecord(
                name: "Moving-mic average · \(channel) · test", group: "Moving mic", tags: ["moving-mic"],
                createdAt: Date(timeIntervalSince1970: 1_800_000_000), sampleRate: rate)
            record.channel = channel
            record.method = .movingMicrophone
            record.responseKind = .magnitudeOnly
            record.response = RoomCorrectionFrequencyResponse(
                frequenciesHz: Self.grid, magnitudeDB: Self.grid.map(db), phaseRadians: nil)
            record.movingMic = MovingMicCaptureSummary(
                periodFrames: 65_536, acceptedFrames: 20, rejectedFrames: 0, durationSeconds: 27, levelDBFS: -20,
                bandLowHz: 20, bandHighHz: 20_000, usableLowHz: usable.lowerBound, usableHighHz: usable.upperBound,
                frameSpreadDB: 0.5, areaLabel: "Sofa", pairID: pairID, captureStamp: stamp)
            return record
        }
        return (record("Left", leftDB), record("Right", rightDB ?? leftDB))
    }

    private func aggregate(_ db: (Double) -> Double, ids: [UUID] = [UUID()]) -> RoomCorrectionAggregateResponse {
        let response = RoomCorrectionFrequencyResponse(frequenciesHz: Self.grid, magnitudeDB: Self.grid.map(db), phaseRadians: nil)
        return RoomCorrectionAggregateResponse(
            generatedAt: Date(timeIntervalSince1970: 1), includedPositionIDs: ids, leftResponse: response, rightResponse: response)
    }

    private struct Fixture {
        let root: URL
        let profiles: ProductProfileController
        let projects: RoomCorrectionProjectController
    }

    private func fixture() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("E38S3-\(UUID().uuidString)")
        roots.append(root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let profiles = ProductProfileController(
            engine: AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: [])),
            storageURL: root.appendingPathComponent("profiles.json"))
        let projects = RoomCorrectionProjectController(
            profiles: profiles, store: RoomCorrectionProjectStore(rootDirectory: root.appendingPathComponent("rc")))
        // The source path is under test, not the flag: inject availability so the nightly flags-off matrix
        // (NOTCHSIXTY_GRADUATED_FLAGS_OFF) still runs these cases. The flag's own gating is covered below.
        projects.magnitudeSourceAvailable = { true }
        return Fixture(root: root, profiles: profiles, projects: projects)
    }

    private func sweep(rate: Double = 48_000) -> RoomCorrectionSweepSettings {
        RoomCorrectionSweepSettings(
            sampleRate: rate, startFrequencyHz: 20, endFrequencyHz: min(20_000, rate * 0.45), durationSeconds: 5,
            levelDBFS: -18, leadInSeconds: 0.5, tailSeconds: 1, fadeSeconds: 0.02)
    }

    private func microphone() -> RoomCorrectionMicrophone {
        RoomCorrectionMicrophone(stableID: "mic-1", displayName: "Mic", manufacturer: nil, inputChannelIndex: 0, calibration: nil)
    }

    /// A sweep position on the shared grid with `db` on both channels.
    private func analysis(_ db: (Double) -> Double, at time: TimeInterval, rate: Double = 48_000) -> RoomCorrectionMeasurementAnalysis {
        let quality = RoomCorrectionMeasurementQuality(
            clipped: false, playbackPeakDBFS: -18, capturePeakDBFS: -12, estimatedNoiseFloorDBFS: -70, estimatedSNRDB: 50,
            sweepComplete: true, directArrivalSeconds: 0.01, usableLowHz: 20, usableHighHz: 20_000, warnings: [])
        func channel(_ sign: Double) -> RoomCorrectionChannelMeasurement {
            RoomCorrectionChannelMeasurement(
                capturedAt: Date(timeIntervalSince1970: time), rawCapture: [Float(time), 0.25], impulseResponse: [1, 0],
                transferFunction: RoomCorrectionFrequencyResponse(
                    frequenciesHz: Self.grid, magnitudeDB: Self.grid.map(db),
                    phaseRadians: Self.grid.indices.map { sign * 0.01 * Double($0) }),
                quality: quality)
        }
        return RoomCorrectionMeasurementAnalysis(sampleRate: rate, left: channel(1), right: channel(-1))
    }

    private let parameters = RoomCorrectionDesignParameters(
        correctionLowHz: 40, correctionHighHz: 10_000, smoothingOctaves: 1.0 / 12.0, maximumBoostDB: 6, maximumCutDB: 12,
        requestedTapCount: 4_096)

    /// A room-like magnitude: a 1 kHz bump and a 4 kHz dip.
    private static func roomDB(_ hz: Double) -> Double {
        let x = log2(hz / 1_000), y = log2(hz / 4_000)
        return 4 * exp(-x * x * 8) - 3 * exp(-y * y * 8)
    }

    // MARK: Split and crossfade

    func testPairWeightCrossfadesOneOctaveMonotonically() {
        for split in [80.0, 120, 200] {
            XCTAssertEqual(RoomCorrectionSourceCombiner.pairWeight(split / 2, splitHz: split), 0)
            XCTAssertEqual(RoomCorrectionSourceCombiner.pairWeight(split / sqrt(2), splitHz: split), 0, accuracy: 1e-12)
            XCTAssertEqual(RoomCorrectionSourceCombiner.pairWeight(split, splitHz: split), 0.5, accuracy: 1e-12)
            XCTAssertEqual(RoomCorrectionSourceCombiner.pairWeight(split * sqrt(2), splitHz: split), 1, accuracy: 1e-12)
            XCTAssertEqual(RoomCorrectionSourceCombiner.pairWeight(split * 4, splitHz: split), 1)
            var last = -1.0
            for i in 0...200 {
                let w = RoomCorrectionSourceCombiner.pairWeight(split * pow(2, -1 + Double(i) / 100), splitHz: split)
                XCTAssertGreaterThanOrEqual(w, last)
                last = w
            }
        }
    }

    func testAggregateIsThePairAboveTheSplitAndTheSweepsBelowIt() throws {
        let source = try RoomCorrectionMagnitudeSource.make(
            left: pair(leftDB: { _ in 1 }).left, right: pair(leftDB: { _ in 1 }).right)
        let sweep = aggregate { _ in -1 }
        let split = RoomCorrectionSourceSplit(frequencyHz: 120, hasSubwoofer: true)
        let combined = try RoomCorrectionSourceCombiner.combine(
            source: source, sweep: sweep, split: split, generatedAt: Date(timeIntervalSince1970: 2))
        let response = combined.aggregate.leftResponse
        XCTAssertEqual(response.frequenciesHz, Self.grid, "the combined response is on the sweep grid")
        XCTAssertNil(response.phaseRadians, "magnitude only")
        XCTAssertEqual(combined.aggregate.includedPositionIDs, sweep.includedPositionIDs)
        var last = -Double.infinity
        for (hz, db) in zip(response.frequenciesHz, response.magnitudeDB) {
            if hz >= 120 * sqrt(2) { XCTAssertEqual(db, 1, accuracy: 1e-9, "\(hz) Hz is the pair") }
            if hz <= 120 / sqrt(2) { XCTAssertEqual(db, -1, accuracy: 1e-9, "\(hz) Hz is the sweeps") }
            XCTAssertGreaterThanOrEqual(db, last - 1e-12, "the crossfade is monotonic")
            last = db
        }
        XCTAssertEqual(try XCTUnwrap(combined.crossfadeLevelDifferenceDB), 2, accuracy: 1e-9)
        XCTAssertNil(combined.levelWarning, "2 dB is within the 3 dB warning")

        let loud = try RoomCorrectionMagnitudeSource.make(
            left: pair(leftDB: { _ in 4 }).left, right: pair(leftDB: { _ in 4 }).right)
        let warned = try RoomCorrectionSourceCombiner.combine(source: loud, sweep: sweep, split: split, generatedAt: Date())
        XCTAssertEqual(try XCTUnwrap(warned.crossfadeLevelDifferenceDB), 5, accuracy: 1e-9)
        XCTAssertTrue(try XCTUnwrap(warned.levelWarning).contains("5.0 dB louder"))

        let alone = try RoomCorrectionSourceCombiner.combine(
            source: source, sweep: nil, split: RoomCorrectionSourceSplit(frequencyHz: 200, hasSubwoofer: false), generatedAt: Date())
        XCTAssertEqual(alone.aggregate.leftResponse, source.leftResponse, "with no sweeps and no sub the pair covers the band")
        XCTAssertNil(alone.crossfadeLevelDifferenceDB)
    }

    func testSplitFollowsBassManagementThenTheRoutedSubAndIs200HzWithNoSub() {
        var bass = BassManagementConfiguration()
        bass.enabled = true
        bass.frequencyHz = 90
        XCTAssertEqual(RoomCorrectionSourceSplit.resolve(bassManagement: bass, routing: nil),
                       RoomCorrectionSourceSplit(frequencyHz: 90, hasSubwoofer: true))
        let sub = RoutedSpeaker(name: "Sub", source: .sub(0), ways: [
            RoutedWay(name: "Sub", endpoint: PhysicalOutputEndpoint(deviceUID: "d", channelIndex: 2),
                      lowPass: .init(family: .linkwitzRiley, order: 4, cornerHz: 110), limiter: RoutingLimiter(), role: .subwoofer),
        ])
        let routing = SpeakerRoutingConfiguration(speakers: [sub])
        XCTAssertEqual(RoomCorrectionSourceSplit.resolve(bassManagement: nil, routing: routing),
                       RoomCorrectionSourceSplit(frequencyHz: 110, hasSubwoofer: true))
        bass.enabled = false
        XCTAssertEqual(RoomCorrectionSourceSplit.resolve(bassManagement: bass, routing: routing).frequencyHz, 110,
                       "bass management off: the routed sub's corner")
        var disabled = routing
        disabled.enabled = false
        XCTAssertEqual(RoomCorrectionSourceSplit.resolve(bassManagement: bass, routing: disabled),
                       RoomCorrectionSourceSplit(frequencyHz: 200, hasSubwoofer: false))
        XCTAssertEqual(RoomCorrectionSourceSplit.resolve(bassManagement: nil, routing: nil),
                       RoomCorrectionSourceSplit(frequencyHz: 200, hasSubwoofer: false))
    }

    // MARK: Policy

    func testSourcePolicyRefusals() {
        let sub = RoomCorrectionSourceSplit(frequencyHz: 80, hasSubwoofer: true)
        let none = RoomCorrectionSourceSplit(frequencyHz: 200, hasSubwoofer: false)
        for kind in [RoomCorrectionSourceDesignKind.minimumPhase, .mixedPhase, .jointBass] {
            XCTAssertNotNil(RoomCorrectionSourcePolicy.refusal(kind, sweepPositions: 0, split: sub), "a sub needs a position: \(kind)")
        }
        XCTAssertNil(RoomCorrectionSourcePolicy.refusal(.minimumPhase, sweepPositions: 0, split: none))
        XCTAssertNotNil(RoomCorrectionSourcePolicy.refusal(.mixedPhase, sweepPositions: 0, split: none))
        XCTAssertNotNil(RoomCorrectionSourcePolicy.refusal(.jointBass, sweepPositions: 0, split: none))
        XCTAssertNil(RoomCorrectionSourcePolicy.refusal(.minimumPhase, sweepPositions: 1, split: sub))
        XCTAssertNil(RoomCorrectionSourcePolicy.refusal(.jointBass, sweepPositions: 1, split: sub))
        for positions in 1..<RoomCorrectionSourcePolicy.mixedPhaseMinimumPositions {
            let reason = RoomCorrectionSourcePolicy.refusal(.mixedPhase, sweepPositions: positions, split: sub)
            XCTAssertTrue(reason?.contains("Use minimum-phase") == true, "\(positions) positions offer minimum-phase")
        }
        XCTAssertNil(RoomCorrectionSourcePolicy.refusal(.mixedPhase, sweepPositions: 3, split: sub))
    }

    func testMakeRefusesAnythingButOneMovingMicPair() throws {
        let good = pair()
        XCTAssertNoThrow(try RoomCorrectionMagnitudeSource.make(left: good.left, right: good.right))
        XCTAssertThrowsError(try RoomCorrectionMagnitudeSource.make(left: good.left, right: good.left))
        var sweepRecord = good.right
        sweepRecord.method = .sweep
        XCTAssertThrowsError(try RoomCorrectionMagnitudeSource.make(left: good.left, right: sweepRecord))
        let otherRate = pair(rate: 96_000)
        XCTAssertEqual(
            try? { () throws -> RoomCorrectionMagnitudeSource in try RoomCorrectionMagnitudeSource.make(left: good.left, right: otherRate.right) }(),
            nil)
        let source = try RoomCorrectionMagnitudeSource.make(left: pair(usable: 40...16_000).left, right: good.right)
        XCTAssertEqual(source.usableLowHz, 40, "the usable range is both takes' intersection")
        XCTAssertEqual(source.usableHighHz, 16_000)
        XCTAssertEqual(RoomCorrectionMagnitudeSource.pairs(in: [good.left, good.right, pair().left]).count, 1,
                       "a pair needs both lanes")
    }

    // MARK: Sidecar, staleness and the project

    func testOldProjectsHaveNoSourceAndTheSidecarRoundTrips() throws {
        let f = try fixture()
        try f.projects.startNewProject()
        XCTAssertNil(f.projects.magnitudeSource, "a project saved before S3 has no sidecar")
        let p = pair(leftDB: Self.roomDB)
        try f.projects.useMovingMicPair(left: p.left, right: p.right)
        let stored = try XCTUnwrap(f.projects.magnitudeSource)
        let projectID = try XCTUnwrap(f.projects.project?.id)
        let reloaded = RoomCorrectionProjectStore(rootDirectory: f.root.appendingPathComponent("rc"))
        XCTAssertEqual(try reloaded.loadMagnitudeSource(projectID: projectID), stored)
        try f.projects.setMagnitudeSourceActive(false)
        XCTAssertEqual(try reloaded.loadMagnitudeSource(projectID: projectID)?.active, false, "the picker persists")
        try reloaded.saveMagnitudeSource(nil, projectID: projectID)
        XCTAssertNil(try reloaded.loadMagnitudeSource(projectID: projectID))
    }

    func testStaleSourceIsDetectedAndRefused() throws {
        let stamp = RoomCaptureStamp(timingTier: nil, sessionID: nil, outputDeviceUID: "dac", arrangementRevision: "r1")
        let source = try RoomCorrectionMagnitudeSource.make(left: pair(stamp: stamp).left, right: pair(stamp: stamp).right)
        XCTAssertNil(source.staleReason(current: stamp))
        XCTAssertNil(source.staleReason(current: nil), "no current stamp: not judged")
        var otherDevice = stamp
        otherDevice.outputDeviceUID = "other"
        XCTAssertTrue(try XCTUnwrap(source.staleReason(current: otherDevice)).contains("another output device"))
        var moved = stamp
        moved.arrangementRevision = "r2"
        XCTAssertTrue(try XCTUnwrap(source.staleReason(current: moved)).contains("arrangement changed"))

        let f = try fixture()
        f.projects.captureStamp = { stamp }
        let p = pair(leftDB: Self.roomDB, stamp: stamp)
        try f.projects.useMovingMicPair(left: p.left, right: p.right)
        try f.projects.setTarget(RoomCorrectionBuiltInTarget.flat.curve)
        XCTAssertNoThrow(try f.projects.generateDesign(parameters: parameters))
        f.projects.captureStamp = { moved }
        XCTAssertThrowsError(try f.projects.generateDesign(parameters: parameters)) {
            XCTAssertTrue($0.localizedDescription.contains("arrangement changed"))
        }
        XCTAssertTrue(f.projects.magnitudeSourceNotes.contains { $0.contains("arrangement changed") })
        XCTAssertNil(f.projects.laneDesignSource().use, "the guided lanes leave a stale source out")
        XCTAssertNotNil(f.projects.laneDesignSource().notice)
    }

    func testDesignFromTheSourceWithNoPositionsVerifiesAndRateAdapts() throws {
        let f = try fixture()
        let p = pair(leftDB: Self.roomDB)
        try f.projects.useMovingMicPair(left: p.left, right: p.right)
        let source = try XCTUnwrap(f.projects.magnitudeSource)
        XCTAssertNotNil(f.projects.aggregate, "the source alone gives the page an aggregate")
        try f.projects.setTarget(RoomCorrectionBuiltInTarget.flat.curve)
        let report = try f.projects.generateIntelligentTarget(preference: .neutral, parameters: parameters)
        XCTAssertFalse(report.target.points.isEmpty, "the intelligent target works without positions")
        try f.projects.setTarget(RoomCorrectionBuiltInTarget.flat.curve)
        XCTAssertNoThrow(try f.projects.previewDesign(parameters: parameters))
        var wide = parameters
        wide.correctionHighHz = 20_000
        let design = try f.projects.generateDesign(parameters: wide)
        XCTAssertEqual(design.sourcePositions, [RoomCorrectionDesignSourcePosition(id: source.id, weight: 1)])
        XCTAssertEqual(design.sampleRate, source.sampleRate, "no sweep: the source's rate")
        XCTAssertEqual(try XCTUnwrap(design.effectiveCorrectionHighHz), source.usableHighHz, accuracy: 1e-6,
                       "the design stops where the source does")
        let verification = try f.projects.verification(for: design)
        XCTAssertGreaterThan(verification.improvementDB, 0)
        let deployed = try design.deploymentFilter()
        try f.profiles.replaceSelectedSystemRoomCorrection(
            RoomCorrectionConfiguration(enabled: true, filter: deployed),
            calibrationSummary: try f.projects.deploymentSummary(for: design))
        let adapted = try XCTUnwrap(f.projects.rateAdaptedDeploymentFilter(matching: deployed, sampleRate: 96_000),
                                    "the design re-synthesises at another rate from the same combined aggregate")
        XCTAssertEqual(try XCTUnwrap(adapted.sampleRate), 96_000, accuracy: 0.5)
    }

    /// G3: a design from the source is smoothed at 1/6 octave or coarser; sweep-only designs keep the user's value.
    func testSourceDesignsAreSmoothedAtASixthOctaveOrCoarser() throws {
        let f = try fixture()
        _ = try f.projects.retainMeasurement(analysis(Self.roomDB, at: 10), sweep: sweep(), microphone: microphone())
        try f.projects.setTarget(RoomCorrectionBuiltInTarget.flat.curve)
        XCTAssertEqual(try f.projects.generateDesign(parameters: parameters).parameters.smoothingOctaves, 1.0 / 12.0)
        let p = pair(leftDB: Self.roomDB)
        try f.projects.useMovingMicPair(left: p.left, right: p.right)
        XCTAssertEqual(try f.projects.generateDesign(parameters: parameters).parameters.smoothingOctaves, 1.0 / 6.0)
        var coarse = parameters
        coarse.smoothingOctaves = 1.0 / 3.0
        XCTAssertEqual(try f.projects.generateDesign(parameters: coarse).parameters.smoothingOctaves, 1.0 / 3.0)
        XCTAssertEqual(RoomCorrectionProjectController.minimumSourceSmoothingOctaves, 1.0 / 6.0)
    }

    func testWithASubTheSourceNeedsAPositionAndJoinsItsBass() throws {
        let f = try fixture()
        f.projects.sourceSplit = { RoomCorrectionSourceSplit(frequencyHz: 80, hasSubwoofer: true) }
        let p = pair(leftDB: { _ in 0 })
        XCTAssertThrowsError(try f.projects.useMovingMicPair(left: p.left, right: p.right)) {
            XCTAssertTrue($0.localizedDescription.contains("at least one sweep position"))
        }
        let positionID = try f.projects.retainMeasurement(analysis({ _ in -1 }, at: 10), sweep: sweep(), microphone: microphone())
        try f.projects.useMovingMicPair(left: p.left, right: p.right)
        let aggregate = try XCTUnwrap(f.projects.aggregate)
        XCTAssertEqual(aggregate.includedPositionIDs, [positionID])
        for (hz, db) in zip(aggregate.leftResponse.frequenciesHz, aggregate.leftResponse.magnitudeDB) {
            if hz <= 80 / sqrt(2) { XCTAssertEqual(db, -1, accuracy: 1e-6, "\(hz) Hz: the position's bass") }
            if hz >= 80 * sqrt(2) { XCTAssertEqual(db, 0, accuracy: 1e-6, "\(hz) Hz: the pair") }
        }
        try f.projects.setTarget(RoomCorrectionBuiltInTarget.flat.curve)
        let source = try XCTUnwrap(f.projects.magnitudeSource)
        XCTAssertEqual(Set(try f.projects.generateDesign(parameters: parameters).sourcePositions?.map(\.id) ?? []),
                       [positionID, source.id])
    }

    func testFlagOffStaysOnTheSweepPositions() throws {
        let f = try fixture()
        let positionID = try f.projects.retainMeasurement(analysis(Self.roomDB, at: 10), sweep: sweep(), microphone: microphone())
        let p = pair(leftDB: { _ in 6 })
        try f.projects.useMovingMicPair(left: p.left, right: p.right)
        try f.projects.setTarget(RoomCorrectionBuiltInTarget.flat.curve)
        f.projects.magnitudeSourceAvailable = { false }
        XCTAssertEqual(f.projects.aggregate, f.projects.project?.aggregate, "the page shows the sweep aggregate")
        XCTAssertTrue(f.projects.magnitudeSourceNotes.isEmpty)
        XCTAssertNil(f.projects.laneDesignSource().use)
        let design = try f.projects.generateDesign(parameters: parameters)
        XCTAssertEqual(design.sourcePositions?.map(\.id), [positionID])
        XCTAssertEqual(design.parameters.smoothingOctaves, 1.0 / 12.0)

        flags.setEnabled(false, for: .movingMicAverage)
        XCTAssertFalse(RoomCorrectionMagnitudeSourceCard.shows(projects: f.projects, pairCount: 3), "no card with the flag off")
        try skipUnderFlagsOffMatrix()
        flags.setEnabled(true, for: .movingMicAverage)
        XCTAssertTrue(RoomCorrectionMagnitudeSourceCard.shows(projects: f.projects, pairCount: 0))
    }

    func testGraduatedFlagDefaultsOn() throws {
        XCTAssertTrue(FeatureFlag.movingMicAverage.graduated)
        XCTAssertTrue(FeatureFlag.all.contains(.movingMicAverage), "graduation keeps the flag in the list")
        try skipUnderFlagsOffMatrix()
        flags.resetOverrides()
        XCTAssertTrue(MovingMicCaptureLauncher.isAvailable, "graduated: on by default")
    }

    // MARK: Multi-seat lanes (Q2 hybrid, G4)

    /// Three seats, each a delayed impulse with its own echo.
    private func seats(rate: Double) -> [RoomCorrectionCore.SeatImpulseResponse] {
        (0..<3).map { seat in
            var ir = [Float](repeating: 0, count: Int(rate / 2))
            let arrival = Int(0.0025 * rate) + seat * Int(0.00025 * rate)
            ir[arrival] = 1
            ir[arrival + Int(0.005 * rate) + seat * 7] = 0.4
            ir[arrival + Int(0.011 * rate)] = -0.2
            return .init(samples: ir, arrivalFrames: Double(arrival), weight: seat == 0 ? 2 : 1)
        }
    }

    /// G4: the override is power-smoothed like a seat: the seats' own unsmoothed magnitude passed back as the override
    /// gives the seats' 1/6-octave magnitude, and at smoothing 0 the override is used exactly.
    func testOverrideIsPowerSmoothedLikeASeatAtTheDefaultSixthOctave() throws {
        let rate = 48_000.0
        let seats = seats(rate: rate)
        let raw = try RoomCorrectionCore.designGridMeasuring(
            seats: seats, sampleRate: rate, mainSeat: 0, mode: .video, smoothingOctaves: 0).measuredDB
        let smoothed = try RoomCorrectionCore.designGridMeasuring(seats: seats, sampleRate: rate, mainSeat: 0, mode: .video).measuredDB
        XCTAssertGreaterThan(zip(raw, smoothed).map { abs($0 - $1) }.max() ?? 0, 0.5, "the seats' magnitude has detail to smooth")
        let viaOverride = try RoomCorrectionCore.designGridMeasuring(
            seats: seats, sampleRate: rate, mainSeat: 0, mode: .video, measuredOverrideDB: raw).measuredDB
        for (a, b) in zip(viaOverride, smoothed) { XCTAssertEqual(a, b, accuracy: 1e-9) }
        let ripple = raw.indices.map { $0 % 2 == 0 ? 3.0 : -3.0 }
        let exact = try RoomCorrectionCore.designGridMeasuring(
            seats: seats, sampleRate: rate, mainSeat: 0, mode: .video, measuredOverrideDB: ripple, smoothingOctaves: 0).measuredDB
        for (a, b) in zip(exact, ripple) { XCTAssertEqual(a, b, accuracy: 1e-12) }
        XCTAssertThrowsError(try RoomCorrectionCore.designGrid(
            seats: seats, sampleRate: rate, mainSeat: 0, mode: .video, measuredOverrideDB: [0, 1]), "a wrong-size override") {
            XCTAssertEqual($0 as? RoomCorrectionCore.CoreError, .invalidMeasuredOverride)
        }
    }

    /// Mixed-phase with the source keeps the sweep-only design's phase and coherence and takes the combined magnitude;
    /// below the split the override is the seats' own, so joint-bass and every design see the sweep-only bass.
    func testMixedPhaseLaneWithTheSourceKeepsTheSweepPhaseAtEveryRate() throws {
        for rate in MovingMicCaptureTests.rates {
            let seats = seats(rate: rate)
            let split = RoomCorrectionSourceSplit(frequencyHz: 100, hasSubwoofer: true)
            let pairResponse = RoomCorrectionFrequencyResponse(
                frequenciesHz: Self.grid, magnitudeDB: Self.grid.map(Self.roomDB), phaseRadians: nil)
            let mode = RoomCorrectionLatencyMode.defaultMusic
            let sweepOnly = try RoomCorrectionCore.designGrid(seats: seats, sampleRate: rate, mainSeat: 0, mode: mode)
            let withSource = try RoomCorrectionLaneSourceDesign.designGrid(
                seats: seats, sampleRate: rate, mode: mode, pair: pairResponse, split: split)
            for (a, b) in zip(withSource.design.correctionPhaseRadians, sweepOnly.correctionPhaseRadians) {
                XCTAssertEqual(a, b, accuracy: 1e-9, "\(rate): the excess phase comes from the seats")
            }
            XCTAssertEqual(withSource.design.coherence, sweepOnly.coherence, "\(rate)")
            XCTAssertNotEqual(withSource.design.correctionDB, sweepOnly.correctionDB, "\(rate): the magnitude is the source's")
            let gridHz = try RoomCorrectionCore.gridFrequencies()
            let seatRaw = try RoomCorrectionCore.designGridMeasuring(
                seats: seats, sampleRate: rate, mainSeat: 0, mode: mode, smoothingOctaves: 0).measuredDB
            let pairOnGrid = MeasurementComparison.resample(pairResponse.magnitudeDB, from: Self.grid, to: gridHz)
            for (index, hz) in gridHz.enumerated() {
                if hz <= 100 / sqrt(2) { XCTAssertEqual(withSource.overrideDB[index], seatRaw[index], accuracy: 1e-9) }
                if hz >= 100 * sqrt(2) { XCTAssertEqual(withSource.overrideDB[index], pairOnGrid[index], accuracy: 1e-9) }
            }
        }
    }

    // MARK: The card

    /// The library page with a saved pair (and its "Use in Room Correction" row) fits at both sizes.
    func testTheLibraryPairRowFitsAt1280x800And1920x1000() throws {
        let f = try fixture()
        let library = MeasurementLibrary(root: f.root.appendingPathComponent("library"))
        let p = pair(leftDB: Self.roomDB)
        var left = p.left
        left.name = "Moving-mic average · Left · a long area name for the sofa and the armchair by the window"
        _ = try library.save(left, impulseResponse: nil)
        _ = try library.save(p.right, impulseResponse: nil)
        let model = MeasurementLibraryModel(library: library)
        model.reload()
        XCTAssertEqual(RoomCorrectionMagnitudeSource.pairs(in: model.records).count, 1)
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            let page = HostedPage(
                MeasurementLibraryView(model: model, latestCapture: nil, projects: f.projects),
                size: size)
            page.settle(0.1)
            // This page's buttons and pickers are SwiftUI-drawn and not readable by the harness (its G107 limit), so the
            // row is checked through the page's fitting width: no row, the long pair name included, forces it wider.
            XCTAssertLessThanOrEqual(page.hosting.fittingSize.width, size.width + 0.5, "\(size)")
            for control in page.controls {
                let frame = control.view.convert(control.view.bounds, to: page.hosting)
                XCTAssertLessThanOrEqual(frame.maxX, size.width + 0.5, "\(size): \(control.label) \(control.title)")
            }
        }
    }

    func testTheSourceCardFitsAt1280x800And1920x1000AndReflowsWhenNarrow() throws {
        let f = try fixture()
        let p = pair(leftDB: Self.roomDB)
        let pairs = [p]
        for width in [1_280.0, 1_920.0, 560.0] {
            for chosen in [false, true] {
                if chosen { try f.projects.useMovingMicPair(left: p.left, right: p.right) }
                let page = HostedPage(
                    RoomCorrectionMagnitudeSourceCard(projects: f.projects, pairs: pairs).frame(width: width),
                    size: CGSize(width: width, height: width > 1_000 ? 1_000 : 800))
                page.settle(0.1)
                XCTAssertLessThanOrEqual(page.hosting.fittingSize.width, width + 0.5, "\(width) chosen \(chosen)")
                for control in page.controls {
                    let frame = control.view.convert(control.view.bounds, to: page.hosting)
                    XCTAssertLessThanOrEqual(frame.maxX, width + 0.5, "\(width): \(control.label) \(control.title)")
                    XCTAssertGreaterThanOrEqual(frame.minX, -0.5)
                }
            }
        }
    }
}
