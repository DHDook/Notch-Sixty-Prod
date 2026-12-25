import Foundation

// E31 S7 part 3 (G11): the peak of every lane at the graph's three meter stages, for the Signal path page. Control plane
// (main actor); the core folds the maxima, this only gathers them.

extension AudioIOEngine {
    /// The hub's channel id for one lane of one meter stage kind.
    nonisolated static func signalPathChannelID(kind: UInt32, lane: Int) -> String { "path.\(kind).\(lane)" }

    /// Linear peak per lane, by meter stage kind, since the previous poll. The meters are read-and-reset, so a lane that
    /// `diagnostics` or `transport` already took this poll comes from there and only the others are read from the graph.
    /// Called by `ProductionMeterHub` alone, once per poll, after those two snapshots. Empty while no graph renders. What
    /// another caller of either snapshot took between two polls is in the hub's share of the graph's readings (G33, E38 S48).
    func signalPathStagePeaks(
        diagnostics: AudioDiagnosticsSnapshot, transport: ProductionTransportMeterSnapshot?
    ) -> [UInt32: [Float]] {
        guard let host = overloadLiveGraphHost else { return [:] }
        let lanes = Int(host.outputChannels)
        func peaks(_ stageId: UInt32, taken: [Float]) -> [Float] {
            var result = Array(taken.prefix(lanes))
            while result.count < lanes, let reading = host.meter(stageId: stageId, lane: UInt32(result.count), for: .meters) {
                result.append(reading.peak)
            }
            return result
        }
        let kernel = diagnostics.renderKernelDiagnostics
        // The program lanes of a multichannel session are taken with its transport snapshot, but only while its meters are on.
        let program = transport.map { $0.meteringEnabled ? $0.programChannels.map(\.peakLinear) : [] }
        var result: [UInt32: [Float]] = [:]
        result[N60_STAGE_METER_IN.rawValue] = peaks(
            N60_LSTAGE_METER_IN, taken: kernel.map { [$0.inputMeter.peakLeft, $0.inputMeter.peakRight] } ?? [])
        result[N60_STAGE_METER_OUT.rawValue] = peaks(
            N60_LSTAGE_METER_OUT, taken: program ?? kernel.map { [$0.postEQMeter.peakLeft, $0.postEQMeter.peakRight] } ?? [])
        result[N60_STAGE_FINAL_METER.rawValue] = diagnostics.unifiedGraph?.finalMeters.map(\.peakLinear) ?? []
        return result.filter { !$0.value.isEmpty }
    }
}
