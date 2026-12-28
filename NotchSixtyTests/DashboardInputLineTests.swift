import SwiftUI
import XCTest
@testable import NotchSixty

extension AudioInputPathModel {
    /// The input path on a Mac without the driver, for pages that only need it to be there.
    static func tapOnly() -> AudioInputPathModel {
        AudioInputPathModel(probe: { .notInstalled }, downloadURL: nil, openURL: { _ in })
    }
}

/// E36 G57: the Dashboard's Input line names the path really in use. The switching runs through the real coordinator on
/// fakes; it has no sample-rate dependence, so it runs once.
@MainActor
final class DashboardInputLineTests: XCTestCase {
    private typealias Fakes = DriverInputCoordinatorTests
    private let tapText = "System audio (process tap)"
    private let driverText = "System audio (virtual audio driver)"

    private func model(_ rig: Fakes.Rig) -> AudioInputPathModel {
        let coordinator: DriverInputCoordinator = rig.coordinator
        return AudioInputPathModel(probe: { coordinator.status }, downloadURL: nil, openURL: { _ in }, coordinator: coordinator)
    }

    func testTheTextFollowsTheDriverOnAndOff() {
        let rig = Fakes.Rig()
        let model = model(rig)
        XCTAssertEqual(model.dashboardInput.text, tapText)
        XCTAssertEqual(model.dashboardInput.help, "Notch Sixty hears the audio your apps send to the selected output.")
        model.select(.virtualDriver)
        XCTAssertEqual(model.dashboardInput.text, driverText)
        XCTAssertTrue(model.dashboardInput.help.contains("virtual audio driver"))
        model.select(.processTap)
        XCTAssertEqual(model.dashboardInput.text, tapText)
    }

    func testAChosenButRefusedDriverShowsTheTap() {
        let rig = Fakes.Rig()
        rig.output.refuseSet = true
        let model = model(rig)
        model.select(.virtualDriver)
        XCTAssertEqual(model.selectedPath, .virtualDriver, "chosen and waiting")
        XCTAssertNotNil(model.waitingMessage)
        XCTAssertEqual(model.dashboardInput.text, tapText)
    }

    func testChoosingADriverThatIsNotInstalledShowsTheTap() {
        let model = AudioInputPathModel.tapOnly()
        model.select(.virtualDriver)
        XCTAssertEqual(model.dashboardInput.text, tapText)
    }

    func testOnlyTheLineRedrawsWhenThePathChanges() {
        let rig = Fakes.Rig()
        let model = model(rig)
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: []))
        let page = HostedPage(ProductionPlaybackControlsRow(engine: engine, inputPath: model, followsPlayerRate: { false }),
                              size: CGSize(width: 1_000, height: 300))
        page.settle()
        defer { ViewBodyProbe.counts = nil }
        ViewBodyProbe.counts = [:]
        model.select(.virtualDriver)
        page.settle()
        XCTAssertGreaterThan(ViewBodyProbe.counts?["inputLine.body"] ?? 0, 0, "the line follows the switch")
        XCTAssertNil(ViewBodyProbe.counts?["playbackRow.body"], "the row does not observe the path")
    }
}
