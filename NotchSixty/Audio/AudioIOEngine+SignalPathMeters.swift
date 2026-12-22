import Foundation

// E31 S7 part 3 (G11): the peak of every lane at the graph's three meter stages, for the Signal path page. Control plane
// (main actor); the core folds the maxima, this only gathers them.

extension AudioIOEngine {
    /// The hub's channel id for one lane of one meter stage kind.
    nonisolated static func signalPathChannelID(kind: UInt32, lane: Int) -> String { "path.\(kind).\(lane)" }

    /// Linear peak per lane, by meter stage kind, since the previous poll. The meters are read-and-reset, so a lane that
    /// `diagnostics` or `transport` already took this poll comes from there and only the others are read from the graph.
    /// Called by `ProductionMeterHub` alone, once per poll, after those two snapshots. Empty while no graph renders. What
    /// another caller of either snapshot took between two polls was kept in `transport.signalPathPeaksTaken` (G33) and is
    /// handed over here.
    func signalPathStagePeaks(
        diagnostics: AudioDiagnosticsSnapshot, transport: ProductionTransportMeterSnapshot?
    ) -> [UInt32: [Float]] {
        let kept = self.transport.signalPathPeaksTaken ?? [:]
        if !kept.isEmpty { self.transport.signalPathPeaksTaken = [:] }
        guard let host = overloadLiveGraphHost else { return [:] }
        let lanes = Int(host.outputChannels)
        func peaks(_ stageId: UInt32, taken: [Float]) -> [Float] {
            var result = Array(taken.prefix(lanes))
            while result.count < lanes, let reading = host.meter(stageId: stageId, lane: UInt32(result.count)) {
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
        for (stage, peaks) in kept { Self.keepLargest(Array(peaks.prefix(lanes)), in: &result[stage, default: []]) }
        return result.filter { !$0.value.isEmpty }
    }

    /// Starts keeping what the diagnostics readers take, or drops it: only while a Signal path page is open.
    func keepSignalPathPeaks(_ wanted: Bool) {
        if wanted {
            if transport.signalPathPeaksTaken == nil { transport.signalPathPeaksTaken = [:] }
        } else if transport.signalPathPeaksTaken != nil {
            transport.signalPathPeaksTaken = nil
        }
    }

    /// The peaks one diagnostics read just cleared in the graph, by meter stage kind. Does nothing with no page open.
    func noteSignalPathPeaksTaken(_ peaks: @autoclosure () -> [(stage: n60_stage_kind, lanes: [Float])]) {
        guard var kept = transport.signalPathPeaksTaken else { return }
        for (stage, lanes) in peaks() { Self.keepLargest(lanes, in: &kept[stage.rawValue, default: []]) }
        transport.signalPathPeaksTaken = kept
    }

    /// The meter stage peaks a diagnostics snapshot carries, and so took from the graph.
    nonisolated static func signalPathPeaks(in snapshot: AudioDiagnosticsSnapshot) -> [(stage: n60_stage_kind, lanes: [Float])] {
        var taken: [(stage: n60_stage_kind, lanes: [Float])] = []
        if let kernel = snapshot.renderKernelDiagnostics {
            taken.append((N60_STAGE_METER_IN, [kernel.inputMeter.peakLeft, kernel.inputMeter.peakRight]))
            taken.append((N60_STAGE_METER_OUT, [kernel.postEQMeter.peakLeft, kernel.postEQMeter.peakRight]))
        }
        if let final = snapshot.unifiedGraph?.finalMeters { taken.append((N60_STAGE_FINAL_METER, final.map(\.peakLinear))) }
        return taken
    }

    nonisolated private static func keepLargest(_ lanes: [Float], in kept: inout [Float]) {
        for (lane, peak) in lanes.enumerated() {
            if lane < kept.count { kept[lane] = max(kept[lane], peak) } else { kept.append(peak) }
        }
    }
}
