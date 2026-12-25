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

    /// The pair's trim is in the arrangement; this notes what was set by ear, so that putting the speakers back after
    /// a Close (which restored the earlier levels) sets it again (G199).
    func noteByEarPairTrim(_ side: SpeakerFeedRow.Side, _ trimDB: Double) {
        guard let uid = arrangement?.outputs.deviceUID else { return }
        let role: OutputProgramRole = side == .left ? .frontLeft : .frontRight
        var kept = flow.choices.byEarTrims ?? []
        kept.removeAll { $0.role == role }
        kept.append(.init(role: role, destination: .init(deviceUID: uid, channelIndex: side == .left ? 0 : 1), trimDB: trimDB))
        flow.choices.byEarTrims = kept
        persistSession()
    }

    /// `arrangement` with the run's by-ear trims on its two-channel pair; nil when nothing changes.
    func puttingBackByEarPairTrims(_ arrangement: SystemArrangement) -> SystemArrangement? {
        guard !flow.choices.alignmentApplied, arrangement.outputs.group.isSingleDevice,
              arrangement.outputs.channelsInUse == 2, let trims = flow.choices.byEarTrims else { return nil }
        var alignment = arrangement.stereoAlignment ?? StereoBassAlignment()
        let range = SpeakerFeedCalibration.trimRangeDB  // narrower than a wide layout's, whose front pair can carry over
        for trim in trims where trim.destination.deviceUID == arrangement.outputs.deviceUID {
            let wanted = min(max(trim.trimDB, range.lowerBound), range.upperBound)
            if trim.role == .frontLeft, trim.destination.channelIndex == 0 { alignment.left.trimDB = wanted }
            if trim.role == .frontRight, trim.destination.channelIndex == 1 { alignment.right.trimDB = wanted }
        }
        guard alignment != arrangement.stereoAlignment ?? StereoBassAlignment() else { return nil }
        var updated = arrangement
        updated.stereoAlignment = alignment
        return updated
    }

    /// On resume: a trim changed on another page since Close (it is no longer what `snapshot`, which Close put back, had)
    /// is newer than the run's by-ear one, which follows it. So resuming never undoes a later turn down.
    func yieldByEarTrimsToLaterEdits(since snapshot: PlaybackSystemState?) {
        guard preset == .simple, step.index > SystemSetupStep.topology.index, let snapshot else { return }
        let before = Self.storedTrims(snapshot)
        var trims = flow.choices.byEarTrims ?? []
        for live in Self.storedTrims(profiles.captureSystemState()) {
            let earlier = before.first { $0.role == live.role && $0.destination == live.destination }
            guard live.trimDB != earlier?.trimDB ?? 0 else { continue }
            trims.removeAll { $0.role == live.role && $0.destination == live.destination }
            trims.append(live)
        }
        guard trims != flow.choices.byEarTrims ?? [] else { return }
        flow.choices.byEarTrims = trims
        if let arrangement, let updated = puttingBackByEarPairTrims(arrangement) { flow.choices.arrangement = updated }
    }

    private static func storedTrims(_ state: PlaybackSystemState) -> [SystemSetupByEarTrim] {
        if let profile = state.outputDeviceProfile, profile.enabled {
            return profile.speakerAssignments.map {
                SystemSetupByEarTrim(role: $0.role, destination: $0.destination, trimDB: $0.calibration?.trimDB ?? 0)
            }
        }
        guard let arrangement = state.systemArrangement, arrangement.outputs.channelsInUse == 2,
              let feeds = arrangement.stereoAlignment else { return [] }
        return [(OutputProgramRole.frontLeft, 0, feeds.left.trimDB), (.frontRight, 1, feeds.right.trimDB)].map {
            SystemSetupByEarTrim(
                role: $0.0, destination: .init(deviceUID: arrangement.outputs.deviceUID, channelIndex: $0.1), trimDB: $0.2)
        }
    }

    private static func untrimmed(_ state: PlaybackSystemState)
        -> (OutputDeviceProfileConfiguration?, SystemArrangement?, BassManagementConfiguration) {
        var profile = state.outputDeviceProfile
        for index in profile.map({ Array($0.speakerAssignments.indices) }) ?? [] {
            profile?.speakerAssignments[index].calibration?.trimDB = 0
        }
        var arrangement = state.systemArrangement
        arrangement?.stereoAlignment?.left.trimDB = 0
        arrangement?.stereoAlignment?.right.trimDB = 0
        return (profile, arrangement, state.bassManagement)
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

    /// A simple run closed after Speakers took its speakers off. Resuming puts them back with their trims (a two-channel
    /// pair's too, G199), unless they are in use already; when that fails, or another output is selected now, the run goes
    /// on at Speakers with the reason.
    func putBackSimpleSpeakers() {
        guard preset == .simple, step.index > SystemSetupStep.topology.index,
              let arrangement, let base = flow.snapshot else { return }
        if arrangement.outputs.group.isSingleDevice, arrangement.outputs.deviceUID != engine.selectedOutputDevice?.uid {
            flow.resumeAtSpeakers(note: "Your speakers were set up on another output. Check them and press Next.")
            rebuildArrangement()
            return
        }
        do {
            let compiled = try SystemArrangementApplier.target(
                for: arrangement, base: base, topologyPreset: topologyPreset, allowsOutputGroups: outputGroupsEnabled)
            let profile = compiled.state.outputDeviceProfile.map { puttingBackByEarTrims($0) ?? $0 }
            let now = profiles.captureSystemState()
            if now.outputDeviceProfile == profile, now.bassManagement == compiled.state.bassManagement,
               now.systemArrangement == arrangement { return }
            // Close left `base` in place. Anything but a trim that differs from it was changed on another page, and is not
            // overwritten without a press of Next.
            if Self.untrimmed(now) != Self.untrimmed(base) {
                flow.resumeAtSpeakers(note: "Your setup was changed on another page. Check your speakers and press Next.")
                rebuildArrangement()
                return
            }
            try applyArrangement()
        } catch {
            flow.resumeAtSpeakers(note: "Your speakers could not be put back: \(error.localizedDescription) Press Next to try again.")
        }
    }
}
