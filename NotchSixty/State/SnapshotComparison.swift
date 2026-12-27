import Foundation

// E31 S7 (design note 8), behind `e31.signal-path`: configuration snapshots as Blind Listening sides. A snapshot side is
// a system side: its content settings plus an `AuditionOverride` (room correction, bass management) taken from the
// snapshot, played as one faded republish through `SystemAuditionPlaying.applySide`, level- and latency-matched on the
// built graphs by `BlindLiveComparison.makeSystemService` (the E12 S26 service). The snapshot is applied for the session
// only: nothing here writes the snapshot store, a profile or the engine's stored configuration, and closing the test
// restores what was playing (`LiveComparisonEngine.restoreApplied` clears the audition slot).
//
// Never armed: a snapshot holds no arm or ANC authorisation (S6), and a side never changes the Quiet Zone or MIMO state.
// A snapshot whose system differs from the running one in anything the override cannot play (output, speaker
// arrangement or layout, routing, Playback System controls, the plug-in rack) is listed greyed with the reason.
//
// Control plane, main actor. Allocation: allocates (offline). Synchronisation: none. Latency, sample rate and channels:
// as the system sides (padded to the longer side, any rate to 384 kHz, the running layout). Reset: none held here.

extension ComparisonCandidates {
    /// One side per snapshot, newest first. `outputUID` is the selected output; `rack` is the plug-in rack playing now;
    /// `resolve` finds a snapshot's room correction among the stored ones (nil: no longer stored). `outOfDate` says why a
    /// seat preset's correction is not used although it is stored (E10 G9).
    static func snapshots(
        _ snapshots: [ConfigurationSnapshot], context: SystemAuditionContext?, outputUID: String?,
        rack: AudioUnitRackConfiguration, resolve: (ConfigurationSnapshotCorrection) -> RoomCorrectionConfiguration?,
        outOfDate: (ConfigurationSnapshotCorrection) -> SeatPresetSnapshotMatch? = { _ in nil }
    ) -> [ComparisonCandidate] {
        snapshots.map { snapshot in
            var candidate = ComparisonCandidate(
                kind: .snapshot(snapshot.id), name: "Snapshot: \(snapshot.name)",
                state: ContentABAuditionState(contentState: snapshot.content))
            candidate.unavailableReason = SnapshotSideEligibility.reason(
                snapshot, context: context, outputUID: outputUID, rack: rack, resolve: resolve, outOfDate: outOfDate,
                override: &candidate.systemOverride)
            // The page-wide reasons (no playback, treatment live) read the same on every side; the rest name the snapshot.
            if let context, let reason = candidate.unavailableReason, reason != context.refusal {
                candidate.unavailableReason = "\(snapshot.name) \(reason)"
            }
            return candidate
        }
    }
}

enum SnapshotSideEligibility {
    /// Why `snapshot` cannot be a side now (nil: it can), and the override that plays it.
    static func reason(
        _ snapshot: ConfigurationSnapshot, context: SystemAuditionContext?, outputUID: String?,
        rack: AudioUnitRackConfiguration, resolve: (ConfigurationSnapshotCorrection) -> RoomCorrectionConfiguration?,
        outOfDate: (ConfigurationSnapshotCorrection) -> SeatPresetSnapshotMatch? = { _ in nil },
        override: inout AuditionOverride?
    ) -> String? {
        override = nil
        guard let context else { return "Start playback with music to compare snapshots." }
        if let refusal = context.refusal { return refusal }
        // Q4 and design note 8: two snapshots for different outputs are never compared; the side must be this output's.
        if snapshot.outputDeviceUID != outputUID { return "was taken on a different output" }
        if snapshot.content.audioUnitRack != rack { return "uses a different plug-in rack" }
        var saved = snapshot.system.numberingLanesWithLFE  // as a restore reads it (E39 S6c, G23)
        if let correction = snapshot.correction {
            guard let resolved = resolve(correction) else {
                if case .outOfDate(let name, let reasons)? = outOfDate(correction) {
                    return "uses the seat preset \"\(name)\", which no longer fits: \(reasons.joined(separator: " "))"
                }
                return "uses a room correction that is no longer stored"
            }
            saved.roomCorrection.filter = resolved.filter
            saved.roomCorrection.lanes = resolved.lanes
        }
        let result = SystemSideEligibility.evaluate(saved: saved, context: context, allowsSameSystem: true)
        override = result.override
        return result.reason
    }
}
