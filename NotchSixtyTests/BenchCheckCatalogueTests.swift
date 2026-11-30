import AppKit
import SwiftUI
import XCTest
@testable import NotchSixty

/// E22 S0a: the bench check catalogue, the generalised campaign and the workspace card.
@MainActor
final class BenchCheckCatalogueTests: XCTestCase {
    private func catalogue() throws -> BenchCheckCatalogue {
        try BenchCheckCatalogue.loadBundled(bundle: Bundle(for: HardwareAcceptanceController.self))
    }

    private func check(_ type: BenchEvidenceType, in c: BenchCheckCatalogue) throws -> BenchCheck {
        try XCTUnwrap(c.checks.first { $0.evidenceType == type && $0.limit.kind != .ownerNumber }
            ?? c.checks.first { $0.evidenceType == type })
    }

    private func identity() -> HardwareAcceptanceCampaignIdentity {
        HardwareAcceptanceCampaignIdentity(
            commitSHA: "abcdef1234567", branch: "main", appVersion: "1.0", appBuild: "1", playbackSystemID: UUID())
    }

    private func scope() -> [HardwareAcceptanceCapability: HardwareAcceptanceScopeDecision] {
        Dictionary(uniqueKeysWithValues: HardwareAcceptanceCapability.allCases.map { ($0, .excluded(reason: "no kit")) })
    }

    private func result(_ id: String, _ outcome: BenchCheckOutcome = .passed, rate: Double? = nil,
                        measured: Double? = nil, note: String = "ok") -> BenchCheckResult {
        BenchCheckResult(checkID: id, outcome: outcome, measuredValue: measured, sampleRate: rate,
                         deviceUID: "modi-5", build: "1.0 (1) abcdef1", note: note,
                         waiverText: outcome == .waived ? "no kit" : nil)
    }

    private func tempStore() -> HardwareAcceptanceCampaignStore {
        HardwareAcceptanceCampaignStore(rootDirectory: FileManager.default.temporaryDirectory
            .appendingPathComponent("bench-\(UUID().uuidString)", isDirectory: true))
    }

    // MARK: Catalogue

    func testBundledCatalogueLoadsAndEveryEntryHasLimitClassAndSource() throws {
        let c = try catalogue()
        XCTAssertGreaterThan(c.checks.count, 150)
        XCTAssertEqual(Set(c.checks.map(\.id)).count, c.checks.count)
        for check in c.checks {
            XCTAssertFalse(check.source.isEmpty, check.id)
            XCTAssertFalse(check.limit.text.isEmpty, check.id)
            XCTAssertTrue(check.id.hasPrefix("E22-\(check.slice)-"), check.id)
            if !check.rates.isEmpty { XCTAssertTrue(check.rates.allSatisfy(BenchCheckCatalogue.standardRates.contains), check.id) }
        }
        for slice in ["S1", "S2", "S3", "S4", "S5", "S6", "S7", "S8", "S9", "S10", "S11", "S12", "S14"] {
            XCTAssertTrue(c.checks.contains { $0.slice == slice }, "slice \(slice) has checks")
        }
        XCTAssertTrue(c.checks.contains { $0.rates == BenchCheckCatalogue.standardRates })
    }

    func testValidationRejectsDuplicateIDsMissingLimitsAndBadSchema() throws {
        var c = try catalogue()
        var dup = c
        dup.checks.append(dup.checks[0])
        XCTAssertThrowsError(try dup.validated()) { XCTAssertEqual($0 as? BenchCheckCatalogueError, .duplicateID(c.checks[0].id)) }
        var noText = c
        noText.checks[0].limit.text = " "
        XCTAssertThrowsError(try noText.validated())
        var noSource = c
        noSource.checks[0].source = ""
        XCTAssertThrowsError(try noSource.validated())
        var noNumber = c
        let i = try XCTUnwrap(noNumber.checks.firstIndex { $0.limit.kind == .maxAbsDB })
        noNumber.checks[i].limit.maxValue = nil
        XCTAssertThrowsError(try noNumber.validated())
        c.schemaVersion = 99
        XCTAssertThrowsError(try c.validated()) { XCTAssertEqual($0 as? BenchCheckCatalogueError, .unsupportedSchema) }
        XCTAssertThrowsError(try BenchCheckCatalogue.decode(Data("nope".utf8))) {
            XCTAssertEqual($0 as? BenchCheckCatalogueError, .corrupt)
        }
    }

    func testVerdictPerCheckTypeAtEveryRate() throws {
        let c = try catalogue()
        for type in [BenchEvidenceType.clickOnEdit, .levelMatch, .predictionMatch, .latency, .longRun] {
            let check = try check(type, in: c)
            let max = try XCTUnwrap(check.limit.maxValue)
            let rates: [Double?] = check.isRateBound ? check.rates.map { Optional($0) } : [nil]
            for rate in rates {
                let dur = check.limit.minimumDurationSeconds ?? 0
                let good = type == .clickOnEdit ? max - 1 : max / 2
                let bad = type == .clickOnEdit ? max + 1 : max + 0.5
                XCTAssertEqual(BenchCheckCatalogue.verdict(for: check, measuredValue: good, durationSeconds: dur, sampleRate: rate), .pass, "\(type) \(rate ?? 0)")
                if case .fail = BenchCheckCatalogue.verdict(for: check, measuredValue: bad, durationSeconds: dur, sampleRate: rate) {} else {
                    XCTFail("\(type) at \(rate ?? 0) must fail beyond the limit")
                }
            }
        }
        let level = try check(.levelMatch, in: c)
        XCTAssertEqual(BenchCheckCatalogue.verdict(for: level, measuredValue: -0.2, sampleRate: 48_000), .pass)
        if case .fail = BenchCheckCatalogue.verdict(for: level, measuredValue: 0.21, sampleRate: 48_000) {} else { XCTFail("0.21 dB") }
        let long = try check(.longRun, in: c)
        if case .fail = BenchCheckCatalogue.verdict(for: long, measuredValue: 0, durationSeconds: 10, sampleRate: 48_000) {} else {
            XCTFail("a short run must fail")
        }
        if case .fail = BenchCheckCatalogue.verdict(for: long, measuredValue: 1, durationSeconds: 99_999, sampleRate: 48_000) {} else {
            XCTFail("one event must fail")
        }
        let cpu = try XCTUnwrap(c.checks.first { $0.limit.kind == .ownerNumber })
        let rate = cpu.rates.first
        XCTAssertEqual(BenchCheckCatalogue.verdict(for: cpu, measuredValue: 40, limitValue: 50, sampleRate: rate), .pass)
        if case .fail = BenchCheckCatalogue.verdict(for: cpu, measuredValue: 60, limitValue: 50, sampleRate: rate) {} else { XCTFail("cpu") }
        let ear = try check(.byEar, in: c)
        if case .needsJudgement = BenchCheckCatalogue.verdict(for: ear, measuredValue: nil, sampleRate: ear.rates.first) {} else { XCTFail("ear") }
        // A rate the check does not name is never judged as a pass.
        let rated = try XCTUnwrap(c.checks.first { $0.isRateBound && $0.limit.kind == .maxAbsDB })
        if case .needsJudgement = BenchCheckCatalogue.verdict(for: rated, measuredValue: 0, sampleRate: 12_345) {} else { XCTFail("rate") }
    }

    // MARK: Campaign

    func testCampaignRoundTripWithCheckResults() throws {
        let c = try catalogue()
        let store = tempStore()
        let campaign = HardwareAcceptanceCampaign(identity: identity(), scopeDecisions: scope())
        try store.create(campaign)
        let id = try XCTUnwrap(c.checks.first { $0.evidenceType == .byEar && $0.rates.isEmpty }).id
        let updated = try store.append(result(id), to: campaign.identity.id)
        let loaded = try XCTUnwrap(try store.load(campaign.identity.id))
        // Dates are stored to the millisecond, so compare what the file must keep exactly.
        XCTAssertEqual(loaded.checkResults.map(\.id), updated.checkResults.map(\.id))
        XCTAssertEqual(loaded.checkResults.map(\.checkID), updated.checkResults.map(\.checkID))
        XCTAssertEqual(loaded.scopeDecisions, updated.scopeDecisions)
        XCTAssertEqual(loaded.identity.id, updated.identity.id)
        XCTAssertEqual(loaded.checkResults.count, 1)
        XCTAssertEqual(loaded.schemaVersion, HardwareAcceptanceCampaign.currentSchemaVersion)
        XCTAssertThrowsError(try store.create(campaign)) { XCTAssertEqual($0 as? HardwareAcceptanceError, .campaignAlreadyExists) }
        XCTAssertThrowsError(try updated.appending(updated.checkResults[0])) {
            XCTAssertEqual($0 as? HardwareAcceptanceError, .duplicateObservation)
        }
        XCTAssertEqual(try HardwareAcceptanceCampaignStore.encoded(loaded).isEmpty, false)
    }

    func testVersionOneCampaignFileStillLoads() throws {
        let store = tempStore()
        var old = HardwareAcceptanceCampaign(schemaVersion: 1, identity: identity(), scopeDecisions: scope())
        old.schemaVersion = 1
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: HardwareAcceptanceCampaignStore.encoded(old)) as? [String: Any])
        json.removeValue(forKey: "checkResults")
        json["schemaVersion"] = 1
        try FileManager.default.createDirectory(at: store.rootDirectory, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: json).write(to: store.url(for: old.identity.id))
        let loaded = try XCTUnwrap(try store.load(old.identity.id))
        XCTAssertEqual(loaded.schemaVersion, 1)
        XCTAssertTrue(loaded.checkResults.isEmpty)
        XCTAssertEqual(try loaded.evaluate().statuses.count, HardwareAcceptanceGateID.allCases.count)
        // Appending a result moves the file to version 2 and keeps what was there.
        let moved = try store.append(result("E22-S1-01"), to: old.identity.id)
        XCTAssertEqual(moved.schemaVersion, HardwareAcceptanceCampaign.currentSchemaVersion)
    }

    func testVersionOneFileWithCheckResultsIsRefused() {
        var bad = HardwareAcceptanceCampaign(identity: identity(), scopeDecisions: scope(), checkResults: [result("E22-S1-01")])
        bad.schemaVersion = 1
        XCTAssertThrowsError(try bad.validated()) { XCTAssertEqual($0 as? HardwareAcceptanceError, .unsupportedSchema) }
    }

    func testWaiverNeedsTextAndPassNeedsDevice() {
        var w = result("E22-S1-01", .waived)
        w.waiverText = " "
        XCTAssertThrowsError(try w.validated())
        var p = result("E22-S1-01")
        p.deviceUID = ""
        XCTAssertThrowsError(try p.validated())
    }

    // MARK: Recording and status

    func testRecordingRefusesPassBeyondLimitAndUnknownRateAndMissingNote() throws {
        let c = try catalogue()
        let level = try XCTUnwrap(c.checks.first { $0.evidenceType == .levelMatch })
        XCTAssertThrowsError(try c.checkRecording(result(level.id, rate: 48_000, measured: 0.5)))
        XCTAssertThrowsError(try c.checkRecording(result(level.id, rate: 48_000, measured: nil)))
        XCTAssertThrowsError(try c.checkRecording(result(level.id, rate: nil, measured: 0.1))) {
            XCTAssertEqual($0 as? BenchCheckRecordingError, .rateNotInCheck)
        }
        XCTAssertThrowsError(try c.checkRecording(result(level.id, rate: 50_000, measured: 0.1)))
        XCTAssertNoThrow(try c.checkRecording(result(level.id, rate: 48_000, measured: 0.1)))
        XCTAssertNoThrow(try c.checkRecording(result(level.id, .failed, rate: 48_000, measured: 5)))
        let ear = try XCTUnwrap(c.checks.first { $0.limit.kind == .ownerNote && $0.rates.isEmpty })
        XCTAssertThrowsError(try c.checkRecording(result(ear.id, note: " "))) { XCTAssertEqual($0 as? BenchCheckRecordingError, .noteRequired) }
        XCTAssertNoThrow(try c.checkRecording(result(ear.id)))
        XCTAssertThrowsError(try c.checkRecording(result("E22-nope")))
    }

    func testStatusNeedsEveryRateAndNewestResultDecides() throws {
        let c = try catalogue()
        let check = try XCTUnwrap(c.checks.first { $0.rates == BenchCheckCatalogue.standardRates && $0.limit.kind == .maxAbsDB })
        var results: [BenchCheckResult] = []
        XCTAssertEqual(c.status(of: check, in: results), .missing)
        for rate in BenchCheckCatalogue.standardRates.dropLast() {
            results.append(result(check.id, rate: rate, measured: 0.1))
        }
        XCTAssertEqual(c.status(of: check, in: results), .partial(missingRates: [384_000]))
        var fail = result(check.id, .failed, rate: 384_000, measured: 9)
        results.append(fail)
        XCTAssertEqual(c.status(of: check, in: results), .failed)
        fail.id = UUID()
        fail.outcome = .passed
        fail.measuredValue = 0.1
        fail.recordedAt = Date().addingTimeInterval(5)
        results.append(fail)
        XCTAssertEqual(c.status(of: check, in: results), .passed)
        let waived = BenchCheckResult(checkID: check.id, outcome: .waived, deviceUID: "", build: "b", note: "", waiverText: "no kit")
        XCTAssertEqual(c.status(of: check, in: [waived]), .waived)
    }

    func testControllerRecordsThroughTheStoreAndRefusesBadPass() throws {
        let c = try catalogue()
        let controller = HardwareAcceptanceController(store: tempStore())
        try controller.createCampaign(identity: identity(), scopeDecisions: scope())
        let level = try XCTUnwrap(c.checks.first { $0.evidenceType == .levelMatch })
        XCTAssertThrowsError(try controller.recordCheckResult(result(level.id, rate: 48_000, measured: 3)))
        XCTAssertEqual(controller.campaign?.checkResults.count, 0)
        try controller.recordCheckResult(result(level.id, rate: 48_000, measured: 0.1))
        XCTAssertEqual(controller.campaign?.checkResults.count, 1)
        XCTAssertEqual(controller.checkStatus(level), .partial(missingRates: BenchCheckCatalogue.standardRates.filter { $0 != 48_000 }))
    }

    // MARK: Layout (AGENTS.md section 13)

    @MainActor func testBenchKitCardFitsAtTwoSizes() throws {
        let controller = HardwareAcceptanceController(store: tempStore())
        try controller.createCampaign(identity: identity(), scopeDecisions: scope())
        let campaign = try XCTUnwrap(controller.campaign)
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            // G2: SwiftUI rows report their frames through `BenchRowFramesKey`, so pickers, buttons and text rows are
            // checked as well as the AppKit controls.
            var rows: [String: CGRect] = [:]
            let page = HostedPage(
                ProductionPageContainer {
                    VStack {
                        ProductionBenchKitCard(acceptance: controller, campaign: campaign)
                        ProductionLoopbackProbeCard(capture: NoCapture())
                    }
                }
                .onPreferenceChange(BenchRowFramesKey.self) { rows = $0 }, size: size)
            XCTAssertNotNil(controller.catalogue, controller.catalogueError ?? "catalogue loads")
            XCTAssertLessThanOrEqual(page.hosting.fittingSize.width, size.width + 0.5, "card fitting width at \(size.width)")
            for control in page.controls {
                let frame = control.view.convert(control.view.bounds, to: page.hosting)
                XCTAssertGreaterThanOrEqual(frame.minX, -0.5, "\(control.label) at \(size.width)")
                XCTAssertLessThanOrEqual(frame.maxX, size.width + 0.5, "\(control.label) at \(size.width)")
            }
            for name in ["bench.filters", "bench.checkList", "bench.export", "loopback.note", "loopback.fields", "loopback.buttons"] {
                let frame = try XCTUnwrap(rows[name], "row \(name) reports a frame at \(size.width)")
                XCTAssertGreaterThan(frame.width, 0, name)
                XCTAssertGreaterThanOrEqual(frame.minX, -0.5, "\(name) at \(size.width)")
                XCTAssertLessThanOrEqual(frame.maxX, size.width + 0.5, "\(name) at \(size.width)")
            }
        }
    }

    @MainActor private final class NoCapture: LoopbackCapturing {
        func start(device: AudioInputDevice, channels: [Int]) throws {}
        func stop() -> LoopbackCapture { LoopbackCapture(sampleRate: 48_000, channels: [], overrunFrames: 0) }
    }
}
