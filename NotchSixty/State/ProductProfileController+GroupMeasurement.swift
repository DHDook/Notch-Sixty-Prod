import Foundation

// E39 S6b: where a measured design is read from and written to. A single device keeps its output device profile; an output
// group keeps the same calibration values in its speaker routing. Both are stored with the Playback System by its own writer
// (E39 S6d), which refuses before anything changes while the system's crossover is not loaded, and puts engine and store
// back when either refuses. Main actor, control plane only; never sets an arm.

/// A design finished after another Playback System was selected.
struct DesignedSystemChangedError: LocalizedError, Equatable {
    var errorDescription: String? {
        "Another Playback System was selected while this was being designed, so it was not applied. Measure and design again for this system."
    }
}

/// What a design changes, for Revert.
enum MeasurementCalibrationSnapshot: Equatable, Sendable {
    case profile(OutputDeviceProfileConfiguration?)
    case routing(SpeakerRoutingConfiguration?)
}

extension ProductProfileController {
    /// The profile a design reads: the output group's, derived from its routing, else the selected system's own. nil for a
    /// group that cannot be measured, so a design never lands in a profile the group does not play.
    var measurementProfile: OutputDeviceProfileConfiguration? {
        guard engine.activeOutputGroup != nil else { return selectedSystemOutputDeviceProfile }
        return (try? engine.measurementGroupProfile()) ?? nil
    }

    /// What the Speaker Lab and the speaker optimizer measure (E39 S6c, G21): the output group's profile, derived from its
    /// routing, else the enabled profile stored with the system; nil without one. Throws the reason a group is refused.
    /// `activeDrivers` is for the Lab, which sweeps the drivers of an active speaker one by one.
    func labProfile(activeDrivers: Bool) throws -> OutputDeviceProfileConfiguration? {
        if engine.activeOutputGroup != nil {
            return activeDrivers ? try engine.measurementLabGroupProfile() : try engine.measurementGroupProfile()
        }
        guard let profile = selectedSystemProfile?.state.outputDeviceProfile, profile.enabled else { return nil }
        return profile
    }

    /// The routing whose drivers the Lab sweeps: what the group plays, else the one stored with the system.
    var labSpeakerRouting: SpeakerRoutingConfiguration? {
        engine.activeOutputGroup != nil ? engine.speakerRoutingConfiguration : selectedSystemProfile?.state.speakerRouting
    }

    /// Why the group cannot be measured by the Lab (or the optimizer), or nil.
    func labGroupRefusal(activeDrivers: Bool) -> String? {
        do { _ = try labProfile(activeDrivers: activeDrivers); return nil } catch { return error.localizedDescription }
    }

    /// Every write of a group's calibration checks this first: while the selected system's crossover is not loaded, the
    /// group in the engine is not that system's. Nothing to check without a group.
    func requireGroupCrossoverLoaded() throws {
        if engine.activeOutputGroup != nil, let block = storedCrossoverBlock { throw block }
    }

    /// A design is for the system that was selected when it started. The next one can have its own crossover loaded, so
    /// the check above is not enough. Asked after the last wait, right before the design is written.
    func requireSystemSelected(_ id: UUID?) throws {
        guard selectedSystemProfileID == id else { throw DesignedSystemChangedError() }
    }

    /// Writes `profile` back: into the ways the group's speakers and subs play through, else the output device profile.
    func applyMeasurementProfile(_ profile: OutputDeviceProfileConfiguration) throws {
        guard engine.activeOutputGroup != nil else {
            try replaceSelectedSystemOutputDeviceProfile(profile)
            return
        }
        try requireGroupCrossoverLoaded()
        guard let routing = engine.speakerRoutingConfiguration else { throw OutputGroupMeasurementIssue.noRouting }
        try replaceSelectedSystemSpeakerRouting(try OutputGroupMeasurement.writing(profile, into: routing))
    }

    /// The bass step on a group: the levels and the room lanes that belong with them, stored in one write, so either both
    /// are in force or neither is.
    func applyGroupMeasurementProfile(
        _ profile: OutputDeviceProfileConfiguration, roomCorrection: RoomCorrectionConfiguration
    ) throws {
        try requireGroupCrossoverLoaded()
        guard let routing = engine.speakerRoutingConfiguration else { throw OutputGroupMeasurementIssue.noRouting }
        try replaceSelectedSystemGroupCalibration(
            routing: try OutputGroupMeasurement.writing(profile, into: routing), roomCorrection: roomCorrection)
    }

    /// The route whose lanes a design lands on: the output group's, else the enabled profile's on the selected output.
    /// nil on the filter path (no enabled profile).
    func measurementLaneRoutePlan() throws -> LiveNChannelOutputRoutePlan? {
        if engine.activeOutputGroup != nil { return try engine.measurementRoutePlan() }
        guard let profile = selectedSystemOutputDeviceProfile, profile.enabled,
              let output = engine.selectedOutputDevice else { return nil }
        return try profile.makeLivePlan(
            availableDevices: engine.outputDevices, sampleRate: output.nominalSampleRate,
            selectedOutputUID: output.uid, bassManagementEnabled: engine.bassManagementConfiguration.enabled)
    }

    func measurementCalibrationSnapshot() -> MeasurementCalibrationSnapshot {
        engine.activeOutputGroup != nil
            ? .routing(engine.speakerRoutingConfiguration) : .profile(selectedSystemOutputDeviceProfile)
    }

    /// Puts a calibration back, and with it the room correction that belongs to it (`room`; nil leaves it). On a group both
    /// are one write (E39 G55); on one device the calibration goes back in force when the room correction is refused.
    func restoreMeasurementCalibration(
        _ snapshot: MeasurementCalibrationSnapshot,
        room: (configuration: RoomCorrectionConfiguration, summary: RoomCorrectionCalibrationSummary?)? = nil
    ) throws {
        switch snapshot {
        case .profile(let profile):
            let current = selectedSystemOutputDeviceProfile
            try replaceSelectedSystemOutputDeviceProfile(profile)
            guard let room else { return }
            do {
                try replaceSelectedSystemRoomCorrection(room.configuration, calibrationSummary: room.summary)
            } catch {
                try? replaceSelectedSystemOutputDeviceProfile(current)
                throw error
            }
        case .routing(let earlier):
            if let block = storedCrossoverBlock { throw block }
            guard let earlier, let current = engine.speakerRoutingConfiguration else { throw OutputGroupMeasurementIssue.noRouting }
            let routing = try OutputGroupMeasurement.restoringCalibration(of: earlier, in: current)
            guard let room else { return try replaceSelectedSystemSpeakerRouting(routing) }
            try replaceSelectedSystemGroupCalibration(
                routing: routing, roomCorrection: room.configuration, summary: room.summary)
        }
    }
}

// MARK: - What a group's calibration was designed from (S6c, G25)

extension AudioIOEngine {
    /// The summary stored with the active group's calibration, while it still describes the speakers and subs it has.
    var groupCalibrationSummary: MultichannelCalibrationDeploymentSummary? {
        guard activeOutputGroup != nil, let routing = speakerRoutingConfiguration, let summary = routing.measuredCalibration,
              (try? summary.validate()) != nil,
              summary.subwooferCount == routing.speakers.filter({ $0.source.kind == .sub }).count,
              summary.speakerCount == routing.speakers.filter({ $0.source.kind == .program }).count else { return nil }
        return summary
    }
}

enum OutputGroupCalibrationText {
    static func line(_ summary: MultichannelCalibrationDeploymentSummary) -> String {
        let seats = summary.seatCount == 1 ? "1 seat" : "\(summary.seatCount) seats"
        let speakers = summary.speakerCount == 1 ? "1 speaker" : "\(summary.speakerCount) speakers"
        let subs = summary.subwooferCount == 0 ? "" : summary.subwooferCount == 1 ? " and 1 sub" : " and \(summary.subwooferCount) subs"
        let rate = String(format: "%.1f kHz", summary.sampleRate / 1_000)
        return "Calibrated \(summary.deployedAt.formatted(date: .abbreviated, time: .shortened)) for \"\(summary.targetName)\": \(speakers)\(subs), \(seats), measured at \(rate)."
    }
}
