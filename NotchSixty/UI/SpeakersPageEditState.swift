import Foundation

/// E31 S4 part 2: everything the Speakers & Room page edits that undo covers: the speaker arrangement, the routing
/// matrix (per-way level, delay, polarity, crossover filters, EQ and protection values), the bass crossover and sub level,
/// the legacy physical routing and the output device profile an arrangement change writes. `systemID` is part of the
/// value, so switching the Playback System is "not an edit" and clears the history. Never covered: live ANC or MIMO
/// treatment and its arm (not stored here), measurements and room-correction designs.
struct SpeakersPageEditState: Equatable, Sendable {
    var systemID: UUID?
    var arrangement: SystemArrangement?
    var routing: SpeakerRoutingConfiguration?
    var bass: BassManagementConfiguration
    var outputRouting: MultiOutputRoutingConfiguration?
    var outputDeviceProfile: OutputDeviceProfileConfiguration?

    /// Menu wording and coalescing key; nil when the Playback System changed.
    static func describe(
        _ before: SpeakersPageEditState,
        _ after: SpeakersPageEditState
    ) -> (name: String, key: String?)? {
        guard before.systemID == after.systemID else { return nil }
        if before.arrangement != after.arrangement { return ("Speaker Arrangement", nil) }
        let routingChanged = before.routing != after.routing
        let bassChanged = before.bass != after.bass
        if before.outputRouting != after.outputRouting || before.outputDeviceProfile != after.outputDeviceProfile {
            return ("Speaker Routing", nil)
        }
        if bassChanged && !routingChanged {
            let step = EditStepNaming.describe(before.bass, after.bass, fallback: "Edit Bass Crossover")
            return (bassName(step.name), step.key.map { "bass-\($0)" })
        }
        if routingChanged && !bassChanged, let a = before.routing, let b = after.routing {
            return describeRouting(a, b)
        }
        return ("Edit Speakers", nil)
    }

    private static func bassName(_ name: String) -> String {
        switch name {
        case "Frequency Hz": return "Crossover Frequency"
        case "Sub Gain DB": return "Subwoofer Level"
        case "Sub Polarity Inverted": return "Subwoofer Polarity"
        default: return name
        }
    }

    private static func describeRouting(
        _ before: SpeakerRoutingConfiguration,
        _ after: SpeakerRoutingConfiguration
    ) -> (name: String, key: String?) {
        let generic = ("Edit Speakers", String?.none)
        guard before.speakers.count == after.speakers.count else { return generic }
        var changed: [(RoutedWay, RoutedWay)] = []
        for (a, b) in zip(before.speakers, after.speakers) {
            guard a.ways.count == b.ways.count, a.id == b.id, a.name == b.name, a.source == b.source else {
                return generic
            }
            for (x, y) in zip(a.ways, b.ways) where x != y {
                guard x.id == y.id else { return generic }
                changed.append((x, y))
            }
        }
        if before.enabled != after.enabled, changed.isEmpty { return ("Routing Matrix", nil) }
        if before.matrix != after.matrix, changed.isEmpty { return ("Routing Levels", nil) }
        guard changed.count == 1, before.matrix == after.matrix, before.enabled == after.enabled,
              let (x, y) = changed.first else { return generic }
        var fields: [(String, String)] = []
        if x.trimDB != y.trimDB { fields.append(("Speaker Level", "trim")) }
        if x.delayMilliseconds != y.delayMilliseconds { fields.append(("Speaker Delay", "delay")) }
        if x.polarityInverted != y.polarityInverted { fields.append(("Speaker Polarity", "polarity")) }
        if x.highPass != y.highPass || x.lowPass != y.lowPass { fields.append(("Crossover Filter", "filter")) }
        if x.eq != y.eq { fields.append(("Speaker EQ", "eq")) }
        if x.limiter != y.limiter || x.powerLimit != y.powerLimit || x.lowestSafeHz != y.lowestSafeHz
            || x.inheritedLowestSafeHz != y.inheritedLowestSafeHz {
            fields.append(("Speaker Protection", "protection"))
        }
        guard fields.count == 1, let one = fields.first else { return ("Edit Speaker", nil) }
        return (one.0, "route-\(y.id.uuidString)-\(one.1)")
    }

    // MARK: Live state and apply

    @MainActor
    static func current(engine: AudioIOEngine, profiles: ProductProfileController) -> SpeakersPageEditState {
        let state = profiles.selectedSystemProfile?.state
        return SpeakersPageEditState(
            systemID: profiles.selectedSystemProfileID,
            arrangement: state?.systemArrangement,
            routing: profiles.speakerRoutingForEditing,
            bass: engine.bassManagementConfiguration,
            outputRouting: state?.outputRouting,
            outputDeviceProfile: state?.outputDeviceProfile)
    }

    /// E39 S6h: puts `target` back as one setup change, so an undo of a group change moves its devices, wiring and bass
    /// together. It goes back to what was there, so it is not asked about crossovers. A legacy physical routing is not part of
    /// a setup change and keeps `apply`.
    @MainActor
    static func commit(
        _ target: SpeakersPageEditState,
        engine: AudioIOEngine,
        profiles: ProductProfileController
    ) async throws {
        let live = current(engine: engine, profiles: profiles)
        guard target.systemID == live.systemID else { throw ProductProfileError.selectedSystemProfileRequired }
        guard target.outputRouting == live.outputRouting, profiles.storedCrossoverBlock == nil else {
            return try apply(target, engine: engine, profiles: profiles)
        }
        let result = await commit(try setup(target, over: live, engine: engine), engine: engine, profiles: profiles)
        // The editors on the page read the setup again; the history itself shows a failure.
        profiles.setupChangeStatus = SetupChangeStatus(revision: profiles.setupChangeStatus.revision + 1)
        if let failure = result.failure { throw SetupChangeFailedError(reason: failure) }
    }

    /// `commit` of the setup-change path, with a Mac kept silent moved behind the holding tap first (E36 G71).
    @MainActor
    private static func commit(
        _ setup: SpeakerSetupState, engine: AudioIOEngine, profiles: ProductProfileController
    ) async -> SpeakerSetupCommitResult {
        do {
            return try await SilentOutputChange.perform(
                to: setup.selectedOutputUID.value ?? nil, engine: engine,
                change: { try profiles.writeSetup(setup, intent: .restore) }, then: { await profiles.finishSetup($0) })
        } catch {
            profiles.reportSetupFailure(error)
            return SpeakerSetupCommitResult(outcome: .refused(error.localizedDescription))
        }
    }

    private static func group(_ state: SpeakersPageEditState) -> OutputGroup? {
        let group = state.arrangement?.outputs.group ?? state.routing?.outputGroup
        return group?.isSingleDevice == false ? group : nil
    }

    /// The parts of the setup that differ. An arrangement or a group brings the output it plays through.
    @MainActor
    private static func setup(
        _ target: SpeakersPageEditState, over live: SpeakersPageEditState, engine: AudioIOEngine
    ) throws -> SpeakerSetupState {
        var setup = SpeakerSetupState()
        if target.bass != live.bass { setup.bass = .captured(target.bass) }
        if target.routing != live.routing { setup.routing = .captured(target.routing) }
        if target.outputDeviceProfile != live.outputDeviceProfile {
            setup.outputDeviceProfile = .captured(target.outputDeviceProfile)
        }
        guard target.arrangement != live.arrangement || group(target) != group(live) else { return setup }
        setup.bass = .captured(target.bass)
        setup.routing = .captured(target.routing)
        setup.outputDeviceProfile = .captured(target.outputDeviceProfile)
        setup.arrangement = .captured(target.arrangement)
        setup.group = .captured(group(target))
        if let arrangement = target.arrangement {
            switch SystemArrangementCompiler.compile(
                arrangement, preserving: target.outputDeviceProfile, allowsOutputGroups: true) {
            case .success(let compiled): setup.stereoAlignment = .captured(compiled.stereoAlignment)
            case .failure(let issue): throw SpeakerSetupRefusal.arrangement(issue)
            }
        } else {
            setup.stereoAlignment = .captured(nil)
        }
        let selected = engine.routeConfiguration.selectedOutputUID
        if let leader = group(target)?.leaderUID {
            setup.selectedOutputUID = .captured(leader)
            setup.associatedOutputUID = .captured(leader)
        } else if group(live) != nil {
            let device = target.arrangement?.outputs.deviceUID ?? selected
            setup.selectedOutputUID = .captured(device)
            setup.associatedOutputUID = .captured(device)
        } else {
            setup.selectedOutputUID = .captured(selected)
        }
        return setup
    }

    /// Puts `target` back through the normal validated setters (the ones the cards use), only for the parts that differ.
    /// If a setter refuses, the parts already changed are put back and the error is rethrown; the history then clears.
    @MainActor
    static func apply(
        _ target: SpeakersPageEditState,
        engine: AudioIOEngine,
        profiles: ProductProfileController
    ) throws {
        let start = current(engine: engine, profiles: profiles)
        do { try write(target, over: start, engine: engine, profiles: profiles) } catch {
            try? write(start, over: current(engine: engine, profiles: profiles), engine: engine, profiles: profiles)
            throw error
        }
    }

    @MainActor
    private static func write(
        _ target: SpeakersPageEditState,
        over live: SpeakersPageEditState,
        engine: AudioIOEngine,
        profiles: ProductProfileController
    ) throws {
        guard target.systemID == live.systemID else { throw ProductProfileError.selectedSystemProfileRequired }
        // The output device profile is switched off first and back on last, so the legacy-routing and bass checks see a
        // consistent state in between.
        let profileChanges = target.outputDeviceProfile != live.outputDeviceProfile
        if profileChanges, live.outputDeviceProfile != nil {
            try profiles.replaceSelectedSystemOutputDeviceProfile(nil)
        }
        // E39 S6c (G52): the group the transport plays goes back with its routing, and before it, so a running session
        // rebuilds once. Unchanged, this does nothing.
        if FeatureFlags().isEnabled(.multiDAC) { engine.setOutputGroup(group(target)) }
        if target.bass != live.bass { try profiles.replaceSelectedSystemBassManagement(target.bass) }
        if target.outputRouting != live.outputRouting {
            try profiles.replaceSelectedSystemOutputRouting(target.outputRouting)
        }
        if profileChanges, let profile = target.outputDeviceProfile {
            try profiles.replaceSelectedSystemOutputDeviceProfile(profile)
        }
        if target.routing != live.routing { try profiles.replaceSelectedSystemSpeakerRouting(target.routing, lowerHighPass: .goingBack) }
        if target.arrangement != live.arrangement { try profiles.replaceSelectedSystemArrangement(target.arrangement) }
    }
}
