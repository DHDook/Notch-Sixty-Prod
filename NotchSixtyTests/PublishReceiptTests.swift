import XCTest
@testable import NotchSixty

/// E23 G23: the commit mutators need the receipt `publishing(_:)` returns, so a publish that throws cannot be followed by a commit.
@MainActor
final class PublishReceiptTests: XCTestCase {
    private struct Refused: Error {}

    func testThrowingPublishRegionIssuesNoReceiptAndLeavesStateAlone() {
        let engine = AudioIOEngine()
        let before = engine.gainConfiguration
        var updated = before
        updated.inputPreampDB = before.inputPreampDB - 1
        do {
            let receipt = try engine.publishing { throw Refused() }
            engine.commitGainConfiguration(updated, after: receipt)
            XCTFail("a refused publish must not yield a receipt")
        } catch {
            XCTAssertTrue(error is Refused)
        }
        XCTAssertEqual(engine.gainConfiguration, before)
    }

    func testCompletedPublishRegionRunsBeforeTheCommit() {
        let engine = AudioIOEngine()
        var updated = engine.gainConfiguration
        updated.inputPreampDB -= 1
        var order: [String] = []
        let receipt = engine.publishing { order.append("publish") }
        order.append("commit")
        engine.commitGainConfiguration(updated, after: receipt)
        XCTAssertEqual(order, ["publish", "commit"])
        XCTAssertEqual(engine.gainConfiguration, updated)
    }

    func testIdleSetterStillCommitsThroughItsReceipt() throws {
        let engine = AudioIOEngine()
        try engine.setInputPreampDB(-3)
        XCTAssertEqual(engine.gainConfiguration.inputPreampDB, -3)
    }
}
