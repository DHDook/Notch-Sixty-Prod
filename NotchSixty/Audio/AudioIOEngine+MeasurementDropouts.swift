import Foundation

/// E24 S13: the running graph's late-block counters for measurement takes. Kept out of `AudioIOEngine.swift` (no slice makes
/// it longer). Control plane: `renderLoad()` reads the graph's atomics under the host's control-plane lock.
extension AudioIOEngine: MeasurementLateBlockReading {
    func measurementLateBlocks() -> MeasurementLateBlockCount? {
        guard let host = overloadLiveGraphHost, let load = host.renderLoad() else { return nil }
        return MeasurementLateBlockCount(graph: ObjectIdentifier(host), count: load.lateBlocks &+ load.lateBlocksInRebuild)
    }
}
