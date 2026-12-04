import XCTest
@testable import NotchSixty

/// E23 S9 part 2 (G103): a background graph build is counted once, as a publication or as a failure, never both.
final class GraphPublicationTallyTests: XCTestCase {
    func testASynchronousPublishIsOnePublication() {
        var tally = GraphPublicationTally()
        tally.publishReturned(accepted: true, building: false)
        XCTAssertEqual(tally.publications, 1)
        XCTAssertEqual(tally.failures, 0)
    }

    func testARefusedPublishIsOneFailure() {
        var tally = GraphPublicationTally()
        tally.publishReturned(accepted: false, building: false)
        XCTAssertEqual(tally.publications, 0)
        XCTAssertEqual(tally.failures, 1)
    }

    func testADeferredBuildCountsWhenItEndsNotWhenItStarts() {
        var tally = GraphPublicationTally()
        tally.publishReturned(accepted: true, building: true)
        XCTAssertEqual(tally.publications, 0, "still building: nothing counted yet")
        tally.deferredBuildEnded(.published, counted: true)
        XCTAssertEqual(tally.publications, 1)
        XCTAssertEqual(tally.failures, 0)
    }

    func testAFailedDeferredBuildIsEitherARepublishOrAFailureNotBoth() {
        var republished = GraphPublicationTally()
        republished.publishReturned(accepted: true, building: true)
        republished.deferredBuildEnded(.failedThenRepublished, counted: true)
        XCTAssertEqual(republished.publications, 1)
        XCTAssertEqual(republished.failures, 0)

        var refused = GraphPublicationTally()
        refused.publishReturned(accepted: true, building: true)
        refused.deferredBuildEnded(.failedAndRefused, counted: true)
        XCTAssertEqual(refused.publications, 0)
        XCTAssertEqual(refused.failures, 1)
    }

    func testASupersededBuildCountsNothing() {
        var tally = GraphPublicationTally()
        tally.publishReturned(accepted: true, building: true)
        tally.deferredBuildEnded(.superseded, counted: true)
        XCTAssertEqual(tally.publications, 0)
        XCTAssertEqual(tally.failures, 0)
    }

    func testABuildNotStartedByPublishIsNotCountedAsAPublication() {
        var tally = GraphPublicationTally()
        tally.deferredBuildEnded(.published, counted: false)
        XCTAssertEqual(tally.publications, 0)
    }
}
