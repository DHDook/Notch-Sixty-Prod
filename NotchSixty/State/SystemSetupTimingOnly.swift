import Foundation

// E38 S5 (I2, design notes 5 and 6; Q9–Q11): the rules and words of the guided "Correct the room" step's timing-only
// choice. Pure values: the flow model hands over what it holds and gets text, the "off" design for the blind ABX and
// the group-delay curve back. Swift only; the engine never reads the flag.

/// What the Correct choice offers. Stored in `SystemSetupChoices.correctionKind` (nil is level and timing).
enum SystemSetupTimingOnly {
    /// Q10: a timing-only design needs three included seats.
    static let minimumSeats = 3

    /// The choice's title in the "Correct" picker.
    static func title(_ kind: RoomCorrectionCorrectionKind) -> String {
        kind == .timingOnly ? "Timing only (keep my EQ)" : "Level and timing"
    }

    /// One line of detail under the picker.
    static func detail(_ kind: RoomCorrectionCorrectionKind) -> String {
        kind == .timingOnly
            ? "Leaves your EQ in charge of tone and fixes only when each frequency arrives. Adds up to 50 ms of delay."
            : "Evens out the level and the timing your seats share."
    }

    /// Why timing only cannot be designed with `included` seats, or nil.
    static func seatRefusal(included: Int) -> String? {
        included >= minimumSeats ? nil : RoomCorrectionTimingOnlyError.needsThreeSeats(included: included).errorDescription
    }

    /// Note 6: the user's EQ has a phase choice of its own (an enabled All-Pass band, or linear or mixed phase). It is
    /// left as is; if it was on while measuring, its excess phase is in the seats and is partly undone.
    static func eqNote(_ eq: StereoEQConfiguration) -> String? {
        guard !eq.bypassed else { return nil }
        let lists = [eq.linkedBands, eq.leftBands, eq.rightBands, eq.midBands, eq.sideBands] + Array(eq.groupBandLists.values)
        let allPass = lists.contains { $0.contains { $0.enabled && $0.type == .allPass } }
        guard allPass || eq.phaseMode != .minimumPhase else { return nil }
        let what = allPass ? "an All-Pass band" : "\(eq.phaseMode.displayName.lowercased()) mode"
        return "Your EQ uses \(what). It is left as is. If it was on while you measured, its timing is in the "
            + "measurements and the correction partly undoes it."
    }

    /// G10 (b), Q11: the Bass step's lanes were composed with the timing-only lanes, so those lanes still change level.
    static let bassNote = "The Bass step's filters still shape the bass on the speakers and subwoofers it aligned. "
        + "Skip that step to leave the bass to your EQ."

    /// The Overview and summary name for the active correction.
    static let activeName = "Timing only"

    /// Whether a stored lane install is a timing-only design, and whether any of its lanes also changes level (composed
    /// with the Bass step's grids).
    static func describe(_ lanes: RoomCorrectionLaneInstall?) -> (timingOnly: Bool, shapesBass: Bool) {
        guard let design = lanes?.design, design.correctionKind == .timingOnly else { return (false, false) }
        return (true, design.lanes.contains { !RoomCorrectionCorrectionKind.isZeroDB($0.grid) })
    }

    /// The blind ABX's "correction off" side (note 6): the same lanes with zero dB and zero phase, so each lane is a pure
    /// delay of the same declared latency. Level and latency match the timing-only side by construction.
    static func offDesign(of design: RoomCorrectionMultiLaneDesign) -> RoomCorrectionMultiLaneDesign {
        RoomCorrectionMultiLaneDesign(
            latencyMode: design.latencyMode, laneCount: design.laneCount,
            lanes: design.lanes.map { lane in
                var grid = lane.grid
                grid.correctionDB = [Double](repeating: 0, count: grid.correctionDB.count)
                grid.correctionPhaseRadians = [Double](repeating: 0, count: grid.correctionPhaseRadians.count)
                return RoomCorrectionLaneDesign(lane: lane.lane, grid: grid)
            },
            correctionKind: .timingOnly)
    }

    /// Group delay in milliseconds of a phase curve on the (ascending) grid: -dφ/dω by central differences, one-sided at
    /// the ends. Pure maths for the step's graph.
    static func groupDelayMilliseconds(frequenciesHz f: [Double], phaseRadians phi: [Double]) -> [Double] {
        let n = min(f.count, phi.count)
        var out = [Double](repeating: 0, count: n)
        guard n >= 2 else { return out }
        f.withUnsafeBufferPointer { fp in
            phi.withUnsafeBufferPointer { pp in
                out.withUnsafeMutableBufferPointer { n60_measure_group_delay_ms(fp.baseAddress, pp.baseAddress, UInt64(n), $0.baseAddress) }
            }
        }
        return out
    }
}

extension SystemSetupGraphBuilder {
    /// Note 6: a timing-only correction has no dB curve to show; the graph is its group delay, the mean of the front
    /// lanes, from 20 Hz to 1 kHz (the phase correction stops at the 500 Hz phase limit).
    static let timingHighHz = 1_000.0

    static func timing(frequenciesHz: [Double], phaseRadians: [[Double]], sampleRate: Double) -> SystemSetupGraph? {
        let lanes = phaseRadians.filter { $0.count == frequenciesHz.count }
        guard !lanes.isEmpty else { return nil }
        let delays = lanes.map { SystemSetupTimingOnly.groupDelayMilliseconds(frequenciesHz: frequenciesHz, phaseRadians: $0) }
        var mean = [Double](repeating: 0, count: frequenciesHz.count)
        let flat = delays.flatMap { $0 }
        flat.withUnsafeBufferPointer { v in
            mean.withUnsafeMutableBufferPointer { o in
                _ = n60_measure_column_mean(v.baseAddress, UInt32(delays.count), UInt32(o.count), 0, o.baseAddress)
            }
        }
        let top = min(timingHighHz, 0.45 * sampleRate)
        let kept = frequenciesHz.indices.filter { frequenciesHz[$0] >= displayLowHz && frequenciesHz[$0] <= top }
        guard kept.count >= 2 else { return nil }
        let curve = SystemSetupGraphCurve(
            id: "timing", label: "Timing correction (ms)", role: .predicted,
            frequenciesHz: kept.map { frequenciesHz[$0] }, levelsDB: kept.map { mean[$0] })
        return SystemSetupGraph(
            kind: .correction, title: "When each frequency arrives",
            caption: "How much the correction delays or advances each frequency, in milliseconds, so the bass arrives with "
                + "the rest. The level is not changed: your EQ keeps the tone.",
            curves: [curve], lowHz: displayLowHz, highHz: top, hasSeatDetail: false)
    }
}
