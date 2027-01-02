import Foundation

// E39 S6e: the one check made before a speaker setup changes, before anything is written. Pure: it reads two values and
// the facts about the system and returns a plan or a named refusal. No engine, no store, no flags. `commit` (S6f,
// ProductProfileController+SetupCommit.swift) takes the plan. Everything here is maths-free: it compares and routes values, nothing more.

/// What is true of the system when a change is asked for.
struct SpeakerSetupFacts: Equatable, Sendable {
    enum Playback: Equatable, Sendable {
        case idle
        case running
        /// A processing-off session that holds the output silent (the engine's `rebuildingProcessingOffHold`).
        case heldSilent
    }

    var playback: Playback = .idle
    var devices: [AudioOutputDevice] = []
    var liveANC = false
    var liveMIMO = false
    /// Another change is still running: a second one is refused.
    var changeRunning = false
    /// Settings outside the value that own the outputs when on, so no speaker routing can run beside them (G86).
    var legacyRoutingOn = false
    var headphoneProfileOn = false
    /// G87: the user confirmed that a tweeter's high-pass goes down by more than an octave.
    var highPassLoweringConfirmed = false
    var highPassReferences: HighPassReferences = [:]
    /// E38 S52 (G201): a single-device layout plays, so a change of its speakers' trims alone is taken live.
    var takesLiveSpeakerTrims = false
}

/// Why a change was refused. Each case reads as one sentence the user can act on, and names what it is about.
enum SpeakerSetupRefusal: Error, Equatable, Sendable, LocalizedError {
    case changeRunning
    /// A driver behind a crossover or high-pass would play without it. `speaker` reads like "Left tweeter".
    case crossoverLost(speaker: String)
    /// Full setup comes back to `device`, whose driver had a crossover earlier in the run, and it would not have it now.
    case earlierCrossoverLost(speaker: String, device: String)
    /// A tweeter's high-pass goes down or another driver's low-pass goes up by more than an octave, a driver loses its
    /// low-pass or Full setup leaves a crossover behind, and the user has not confirmed it (G87, G113, G114, G116).
    case highPassLowered(HighPassLowering)
    case deviceNotConnected(String)
    case tooFewChannels(device: String, needed: Int, available: Int)
    case noCommonRate([String])
    case group(OutputGroupIssue)
    case arrangement(ArrangementIssue)
    /// The routing has subwoofer lanes but the bass switch the change asks for is off.
    case bassSwitchOff(subLanes: Int)
    case profile(String)
    /// The engine's own rule for an enabled routing (`requireActivation`), in its words.
    case routing(String)

    var errorDescription: String? {
        switch self {
        case .changeRunning:
            return "Another change to the speaker setup is still running. Wait for it to finish."
        case .crossoverLost(let speaker):
            return "\(speaker) would play without its crossover. Change that speaker's wiring first."
        case .earlierCrossoverLost(let speaker, let device):
            return "\(speaker) played through a crossover on \(device) before and would play without its crossover here."
                + " Choose other devices, or cancel the setup to get your earlier speakers back. Nothing was changed."
        case .highPassLowered(let lowering):
            return lowering.refusal
        case .deviceNotConnected(let device):
            return "\(device) is not connected, so the setup cannot use it. Connect it or remove it from the setup."
        case .tooFewChannels(let device, let needed, let available):
            return "\(device) has \(available) output channels and the setup needs \(needed)."
        case .noCommonRate(let devices):
            return "These devices share no sample rate: \(devices.joined(separator: "; ")). "
                + "Notch Sixty does not resample between devices; choose devices with a rate in common."
        case .group(let issue): return issue.errorDescription
        case .arrangement(let issue): return issue.errorDescription
        case .bassSwitchOff(let count):
            return "The wiring has \(count) subwoofer output\(count == 1 ? "" : "s") but bass management is off. Turn bass management on first."
        case .profile(let reason), .routing(let reason): return reason
        }
    }
}

/// Why a change needs playback stopped first.
enum SpeakerSetupStopReason: String, Equatable, Sendable {
    case devicesChanged, leaderChanged, bassSwitchChanged, profileChanged, subLanesChanged
    /// Other outputs or another channel layout on the same devices: the session is built again. Given only when no other
    /// reason applies.
    case wiringChanged
    /// The same devices with the same leader, but other settings of the group itself (G89). Also only on its own.
    case groupChanged
}

struct SpeakerSetupPlan: Equatable, Sendable {
    enum Playback: Equatable, Sendable {
        /// Nothing needs stopping (also the answer when nothing is playing).
        case keepPlaying
        /// A normal stop with its fade, the write, then a start again if it was playing.
        case stopFirst
    }

    /// The complete value to write: every part is captured, the follow-on parts filled in.
    var target: SpeakerSetupState
    var playback: Playback
    var stopReasons: [SpeakerSetupStopReason]
    /// A stop drops the arm of live ANC or live MIMO treatment; it is never re-armed.
    var dropsLiveTreatment: Bool
    /// Restore only: devices that are not connected. They are listed, not refused, so the rest is put back.
    var unavailableDevices: [String]
}

enum SpeakerSetupPlanner {
    enum Intent: Equatable, Sendable {
        /// A user change: every rule applies.
        case change
        /// Undo, Cancel or rollback toward an earlier value: the earlier crossover is not judged, and a missing device is
        /// listed instead of refused, so each part that can be put back is.
        case restore
    }

    static func plan(
        from: SpeakerSetupState, to: SpeakerSetupState, facts: SpeakerSetupFacts, intent: Intent = .change
    ) -> Result<SpeakerSetupPlan, SpeakerSetupRefusal> {
        do { return .success(try planThrowing(from: from, to: to, facts: facts, intent: intent)) }
        catch let refusal as SpeakerSetupRefusal { return .failure(refusal) }
        catch { return .failure(.profile(error.localizedDescription)) }
    }

    private static func planThrowing(
        from: SpeakerSetupState, to: SpeakerSetupState, facts: SpeakerSetupFacts, intent: Intent
    ) throws -> SpeakerSetupPlan {
        if facts.changeRunning { throw SpeakerSetupRefusal.changeRunning }
        var target = to.overlaid(on: from)
        try fillFollowOnParts(&target, from: from, to: to)
        // E36 S14 (G84): a new speaker setup removes what a turned-off old routing left, which would refuse its start.
        if intent == .change, !facts.legacyRoutingOn, savesSpeakerSetup(from: from, target: target),
           var bass = target.bass.value, bass.physicalOutputMode != nil {
            bass.releaseOldPhysicalRouting()
            target.bass = .captured(bass)
        }

        if let group = target.group.value ?? nil {
            do { try group.validate() } catch let issue as OutputGroupIssue { throw SpeakerSetupRefusal.group(issue) }
        }
        let routing = enabledRouting(target)
        let subLanes = SpeakerSetupState.subLaneCount(routing)
        let bassOn = target.bass.value?.enabled ?? false
        if subLanes > 0, !bassOn { throw SpeakerSetupRefusal.bassSwitchOff(subLanes: subLanes) }
        if let profile = target.outputDeviceProfile.value ?? nil, profile.enabled {
            do { try profile.validateStructure(bassManagementEnabled: bassOn) }
            catch { throw SpeakerSetupRefusal.profile(error.localizedDescription) }
        }

        if intent == .change { try checkActivation(from: from, target: target, bassOn: bassOn, facts: facts) }

        let unavailable = try checkDevices(target, facts: facts, intent: intent)
        if intent == .change {
            try checkCrossoverKept(from: from, target: target)
            // With no routing left, the check above has judged every output that still plays.
            if !facts.highPassLoweringConfirmed, routing != nil, let lowering = HighPassLoweringCheck.lowered(
                from: enabledRouting(from), to: routing, references: facts.highPassReferences) {
                throw SpeakerSetupRefusal.highPassLowered(lowering)
            }
        }

        let reasons = stopReasons(from: from, target: target, liveTrims: facts.takesLiveSpeakerTrims)
        let stops = !reasons.isEmpty && facts.playback != .idle
        return SpeakerSetupPlan(
            target: target, playback: stops ? .stopFirst : .keepPlaying, stopReasons: reasons,
            dropsLiveTreatment: stops && (facts.liveANC || facts.liveMIMO), unavailableDevices: unavailable)
    }

    /// True when the change puts a different routing or output-device profile in use.
    static func savesSpeakerSetup(from: SpeakerSetupState, target: SpeakerSetupState) -> Bool {
        (target.routing != from.routing && enabledRouting(target) != nil)
            || (target.outputDeviceProfile != from.outputDeviceProfile
                && (target.outputDeviceProfile.value ?? nil)?.enabled == true)
    }

    /// G84: the engine's rule decides whether the target's routing can run. It is asked only when the change touches the
    /// routing or the bass switch: "bass on, no sub lane" can already be in effect (the live bass setter accepts it), and
    /// then a change to something else must stay possible. A restore is not judged; it goes back to what was there.
    private static func checkActivation(
        from: SpeakerSetupState, target: SpeakerSetupState, bassOn: Bool, facts: SpeakerSetupFacts
    ) throws {
        guard let routing = enabledRouting(target),
              enabledRouting(from) != routing || (from.bass.value?.enabled ?? false) != bassOn else { return }
        do {
            try routing.requireActivation(
                bassOn: bassOn, headphoneProfileOn: facts.headphoneProfileOn, legacyRoutingOn: facts.legacyRoutingOn)
        } catch { throw SpeakerSetupRefusal.routing(error.localizedDescription) }
    }

    // MARK: Follow-on parts

    private static func enabledRouting(_ state: SpeakerSetupState) -> SpeakerRoutingConfiguration? {
        guard let routing = state.routing.value ?? nil, routing.enabled else { return nil }
        return routing
    }

    /// The parts a change implies: what a new arrangement compiles to, the leader as the selected and associated output,
    /// a one-device group cleared, and the bass switch from the routing's subwoofer lanes. A part the caller captured is
    /// never overwritten.
    private static func fillFollowOnParts(
        _ target: inout SpeakerSetupState, from: SpeakerSetupState, to: SpeakerSetupState
    ) throws {
        if to.arrangement.isCaptured, let arrangement = to.arrangement.value ?? nil,
           arrangement != (from.arrangement.value ?? nil) {
            let existing = target.outputDeviceProfile.value ?? nil
            switch SystemArrangementCompiler.compile(arrangement, preserving: existing, allowsOutputGroups: true) {
            case .failure(let issue): throw SpeakerSetupRefusal.arrangement(issue)
            case .success(let compiled):
                if !to.routing.isCaptured { target.routing = .captured(compiled.speakerRouting) }
                if !to.outputDeviceProfile.isCaptured { target.outputDeviceProfile = .captured(compiled.outputDeviceProfile) }
                if !to.stereoAlignment.isCaptured { target.stereoAlignment = .captured(compiled.stereoAlignment) }
                if !to.bass.isCaptured, var bass = target.bass.value {
                    bass.enabled = compiled.bassManagementEnabled
                    if compiled.monoBassOnPair {
                        bass.physicalOutputMode = nil
                        bass.monitorMode = .recombined
                    }
                    target.bass = .captured(bass)
                }
            }
        }
        // The group in effect decides the leader; a single device is no group.
        if to.group.isCaptured || to.arrangement.isCaptured || to.routing.isCaptured {
            var group = target.effectiveGroup
            if to.group.isCaptured, to.group != from.group, (to.group.value ?? nil)?.isSingleDevice ?? true,
               !to.arrangement.isCaptured || to.arrangement == from.arrangement {
                group = nil  // leaving: the group still in the arrangement or the routing is the one being left
            }
            target.group = .captured(group)
            if to.group.isCaptured { placeGroup(group, in: &target, from: from, to: to) }
            let arrangementGroup = (target.arrangement.value ?? nil)?.outputs.group
            if let leader = ((to.group.value ?? nil) ?? group ?? arrangementGroup)?.leaderUID {
                if !to.selectedOutputUID.isCaptured { target.selectedOutputUID = .captured(leader) }
                if !to.associatedOutputUID.isCaptured { target.associatedOutputUID = .captured(leader) }
            }
        }
        // Bass switch follows the routing's subwoofer lanes when the routing changed and the caller left the switch alone.
        if to.routing.isCaptured, !to.bass.isCaptured, let routing = enabledRouting(target), var bass = target.bass.value {
            let wanted = SpeakerSetupState.subLaneCount(routing) > 0
            if wanted != bass.enabled, wanted || SpeakerSetupState.subLaneCount(enabledRouting(from)) > 0 {
                bass.enabled = wanted
                target.bass = .captured(bass)
            }
        }
    }

    /// The profile file keeps a group in the arrangement, else in the routing, so a new group goes there too (S6f, G41).
    /// A part the caller changed itself is left as given.
    private static func placeGroup(
        _ group: OutputGroup?, in target: inout SpeakerSetupState, from: SpeakerSetupState, to: SpeakerSetupState
    ) {
        if var arrangement = target.arrangement.value ?? nil {
            guard !to.arrangement.isCaptured || to.arrangement == from.arrangement else { return }
            let old = arrangement.outputs.group
            if let group {
                arrangement.outputs = SystemOutputs(group: group)
            } else if !old.isSingleDevice {
                // The device that is left: the one asked for, else the one selected, else the old leader.
                let asked = (to.group.value ?? nil)?.leaderUID ?? (to.selectedOutputUID.value ?? nil)
                let member = old.member(asked ?? old.leaderUID) ?? old.leader
                guard let member else { return }
                arrangement.outputs = SystemOutputs(group: OutputGroup(single: member))
            }
            target.arrangement = .captured(arrangement)
        } else if var routing = target.routing.value ?? nil {
            routing.outputGroup = group
            target.routing = .captured(routing)
        }
    }

    // MARK: Devices

    /// Every device the target plays through, with the leader first: the group, the selected output and every wired endpoint.
    static func devicesInUse(_ state: SpeakerSetupState) -> [String] {
        var uids = state.deviceUIDs
        if uids.isEmpty, let selected = state.selectedOutputUID.value ?? nil { uids = [selected] }
        if let routing = enabledRouting(state) {
            let endpoints = routing.speakers.flatMap { $0.ways.map(\.endpoint) } + routing.matrix.map(\.output)
            uids += endpoints.map(\.deviceUID)
        }
        var seen = Set<String>()
        return uids.filter { seen.insert($0).inserted }
    }

    private static func checkDevices(
        _ target: SpeakerSetupState, facts: SpeakerSetupFacts, intent: Intent
    ) throws -> [String] {
        let byUID = Dictionary(facts.devices.map { ($0.uid, $0) }, uniquingKeysWith: { first, _ in first })
        var unavailable: [String] = []
        var present: [AudioOutputDevice] = []
        for uid in devicesInUse(target) {
            guard let device = byUID[uid] else {
                if intent == .change { throw SpeakerSetupRefusal.deviceNotConnected(uid) }
                unavailable.append(uid)
                continue
            }
            present.append(device)
        }
        var needed: [String: Int] = [:]
        for member in (target.effectiveGroup?.members ?? []) { needed[member.deviceUID] = max(needed[member.deviceUID] ?? 0, member.channelsInUse) }
        if let routing = enabledRouting(target) {
            let endpoints = routing.speakers.flatMap { $0.ways.map(\.endpoint) } + routing.matrix.map(\.output)
            for endpoint in endpoints { needed[endpoint.deviceUID] = max(needed[endpoint.deviceUID] ?? 0, Int(endpoint.channelIndex) + 1) }
        }
        for device in present {
            let want = needed[device.uid] ?? 0
            if want > Int(device.outputChannelCount) {
                throw SpeakerSetupRefusal.tooFewChannels(device: device.name, needed: want, available: Int(device.outputChannelCount))
            }
        }
        if present.count > 1, unavailable.isEmpty {
            let candidates = present.map(OutputGroupRateCandidate.init)
            if case .failure(.noCommonRate(let names)) = OutputGroupRateResolver.resolve(members: candidates, leaderCurrentRate: nil) {
                throw SpeakerSetupRefusal.noCommonRate(names)
            }
        }
        return unavailable
    }

    // MARK: Crossover kept

    /// The outputs `target` would play without any way's filters.
    private static func plainOutputs(_ target: SpeakerSetupState) -> Set<PhysicalOutputEndpoint> {
        var plain = Set<PhysicalOutputEndpoint>()
        if let new = enabledRouting(target) {
            let newOwners = owners(new)
            for entry in new.matrix where newOwners[entry.output] == nil { plain.insert(entry.output) }
        } else if let profile = target.outputDeviceProfile.value ?? nil, profile.enabled {
            profile.speakerAssignments.forEach { plain.insert($0.destination) }
            profile.subwooferAssignments.forEach { plain.insert($0.destination) }
        } else if let selected = target.selectedOutputUID.value ?? nil {
            plain.insert(PhysicalOutputEndpoint(deviceUID: selected, channelIndex: 0))
            plain.insert(PhysicalOutputEndpoint(deviceUID: selected, channelIndex: 1))
        }
        return plain
    }

    /// E36 S14: applying a Playback System may not leave a separately wired driver of what plays now without its filter.
    /// Only speakers with separate drivers (`separateDriverKinds`) are judged, so a system with full-range speakers, with
    /// or without subwoofers, can always be swapped for another. `legacy` is the old routing playing now, if any.
    static func checkSeparateDriversKept(
        from live: SpeakerRoutingConfiguration?, legacy: MultiOutputRoutingConfiguration?, mode: SpeakerCrossoverMode?,
        target: SpeakerSetupState, targetLegacy: MultiOutputRoutingConfiguration?
    ) throws {
        let oldRoutes = targetLegacy?.enabled == true ? targetLegacy?.enabledRoutes ?? [] : []
        if var wired = live, wired.enabled {
            let subs = wired.speakers.filter { $0.source.kind != .program }
            wired.speakers = wired.speakers.filter { speaker in
                var alone = wired
                alone.speakers = [speaker] + subs
                let fed = ActiveSpeakerFailsafe.separateDriverUIDs(alone)
                return speaker.source.kind == .program && speaker.ways.contains { fed.contains($0.endpoint.deviceUID) }
            }
            var from = SpeakerSetupState()
            from.routing = .captured(wired)
            // A switch asks no question about a lower corner. A system set up for the same driver type keeps its own
            // corner; one that takes the output for something else may not go below this driver's safe frequency.
            let newOwners = enabledRouting(target).map(owners) ?? [:]
            if let (speaker, way) = owners(wired).values.first(where: { _, way in
                guard let safe = way.effectiveLowestSafeHz, let new = newOwners[way.endpoint]?.1, new.role != way.role,
                      let corner = new.effectiveHighPassHz else { return false }
                return way.effectiveHighPassHz != nil && corner < safe
            }) {
                throw SpeakerSetupRefusal.crossoverLost(speaker: driverName(speaker, way))
            }
            if oldRoutes.isEmpty {
                try checkCrossoverKept(from: from, target: target)
            } else if let (speaker, way) = owners(wired).values.first(where: { _, way in
                // A high-passed driver may only take a mid or high output; a low-passed one anything but full range.
                let allowed: [SpeakerOutputBus] = way.effectiveHighPassHz != nil
                    ? [.leftMid, .rightMid, .leftHigh, .rightHigh]
                    : [.leftLow, .rightLow, .leftMid, .rightMid, .leftHigh, .rightHigh, .subMono]
                return isFiltered(way) && oldRoutes.contains {
                    $0.destination == way.endpoint && !allowed.contains($0.bus)
                }
            }) {
                throw SpeakerSetupRefusal.crossoverLost(speaker: driverName(speaker, way))
            }
        }
        guard let legacy, legacy.enabled else { return }
        let separate = ActiveSpeakerFailsafe.separateDriverUIDs(legacy: legacy, mode: mode)
        let plain = oldRoutes.isEmpty ? plainOutputs(target) : []
        let newOwners = enabledRouting(target).map(owners) ?? [:]
        for route in legacy.enabledRoutes where separate.contains(route.destination.deviceUID)
            && ![.leftFullRange, .rightFullRange, .subMono].contains(route.bus) {
            // A midrange or tweeter output needs a high-pass; a low-pass alone would send it the bass.
            let isLow = route.bus == .leftLow || route.bus == .rightLow
            let opened = oldRoutes.isEmpty
                ? plain.contains(route.destination) || newOwners[route.destination].map {
                    isLow ? !isFiltered($0.1) : $0.1.effectiveHighPassHz == nil
                } == true
                : oldRoutes.contains { $0.destination == route.destination && $0.bus != route.bus }
            if opened {
                throw SpeakerSetupRefusal.crossoverLost(speaker: route.name.isEmpty ? route.bus.displayName : route.name)
            }
        }
    }

    /// A way is filtered when it has a high-pass (its own or an EQ high-pass section, as `effectiveHighPassHz` counts it)
    /// or a low-pass.
    private static func isFiltered(_ way: RoutedWay) -> Bool { way.effectiveHighPassHz != nil || way.lowPass != nil }

    /// The way that filters each output. The routing compiler keeps the last way written to an endpoint as the lane's
    /// owner, and every other way or matrix entry on that endpoint is summed into the same lane before that owner's
    /// filters, so only the owner's filters are in effect.
    static func owners(_ routing: SpeakerRoutingConfiguration) -> [PhysicalOutputEndpoint: (RoutedSpeaker, RoutedWay)] {
        var result: [PhysicalOutputEndpoint: (RoutedSpeaker, RoutedWay)] = [:]
        for speaker in routing.speakers { for way in speaker.ways { result[way.endpoint] = (speaker, way) } }
        return result
    }

    /// The sentence name of a driver: its own name ("Left Tweeter"), with the speaker's name in front when it lacks it.
    static func driverName(_ speaker: RoutedSpeaker, _ way: RoutedWay) -> String {
        if way.name.isEmpty { return speaker.name.isEmpty ? "A driver" : speaker.name }
        if speaker.name.isEmpty || way.name.localizedCaseInsensitiveContains(speaker.name) { return way.name }
        return "\(speaker.name) \(way.name)"
    }

    /// The first driver of the program speakers that plays through a filter, one with a high-pass before the others.
    static func filteredDriver(in routing: SpeakerRoutingConfiguration) -> String? {
        let drivers = routing.speakers.filter { $0.source.kind == .program }.flatMap { speaker in speaker.ways.map { (speaker, $0) } }
        let driver = drivers.first { $0.1.effectiveHighPassHz != nil } ?? drivers.first { isFiltered($0.1) }
        return driver.map { driverName($0.0, $0.1) }
    }

    /// The driver that loses its filter when `kept` plays instead of `live`, on whatever device: `kept` is off or has no
    /// filtered driver, or no high-pass where `live` has one.
    static func unfilteredDriver(from live: SpeakerRoutingConfiguration?, to kept: SpeakerRoutingConfiguration?) -> String? {
        guard let live, live.enabled, let driver = filteredDriver(in: live) else { return nil }
        guard let kept, kept.enabled, filteredDriver(in: kept) != nil else { return driver }
        func hasHighPass(_ routing: SpeakerRoutingConfiguration) -> Bool {
            routing.speakers.contains { $0.source.kind == .program && $0.ways.contains { $0.effectiveHighPassHz != nil } }
        }
        return hasHighPass(live) && !hasHighPass(kept) ? driver : nil
    }

    /// Every output behind a high-pass now must still be behind a high-pass in the target (an EQ high-pass counts), and
    /// every output behind only a low-pass must still be filtered, or the output must be unused. An output without an
    /// owning way is plain when a matrix entry feeds it, when a device profile assignment names it, or, with no
    /// routing, when it is the first or second channel of the selected output. A matrix entry on an owned output is
    /// summed into the lane before the owner's filters (`SpeakerRoutingCompiler`), so it is filtered with it.
    static func checkCrossoverKept(from: SpeakerSetupState, target: SpeakerSetupState) throws {
        guard let old = enabledRouting(from) else { return }
        let new = enabledRouting(target)
        let newOwners = new.map(owners) ?? [:]
        let plain = plainOutputs(target)
        // E36 S14 (G92): a rebuilt driver nobody named has no filter to lose, and may still be a bare driver.
        if let (speaker, way) = owners(old).values.first(where: { _, way in
            way.rebuiltFromOutput != nil && way.roleInferred == true && plain.contains(way.endpoint)
        }) {
            throw SpeakerSetupRefusal.crossoverLost(speaker: driverName(speaker, way))
        }
        func lost(_ way: RoutedWay, needsHighPass: Bool) -> Bool {
            if plain.contains(way.endpoint) { return true }
            guard let kept = newOwners[way.endpoint]?.1 else { return false }
            return needsHighPass ? kept.effectiveHighPassHz == nil : !isFiltered(kept)
        }
        // A high-passed driver (the one a missing filter can damage) is named before a low-passed one.
        let drivers = owners(old).values.sorted { $0.1.id.uuidString < $1.1.id.uuidString }
        for (speaker, way) in drivers where way.effectiveHighPassHz != nil && lost(way, needsHighPass: true) {
            throw SpeakerSetupRefusal.crossoverLost(speaker: driverName(speaker, way))
        }
        for (speaker, way) in drivers where way.effectiveHighPassHz == nil && way.lowPass != nil && lost(way, needsHighPass: false) {
            throw SpeakerSetupRefusal.crossoverLost(speaker: driverName(speaker, way))
        }
    }

    // MARK: Stop

    private static func stopReasons(
        from: SpeakerSetupState, target: SpeakerSetupState, liveTrims: Bool
    ) -> [SpeakerSetupStopReason] {
        var reasons: [SpeakerSetupStopReason] = []
        if Set(devicesInUse(from)) != Set(devicesInUse(target)) { reasons.append(.devicesChanged) }
        let oldLeader = devicesInUse(from).first, newLeader = devicesInUse(target).first
        if let oldLeader, let newLeader, oldLeader != newLeader { reasons.append(.leaderChanged) }
        if (from.bass.value?.enabled ?? false) != (target.bass.value?.enabled ?? false) { reasons.append(.bassSwitchChanged) }
        let oldProfile = from.outputDeviceProfile.value ?? nil, newProfile = target.outputDeviceProfile.value ?? nil
        let trimsOnly = liveTrims && newProfile.map { oldProfile?.differsOnlyInSpeakerTrims(from: $0) == true } == true
        if oldProfile != newProfile, !trimsOnly { reasons.append(.profileChanged) }
        if SpeakerSetupState.subLaneCount(enabledRouting(from)) != SpeakerSetupState.subLaneCount(enabledRouting(target)) {
            reasons.append(.subLanesChanged)
        }
        if reasons.isEmpty {
            let old = from.arrangement.value ?? nil, new = target.arrangement.value ?? nil
            let sameLayout = (old?.layout ?? .stereo) == (new?.layout ?? .stereo) && old?.foldDown == new?.foldDown
            if enabledRouting(from)?.outputEndpoints != enabledRouting(target)?.outputEndpoints || !sameLayout {
                reasons.append(.wiringChanged)
            }
        }
        // The session was built for the group as it was: its channel counts, offsets and resampling are not set live.
        if reasons.isEmpty, playedGroup(from) != playedGroup(target) { reasons.append(.groupChanged) }
        return reasons
    }

    private static func playedGroup(_ state: SpeakerSetupState) -> OutputGroup? {
        guard let group = state.effectiveGroup, !group.isSingleDevice else { return nil }
        return group
    }
}
