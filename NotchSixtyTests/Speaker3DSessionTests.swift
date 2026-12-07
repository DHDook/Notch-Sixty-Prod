import XCTest
@testable import NotchSixty

/// E35 S3 (G9): the stereo `CoreAudioTransportSession` carries the CROSSTALK stage on its running graph. A hardware-free
/// session builds its graph through the real refresh path; the canceller is added, edited (a strength edit is a posted
/// parameter on the same topology), refused without changing the running graph, and removed, at the eight standard rates.
@MainActor
final class Speaker3DSessionTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private let on = Speaker3DSettings(enabled: true, strength: 0.8, halfAngleDegrees: 30, distanceMeters: 2)

    private func device(_ rate: Double) -> AudioOutputDevice {
        AudioOutputDevice(
            deviceID: 1, uid: "xtc-session", name: "xtc", nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: 2)
    }

    private func crosstalk(_ host: UnifiedGraphHost) -> UnifiedGraphStageSpec? {
        host.spec.stages.first { $0.kind == N60_STAGE_CROSSTALK.rawValue }
    }

    /// A topology change at a high rate may build off the caller; the recorded spec changes when the build swaps in.
    private func settle(_ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(10)
        while !condition(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    func testRunningStereoSessionAddsEditsAndRemovesTheCanceller() throws {
        let engine = AudioIOEngine()
        for rate in Self.rates {
            let session = try CoreAudioTransportSession(testingSelectedOutput: device(rate), sampleRate: rate)
            defer { session.stop(fadeOut: false) }
            XCTAssertTrue(session.publishForTesting(DSPGraphSnapshotStorage(unityAt: rate)), "\(rate)")
            let host = try XCTUnwrap(session.unifiedGraphHostForTesting, "\(rate)")
            XCTAssertNil(crosstalk(host), "off by default at \(rate)")

            let parameters = try XCTUnwrap(engine.speaker3DStereoParameters(on, sampleRate: rate), "\(rate)")
            try session.applyCrosstalk(parameters)
            settle { crosstalk(host)?.params == parameters }
            let stage = try XCTUnwrap(crosstalk(host), "added to the running graph at \(rate)")
            XCTAssertEqual(stage.laneA, 0)
            XCTAssertEqual(stage.laneB, 1)
            XCTAssertEqual(stage.params, parameters)

            // A strength edit keeps the topology and changes only parameter 2.
            var softer = on
            softer.strength = 0.25
            let edited = try XCTUnwrap(engine.speaker3DStereoParameters(softer, sampleRate: rate), "\(rate)")
            try session.applyCrosstalk(edited)
            settle { crosstalk(host)?.params == edited }
            let after = try XCTUnwrap(crosstalk(host), "\(rate)")
            XCTAssertEqual(after.stageId, stage.stageId, "same stage at \(rate)")
            XCTAssertEqual(after.params, edited)
            XCTAssertEqual(after.params[2], 0.25)

            // A later graph publish keeps it.
            XCTAssertTrue(session.publishForTesting(DSPGraphSnapshotStorage(unityAt: rate)), "\(rate)")
            XCTAssertEqual(crosstalk(host)?.params, edited, "a plain publish keeps the canceller at \(rate)")

            try session.applyCrosstalk(nil)
            settle { crosstalk(host) == nil }
            XCTAssertNil(crosstalk(host), "removed at \(rate)")
        }
    }

    func testARefusedCancellerEditKeepsTheRunningGraphAndThrows() throws {
        let rate = 48_000.0
        let engine = AudioIOEngine()
        let session = try CoreAudioTransportSession(testingSelectedOutput: device(rate), sampleRate: rate)
        defer { session.stop(fadeOut: false) }
        XCTAssertTrue(session.publishForTesting(DSPGraphSnapshotStorage(unityAt: rate)))
        let host = try XCTUnwrap(session.unifiedGraphHostForTesting)
        let good = try XCTUnwrap(engine.speaker3DStereoParameters(on, sampleRate: rate))
        try session.applyCrosstalk(good)
        settle { crosstalk(host)?.params == good }
        let before = host.spec
        // A list the core refuses (wrong length) is thrown and leaves the previous canceller running.
        XCTAssertThrowsError(try session.applyCrosstalk([1, 2, 3]))
        XCTAssertEqual(host.spec, before)
        // The stored list was restored, so re-applying the good one is a no-op and removing it still works.
        try session.applyCrosstalk(good)
        XCTAssertEqual(host.spec, before)
        try session.applyCrosstalk(nil)
        settle { crosstalk(host) == nil }
        XCTAssertNil(crosstalk(host))
    }
}
