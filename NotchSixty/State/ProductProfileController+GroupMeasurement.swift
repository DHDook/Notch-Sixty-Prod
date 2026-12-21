import Foundation

// E39 S6b: where a measured design is read from and written to. A single device keeps its output device profile; an output
// group keeps the same calibration values in its speaker routing. Main actor, control plane only; never sets an arm.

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

    /// Writes `profile` back: into the ways the group's speakers and subs play through, else the output device profile.
    func applyMeasurementProfile(_ profile: OutputDeviceProfileConfiguration) throws {
        guard engine.activeOutputGroup != nil else {
            try replaceSelectedSystemOutputDeviceProfile(profile)
            return
        }
        guard let routing = engine.speakerRoutingConfiguration else { throw OutputGroupMeasurementIssue.noRouting }
        try engine.replaceSpeakerRoutingConfiguration(try OutputGroupMeasurement.writing(profile, into: routing))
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

    func restoreMeasurementCalibration(_ snapshot: MeasurementCalibrationSnapshot) throws {
        switch snapshot {
        case .profile(let profile): try replaceSelectedSystemOutputDeviceProfile(profile)
        case .routing(let earlier):
            guard let earlier, let current = engine.speakerRoutingConfiguration else { throw OutputGroupMeasurementIssue.noRouting }
            try engine.replaceSpeakerRoutingConfiguration(
                try OutputGroupMeasurement.restoringCalibration(of: earlier, in: current))
        }
    }

    /// Puts back the output group and speaker routing of `state`, for a guided setup that is cancelled or closed. The
    /// engine refuses a routing that reads sub lanes while bass management is off, so for one it comes on first; the
    /// caller writes `state.bassManagement` afterwards either way.
    func restoreSpeakerRouting(from state: PlaybackSystemState) throws {
        engine.setOutputGroup(state.systemArrangement?.outputs.group ?? state.speakerRouting?.outputGroup)
        guard state.speakerRouting != engine.speakerRoutingConfiguration else { return }
        if let routing = state.speakerRouting, routing.enabled, routing.subwooferSourceCount > 0 {
            try replaceSelectedSystemBassManagement(state.bassManagement)
        }
        try engine.replaceSpeakerRoutingConfiguration(state.speakerRouting)
    }
}
