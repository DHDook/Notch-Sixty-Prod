import XCTest
@testable import NotchSixty

/// E38: user-visible text uses US spelling (owner decision, 12 Dec 2026). Raw values and persisted keys stay as they were.
final class USEnglishUITextTests: XCTestCase {
    @MainActor func testDashboardBalanceReadoutReadsCenter() {
        XCTAssertEqual(ProductionDashboardView.balanceReadout(0), "Center")
    }

    func testDisplayNamesUseUSSpelling() {
        XCTAssertEqual(WideGroup.centre.title, "Center")
        XCTAssertEqual(AnalysisMeterText.balance(0), "Centered")
        XCTAssertEqual(DynamicsStartingPoint.clearDialogue.processorsOn.first, "Dialogue leveler")
        XCTAssertEqual(ProgramSurroundStatus.fold.text, "The program is folded to your two speaker feeds.")
    }

    @MainActor func testOutputProtectionTextSaysProgram() {
        var output = OutputHeadroom(lane: 0, peakGainDB: 3, peakHz: 100, ceilingDB: -1, neededDB: 4.5, currentTrimDB: 0, incomplete: [])
        output.programmeIsSilent = true
        XCTAssertEqual(output.applySkipReason, "no program reaches it now")
        XCTAssertEqual(ProductionRoutedWayLimitersCard.trimsClearedText,
                       "Trims cleared. The program ahead of the crossover plays at its full level again.")
        XCTAssertTrue(ProductionRoutedWayLimitersCard.headroomApplyText.contains("trims act on the program ahead of the crossover"))
    }

    func testDriverVoicingSaysLinearization() {
        var way = RoutedWay(endpoint: PhysicalOutputEndpoint(deviceUID: "dac", channelIndex: 0))
        let capture = CrossoverCore.ResponseCapture(frequenciesHz: [100, 1_000, 10_000], levelsDB: [80, 80, 80])
        way.linearisation = RoutedWayLinearisation(nearField: capture)
        XCTAssertEqual(PlayedLevels.voicing(of: way), "driver linearization")
    }

    func testBundledBenchChecksReadControlCenter() throws {
        let catalogue = try BenchCheckCatalogue.loadBundled(bundle: Bundle(for: HardwareAcceptanceController.self))
        XCTAssertTrue(catalogue.checks.contains { $0.title.contains("Control Center control") })
        XCTAssertFalse(catalogue.checks.contains { $0.title.contains("Control Centre") })
    }

    func testPersistedValuesAreUnchanged() {
        XCTAssertEqual(WideGroup.centre.rawValue, 2)
    }
}
