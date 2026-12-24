import SwiftUI
import XCTest
@testable import NotchSixty

extension OfflineSetupRig {
    /// Drives the guided flow through the production model to the Correction step (2.1, joint bass applied, `seats`
    /// measured seats; the layout must hold that many).
    func driveToCorrectionStep(seats: Int = 3) async {
        model.begin()
        model.chooseOutput(uid: Self.outputUID)
        model.chooseChannelCount(3)
        model.next()
        model.chooseBass(.dspToSubOutputs)
        model.next()
        model.selectMicrophone(uid: Self.inputUID)
        model.acceptSweepLevel(measuredSPLdBC: 75)
        model.next()
        model.next()
        model.prepareMeasure()
        for _ in 1..<seats { model.addSeat() }
        await model.measureAll()
        model.next()
        await model.computeAlignment()
        model.applyAlignment()
        model.next()
        model.computeBass()
        await model.applyBass()
        if let bass = model.bass, bass.mode == .jointOptimised {
            let layout = SyntheticReferenceRoom(rate: rate, seatCount: seats, sourcesPerSeat: 3)
            let range = PhysicalSubwooferCalibration.gainRangeDB
            trialPlayer.subPaths = bass.rows.compactMap { row in
                guard case .subwoofer(let index) = row.source else { return nil }
                return OfflineTrialSweepPlayer.SubPath(
                    lane: 2 + Int(index), room: layout.room(measurement: 2, outputChannel: 2),
                    gainDB: min(range.upperBound, max(range.lowerBound, row.gainDB)),
                    delaySeconds: min(PhysicalSubwooferCalibration.delayRangeMilliseconds.upperBound, max(0, row.delayMilliseconds)) / 1_000,
                    inverted: row.polarityInverted)
            }
        }
        model.next()
    }

    /// Chooses Timing only on the Correction step and applies it.
    func applyTimingOnly() async {
        model.timingOnlyEnabled = true
        model.chooseCorrectionKind(.timingOnly)
        model.prepareCorrection()
        await model.applyCorrection()
        trialPlayer.mainDelaySeconds = engine.roomCorrectionConfiguration.lanes?.laneDelays.first { $0.lane == 0 }?.seconds ?? 0
    }

    /// The seats' front-left impulse responses, as `makeLaneInstall` builds them.
    func frontLeftSeats() throws -> [RoomCorrectionCore.SeatImpulseResponse] {
        let sessionRate = model.choices.sampleRate ?? rate
        return try calibration.seats.filter { $0.included && $0.weight > 0 }.map { seat in
            let measurement = try XCTUnwrap(calibration.measurements.last { $0.seatID == seat.id && $0.source == .speaker(.frontLeft) })
            let arrival = try XCTUnwrap(measurement.channel.quality.directArrivalSeconds)
            return .init(samples: measurement.channel.impulseResponse, arrivalFrames: arrival * sessionRate, weight: seat.weight)
        }
    }
}

/// E38 S5 (I2, notes 5 to 7; Q9–Q11): the guided step's timing-only choice end to end through the production setup model,
/// the published graph and an offline render; the ABX pair, the refusals, the resumed session, the flag-off path and the
/// step's screen fit.
@MainActor
final class SystemSetupTimingOnlyTests: XCTestCase {
    static let allRates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    /// The rig tests run two rates by default (each drives the whole flow); `N60_E24_RATES` runs any list, e.g. all eight.
    static var rates: [Double] {
        if let list = ProcessInfo.processInfo.environment["N60_E24_RATES"] {
            let parsed = list.split(separator: ",").compactMap { Double($0) }
            if !parsed.isEmpty { return parsed }
        }
        return [48_000, 384_000]
    }

    private func isZeroPhase(_ lane: RoomCorrectionLaneDesign) -> Bool {
        lane.grid.correctionPhaseRadians.allSatisfy { $0 == 0 }
    }

    // MARK: Apply (end to end)

    func testTimingOnlyAppliesZeroDBLanesWithTheSeatsExcessPhaseAndVerifies() async throws {
        for rate in Self.rates {
            let rig = try OfflineSetupRig(rate: rate)
            defer { rig.tearDown() }
            let label = "\(rate) Hz"
            await rig.driveToCorrectionStep()
            let eqBefore = rig.engine.stereoEQConfiguration
            await rig.applyTimingOnly()
            let model = rig.model
            XCTAssertTrue(model.choices.correctionApplied, "\(label): \(model.message ?? "")")
            XCTAssertNil(model.message, label)
            XCTAssertEqual(model.correctionMode, .music, label)
            XCTAssertEqual(model.choices.correctionKind, .timingOnly, label)
            XCTAssertEqual(model.choices.designKind, .mixedPhase, "\(label): verification gates Save")

            let room = try XCTUnwrap(model.roomOnlyInstall, label)
            XCTAssertEqual(room.design.correctionKind, .timingOnly, label)
            XCTAssertEqual(room.design.latencyMode, .music50ms, "\(label): Music 50 ms, never video")
            XCTAssertEqual(room.design.lanes.count, 2, label)
            for lane in room.design.lanes {
                XCTAssertTrue(RoomCorrectionCorrectionKind.isZeroDB(lane.grid), "\(label): lane \(lane.lane) is 0 dB")
                XCTAssertFalse(isZeroPhase(lane), "\(label): lane \(lane.lane) corrects the timing")
            }
            let expected = try RoomCorrectionCore.designGrid(
                seats: try rig.frontLeftSeats(), sampleRate: model.choices.sampleRate ?? rate, mainSeat: 0, mode: .music50ms,
                kind: .timingOnly)
            XCTAssertEqual(room.design.lanes.first?.grid, expected, "\(label): the seats' shared excess phase")

            let installed = try XCTUnwrap(rig.engine.roomCorrectionConfiguration.lanes, label)
            XCTAssertTrue(rig.engine.roomCorrectionConfiguration.enabled, label)
            XCTAssertEqual(installed.design.correctionKind, .timingOnly, "\(label): the composed install keeps the kind")
            XCTAssertEqual(installed.name, "Guided Setup Timing only", label)
            XCTAssertEqual(rig.profiles.selectedSystemProfile?.state.roomCorrection.lanes, installed, label)
            XCTAssertEqual(rig.engine.stereoEQConfiguration, eqBefore, "\(label): the user's EQ is not touched")
            for lane in room.design.lanes {
                let composed = try XCTUnwrap(installed.design.lanes.first { $0.lane == lane.lane })
                XCTAssertEqual(composed.grid.correctionPhaseRadians.count, lane.grid.correctionPhaseRadians.count, label)
            }
            let described = SystemSetupTimingOnly.describe(installed)
            XCTAssertTrue(described.timingOnly, label)
            XCTAssertEqual(described.shapesBass, installed.design.lanes.contains { !RoomCorrectionCorrectionKind.isZeroDB($0.grid) }, label)
            XCTAssertNotNil(model.timingOnlyBassNote, "\(label): the bass step's lanes are applied with it (G10 b)")

            let graph = try XCTUnwrap(model.correctionGraph, label)
            XCTAssertEqual(graph.curves.map(\.id), ["timing"], label)
            XCTAssertLessThanOrEqual(graph.highHz, SystemSetupGraphBuilder.timingHighHz, label)

            // The installed plan is an all-pass at the session rate, and the live check passes it.
            let plan = try XCTUnwrap(rig.engine.installedRoomCorrectionPlan(sampleRate: rate), label)
            let candidate = try model.verificationCandidate(sampleRate: rate)
            XCTAssertTrue(candidate.predictionCheck.passed, "\(label): \(candidate.predictionCheck.reasons)")
            XCTAssertLessThanOrEqual(candidate.predictionCheck.rmsErrorDB, RoomCorrectionTimingOnlyCheck.limitDB, label)
            XCTAssertEqual(Double(plan.declaredLatencyFrames), (0.05 * rate).rounded(), "\(label): 50 ms")
            model.next()
            try await rig.verify(label: label)
            model.next()
            XCTAssertEqual(model.step, .save, "\(label): \(model.message ?? "")")
        }
    }

    func testFewerThanThreeSeatsRefusesWithTheMessage() async throws {
        let rig = try OfflineSetupRig(rate: 48_000, seats: 2)
        defer { rig.tearDown() }
        await rig.driveToCorrectionStep(seats: 2)
        rig.model.timingOnlyEnabled = true
        rig.model.chooseCorrectionKind(.timingOnly)
        let refusal = RoomCorrectionTimingOnlyError.needsThreeSeats(included: 2).errorDescription
        XCTAssertEqual(rig.model.timingOnlySeatRefusal, refusal)
        let before = rig.engine.roomCorrectionConfiguration
        rig.model.prepareCorrection()
        await rig.model.applyCorrection()
        XCTAssertEqual(rig.model.message, refusal)
        XCTAssertFalse(rig.model.choices.correctionApplied)
        XCTAssertEqual(rig.engine.roomCorrectionConfiguration, before, "nothing is installed")
        // Level and timing still works with two seats.
        rig.model.chooseCorrectionKind(.levelAndTiming)
        XCTAssertNil(rig.model.timingOnlySeatRefusal)
    }

    func testAPlanThatDoesNotFitRefusesAndKeepsThePreviousCorrection() async throws {
        let rig = try OfflineSetupRig(rate: 48_000)
        defer { rig.tearDown() }
        await rig.driveToCorrectionStep()
        let refusal = RoomCorrectionTimingOnlyError.doesNotFit(sampleRate: 384_000)
        rig.model.timingOnlyPlans = { install, rates, cache in
            XCTAssertFalse(Thread.isMainThread, "the timing-only plans run off the main actor (G10 c)")
            XCTAssertEqual(install.design.latencyMode, .music50ms)
            for rate in rates where rate != 384_000 { _ = try cache.plan(for: install.design, sampleRate: rate) }
            throw refusal
        }
        let before = rig.engine.roomCorrectionConfiguration
        await rig.applyTimingOnly()
        XCTAssertEqual(rig.model.message, refusal.errorDescription)
        XCTAssertFalse(rig.model.choices.correctionApplied)
        XCTAssertEqual(rig.engine.roomCorrectionConfiguration, before, "the previous correction stays; no video fallback")
        XCTAssertNil(rig.model.roomOnlyInstall)
    }

    /// E39 S6f: another Playback System is selected while the plans are made; the design is not written to it.
    func testADesignIsNotAppliedToASystemSelectedMeanwhile() async throws {
        let rig = try OfflineSetupRig(rate: 48_000)
        defer { rig.tearDown() }
        await rig.driveToCorrectionStep()
        let profiles = rig.profiles
        let own = try XCTUnwrap(profiles.selectedSystemProfileID), name = profiles.selectedSystemProfileName
        let next = profiles.saveCurrentSystemProfile(named: "Next")
        XCTAssertEqual(profiles.selectSystemProfile(own), .applied)
        let stored = profiles.selectedSystemProfile?.state
        let before = rig.engine.roomCorrectionConfiguration
        let plans = rig.model.timingOnlyPlans
        rig.model.timingOnlyPlans = { install, rates, cache in
            DispatchQueue.main.sync { MainActor.assumeIsolated { _ = profiles.selectSystemProfile(next) } }
            return try plans(install, rates, cache)
        }
        await rig.applyTimingOnly()
        XCTAssertEqual(profiles.selectedSystemProfileID, next)
        XCTAssertEqual(rig.model.message, SetupSystemChangedError(systemName: name).localizedDescription)
        XCTAssertFalse(rig.model.choices.correctionApplied)
        XCTAssertEqual(rig.engine.roomCorrectionConfiguration, before)
        XCTAssertEqual(profiles.selectedSystemProfile?.state, stored)
        XCTAssertEqual(profiles.systemProfiles.first { $0.id == own }?.state, stored)
    }

    func testTheMovingMicSourceIsIgnored() async throws {
        let rig = try OfflineSetupRig(rate: 48_000)
        defer { rig.tearDown() }
        await rig.driveToCorrectionStep()
        rig.model.prepareCorrection()
        let projects = rig.model.roomProjects
        projects.magnitudeSourceAvailable = { true }
        projects.sourceSplit = { RoomCorrectionSourceSplit(frequencyHz: 80, hasSubwoofer: true) }
        let pair = Self.movingMicPair(rate: 48_000)
        try projects.useMovingMicPair(left: pair.left, right: pair.right)
        XCTAssertNotNil(projects.laneDesignSource().use, "the source is active for a level-and-timing design")
        await rig.applyTimingOnly()
        XCTAssertTrue(rig.model.choices.correctionApplied, rig.model.message ?? "")
        XCTAssertNil(rig.model.laneSourceNotice)
        let withSource = try XCTUnwrap(rig.model.roomOnlyInstall).design.lanes
        let expected = try RoomCorrectionCore.designGrid(
            seats: try rig.frontLeftSeats(), sampleRate: 48_000, mainSeat: 0, mode: .music50ms, kind: .timingOnly)
        XCTAssertEqual(withSource.first?.grid, expected, "the lanes come from the seats alone")
    }

    private static func movingMicPair(rate: Double) -> (left: MeasurementRecord, right: MeasurementRecord) {
        let grid: [Double] = (0..<96).map { 20 * pow(1_000, Double($0) / 95) }
        let pairID = UUID()
        func record(_ channel: String) -> MeasurementRecord {
            var record = MeasurementRecord(
                name: "Moving-mic average · \(channel) · test", group: "Moving mic", tags: ["moving-mic"],
                createdAt: Date(timeIntervalSince1970: 1_800_000_000), sampleRate: rate)
            record.channel = channel
            record.method = .movingMicrophone
            record.responseKind = .magnitudeOnly
            record.response = RoomCorrectionFrequencyResponse(
                frequenciesHz: grid, magnitudeDB: grid.map { 6 * exp(-pow(log2($0 / 2_000), 2)) }, phaseRadians: nil)
            record.movingMic = MovingMicCaptureSummary(
                periodFrames: 65_536, acceptedFrames: 20, rejectedFrames: 0, durationSeconds: 27, levelDBFS: -20,
                bandLowHz: 20, bandHighHz: 20_000, usableLowHz: 30, usableHighHz: 18_000,
                frameSpreadDB: 0.5, areaLabel: "Sofa", pairID: pairID, captureStamp: nil)
            return record
        }
        return (record("Left"), record("Right"))
    }

    // MARK: Revert, ABX, resume

    /// The same installed lanes (a recomposed install carries a new design id).
    private func assertSameLanes(
        _ a: RoomCorrectionLaneInstall?, _ b: RoomCorrectionLaneInstall?, _ message: String, line: UInt = #line
    ) {
        XCTAssertEqual(a?.name, b?.name, message, line: line)
        XCTAssertEqual(a?.design.lanes, b?.design.lanes, message, line: line)
        XCTAssertEqual(a?.design.latencyMode, b?.design.latencyMode, message, line: line)
        XCTAssertEqual(a?.design.correctionKind, b?.design.correctionKind, message, line: line)
        XCTAssertEqual(a?.laneDelays, b?.laneDelays, message, line: line)
    }

    func testRevertRestoresTheBassOnlyLanes() async throws {
        let rig = try OfflineSetupRig(rate: 48_000)
        defer { rig.tearDown() }
        await rig.driveToCorrectionStep()
        let before = rig.engine.roomCorrectionConfiguration
        await rig.applyTimingOnly()
        XCTAssertNotEqual(rig.engine.roomCorrectionConfiguration, before)
        rig.model.revertCorrection()
        XCTAssertFalse(rig.model.choices.correctionApplied)
        assertSameLanes(rig.engine.roomCorrectionConfiguration.lanes, before.lanes, "the Bass step's lanes alone again")
        XCTAssertFalse(SystemSetupTimingOnly.describe(rig.engine.roomCorrectionConfiguration.lanes).timingOnly)
    }

    /// Plays every trial: B is the applied (timing-only) install, A is the same lanes as pure delays.
    private func runTrials(_ rig: OfflineSetupRig, applied: RoomCorrectionLaneInstall) throws {
        let controller = try XCTUnwrap(rig.model.abx)
        for _ in 0..<controller.totalTrials {
            controller.select(.x)
            let handed = try XCTUnwrap(rig.abxPlayer.played.last?.installedLanes)
            controller.answer(xIsB: handed == applied)
        }
    }

    func testABXComparesTimingOnlyWithCorrectionOff() async throws {
        let rig = try OfflineSetupRig(rate: 48_000)
        defer { rig.tearDown() }
        await rig.driveToCorrectionStep()
        let bassOnly = rig.engine.roomCorrectionConfiguration
        await rig.applyTimingOnly()
        let applied = try XCTUnwrap(rig.engine.roomCorrectionConfiguration.lanes)
        XCTAssertTrue(rig.model.appliedCorrectionIsTimingOnly)

        await rig.model.openABX()
        var controller = try XCTUnwrap(rig.model.abx, rig.model.message ?? "")
        XCTAssertTrue(rig.model.abxIsTimingOnly)
        XCTAssertNil(rig.model.keepMixedPhaseUnavailableReason)
        try runTrials(rig, applied: applied)
        let off = try XCTUnwrap(rig.abxPlayer.played.map(\.installedLanes).first { $0 != applied } ?? nil)
        let room = try XCTUnwrap(rig.model.roomOnlyInstall)
        for lane in room.design.lanes {
            let a = try XCTUnwrap(off.design.lanes.first { $0.lane == lane.lane })
            let b = try XCTUnwrap(applied.design.lanes.first { $0.lane == lane.lane })
            XCTAssertEqual(a.grid.correctionDB, b.grid.correctionDB, "same level on lane \(lane.lane)")
            if RoomCorrectionCorrectionKind.isZeroDB(b.grid) { XCTAssertTrue(isZeroPhase(a), "A is correction off") }
        }
        controller.submitPreference(.b)
        XCTAssertEqual(controller.phase, .finished)
        XCTAssertEqual(controller.revealedNames?.a, RoomCorrectionABXLog.correctionOffName)
        XCTAssertEqual(controller.revealedNames?.b, RoomCorrectionABXLog.timingOnlyName)
        XCTAssertFalse(controller.g3Passed, "timing-only runs never count for gate G3")
        rig.model.keepABXCandidate(.mixedPhase)
        XCTAssertNil(rig.model.abx)
        XCTAssertEqual(rig.engine.roomCorrectionConfiguration.lanes, applied, "Keep B changes nothing")

        await rig.model.openABX()
        controller = try XCTUnwrap(rig.model.abx, rig.model.message ?? "")
        try runTrials(rig, applied: applied)
        controller.submitPreference(.a)
        rig.model.keepABXCandidate(.minimumPhase)
        XCTAssertNil(rig.model.abx)
        XCTAssertFalse(rig.model.abxIsTimingOnly)
        XCTAssertFalse(rig.model.choices.correctionApplied, "Keep A reverts the timing correction")
        assertSameLanes(rig.engine.roomCorrectionConfiguration.lanes, bassOnly.lanes, "the Bass step's lanes alone again")
    }

    func testTheChoiceSurvivesReopeningTheFlow() async throws {
        let rig = try OfflineSetupRig(rate: 48_000)
        defer { rig.tearDown() }
        await rig.driveToCorrectionStep()
        await rig.applyTimingOnly()
        XCTAssertTrue(rig.model.choices.correctionApplied, rig.model.message ?? "")
        rig.model.closeForLater()
        XCTAssertNil(rig.model.restoreFailure)
        let resumed = SystemSetupFlowModel(
            engine: rig.engine, profiles: rig.profiles, microphone: rig.microphone, calibration: rig.calibration,
            sessions: SystemSetupSessionStore(directory: rig.root.appendingPathComponent("sessions")),
            roomProjectsDirectory: rig.root.appendingPathComponent("RoomCorrection"),
            abxDirectory: rig.root.appendingPathComponent("ABX"), abxSwitchHold: 0)
        resumed.timingOnlyEnabled = true
        resumed.begin()
        await resumed.reapplyTask?.value
        XCTAssertEqual(resumed.correctionKind, .timingOnly)
        XCTAssertEqual(resumed.choices.correctionKind, .timingOnly)
        XCTAssertEqual(resumed.correctionMode, .music)
        XCTAssertTrue(resumed.choices.correctionApplied, resumed.message ?? "")
        XCTAssertEqual(rig.engine.roomCorrectionConfiguration.lanes?.design.correctionKind, .timingOnly, "applied again as timing only")
    }

    func testFlagOffHidesTheChoiceAndKeepsTodaysFlow() async throws {
        let rig = try OfflineSetupRig(rate: 48_000)
        defer { rig.tearDown() }
        await rig.driveToCorrectionStep()
        rig.model.timingOnlyEnabled = true
        rig.model.chooseCorrectionKind(.timingOnly)
        rig.model.timingOnlyEnabled = false
        XCTAssertEqual(rig.model.effectiveCorrectionKind, .levelAndTiming)
        XCTAssertNil(rig.model.timingOnlySeatRefusal)
        XCTAssertNil(rig.model.timingOnlyBassNote)
        rig.model.chooseCorrectionKind(.levelAndTiming)
        XCTAssertEqual(rig.model.correctionKind, .timingOnly, "the choice cannot change with the flag off")
        rig.model.prepareCorrection()
        await rig.model.applyCorrection()
        XCTAssertTrue(rig.model.choices.correctionApplied, rig.model.message ?? "")
        XCTAssertEqual(rig.engine.roomCorrectionConfiguration.lanes?.design.correctionKind, .levelAndTiming)
        XCTAssertFalse(rig.model.appliedCorrectionIsTimingOnly)
        XCTAssertNotEqual(rig.model.correctionGraph?.curves.map(\.id), ["timing"])
    }

    // MARK: Screen fit (AGENTS.md section 13)

    func testTheStepFitsWithTimingOnlyAndTheEQNote() async throws {
        let rig = try OfflineSetupRig(rate: 48_000)
        defer { rig.tearDown() }
        await rig.driveToCorrectionStep()
        var eq = rig.engine.stereoEQConfiguration
        eq.linkedBands = [EQBand(type: .allPass, frequencyHz: 300, q: 0.7), EQBand(type: .peaking, frequencyHz: 60, gainDB: -4, q: 2)]
        try rig.engine.replaceStereoEQConfiguration(eq)
        rig.model.timingOnlyEnabled = true
        rig.model.chooseCorrectionKind(.timingOnly)
        XCTAssertNotNil(rig.model.timingOnlyEQNote)
        await rig.model.applyCorrection()
        XCTAssertTrue(rig.model.choices.correctionApplied, rig.model.message ?? "")
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            for width in [size.width, 640] {
                let page = HostedPage(
                    SystemSetupCorrectionStep(model: rig.model).frame(width: width), size: CGSize(width: width, height: size.height))
                var views = 0
                func walk(_ v: NSView) {
                    let frame = v.convert(v.bounds, to: page.hosting)
                    if !(v is NSScroller), frame.width > 0 {
                        views += 1
                        XCTAssertGreaterThanOrEqual(frame.minX, -0.5, "\(type(of: v)) left of the page at \(width)")
                        XCTAssertLessThanOrEqual(frame.maxX, width + 0.5, "\(type(of: v)) past the page at \(width)")
                    }
                    v.subviews.forEach(walk)
                }
                walk(page.hosting)
                XCTAssertGreaterThan(views, 1, "laid out at \(width)")
            }
        }
    }

    // MARK: Offline render with an imported EQ (eight rates)

    private static let apoText = """
        Preamp: -6 dB
        Filter 1: ON PK Fc 45 Hz Gain -5 dB Q 2.5
        Filter 2: ON PK Fc 180 Hz Gain 3 dB Q 1.4
        Filter 3: ON LSC Fc 105 Hz Gain 2 dB Q 0.71
        Filter 4: ON PK Fc 2500 Hz Gain -2.5 dB Q 1.8
        Filter 5: ON HSC Fc 8000 Hz Gain 1.5 dB Q 0.71
        """

    /// A delta through two RBJ all-pass sections (60 Hz Q 1.5, 120 Hz Q 2), as the reference lab's room: a known excess
    /// phase with a flat magnitude.
    private static func allPassRoom(rate: Double, frames: Int) -> [Float] {
        var x = [Double](repeating: 0, count: frames)
        x[0] = 1
        for (f0, q) in [(60.0, 1.5), (120.0, 2.0)] {
            let w0 = 2 * Double.pi * f0 / rate
            let alpha = sin(w0) / (2 * q)
            let (b0, b1, b2) = ((1 - alpha) / (1 + alpha), -2 * cos(w0) / (1 + alpha), 1.0)
            let (a1, a2) = (b1, b0)
            var (x1, x2, y1, y2) = (0.0, 0.0, 0.0, 0.0)
            for n in x.indices {
                let y = b0 * x[n] + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
                (x2, x1, y2, y1) = (x1, x[n], y1, y)
                x[n] = y
            }
        }
        return x.map { Float($0) }
    }

    /// Three coherent seats: the all-pass room at slightly different arrivals (seat 0, the main seat, weighted 2).
    private func seats(rate: Double) -> [RoomCorrectionCore.SeatImpulseResponse] {
        let room = Self.allPassRoom(rate: rate, frames: Int(0.4 * rate))
        return (0..<3).map { seat in
            var ir = [Float](repeating: 0, count: Int(0.5 * rate))
            let arrival = Int(0.004 * rate) + seat * Int(0.00035 * rate)
            for n in room.indices { ir[arrival + n] = room[n] }
            return .init(samples: ir, arrivalFrames: Double(arrival), weight: seat == 0 ? 2 : 1)
        }
    }

    private func spec(eq: StereoEQConfiguration, rate: Double, plan: RoomCorrectionLanePlan?) throws -> UnifiedGraphSpec {
        var snapshot = try eq.makeGraphSnapshot(
            sampleRate: rate,
            gainConfiguration: DSPGainConfiguration(inputPreampDB: 0, headroomAttenuationDB: 0, outputGainDB: 0),
            bassManagementConfiguration: BassManagementConfiguration(),
            playbackConfiguration: PlaybackControlConfiguration())
        let base = try XCTUnwrap(UnifiedGraphTranslator.stereoConfiguration(snapshot: &snapshot, sampleRate: rate))
        let shape = try XCTUnwrap(UnifiedGraphLayoutShape(roles: OutputProgramLayout.stereo.roles))
        var dsp = UnifiedGraphProgramDSP(stereo: base, shape: shape, eqMode: .linked)
        dsp.roomLanes = plan
        var configuration = UnifiedGraphTranslator.multichannelConfiguration(sampleRate: rate, programChannels: 2, subwoofers: [])
        configuration.orderPolicy = .canonical
        configuration.programDSP = dsp
        return try configuration.makeSpec()
    }

    private func impulse(_ spec: UnifiedGraphSpec, frames: Int) throws -> [Float] {
        let host = try UnifiedGraphHost(spec: spec)
        let channels = Int(spec.outputChannels)
        let block = 512
        let silence = [[Float]](repeating: [Float](repeating: 0, count: block), count: channels)
        for _ in 0..<(Int(spec.sampleRate) / block + 1) { _ = try host.processOffline(input: silence, frames: block) }
        var out: [Float] = []
        var position = 0
        while position < frames {
            var input = [[Float]](repeating: [Float](repeating: 0, count: block), count: channels)
            if position == 0 { input[0][0] = 0.01 }  // well below any limiter or clip stage
            out += try host.processOffline(input: input, frames: block)[0].map { $0 * 100 }
            position += block
        }
        return Array(out.prefix(frames))
    }

    /// The exact DTFT of a whole impulse response (no window): magnitude in dB and group delay in seconds
    /// (Re(DTFT(n x[n]) / DTFT(x[n])), so no phase unwrapping).
    private static func response(_ x: [Float], frequencies: [Double], rate: Double) -> (db: [Double], groupDelay: [Double]) {
        var db: [Double] = []
        var delay: [Double] = []
        for frequency in frequencies {
            let w = 2 * Double.pi * frequency / rate
            var (re, im, nre, nim) = (0.0, 0.0, 0.0, 0.0)
            let (cosW, sinW) = (cos(w), sin(w))
            var (c, s) = (1.0, 0.0)
            for (n, value) in x.enumerated() {
                if n % 4_096 == 0 { (c, s) = (cos(w * Double(n)), sin(w * Double(n))) }
                let v = Double(value)
                re += v * c
                im -= v * s
                nre += Double(n) * v * c
                nim -= Double(n) * v * s
                (c, s) = (c * cosW - s * sinW, s * cosW + c * sinW)
            }
            let power = max(re * re + im * im, 1e-30)
            db.append(10 * log10(power))
            delay.append((nre * re + nim * im) / power / rate)
        }
        return (db, delay)
    }

    private static func rms(_ values: [Double]) -> Double {
        (values.reduce(0) { $0 + $1 * $1 } / Double(max(values.count, 1))).squareRoot()
    }

    func testTimingOnlyRunsAfterAnImportedEQAndLeavesItsMagnitudeAtEveryRate() throws {
        let parsed = EqualizerAPOCodec.parse(Self.apoText)
        XCTAssertTrue(parsed.issues.isEmpty, "\(parsed.issues)")
        var eq = StereoEQConfiguration()
        eq.linkedBands = parsed.bands
        for rate in Self.allRates {
            let label = "\(rate) Hz"
            let seatIRs = seats(rate: rate)
            let grid = try RoomCorrectionCore.designGrid(seats: seatIRs, sampleRate: rate, mainSeat: 0, mode: .music50ms, kind: .timingOnly)
            let design = RoomCorrectionMultiLaneDesign(
                latencyMode: .music50ms, laneCount: 2,
                lanes: [RoomCorrectionLaneDesign(lane: 0, grid: grid), RoomCorrectionLaneDesign(lane: 1, grid: grid)],
                correctionKind: .timingOnly)
            let plan = try XCTUnwrap(RoomCorrectionTimingOnlyPlanner.plans(
                for: design, sampleRates: [rate], cache: RoomCorrectionRateCache()).first)

            let corrected = try spec(eq: eq, rate: rate, plan: plan)
            let kinds = corrected.stages.map(\.kind)
            let peq = try XCTUnwrap(kinds.firstIndex(of: N60_STAGE_PEQ.rawValue), "\(label): the EQ is in the graph")
            // Single band with `e9.long-fir` (graduated); with it off (the nightly flags-off matrix) the higher rates carry
            // the lanes on the two-band stage.
            let roomKinds = [N60_STAGE_ROOM_FIR.rawValue, N60_STAGE_ROOM_FIR_TWO_BAND.rawValue]
            let fir = try XCTUnwrap(kinds.firstIndex { roomKinds.contains($0) }, "\(label): the room lanes are in the graph")
            XCTAssertLessThan(peq, fir, "\(label): PEQ ahead of ROOM_FIR")

            let frames = Int(0.4 * rate)
            let plain = try spec(eq: eq, rate: rate, plan: nil)
            let withRoom = try impulse(corrected, frames: frames)
            let eqAlone = try impulse(plain, frames: frames)
            let f = try RoomCorrectionCore.gridFrequencies().filter { $0 >= 20 && $0 <= min(20_000, 0.45 * rate) }
            let a = Self.response(withRoom, frequencies: f, rate: rate)
            let b = Self.response(eqAlone, frequencies: f, rate: rate)
            let worst = zip(a.db, b.db).map { abs($0 - $1) }.max() ?? .infinity
            XCTAssertLessThanOrEqual(worst, 0.25, "\(label): the EQ's magnitude is unchanged")

            // The main seat's RMS excess group delay from 30 to 500 Hz (as the reference lab): the room's all-pass
            // group delay, plus the rendered room stage's own (the corrected graph less the EQ alone, less the latency).
            let band = (0..<40).map { 30 * pow(500.0 / 30, Double($0) / 39) }
            let latency = Double(try UnifiedGraphHost(spec: corrected).latencyFrames)
                - Double(try UnifiedGraphHost(spec: plain).latencyFrames)
            let roomDelay = Self.response(Self.allPassRoom(rate: rate, frames: Int(0.4 * rate)), frequencies: band, rate: rate).groupDelay
            let graphRoom = Self.response(withRoom, frequencies: band, rate: rate).groupDelay
            let graphPlain = Self.response(eqAlone, frequencies: band, rate: rate).groupDelay
            let after = band.indices.map { roomDelay[$0] + graphRoom[$0] - graphPlain[$0] - latency / rate }
            let (beforeRMS, afterRMS) = (Self.rms(roomDelay), Self.rms(after))
            XCTAssertGreaterThan(beforeRMS, 0.001, "\(label): the test room has excess group delay")
            XCTAssertLessThan(afterRMS, 0.5 * beforeRMS, "\(label): excess group delay falls (\(beforeRMS) s -> \(afterRMS) s)")
        }
    }

    // MARK: Pure parts

    func testDesignBandIsTheFullCheckedBand() throws {
        // G10 (a): the guided path never narrows the design band, so the all-pass check's 20 Hz to 20 kHz band is the
        // design's band; a timing-only grid is 0 dB at every point of it.
        let grid = try RoomCorrectionCore.designGrid(
            seats: seats(rate: 48_000), sampleRate: 48_000, mainSeat: 0, mode: .music50ms, kind: .timingOnly)
        let f = try RoomCorrectionCore.gridFrequencies()
        XCTAssertLessThanOrEqual(f.first ?? .infinity, RoomCorrectionTimingOnlyCheck.lowHz)
        // The log grid's top point sits within one grid step of the checked band's top.
        XCTAssertGreaterThanOrEqual(f.last ?? 0, RoomCorrectionTimingOnlyCheck.highHz / pow(2, 1.0 / 24))
        XCTAssertEqual(grid.correctionDB.count, f.count)
        XCTAssertTrue(RoomCorrectionCorrectionKind.isZeroDB(grid))
    }

    func testEQNoteNamesAllPassLinearAndMixedPhase() {
        var eq = StereoEQConfiguration()
        XCTAssertNil(SystemSetupTimingOnly.eqNote(eq))
        eq.linkedBands = [EQBand(type: .peaking, frequencyHz: 100, gainDB: 3)]
        XCTAssertNil(SystemSetupTimingOnly.eqNote(eq))
        eq.linkedBands.append(EQBand(enabled: false, type: .allPass, frequencyHz: 300))
        XCTAssertNil(SystemSetupTimingOnly.eqNote(eq), "a disabled All-Pass band does nothing")
        eq.linkedBands.append(EQBand(type: .allPass, frequencyHz: 300))
        XCTAssertTrue(SystemSetupTimingOnly.eqNote(eq)?.contains("All-Pass") == true)
        eq.bypassed = true
        XCTAssertNil(SystemSetupTimingOnly.eqNote(eq), "a bypassed EQ has no phase")
        eq = StereoEQConfiguration()
        eq.phaseMode = .linearPhase
        XCTAssertNotNil(SystemSetupTimingOnly.eqNote(eq))
    }

    func testGroupDelayGraphOfAPureDelayIsFlat() throws {
        let f = try RoomCorrectionCore.gridFrequencies()
        let delay = 0.002
        let phase = f.map { -2 * .pi * $0 * delay }
        let graph = try XCTUnwrap(SystemSetupGraphBuilder.timing(frequenciesHz: f, phaseRadians: [phase, phase], sampleRate: 48_000))
        let curve = try XCTUnwrap(graph.curves.first)
        XCTAssertEqual(curve.id, "timing")
        XCTAssertEqual(graph.kind, .correction)
        for value in curve.levelsDB { XCTAssertEqual(value, 2, accuracy: 1e-6) }
        XCTAssertLessThanOrEqual(curve.frequenciesHz.last ?? .infinity, SystemSetupGraphBuilder.timingHighHz)
        XCTAssertNil(SystemSetupGraphBuilder.timing(frequenciesHz: f, phaseRadians: [[0]], sampleRate: 48_000))
    }

    func testOffDesignIsPureDelaysAndTheComposerKeepsTheKind() throws {
        let grid = try RoomCorrectionCore.designGrid(
            seats: seats(rate: 48_000), sampleRate: 48_000, mainSeat: 0, mode: .music50ms, kind: .timingOnly)
        let design = RoomCorrectionMultiLaneDesign(
            latencyMode: .music50ms, laneCount: 3, lanes: [RoomCorrectionLaneDesign(lane: 0, grid: grid)], correctionKind: .timingOnly)
        let off = SystemSetupTimingOnly.offDesign(of: design)
        XCTAssertEqual(off.correctionKind, .timingOnly)
        XCTAssertEqual(off.latencyMode, .music50ms)
        XCTAssertTrue(off.lanes.allSatisfy { RoomCorrectionCorrectionKind.isZeroDB($0.grid) && isZeroPhase($0) })
        let install = RoomCorrectionLaneInstall(name: "Timing", design: design, programLaneCount: 2, subwooferCount: 1)
        let composed = try RoomCorrectionLaneComposer.compose(
            room: install, bass: nil, name: install.name, programLaneCount: 2, subwooferCount: 1)
        XCTAssertEqual(composed.design.correctionKind, .timingOnly, "composing keeps a timing-only design timing only")
    }

    func testSummaryAndOverviewNameTimingOnly() {
        let summary = SystemSetupSummary.make(
            profileName: "Room", outputName: nil, sampleRate: nil, arrangementText: nil, alignmentApplied: false,
            bassApplied: true, correctionApplied: true, designKind: .mixedPhase, seatCount: 3, notVerified: false,
            verificationHeadline: nil, correctionKind: .timingOnly)
        XCTAssertTrue(summary.lines.contains("Room correction on: timing only, your EQ keeps the tone"))

        let calibration = RoomCorrectionCalibrationSummary(
            projectID: UUID(), activeDesignID: UUID(), designDate: Date(timeIntervalSince1970: 1_000),
            positionCount: 3, correctionLowHz: 20, correctionHighHz: 20_000, targetName: "Flat",
            smoothingOctaves: 1.0 / 6, maximumBoostDB: 0, maximumCutDB: 0,
            recommendedHeadroomDB: 0, algorithmVersion: "t")
        var inputs = SystemChecklistInputs()
        inputs.calibration = calibration
        inputs.correctionTimingOnly = true
        inputs.correctionShapesBass = true
        let row = SystemChecklistModel.rows(inputs).first { $0.rowID == .correction }
        XCTAssertEqual(row?.summary, "Timing only from 3 position(s); your EQ keeps the tone. The Bass step still shapes the bass.")
        inputs.correctionTimingOnly = false
        XCTAssertEqual(SystemChecklistModel.rows(inputs).first { $0.rowID == .correction }?.summary,
                       "\"\(calibration.targetName)\" from 3 position(s).")
    }

    func testABXSheetWordsFollowThePair() {
        XCTAssertEqual(RoomCorrectionABXText.keepTitles(timingOnly: true).a, "Keep A (correction off)")
        XCTAssertEqual(RoomCorrectionABXText.keepTitles(timingOnly: true).b, "Keep B (timing only)")
        XCTAssertEqual(RoomCorrectionABXText.keepTitles(timingOnly: false).a, "Keep A (minimum phase)")
        XCTAssertNotEqual(RoomCorrectionABXText.cardDetail(timingOnly: true), RoomCorrectionABXText.cardDetail(timingOnly: false))
    }
}
