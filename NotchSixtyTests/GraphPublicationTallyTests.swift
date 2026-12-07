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
}
