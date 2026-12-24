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
    }

    /// `arrangement` compiled into a setup value. The outputs keep the levels, the limiters and, where a speaker stays on its
    /// output, everything else they play with (`PlayedLevels`). `earlier` is the setup from before a Full setup run.
    /// `chosenOutput` is the one device to play on when there is no group; without it a page's edit of a single device keeps
    /// the selected output and its routing as they are.
    static func speakers(
        _ arrangement: SystemArrangement, base: PlaybackSystemState, topologyPreset: SystemSetupTopologyPreset,
        chosenOutput: String?, earlier: SpeakerSetupState? = nil, engine: AudioIOEngine, profiles: ProductProfileController
    ) throws -> Speakers {
        var arrangement = arrangement
        let group: OutputGroup? = arrangement.outputs.group.isSingleDevice ? nil : arrangement.outputs.group
        let live = SpeakerSetupState.capture(engine: engine, profiles: profiles)
        let leavesGroup = group == nil && (live.group.value ?? nil) != nil
        let selected = live.selectedOutputUID.value ?? nil
        let staysPut = group == nil && !leavesGroup && chosenOutput == nil
        let device = group?.leaderUID ?? chosenOutput ?? (staysPut ? selected : arrangement.outputs.deviceUID)
        let levels = PlayedLevels(now: live, before: earlier, deviceNames: Dictionary(
            engine.outputDevices.map { ($0.uid, $0.name) }, uniquingKeysWith: { first, _ in first }))
        let layout = arrangement.layout
        let liveRouting = live.routing.value ?? nil

        var oneDeviceRouting = liveRouting
        if group != nil { oneDeviceRouting = nil } else if !staysPut, let device {
            oneDeviceRouting = keptRouting(
                on: device, live: liveRouting, earlier: earlier?.routing.value ?? nil, leavesGroup: leavesGroup,
                arrangement: arrangement)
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
        return Speakers(target: target, arrangement: arrangement)
    }

    /// The routing one device keeps: the one that plays, or, when a group is left, the one from before it. A routing with an
    /// output on another device cannot stay; the setup change then refuses when a driver would lose its filters (G37).
    private static func keptRouting(
        on uid: String, live: SpeakerRoutingConfiguration?, earlier: SpeakerRoutingConfiguration?, leavesGroup: Bool,
        arrangement: SystemArrangement
    ) -> SpeakerRoutingConfiguration? {
        func fits(_ routing: SpeakerRoutingConfiguration) -> Bool {
            !routing.enabled || endpoints(of: routing).allSatisfy { $0.deviceUID == uid }
        }
        var candidates = [live]
        if leavesGroup {
            candidates = [earlier]
            // Without a crossover the group's own routing is only how a group plays; one device does not need it.
            if live?.speakers.contains(where: { $0.ways.count > 1 }) == true {
                candidates.append(live)
            } else if let live {
                candidates.append(protectedRouting(on: uid, live: live, arrangement: arrangement))
            }
        }
        guard var kept = candidates.compactMap({ $0 }).first(where: fits) else { return nil }
        if kept.outputGroup != nil { kept.outputGroup = nil }
        return kept
    }

    /// The group's routing without the speakers on the devices that are left, when one of the others has a limiter or a power
    /// limit: only a routing can hold those (E39 S6h, G110). nil when it is not the chosen speakers.
    private static func protectedRouting(
        on uid: String, live: SpeakerRoutingConfiguration, arrangement: SystemArrangement
    ) -> SpeakerRoutingConfiguration? {
        guard live.enabled else { return nil }
        var routing = live
        routing.speakers = live.speakers.filter { $0.ways.allSatisfy { $0.endpoint.deviceUID == uid } }
        let ways = routing.speakers.flatMap(\.ways)
        let mains = Set(routing.speakers.filter { $0.source.kind == .program }.map(\.source.index)).count
        guard ways.contains(where: { $0.limiter != nil || $0.powerLimit != nil }),
              mains == arrangement.layout.roles.filter({ $0 != .lowFrequencyEffects }).count,
              SpeakerSetupState.subLaneCount(routing)
                == SystemSetupArrangementPlanner.choices(from: arrangement).subwooferCount else { return nil }
        return routing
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
