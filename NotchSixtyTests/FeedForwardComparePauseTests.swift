import XCTest
@testable import NotchSixty

/// E12 G102: the live feed-forward compare pause through the same feed the app hosts, at the eight standard rates.
/// The filter-level fade shape, resume and loss cases are in `ci/harness_e4_ff_live.c`; this checks the Swift host
/// surface reaches it and that the pause fades the gain without leaving the armed state.
final class FeedForwardComparePauseTests: XCTestCase {
    private let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private let block = 480

    private func makeFeed(rate: Double) throws -> ProfileAncFeed {
        var bass = BassManagementConfiguration()
        bass.enabled = true
        bass.frequencyHz = 80
        bass.topology = .linkwitzRiley24
        bass.physicalOutputMode = .mainsSub
        let splitter = try bass.makeSpeakerBusSplitterSnapshot(sampleRate: rate)
        return try XCTUnwrap(ProfileAncFeed(sampleRate: rate, splitter: splitter, peakLimit: 1, fadeInSeconds: 0.05))
    }

    private func run(_ feed: ProfileAncFeed, rate: Double, seconds: Double, pushed: inout UInt64, index: inout UInt64) {
        let channels = Int(ProfileAncFeed.channelCount)
        let zeros = [Float](repeating: 0, count: block)
        var outs = [[Float]](repeating: [Float](repeating: 0, count: block), count: channels)
        let frames = Int(seconds * rate) / block * block
        var done = 0
        while done < frames {
            let want = N60AncLaneFeedReferenceOutputIndex(feed.pointer) + UInt64(8 * block)
            while pushed < want {
                let chunk = (0..<block).map { Float(0.5 * sin(2 * Double.pi * 100 * Double(pushed + UInt64($0)) / rate)) }
                pushed = N60AncLaneFeedPushReference(feed.pointer, pushed, chunk, UInt32(block))
            }
            N60AncLaneFeedRenewLease(feed.pointer, UInt64(rate * 600))
            zeros.withUnsafeBufferPointer { z in
                let inputs = [UnsafePointer<Float>](repeating: z.baseAddress!, count: channels)
                var pointers: [UnsafeMutablePointer<Float>?] = []
                for c in 0..<channels { pointers.append(outs[c].withUnsafeMutableBufferPointer { $0.baseAddress }) }
                let mutable = pointers.map { $0! }
                _ = N60AncLaneFeedProcess(UnsafeMutableRawPointer(feed.pointer), inputs, mutable, UInt32(channels), UInt32(block))
            }
            index += UInt64(block)
            done += block
        }
    }

    func testPauseFadesTheLiveOutputOutWithoutDisarmingAndResumeObservesBeforeReturning() throws {
        for rate in rates {
            let feed = try makeFeed(rate: rate)
            let w: [Float] = [-0.5, 0, 0, 0, 0, 0, 0, 0]
            XCTAssertTrue(N60AncLaneFeedSetFeedForwardWeights(feed.pointer, w, w, 1))
            XCTAssertEqual(Int(N60AncLaneFeedFeedForwardArm(feed.pointer, 0.010, 0.005)), Int(N60FeedForwardLiveArmOK))
            N60AncLaneFeedArm(feed.pointer)
            var pushed: UInt64 = 0, index: UInt64 = 0
            run(feed, rate: rate, seconds: 4, pushed: &pushed, index: &index)
            let live = N60AncLaneFeedFeedForwardStatus(feed.pointer)
            XCTAssertEqual(Int(live.state), Int(N60FeedForwardLiveArmed), "\(rate)")
            XCTAssertGreaterThan(live.gain, 0.99, "\(rate)")

            XCTAssertTrue(feed.setFeedForwardPaused(true))
            run(feed, rate: rate, seconds: 0.5, pushed: &pushed, index: &index)
            let paused = N60AncLaneFeedFeedForwardStatus(feed.pointer)
            XCTAssertEqual(Int(paused.state), Int(N60FeedForwardLiveArmed), "paused stays armed at \(rate)")
            XCTAssertEqual(paused.gain, 0, "\(rate)")

            XCTAssertTrue(feed.setFeedForwardPaused(false))
            run(feed, rate: rate, seconds: 0.6, pushed: &pushed, index: &index)
            XCTAssertEqual(N60AncLaneFeedFeedForwardStatus(feed.pointer).gain, 0, "observes before returning at \(rate)")
            run(feed, rate: rate, seconds: 4, pushed: &pushed, index: &index)
            XCTAssertGreaterThan(N60AncLaneFeedFeedForwardStatus(feed.pointer).gain, 0.99, "returns at \(rate)")
        }
    }
}
