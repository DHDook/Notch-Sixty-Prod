import Foundation

// E38 S51 (G120): Levels by ear for layouts of three or more channels on one output device. The trims are the speakers'
// own in the output device profile, read from what plays and written through the profile controller; there is no second
// store. Swift only gathers the choices.
// E38 S53 (G202): on a group of devices or an output with an active crossover the trims are the routing's. One nudge
// moves every driver of a speaker by the same amount, so its balance, crossover, limiters and power limits stay.

struct SystemSetupSpeakerTrim: Equatable, Identifiable {
    var lane: Int
    var role: OutputProgramRole
    /// What plays now; for a speaker with several drivers, the loudest driver's trim.
    var trimDB: Double
    var range: ClosedRange<Double> = SemanticSpeakerCalibration.trimRangeDB

    var id: Int { lane }
    var canLower: Bool { trimDB > range.lowerBound }
    var canRaise: Bool { trimDB < range.upperBound }
}

extension SystemSetupFlowModel {
    /// Every speaker whose trim can be set by ear, in lane order, with the trim that plays now. Empty for a two-channel
    /// pair without a routing (it has its own trims).
    var speakersToTrim: [SystemSetupSpeakerTrim] {
        guard preset == .simple else { return [] }
        if let routing = playingRouting { return routedSpeakersToTrim(routing) }
        guard !simpleCanTrim, arrangement?.outputs.group.isSingleDevice != false,
              let profile = engine.outputDeviceProfileConfiguration, profile.enabled else { return [] }
        return profile.programLayout.roles.enumerated().compactMap { lane, role in
            guard role != .lowFrequencyEffects,
                  let speaker = profile.speakerAssignments.first(where: { $0.role == role }) else { return nil }
            return SystemSetupSpeakerTrim(lane: lane, role: role, trimDB: speaker.calibration?.trimDB ?? 0)
        }
    }

    /// The routing that owns the outputs: a group of devices or an active crossover.
    private var playingRouting: SpeakerRoutingConfiguration? {
        engine.speakerRoutingConfiguration.flatMap { $0.enabled ? $0 : nil }
    }

    /// A speaker is turned up no further than 0 dB, or where it already is when that is higher. Down it goes to -24 dB, and
    /// never so far that a driver with less level than the others would leave the routing's range.
    private func routedSpeakersToTrim(_ routing: SpeakerRoutingConfiguration) -> [SystemSetupSpeakerTrim] {
        let range = SemanticSpeakerCalibration.trimRangeDB
        return engine.routedProgramLayout.roles.enumerated().compactMap { lane, role in
            guard role != .lowFrequencyEffects else { return nil }
            let trims = routing.speakers.filter { $0.source == .program(lane) }.flatMap(\.ways).map(\.trimDB)
            guard let highest = trims.max(), let lowest = trims.min() else { return nil }
            let floor = max(min(highest, range.lowerBound), RoutedWay.trimRangeDB.lowerBound + highest - lowest)
            return SystemSetupSpeakerTrim(
                lane: lane, role: role, trimDB: highest, range: floor...max(highest, range.upperBound))
        }
    }

    /// Nudges one speaker's trim by `deltaDB` inside its range. It plays at once, also while the tone does.
    func nudgeSpeakerTrim(_ role: OutputProgramRole, byDB deltaDB: Double) {
        guard !isChangingSetup, let speaker = speakersToTrim.first(where: { $0.role == role }) else { return }
        let wanted = min(max(speaker.trimDB + deltaDB, speaker.range.lowerBound), speaker.range.upperBound)
        guard wanted != speaker.trimDB else { return }
        do {
            try requireOwnSystem()
            var kept = flow.choices.byEarTrims ?? []
            if var routing = playingRouting {
                let earlier = kept.filter { $0.isRoutedWay == true && $0.role == role }
                kept.removeAll { $0.isRoutedWay == true && $0.role == role }
                for s in routing.speakers.indices where routing.speakers[s].source == .program(speaker.lane) {
                    for w in routing.speakers[s].ways.indices {
                        let before = routing.speakers[s].ways[w]
                        routing.speakers[s].ways[w].trimDB += wanted - speaker.trimDB
                        let way = routing.speakers[s].ways[w]
                        // What Close and Cancel put back: the level before the run first moved this driver, unless it
                        // was changed elsewhere since.
                        let mine = earlier.first { $0.driver == Self.driver(before) && $0.trimDB == before.trimDB }
                        kept.append(.init(
                            role: role, destination: way.endpoint, trimDB: way.trimDB, isRoutedWay: true,
                            driver: Self.driver(before), earlierDB: mine?.earlierDB ?? before.trimDB))
                    }
                }
                try profiles.replaceSelectedSystemSpeakerRouting(routing)
            } else {
                guard var profile = engine.outputDeviceProfileConfiguration,
                      let index = profile.speakerAssignments.firstIndex(where: { $0.role == role }) else { return }
                profile.speakerAssignments[index].calibration = profile.speakerAssignments[index].calibration ?? .init()
                profile.speakerAssignments[index].calibration?.trimDB = wanted
                try profiles.replaceSelectedSystemOutputDeviceProfile(profile)
                kept.removeAll { $0.isRoutedWay != true && $0.role == role }
                kept.append(.init(role: role, destination: profile.speakerAssignments[index].destination, trimDB: wanted))
            }
            flow.choices.byEarTrims = kept
            persistSession()  // a run resumed after a crash puts these trims back
            message = nil
            if level.target == .lane(speaker.lane) { republishNoise() }
        } catch { message = error.localizedDescription }
    }

    /// `routing` with the run's by-ear trims on the drivers that are still at the same output and at the level Close put
    /// back; a driver changed elsewhere keeps its level. nil when nothing changes. A measured alignment is newer than the
    /// trims and is left alone, and so is a run that became a full setup (G231).
    func puttingBackByEarRoutingTrims(
        _ routing: SpeakerRoutingConfiguration, layout: OutputProgramLayout
    ) -> SpeakerRoutingConfiguration? {
        guard preset == .simple, routing.enabled, !flow.choices.alignmentApplied else { return nil }
        let trims = (flow.choices.byEarTrims ?? []).filter { $0.isRoutedWay == true }
        var updated = routing
        Self.forEachWay(of: &updated, layout: layout) { role, way in
            guard let trim = trims.first(where: {
                $0.role == role && $0.destination == way.endpoint && $0.driver == Self.driver(way)
            }), way.trimDB == trim.earlierDB else { return }
            way.trimDB = trim.trimDB
        }
        return updated == routing ? nil : updated
    }

    /// Writes the run's by-ear trims on the routing that plays, when they are not on it.
    func writeByEarRoutingTrims() throws {
        guard let routing = playingRouting,
              let trimmed = puttingBackByEarRoutingTrims(routing, layout: engine.routedProgramLayout) else { return }
        try profiles.replaceSelectedSystemSpeakerRouting(trimmed)
    }

    /// Close and Cancel: each driver that still has the level a nudge gave it gets the level from before, also when its
    /// outputs were exchanged since. Anything else in the routing stays as it is.
    static func undoingByEarRoutingTrims(
        _ routing: SpeakerRoutingConfiguration, layout: OutputProgramLayout, trims: [SystemSetupByEarTrim]
    ) -> SpeakerRoutingConfiguration {
        let routed = trims.filter { $0.isRoutedWay == true }
        var updated = routing
        forEachWay(of: &updated, layout: layout) { role, way in
            let mine = routed.filter { $0.role == role && $0.driver == driver(way) && $0.trimDB == way.trimDB }
            guard let trim = mine.first(where: { $0.destination == way.endpoint }) ?? mine.first,
                  let earlier = trim.earlierDB else { return }
            way.trimDB = earlier
        }
        return updated
    }

    func restoreByEarRoutingTrims(_ trims: [SystemSetupByEarTrim], layout: OutputProgramLayout) throws {
        guard let routing = playingRouting else { return }
        let updated = Self.undoingByEarRoutingTrims(routing, layout: layout, trims: trims)
        if updated != routing { try profiles.replaceSelectedSystemSpeakerRouting(updated) }
    }

    /// The layout the run's routing is numbered by: the wider of the one that plays and the run's own, so that a retry
    /// after the earlier profile is back still finds every lane. Layouts share their lanes' roles up to the shorter one.
    var byEarRunLayout: OutputProgramLayout {
        let playing = engine.routedProgramLayout
        guard let own = flow.choices.arrangement?.layout, own.roles.count > playing.roles.count else { return playing }
        return own
    }

    /// Which driver of its speaker a way is, whatever it is wired to or wherever it is crossed over.
    private static func driver(_ way: RoutedWay) -> String {
        "\(way.name)|\(way.role?.rawValue ?? "")|\(way.highPass != nil)|\(way.lowPass != nil)"
    }

    /// Every driver of every program speaker, with the speaker's role.
    private static func forEachWay(
        of routing: inout SpeakerRoutingConfiguration, layout: OutputProgramLayout,
        _ body: (OutputProgramRole, inout RoutedWay) -> Void
    ) {
        for s in routing.speakers.indices {
            let source = routing.speakers[s].source
            guard source.kind == .program, layout.roles.indices.contains(source.index) else { continue }
            for w in routing.speakers[s].ways.indices { body(layout.roles[source.index], &routing.speakers[s].ways[w]) }
        }
    }

    /// The pair's trim is in the arrangement; this notes what was set by ear, so that putting the speakers back after
    /// a Close (which restored the earlier levels) sets it again (G199).
    func noteByEarPairTrim(_ side: SpeakerFeedRow.Side, _ trimDB: Double) {
        guard let uid = arrangement?.outputs.deviceUID else { return }
        let role: OutputProgramRole = side == .left ? .frontLeft : .frontRight
        var kept = flow.choices.byEarTrims ?? []
        kept.removeAll { $0.isRoutedWay != true && $0.role == role }
        kept.append(.init(role: role, destination: .init(deviceUID: uid, channelIndex: side == .left ? 0 : 1), trimDB: trimDB))
        flow.choices.byEarTrims = kept
        persistSession()
    }

    /// `arrangement` with the run's by-ear trims on its two-channel pair; nil when nothing changes.
    func puttingBackByEarPairTrims(_ arrangement: SystemArrangement) -> SystemArrangement? {
        guard preset == .simple, !flow.choices.alignmentApplied, arrangement.outputs.group.isSingleDevice,
              arrangement.outputs.channelsInUse == 2, let trims = flow.choices.byEarTrims else { return nil }
        var alignment = arrangement.stereoAlignment ?? StereoBassAlignment()
        let range = SpeakerFeedCalibration.trimRangeDB  // narrower than a wide layout's, whose front pair can carry over
        for trim in trims where trim.isRoutedWay != true && trim.destination.deviceUID == arrangement.outputs.deviceUID {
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
            func same(_ other: SystemSetupByEarTrim) -> Bool {
                other.role == live.role && other.destination == live.destination && other.isRoutedWay == nil
            }
            guard live.trimDB != before.first(where: same)?.trimDB ?? 0 else { continue }
            trims.removeAll(where: same)
            trims.append(live)
        }
        guard trims != flow.choices.byEarTrims ?? [] else { return }
        flow.choices.byEarTrims = trims
        if let arrangement, let updated = puttingBackByEarPairTrims(arrangement) { flow.choices.arrangement = updated }
    }

    /// None for a routing: its by-ear trims compare each driver's own level and need no rebasing.
    private static func storedTrims(_ state: PlaybackSystemState) -> [SystemSetupByEarTrim] {
        if state.speakerRouting?.enabled == true { return [] }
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
    /// this a nudge would change the music and not the tone. A two-channel pair and a routing trim after the tone.
    var byEarToneTrimDB: Double {
        guard case .lane(let lane) = level.target, playingRouting == nil else { return 0 }
        return speakersToTrim.first { $0.lane == lane }?.trimDB ?? 0
    }

    /// `profile` with the run's by-ear trims on the speakers that are still at the same output; nil when nothing changes.
    /// A measured alignment is newer than they are and is left alone.
    func puttingBackByEarTrims(_ profile: OutputDeviceProfileConfiguration) -> OutputDeviceProfileConfiguration? {
        guard preset == .simple, profile.enabled, !flow.choices.alignmentApplied, let all = flow.choices.byEarTrims else { return nil }
        let trims = all.filter { $0.isRoutedWay != true }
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
               now.systemArrangement == arrangement { return try writeByEarRoutingTrims() }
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
