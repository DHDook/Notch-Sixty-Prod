import Foundation

// E38 S51 (G120): a speaker's trim can change while a single-device layout of the output device profile plays. The trim
// is a gain on the speaker's lane, so the running graph takes it like any other gain edit; every other profile change
// still needs a stopped session. Main actor only; nothing here runs on an audio thread.
extension AudioIOEngine {
    /// Applies `configuration` to the running graph when only speaker trims differ from the profile that plays. False
    /// when this is not such an edit (the caller goes on as before). Throws, with the earlier trims still playing and
    /// stored, when the graph refuses.
    func applyLiveSpeakerTrims(_ configuration: OutputDeviceProfileConfiguration) throws -> Bool {
        guard outputDeviceProfileConfiguration != configuration, takesLiveSpeakerTrims(from: configuration),
              let session = nChannelTransportSession else { return false }
        try configuration.validateSpeakerTrims()
        let earlier = session.routePlan.speakerCalibrations
        let receipt = try publishing {
            session.setSpeakerCalibrations(configuration.speakerCalibrationsByRole)
            do { try republishLiveGraph(currentLiveGraphInputs) } catch {
                session.setSpeakerCalibrations(earlier)
                throw error
            }
        }
        commitOutputDeviceProfileConfiguration(configuration, after: receipt)
        refreshSeatLevelContour()  // the speaker trims move the level at the seat
        clearLastErrorUnlessHeld()
        return true
    }

    /// True while a single-device layout plays and `configuration` is that layout, apart from its speakers' trims.
    func takesLiveSpeakerTrims(from configuration: OutputDeviceProfileConfiguration?) -> Bool {
        guard lifecycle.state == .running, liveGraphEditsAvailable,
              let session = nChannelTransportSession, !session.routePlan.isRouted,
              let current = outputDeviceProfileConfiguration, current.enabled, let configuration else { return false }
        return current == configuration || current.differsOnlyInSpeakerTrims(from: configuration)
    }
}

extension OutputDeviceProfileConfiguration {
    var speakerCalibrationsByRole: [OutputProgramRole: SemanticSpeakerCalibration] {
        Dictionary(speakerAssignments.compactMap { speaker in speaker.calibration.map { (speaker.role, $0) } },
                   uniquingKeysWith: { first, _ in first })
    }

    /// True when the two profiles are the same apart from their speakers' trims (no calibration is a neutral one).
    func differsOnlyInSpeakerTrims(from other: OutputDeviceProfileConfiguration) -> Bool {
        func withoutTrims(_ profile: OutputDeviceProfileConfiguration) -> OutputDeviceProfileConfiguration {
            var profile = profile
            for index in profile.speakerAssignments.indices {
                var calibration = profile.speakerAssignments[index].calibration ?? SemanticSpeakerCalibration()
                calibration.trimDB = 0
                profile.speakerAssignments[index].calibration = calibration
            }
            return profile
        }
        return self != other && withoutTrims(self) == withoutTrims(other)
    }

    fileprivate func validateSpeakerTrims() throws {
        for speaker in speakerAssignments { try speaker.calibration?.validate() }
    }
}
