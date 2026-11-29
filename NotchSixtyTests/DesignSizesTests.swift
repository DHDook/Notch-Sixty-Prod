import AppKit
import SwiftUI
import XCTest
@testable import NotchSixty

/// E34 S7 (G12, G29), AGENTS.md section 13: every sidebar page, hosted at the minimum window's page width and with text
/// 40% longer, keeps every control inside the page. A page's ideal (fitting) width is not asserted: for a scrolling page it reports the 1,500 pt container limit or the widest wrapped row, and it clips nothing.
///
/// Minimum window 980 pt less the narrowest sidebar (200 pt) leaves 780 pt for a page. "Text 40% longer" is checked by
/// hosting the same page 40% narrower relative to its text: a row that fits 780 pt with 40% more text fits the same
/// row at 780/1.4 pt only when it wraps or truncates instead of holding a fixed width, so the test also hosts each page
/// at that width and asks for no control past the page edge.
@MainActor
final class DesignSizesTests: XCTestCase {
    static let minimumPageWidth: CGFloat = 780
    static let longerTextWidth: CGFloat = 780 / 1.4

    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "the flags-off matrix forces graduated flags off")
        let flags = FeatureFlags()
        flags.setEnabled(true, for: .designLanguage)
        flags.setEnabled(true, for: .activeAcousticsPage)
    }

    override func tearDown() {
        FeatureFlags().resetOverrides()
        super.tearDown()
    }

    /// Every sidebar page (and every Active Acoustics tab), built the way the shell builds it.
    static func allPages() -> [(String, AnyView)] {
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: []))
        let product = ProductController(audioEngine: engine)
        var pages: [(String, AnyView)] = [
            ("Dashboard", AnyView(ProductionDashboardView(engine: engine))),
            ("Status dashboard", AnyView(ProductionStatusDashboardView(
                engine: engine, profiles: product.profiles, navigation: ProductionNavigation(), failsafeMessage: nil, resume: product.resume))),
            ("Meters", AnyView(ProductionMetersView(engine: engine, assistant: product.headroomAssistant))),
            ("Dynamics", AnyView(ProductionDynamicsView(engine: engine, reference: product.reference, profiles: product.profiles, openEqualizer: {}))),
            ("Headphones", AnyView(ProductionHeadphoneWorkspace(
                engine: engine, profiles: product.profiles, calibration: product.multichannelCalibration))),
            ("Speaker calibration", AnyView(ProductionMultichannelCalibrationWorkspace(
                engine: engine, calibration: product.multichannelCalibration, microphone: product.calibration, profiles: product.profiles))),
            ("Measurement lab", AnyView(ProductionSpeakerMeasurementLabWorkspace(
                engine: engine, microphone: product.calibration, profiles: product.profiles,
                roomCorrectionProjects: product.roomCorrectionProjects, multichannelCalibration: product.multichannelCalibration))),
            ("Room correction", AnyView(ProductionRoomCorrectionWorkspace(
                engine: engine, calibration: product.calibration, projects: product.roomCorrectionProjects, profiles: product.profiles))),
            ("Room advisor", AnyView(ProductionRoomTreatmentAdvisorWorkspace(advisor: product.roomTreatmentAdvisor, profiles: product.profiles))),
            ("Blind listening", AnyView(ProductionBlindListeningWorkspace(engine: engine))),
            ("Acoustic research", AnyView(ProductionOptionalAudioResearchWorkspace(engine: engine))),
            ("Hardware acceptance", AnyView(ProductionHardwareAcceptanceWorkspace(
                engine: engine, profiles: product.profiles, acceptance: product.hardwareAcceptance))),
            ("Plug-ins", AnyView(ProductionPluginWorkspace(product: product))),
            ("Speakers", AnyView(ProductionSpeakersView(engine: engine, profiles: product.profiles))),
            ("System overview", AnyView(ProductionSystemOverviewView(
                engine: engine, profiles: product.profiles, navigation: ProductionNavigation()))),
        ]
        for tab in ActiveAcousticsTab.allCases {
            pages.append(("Active Acoustics \(tab.title)", AnyView(ProductionActiveAcousticsWorkspace(
                engine: engine, ambient: product.ambientCompensation, quietZone: product.activeQuietZone,
                adaptiveQuietZone: product.adaptiveQuietZone, feedForwardSurvey: product.feedForwardSurvey,
                feedForwardShadow: product.feedForwardShadow, feedForwardArming: product.feedForwardArming,
                mimoTreatment: product.mimoTreatment, microphone: product.calibration,
                projects: product.roomCorrectionProjects, initialTab: tab))))
        }
        return pages
    }

    func testEveryPageFitsAtTheMinimumWindowAndWithLongerText() {
        for (name, view) in Self.allPages() {
            for width in [Self.minimumPageWidth, Self.longerTextWidth] {
                let page = HostedPage(view, size: CGSize(width: width, height: 900))
                for control in page.controls {
                    let frame = control.view.convert(control.view.bounds, to: page.hosting)
                    XCTAssertLessThanOrEqual(frame.maxX, width + 0.5, "\(name) at \(Int(width)): \(control.searchText)")
                }
            }
        }
    }
}
