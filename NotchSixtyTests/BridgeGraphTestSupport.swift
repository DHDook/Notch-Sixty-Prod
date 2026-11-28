import XCTest
@testable import NotchSixty

/// E23 K1b: the stereo bridge renders only through the unified graph, so a test that drives its IOProcs attaches a graph.
enum BridgeGraphTestSupport {
    /// Builds the unity stereo graph for `rate` and attaches it to `bridge` (blocks up to `maxFrames`). The caller keeps
    /// the returned host alive for as long as the bridge runs, and destroys the bridge before the host is released.
    static func attachUnityGraph(
        _ bridge: OpaquePointer, rate: Double, maxFrames: UInt32 = 4_096
    ) throws -> UnifiedGraphHost {
        var snapshot = N60DSPGraphSnapshotMakeUnity(rate)
        let configuration = try XCTUnwrap(
            UnifiedGraphTranslator.stereoConfiguration(snapshot: &snapshot, sampleRate: rate))
        let host = try UnifiedGraphHost(spec: try configuration.makeSpec())
        XCTAssertTrue(N60RealtimeAudioBridgeSetUnifiedGraph(bridge, host.rawGraph, maxFrames, rate))
        return host
    }
}
