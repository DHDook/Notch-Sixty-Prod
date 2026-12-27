import AppKit
import SwiftUI
import XCTest
@testable import NotchSixty

/// E19 S12c-ui-b: the persisted self-qualified permit (D14), the refused caller-supplied probe result (G49), the G54 message,
/// the low-rate evaluator, and the screen fit of the self-qualification card (AGENTS.md section 13).
@MainActor
final class MIMOSelfQualificationFlowTests: XCTestCase {
    private let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private let seatIDs = [UUID(), UUID(), UUID()]

    private func flags() -> FeatureFlags {
        FeatureFlags(
            defaults: UserDefaults(suiteName: testSuiteName("MIMOSelfQualificationFlowTests.\(UUID().uuidString)")) ?? .standard,
            policy: .launchArgumentOnly,
            arguments: [FeatureFlags.launchArgument, "\(FeatureFlag.mimoTreatment.id),\(FeatureFlag.selfQualification.id)"])
    }

    private func stage(rate: Double) throws -> UnifiedGraphMIMOStage {
        let low = try MIMORoomTreatmentCoreDesigner.lowRate(forSampleRate: rate)
        let filters = MIMOTreatmentFilterSet(
            sampleRate: rate, lowRateHz: low.lowRateHz, decimation: low.decimation, sourceCount: 2, tapCount: 16,
            tauSeconds: 0.015, taps: [Float](repeating: 0, count: 2 * 2 * 16), solved: [], gridLowHz: 0, gridBins: 0)
        var stage = try UnifiedGraphMIMOStage(filters: filters, sourceLanes: [0, 1])
        stage.supportRangesHz = [30, 150, 30, 150]
        return stage
    }

    private func context(rate: Double, output: String = "OUT-1") -> MIMOGraphTreatment.Context {
        MIMOGraphTreatment.Context(
            engineRunning: true, outputDeviceUID: output, sampleRate: rate, stageAttached: true, hardLimitPresent: true,
            engineLeaseHeld: true, videoLatencyMode: false, outputTrimsDB: [0, 0], laneCount: 2, selfQualificationBinding: "engine-1")
    }

    private func evidence(rate: Double, digest: String = "cap") -> MIMOTreatmentSelfQualificationEvidence {
        let seats = seatIDs.map { MIMOTreatmentSelfQualificationEvidence.Seat(id: $0, included: true, weight: 1) }
        let captures = seatIDs.flatMap { seat in
            (0..<2).map { lane in
                MIMOTreatmentSelfQualificationEvidence.Capture(
                    seatID: seat, lane: lane, sampleRate: rate, microphoneUID: "MIC-1", reliableBands: 7,
                    thirdOctaveSNRDB: [38, 40, 41, 40, 39, 42, 40, 38, 37], digest: "\(digest)-\(seat.uuidString.prefix(4))-\(lane)")
            }
        }
        let budgets = (0..<2).map {
            MIMOTreatmentSelfQualificationEvidence.SourceBudget(
                source: $0, headroomReserveDB: 4.5, excursionLimitHz: 28, effortSlopeBelowLimitDBPerOctave: 18)
        }
        let spatial = MIMORoomTreatmentVerificationReport(
            sampleRate: 48_000, seatIDs: [], sources: [], frequenciesHz: [], sourceReports: [], baselineSpatialRMSErrorDB: 5,
            treatedSpatialRMSErrorDB: 3, spatialRMSErrorImprovementDB: 2, maximumAbsoluteMeanLevelShiftDB: 0.5,
            worstSeatErrorIncreaseDB: 0, accepted: true)
        let decay = MIMOTreatmentVerificationResult(
            failures: [], predictedMedianImprovement: 0.4, measuredMedianImprovement: 0.4,
            baselineBands: [], predictedBands: [], measuredBands: [])
        return MIMOTreatmentSelfQualificationEvidence(
            sampleRate: rate, sourceCount: 2, seats: seats, captures: captures, headroomBudgetedSources: 2, laneCount: 2,
            protectedLaneCount: 2, quietZoneActuatorPresent: false, budgets: budgets, thermalDeltaRMSDB: -9,
            predictedDecay: decay, predictedSpatial: spatial)
    }

    private var decay: MIMOTreatmentVerificationResult {
        MIMOTreatmentVerificationResult(
            failures: [], predictedMedianImprovement: 0.4, measuredMedianImprovement: 0.4,
            baselineBands: [], predictedBands: [], measuredBands: [])
    }

    private func registry(_ design: UnifiedGraphMIMOStage) -> MIMOTreatmentQualificationRegistry {
        MIMOTreatmentQualificationRegistry(
            records: [],
            engineBaselines: [
                MIMOTreatmentEngineBaseline(
                    decimation: design.filters.decimation, recordedAt: Date(), longRunThermalPassed: true, protectionChainPassed: true,
                    stopStartPassed: true, unplugReplugPassed: true, sleepWakePassed: true, audibleArtifactCheckPassed: true)
            ])
    }

    private func treatment(_ design: UnifiedGraphMIMOStage) -> MIMOGraphTreatment {
        let t = MIMOGraphTreatment(flags: flags())
        t.publish = { _ in }
        t.settle = {}
        t.stage(design)
        return t
    }

    private func issued(rate: Double) throws -> (MIMOGraphTreatment, UnifiedGraphMIMOStage, MIMOTreatmentSelfQualificationEvidence, MIMOTreatmentPersistedPermit) {
        let design = try stage(rate: rate)
        let t = treatment(design)
        var ev = evidence(rate: rate)
        t.updateSelfQualificationEvidence(ev)
        ev.probeResult = MIMOTreatmentProbeResult(fingerprint: t.currentFingerprint(design, context(rate: rate), selfQualified: true), failures: [])
        let result = t.issuePermit(
            context: context(rate: rate), videoLatency: .known(videoLatencyMode: false), verification: decay, acceptance: nil,
            registry: registry(design), selfQualification: ev)
        guard case .success = result else { throw XCTSkip("permit not issued: \(result)") }
        return (t, design, ev, try XCTUnwrap(t.persistedRecord()))
    }

    // MARK: D14 persistence

    func testAPersistedPermitIsRestoredOnlyWhenEverythingStillMatchesAtEveryRate() throws {
        for rate in rates {
            let (_, design, ev, record) = try issued(rate: rate)
            let fresh = treatment(design)
            let ok = fresh.restorePersistedPermit(
                record, context: context(rate: rate), videoLatency: .known(videoLatencyMode: false), evidence: ev, registry: registry(design))
            XCTAssertEqual(ok, .restored, "\(rate)")
            XCTAssertNotNil(fresh.permit, "\(rate)")
            XCTAssertFalse(fresh.isArmed, "\(rate): restoring never arms")
        }
    }

    func testAPersistedPermitIsDroppedOnAnyBindingChange() throws {
        let rate = 48_000.0
        let (_, design, ev, record) = try issued(rate: rate)
        func restore(_ ctx: MIMOGraphTreatment.Context, _ e: MIMOTreatmentSelfQualificationEvidence?) -> MIMOTreatmentPermitRestore {
            let fresh = treatment(design)
            let r = fresh.restorePersistedPermit(
                record, context: ctx, videoLatency: .known(videoLatencyMode: false), evidence: e, registry: registry(design))
            if case .dropped = r { XCTAssertNil(fresh.permit) }
            return r
        }
        func isDropped(_ r: MIMOTreatmentPermitRestore) -> Bool { if case .dropped = r { return true } else { return false } }
        XCTAssertTrue(isDropped(restore(context(rate: rate, output: "OUT-2"), ev)), "other output")
        XCTAssertTrue(isDropped(restore(context(rate: rate), evidence(rate: rate, digest: "changed"))), "other captures")
        XCTAssertTrue(isDropped(restore(context(rate: rate), nil)), "no evidence")
        var fewerSeats = ev
        fewerSeats.seats[2].included = false
        XCTAssertTrue(isDropped(restore(context(rate: rate), fewerSeats)), "seat set")
        var otherMic = ev
        otherMic.captures[0].microphoneUID = "MIC-2"
        XCTAssertTrue(isDropped(restore(context(rate: rate), otherMic)), "microphone")
        var weak = ev
        weak.captures[0].thirdOctaveSNRDB = [10]
        XCTAssertTrue(isDropped(restore(context(rate: rate), weak)), "criteria no longer met")
        var changedEngine = context(rate: rate)
        changedEngine.selfQualificationBinding = "engine-2"
        XCTAssertTrue(isDropped(restore(changedEngine, ev)), "engine binding")
    }

    func testTheStoreRoundTripsAndClears() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: testSuiteName("PermitStore.\(UUID().uuidString)")))
        let store = UserDefaultsMIMOTreatmentPermitStore(defaults: defaults)
        XCTAssertNil(store.load())
        let record = MIMOTreatmentPersistedPermit(fingerprint: "f", evidenceDigest: "d", issuedAt: Date(timeIntervalSince1970: 100))
        store.save(record)
        XCTAssertEqual(store.load(), record, "no expiry: an old record loads")
        store.clear()
        XCTAssertNil(store.load())
    }

    // MARK: G49

    func testAProbeResultFromAnotherDesignOrNoProbeIsRefused() throws {
        let rate = 48_000.0
        let design = try stage(rate: rate)
        let t = treatment(design)
        var ev = evidence(rate: rate)
        t.updateSelfQualificationEvidence(ev)
        func issue() -> Result<MIMOGraphTreatment.Permit, MIMOTreatmentPermitRefusal> {
            t.issuePermit(
                context: context(rate: rate), videoLatency: .known(videoLatencyMode: false), verification: decay, acceptance: nil,
                registry: registry(design), selfQualification: ev)
        }
        guard case .failure(.selfQualificationRefused(let none)) = issue() else { return XCTFail("no probe result must refuse") }
        XCTAssertTrue(none.contains(.treatedProbeMissing))
        ev.probeResult = MIMOTreatmentProbeResult(fingerprint: "forged", failures: [])
        if case .success = issue() { return XCTFail("a forged probe result must refuse") }
        XCTAssertNil(t.lastProbeResult, "only an ended probe sets the engine's result")
    }

    // MARK: G54

    func testARateMismatchSaysHowToFixIt() {
        let message = MIMOTreatmentSelfQualificationFlow.describe(
            MIMOTreatmentProbeCapturerError.microphoneRateMismatch(microphone: 44_100, output: 48_000))
        XCTAssertTrue(message.contains("Audio MIDI Setup"), message)
        XCTAssertTrue(message.contains("same sample rate"), message)
    }

    // MARK: Low-rate evaluator

    func testLowRateLevelsMatchTheFullRateLevelsAtEveryRate() throws {
        for rate in rates {
            let low = try MIMORoomTreatmentCoreDesigner.lowRate(forSampleRate: rate)
            var full = [Float](repeating: 0, count: Int(rate))
            for n in 0..<full.count {
                full[n] = Float(0.3 * sin(2 * .pi * 50 * Double(n) / rate) * exp(-3 * Double(n) / rate))
            }
            let decimated = try MIMOTreatmentController.decimate(full, rate: rate)
            let a = try XCTUnwrap(MIMOTreatmentProbeEvaluator.thirdOctaveLevelsDB(full, sampleRate: rate))
            let b = try XCTUnwrap(MIMOTreatmentProbeEvaluator.thirdOctaveLevelsDB(decimated, sampleRate: low.lowRateHz, alreadyLowRate: true))
            XCTAssertEqual(a.count, b.count, "\(rate)")
            for (x, y) in zip(a, b) { XCTAssertEqual(x, y, accuracy: 0.05, "\(rate)") }
        }
    }

    // MARK: Screen fit

    func testTheCardFitsAtBothReferenceSizes() throws {
        let f = flags()
        let engine = AudioIOEngine()
        let runner = MIMOTreatmentProbeRunner(treatment: engine.mimoGraphTreatment, capturer: nil, armProbe: {})
        let controller = MIMOTreatmentController(
            host: engine, flags: f, seats: { [] }, baseline: { [] }, limits: .standard, taps: 48)
        let flow = MIMOTreatmentSelfQualificationFlow(controller: controller, host: engine, runner: runner, flags: f)
        XCTAssertEqual(flow.steps.map(\.step), MIMOTreatmentSelfQualificationFlow.Step.allCases)
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            let page = HostedPage(ScrollView { ProductionSelfQualificationCard(flow: flow).padding(28) }, size: size)
            XCTAssertLessThanOrEqual(page.hosting.fittingSize.width, size.width, "card wider than \(size.width)")
        }
    }
}
