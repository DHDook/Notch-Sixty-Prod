import AppKit
import SwiftUI
import XCTest
@testable import NotchSixty

/// E8 S15: measured alignment of a speaker's ways: planner, accept and revert through the editor model, verify,
/// refusals, Lab capture reading and the card layout.
@MainActor
final class SpeakerRoutingAlignmentTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    private func ep(_ i: UInt32) -> PhysicalOutputEndpoint { PhysicalOutputEndpoint(deviceUID: "dev", channelIndex: i) }

    private func twoWayModel(rate: Double = 48_000) -> SpeakerRoutingEditorModel {
        let m = SpeakerRoutingEditorModel(context: SpeakerRoutingContext(programLanes: 2, subwoofers: 0, sampleRate: rate))
        XCTAssertTrue(m.applyTemplate(
            .twoWay,
            mains: [.init(lane: 0, name: "Left", endpoints: [ep(0), ep(1)]),
                    .init(lane: 1, name: "Right", endpoints: [ep(2), ep(3)])],
            crossoverHz: [2_000]))
        return m
    }

    /// The measured response of a way: its own filters as installed, an arrival time, a level and a polarity.
    private func measured(
        _ way: RoutedWay, rate: Double, arrival: Double, levelDB: Double = 0, flipped: Bool = false
    ) throws -> SpeakerRoutingAlignmentMeasurement {
        let top = min(20_000, 0.45 * rate)
        let grid = (0..<240).map { 100 * pow(top / 100, Double($0) / 239) }
        var mag: [Double] = [], phase: [Double] = []
        var previous = 0.0
        for hz in grid {
            var re = 1.0, im = 0.0
            for (spec, hp) in [(way.highPass, true), (way.lowPass, false)] {
                guard let spec else { continue }
                let r = try CrossoverCore.design(spec, highPass: hp, sampleRate: rate).response(atHz: hz)
                (re, im) = (re * r.re - im * r.im, re * r.im + im * r.re)
            }
            mag.append(20 * log10(max((re * re + im * im).squareRoot(), 1e-9)) + levelDB)
            var p = atan2(im, re)
            while p - previous > .pi { p -= 2 * .pi }
            while p - previous < -.pi { p += 2 * .pi }
            previous = p
            phase.append(p)
        }
        if flipped { phase = phase.map { $0 + .pi } }
        return SpeakerRoutingAlignmentMeasurement(
            wayID: way.id,
            response: CrossoverCore.AlignmentResponse(
                frequenciesHz: grid, magnitudeDB: mag, phaseRadians: phase, arrivalSeconds: arrival),
            sampleRate: rate)
    }

    private func plan(
        _ m: SpeakerRoutingEditorModel, rate: Double, offset: Double, levelDB: Double, flipped: Bool
    ) throws -> SpeakerRoutingAlignmentPlan {
        let speaker = m.configuration.speakers[0]
        let ways = SpeakerRoutingAlignmentPlanner.orderedWays(speaker)
        let low = try measured(ways[0], rate: rate, arrival: 0.002)
        let high = try measured(ways[1], rate: rate, arrival: 0.002 + offset, levelDB: levelDB, flipped: flipped)
        return try SpeakerRoutingAlignmentPlanner().plan(speaker: speaker, measurements: [ways[0].id: low, ways[1].id: high])
    }

    func testKnownOffsetLevelAndPolarityAreRecoveredAtEveryRate() throws {
        for rate in Self.rates {
            let m = twoWayModel(rate: rate)
            let p = try plan(m, rate: rate, offset: 0.0003, levelDB: -3, flipped: true)
            let low = p.changes[0], high = p.changes[1]
            XCTAssertEqual(low.after.delayMilliseconds - high.after.delayMilliseconds, 0.3, accuracy: 0.02, "rate \(rate)")
            XCTAssertEqual(high.after.trimDB - low.after.trimDB, 3, accuracy: 0.2, "rate \(rate)")
            XCTAssertLessThanOrEqual(max(low.after.trimDB, high.after.trimDB), 1e-9, "never boosts, rate \(rate)")
            XCTAssertTrue(high.after.polarityInverted, "rate \(rate)")
            XCTAssertFalse(low.after.polarityInverted, "rate \(rate)")
            let crossover = try XCTUnwrap(p.crossovers.first)
            XCTAssertLessThan(crossover.suggestion.notchAfterDB, 1.5, "rate \(rate)")
            XCTAssertEqual(crossover.afterDB.count, crossover.gridHz.count)
            XCTAssertLessThan(crossover.maxDeviationFromTargetDB, 1.5, "prediction follows the electrical target at \(rate)")
        }
    }

    func testAlignedDriversProduceNoChange() throws {
        let m = twoWayModel()
        let p = try plan(m, rate: 48_000, offset: 0, levelDB: 0, flipped: false)
        XCTAssertFalse(p.changesAnything)
        XCTAssertEqual(m.acceptAlignment(p), .refused("The measured drivers are already aligned; nothing to change."))
    }

    func testAcceptIsOneCommitAndRevertRestores() throws {
        let m = twoWayModel()
        var commits = 0
        m.onCommit = { _ in commits += 1 }
        let original = m.configuration
        let p = try plan(m, rate: 48_000, offset: 0.0004, levelDB: 2, flipped: true)
        XCTAssertTrue(p.changesAnything)
        XCTAssertEqual(m.acceptAlignment(p), .applied)
        XCTAssertEqual(commits, 1)
        let after = m.configuration.speakers[0].ways
        for change in p.changes {
            let way = try XCTUnwrap(after.first { $0.id == change.wayID })
            XCTAssertEqual(SpeakerRoutingAlignmentValues(way), change.after)
        }
        XCTAssertNotNil(m.alignmentRecord)

        XCTAssertEqual(m.revertAlignment(), .applied)
        XCTAssertEqual(commits, 2)
        XCTAssertEqual(m.configuration, original)
        XCTAssertNil(m.alignmentRecord)
        XCTAssertEqual(m.revertAlignment(), .refused("No alignment has been accepted."))
    }

    func testAcceptRefusesAPlanOlderThanAnEdit() throws {
        let m = twoWayModel()
        let p = try plan(m, rate: 48_000, offset: 0.0004, levelDB: 0, flipped: false)
        let speaker = m.configuration.speakers[0]
        m.editWay(speaker.ways[0].id, speaker: speaker.id) { $0.trimDB = -1 }
        let before = m.configuration
        guard case .refused(let reason) = m.acceptAlignment(p) else { return XCTFail("expected a refusal") }
        XCTAssertTrue(reason.contains("edited"), reason)
        XCTAssertEqual(m.configuration, before)
        XCTAssertNil(m.alignmentRecord)
    }

    func testAcceptGoesThroughTheFailsafe() throws {
        let m = twoWayModel()
        m.failsafe = (defaultOutputUID: { "dev" }, devices: { [] })
        let p = try plan(m, rate: 48_000, offset: 0.0004, levelDB: 0, flipped: false)
        let before = m.configuration
        if case .refused = m.acceptAlignment(p) {
            XCTAssertEqual(m.configuration, before, "a refused accept changes nothing")
            XCTAssertNil(m.alignmentRecord)
        } else {
            XCTAssertNotNil(m.alignmentRecord)
        }
    }

    func testRefusalsAreNamed() throws {
        let m = twoWayModel()
        let speaker = m.configuration.speakers[0]
        let planner = SpeakerRoutingAlignmentPlanner()
        XCTAssertThrowsError(try planner.plan(speaker: speaker, sessions: [])) {
            guard case .notMeasured = $0 as? SpeakerRoutingAlignmentRefusal else { return XCTFail("\($0)") }
            XCTAssertTrue($0.localizedDescription.contains("not been measured"))
        }
        let ways = SpeakerRoutingAlignmentPlanner.orderedWays(speaker)
        let a = try measured(ways[0], rate: 48_000, arrival: 0.002)
        var b = try measured(ways[1], rate: 48_000, arrival: 0.002)
        b.sampleRate = 96_000
        XCTAssertThrowsError(try planner.plan(speaker: speaker, measurements: [ways[0].id: a, ways[1].id: b])) {
            XCTAssertEqual($0 as? SpeakerRoutingAlignmentRefusal, .sampleRateMismatch)
        }
        // A response that does not cover the corner is named by the core.
        var narrow = try measured(ways[1], rate: 48_000, arrival: 0.002)
        let keep = narrow.response.frequenciesHz.indices.filter { narrow.response.frequenciesHz[$0] < 800 }
        narrow.response = CrossoverCore.AlignmentResponse(
            frequenciesHz: keep.map { narrow.response.frequenciesHz[$0] }, magnitudeDB: keep.map { narrow.response.magnitudeDB[$0] },
            phaseRadians: keep.map { narrow.response.phaseRadians[$0] }, arrivalSeconds: 0.002)
        XCTAssertThrowsError(try planner.plan(speaker: speaker, measurements: [ways[0].id: a, ways[1].id: narrow])) {
            guard case .pair(_, _, let error) = $0 as? SpeakerRoutingAlignmentRefusal else { return XCTFail("\($0)") }
            XCTAssertEqual(error, .bandNotCovered)
        }
        var oneWay = speaker
        oneWay.ways = [ways[0]]
        XCTAssertThrowsError(try planner.plan(speaker: oneWay, measurements: [:])) {
            XCTAssertEqual($0 as? SpeakerRoutingAlignmentRefusal, .needsTwoWays)
        }
    }

    func testVerifyPassesAPredictedSumAndAdvisesOnAFailure() throws {
        let m = twoWayModel()
        let p = try plan(m, rate: 48_000, offset: 0.0003, levelDB: 0, flipped: false)
        let crossover = try XCTUnwrap(p.crossovers.first)
        let exact = RoomCorrectionFrequencyResponse(
            frequenciesHz: crossover.gridHz, magnitudeDB: crossover.afterDB, phaseRadians: nil)
        let ok = try SpeakerRoutingAlignmentVerifier.verify(plan: p, measured: exact)
        XCTAssertTrue(ok.passed)

        let near = RoomCorrectionFrequencyResponse(
            frequenciesHz: crossover.gridHz, magnitudeDB: crossover.afterDB.map { $0 - 1.0 }, phaseRadians: nil)
        XCTAssertTrue(try SpeakerRoutingAlignmentVerifier.verify(plan: p, measured: near).passed, "inside 1.5 dB")

        let notch = RoomCorrectionFrequencyResponse(
            frequenciesHz: crossover.gridHz, magnitudeDB: crossover.afterDB.map { $0 - 4 }, phaseRadians: nil)
        let bad = try SpeakerRoutingAlignmentVerifier.verify(plan: p, measured: notch)
        XCTAssertFalse(bad.passed)
        XCTAssertTrue(bad.corners[0].advice.contains("quieter"), bad.corners[0].advice)
    }

    // MARK: Reading Lab captures

    private func labSession(
        for way: RoutedWay, speakerID: UUID, rate: Double, arrival: Double, levelDB: Double, snr: Double = 50,
        clipped: Bool = false, storedWay: RoutedWay? = nil, flipped: Bool = false
    ) throws -> SpeakerMeasurementLabSession {
        let mic = SpeakerOptimizerMicrophoneIdentity(deviceUID: "m", inputChannelIndex: 0, calibrationFingerprint: "c")
        let source: MultichannelCalibrationSource = .speaker(.frontLeft)
        let proto = SpeakerMeasurementLabProtocol(
            name: way.name,
            request: SpeakerMeasurementLabRequest(
                mode: .driverNearField, target: .routedWay(way.id), geometry: SpeakerMeasurementLabGeometry(distanceMeters: 0.03)),
            excitationLevelDBFS: -30, driverCaptureSource: source)
        let response = try measured(way, rate: rate, arrival: arrival, levelDB: levelDB, flipped: flipped).response
        let provenance = SpeakerMeasurementLabRoutedWayCaptureProvenance(
            way: storedWay ?? way, speakerID: speakerID, physicalDestination: way.endpoint, passbandLowHz: 100,
            passbandHighHz: 18_000, inputPeakDBFS: -30, renderedPeakDBFS: -20, sourceFrameCount: 1_000, renderedFrameCount: 1_100)
        let capture = SpeakerMeasurementLabCapture(
            protocolID: proto.id, repeatIndex: 0, capturedAt: Date(timeIntervalSince1970: 1_704_200_100),
            playbackSystemID: UUID(), routingSignature: "r", microphone: mic, excitationLevelDBFS: -30, sampleRate: rate,
            source: source, routedWayProvenance: provenance, impulseResponse: [0, 1, 0],
            transferFunction: RoomCorrectionFrequencyResponse(
                frequenciesHz: response.frequenciesHz, magnitudeDB: response.magnitudeDB, phaseRadians: response.phaseRadians),
            quality: RoomCorrectionMeasurementQuality(
                clipped: clipped, estimatedSNRDB: snr, sweepComplete: true, directArrivalSeconds: arrival,
                usableLowHz: 100, usableHighHz: 18_000))
        return SpeakerMeasurementLabSession(
            playbackSystemID: capture.playbackSystemID, routingSignature: "r", microphone: mic, sampleRate: rate,
            protocols: [proto], captures: [capture], createdAt: capture.capturedAt, modifiedAt: capture.capturedAt)
    }

    func testPlannerReadsLabCapturesAndRefusesUnusableOnes() throws {
        let m = twoWayModel()
        for way in m.configuration.speakers[0].ways {
            m.editWay(way.id, speaker: m.configuration.speakers[0].id) { $0.limiter = RoutingLimiter() }
        }
        let speaker = m.configuration.speakers[0]
        let ways = SpeakerRoutingAlignmentPlanner.orderedWays(speaker)
        let planner = SpeakerRoutingAlignmentPlanner()
        func sessions(snr: Double = 50, clipped: Bool = false, stale: Bool = false) throws -> [SpeakerMeasurementLabSession] {
            var changed = ways[1]
            changed.trimDB += stale ? 1 : 0
            return [
                try labSession(for: ways[0], speakerID: speaker.id, rate: 48_000, arrival: 0.002, levelDB: 0),
                try labSession(for: ways[1], speakerID: speaker.id, rate: 48_000, arrival: 0.0023, levelDB: -3,
                               snr: snr, clipped: clipped, storedWay: changed),
            ]
        }
        XCTAssertTrue(ways[0].isProtectedMeasurementCandidate)
        let good = try planner.plan(speaker: speaker, sessions: sessions())
        XCTAssertEqual(good.changes[0].after.delayMilliseconds - good.changes[1].after.delayMilliseconds, 0.3, accuracy: 0.02)

        func refusal(_ s: [SpeakerMeasurementLabSession]) -> SpeakerRoutingAlignmentRefusal? {
            do { _ = try planner.plan(speaker: speaker, sessions: s); return nil } catch { return error as? SpeakerRoutingAlignmentRefusal }
        }
        if case .unusableCapture(_, let why)? = refusal(try sessions(snr: 5)) { XCTAssertTrue(why.contains("noise")) } else { XCTFail("low SNR") }
        if case .unusableCapture(_, let why)? = refusal(try sessions(clipped: true)) { XCTAssertTrue(why.contains("clipped")) } else { XCTFail("clipped") }
        if case .staleCapture? = refusal(try sessions(stale: true)) {} else { XCTFail("stale") }
        if case .notMeasured? = refusal([try sessions()[0]]) {} else { XCTFail("missing way") }
    }

    /// E12 S8 (G107): the walk from per-driver Lab captures to an installed crossover with delay and polarity set is one
    /// Suggest and one Accept on the Routing page's alignment card, at every standard rate. The installed values are the
    /// planned ones, the engine sees one commit, and Revert puts the old routing back.
    func testDriverMeasurementToInstalledDelayAndPolarityIsOneSuggestAndOneAccept() throws {
        for rate in Self.rates {
            let m = twoWayModel(rate: rate)
            let speakerID = m.configuration.speakers[0].id
            for way in m.configuration.speakers[0].ways {
                m.editWay(way.id, speaker: speakerID) { $0.limiter = RoutingLimiter() }
            }
            let speaker = m.configuration.speakers[0]
            let ways = SpeakerRoutingAlignmentPlanner.orderedWays(speaker)
            let sessions = [
                try labSession(for: ways[0], speakerID: speaker.id, rate: rate, arrival: 0.002, levelDB: 0),
                try labSession(for: ways[1], speakerID: speaker.id, rate: rate, arrival: 0.0024, levelDB: -2, flipped: true),
            ]
            let controller = SpeakerRoutingAlignmentController(model: m, sessions: { sessions })
            var commits = 0
            m.onCommit = { _ in commits += 1 }
            let original = m.configuration

            controller.suggest(speaker: speaker)
            XCTAssertNil(controller.refusal, "rate \(rate)")
            let plan = try XCTUnwrap(controller.plan, "rate \(rate)")
            XCTAssertTrue(plan.changesAnything, "rate \(rate)")
            XCTAssertEqual(commits, 0, "suggesting installs nothing, rate \(rate)")

            controller.accept()
            XCTAssertNil(controller.refusal, "rate \(rate)")
            XCTAssertEqual(commits, 1, "one accept step, one commit, rate \(rate)")
            XCTAssertNotNil(controller.accepted, "rate \(rate)")
            let installed = m.configuration.speakers[0].ways
            for change in plan.changes {
                let way = try XCTUnwrap(installed.first { $0.id == change.wayID }, "rate \(rate)")
                XCTAssertEqual(SpeakerRoutingAlignmentValues(way), change.after, "rate \(rate)")
            }
            XCTAssertTrue(plan.changes[1].after.polarityInverted, "polarity is set at \(rate)")
            let delays = plan.changes.map(\.after.delayMilliseconds)
            XCTAssertEqual(abs(delays[0] - delays[1]), 0.4, accuracy: 0.03, "measured 0.4 ms offset is installed at \(rate)")

            controller.revert()
            XCTAssertEqual(m.configuration, original, "rate \(rate)")
        }
    }

    // MARK: G23, G24: stale captures, the electrical target, the search limit and cross-device timing

    func testACaptureIsStaleWhenLinkwitzFIROrEQChanged() throws {
        let m = twoWayModel()
        for way in m.configuration.speakers[0].ways {
            m.editWay(way.id, speaker: m.configuration.speakers[0].id) { $0.limiter = RoutingLimiter() }
        }
        let speaker = m.configuration.speakers[0]
        let ways = SpeakerRoutingAlignmentPlanner.orderedWays(speaker)
        let planner = SpeakerRoutingAlignmentPlanner()
        func plans(_ change: (inout RoutedWay) -> Void) throws -> Bool {
            var stored = ways[1]
            change(&stored)
            let sessions = [
                try labSession(for: ways[0], speakerID: speaker.id, rate: 48_000, arrival: 0.002, levelDB: 0),
                try labSession(for: ways[1], speakerID: speaker.id, rate: 48_000, arrival: 0.0023, levelDB: -3, storedWay: stored),
            ]
            do { _ = try planner.plan(speaker: speaker, sessions: sessions); return true } catch SpeakerRoutingAlignmentRefusal.staleCapture { return false }
        }
        XCTAssertTrue(try plans { _ in }, "an unchanged way plans")
        XCTAssertFalse(try plans { $0.linkwitz = RoutingLinkwitz() }, "Linkwitz")
        XCTAssertFalse(try plans { $0.eq = [RoutingEQSection(type: 0, frequencyHz: 3_000, gainDB: 2, q: 1)] }, "EQ")
        XCTAssertFalse(try plans {
            var taps = [Float](repeating: 0, count: 8); taps[0] = 1
            $0.importedFIR = RoutingImportedFIR(name: "f", sampleRate: 48_000, taps: taps, gridDB: [])
        }, "FIR")
    }

    func testElectricalTargetIncludesDriverEQLinkwitzAndFIR() throws {
        let m = twoWayModel()
        let ways = SpeakerRoutingAlignmentPlanner.orderedWays(m.configuration.speakers[0])
        let grid = (0..<64).map { 200 * pow(10.0, Double($0) / 63) }
        let flat = [Double](repeating: 0, count: grid.count)
        func target(_ lower: RoutedWay, _ upper: RoutedWay) -> [Double] {
            SpeakerRoutingAlignmentPlanner.electricalTarget(
                lower: lower, upper: upper, sampleRate: 48_000, grid: grid, predictedDB: flat, cornerHz: 2_000).curve
        }
        let base = target(ways[0], ways[1])
        var eq = ways[1]; eq.eq = [RoutingEQSection(type: 0, frequencyHz: 6_000, gainDB: 6, q: 2)]
        XCTAssertNotEqual(target(ways[0], eq), base, "driver EQ shapes the target")
        var lt = ways[0]; lt.linkwitz = RoutingLinkwitz(f0Hz: 800, q0: 0.9, fpHz: 400, qp: 0.5)
        XCTAssertNotEqual(target(lt, ways[1]), base, "the Linkwitz transform shapes the target")
        var comb = [Float](repeating: 0, count: 64); comb[0] = 1; comb[5] = 0.5
        var fir = ways[1]; fir.importedFIR = RoutingImportedFIR(name: "c", sampleRate: 48_000, taps: comb, gridDB: [])
        XCTAssertNotEqual(target(ways[0], fir), base, "an imported FIR shapes the target")
    }

    func testDelayOnTheSearchLimitAndWaysOnTwoDevicesAreWarnedAbout() throws {
        let m = twoWayModel()
        let speaker = m.configuration.speakers[0]
        let ways = SpeakerRoutingAlignmentPlanner.orderedWays(speaker)
        let planner = SpeakerRoutingAlignmentPlanner()
        let low = try measured(ways[0], rate: 48_000, arrival: 0.002)
        let far = try measured(ways[1], rate: 48_000, arrival: 0.00695)
        let limited = try planner.plan(speaker: speaker, measurements: [ways[0].id: low, ways[1].id: far])
        XCTAssertTrue(limited.warnings.contains { $0.contains("search limit") }, "\(limited.warnings)")
        let near = try measured(ways[1], rate: 48_000, arrival: 0.0023)
        let ok = try planner.plan(speaker: speaker, measurements: [ways[0].id: low, ways[1].id: near])
        XCTAssertFalse(ok.warnings.contains { $0.contains("search limit") || $0.contains("different devices") }, "\(ok.warnings)")
        var split = speaker
        if let index = split.ways.firstIndex(where: { $0.id == ways[1].id }) {
            split.ways[index].endpoint = PhysicalOutputEndpoint(deviceUID: "other", channelIndex: 0)
        }
        let two = try planner.plan(speaker: split, measurements: [ways[0].id: low, ways[1].id: near])
        XCTAssertTrue(two.warnings.contains { $0.contains("different devices") }, "\(two.warnings)")
    }

    // MARK: G22: protected verify

    private func wholeSpeakerSession(
        plan: SpeakerRoutingAlignmentPlan, levelDB: Double?, capturedAt: Date
    ) throws -> SpeakerMeasurementLabSession {
        let mic = SpeakerOptimizerMicrophoneIdentity(deviceUID: "m", inputChannelIndex: 0, calibrationFingerprint: "c")
        let source: MultichannelCalibrationSource = .speaker(.frontLeft)
        let proto = SpeakerMeasurementLabProtocol(
            name: "Whole speaker",
            request: SpeakerMeasurementLabRequest(
                mode: .wholeSpeakerOnAxis, target: .acousticSource(source), geometry: SpeakerMeasurementLabGeometry(distanceMeters: 1)),
            excitationLevelDBFS: levelDB ?? -30)
        let crossover = try XCTUnwrap(plan.crossovers.first)
        let capture = SpeakerMeasurementLabCapture(
            protocolID: proto.id, repeatIndex: 0, capturedAt: capturedAt, playbackSystemID: UUID(), routingSignature: "r",
            microphone: mic, excitationLevelDBFS: levelDB, sampleRate: plan.sampleRate, source: source,
            impulseResponse: [0, 1, 0],
            transferFunction: RoomCorrectionFrequencyResponse(
                frequenciesHz: crossover.gridHz, magnitudeDB: crossover.afterDB, phaseRadians: nil),
            quality: RoomCorrectionMeasurementQuality(
                clipped: false, estimatedSNRDB: 50, sweepComplete: true, directArrivalSeconds: 0.003, usableLowHz: 100,
                usableHighHz: 18_000))
        return SpeakerMeasurementLabSession(
            playbackSystemID: capture.playbackSystemID, routingSignature: "r", microphone: mic, sampleRate: plan.sampleRate,
            protocols: [proto], captures: [capture], createdAt: capturedAt, modifiedAt: capturedAt)
    }

    func testVerifyNeedsEveryWayProtectedAndASweepInsideTheProtectedLevelRange() throws {
        let m = twoWayModel()
        for way in m.configuration.speakers[0].ways {
            m.editWay(way.id, speaker: m.configuration.speakers[0].id) { $0.limiter = RoutingLimiter() }
        }
        let p = try plan(m, rate: 48_000, offset: 0.0004, levelDB: 2, flipped: true)
        XCTAssertEqual(m.acceptAlignment(p), .applied)
        let record = try XCTUnwrap(m.alignmentRecord)
        let after = record.acceptedAt.addingTimeInterval(60)

        func verify(level: Double?) throws -> SpeakerRoutingAlignmentController {
            let session = try wholeSpeakerSession(plan: p, levelDB: level, capturedAt: after)
            let controller = SpeakerRoutingAlignmentController(model: m, sessions: { [session] })
            controller.verify()
            return controller
        }
        let good = try verify(level: -30)
        XCTAssertNil(good.refusal, "\(String(describing: good.refusal))")
        XCTAssertEqual(good.verdict?.passed, true)

        XCTAssertTrue(try verify(level: -12).refusal?.contains("between -48 and -24") ?? false, "a hot sweep is refused")
        XCTAssertTrue(try verify(level: nil).refusal?.contains("not recorded") ?? false, "an unrecorded level is refused")

        // A way with no limiter makes the whole-speaker measurement unprotected.
        let id = m.configuration.speakers[0].ways[1].id
        m.editWay(id, speaker: m.configuration.speakers[0].id) { $0.limiter = nil }
        let open = try verify(level: -30)
        XCTAssertNil(open.verdict)
        XCTAssertTrue(open.refusal?.contains("every driver is protected") ?? false, "\(String(describing: open.refusal))")
    }

    // MARK: Layout

    func testCardFitsBothScreenSizes() throws {
        let m = twoWayModel()
        let controller = SpeakerRoutingAlignmentController(model: m, sessions: { [] })
        let speaker = m.configuration.speakers[0]
        controller.suggest(speaker: speaker)
        for width in [1_280.0, 1_920.0] {
            let host = NSHostingView(rootView: ProductionRoutingAlignmentCard(model: m, controller: controller, speaker: speaker)
                .frame(width: width - 80))
            host.frame = NSRect(x: 0, y: 0, width: width - 80, height: 800)
            host.layoutSubtreeIfNeeded()
            XCTAssertLessThanOrEqual(host.fittingSize.width, width - 80 + 0.5, "card wider than the page at \(width)")
        }
    }
}
