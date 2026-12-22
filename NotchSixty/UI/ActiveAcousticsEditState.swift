import Foundation

/// E31 S5: everything the Active Acoustics page edits that undo covers: the Playback Adaptation mode and its tuning
/// (strength, level compensation, timing, confidence, model position, SPL reference) and the Quiet Zone tuning and
/// protection ceilings. `systemID` is part of the value, so switching the Playback System is "not an edit" and clears
/// the history.
///
/// Never covered, by construction: the live arm (`LiveTreatmentArm`, not stored here), the Quiet Zone `enabled` flag
/// (forced to false in this value; the controller sets it from the arm alone), the measured quiet baseline, results
/// and measurements. An undo therefore cannot arm anything, and applying a value never turns live output on.
struct ActiveAcousticsEditState: Equatable, Sendable {
    var systemID: UUID?
    var mode: ActiveAcousticsPlaybackAdaptationMode
    var strength: Double
    var levelCompensationEnabled: Bool
    var maximumLevelCompensationDB: Double
    var attackSeconds: Double
    var releaseSeconds: Double
    var minimumSeparationConfidence: Double
    var playbackModelPositionID: UUID?
    var optionalDBSPLAt0DBFS: Double?
    /// Quiet Zone tuning and ceilings, with `enabled` always false.
    var quietZone: ActiveQuietZoneConfiguration

    /// Menu wording and coalescing key; nil when the Playback System changed.
    static func describe(
        _ before: ActiveAcousticsEditState,
        _ after: ActiveAcousticsEditState
    ) -> (name: String, key: String?)? {
        guard before.systemID == after.systemID else { return nil }
        let fields = EditStepNaming.changedFields(before, after)
        guard fields.count == 1, let field = fields.first else { return ("Edit Active Acoustics", nil) }
        let names = [
            "mode": "Playback Adaptation", "strength": "Adaptation Strength",
            "levelCompensationEnabled": "Level Compensation", "maximumLevelCompensationDB": "Maximum Level Compensation",
            "attackSeconds": "Adaptation Attack", "releaseSeconds": "Adaptation Release",
            "minimumSeparationConfidence": "Separation Confidence", "playbackModelPositionID": "Listening Position",
            "optionalDBSPLAt0DBFS": "SPL Reference", "quietZone": "Quiet Zone Settings",
        ]
        return (names[field] ?? EditStepNaming.humanized(field), field)
    }

    // MARK: Live state and apply

    @MainActor
    static func current(ambient: AmbientCompensationController, quietZone: ActiveQuietZoneController) -> ActiveAcousticsEditState {
        let c = ambient.configuration
        var zone = quietZone.configuration
        zone.enabled = false
        return ActiveAcousticsEditState(
            systemID: ambient.profiles.selectedSystemProfileID,
            mode: c.effectivePlaybackAdaptationMode,
            strength: c.strength,
            levelCompensationEnabled: c.levelCompensationEnabled,
            maximumLevelCompensationDB: c.maximumLevelCompensationDB,
            attackSeconds: c.attackSeconds,
            releaseSeconds: c.releaseSeconds,
            minimumSeparationConfidence: c.minimumSeparationConfidence,
            playbackModelPositionID: c.playbackModelPositionID,
            optionalDBSPLAt0DBFS: c.optionalDBSPLAt0DBFS,
            quietZone: zone)
    }

    /// Puts `target` back through the same validated setters the cards use, only for the parts that differ. A setter
    /// that refuses (validation, no Playback System, a mode that cannot start) leaves the parts already written put
    /// back, and the error is rethrown so the page can show the reason. The arm is never read or written here.
    @MainActor
    static func apply(
        _ target: ActiveAcousticsEditState,
        ambient: AmbientCompensationController,
        quietZone: ActiveQuietZoneController
    ) throws {
        let start = current(ambient: ambient, quietZone: quietZone)
        do { try write(target, over: start, ambient: ambient, quietZone: quietZone) } catch {
            try? write(start, over: current(ambient: ambient, quietZone: quietZone), ambient: ambient, quietZone: quietZone)
            throw error
        }
    }

    @MainActor
    private static func write(
        _ target: ActiveAcousticsEditState,
        over live: ActiveAcousticsEditState,
        ambient: AmbientCompensationController,
        quietZone: ActiveQuietZoneController
    ) throws {
        guard target.systemID == live.systemID else { throw ProductProfileError.selectedSystemProfileRequired }
        if target.mode != live.mode { try ambient.setPlaybackAdaptationMode(target.mode) }
        if target.strength != live.strength { try ambient.setStrength(target.strength) }
        if target.levelCompensationEnabled != live.levelCompensationEnabled {
            try ambient.setLevelCompensationEnabled(target.levelCompensationEnabled)
        }
        if target.maximumLevelCompensationDB != live.maximumLevelCompensationDB {
            try ambient.setMaximumLevelCompensationDB(target.maximumLevelCompensationDB)
        }
        if target.attackSeconds != live.attackSeconds || target.releaseSeconds != live.releaseSeconds {
            try ambient.setTiming(attackSeconds: target.attackSeconds, releaseSeconds: target.releaseSeconds)
        }
        if target.minimumSeparationConfidence != live.minimumSeparationConfidence {
            try ambient.setMinimumSeparationConfidence(target.minimumSeparationConfidence)
        }
        if target.playbackModelPositionID != live.playbackModelPositionID {
            try ambient.setPlaybackModelPosition(target.playbackModelPositionID)
        }
        if target.optionalDBSPLAt0DBFS != live.optionalDBSPLAt0DBFS {
            try ambient.setOptionalSPLReference(target.optionalDBSPLAt0DBFS)
        }
        if target.quietZone != live.quietZone {
            // `replaceConfiguration` validates the ceilings as a fresh edit and sets `enabled` from the arm alone.
            var zone = target.quietZone
            zone.enabled = quietZone.configuration.enabled
            try quietZone.replaceConfiguration(zone)
        }
    }
}
