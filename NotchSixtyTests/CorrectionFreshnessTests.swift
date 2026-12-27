import SwiftUI
import XCTest
@testable import NotchSixty

/// E30 S3 (`e30.everyday`): correction freshness. The model is pure value logic; the wiring tests cover the stamp on
/// new designs, the summary copy, the Dashboard line and the page row.
@MainActor
final class CorrectionFreshnessTests: XCTestCase {
    private struct OutputCatalogFixture: OutputDeviceCataloging {
        func outputDevices() throws -> [AudioOutputDevice] { [] }
    }

    private let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()
    private let measured = Date(timeIntervalSince1970: 1_700_000_000)
    private var roots: [URL] = []

    override func tearDown() async throws {
        for root in roots { try? FileManager.default.removeItem(at: root) }
        roots = []
        ProductProcessEnvironment.preferences.removeObject(forKey: CorrectionFreshnessSettings.defaultsKey)
    }

    private func context(_ uid: String? = "dac-1", routing: UInt64 = 1, arrangement: UInt64 = 2) -> MeasurementContext {
        MeasurementContext(outputUID: uid, routing: routing, arrangement: arrangement)
    }

    private func summary(context: MeasurementContext?) -> RoomCorrectionCalibrationSummary {
        RoomCorrectionCalibrationSummary(
            projectID: UUID(), activeDesignID: UUID(), measurementDate: measured, designDate: measured.addingTimeInterval(60),
            positionCount: 3, correctionLowHz: 30, correctionHighHz: 300, targetName: "Flat", smoothingOctaves: 0.2,
            maximumBoostDB: 4, maximumCutDB: 8, recommendedHeadroomDB: 2, algorithmVersion: "t", measurementContext: context)
    }

    private func report(_ s: RoomCorrectionCalibrationSummary?, now: Date, current: MeasurementContext?, months: Int)
        -> CorrectionFreshnessReport {
        CorrectionFreshness.report(summary: s, current: current, intervalMonths: months, now: now, calendar: calendar)
    }

    // MARK: model

    func testOutputRoutingAndArrangementChangesAreStaleWhenTheReminderIsOn() {
        let s = summary(context: context())
        let soon = measured.addingTimeInterval(86_400)
        XCTAssertFalse(report(s, now: soon, current: context(), months: 3).isStale)
        XCTAssertEqual(report(s, now: soon, current: context("dac-2"), months: 3).reasons, ["the output device changed"])
        XCTAssertEqual(report(s, now: soon, current: context(routing: 9), months: 3).reasons, ["the output routing changed"])
        XCTAssertEqual(
            report(s, now: soon, current: context(arrangement: 9), months: 3).reasons, ["the speaker arrangement changed"])
        XCTAssertEqual(report(s, now: soon, current: context("x", routing: 9, arrangement: 9), months: 3).reasons.count, 3)
    }

    func testReminderOffShowsAgeButNoNote() {
        let s = summary(context: context())
        let late = measured.addingTimeInterval(86_400 * 800)
        let r = report(s, now: late, current: context("other"), months: 0)
        XCTAssertFalse(r.isStale)
        XCTAssertNil(r.note)
        XCTAssertEqual(r.ageText, "Measured 2 years ago")
    }

    func testAgeAloneMakesItStaleAtTheInterval() {
        let s = summary(context: nil)
        let day = 86_400.0
        XCTAssertFalse(report(s, now: measured.addingTimeInterval(day * 80), current: nil, months: 3).isStale)
        let r = report(s, now: measured.addingTimeInterval(day * 100), current: nil, months: 3)
        XCTAssertEqual(r.reasons, ["it was measured more than 3 months ago"])
        XCTAssertTrue(r.note?.contains("may be out of date") == true)
        XCTAssertFalse(report(s, now: measured.addingTimeInterval(day * 100), current: nil, months: 6).isStale)
        XCTAssertTrue(report(s, now: measured.addingTimeInterval(day * 400), current: nil, months: 12).isStale)
    }

    func testOlderDesignsWithoutAContextShowAgeOnly() {
        let r = report(summary(context: nil), now: measured.addingTimeInterval(86_400 * 3), current: context("anything"), months: 3)
        XCTAssertFalse(r.isStale, "no recorded context, so no change can be named")
        XCTAssertEqual(r.ageText, "Measured 3 days ago")
        XCTAssertEqual(report(nil, now: measured, current: nil, months: 3), CorrectionFreshnessReport(ageText: nil, reasons: []))
    }

    func testAgeWording() {
        let day = 86_400.0
        func age(_ days: Double) -> String { CorrectionFreshness.ageText(from: measured, now: measured.addingTimeInterval(day * days), calendar: calendar) }
        XCTAssertEqual(age(0), "Measured today")
        XCTAssertEqual(age(1), "Measured 1 day ago")
        XCTAssertEqual(age(40), "Measured 1 month ago")
        XCTAssertEqual(age(200), "Measured 6 months ago")
        XCTAssertEqual(age(400), "Measured 1 year ago")
    }

    func testTheContextCarriesNoRateOrVolume() {
        XCTAssertEqual(Set(Mirror(reflecting: context()).children.compactMap(\.label)), ["outputUID", "routing", "arrangement"])
    }

    func testSettingReadsOnlyTheOfferedChoicesAndDefaultsOff() {
        let defaults = UserDefaults(suiteName: testSuiteName("E30S3-\(UUID().uuidString)"))!
        XCTAssertEqual(CorrectionFreshnessSettings.months(defaults), 0)
        for m in [3, 6, 12] {
            defaults.set(m, forKey: CorrectionFreshnessSettings.defaultsKey)
            XCTAssertEqual(CorrectionFreshnessSettings.months(defaults), m)
        }
        defaults.set(5, forKey: CorrectionFreshnessSettings.defaultsKey)
        XCTAssertEqual(CorrectionFreshnessSettings.months(defaults), 0)
    }

    func testStoredSummaryDecodesWithAndWithoutAContext() throws {
        let old = summary(context: nil)
        let data = try JSONEncoder().encode(old)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("measurementContext"))
        XCTAssertNil(try JSONDecoder().decode(RoomCorrectionCalibrationSummary.self, from: data).measurementContext)
        let new = summary(context: context())
        XCTAssertEqual(
            try JSONDecoder().decode(RoomCorrectionCalibrationSummary.self, from: JSONEncoder().encode(new)).measurementContext,
            context())
    }

    // MARK: stamping

    private func makeProfiles() -> ProductProfileController {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("NotchSixty-E30S3-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        roots.append(root)
        return ProductProfileController(
            engine: AudioIOEngine(deviceCatalog: OutputCatalogFixture()), storageURL: root.appendingPathComponent("profiles-v1.json"))
    }

    /// The stamp comes from the live system and ignores trims and rate: the output UID is the one input a test can move.
    func testTheLiveContextFollowsTheStamp() {
        let profiles = makeProfiles()
        let stamp = profiles.currentCalibrationStamp()
        let live = MeasurementContext(stamp: stamp)
        XCTAssertEqual(live.outputUID, stamp.outputUID)
        XCTAssertEqual(live.routing, stamp.routing)
        XCTAssertEqual(live.arrangement, stamp.arrangement)
        XCTAssertEqual(live, MeasurementContext(stamp: profiles.currentCalibrationStamp()))
    }

    // MARK: Dashboard

    func testDashboardShowsTheNoteAsAnAttentionItemThatOpensRoomCorrection() {
        var i = DashboardInputs()
        XCTAssertFalse(DashboardModel.attention(i).contains { $0.kind == .correctionFreshness })
        i.correctionFreshnessNote = "This room correction may be out of date: the output device changed. Consider measuring again."
        let item = DashboardModel.attention(i).first { $0.kind == .correctionFreshness }
        XCTAssertEqual(item?.destination.section, .roomCorrection)
        XCTAssertEqual(item?.isWarning, false)
        XCTAssertTrue(item?.text.contains("output device changed") == true)
    }

    // MARK: page row

    private func assertRowFits(width: CGFloat, height: CGFloat, file: StaticString = #filePath, line: UInt = #line) {
        ProductProcessEnvironment.preferences.set(3, forKey: CorrectionFreshnessSettings.defaultsKey)
        let page = HostedPage(
            RoomCorrectionFreshnessRow(summary: summary(context: context("elsewhere")), profiles: makeProfiles()),
            size: CGSize(width: width, height: height))
        // The menu picker is drawn by SwiftUI and is not an AppKit control the harness can see (E30 G1), so the check is
        // on the laid-out size: the row reflows and never asks for more than the page width.
        page.hosting.layoutSubtreeIfNeeded()
        let fitting = page.hosting.fittingSize
        XCTAssertGreaterThan(fitting.height, 10, "the row is laid out", file: file, line: line)
        XCTAssertLessThanOrEqual(fitting.width, width + 0.5, "the row asks for more than the page width \(width)", file: file, line: line)
    }

    func testRowFitsAt1280x800() { assertRowFits(width: 1_280, height: 800) }

    func testRowFitsAt1920x1000() { assertRowFits(width: 1_920, height: 1_000) }

    /// G6: the menu stays inside the page and the note follows the stored choice while the row is on show, at both sizes.
    func testTheNoteFollowsTheReminderOnTheHostedRow() {
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            ProductProcessEnvironment.preferences.set(0, forKey: CorrectionFreshnessSettings.defaultsKey)
            let page = HostedPage(
                RoomCorrectionFreshnessRow(summary: summary(context: context("elsewhere")), profiles: makeProfiles()), size: size)
            XCTAssertEqual(page.drawnControls.count, 1, "the reminder menu")
            for months in [0, 3, 6, 0] {
                ProductProcessEnvironment.preferences.set(months, forKey: CorrectionFreshnessSettings.defaultsKey)
                page.settle()
                let note = page.selectableTexts.first { $0.text.hasPrefix("This room correction may be out of date") }
                XCTAssertEqual(note != nil, months > 0, "\(months) months")
                for view in page.drawnControls + (note.map { [$0.view] } ?? []) {
                    let frame = page.frame(view)
                    XCTAssertGreaterThanOrEqual(frame.minX, 0)
                    XCTAssertLessThanOrEqual(frame.maxX, size.width)
                }
            }
        }
    }
}
