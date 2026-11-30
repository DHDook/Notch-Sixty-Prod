import AppKit
import PDFKit
import SwiftUI
import XCTest
@testable import NotchSixty

/// E12 S17 (G20 summary part): the calibration summary's content, its PDF and its page fit.
@MainActor
final class SystemCalibrationSummaryTests: XCTestCase {
    private let flags = FeatureFlags()

    override func tearDown() {
        flags.resetOverrides()
        super.tearDown()
    }

    private func correction(design: UUID) -> RoomCorrectionCalibrationSummary {
        RoomCorrectionCalibrationSummary(
            projectID: UUID(), activeDesignID: design, designDate: Date(timeIntervalSince1970: 1_000),
            positionCount: 2, correctionLowHz: 20, correctionHighHz: 300, targetName: "Warm",
            smoothingOctaves: 1.0 / 6, maximumBoostDB: 3, maximumCutDB: 12,
            recommendedHeadroomDB: 6, algorithmVersion: "t")
    }

    private func inputs(design: UUID = UUID(), verified: Bool = true) -> SystemCalibrationSummaryInputs {
        var i = SystemCalibrationSummaryInputs(generated: Date(timeIntervalSince1970: 2_000))
        i.profileName = "Lounge"
        i.outputName = "Studio DAC"
        i.arrangement = "2 speakers and 1 subwoofer."
        i.microphoneKnown = true
        i.microphoneName = "UMIK-1"
        i.calibrationFile = "umik.txt"
        i.measurementDate = Date(timeIntervalSince1970: 500)
        i.seats = [
            SystemCalibrationSeat(
                name: "Main seat", included: true,
                verdict: MeasurementVerdict(level: .good, reason: "Clean sweep."),
                rmsErrorBeforeDB: 6.2, rmsErrorAfterDB: 1.4),
            SystemCalibrationSeat(name: "Sofa", included: false, verdict: nil),
        ]
        i.alignmentLines = ["Left: +1.5 dB, 0.30 ms"]
        i.bassLine = "Crossover at 80 Hz, LR4."
        i.correction = correction(design: design)
        if verified {
            i.verifiedDesignID = design
            i.verifiedDate = Date(timeIntervalSince1970: 1_500)
        }
        return i
    }

    private func text(_ s: SystemCalibrationSummary) -> String { s.plainText }

    func testVerifiedSummaryCarriesEveryStoredValue() {
        let s = SystemCalibrationSummary.make(inputs())
        let t = text(s)
        XCTAssertEqual(s.status, "Calibrated and verified")
        XCTAssertTrue(s.notices.isEmpty)
        for expected in ["Lounge", "Studio DAC", "UMIK-1", "umik.txt", "1 of 2 used", "Left: +1.5 dB, 0.30 ms",
                         "Crossover at 80 Hz", "Warm", "20 to 300 Hz", "3.0 dB boost, 12.0 dB cut",
                         "Clean sweep.", "6.2 dB before, 1.4 dB after", "Sofa", "left out", "Passed on"] {
            XCTAssertTrue(t.contains(expected), "missing \(expected) in\n\(t)")
        }
    }

    func testUnverifiedAndNoCorrectionSaySo() {
        let unverified = SystemCalibrationSummary.make(inputs(verified: false))
        XCTAssertEqual(unverified.status, "Calibrated, not verified")
        XCTAssertTrue(unverified.notices.contains { $0.contains("no passing verification") })
        XCTAssertTrue(text(unverified).contains("Not verified"))

        let none = SystemCalibrationSummary.make(SystemCalibrationSummaryInputs(generated: Date()))
        XCTAssertEqual(none.status, "Not calibrated")
        XCTAssertTrue(none.notices.contains { $0.contains("no room correction") })
        XCTAssertTrue(text(none).contains("Microphone: Not recorded"))
    }

    func testOutOfDateNamesTheReason() {
        var i = inputs()
        i.outOfDate = [.output, .moved]
        let s = SystemCalibrationSummary.make(i)
        XCTAssertTrue(s.status.hasSuffix("out of date"))
        XCTAssertTrue(s.notices.contains { $0.contains("the output device changed") && $0.contains("you said something moved") })
    }

    func testNoCalibrationFileStatesTheLimit() {
        var i = inputs()
        i.calibrationFile = nil
        i.correctionLimitHz = 500
        let t = text(SystemCalibrationSummary.make(i))
        XCTAssertTrue(t.contains("Calibration file: None"))
        XCTAssertTrue(t.contains("stops at 500 Hz"))
    }

    func testPDFIsNonEmptyHasTheSameValuesAndPaginates() throws {
        var i = inputs()
        i.seats = (1...120).map { SystemCalibrationSeat(name: "Seat \($0)", included: true, verdict: nil) }
        let s = SystemCalibrationSummary.make(i)
        let document = try XCTUnwrap(PDFDocument(data: SystemCalibrationSummaryPDF.render(s)))
        XCTAssertGreaterThan(document.pageCount, 1)
        let pdfText = try XCTUnwrap(document.string)
        for expected in ["Calibration summary", "Calibrated and verified", "UMIK-1", "umik.txt", "Warm", "Seat 120"] {
            XCTAssertTrue(pdfText.contains(expected), "PDF is missing \(expected)")
        }
    }

    func testPDFSaysWhenUnverified() throws {
        let s = SystemCalibrationSummary.make(inputs(verified: false))
        let document = try XCTUnwrap(PDFDocument(data: SystemCalibrationSummaryPDF.render(s)))
        XCTAssertTrue(try XCTUnwrap(document.string).contains("no passing verification"))
    }

    func testLiveInputsReadTheProfileAndStayPlainWithoutAProject() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("s17-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = AudioIOEngine()
        let profiles = ProductProfileController(engine: engine, storageURL: root.appendingPathComponent("profiles.json"))
        _ = profiles.saveCurrentSystemProfile(named: "Den")
        let live = SystemCalibrationSummaryInputs.make(engine: engine, profiles: profiles, projects: nil)
        XCTAssertEqual(live.profileName, "Den")
        XCTAssertNil(live.correction)
        XCTAssertTrue(live.seats.isEmpty)
        XCTAssertTrue(SystemCalibrationSummary.make(live).notices.contains { $0.contains("no room correction") })
    }

    func testSummaryPageFitsAtBothReferenceSizes() throws {
        let s = SystemCalibrationSummary.make(inputs(verified: false))
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            let page = HostedPage(SystemCalibrationSummaryView(summary: s, close: {}), size: size)
            // SwiftUI draws the buttons itself, so check the layout: the page asks for no more width than the
            // window gives it, and no scroll area has content wider than itself.
            XCTAssertLessThanOrEqual(page.hosting.fittingSize.width, size.width + 0.5, "page wider than \(size.width)")
            var scrolls = 0
            func walk(_ v: NSView) {
                if let scroll = v as? NSScrollView, let document = scroll.documentView {
                    scrolls += 1
                    XCTAssertLessThanOrEqual(document.frame.width, scroll.contentView.bounds.width + 0.5, "sideways scroll at \(size.width)")
                }
                v.subviews.forEach(walk)
            }
            walk(page.hosting)
            XCTAssertGreaterThan(scrolls, 0)
        }
    }

    // MARK: E12 S18 (G93) before and after curves

    private func curve(_ scale: Double = 1) -> SystemCalibrationCurve {
        let f = (0..<32).map { 20 * pow(15, Double($0) / 31) }
        return SystemCalibrationCurve(
            frequenciesHz: f, beforeDB: f.indices.map { 6 * scale * sin(Double($0) / 3) }, afterDB: f.indices.map { 1 * sin(Double($0)) })!
    }

    func testCurveRejectsMismatchedOrNonFiniteData() {
        XCTAssertNil(SystemCalibrationCurve(frequenciesHz: [20, 40], beforeDB: [1], afterDB: [1, 2]))
        XCTAssertNil(SystemCalibrationCurve(frequenciesHz: [20, 40], beforeDB: [1, .nan], afterDB: [1, 2]))
        XCTAssertNil(SystemCalibrationCurve(frequenciesHz: [20], beforeDB: [1], afterDB: [1]))
        XCTAssertEqual(curve().verticalLimitDB, 6)
        XCTAssertEqual(curve(3).verticalLimitDB, 18)
    }

    func testSummaryDrawsOnlyIncludedSeatsThatHaveCurves() {
        var i = inputs()
        i.seats[0].curve = curve()
        i.seats[1].curve = curve()   // "Sofa" is left out
        let s = SystemCalibrationSummary.make(i)
        XCTAssertEqual(s.curves.map(\.seat), ["Main seat"])
        XCTAssertTrue(s.plainText.contains("Distance from target over frequency"))
        XCTAssertTrue(SystemCalibrationSummary.make(inputs()).curves.isEmpty)
    }

    func testGeometryStaysInsideThePlotAndIsLogSpaced() {
        let c = curve(10)   // clipped to the scale
        let rect = CGRect(x: 10, y: 20, width: 300, height: 100)
        for series in [SystemCalibrationCurveGeometry.Series.before, .after] {
            let p = SystemCalibrationCurveGeometry.points(c, series, in: rect)
            XCTAssertEqual(p.count, c.frequenciesHz.count)
            XCTAssertEqual(p.first?.x ?? 0, rect.minX, accuracy: 1e-6)
            XCTAssertEqual(p.last?.x ?? 0, rect.maxX, accuracy: 1e-6)
            XCTAssertTrue(p.allSatisfy { rect.insetBy(dx: -1e-6, dy: -1e-6).contains($0) })
        }
        let p = SystemCalibrationCurveGeometry.points(c, .after, in: rect)
        let steps = zip(p, p.dropFirst()).map { $1.x - $0.x }
        XCTAssertEqual(steps.max()! - steps.min()!, 0, accuracy: 1e-6)
    }

    func testPDFAddsAGraphPagePerFourSeatsAndPageStillShowsCurves() throws {
        var i = inputs()
        i.seats = (1...5).map {
            var seat = SystemCalibrationSeat(name: "Seat \($0)", included: true, verdict: nil)
            seat.curve = curve()
            return seat
        }
        let withCurves = SystemCalibrationSummary.make(i)
        for index in i.seats.indices { i.seats[index].curve = nil }
        let without = SystemCalibrationSummary.make(i)
        let a = try XCTUnwrap(PDFDocument(data: SystemCalibrationSummaryPDF.render(withCurves)))
        let b = try XCTUnwrap(PDFDocument(data: SystemCalibrationSummaryPDF.render(without)))
        XCTAssertEqual(a.pageCount, b.pageCount + 2)
        XCTAssertTrue(try XCTUnwrap(a.string).contains("distance from target"))
        // The on-screen view hosts at both reference sizes without reaching past its width.
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            let host = NSHostingView(rootView: SystemCalibrationSummaryView(summary: withCurves, close: {}))
            host.frame = CGRect(origin: .zero, size: size)
            host.layoutSubtreeIfNeeded()
            XCTAssertLessThanOrEqual(host.fittingSize.width, size.width)
        }
    }
}
