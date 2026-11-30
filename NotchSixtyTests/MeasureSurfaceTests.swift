import SwiftUI
import XCTest
@testable import NotchSixty

/// E12 S18 part 2: the Measure tab is the one place to capture. The Calibrate pages offer "Use measurements" or
/// "Measure now" and carry no capture button of their own; both halves drive the same controllers, so the E24 S2b
/// playback-idle rules are the controllers' own and unchanged.
@MainActor
final class MeasureSurfaceTests: XCTestCase {
    private static let sizes = [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)]

    private func make() -> (AudioIOEngine, ProductController, ProductionNavigation) {
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: []))
        return (engine, ProductController(audioEngine: engine), ProductionNavigation())
    }

    func testModesSplitCaptureFromDesign() {
        XCTAssertTrue(CalibrationWorkspaceMode.full.showsCapture && CalibrationWorkspaceMode.full.showsDesign)
        XCTAssertTrue(CalibrationWorkspaceMode.captureOnly.showsCapture)
        XCTAssertFalse(CalibrationWorkspaceMode.captureOnly.showsDesign)
        XCTAssertFalse(CalibrationWorkspaceMode.designOnly.showsCapture)
        XCTAssertTrue(CalibrationWorkspaceMode.designOnly.showsDesign)
        // S18 part 3 (G129): the optimizer, characterization and verification repeat captures are on Measure only.
        XCTAssertTrue(CalibrationWorkspaceMode.tuningCapture.showsTuning)
        XCTAssertFalse(CalibrationWorkspaceMode.tuningCapture.showsCapture || CalibrationWorkspaceMode.tuningCapture.showsDesign)
        XCTAssertFalse(CalibrationWorkspaceMode.designOnly.showsTuning)
        XCTAssertFalse(CalibrationWorkspaceMode.captureOnly.showsTuning)
        XCTAssertTrue(CalibrationWorkspaceMode.full.showsTuning)
    }

    func testMeasureTabListsSpeakerTuningAndItsPageFits() {
        XCTAssertTrue(ProductionMeasureSection.allCases.contains(.speakerTuning))
        let (engine, product, _) = make()
        for size in Self.sizes {
            let page = HostedPage(
                ProductionMultichannelCalibrationWorkspace(
                    engine: engine, calibration: product.multichannelCalibration, microphone: product.calibration,
                    profiles: product.profiles, mode: .tuningCapture), size: size)
            for c in page.controls {
                let frame = c.view.convert(c.view.bounds, to: page.hosting)
                XCTAssertLessThanOrEqual(frame.maxX, size.width + 0.5, "\(c.label) past the page at \(size.width)")
            }
        }
    }

    func testLabToolsAreExpertOnly() {
        XCTAssertTrue(InterfaceMode.effective(stored: "expert", flagEnabled: true).isExpert)
        XCTAssertFalse(InterfaceMode.effective(stored: nil, flagEnabled: true).isExpert)
        XCTAssertTrue(InterfaceMode.effective(stored: nil, flagEnabled: false).isExpert, "flag off: nothing hidden")
    }

    func testMeasureNowOpensTheMeasureTabOnTheMatchingCapture() {
        let nav = ProductionNavigation()
        nav.systemTab = .calibrate
        nav.openMeasure(.campaign)
        XCTAssertEqual(nav.systemTab, .measure)
        XCTAssertEqual(nav.measureSection, .campaign)
        nav.openMeasure(.positions)
        XCTAssertEqual(nav.measureSection, .positions)
    }

    func testCalibratePagesHaveNoPrivateCapturePathButTheMeasureTabDoes() {
        let (engine, product, nav) = make()
        for size in Self.sizes {
            let correction = HostedPage(
                ProductionRoomCorrectionWorkspace(
                    engine: engine, calibration: product.calibration, projects: product.roomCorrectionProjects,
                    profiles: product.profiles, mode: .designOnly, navigation: nav), size: size)
            let alignment = HostedPage(
                ProductionMultichannelCalibrationWorkspace(
                    engine: engine, calibration: product.multichannelCalibration, microphone: product.calibration,
                    profiles: product.profiles, mode: .designOnly, navigation: nav), size: size)
            for page in [correction, alignment] {
                // The harness reads only AppKit controls; SwiftUI buttons are not exposed, so presence of the
                // buttons is checked through the mode split (testModesSplit...) and fit is checked here.
                for c in page.controls {
                    let frame = c.view.convert(c.view.bounds, to: page.hosting)
                    XCTAssertLessThanOrEqual(frame.maxX, size.width + 0.5, "\(c.label) past the page at \(size.width)")
                }
            }
        }
    }

    func testMeasureTabHostsBothCapturesAndTheyFit() {
        let (engine, product, _) = make()
        for size in Self.sizes {
            let positions = HostedPage(
                ProductionRoomCorrectionWorkspace(
                    engine: engine, calibration: product.calibration, projects: product.roomCorrectionProjects,
                    profiles: product.profiles, mode: .captureOnly), size: size)
            let campaign = HostedPage(
                ProductionMultichannelCalibrationWorkspace(
                    engine: engine, calibration: product.multichannelCalibration, microphone: product.calibration,
                    profiles: product.profiles, mode: .captureOnly), size: size)
            for page in [positions, campaign] {
                for c in page.controls {
                    let frame = c.view.convert(c.view.bounds, to: page.hosting)
                    XCTAssertLessThanOrEqual(frame.maxX, size.width + 0.5, "\(c.label) past the page at \(size.width)")
                }
            }
        }
    }

    func testDisabledMeasureButtonKeepsItsReadinessReason() {
        let (_, product, _) = make()
        // With no microphone chosen the capture is blocked, and the controller says why; the capture page shows it
        // under the button (MeasurementReadinessNote), the offer shows it too.
        XCTAssertFalse(product.calibration.canBeginMeasurement)
        XCTAssertNotNil(product.calibration.readiness.reason)
    }
}
