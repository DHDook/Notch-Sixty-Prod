import Foundation

/// E31 S4: everything the Room Correction page lets the user edit that undo covers: the target curve, the per-channel
/// target shaping and the design settings (range, smoothing, boost and cut limits, FIR length, strength). Designs, measurements
/// and the deployed profile are not covered (a design is a result, not a setting). `projectID` is part of the value
/// so loading another project is seen as "not an edit" and clears the history.
struct RoomCorrectionPageEditState: Equatable, Sendable {
    var projectID: UUID?
    var target: RoomCorrectionTargetCurve?
    var shaping: ChannelTargetShaping
    var parameters: RoomCorrectionDesignParameters
    /// E30 G4: the correction strength of the Playback System; an undo designs again at the earlier one.
    var strength = 1.0

    /// Menu wording and coalescing key; nil when the project changed.
    static func describe(
        _ before: RoomCorrectionPageEditState,
        _ after: RoomCorrectionPageEditState
    ) -> (name: String, key: String?)? {
        guard before.projectID == after.projectID else { return nil }
        var changed: [(String, String)] = []
        if before.target != after.target { changed.append(("Target Curve", "target")) }
        if before.shaping != after.shaping { changed.append(("Target Shaping", "shaping")) }
        let p = before.parameters
        let q = after.parameters
        if p.correctionLowHz != q.correctionLowHz { changed.append(("Correction Low Frequency", "low")) }
        if p.correctionHighHz != q.correctionHighHz { changed.append(("Correction High Frequency", "high")) }
        if p.smoothingOctaves != q.smoothingOctaves { changed.append(("Smoothing", "smoothing")) }
        if p.maximumBoostDB != q.maximumBoostDB { changed.append(("Maximum Boost", "boost")) }
        if p.maximumCutDB != q.maximumCutDB { changed.append(("Maximum Cut", "cut")) }
        if p.requestedTapCount != q.requestedTapCount { changed.append(("FIR Length", "taps")) }
        if before.strength != after.strength { changed.append(("Correction Strength", "strength")) }
        guard changed.count == 1, let one = changed.first else { return ("Edit Room Correction", nil) }
        return (one.0, one.1)
    }
}
