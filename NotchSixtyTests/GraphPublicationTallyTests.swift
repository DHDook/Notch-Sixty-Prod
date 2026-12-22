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

    // MARK: Through a session (E23 G112)

    private func device(rate: Double) -> AudioOutputDevice {
        AudioOutputDevice(
            deviceID: 1, uid: "tally", name: "tally", nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: 2)
    }

    /// Unity, then with the compressor on (a topology change, so a session built to build off the caller does so).
    private func snapshots(rate: Double) -> (unity: DSPGraphSnapshotStorage, compressed: DSPGraphSnapshotStorage) {
        let compressed = DSPGraphSnapshotStorage(unityAt: rate)
        XCTAssertTrue(N60DynamicsSnapshotSetCompressorAdvanced(
            &compressed.value.dynamics, rate, true, -24, 3, 6, 8, 120, 2, N60CompressorTopologyFeedForward, false, 80))
        return (DSPGraphSnapshotStorage(unityAt: rate), compressed)
    }

    private func waitForMain(_ timeout: TimeInterval = 10, until condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    /// A publish that builds off the caller counts when the build ends: one publication through the session, none at once.
    func testSessionCountsABuildOffTheCallerWhenItSwapsIn() throws {
        for rate in [44_100.0, 96_000.0, 384_000.0] {
            let session = try CoreAudioTransportSession(testingSelectedOutput: device(rate: rate), sampleRate: rate)
            defer { session.stop(fadeOut: false) }
            let pair = snapshots(rate: rate)
            XCTAssertTrue(session.publishForTesting(pair.unity))
            XCTAssertEqual(session.publicationTallyForTesting.publications, 1, "the first publish applies in step at \(rate) Hz")
            let host = try XCTUnwrap(session.unifiedGraphHostForTesting)
            host.offCallerBuildFloats = 0
            let gate = DispatchSemaphore(value: 0)
            host.deferredSwapGateForTesting = gate
            XCTAssertTrue(session.publishForTesting(pair.compressed))
            XCTAssertEqual(session.publicationTallyForTesting.publications, 1, "still building at \(rate) Hz")
            gate.signal()
            waitForMain { session.publicationTallyForTesting.publications == 2 }
            XCTAssertEqual(session.publicationTallyForTesting.publications, 2, "counted when it swapped in at \(rate) Hz")
            XCTAssertEqual(session.publicationTallyForTesting.failures, 0)
            host.deferredSwapGateForTesting = nil
        }
    }

    /// The session tears down while its build fails: nothing can republish, so it counts one failure and no publication.
    func testSessionCountsAFailedBuildAfterTeardownAsOneFailure() throws {
        struct Injected: Error {}
        for rate in [44_100.0, 96_000.0, 384_000.0] {
            let session = try CoreAudioTransportSession(testingSelectedOutput: device(rate: rate), sampleRate: rate)
            let pair = snapshots(rate: rate)
            XCTAssertTrue(session.publishForTesting(pair.unity))
            let host = try XCTUnwrap(session.unifiedGraphHostForTesting)
            host.offCallerBuildFloats = 0
            let gate = DispatchSemaphore(value: 0)
            host.deferredSwapGateForTesting = gate
            host.deferredBuildFailureForTesting = Injected()
            XCTAssertTrue(session.publishForTesting(pair.compressed))
            session.stop(fadeOut: false)
            gate.signal()
            waitForMain { session.publicationTallyForTesting.failures == 1 }
            let tally = session.publicationTallyForTesting
            XCTAssertEqual(tally.failures, 1, "one failure at \(rate) Hz")
            XCTAssertEqual(tally.publications, 1, "only the first, in-step publish counted at \(rate) Hz")
        }
    }

    /// A build that fails while the session still runs is repaired by the synchronous republish of the committed state:
    /// one publication for the publish, no failure.
    func testSessionCountsAFailedBuildThatTheRepublishRepairsAsOnePublication() throws {
        struct Injected: Error {}
        let rate = 48_000.0
        let session = try CoreAudioTransportSession(testingSelectedOutput: device(rate: rate), sampleRate: rate)
        defer { session.stop(fadeOut: false) }
        let pair = snapshots(rate: rate)
        XCTAssertTrue(session.publishForTesting(pair.unity))
        let host = try XCTUnwrap(session.unifiedGraphHostForTesting)
        host.offCallerBuildFloats = 0
        host.deferredBuildFailureForTesting = Injected()
        XCTAssertTrue(session.publishForTesting(pair.compressed))
        waitForMain { session.publicationTallyForTesting.publications == 2 }
        host.deferredBuildFailureForTesting = nil
        XCTAssertEqual(session.publicationTallyForTesting.publications, 2)
        XCTAssertEqual(session.publicationTallyForTesting.failures, 0)
    }

    // MARK: Which publication accounts for a build (E31 G32)

    /// Edit 1 and an uncounted refresh 2 both build off the caller, and 2 swaps in. Whatever order the reports reach the main
    /// thread in, and whether or not another publish 3 comes first, the edit is counted once.
    func testAnEditAnUncountedBuildRenderedCountsOnceInEveryReportOrder() throws {
        for laterPublish in [false, true] {
            for editReportsFirst in [false, true] {
                var ledger = DeferredBuildLedger()
                var held: HeldGraphPublication?
                var count = 0
                ledger.started(1, counted: true)
                ledger.started(2, counted: false)
                if laterPublish { ledger.accounted(3) }
                func editReports() throws {
                    let build = try XCTUnwrap(ledger.ended(1))
                    if ledger.superseded(1, build, held: &held) { count += 1 }
                }
                func refreshReports() throws {
                    let build = try XCTUnwrap(ledger.ended(2))
                    if build.counted { count += 1 } else { ledger.rendered(2, build) }
                }
                if editReportsFirst { try editReports(); try refreshReports() } else { try refreshReports(); try editReports() }
                XCTAssertEqual(count, 1, "later publish \(laterPublish), edit first \(editReportsFirst)")
                XCTAssertTrue(ledger.building.isEmpty)
            }
        }
    }

    /// The later publish is itself still building, or held by an open batch: the edit belongs to the build that rendered it.
    func testTheEditGoesToTheBuildThatRenderedItAndNotToALaterPublish() throws {
        for batch in [false, true] {
            var ledger = DeferredBuildLedger()
            var held: HeldGraphPublication?
            ledger.started(1, counted: true)
            ledger.started(2, counted: false)
            if batch { held = HeldGraphPublication(serial: 3, laneTapFrames: 0, counted: true) } else { ledger.started(3, counted: true) }
            XCTAssertFalse(ledger.superseded(1, try XCTUnwrap(ledger.ended(1)), held: &held))
            XCTAssertEqual(ledger.ended(2)?.counted, true, "batch \(batch): the second build counts the edit")
            if !batch { XCTAssertEqual(ledger.ended(3)?.counted, true) }
        }
    }

    /// G37: a build fails while a batch is open. Its edit goes to the later build that may have rendered it, not to the batch,
    /// which would count it together with an edit of its own; with no such build it goes to the batch.
    func testAFailedBuildsEditGoesToTheLaterBuildBeforeTheOpenBatch() throws {
        for later in [true, false] {
            var ledger = DeferredBuildLedger()
            ledger.started(1, counted: true)
            if later { ledger.started(2, counted: false) }
            var held: HeldGraphPublication? = HeldGraphPublication(serial: 3, laneTapFrames: 0, counted: false)
            XCTAssertEqual(ledger.ended(1)?.counted, true)
            ledger.handOn(1, held: &held)
            XCTAssertEqual(held?.counted, !later)
            if later { XCTAssertEqual(ledger.ended(2)?.counted, true) }
        }
    }

    /// The build that took the edit over is superseded too, and hands it on.
    func testAnEditIsHandedOnThroughSeveralReplacedBuilds() throws {
        var ledger = DeferredBuildLedger()
        var held: HeldGraphPublication?
        ledger.started(1, counted: true)
        ledger.started(2, counted: false)
        ledger.started(3, counted: false)
        for serial in [UInt64(1), 2] {
            XCTAssertFalse(ledger.superseded(serial, try XCTUnwrap(ledger.ended(serial)), held: &held))
        }
        XCTAssertEqual(ledger.ended(3)?.counted, true)
        XCTAssertTrue(ledger.building.isEmpty)
    }

    /// A publish that counts itself replaced the edit before anything rendered it: a refresh after that publish carries the
    /// publish, not the edit.
    func testAnEditALaterPublishReplacedIsNotCountedAgain() throws {
        var ledger = DeferredBuildLedger()
        var held: HeldGraphPublication?
        ledger.started(1, counted: true)
        ledger.accounted(2)
        ledger.rendered(3)
        let build = try XCTUnwrap(ledger.ended(1))
        XCTAssertFalse(build.carried)
        XCTAssertFalse(ledger.superseded(1, build, held: &held))
        // The same with the refresh building: it is not handed the edit.
        ledger.started(4, counted: true)
        ledger.accounted(5)
        ledger.started(6, counted: false)
        XCTAssertFalse(ledger.superseded(4, try XCTUnwrap(ledger.ended(4)), held: &held))
        XCTAssertEqual(ledger.building[6]?.counted, false)
    }

    /// A batch that is open when the edit's build ends takes the edit over; a later publish that counted takes it from both.
    func testAnOpenBatchTakesTheReplacedEditOver() throws {
        for laterPublish in [false, true] {
            var ledger = DeferredBuildLedger()
            var held: HeldGraphPublication? = HeldGraphPublication(serial: 3, laneTapFrames: 0, counted: false)
            ledger.started(1, counted: true)
            if laterPublish { ledger.accounted(2) }
            XCTAssertFalse(ledger.superseded(1, try XCTUnwrap(ledger.ended(1)), held: &held))
            XCTAssertEqual(held?.counted, !laterPublish)
        }
    }
}
