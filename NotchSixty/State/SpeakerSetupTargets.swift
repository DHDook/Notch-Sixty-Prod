import Foundation

// E39 S6h: the setup value a chosen speaker arrangement stands for. Full setup, the Output Routing page, the Speakers page
// and the Dashboard's output picker all build it here, so each keeps the same levels, crossover and driver protection.
// Reads the engine and the selected system; writes nothing. Main actor, control plane only.

@MainActor
enum SpeakerSetupTargets {
    struct Speakers {
        var target: SpeakerSetupState
        /// The arrangement with the levels its outputs play with now.
        var arrangement: SystemArrangement
        /// The question to ask first: the change leaves an active crossover behind on another device (G114). Full setup only.
        var droppedCrossover: HighPassLowering?
        /// G140: the same question for a device used again, from what its outputs are remembered to feed. Full setup only.
        var earlierCrossover: HighPassLowering?
        /// The speakers that lose their delay and polarity, for the page to say.
        var resetNote: String?
    }

    /// `arrangement` compiled into a setup value. The outputs keep the levels, the limiters and, where a speaker stays on its
    /// output, everything else they play with (`PlayedLevels`). `earlier` is the setup from before a Full setup run.
    /// `chosenOutput` is the one device to play on when there is no group; without it a page's edit of a single device keeps
    /// the selected output and its routing as they are. `played`: what the run played before, newest first.
    /// `followsSpeakers` (G170): a moved speaker keeps its delay and polarity, when the new setup still plays on a device
    /// that plays now. The Dashboard's choice of another output passes false. `moved`: what an edit moved, new output to
    /// old.
    static func speakers(
        _ arrangement: SystemArrangement, base: PlaybackSystemState, topologyPreset: SystemSetupTopologyPreset,
        chosenOutput: String?, earlier: SpeakerSetupState? = nil, played: [SpeakerSetupState] = [],
        followsSpeakers: Bool = true, moved: [PhysicalOutputEndpoint: PhysicalOutputEndpoint] = [:],
        engine: AudioIOEngine, profiles: ProductProfileController
    ) throws -> Speakers {
        var arrangement = arrangement
        let group: OutputGroup? = arrangement.outputs.group.isSingleDevice ? nil : arrangement.outputs.group
        let live = SpeakerSetupState.capture(engine: engine, profiles: profiles)
        let leavesGroup = group == nil && (live.group.value ?? nil) != nil
        let selected = live.selectedOutputUID.value ?? nil
        let staysPut = group == nil && !leavesGroup && chosenOutput == nil
        let device = group?.leaderUID ?? chosenOutput ?? (staysPut ? selected : arrangement.outputs.deviceUID)
        let names = Dictionary(engine.outputDevices.map { ($0.uid, $0.name) }, uniquingKeysWith: { first, _ in first })
        let playing = (live.group.value ?? nil)?.deviceUIDs ?? [selected].compactMap { $0 }
        let sharesADevice = !Set(group?.deviceUIDs ?? [device].compactMap { $0 }).isDisjoint(with: playing)
        let levels = PlayedLevels(
            now: live, before: earlier, played: played, deviceNames: names,
            followsSpeakers: followsSpeakers && sharesADevice, moved: moved)
        let layout = arrangement.layout
        let liveRouting = live.routing.value ?? nil

        let before = played + [earlier].compactMap { $0 }

        var oneDeviceRouting = liveRouting
        if group != nil { oneDeviceRouting = nil } else if !staysPut, let device {
            oneDeviceRouting = keptRouting(
                on: device, live: liveRouting, earlier: lastSetup(onlyOn: device, before)?.routing.value ?? nil,
                before: selected == device ? [] : before, leavesGroup: leavesGroup, arrangement: arrangement)
        }
        // Q15, G37: the devices of a group are left for one without the crossover, so its speakers would get everything.
        if leavesGroup, let driver = SpeakerSetupPlanner.unfilteredDriver(from: liveRouting, to: oneDeviceRouting) {
            throw SpeakerSetupRefusal.crossoverLost(speaker: driver)
        }
        if oneDeviceRouting != liveRouting { oneDeviceRouting = try levels.keeping(in: oneDeviceRouting, layout) }
        if group == nil, oneDeviceRouting?.enabled != true, arrangement.outputs.channelsInUse == 2, let device {
            arrangement.stereoAlignment = try levels.keeping(in: arrangement.stereoAlignment, on: device)
        }
        let (compiled, state) = try SystemArrangementApplier.target(
            for: arrangement, base: base, topologyPreset: topologyPreset, allowsOutputGroups: true)

        var target = SpeakerSetupState()
        target.arrangement = .captured(arrangement)
        target.group = .captured(group)
        target.selectedOutputUID = .captured(device)
        let sameSingleDevice = group == nil && !leavesGroup && selected == device
        target.associatedOutputUID = sameSingleDevice ? live.associatedOutputUID : .captured(device)
        target.stereoAlignment = .captured(compiled.stereoAlignment)
        let routing = try group == nil ? oneDeviceRouting : levels.keeping(in: compiled.speakerRouting, layout)
        target.routing = .captured(routing)
        try requireEarlierFilters(
            before, live: live, routing: routing, arrangement: compiled, group: group, device: device, names)
        var bass = state.bassManagement
        var profile = state.outputDeviceProfile
        if group == nil, routing?.enabled != true { profile = try levels.keeping(in: profile) }
        if group == nil, !staysPut, let routing, routing.enabled {
            // A kept crossover plays, not the profile: it decides the bass switch (G39), and the profile must fit it.
            bass.enabled = SpeakerSetupState.subLaneCount(routing) > 0
            profile = [profile, live.outputDeviceProfile.value ?? nil].compactMap { $0 }.first {
                !$0.enabled || (try? $0.validateStructure(bassManagementEnabled: bass.enabled)) != nil
            }
        }
        target.bass = .captured(bass)
        target.outputDeviceProfile = .captured(profile)
        return Speakers(
            target: target, arrangement: arrangement,
            droppedCrossover: droppedCrossover(from: live, to: routing, on: device, names),
            earlierCrossover: HighPassLoweringCheck.leftBehind(
                on: Set(SpeakerSetupPlanner.devicesInUse(target)).subtracting(SpeakerSetupPlanner.devicesInUse(live)).sorted(),
                playing: routing, references: profiles.selectedHighPassReferences, names: names),
            resetNote: levels.resetNote(in: target))
    }

    /// A run that went to another device and comes back: the drivers there had filters before, which the setup that plays
    /// now knows nothing about. Judged for each device that does not play now, with the last setup of this run on it.
    private static func requireEarlierFilters(
        _ before: [SpeakerSetupState], live: SpeakerSetupState, routing: SpeakerRoutingConfiguration?,
        arrangement: CompiledArrangement, group: OutputGroup?, device: String?, _ names: [String: String]
    ) throws {
        var target = SpeakerSetupState()
        target.routing = .captured(routing)
        target.outputDeviceProfile = .captured(arrangement.outputDeviceProfile)
        target.group = .captured(group)
        target.selectedOutputUID = .captured(device)
        for uid in Set(SpeakerSetupPlanner.devicesInUse(target)).subtracting(SpeakerSetupPlanner.devicesInUse(live)).sorted() {
            guard var had = lastSetup(on: uid, before)?.routing.value ?? nil, had.enabled else { continue }
            let owners = SpeakerSetupPlanner.owners(had)
            for index in had.speakers.indices {
                had.speakers[index].ways.removeAll { $0.endpoint.deviceUID != uid || owners[$0.endpoint]?.1.id != $0.id }
            }
            had.speakers.removeAll { $0.ways.isEmpty }
            had.matrix = []
            var from = SpeakerSetupState()
            from.routing = .captured(had)
            let device = names[uid] ?? "the other device"
            do { try SpeakerSetupPlanner.checkCrossoverKept(from: from, target: target) } catch
                SpeakerSetupRefusal.crossoverLost(let speaker) {
                throw SpeakerSetupRefusal.earlierCrossoverLost(speaker: speaker, device: device)
            }
            if let lowered = HighPassLoweringCheck.lowered(from: had, to: routing, references: [:]) {
                throw SpeakerSetupRefusal.earlierCrossoverLost(speaker: lowered.driver, device: device)
            }
        }
    }

    /// The newest of the run's earlier setups that played on a device. An older one says nothing: the user changed it since.
    private static func lastSetup(on uid: String, _ before: [SpeakerSetupState]) -> SpeakerSetupState? {
        before.first { $0.playedDeviceUIDs.contains(uid) }
    }

    /// The same for a device that played alone, when a group is left for it.
    private static func lastSetup(onlyOn uid: String, _ before: [SpeakerSetupState]) -> SpeakerSetupState? {
        before.first { $0.playedDeviceUIDs == [uid] }
    }

    /// G114: the speakers that play move to other outputs and their crossover does not. nil when a filtered output plays on:
    /// then the setup change refuses to take its filter away.
    private static func droppedCrossover(
        from live: SpeakerSetupState, to routing: SpeakerRoutingConfiguration?, on device: String?, _ names: [String: String]
    ) -> HighPassLowering? {
        guard let old = live.routing.value ?? nil, let device,
              let driver = SpeakerSetupPlanner.unfilteredDriver(from: old, to: routing) else { return nil }
        let filtered = SpeakerSetupPlanner.owners(old).filter { $0.value.1.effectiveHighPassHz != nil || $0.value.1.lowPass != nil }
        let used = Set(routing?.enabled == true ? endpoints(of: routing!) : (0..<2).map {
            PhysicalOutputEndpoint(deviceUID: device, channelIndex: $0)
        })
        guard used.isDisjoint(with: filtered.keys) else { return nil }
        let way = filtered.values.first { SpeakerSetupPlanner.driverName($0.0, $0.1) == driver }?.1
        func text(_ uids: [String]) -> String {
            var seen = Set<String>()
            return uids.filter { seen.insert($0).inserted }.map { names[$0] ?? "the other device" }.sorted().joined(separator: " and ")
        }
        let new = routing?.enabled == true ? endpoints(of: routing!).map(\.deviceUID) : [device]
        return HighPassLowering(
            kind: .crossover(from: text(filtered.keys.map(\.deviceUID)), to: text(new)), driver: driver,
            fromHz: way?.effectiveHighPassHz ?? way?.lowPass?.cornerHz ?? 0, toUIDs: Set(new).sorted())
    }

    /// The routing one device keeps: the one that plays, or, when a group is left, the one from before it, or, when the run
    /// comes back to a device, the last one it had there, if that has a crossover (`before`, newest first). A routing that is
    /// still in place for the device, after the output was picked elsewhere in the app, is newer than those. One with an
    /// output on another device cannot stay. The setup change then refuses when an output that plays on would lose its filters
    /// (G37); leaving a group for one without its crossover is refused on any device (Q15).
    private static func keptRouting(
        on uid: String, live: SpeakerRoutingConfiguration?, earlier: SpeakerRoutingConfiguration?,
        before: [SpeakerSetupState], leavesGroup: Bool, arrangement: SystemArrangement
    ) -> SpeakerRoutingConfiguration? {
        func fits(_ routing: SpeakerRoutingConfiguration) -> Bool {
            !routing.enabled || endpoints(of: routing).allSatisfy { $0.deviceUID == uid }
        }
        // Without a crossover the group's own routing is only how a group plays; one device does not need it.
        let hasCrossover = live?.speakers.contains { $0.ways.count > 1 } == true
        var candidates = leavesGroup ? [earlier] : [live]
        let isInPlace = live.map { $0.enabled && fits($0) } ?? false
        if !leavesGroup, !isInPlace, let last = lastSetup(on: uid, before)?.routing.value ?? nil, last.enabled, fits(last),
           SpeakerSetupPlanner.filteredDriver(in: last) != nil {
            candidates.insert(last, at: 0)
        }
        if leavesGroup, hasCrossover { candidates.append(live) }
        // A crossover that is left behind (G114) still leaves its limiters: they may protect the speakers that play on.
        if !leavesGroup || !hasCrossover, let live { candidates.append(protectedRouting(on: uid, live: live, arrangement: arrangement)) }
        guard var kept = candidates.compactMap({ $0 }).first(where: fits) else { return nil }
        if kept.outputGroup != nil { kept.outputGroup = nil }
        return kept
    }

    /// A routing for the speakers that play on after a group or on another device, when one of them has a limiter, a power
    /// limit, EQ, a FIR or a filter of its own: only a routing can hold those (E39 S6h and S6i, G110). It is the group's own
    /// without the devices that are left, or else a plain pair on the chosen device, which `PlayedLevels` gives the levels
    /// and the rest. nil when neither is the chosen speakers; a form that cannot hold them is then refused there.
    private static func protectedRouting(
        on uid: String, live: SpeakerRoutingConfiguration, arrangement: SystemArrangement
    ) -> SpeakerRoutingConfiguration? {
        func isProtected(_ speakers: [RoutedSpeaker]) -> Bool {
            speakers.contains { speaker in
                speaker.ways.contains { $0.limiter != nil || $0.powerLimit != nil }
                    || speaker.ways.count == 1 && speaker.ways.contains {
                        PlayedLevels.voicing(of: $0) != nil || $0.highPass != nil || $0.lowPass != nil
                    }
            }
        }
        guard live.enabled else { return nil }
        var routing = live
        routing.speakers = live.speakers.filter { $0.ways.allSatisfy { $0.endpoint.deviceUID == uid } }
        let mains = Set(routing.speakers.filter { $0.source.kind == .program }.map(\.source.index)).count
        // The LFE has an output of its own only when no sub carries it (S6c, G23).
        let lanes = arrangement.layout.roles.filter { $0 != .lowFrequencyEffects || arrangement.bass != .dspToSubOutputs }
        if isProtected(routing.speakers), mains == lanes.count,
           SpeakerSetupState.subLaneCount(routing)
            == SystemSetupArrangementPlanner.choices(from: arrangement).subwooferCount { return routing }
        guard arrangement.layout == .stereo, arrangement.bass == .fullRange, arrangement.outputs.channelsInUse == 2,
              isProtected(live.speakers.filter { $0.source.kind == .program }) else { return nil }
        return pair(on: uid)
    }

    /// Left and right, full range, on the first two channels of a device.
    static func pair(on uid: String) -> SpeakerRoutingConfiguration {
        SpeakerRoutingConfiguration(enabled: true, speakers: ["Left", "Right"].enumerated().map { index, name in
            RoutedSpeaker(name: name, source: .program(index), ways: [RoutedWay(
                name: name, endpoint: PhysicalOutputEndpoint(deviceUID: uid, channelIndex: UInt32(index)))])
        })
    }

    private static func endpoints(of routing: SpeakerRoutingConfiguration) -> [PhysicalOutputEndpoint] {
        routing.speakers.flatMap { $0.ways.map(\.endpoint) } + routing.matrix.map(\.output)
    }

    /// A document of the Output Routing page whose speakers are unchanged: its group and its wiring.
    static func wiring(
        _ document: OutputSetupDocument, stored: PlaybackSystemState, engine: AudioIOEngine, profiles: ProductProfileController
    ) -> SpeakerSetupState {
        let live = SpeakerSetupState.capture(engine: engine, profiles: profiles)
        let next = document.apply(to: stored)
        let group: OutputGroup? = document.group.isSingleDevice ? nil : document.group
        var target = SpeakerSetupState()
        target.arrangement = .captured(next.systemArrangement)
        target.routing = .captured(next.speakerRouting)
        // Nothing here changes what the arrangement compiles to, so these stay as they play.
        target.outputDeviceProfile = live.outputDeviceProfile
        target.stereoAlignment = live.stereoAlignment
        if var bass = live.bass.value {
            if next.speakerRouting != (live.routing.value ?? nil), let routing = next.speakerRouting, routing.enabled {
                bass.enabled = SpeakerSetupState.subLaneCount(routing) > 0
            }
            target.bass = .captured(bass)
        }
        if group != nil || (live.group.value ?? nil) != nil {
            target.group = .captured(group)
            target.selectedOutputUID = .captured(document.group.leaderUID)
            target.associatedOutputUID = .captured(document.group.leaderUID)
        } else {
            target.selectedOutputUID = live.selectedOutputUID
            target.associatedOutputUID = live.associatedOutputUID
        }
        return target
    }
}
