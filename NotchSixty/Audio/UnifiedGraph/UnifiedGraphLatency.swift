import Foundation

/// E31 S1 (design note 1): the core's per-stage latency description of a spec, from `n60_graph_describe_latency` (graph ABI
/// v57). The core builds the snapshot off-thread and walks it with the rule `n60_graph_latency_frames` uses, so Swift never
/// repeats the per-kind latency rules. Control or worker thread only (the core allocates and frees a snapshot); deterministic.
struct UnifiedGraphLatency: Equatable, Sendable {
    struct Stage: Equatable, Sendable {
        var stageId: UInt32
        /// The kind as described (not the core's canonical kind).
        var kind: UInt32
        /// Frames this stage adds to each lane it writes. A binaural stage's ears first take the worst source lane.
        var frames: Int
        /// 1 at the device rate; the decimation factor of a two-band FIR's low band or a MIMO stage's rate.
        var rateDivisor: Int
        /// The output lanes the stage writes (the two ears for a binaural stage).
        var laneMask: UInt64

        func covers(lane: Int) -> Bool { lane >= 0 && lane < 64 && laneMask & (UInt64(1) << UInt64(lane)) != 0 }
    }

    enum Failure: Error, Equatable {
        /// The core refused the description (the `n60_status` raw value; the build would refuse it too).
        case refused(UInt32)
    }

    var stages: [Stage]
    /// `pathFrames[i][lane]`: the lane's latency after stage `i`.
    var pathFrames: [[Int]]
    /// Each output lane's total.
    var laneFrames: [Int]
    /// The largest lane total, equal to `n60_graph_latency_frames` of the built graph.
    var maxFrames: Int

    static func describe(_ spec: UnifiedGraphSpec) throws -> UnifiedGraphLatency {
        let count = spec.stages.count
        let outputs = Int(spec.outputChannels)
        var entries = [n60_stage_latency](repeating: n60_stage_latency(), count: max(count, 1))
        var path = [UInt32](repeating: 0, count: max(count * outputs, 1))
        var report = n60_latency_report()
        report.structSize = UInt32(MemoryLayout<n60_latency_report>.size)
        let status = spec.withDescription { desc in
            entries.withUnsafeMutableBufferPointer { e in
                path.withUnsafeMutableBufferPointer { p in
                    n60_graph_describe_latency(desc, e.baseAddress, UInt32(max(count, 1)), p.baseAddress, &report)
                }
            }
        }
        guard status == N60_STATUS_OK else { throw Failure.refused(status.rawValue) }
        let lanes = withUnsafeBytes(of: report.laneFrames) { raw in
            Array(raw.bindMemory(to: UInt32.self).prefix(outputs)).map(Int.init)
        }
        return UnifiedGraphLatency(
            stages: entries.prefix(count).map {
                Stage(stageId: $0.stageId, kind: $0.kind, frames: Int($0.frames), rateDivisor: Int(max(1, $0.rateDivisor)), laneMask: $0.laneMask)
            },
            pathFrames: (0..<count).map { i in (0..<outputs).map { Int(path[i * outputs + $0]) } },
            laneFrames: lanes,
            maxFrames: Int(report.maxFrames)
        )
    }
}
