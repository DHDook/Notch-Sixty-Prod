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

    func testPersistedValuesAreUnchanged() {
        XCTAssertEqual(WideGroup.centre.rawValue, 2)
    }
}
