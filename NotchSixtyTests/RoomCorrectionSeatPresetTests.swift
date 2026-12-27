import AppKit
import SwiftUI
import XCTest
@testable import NotchSixty

/// E10 S11 (`e10.seat-presets`): named seat weightings, designed once from the stored measurements and switched through
/// the page's verified deploy. Real core designs through the production controllers and stores; no Core Audio session.
@MainActor
final class RoomCorrectionSeatPresetTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private struct OutputCatalogFixture: OutputDeviceCataloging {
        func outputDevices() throws -> [AudioOutputDevice] { [] }
    }

    private struct Rig {
        let root: URL
        let engine: AudioIOEngine
        let profiles: ProductProfileController
        let projects: RoomCorrectionProjectController
        let parameters: RoomCorrectionDesignParameters
        var seats: [UUID] = []

        @MainActor var playing: RoomCorrectionConfiguration? { profiles.selectedSystemProfile?.state.roomCorrection }
        @MainActor var summary: RoomCorrectionCalibrationSummary? {
            profiles.selectedSystemProfile?.state.roomCorrectionCalibration
        }
        @MainActor func design(_ preset: RoomCorrectionSeatPreset) -> RoomCorrectionDesign? {
            projects.designs.first { $0.id == preset.designID }
        }
        @MainActor func weights(_ values: [Double]) throws {
            for (id, value) in zip(seats, values) {
                if value > 0 { try projects.setMeasurementWeight(id: id, weight: value) }
                try projects.setMeasurementIncluded(id: id, included: value > 0)
            }
        }
    }

    private let flags = FeatureFlags()
    private var roots: [URL] = []

    override func tearDown() async throws {
        flags.resetOverrides()
        for root in roots {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
            try? FileManager.default.removeItem(at: root)
        }
        roots = []
    }

    private func newRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("NotchSixty-E10S11-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        roots.append(root)
        return root
    }

    private static func parameters(_ rate: Double) -> RoomCorrectionDesignParameters {
        RoomCorrectionDesignParameters(
            correctionLowHz: 40, correctionHighHz: min(16_000, rate * 0.4), smoothingOctaves: 1.0 / 6.0, maximumBoostDB: 4,
            maximumCutDB: 8, requestedTapCount: rate > 100_000 ? 16_384 : 4_096)
    }

    private static func sweep(_ rate: Double) -> RoomCorrectionSweepSettings {
        RoomCorrectionSweepSettings(
            sampleRate: rate, startFrequencyHz: 20, endFrequencyHz: min(20_000, rate * 0.45), durationSeconds: 5,
            levelDBFS: -18, leadInSeconds: 0.5, tailSeconds: 1, fadeSeconds: 0.02)
    }

    private static let microphone = RoomCorrectionMicrophone(
        stableID: "mic-1", displayName: "Measurement Mic", manufacturer: nil, inputChannelIndex: 0, calibration: nil)

    /// Each seat has its own response and an impulse response with an arrival, so every design kind is possible.
    private static func analysis(_ rate: Double, seat: Int, at date: TimeInterval) -> RoomCorrectionMeasurementAnalysis {
        let top = min(20_000, rate * 0.45)
        let frequencies = (0..<256).map { 20 * pow(top / 20, Double($0) / 255) }
        func channel(_ shift: Double) -> RoomCorrectionChannelMeasurement {
            var impulse = [Float](repeating: 0, count: Int(0.2 * rate))
            let arrival = Int(0.004 * rate) + seat * Int(0.0002 * rate)
            impulse[arrival] = 1
            impulse[arrival + Int(0.001 * rate)] = 0.4
            return RoomCorrectionChannelMeasurement(
                capturedAt: Date(timeIntervalSince1970: date), rawCapture: [0, Float(seat) * 0.01 + 0.2],
                impulseResponse: impulse,
                transferFunction: RoomCorrectionFrequencyResponse(
                    frequenciesHz: frequencies,
                    magnitudeDB: frequencies.map { 4 * sin(log2($0 / 20) * 1.7 + Double(seat) * 1.3 + shift) },
                    phaseRadians: frequencies.map { _ in 0 }),
                quality: RoomCorrectionMeasurementQuality(
                    clipped: false, playbackPeakDBFS: -18, capturePeakDBFS: -12, estimatedNoiseFloorDBFS: -70,
                    estimatedSNRDB: 60, sweepComplete: true, directArrivalSeconds: Double(arrival) / rate,
                    usableLowHz: frequencies.first, usableHighHz: frequencies.last, warnings: []))
        }
        return RoomCorrectionMeasurementAnalysis(sampleRate: rate, left: channel(0), right: channel(0.4))
    }

    private static func measure(_ projects: RoomCorrectionProjectController, rate: Double, count: Int) throws -> [UUID] {
        let ids = try (0..<count).map { seat in
            try projects.retainMeasurement(
                analysis(rate, seat: seat, at: Double(seat + 1)), sweep: sweep(rate), microphone: microphone,
                name: "Seat \(seat + 1)")
        }
        try projects.setTarget(RoomCorrectionBuiltInTarget.flat.curve)
        return ids
    }

    private func makeRig(rate: Double = 48_000, seats: Int = 2) throws -> Rig {
        let root = try newRoot()
        let engine = AudioIOEngine(deviceCatalog: OutputCatalogFixture())
        let profiles = ProductProfileController(engine: engine, storageURL: root.appendingPathComponent("profiles-v1.json"))
        let projects = RoomCorrectionProjectController(
            profiles: profiles, store: RoomCorrectionProjectStore(rootDirectory: root.appendingPathComponent("Rooms")))
        projects.seatPresetsEnabled = true
        projects.everydayEnabled = true
        var rig = Rig(root: root, engine: engine, profiles: profiles, projects: projects, parameters: Self.parameters(rate))
        rig.seats = try Self.measure(projects, rate: rate, count: seats)
        return rig
    }

    /// "Just me" (seat 1 only) and "Whole sofa" (both, 1 and 0.5).
    private func makePresets(_ rig: Rig) async throws -> (me: RoomCorrectionSeatPreset, sofa: RoomCorrectionSeatPreset) {
        try rig.weights([1, 0])
        let me = try await rig.projects.saveSeatPreset(name: "Just me", kind: .levelOnly, parameters: rig.parameters)
        try rig.weights([1, 0.5])
        let sofa = try await rig.projects.saveSeatPreset(name: " Whole sofa ", kind: .levelOnly, parameters: rig.parameters)
        return (me, sofa)
    }

    private func current(_ preset: RoomCorrectionSeatPreset, _ rig: Rig) throws -> RoomCorrectionSeatPreset {
        try XCTUnwrap(rig.projects.seatPresets.first { $0.id == preset.id })
    }

    private func assertThrows(
        line: UInt = #line, _ body: () async throws -> Void, _ check: (Error) -> Void = { _ in }
    ) async {
        do { try await body(); XCTFail("expected an error", line: line) } catch { check(error) }
    }

    /// The same system, files and engine with a page controller that has only just loaded the project.
    private func opened(_ rig: Rig) -> Rig {
        let projects = RoomCorrectionProjectController(profiles: rig.profiles, store: rig.projects.store)
        projects.seatPresetsEnabled = true
        projects.everydayEnabled = true
        projects.prepareForUse()
        return Rig(root: rig.root, engine: rig.engine, profiles: rig.profiles, projects: projects,
                   parameters: rig.parameters, seats: rig.seats)
    }

    private func untilBusy(_ rig: Rig, line: UInt = #line) async {
        for _ in 0..<10_000 where !rig.projects.seatPresetInProgress { await Task.yield() }
        XCTAssertTrue(rig.projects.seatPresetInProgress, "it never waited", line: line)
    }

    private func assertOutOfDate(_ preset: RoomCorrectionSeatPreset, _ rig: Rig, says text: String, line: UInt = #line) async throws {
        let live = try current(preset, rig)
        XCTAssertTrue(rig.projects.seatPresetReasons(live).contains { $0.contains(text) },
                      "\(rig.projects.seatPresetReasons(live))", line: line)
        let playing = rig.playing, summary = rig.summary
        await assertThrows(line: line, { try await rig.projects.useSeatPreset(id: preset.id) }) {
            guard case .outOfDate(_, let reasons)? = $0 as? RoomCorrectionSeatPresetError else { return XCTFail("\($0)", line: line) }
            XCTAssertTrue(reasons.contains { $0.contains(text) }, "\(reasons)", line: line)
        }
        XCTAssertEqual(rig.playing, playing, "nothing was played", line: line)
        XCTAssertEqual(rig.summary, summary, line: line)
    }

    // MARK: Design once, switch without designing

    func testEachPresetIsDesignedOnceAndASwitchPublishesItsStoredDesignUnchangedAtEveryRate() async throws {
        for rate in Self.rates {
            let label = "\(rate) Hz"
            let rig = try makeRig(rate: rate)
            try rig.weights([1, 0])
            let plain = try await rig.projects.generateDesignOffMain(parameters: rig.parameters)
            let (me, sofa) = try await makePresets(rig)
            XCTAssertEqual(sofa.name, "Whole sofa", label)
            XCTAssertNil(rig.playing?.filter, "saving plays nothing, \(label)")
            let mine = try XCTUnwrap(rig.design(me)), whole = try XCTUnwrap(rig.design(sofa))
            XCTAssertEqual(mine.filter.leftTaps, plain.filter.leftTaps, "the page's own design, \(label)")
            XCTAssertEqual(mine.sampleRate, rate, label)
            XCTAssertNotEqual(mine.filter.leftTaps, whole.filter.leftTaps, label)
            XCTAssertEqual(mine.sourcePositions?.map(\.id), [rig.seats[0]], label)
            XCTAssertEqual(whole.sourcePositions?.map(\.weight), [1, 0.5], label)

            let designs = rig.projects.designs
            for (preset, design) in [(me, mine), (sofa, whole), (me, mine)] {
                try await rig.projects.useSeatPreset(id: preset.id)
                XCTAssertEqual(rig.playing, RoomCorrectionConfiguration(enabled: true, filter: try design.deploymentFilter()), label)
                XCTAssertEqual(rig.engine.roomCorrectionConfiguration, rig.playing, label)
                XCTAssertEqual(rig.summary?.activeDesignID, design.id, label)
                XCTAssertEqual(rig.summary?.seatPresetID, preset.id, label)
                XCTAssertEqual(rig.summary?.seatPresetName, preset.name, label)
                XCTAssertEqual(rig.projects.seatPresetStatus(preset), .playing, label)
                XCTAssertEqual(rig.projects.designs, designs, "a switch designs nothing, \(label)")
                XCTAssertEqual(rig.projects.positions.map(\.included), preset.id == me.id ? [true, false] : [true, true], label)
            }
            XCTAssertEqual(rig.projects.seatPresetStatus(sofa), .idle, label)
        }
    }

    func testALevelAndTimingPresetPlaysItsStoredLanes() async throws {
        let rig = try makeRig(seats: 3)
        rig.projects.pageTimingEnabled = true
        let cache = RoomCorrectionRateCache()
        rig.projects.laneEnvironment = {
            RoomCorrectionPageLaneEnvironment(
                frontLeftLane: 0, frontRightLane: 1, programLaneCount: 2, subwooferCount: 0, sampleRates: [48_000],
                plan: { design, rate in try cache.plan(for: design, sampleRate: rate) })
        }
        let timed = try await rig.projects.saveSeatPreset(name: "Timed", kind: .levelAndTiming, parameters: rig.parameters)
        let level = try await rig.projects.saveSeatPreset(name: "Level", kind: .levelOnly, parameters: rig.parameters)
        XCTAssertEqual(rig.design(timed)?.kind, .levelAndTiming, rig.projects.laneDesignNotice ?? "")
        try await rig.projects.useSeatPreset(id: timed.id)
        XCTAssertEqual(rig.playing?.lanes, rig.design(timed)?.laneInstall)
        try await rig.projects.useSeatPreset(id: level.id)
        XCTAssertNil(rig.playing?.lanes)
        try await rig.projects.useSeatPreset(id: timed.id)
        XCTAssertEqual(rig.playing?.lanes, rig.design(timed)?.laneInstall)
        XCTAssertEqual(rig.projects.seatPresetStatus(timed), .playing)
    }

    func testTheDesignAndTheSwitchKeepTheMainThreadFree() async throws {
        let rig = try makeRig()
        let (me, _) = try await makePresets(rig)
        let probe = MainThreadStallProbe()
        probe.start()
        _ = try await rig.projects.redesignSeatPreset(id: me.id)
        try await rig.projects.useSeatPreset(id: me.id)
        probe.stop()
        XCTAssertNil(probe.failure("redesign and switch"))
    }

    func testALevelAndTimingSwitchChecksItsLanesOffTheMainThread() async throws {
        let rig = try makeRig(seats: 3)
        let calls = PlanCalls()
        func environment(_ cache: RoomCorrectionRateCache) -> () -> RoomCorrectionPageLaneEnvironment? {
            { RoomCorrectionPageLaneEnvironment(
                frontLeftLane: 0, frontRightLane: 1, programLaneCount: 2, subwooferCount: 0, sampleRates: Self.rates,
                plan: { design, rate in
                    calls.note()
                    return try cache.plan(for: design, sampleRate: rate)
                }) }
        }
        rig.projects.pageTimingEnabled = true
        rig.projects.laneEnvironment = environment(RoomCorrectionRateCache())
        let timed = try await rig.projects.saveSeatPreset(name: "Timed", kind: .levelAndTiming, parameters: rig.parameters)
        XCTAssertEqual(rig.design(timed)?.kind, .levelAndTiming, rig.projects.laneDesignNotice ?? "")
        // As after a relaunch: nothing is planned yet.
        rig.projects.laneEnvironment = environment(RoomCorrectionRateCache())
        calls.reset()
        try await rig.projects.useSeatPreset(id: timed.id)
        XCTAssertEqual(rig.projects.seatPresetStatus(timed), .playing)
        XCTAssertEqual(calls.firstPassOffMain(Self.rates.count), true, "every rate is planned off the main thread first")
    }

    private final class PlanCalls: @unchecked Sendable {
        private let lock = NSLock()
        private var onMain: [Bool] = []
        func note() { lock.withLock { onMain.append(Thread.isMainThread) } }
        func reset() { lock.withLock { onMain = [] } }
        func firstPassOffMain(_ count: Int) -> Bool {
            lock.withLock { onMain.count >= count && !onMain.prefix(count).contains(true) }
        }
    }

    // MARK: Names

    func testNamesRenameAndDelete() async throws {
        let rig = try makeRig()
        let (me, sofa) = try await makePresets(rig)
        await assertThrows({ _ = try await rig.projects.saveSeatPreset(name: "  ", kind: .levelOnly, parameters: rig.parameters) }) {
            XCTAssertEqual($0 as? RoomCorrectionSeatPresetError, .emptyName)
        }
        await assertThrows({ _ = try await rig.projects.saveSeatPreset(name: "just ME", kind: .levelOnly, parameters: rig.parameters) }) {
            XCTAssertEqual($0 as? RoomCorrectionSeatPresetError, .nameInUse("Just me"))
        }
        XCTAssertThrowsError(try rig.projects.renameSeatPreset(id: me.id, to: sofa.name))
        try await rig.projects.useSeatPreset(id: me.id)
        let playing = rig.playing
        try rig.projects.renameSeatPreset(id: me.id, to: "My chair")
        XCTAssertEqual(rig.summary?.seatPresetName, "My chair", "the Dashboard follows the rename")
        XCTAssertEqual(rig.projects.seatPresetStatus(me), .playing)
        try rig.projects.deleteSeatPreset(id: me.id)
        XCTAssertEqual(rig.projects.seatPresets.map(\.id), [sofa.id])
        XCTAssertEqual(rig.playing, playing, "deleting the playing preset keeps its correction playing")
        XCTAssertNil(rig.summary?.seatPresetID)
        XCTAssertNil(rig.summary?.seatPresetName)
        XCTAssertNotNil(rig.design(me), "its design stays in the list")
        try rig.weights([0, 0])
        await assertThrows({ _ = try await rig.projects.saveSeatPreset(name: "Nobody", kind: .levelOnly, parameters: rig.parameters) }) {
            XCTAssertEqual($0 as? RoomCorrectionSeatPresetError, .noWeightedSeat)
        }
    }

    // MARK: Out of date

    func testAMeasurementOrDesignChangeMarksThePresetAndARedesignClearsIt() async throws {
        let rig = try makeRig()
        let (me, sofa) = try await makePresets(rig)
        try await rig.projects.useSeatPreset(id: sofa.id)
        let playing = rig.playing

        let added = try rig.projects.retainMeasurement(
            Self.analysis(48_000, seat: 2, at: 9), sweep: Self.sweep(48_000), microphone: Self.microphone, name: "Seat 3")
        try await assertOutOfDate(me, rig, says: "A position was added.")
        let redesigned = try await rig.projects.redesignSeatPreset(id: me.id)
        XCTAssertEqual(rig.projects.seatPresetReasons(redesigned), [])
        XCTAssertEqual(redesigned.seats.first { $0.id == added }?.included, false, "a new position is left out")
        XCTAssertEqual(rig.design(redesigned)?.sourcePositions?.map(\.id), [rig.seats[0]])
        XCTAssertEqual(rig.playing, playing, "a redesign plays nothing")

        try rig.projects.deleteDesign(id: try XCTUnwrap(redesigned.designID))
        try await assertOutOfDate(me, rig, says: "Its design was deleted.")
        try await assertOutOfDate(sofa, rig, says: "A position was added.")

        // The playing preset, redesigned: what plays is the earlier design until it is played again.
        let sofaAgain = try await rig.projects.redesignSeatPreset(id: sofa.id)
        XCTAssertEqual(rig.projects.seatPresetStatus(sofaAgain), .playingEarlierDesign)
        XCTAssertEqual(rig.playing, playing)
        try await rig.projects.useSeatPreset(id: sofa.id)
        XCTAssertEqual(rig.projects.seatPresetStatus(sofaAgain), .playing)

        // Measured again: same position, another capture.
        var project = try XCTUnwrap(rig.projects.project)
        project.measurements[0].left.capturedAt = Date(timeIntervalSince1970: 99)
        try rig.projects.persistAndPublish(project)
        try await assertOutOfDate(sofa, rig, says: "A position was measured again.")
    }

    func testASystemChangeMarksThePresetAndATargetChangeIsOnlyANote() async throws {
        let rig = try makeRig()
        let (me, sofa) = try await makePresets(rig)
        try await rig.projects.useSeatPreset(id: sofa.id)
        XCTAssertNil(rig.projects.seatPresetTargetNote(me))
        try rig.projects.setTarget(RoomCorrectionBuiltInTarget.allCases.first { $0 != .flat }!.curve)
        XCTAssertNotNil(rig.projects.seatPresetTargetNote(me))
        XCTAssertEqual(rig.projects.seatPresetReasons(me), [], "it keeps the target it was made with")
        try await rig.projects.useSeatPreset(id: me.id)

        var bass = rig.engine.bassManagementConfiguration
        let original = bass
        bass.frequencyHz += 20
        try rig.profiles.replaceSelectedSystemBassManagement(bass)
        XCTAssertFalse(rig.projects.seatPresetReasons(sofa).isEmpty, "another crossover")
        try await assertOutOfDate(sofa, rig, says: "The crossover changed.")
        try rig.profiles.replaceSelectedSystemBassManagement(original)
        XCTAssertEqual(rig.projects.seatPresetReasons(sofa), [], "put back, it fits again")
    }

    // MARK: Refused and failed switches

    func testAPlaybackSystemChangeDuringASwitchOrDesignWritesNothing() async throws {
        let rig = try makeRig()
        let (me, sofa) = try await makePresets(rig)
        try await rig.projects.useSeatPreset(id: sofa.id)
        let home = try XCTUnwrap(rig.profiles.selectedSystemProfileID)
        let other = rig.profiles.saveCurrentSystemProfile(named: "Other")
        try rig.profiles.replaceSelectedSystemRoomCorrection(RoomCorrectionConfiguration(), calibrationSummary: nil)
        XCTAssertEqual(rig.profiles.selectSystemProfile(home), .applied)
        let before = rig.playing, weights = rig.projects.positions.map(\.weight)

        for work in [{ try await $0.useSeatPreset(id: me.id) }, { _ = try await $0.redesignSeatPreset(id: me.id) }]
            as [@MainActor (RoomCorrectionProjectController) async throws -> Void] {
            // Just opened, so nothing is verified yet and the switch has to wait for it.
            let rig = opened(rig)
            let task = Task { @MainActor in try await work(rig.projects) }
            await untilBusy(rig)
            XCTAssertEqual(rig.profiles.selectSystemProfile(other), .applied)
            rig.projects.prepareForUse()   // the page now shows the other system
            await assertThrows({ try await task.value })
            XCTAssertNil(rig.playing?.filter, "the other system got nothing")
            XCTAssertNil(rig.summary)
            XCTAssertEqual(rig.engine.roomCorrectionConfiguration.enabled, false)
            XCTAssertEqual(rig.profiles.selectSystemProfile(home), .applied)
            XCTAssertEqual(rig.playing, before, "and the first keeps what it played")
            let after = opened(rig)
            XCTAssertEqual(try current(me, after).designID, me.designID)
            XCTAssertEqual(after.projects.positions.map(\.weight), weights, "its file still has what it had")
            XCTAssertEqual(after.projects.positions.map(\.included), [true, true])
            XCTAssertEqual(after.projects.project?.selectedDesignID, sofa.designID)
            XCTAssertEqual(after.projects.designs.count, 2)
        }

        // There and back again is a change too: the switch was for the earlier visit.
        let again = opened(rig)
        let task = Task { @MainActor in try await again.projects.useSeatPreset(id: me.id) }
        await untilBusy(again)
        _ = await rig.profiles.selectSystemProfileOffMain(other)
        _ = await rig.profiles.selectSystemProfileOffMain(home)
        _ = try? await task.value
        XCTAssertTrue(rig.playing == before || rig.summary?.seatPresetID == me.id, "either whole outcome, never a mix")
    }

    func testASecondActionWhileOneRunsIsRefused() async throws {
        let rig = try makeRig()
        let (me, sofa) = try await makePresets(rig)
        let task = Task { @MainActor in try await rig.projects.redesignSeatPreset(id: me.id) }
        await untilBusy(rig)
        await assertThrows({ try await rig.projects.useSeatPreset(id: sofa.id) }) {
            XCTAssertEqual($0 as? RoomCorrectionSeatPresetError, .busy)
        }
        XCTAssertThrowsError(try rig.projects.deleteSeatPreset(id: sofa.id))
        _ = try await task.value
        XCTAssertFalse(rig.projects.isSeatPresetBusy)
    }

    func testAFailedSwitchKeepsTheEarlierCorrectionAndThePage() async throws {
        let rig = try makeRig()
        let (me, sofa) = try await makePresets(rig)
        try await rig.projects.useSeatPreset(id: sofa.id)
        let playing = rig.playing, summary = rig.summary, seats = rig.projects.positions.map(\.included)
        // The profile file cannot be written, so the deploy fails after the engine accepted the filter.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: rig.root.path)
        await assertThrows({ try await rig.projects.useSeatPreset(id: me.id) })
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: rig.root.path)
        XCTAssertEqual(rig.playing, playing)
        XCTAssertEqual(rig.engine.roomCorrectionConfiguration, playing)
        XCTAssertEqual(rig.summary, summary)
        XCTAssertEqual(rig.projects.positions.map(\.included), seats, "the page shows what plays")
        XCTAssertEqual(rig.projects.seatPresetStatus(sofa), .playing)
        try await rig.projects.useSeatPreset(id: me.id)
        XCTAssertEqual(rig.projects.seatPresetStatus(me), .playing)
    }

    // MARK: Strength and rate

    func testAStrengthChangeMovesThePlayingPresetAndMarksTheOthers() async throws {
        let rig = try makeRig()
        let (me, sofa) = try await makePresets(rig)
        try await rig.projects.useSeatPreset(id: me.id)
        try rig.weights([1, 0.7])   // edited since: must not reach what plays
        try await rig.projects.setCorrectionStrength(0.5)
        let moved = try current(me, rig)
        XCTAssertNotEqual(moved.designID, me.designID)
        XCTAssertEqual(rig.projects.seatPresetStatus(moved), .playing)
        XCTAssertEqual(rig.design(moved)?.sourcePositions?.map(\.id), [rig.seats[0]], "the preset's weights, not the page's")
        XCTAssertEqual(rig.projects.seatPresetReasons(moved), [])
        try await assertOutOfDate(sofa, rig, says: "strength")
        let again = try await rig.projects.redesignSeatPreset(id: sofa.id)
        XCTAssertEqual(rig.design(again)?.parameters.strength, 0.5)
        try await rig.projects.useSeatPreset(id: sofa.id)
    }

    func testARateChangeUsesThePlayingPresetsOwnWeights() async throws {
        let rig = try makeRig()
        let (me, _) = try await makePresets(rig)
        try await rig.projects.useSeatPreset(id: me.id)
        let deployed = try XCTUnwrap(rig.playing?.filter)
        let expected = try XCTUnwrap(rig.projects.rateAdaptedDeploymentFilter(matching: deployed, sampleRate: 96_000))
        try rig.weights([0.2, 1])
        let adapted = try XCTUnwrap(rig.projects.rateAdaptedDeploymentFilter(matching: deployed, sampleRate: 96_000))
        XCTAssertEqual(adapted.leftTaps, expected.leftTaps, "the page's weights do not reach the playing preset")
        XCTAssertEqual(adapted.rightTaps, expected.rightTaps)
    }

    /// The engine asks for the output rate's filter while a switch installs the preset, before its summary is stored.
    func testASwitchPlaysWhenTheOutputRunsAtAnotherRateThanTheDesigns() async throws {
        let rig = try makeRig()
        let (me, sofa) = try await makePresets(rig)
        var asked: [RoomCorrectionFilter?] = []
        for preset in [me, sofa] {
            let filter = try XCTUnwrap(rig.design(preset)).deploymentFilter()
            asked.append(rig.projects.rateAdaptedDeploymentFilter(matching: filter, sampleRate: 96_000))
        }
        XCTAssertNotNil(asked[0], "nothing was playing yet")
        XCTAssertNotNil(asked[1])
        XCTAssertNotEqual(asked[0]?.leftTaps, asked[1]?.leftTaps)
        try await rig.projects.useSeatPreset(id: me.id)
        let whole = try XCTUnwrap(rig.design(sofa)).deploymentFilter()
        XCTAssertEqual(rig.projects.rateAdaptedDeploymentFilter(matching: whole, sampleRate: 96_000)?.leftTaps, asked[1]?.leftTaps)
    }

    func testAStrengthChangeDoesNotReachAnotherPlaybackSystem() async throws {
        let rig = try makeRig()
        let (me, _) = try await makePresets(rig)
        try await rig.projects.useSeatPreset(id: me.id)
        let home = try XCTUnwrap(rig.profiles.selectedSystemProfileID)
        let other = rig.profiles.saveCurrentSystemProfile(named: "Other")
        try rig.profiles.replaceSelectedSystemRoomCorrection(RoomCorrectionConfiguration(), calibrationSummary: nil)
        XCTAssertEqual(rig.profiles.selectSystemProfile(home), .applied)
        let before = rig.playing
        let task = Task { @MainActor in try await rig.projects.setCorrectionStrength(0.5) }
        for _ in 0..<10_000 where !rig.projects.isDesigning { await Task.yield() }
        XCTAssertTrue(rig.projects.isDesigning)
        XCTAssertEqual(rig.profiles.selectSystemProfile(other), .applied)
        await assertThrows({ try await task.value })
        XCTAssertNil(rig.playing?.filter)
        XCTAssertNil(rig.engine.roomCorrectionConfiguration.filter)
        XCTAssertEqual(rig.profiles.selectSystemProfile(home), .applied)
        XCTAssertEqual(rig.playing, before)
        XCTAssertEqual(try current(me, rig).designID, me.designID)
    }

    private func untilDesigning(_ rig: Rig, line: UInt = #line) async {
        for _ in 0..<10_000 where !rig.projects.isDesigning { await Task.yield() }
        XCTAssertTrue(rig.projects.isDesigning, "it never designed", line: line)
    }

    /// With the flag off a strength change checks nothing new: choosing the same system again, or leaving it and coming
    /// back, while it designs still installs the design, as before seat presets.
    func testWithPresetsOffAStrengthChangeSurvivesASystemReselection() async throws {
        let rig = try makeRig()
        rig.projects.seatPresetsEnabled = false
        _ = try await rig.projects.generateDesignOffMain(parameters: rig.parameters)
        try await rig.projects.deploySelectedDesignOffMain()
        let home = try XCTUnwrap(rig.profiles.selectedSystemProfileID)
        let other = rig.profiles.saveCurrentSystemProfile(named: "Other")
        XCTAssertEqual(rig.profiles.selectSystemProfile(home), .applied)
        for (strength, visits) in [(0.5, [home]), (0.7, [other, home])] {
            let before = rig.playing, revision = rig.profiles.systemSwitchRevision
            let task = Task { @MainActor in try await rig.projects.setCorrectionStrength(strength) }
            await untilDesigning(rig)
            for id in visits { _ = await rig.profiles.selectSystemProfileOffMain(id) }
            XCTAssertNotEqual(rig.profiles.systemSwitchRevision, revision, "it counted as a switch")
            try await task.value
            XCTAssertNotEqual(rig.playing, before)
            XCTAssertEqual(rig.projects.installedDesign?.parameters.strength, strength)
            XCTAssertEqual(rig.engine.roomCorrectionConfiguration.filter, rig.playing?.filter)
        }
    }

    /// Each of three quick changes waits for the one before, and the last one ends with the preset on what plays.
    func testOverlappingStrengthChangesKeepThePlayingPreset() async throws {
        let rig = try makeRig()
        let (me, sofa) = try await makePresets(rig)
        try await rig.projects.useSeatPreset(id: me.id)
        let count = rig.projects.designs.count
        let first = Task { @MainActor in try await rig.projects.setCorrectionStrength(0.5) }
        await untilDesigning(rig)
        let second = Task { @MainActor in try await rig.projects.setCorrectionStrength(0.6) }
        let third = Task { @MainActor in try await rig.projects.setCorrectionStrength(0.7) }
        for _ in 0..<10_000 where rig.projects.strengthWaiters.count < 2 { await Task.yield() }
        XCTAssertEqual(rig.projects.strengthWaiters.count, 2, "both wait for the first")
        try await first.value
        try await second.value
        try await third.value
        XCTAssertFalse(rig.projects.strengthChangeRunning)
        XCTAssertTrue(rig.projects.strengthWaiters.isEmpty)
        let moved = try current(me, rig)
        XCTAssertEqual(rig.projects.seatPresetStatus(moved), .playing)
        XCTAssertEqual(rig.summary?.seatPresetID, me.id)
        XCTAssertEqual(rig.design(moved)?.parameters.strength, 0.7)
        XCTAssertEqual(rig.projects.seatPresetReasons(moved), [])
        XCTAssertEqual(try current(sofa, rig).designID, sofa.designID)
        XCTAssertEqual(rig.projects.designs.count, count, "no design is left behind")
    }

    /// Another Playback System chosen while a change waits: that one gets nothing, and later changes are not held up.
    func testAWaitingStrengthChangeDoesNotReachAnotherPlaybackSystem() async throws {
        let rig = try makeRig()
        let (me, _) = try await makePresets(rig)
        try await rig.projects.useSeatPreset(id: me.id)
        let home = try XCTUnwrap(rig.profiles.selectedSystemProfileID)
        let other = rig.profiles.saveCurrentSystemProfile(named: "Other")
        try rig.profiles.replaceSelectedSystemRoomCorrection(RoomCorrectionConfiguration(), calibrationSummary: nil)
        XCTAssertEqual(rig.profiles.selectSystemProfile(home), .applied)
        let before = rig.playing
        let first = Task { @MainActor in try await rig.projects.setCorrectionStrength(0.5) }
        await untilDesigning(rig)
        let second = Task { @MainActor in try await rig.projects.setCorrectionStrength(0.7) }
        for _ in 0..<10_000 where rig.projects.strengthWaiters.isEmpty { await Task.yield() }
        XCTAssertEqual(rig.profiles.selectSystemProfile(other), .applied)
        try? await first.value
        await assertThrows({ try await second.value }) { XCTAssertTrue($0 is DesignedSystemChangedError, "\($0)") }
        XCTAssertNil(rig.playing?.filter)
        XCTAssertEqual(rig.profiles.selectSystemProfile(home), .applied)
        XCTAssertEqual(rig.playing, before)
        try await rig.projects.setCorrectionStrength(0.4)
        XCTAssertEqual(rig.design(try current(me, rig))?.parameters.strength, 0.4)
    }

    /// What a failed strength change does after moving the preset: a rename made in between stays.
    func testARenameDuringAFailingStrengthChangeStays() async throws {
        let rig = try makeRig()
        let (me, _) = try await makePresets(rig)
        try await rig.projects.useSeatPreset(id: me.id)
        let playing = rig.playing, old = try XCTUnwrap(rig.design(me))
        let made = try await rig.projects.generateKindDesign(kind: old.effectiveKind, parameters: old.parameters, name: old.name)
        let own = try await rig.projects.generateKindDesign(kind: old.effectiveKind, parameters: old.parameters, name: old.name)
        let previous = try XCTUnwrap(rig.projects.moveSeatPreset(from: old, to: own))
        XCTAssertEqual(try current(me, rig).designID, own.id)
        try rig.projects.renameSeatPreset(id: me.id, to: "Armchair")
        rig.projects.putBackSeatPreset(previous, from: made)
        XCTAssertEqual(try current(me, rig).designID, own.id, "another change's design is not touched")
        rig.projects.putBackSeatPreset(previous, from: own)
        let kept = try current(me, rig)
        XCTAssertEqual(kept.name, "Armchair")
        XCTAssertEqual(kept.designID, me.designID)
        XCTAssertEqual(rig.playing, playing)
        XCTAssertEqual(rig.projects.seatPresetStatus(kept), .playing)
    }

    /// The same through the action: the deploy fails, and the preset stays with what plays.
    func testAFailedStrengthChangePutsThePresetBack() async throws {
        let rig = try makeRig()
        let (me, _) = try await makePresets(rig)
        try await rig.projects.useSeatPreset(id: me.id)
        let playing = rig.playing
        let task = Task { @MainActor in try await rig.projects.setCorrectionStrength(0.5) }
        await untilDesigning(rig)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: rig.root.path)
        await assertThrows({ try await task.value })
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: rig.root.path)
        XCTAssertEqual(try current(me, rig).designID, me.designID)
        XCTAssertEqual(rig.playing, playing)
        XCTAssertEqual(rig.engine.roomCorrectionConfiguration.filter, playing?.filter)
        XCTAssertEqual(rig.projects.seatPresetStatus(try current(me, rig)), .playing)
    }

    // MARK: Strength changes while one is verified, and strength 0 (G10, G11)

    /// Holds the verification of a strength change, as a long filter does in the app.
    private final class VerificationGate: @unchecked Sendable {
        private let lock = NSLock()
        private let release = DispatchSemaphore(value: 0)
        private var holds = 0, entered = 0

        var held: Int { lock.withLock { entered } }
        func holdNext(_ count: Int = 1) { lock.withLock { holds += count } }
        func open(_ count: Int = 1) { for _ in 0..<count { release.signal() } }
        func pass() {
            let waits = lock.withLock { () -> Bool in
                guard holds > 0 else { return false }
                holds -= 1
                entered += 1
                return true
            }
            if waits { release.wait() }
        }
    }

    /// A rig that plays "Just me", in which a strength change waits for its verification as in production: the stored
    /// design carries the measurement context, so the report made with the design does not answer for it.
    private func makeGatedRig() async throws -> (Rig, RoomCorrectionSeatPreset, VerificationGate) {
        let rig = try makeRig()
        let profiles = rig.profiles
        rig.projects.measurementContextProvider = { MeasurementContext(stamp: profiles.currentCalibrationStamp()) }
        let gate = VerificationGate()
        rig.projects.verifyDesign = {
            if $0.parameters.strength == 0.5 { gate.pass() }  // the change under test, never the page's own check
            return try RoomCorrectionDesignPredictionVerifier().verify(design: $0, positions: $1)
        }
        let (me, _) = try await makePresets(rig)
        try await rig.projects.useSeatPreset(id: me.id)
        return (rig, me, gate)
    }

    private func until(_ what: String, line: UInt = #line, _ done: () -> Bool) async throws {
        for _ in 0..<2_000 where !done() { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(done(), what, line: line)
    }

    func testAStrengthChangeThatStartsWhileAnotherIsVerifiedKeepsThePlayingPreset() async throws {
        let (rig, me, gate) = try await makeGatedRig()
        let count = rig.projects.designs.count, before = rig.playing
        gate.holdNext()
        let first = Task { @MainActor in try await rig.projects.setCorrectionStrength(0.5) }
        try await until("the first is verified") { gate.held == 1 }
        XCTAssertEqual(try current(me, rig).designID, me.designID, "the preset moves only with what plays")
        let second = Task { @MainActor in try await rig.projects.setCorrectionStrength(0.7) }
        try await until("the second waits") { rig.projects.strengthWaiters.count == 1 }
        XCTAssertEqual(rig.playing, before)
        gate.open()
        try await first.value
        try await second.value
        let moved = try current(me, rig)
        XCTAssertEqual(rig.projects.seatPresetStatus(moved), .playing)
        XCTAssertEqual(rig.summary?.seatPresetID, me.id)
        XCTAssertEqual(rig.design(moved)?.parameters.strength, 0.7)
        XCTAssertEqual(rig.engine.roomCorrectionConfiguration.filter, try rig.design(moved)?.deploymentFilter())
        XCTAssertEqual(rig.projects.seatPresetReasons(moved), [])
        XCTAssertEqual(rig.projects.designs.count, count, "no design is left behind")
    }

    /// Another Playback System chosen while the change is verified, with and without the page following it to that
    /// system's project: nothing is written there, and no design is left in the first one's file.
    func testAPlaybackSystemChangeWhileAStrengthChangeIsVerifiedWritesNothing() async throws {
        for pageFollows in [false, true] {
            let (rig, me, gate) = try await makeGatedRig()
            let home = try XCTUnwrap(rig.profiles.selectedSystemProfileID)
            let other = rig.profiles.saveCurrentSystemProfile(named: "Other")
            try rig.profiles.replaceSelectedSystemRoomCorrection(RoomCorrectionConfiguration(), calibrationSummary: nil)
            XCTAssertEqual(rig.profiles.selectSystemProfile(home), .applied)
            let project = try XCTUnwrap(rig.projects.project), before = rig.playing
            gate.holdNext()
            let task = Task { @MainActor in try await rig.projects.setCorrectionStrength(0.5) }
            try await until("verified") { gate.held == 1 }
            XCTAssertEqual(rig.profiles.selectSystemProfile(other), .applied)
            if pageFollows {
                rig.projects.prepareForUse()
                XCTAssertNotEqual(rig.projects.project?.id, project.id)
            }
            gate.open()
            await assertThrows({ try await task.value }) { XCTAssertTrue($0 is DesignedSystemChangedError, "\($0)") }
            XCTAssertNil(rig.playing?.filter)
            XCTAssertNil(rig.engine.roomCorrectionConfiguration.filter)
            let stored = try rig.projects.store.load(project.id)
            XCTAssertEqual(stored.designs.map(\.id), project.designs.map(\.id), "page follows: \(pageFollows)")
            XCTAssertEqual(stored.seatPresets?.first { $0.id == me.id }?.designID, me.designID)
            XCTAssertEqual(rig.profiles.selectSystemProfile(home), .applied)
            XCTAssertEqual(rig.playing, before)
        }
    }

    func testStrengthZeroParksAtOnceAndTheLateDesignDoesNotBringTheCorrectionBack() async throws {
        for verifying in [false, true] {
            let label = verifying ? "verifying" : "designing"
            let (rig, me, gate) = try await makeGatedRig()
            let count = rig.projects.designs.count
            if verifying { gate.holdNext() }
            let raise = Task { @MainActor in try await rig.projects.setCorrectionStrength(0.5) }
            if verifying { try await until("held") { gate.held == 1 } } else { await untilDesigning(rig) }
            // Returns while the other change is still running.
            try await rig.projects.setCorrectionStrength(0)
            XCTAssertTrue(rig.projects.strengthChangeRunning, label)
            XCTAssertFalse(rig.engine.roomCorrectionConfiguration.enabled, label)
            XCTAssertEqual(rig.playing?.enabled, false, label)
            if verifying { gate.open() }
            try await raise.value
            XCTAssertFalse(rig.engine.roomCorrectionConfiguration.enabled, label)
            XCTAssertEqual(rig.playing?.enabled, false, label)
            XCTAssertEqual(rig.projects.correctionStrength, 0, label)
            XCTAssertEqual(try current(me, rig).designID, me.designID, label)
            XCTAssertEqual(rig.projects.designs.count, count, "no design is left behind, \(label)")
            XCTAssertFalse(rig.projects.strengthChangeRunning, label)

            // Raised, and raised again while the first raise is designing: on again, with the preset on what plays.
            let first = Task { @MainActor in try await rig.projects.setCorrectionStrength(0.3) }
            await untilDesigning(rig)
            try await rig.projects.setCorrectionStrength(0.6)
            try await first.value
            let moved = try current(me, rig)
            XCTAssertTrue(rig.engine.roomCorrectionConfiguration.enabled, label)
            XCTAssertEqual(rig.projects.seatPresetStatus(moved), .playing, label)
            XCTAssertEqual(rig.design(moved)?.parameters.strength, 0.6, label)
            XCTAssertNil(rig.projects.strengthResume, label)
        }
    }

    /// The user's own Off switch, while a change is verified, stays off too.
    func testACorrectionSwitchedOffDuringAStrengthChangeStaysOff() async throws {
        let (rig, me, gate) = try await makeGatedRig()
        gate.holdNext()
        let task = Task { @MainActor in try await rig.projects.setCorrectionStrength(0.5) }
        try await until("held") { gate.held == 1 }
        try rig.profiles.setSelectedSystemRoomCorrectionEnabled(false)
        gate.open()
        try await task.value
        XCTAssertFalse(rig.engine.roomCorrectionConfiguration.enabled)
        XCTAssertEqual(try current(me, rig).designID, me.designID)
        XCTAssertNil(rig.projects.strengthResume)
        XCTAssertEqual(rig.projects.selectedDesign?.id, me.designID, "the installed design is selected again")
    }

    /// Off also wins over a raise from strength 0, where the correction was off when the raise began: On and Off again on
    /// the page while the raise is designed or verified. A newer raise does not undo the Off.
    func testAnOffSwitchDuringARaiseFromZeroStaysOff() async throws {
        for (verifying, newer) in [(false, false), (true, false), (true, true)] {
            let label = "verifying \(verifying), newer raise \(newer)"
            let (rig, me, gate) = try await makeGatedRig()
            try await rig.projects.setCorrectionStrength(0)
            let count = rig.projects.designs.count
            if verifying { gate.holdNext() }
            let raise = Task { @MainActor in try await rig.projects.setCorrectionStrength(0.5) }
            if verifying { try await until("held") { gate.held == 1 } } else { await untilDesigning(rig) }
            try rig.profiles.setSelectedSystemRoomCorrectionEnabled(true)
            try rig.profiles.setSelectedSystemRoomCorrectionEnabled(false)
            let second = newer ? Task { @MainActor in try await rig.projects.setCorrectionStrength(0.8) } : nil
            if newer { try await until("waiting") { rig.projects.strengthWaiters.count == 1 } }
            if verifying { gate.open() }
            try await raise.value
            try await second?.value
            XCTAssertFalse(rig.engine.roomCorrectionConfiguration.enabled, label)
            XCTAssertEqual(rig.playing?.enabled, false, label)
            XCTAssertEqual(try current(me, rig).designID, me.designID, label)
            XCTAssertEqual(rig.projects.designs.count, count, "no design is left behind, \(label)")
            XCTAssertNil(rig.projects.strengthResume, label)
        }
    }

    /// The same for an Off from the remote, a hotkey or Shortcuts, through their production host.
    func testAnOffFromTheRemoteDuringARaiseFromZeroStaysOff() async throws {
        let rig = try OfflineSetupRig(rate: 48_000)
        defer { rig.tearDown() }
        let product = ProductController(audioEngine: rig.engine, storageDirectory: try newRoot())
        let projects = product.roomCorrectionProjects
        projects.seatPresetsEnabled = true
        projects.everydayEnabled = true
        projects.connectSeatPresetLookups()
        try projects.startNewProject()
        _ = try Self.measure(projects, rate: 48_000, count: 2)
        let me = try await projects.saveSeatPreset(
            name: "Just me", kind: .levelOnly, parameters: Self.parameters(48_000))
        try await projects.useSeatPreset(id: me.id)
        let host = ProductControlHost(product: product)
        for off in [true, false] {
            try await projects.setCorrectionStrength(0)
            XCTAssertFalse(host.isRoomCorrectionEnabled)
            let raise = Task { @MainActor in try await projects.setCorrectionStrength(off ? 0.5 : 0.7) }
            try await until("designing") { projects.strengthChangeRunning }
            if off { try host.setRoomCorrection(false) }
            try await raise.value
            XCTAssertEqual(host.isRoomCorrectionEnabled, !off, "without the Off the raise switches it on")
        }
    }

    /// A raise from strength 0 whose profile cannot be written changes nothing that plays or is stored, and the next works.
    func testAFailedRaiseFromZeroLeavesTheCorrectionOffAndThePresetInPlace() async throws {
        let (rig, me, gate) = try await makeGatedRig()
        try await rig.projects.setCorrectionStrength(0)
        let count = rig.projects.designs.count
        gate.holdNext()
        let raise = Task { @MainActor in try await rig.projects.setCorrectionStrength(0.5) }
        try await until("held") { gate.held == 1 }
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: rig.root.path)
        gate.open()
        await assertThrows({ try await raise.value })
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: rig.root.path)
        XCTAssertFalse(rig.engine.roomCorrectionConfiguration.enabled)
        XCTAssertEqual(try current(me, rig).designID, me.designID)
        XCTAssertEqual(rig.projects.designs.count, count)
        XCTAssertNil(rig.projects.strengthResume)
        // E30 G43: the strength is back at 0, as what plays, and the next raise works at once.
        XCTAssertEqual(rig.projects.correctionStrength, 0)
        try await rig.projects.setCorrectionStrength(0.7)
        XCTAssertTrue(rig.engine.roomCorrectionConfiguration.enabled)
        XCTAssertEqual(rig.projects.seatPresetStatus(try current(me, rig)), .playing)
    }

    // MARK: Storage

    func testPresetsSurviveARelaunchAndAnOlderFileLoads() async throws {
        let rig = try makeRig()
        let older = try JSONEncoder().encode(try XCTUnwrap(rig.projects.project))
        XCTAssertFalse(String(decoding: older, as: UTF8.self).contains("seatPresets"), "no presets, no new key")
        XCTAssertNil(try JSONDecoder().decode(RoomCorrectionProject.self, from: older).seatPresets)

        let (me, sofa) = try await makePresets(rig)
        try await rig.projects.useSeatPreset(id: me.id)
        let stored = rig.projects.seatPresets, playing = rig.playing
        let profiles = ProductProfileController(
            engine: AudioIOEngine(deviceCatalog: OutputCatalogFixture()), storageURL: rig.root.appendingPathComponent("profiles-v1.json"))
        let projects = RoomCorrectionProjectController(profiles: profiles, store: rig.projects.store)
        projects.seatPresetsEnabled = true
        projects.everydayEnabled = true
        projects.prepareForUse()
        XCTAssertEqual(projects.seatPresets, stored)
        XCTAssertEqual(profiles.selectedSystemProfile?.state.roomCorrection, playing)
        XCTAssertEqual(projects.seatPresetStatus(me), .playing)
        XCTAssertEqual(projects.seatPresetReasons(sofa), [], "a relaunch is not a change")
        try await projects.useSeatPreset(id: sofa.id)
        XCTAssertEqual(projects.seatPresetStatus(sofa), .playing)

        // Switched off: nothing shows, every action refuses, an edit keeps the presets in the file.
        projects.seatPresetsEnabled = false
        XCTAssertTrue(projects.seatPresets.isEmpty)
        await assertThrows({ try await projects.useSeatPreset(id: me.id) }) { XCTAssertEqual($0 as? RoomCorrectionSeatPresetError, .off) }
        try projects.renameMeasurement(id: rig.seats[0], to: "Chair")
        XCTAssertEqual(try projects.store.load(try XCTUnwrap(projects.project?.id)).seatPresets, stored)
    }

    /// A setup change refuses the stored summary, so a rename or removal then is refused whole (E39 S6f).
    func testRenameAndDeleteWaitForASetupChange() async throws {
        let rig = try makeRig()
        let (me, _) = try await makePresets(rig)
        try await rig.projects.useSeatPreset(id: me.id)
        let summary = rig.summary
        rig.engine.transport.setupChangeRunning = true
        XCTAssertThrowsError(try rig.projects.renameSeatPreset(id: me.id, to: "Armchair"))
        XCTAssertThrowsError(try rig.projects.deleteSeatPreset(id: me.id))
        await assertThrows({ try await rig.projects.useSeatPreset(id: rig.projects.seatPresets[1].id) })
        rig.engine.transport.setupChangeRunning = false
        XCTAssertEqual(try current(me, rig).name, "Just me")
        XCTAssertEqual(rig.summary, summary)
        XCTAssertEqual(rig.projects.seatPresetStatus(try current(me, rig)), .playing)
        try rig.projects.renameSeatPreset(id: me.id, to: "Armchair")
        XCTAssertEqual(rig.summary?.seatPresetName, "Armchair")
    }

    func testPresetsBelongToTheirPlaybackSystem() async throws {
        let rig = try makeRig()
        let (me, _) = try await makePresets(rig)
        try await rig.projects.useSeatPreset(id: me.id)
        let home = try XCTUnwrap(rig.profiles.selectedSystemProfileID)
        _ = rig.profiles.saveCurrentSystemProfile(named: "Other")
        try rig.profiles.replaceSelectedSystemRoomCorrection(RoomCorrectionConfiguration(), calibrationSummary: nil)
        rig.projects.prepareForUse()
        XCTAssertTrue(rig.projects.seatPresets.isEmpty)
        await assertThrows({ try await rig.projects.useSeatPreset(id: me.id) })
        XCTAssertNil(rig.playing?.filter)
        XCTAssertEqual(rig.profiles.selectSystemProfile(home), .applied)
        rig.projects.prepareForUse()
        XCTAssertEqual(rig.projects.seatPresetStatus(me), .playing)
    }

    func testPresetsTravelInTheBackup() async throws {
        let rig = try makeRig()
        let (me, _) = try await makePresets(rig)
        try await rig.projects.useSeatPreset(id: me.id)
        let id = try XCTUnwrap(rig.projects.project?.id)
        func backup(_ profiles: ProductProfileController, _ room: RoomCorrectionProjectStore, _ name: String) -> NotchSixtyBackupService {
            NotchSixtyBackupService(
                profiles: profiles, roomStore: room,
                labStore: SpeakerMeasurementLabSessionStore(rootDirectory: rig.root.appendingPathComponent("\(name)-lab", isDirectory: true)),
                binauralStore: BinauralProfileAssetStore(rootURL: rig.root.appendingPathComponent("\(name)-binaural", isDirectory: true)))
        }
        let prefs = NotchSixtyBackupPreferences(appearance: "light", presence: "tray", volumeStepResolution: 64)
        let data = try backup(rig.profiles, rig.projects.store, "a").exportData(preferences: prefs, appVersion: "1", appBuild: "1")
        let profiles = ProductProfileController(
            engine: AudioIOEngine(deviceCatalog: OutputCatalogFixture()), storageURL: rig.root.appendingPathComponent("restored.json"))
        let store = RoomCorrectionProjectStore(rootDirectory: rig.root.appendingPathComponent("Restored"))
        _ = try backup(profiles, store, "b").restore(data)
        XCTAssertTrue(profiles.systemProfiles.contains { $0.state.roomCorrectionCalibration?.seatPresetID == me.id })
        // Backup dates are whole seconds, for the captures and the presets alike.
        let restored = RoomCorrectionProjectController(profiles: profiles, store: store)
        restored.seatPresetsEnabled = true
        restored.everydayEnabled = true
        XCTAssertEqual(profiles.selectSystemProfile(try XCTUnwrap(rig.profiles.selectedSystemProfileID)), .applied)
        restored.prepareForUse()
        XCTAssertEqual(restored.project?.id, id)
        XCTAssertEqual(restored.seatPresets.map(\.name), ["Just me", "Whole sofa"])
        XCTAssertEqual(restored.seatPresets.map(\.designID), rig.projects.seatPresets.map(\.designID))
        XCTAssertEqual(restored.seatPresets.map { restored.seatPresetReasons($0) }, [[], []], "nothing to redesign")
        try await restored.useSeatPreset(id: restored.seatPresets[1].id)
        XCTAssertEqual(restored.seatPresetStatus(restored.seatPresets[1]), .playing)
    }

    func testASnapshotTakenWithOnePresetComesBackAfterASwitchToAnother() async throws {
        let rig = try makeRig()
        rig.projects.connectSeatPresetLookups()
        let (me, sofa) = try await makePresets(rig)
        try await rig.projects.useSeatPreset(id: me.id)
        let mine = rig.playing
        let service = ConfigurationSnapshotService(
            engine: rig.engine, profiles: rig.profiles, store: ConfigurationSnapshotStore(url: rig.root.appendingPathComponent("snapshots.json")))
        let saved = service.save(named: "Evening")
        try await rig.projects.useSeatPreset(id: sofa.id)
        let whole = rig.playing
        let before = try service.restore(saved.id)
        XCTAssertEqual(rig.engine.roomCorrectionConfiguration, mine)
        XCTAssertEqual(rig.profiles.captureSystemState().roomCorrectionCalibration?.seatPresetID, me.id, "a save now keeps the pair")
        XCTAssertNotNil(rig.projects.rateAdaptedDeploymentFilter(matching: try XCTUnwrap(mine?.filter), sampleRate: 96_000))
        XCTAssertEqual(rig.projects.seatPresetStatus(me), .playing, "the page and the Dashboard name what plays")
        XCTAssertEqual(rig.projects.seatPresetStatus(sofa), .idle)
        _ = try service.restore(before.id)
        XCTAssertEqual(rig.engine.roomCorrectionConfiguration, whole)
        XCTAssertEqual(rig.projects.seatPresetStatus(sofa), .playing)
    }

    /// `everyday` off: a restore leaves the strength and a single device's arrangement as they are (E30 G41).
    private func snapshots(_ rig: Rig, everyday: Bool = true) -> ConfigurationSnapshotService {
        let service = ConfigurationSnapshotService(
            engine: rig.engine, profiles: rig.profiles,
            store: ConfigurationSnapshotStore(url: rig.root.appendingPathComponent("snapshots.json")))
        service.everydayEnabled = everyday
        return service
    }

    func testASnapshotWithAPresetMeasuredAgainIsRefused() async throws {
        let rig = try makeRig()
        rig.projects.connectSeatPresetLookups()
        let (me, sofa) = try await makePresets(rig)
        try await rig.projects.useSeatPreset(id: me.id)
        let service = snapshots(rig)
        let saved = service.save(named: "Evening")
        try await rig.projects.useSeatPreset(id: sofa.id)
        XCTAssertEqual(service.refusals(for: saved), [])
        let whole = rig.playing
        _ = try rig.projects.retainMeasurement(
            Self.analysis(48_000, seat: 2, at: 99), sweep: Self.sweep(48_000), microphone: Self.microphone, name: "Seat 3")
        XCTAssertThrowsError(try service.restore(saved.id)) {
            XCTAssertTrue(($0 as? ConfigurationSnapshotRestoreRefused)?.reasons.contains(
                .seatPresetOutOfDate(name: "Just me", reasons: ["A position was added."])) == true, "\($0)")
        }
        XCTAssertEqual(rig.engine.roomCorrectionConfiguration, whole)
    }

    private func assertRestoreRefused(
        _ service: ConfigurationSnapshotService, _ id: UUID, _ rig: Rig, says reason: String, line: UInt = #line
    ) {
        let live = rig.engine.roomCorrectionConfiguration, stored = rig.playing, summary = rig.summary
        let count = service.store.snapshots.count
        XCTAssertThrowsError(try service.restore(id), line: line) {
            XCTAssertTrue($0.localizedDescription.contains(reason), $0.localizedDescription, line: line)
        }
        XCTAssertEqual(rig.engine.roomCorrectionConfiguration, live, "what played keeps playing", line: line)
        XCTAssertEqual(rig.playing, stored, line: line)
        XCTAssertEqual(rig.summary, summary, line: line)
        XCTAssertEqual(service.store.snapshots.count, count, "no 'Before restoring' is left", line: line)
    }

    /// The preset comes back with the strength it was made at (E30 G41). With `e30.everyday` off a restore leaves the
    /// strength, so the preset would play while the slider says otherwise: refused.
    func testASnapshotWithAPresetOfAnotherStrengthBringsTheStrengthOrIsRefused() async throws {
        for multiDAC in [false, true] {
            flags.setEnabled(multiDAC, for: .multiDAC)
            let rig = try makeRig()
            rig.projects.connectSeatPresetLookups()
            let (me, sofa) = try await makePresets(rig)
            let service = snapshots(rig), plain = snapshots(rig, everyday: false)
            try await rig.projects.useSeatPreset(id: sofa.id)
            let saved = service.save(named: "Evening")
            plain.store.add(saved)
            try await rig.projects.useSeatPreset(id: me.id)
            try await rig.projects.setCorrectionStrength(0.5)
            let half = rig.engine.roomCorrectionConfiguration
            try await assertOutOfDate(sofa, rig, says: "strength")
            assertRestoreRefused(plain, saved.id, rig, says: "The correction strength changed.")
            XCTAssertNil(ConfigurationSnapshotHash.resolve(
                try XCTUnwrap(saved.correction), engine: rig.engine, profiles: rig.profiles), "nor in a comparison")
            // Switched off, the page is still at the new strength.
            try rig.profiles.setSelectedSystemRoomCorrectionEnabled(false)
            assertRestoreRefused(plain, saved.id, rig, says: "The correction strength changed.")
            try rig.profiles.setSelectedSystemRoomCorrectionEnabled(true)

            XCTAssertEqual(service.refusals(for: saved), [])
            let before = try service.restore(saved.id)
            let filter = try XCTUnwrap(rig.design(sofa)).deploymentFilter()
            XCTAssertEqual(rig.engine.roomCorrectionConfiguration.filter, filter)
            XCTAssertEqual(rig.projects.correctionStrength, 1)
            XCTAssertEqual(rig.projects.seatPresetStatus(sofa), .playing)
            XCTAssertEqual(rig.projects.installedDesign?.id, sofa.designID, "the page works on what plays")
            // And back to the one it replaced, with its own strength.
            _ = try service.restore(before.id)
            XCTAssertEqual(rig.engine.roomCorrectionConfiguration, half)
            XCTAssertEqual(rig.projects.correctionStrength, 0.5)
            try await rig.projects.setCorrectionStrength(0.8)
            XCTAssertEqual(rig.projects.installedDesign?.parameters.strength, 0.8, "the slider still works")
            XCTAssertEqual(rig.projects.seatPresetStatus(try current(me, rig)), .playing)
        }
    }

    /// The Playback System can still store such a design (a restore does not replace it, nor does switching it off).
    func testAStoredPresetDesignOfAnotherStrengthIsRefusedToo() async throws {
        let rig = try makeRig()
        rig.projects.connectSeatPresetLookups()
        let (_, sofa) = try await makePresets(rig)
        let service = snapshots(rig), plain = snapshots(rig, everyday: false)
        try await rig.projects.useSeatPreset(id: sofa.id)
        let saved = service.save(named: "Evening")
        plain.store.add(saved)
        try rig.profiles.setSelectedSystemRoomCorrectionEnabled(false)
        XCTAssertEqual(plain.refusals(for: saved), [])
        try await rig.projects.setCorrectionStrength(0.5)
        assertRestoreRefused(plain, saved.id, rig, says: "The correction strength changed.")
        XCTAssertEqual(service.refusals(for: saved), [], "E30 G41 brings the strength")
        _ = try await rig.projects.redesignSeatPreset(id: sofa.id)
        for each in [service, plain] { assertRestoreRefused(each, saved.id, rig, says: "no longer the preset's") }
    }

    private static func arrangement(devices: [String] = ["out"]) -> SystemArrangement {
        SystemArrangement(
            outputs: SystemOutputs(group: OutputGroup(
                members: devices.map { OutputGroupMember(deviceUID: $0, detectedChannelCount: 2, channelsInUse: 2) },
                leaderUID: devices[0])),
            layout: .stereo, bass: .fullRange, subwooferCount: 0, speakers: [
                ArrangedSpeaker(role: .frontLeft, feed: .direct(PhysicalOutputEndpoint(deviceUID: devices[0], channelIndex: 0))),
                ArrangedSpeaker(role: .frontRight, feed: .direct(PhysicalOutputEndpoint(deviceUID: devices[0], channelIndex: 1)))])
    }

    /// With an output group the restore brings the snapshot's arrangement, so that is the one the preset must fit.
    func testARestoreThatBringsItsArrangementIsCheckedAgainstThatOne() async throws {
        try requireGraduated(.multiDAC)
        let rig = try makeRig()
        let plain = try XCTUnwrap(rig.profiles.selectedSystemProfile?.state)
        var group = plain
        group.systemArrangement = Self.arrangement(devices: ["out", "second"])
        try rig.profiles.storeSelectedSystemState(group)
        let (me, sofa) = try await makePresets(rig)
        try await rig.projects.useSeatPreset(id: sofa.id)
        let saved = snapshots(rig).save(named: "Group")
        let correction = try XCTUnwrap(saved.correction)
        try await rig.projects.useSeatPreset(id: me.id)
        var state = try XCTUnwrap(rig.profiles.selectedSystemProfile?.state)
        state.systemArrangement = nil
        try rig.profiles.storeSelectedSystemState(state)
        let refused = SeatPresetSnapshotMatch.outOfDate(name: "Whole sofa", reasons: ["The speaker arrangement changed."])
        flags.setEnabled(true, for: .multiDAC)
        guard case .current? = rig.projects.seatPresetSnapshotMatch(for: correction, restoring: saved.system) else {
            return XCTFail("the restore puts the group back")
        }
        XCTAssertEqual(rig.projects.seatPresetSnapshotMatch(for: correction, restoring: nil), refused, "a comparison does not")
        flags.setEnabled(false, for: .multiDAC)
        XCTAssertEqual(rig.projects.seatPresetSnapshotMatch(for: correction, restoring: saved.system), refused)
    }

    func testASnapshotWithAPresetOfAnotherArrangementBringsTheArrangementOrIsRefused() async throws {
        for multiDAC in [false, true] {
            flags.setEnabled(multiDAC, for: .multiDAC)
            let rig = try makeRig()
            rig.projects.connectSeatPresetLookups()
            let (me, sofa) = try await makePresets(rig)
            let service = snapshots(rig), off = snapshots(rig, everyday: false)
            try await rig.projects.useSeatPreset(id: sofa.id)
            let saved = service.save(named: "Evening")
            off.store.add(saved)
            try await rig.projects.useSeatPreset(id: me.id)
            var state = try XCTUnwrap(rig.profiles.selectedSystemProfile?.state)
            let plain = state
            state.systemArrangement = Self.arrangement()
            try rig.profiles.storeSelectedSystemState(state)
            try await assertOutOfDate(sofa, rig, says: "The speaker arrangement changed.")
            assertRestoreRefused(off, saved.id, rig, says: "The speaker arrangement changed.")
            // E30 G41: the restore puts back the arrangement of a single device (here: none).
            _ = try service.restore(saved.id)
            XCTAssertNil(rig.profiles.selectedSystemProfile?.state.systemArrangement)
            XCTAssertEqual(rig.projects.seatPresetStatus(sofa), .playing)
            try rig.profiles.storeSelectedSystemState(plain)
            XCTAssertEqual(off.refusals(for: saved), [], "put back, it fits again")
        }
    }

    /// The preset plays already, but the restore would put it on another arrangement (G7).
    func testARestoreThatChangesTheArrangementUnderThePlayingPresetIsRefused() async throws {
        try requireGraduated(.multiDAC)
        flags.setEnabled(true, for: .multiDAC)
        let rig = try makeRig()
        rig.projects.connectSeatPresetLookups()
        let (me, _) = try await makePresets(rig)
        try await rig.projects.useSeatPreset(id: me.id)
        let service = snapshots(rig)
        var saved = service.save(named: "Evening")
        XCTAssertEqual(service.refusals(for: saved), [], "the same arrangement")
        saved.system.systemArrangement = Self.arrangement(devices: ["out", "second"])
        let correction = try XCTUnwrap(saved.correction)
        let refused = SeatPresetSnapshotMatch.outOfDate(name: "Just me", reasons: ["The speaker arrangement changed."])
        XCTAssertEqual(rig.projects.seatPresetSnapshotMatch(for: correction, restoring: saved.system), refused)
        XCTAssertTrue(service.refusals(for: saved).contains(
            .seatPresetOutOfDate(name: "Just me", reasons: ["The speaker arrangement changed."])))
        XCTAssertNil(rig.projects.seatPresetSnapshotMatch(for: correction, restoring: nil), "a comparison keeps the arrangement")
        // Out of date for another reason, the sound that plays already still stays as it is.
        _ = try rig.projects.retainMeasurement(
            Self.analysis(48_000, seat: 2, at: 99), sweep: Self.sweep(48_000), microphone: Self.microphone, name: "Seat 3")
        XCTAssertNil(rig.projects.seatPresetSnapshotMatch(for: correction, restoring: nil))
        // On a copied system the preset belongs to the project of the system it was copied from; the check is the same.
        _ = rig.profiles.saveCurrentSystemProfile(named: "Copy")
        XCTAssertNil(rig.projects.seatPresetSnapshotMatch(for: correction, restoring: nil), "copy")
        XCTAssertEqual(rig.projects.seatPresetSnapshotMatch(for: correction, restoring: saved.system), refused, "copy")
        flags.setEnabled(false, for: .multiDAC)
        XCTAssertNil(rig.projects.seatPresetSnapshotMatch(for: correction, restoring: saved.system), "it brings none")
    }

    /// A copied Playback System keeps the name of a preset that was deleted since; its design is an ordinary one again (G8).
    func testARestoreIsNotRefusedForADeletedPresetThatACopiedSystemStillNames() async throws {
        let rig = try makeRig()
        rig.projects.connectSeatPresetLookups()
        let (me, _) = try await makePresets(rig)
        try await rig.projects.useSeatPreset(id: me.id)
        let mine = rig.playing
        let home = try XCTUnwrap(rig.profiles.selectedSystemProfileID)
        _ = rig.profiles.saveCurrentSystemProfile(named: "Copy")
        XCTAssertEqual(rig.profiles.selectSystemProfile(home), .applied)
        let service = snapshots(rig)
        let saved = service.save(named: "Evening")
        try rig.projects.deleteSeatPreset(id: me.id)
        XCTAssertNil(rig.summary?.seatPresetID)
        XCTAssertTrue(rig.profiles.systemProfiles.contains { $0.state.roomCorrectionCalibration?.seatPresetID == me.id })
        // Off, so that the correction is one the restore has to find.
        try rig.profiles.setSelectedSystemRoomCorrectionEnabled(false)
        XCTAssertEqual(service.refusals(for: saved), [])
        _ = try service.restore(saved.id)
        XCTAssertEqual(rig.engine.roomCorrectionConfiguration, mine)
    }

    /// The Blind Listening side says what the restore says (G9).
    func testTheSnapshotComparisonNamesThePresetAndTheReason() async throws {
        let rig = try makeRig()
        rig.projects.connectSeatPresetLookups()
        let (me, sofa) = try await makePresets(rig)
        let service = snapshots(rig)
        try await rig.projects.useSeatPreset(id: sofa.id)
        let saved = service.save(named: "Evening")
        try await rig.projects.useSeatPreset(id: me.id)
        func reason() throws -> String? {
            let running = rig.profiles.captureSystemState()
            let list = ComparisonCandidates.snapshots(
                [saved], context: SystemAuditionContext(
                    running: running, speakerRouting: running.speakerRouting, programLanes: 2, subwoofers: 0, refusal: nil),
                outputUID: rig.engine.routeConfiguration.selectedOutputUID,
                rack: rig.profiles.captureContentState().audioUnitRack,
                resolve: { ConfigurationSnapshotHash.resolve($0, engine: rig.engine, profiles: rig.profiles) },
                outOfDate: { rig.profiles.seatPresetSnapshotLookup?($0, nil) })
            return try XCTUnwrap(list.first).unavailableReason
        }
        XCTAssertNotEqual(try reason()?.contains("seat preset"), true, "it fits")
        try await rig.projects.setCorrectionStrength(0.5)
        XCTAssertEqual(
            try reason(),
            "Evening uses the seat preset \"Whole sofa\", which no longer fits: The correction strength changed.")
    }

    // MARK: Setup changes (G12)

    /// After a restore the engine plays another preset than the one the Playback System stores. A setup change and its
    /// undo keep each correction with its own name.
    func testASetupChangeAfterARestoreKeepsTheCorrectionAndItsPresetTogether() async throws {
        let rig = try makeRig()
        rig.projects.connectSeatPresetLookups()
        let (me, sofa) = try await makePresets(rig)
        let service = snapshots(rig)
        try await rig.projects.useSeatPreset(id: me.id)
        let mine = rig.playing
        let saved = service.save(named: "Evening")
        try await rig.projects.useSeatPreset(id: sofa.id)
        let whole = rig.playing
        _ = try service.restore(saved.id)
        XCTAssertEqual(rig.playing, whole, "a restore does not store it")

        let captured = SpeakerSetupState.capture(engine: rig.engine, profiles: rig.profiles)
        XCTAssertEqual(captured.roomCorrection.value, mine)
        XCTAssertEqual((captured.roomCorrectionCalibration.value ?? nil)?.seatPresetID, me.id)

        // Another part changes: the stored pair stays, and what plays stays.
        var change = SpeakerSetupState()
        var bass = rig.engine.bassManagementConfiguration
        bass.frequencyHz += 20
        change.bass = .captured(bass)
        let changed = await rig.profiles.commit(change)
        XCTAssertEqual(changed.outcome, .committed)
        XCTAssertEqual(rig.playing, whole)
        XCTAssertEqual(rig.summary?.seatPresetID, sofa.id)
        XCTAssertEqual(rig.engine.roomCorrectionConfiguration, mine)

        // The undo puts back what played, stored with its own preset.
        let undone = await rig.profiles.commit(captured, intent: .restore)
        XCTAssertEqual(undone.outcome, .committed, "\(undone.notRestored)")
        XCTAssertEqual(rig.engine.roomCorrectionConfiguration, mine)
        XCTAssertEqual(rig.playing, mine)
        XCTAssertEqual(rig.summary?.seatPresetID, me.id)
        XCTAssertEqual(rig.summary?.seatPresetName, "Just me")
        XCTAssertEqual(rig.projects.seatPresetStatus(me), .playing)
    }

    func testAfterARestoreTheSwitchAndTheStrengthActOnWhatPlays() async throws {
        let rig = try makeRig()
        rig.projects.connectSeatPresetLookups()
        rig.profiles.restoreSelectedLayers()
        let service = snapshots(rig)
        let (me, sofa) = try await makePresets(rig)
        let empty = service.save(named: "Uncorrected")
        try await rig.projects.useSeatPreset(id: me.id)
        let mine = rig.playing
        let saved = service.save(named: "Evening")
        try await rig.projects.useSeatPreset(id: sofa.id)
        _ = try service.restore(saved.id)
        try rig.profiles.setSelectedSystemRoomCorrectionEnabled(false)
        XCTAssertEqual(rig.engine.roomCorrectionConfiguration.filter, mine?.filter, "off and on keep what was restored")
        XCTAssertEqual(rig.projects.seatPresetStatus(me), .installedOff)
        try rig.profiles.setSelectedSystemRoomCorrectionEnabled(true)
        XCTAssertEqual(rig.engine.roomCorrectionConfiguration, mine)
        XCTAssertEqual(rig.summary?.seatPresetID, me.id)

        try await rig.projects.useSeatPreset(id: sofa.id)
        _ = try service.restore(saved.id)
        try await rig.projects.setCorrectionStrength(0.5)
        let moved = try current(me, rig)
        XCTAssertEqual(rig.projects.seatPresetStatus(moved), .playing)
        XCTAssertEqual(rig.design(moved)?.parameters.strength, 0.5)

        _ = try service.restore(empty.id)
        XCTAssertNil(rig.engine.roomCorrectionConfiguration.filter)
        XCTAssertEqual(rig.projects.seatPresetStatus(moved), .idle, "nothing plays")
        XCTAssertNil(rig.profiles.playingCorrectionCalibration)
        try rig.profiles.setSelectedSystemRoomCorrectionEnabled(true)
        XCTAssertEqual(rig.projects.seatPresetStatus(moved), .playing, "on brings the stored correction")
    }

    /// E30 G52: a restore brings back the design of the earlier strength, and the preset stands for that one: choosing it
    /// again plays what was restored. Back at the later strength it stands for the later design.
    func testAfterARestoreThePresetStandsForTheDesignThatPlaysAtEveryRate() async throws {
        for rate in [44_100.0, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000] {
            let rig = try makeRig(rate: rate)
            rig.projects.connectSeatPresetLookups()
            rig.projects.everydayEnabled = true
            let service = snapshots(rig)
            rig.projects.connectSnapshots(service.store)
            let (me, sofa) = try await makePresets(rig)
            try await rig.projects.useSeatPreset(id: me.id)
            let full = rig.playing, saved = service.save(named: "Full")
            try await rig.projects.setCorrectionStrength(0.5)
            let half = rig.playing, later = try current(me, rig)
            XCTAssertNotEqual(half, full, "\(rate)")
            let before = try service.restore(saved.id)
            XCTAssertEqual(rig.playing, full, "\(rate)")
            let standing = try current(me, rig)
            XCTAssertEqual(standing.designID, me.designID, "\(rate)")
            XCTAssertEqual(rig.projects.seatPresetStatus(standing), .playing, "\(rate)")
            XCTAssertEqual(rig.projects.project?.storedSeatPresets.first { $0.id == me.id }?.designID, later.designID, "nothing was stored")
            try await rig.projects.useSeatPreset(id: me.id)
            XCTAssertEqual(rig.playing, full, "chosen again, \(rate)")
            XCTAssertEqual(rig.projects.correctionStrength, 1, "\(rate)")
            try await rig.projects.useSeatPreset(id: sofa.id)
            try await rig.projects.useSeatPreset(id: me.id)
            XCTAssertEqual(rig.playing, full, "and after another seat, \(rate)")
            _ = try service.restore(before.id)
            XCTAssertEqual(rig.playing, half, "\(rate)")
            XCTAssertEqual(try current(me, rig).designID, later.designID, "\(rate)")
        }
    }

    // MARK: Undo

    func testUndoIsRefusedWhenTheMeasurementsOrTheStrengthChangedSince() async throws {
        let rig = try makeRig()
        let (me, sofa) = try await makePresets(rig)
        try await rig.projects.useSeatPreset(id: sofa.id)
        let start = rig.projects.seatPresetEditState
        try await rig.projects.useSeatPreset(id: me.id)
        let playing = rig.playing, project = rig.projects.project
        func assertRefused(_ target: RoomCorrectionSeatPresetEditState, line: UInt = #line) {
            XCTAssertThrowsError(try rig.projects.applySeatPresetEditState(target), line: line) {
                XCTAssertEqual($0 as? RoomCorrectionSeatPresetError, .undoOutOfDate, line: line)
            }
            XCTAssertEqual(rig.playing, playing, line: line)
        }
        var other = start
        other.strength = 0.5
        assertRefused(other)
        XCTAssertEqual(rig.projects.project, project)
        // Also without a preset name on the earlier correction.
        var plain = start
        plain.summary?.seatPresetID = nil
        plain.summary?.seatPresetName = nil
        _ = try rig.projects.retainMeasurement(
            Self.analysis(48_000, seat: 2, at: 99), sweep: Self.sweep(48_000), microphone: Self.microphone, name: "Seat 3")
        assertRefused(start)
        assertRefused(plain)
    }

    func testUndoPutsBackTheExactCorrectionPresetsAndWeights() async throws {
        let rig = try makeRig()
        let (me, sofa) = try await makePresets(rig)
        try await rig.projects.useSeatPreset(id: sofa.id)
        let start = rig.projects.seatPresetEditState
        try await rig.projects.useSeatPreset(id: me.id)
        let switched = RoomCorrectionSeatPresetEditState.step(before: start, after: rig.projects.seatPresetEditState)
        try rig.projects.applySeatPresetEditState(switched.before)
        XCTAssertEqual(rig.projects.seatPresetEditState, start)
        XCTAssertEqual(rig.engine.roomCorrectionConfiguration, start.correction)
        XCTAssertEqual(rig.projects.positions.map(\.included), [true, true])
        try rig.projects.applySeatPresetEditState(switched.after)
        XCTAssertEqual(rig.projects.seatPresetStatus(me), .playing)
        XCTAssertEqual(rig.projects.positions.map(\.included), [true, false])

        let named = rig.projects.seatPresetEditState
        try rig.projects.deleteSeatPreset(id: me.id)
        try rig.projects.applySeatPresetEditState(named)
        XCTAssertEqual(rig.projects.seatPresets.map(\.id), [me.id, sofa.id])
        XCTAssertEqual(rig.projects.seatPresetStatus(me), .playing)

        // Refused, with nothing written: another system, or a design that is gone.
        try rig.projects.deleteDesign(id: try XCTUnwrap(sofa.designID))
        let playing = rig.playing
        XCTAssertThrowsError(try rig.projects.applySeatPresetEditState(switched.before)) {
            XCTAssertEqual($0 as? RoomCorrectionSeatPresetError, .undoUnavailable)
        }
        var foreign = switched.after
        foreign.systemID = UUID()
        XCTAssertThrowsError(try rig.projects.applySeatPresetEditState(foreign)) {
            XCTAssertEqual($0 as? RoomCorrectionSeatPresetError, .systemChanged)
        }
        XCTAssertEqual(rig.playing, playing)
    }

    // MARK: Production wiring and the page

    func testTheFlagIsGraduatedOnByDefaultAndSwitchesOffWithALaunchArgument() throws {
        XCTAssertTrue(FeatureFlag.all.contains(.seatPresets))
        XCTAssertTrue(FeatureFlag.seatPresets.graduated)
        func on(_ arguments: [String]) throws -> Bool {
            let defaults = try XCTUnwrap(UserDefaults(suiteName: testSuiteName("E10S11-\(UUID().uuidString)")))
            return FeatureFlags(defaults: defaults, policy: .launchArgumentOnly, arguments: arguments, environment: [:]).isEnabled(.seatPresets)
        }
        XCTAssertTrue(try on([]))
        XCTAssertFalse(try on(["-NotchSixtyFeatures", "-e10.seat-presets"]))
    }

    /// The user's path with nothing switched on by hand: weights on the Room Correction page, save, play, another preset,
    /// Cmd-Z, a snapshot, the Dashboard line, another Playback System and back, a relaunch from the files, and a backup
    /// restored on a new install. `ProductController` builds every object as the app does.
    func testSeatPresetsWorkThroughProductionWiringWithTheDefaultFlags() async throws {
        try requireGraduated(.seatPresets)
        let rig = try OfflineSetupRig(rate: 48_000)
        defer { rig.tearDown() }
        let storage = try newRoot()
        let product = ProductController(audioEngine: rig.engine, storageDirectory: storage)
        let projects = product.roomCorrectionProjects, profiles = product.profiles
        XCTAssertTrue(projects.seatPresetsEnabled, "production reads the flag")
        try projects.startNewProject()
        let seats = try Self.measure(projects, rate: 48_000, count: 2)
        let page = HostedPage(
            ProductionRoomCorrectionWorkspace(
                engine: rig.engine, calibration: product.calibration, projects: projects, profiles: profiles),
            size: CGSize(width: 1_280, height: 3_000))
        page.window.undoManager?.groupsByEvent = false
        func wait(_ what: String, _ done: () -> Bool) async throws {
            for _ in 0..<200 where !done() { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertTrue(done(), what)
            page.settle()
        }

        try projects.setMeasurementIncluded(id: seats[1], included: false)
        XCTAssertTrue(page.setText("Just me", inField: "Seat preset name"))
        try await wait("saved") { projects.seatPresets.count == 1 && !projects.isSeatPresetBusy }
        try projects.setMeasurementIncluded(id: seats[1], included: true)
        XCTAssertTrue(page.setText("Whole sofa", inField: "Seat preset name"))
        try await wait("saved") { projects.seatPresets.count == 2 && !projects.isSeatPresetBusy }
        XCTAssertEqual(projects.seatPresets.map(\.name), ["Just me", "Whole sofa"])

        XCTAssertTrue(clickPlay(row: 0, on: page))
        try await wait("playing") { projects.seatPresetStatus(projects.seatPresets[0]) == .playing && !projects.isSeatPresetBusy }
        let mine = rig.engine.roomCorrectionConfiguration
        XCTAssertEqual(mine.filter, try projects.designs.first { $0.id == projects.seatPresets[0].designID }?.deploymentFilter())
        let snapshot = product.snapshots.save(named: "Evening")
        XCTAssertEqual(dashboardLine(rig.engine, profiles), "Seat preset: Just me")

        XCTAssertTrue(clickPlay(row: 1, on: page))
        try await wait("switched") { projects.seatPresetStatus(projects.seatPresets[1]) == .playing && !projects.isSeatPresetBusy }
        XCTAssertNotEqual(rig.engine.roomCorrectionConfiguration, mine)
        XCTAssertEqual(dashboardLine(rig.engine, profiles), "Seat preset: Whole sofa")

        if FeatureFlags.isEnabledProcessWide(.signalPath) {
            XCTAssertTrue(NSApp.sendAction(Selector(("undo:")), to: page.window, from: nil))
            page.settle()
            XCTAssertEqual(rig.engine.roomCorrectionConfiguration, mine, "Cmd-Z plays the earlier preset")
            XCTAssertTrue(NSApp.sendAction(Selector(("redo:")), to: page.window, from: nil))
            page.settle()
            XCTAssertEqual(projects.seatPresetStatus(projects.seatPresets[1]), .playing)
        }
        _ = try product.snapshots.restore(snapshot.id)
        XCTAssertEqual(rig.engine.roomCorrectionConfiguration, mine, "the snapshot finds the preset's stored design")
        XCTAssertEqual(projects.seatPresetStatus(projects.seatPresets[0]), .playing)

        // Another Playback System has no presets and plays none of them; coming back plays the stored one.
        try await projects.useSeatPreset(id: projects.seatPresets[0].id)
        let home = try XCTUnwrap(profiles.selectedSystemProfileID), stored = projects.seatPresets
        let other = profiles.saveCurrentSystemProfile(named: "Other")
        try profiles.replaceSelectedSystemRoomCorrection(RoomCorrectionConfiguration(), calibrationSummary: nil)
        projects.prepareForUse()
        XCTAssertTrue(projects.seatPresets.isEmpty)
        XCTAssertNil(rig.engine.roomCorrectionConfiguration.filter)
        XCTAssertEqual(profiles.selectSystemProfile(home), .applied)
        projects.prepareForUse()
        XCTAssertEqual(projects.seatPresets, stored)
        XCTAssertEqual(rig.engine.roomCorrectionConfiguration, mine)

        // The next launch, from the files.
        let nextRig = try OfflineSetupRig(rate: 48_000)
        defer { nextRig.tearDown() }
        let next = ProductController(audioEngine: nextRig.engine, storageDirectory: storage)
        next.profiles.restoreSelectedLayers()
        next.roomCorrectionProjects.prepareForUse()
        XCTAssertEqual(next.roomCorrectionProjects.seatPresets, stored)
        XCTAssertEqual(nextRig.engine.roomCorrectionConfiguration, mine)
        XCTAssertEqual(next.roomCorrectionProjects.seatPresetStatus(stored[0]), .playing)
        XCTAssertEqual(stored.map { next.roomCorrectionProjects.seatPresetReasons($0) }, [[], []], "a relaunch is not a change")
        XCTAssertEqual(dashboardLine(nextRig.engine, next.profiles), "Seat preset: Just me")
        try await next.roomCorrectionProjects.useSeatPreset(id: stored[1].id)
        XCTAssertEqual(next.roomCorrectionProjects.seatPresetStatus(stored[1]), .playing)
        XCTAssertNotNil(next.profiles.systemProfiles.first { $0.id == other })

        // A backup of that, restored on a new install.
        let data = try next.backup.exportData(
            preferences: NotchSixtyBackupPreferences(appearance: "light", presence: "tray", volumeStepResolution: 64),
            appVersion: "1", appBuild: "1")
        let newRig = try OfflineSetupRig(rate: 48_000)
        defer { newRig.tearDown() }
        let restored = ProductController(audioEngine: newRig.engine, storageDirectory: try newRoot())
        _ = try restored.backup.restore(data)
        XCTAssertEqual(restored.profiles.selectSystemProfile(home), .applied)
        let room = restored.roomCorrectionProjects
        room.prepareForUse()
        XCTAssertEqual(room.seatPresets.map(\.name), ["Just me", "Whole sofa"])
        XCTAssertEqual(room.seatPresets.map { room.seatPresetReasons($0) }, [[], []], "nothing to redesign")
        XCTAssertEqual(room.seatPresetStatus(room.seatPresets[1]), .playing)
        try await room.useSeatPreset(id: room.seatPresets[0].id)
        XCTAssertEqual(newRig.engine.roomCorrectionConfiguration.filter, mine.filter)
        XCTAssertEqual(restored.snapshots.store.snapshots.contains { $0.name == "Evening" }, true)
    }

    /// Clicks the row's Play button with a real mouse event: SwiftUI draws it without an AppKit control, just left of the
    /// row's "More" menu.
    private func clickPlay(row: Int, on page: HostedPage) -> Bool {
        guard let name = page.field("Seat preset name") else { return false }
        page.window.orderFront(nil)
        defer { page.window.orderOut(nil) }
        page.settle()
        name.view.scrollToVisible(name.view.bounds.insetBy(dx: 0, dy: -250))
        page.settle()
        func frame(_ view: NSView) -> CGRect { view.convert(view.bounds, to: page.hosting) }
        let menus = page.controls(of: .popup).map { frame($0.view) }
            .filter { $0.minX > page.hosting.bounds.width * 0.8 && $0.maxY <= frame(name.view).minY }
        guard menus.count >= 2 else { return false }
        let menu = menus.suffix(2)[menus.count - 2 + row]
        let point = page.hosting.convert(CGPoint(x: menu.minX - 34, y: menu.midY), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: page.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
            else { return false }
            page.window.sendEvent(event)
            page.settle(0.1)
        }
        page.settle()
        return true
    }

    private func dashboardLine(_ engine: AudioIOEngine, _ profiles: ProductProfileController) -> String? {
        let inputs = DashboardInputs.make(
            engine: engine, profiles: profiles, history: SessionEventHistory(store: nil), telemetry: DashboardTelemetry(),
            failsafeMessage: nil, usesDecibels: true)
        return DashboardModel.cards(inputs).first { $0.id == "correction" }?.line
    }

    func testTheCardIsAbsentWithTheFlagOff() throws {
        let rig = try OfflineSetupRig(rate: 48_000)
        defer { rig.tearDown() }
        for on in [false, true] {
            let tested = try makeRig()
            tested.projects.seatPresetsEnabled = on
            let page = HostedPage(ProductionRoomCorrectionWorkspace(
                engine: tested.engine, calibration: rig.microphone, projects: tested.projects, profiles: tested.profiles))
            XCTAssertEqual(page.field("Seat preset name") != nil, on)
        }
    }

    /// AGENTS.md section 13, with long names, every row state and the longest reason text.
    func testThePageFitsAtBothReferenceSizes() async throws {
        let offline = try OfflineSetupRig(rate: 48_000)
        defer { offline.tearDown() }
        let rig = try makeRig(seats: 6)
        for name in ["Just me", "The whole sofa and both armchairs by the window on a Saturday evening", "Third"] {
            try rig.weights(name == "Third" ? [1, 0.75, 0.5, 0.25, 1, 1] : [1, 0, 0, 0, 0, 0])
            _ = try await rig.projects.saveSeatPreset(name: name, kind: .levelOnly, parameters: rig.parameters)
        }
        try await rig.projects.useSeatPreset(id: rig.projects.seatPresets[1].id)
        for stale in [false, true] {
            if stale {
                _ = try rig.projects.retainMeasurement(
                    Self.analysis(48_000, seat: 7, at: 70), sweep: Self.sweep(48_000), microphone: Self.microphone, name: "New")
                var bass = rig.engine.bassManagementConfiguration
                bass.frequencyHz += 20
                try rig.profiles.replaceSelectedSystemBassManagement(bass)
            }
            for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
                let page = HostedPage(ProductionRoomCorrectionWorkspace(
                    engine: rig.engine, calibration: offline.microphone, projects: rig.projects, profiles: rig.profiles), size: size)
                XCTAssertNotNil(page.field("Seat preset name"))
                for control in page.controls {
                    let frame = control.view.convert(control.view.bounds, to: page.hosting)
                    XCTAssertLessThanOrEqual(frame.maxX, size.width + 0.5, "\(control.searchText) at \(size.width)")
                    XCTAssertGreaterThanOrEqual(frame.minX, -0.5, control.searchText)
                }
            }
        }
    }

    func testTheDashboardLine() {
        var inputs = DashboardInputs()
        inputs.correctionFilterName = "Living room"
        inputs.correctionSeatPresetName = "Just me"
        func line() -> String? { DashboardModel.cards(inputs).first { $0.id == "correction" }?.line }
        XCTAssertEqual(line(), "Living room is loaded but off", "a preset that does not play is not shown as playing")
        inputs.correctionEnabled = true
        XCTAssertEqual(line(), "Seat preset: Just me")
        inputs.correctionSeatPresetName = nil
        XCTAssertEqual(line(), "Living room")
    }
}
