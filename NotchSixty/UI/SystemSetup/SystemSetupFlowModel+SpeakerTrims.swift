import Foundation

// E38 S51 (G120): Levels by ear for layouts of three or more channels on one output device. The trims are the speakers'
// own in the output device profile, read from what plays and written through the profile controller; there is no second
// store. Swift only gathers the choices.

struct SystemSetupSpeakerTrim: Equatable, Identifiable {
    var lane: Int
    var role: OutputProgramRole
    var trimDB: Double

    var id: Int { lane }
    var canLower: Bool { trimDB > SemanticSpeakerCalibration.trimRangeDB.lowerBound }
    var canRaise: Bool { trimDB < SemanticSpeakerCalibration.trimRangeDB.upperBound }
}

extension SystemSetupFlowModel {
    /// Every speaker whose trim can be set by ear, in lane order, with the trim that plays now. Empty for a two-channel
    /// pair (it has its own trims), an output of several devices and an active crossover.
    var speakersToTrim: [SystemSetupSpeakerTrim] {
        guard preset == .simple, !simpleCanTrim, engine.speakerRoutingConfiguration?.enabled != true,
              arrangement?.outputs.group.isSingleDevice != false,
              let profile = engine.outputDeviceProfileConfiguration, profile.enabled else { return [] }
        return profile.programLayout.roles.enumerated().compactMap { lane, role in
            guard role != .lowFrequencyEffects,
                  let speaker = profile.speakerAssignments.first(where: { $0.role == role }) else { return nil }
            return SystemSetupSpeakerTrim(lane: lane, role: role, trimDB: speaker.calibration?.trimDB ?? 0)
        }
    }

    /// Nudges one speaker's trim by `deltaDB` inside the calibration range. It plays at once, also while the tone does.
    func nudgeSpeakerTrim(_ role: OutputProgramRole, byDB deltaDB: Double) {
        guard !isChangingSetup, let speaker = speakersToTrim.first(where: { $0.role == role }),
              var profile = engine.outputDeviceProfileConfiguration,
              let index = profile.speakerAssignments.firstIndex(where: { $0.role == role }) else { return }
        let range = SemanticSpeakerCalibration.trimRangeDB
        let wanted = min(max(speaker.trimDB + deltaDB, range.lowerBound), range.upperBound)
        guard wanted != speaker.trimDB else { return }
        profile.speakerAssignments[index].calibration = profile.speakerAssignments[index].calibration ?? .init()
        profile.speakerAssignments[index].calibration?.trimDB = wanted
        do {
            try requireOwnSystem()
            try profiles.replaceSelectedSystemOutputDeviceProfile(profile)
            var kept = flow.choices.byEarTrims ?? []
            kept.removeAll { $0.role == role }
            kept.append(.init(role: role, destination: profile.speakerAssignments[index].destination, trimDB: wanted))
            flow.choices.byEarTrims = kept
            persistSession()  // a run resumed after a crash puts these trims back
            message = nil
            if level.target == .lane(speaker.lane) { republishNoise() }
        } catch { message = error.localizedDescription }
    }

    /// What the by-ear tone is lowered by. In a wide layout the graph adds the tone after the speaker's trim, so without
    /// this a nudge would change the music and not the tone. A two-channel pair trims after the tone.
    var byEarToneTrimDB: Double {
        guard case .lane(let lane) = level.target else { return 0 }
        return speakersToTrim.first { $0.lane == lane }?.trimDB ?? 0
    }

    /// `profile` with the run's by-ear trims on the speakers that are still at the same output; nil when nothing changes.
    /// A measured alignment is newer than they are and is left alone.
    func puttingBackByEarTrims(_ profile: OutputDeviceProfileConfiguration) -> OutputDeviceProfileConfiguration? {
        guard profile.enabled, !flow.choices.alignmentApplied, let trims = flow.choices.byEarTrims else { return nil }
        var updated = profile
        for index in updated.speakerAssignments.indices {
            let speaker = updated.speakerAssignments[index]
            guard let trim = trims.first(where: { $0.role == speaker.role && $0.destination == speaker.destination }),
                  trim.trimDB != speaker.calibration?.trimDB ?? 0 else { continue }
            updated.speakerAssignments[index].calibration = speaker.calibration ?? .init()
            updated.speakerAssignments[index].calibration?.trimDB = trim.trimDB
        }
        return updated == profile ? nil : updated
    }

    /// A simple run of a wide layout, closed after Speakers, took its speakers off. Resuming puts them back with their
    /// trims, unless they are in use already; when that fails the run goes on at Speakers with the reason.
    func putBackSimpleSpeakers() {
        guard preset == .simple, !simpleCanTrim, step.index > SystemSetupStep.topology.index,
              let arrangement, let base = flow.snapshot else { return }
        do {
            let compiled = try SystemArrangementApplier.target(
                for: arrangement, base: base, topologyPreset: topologyPreset, allowsOutputGroups: outputGroupsEnabled)
            let profile = compiled.state.outputDeviceProfile.map { puttingBackByEarTrims($0) ?? $0 }
            let now = profiles.captureSystemState()
            if now.outputDeviceProfile == profile, now.bassManagement == compiled.state.bassManagement,
               now.systemArrangement == arrangement { return }
            try applyArrangement()
        } catch {
            flow.resumeAtSpeakers(note: "Your speakers could not be put back: \(error.localizedDescription) Press Next to try again.")
        }
    }
}
