import Foundation

// E36 S12 part 2 (G77): a system that still plays through the old physical routing becomes a current speaker routing.
// The one decision every place asks: loading, restoring a backup, and the pages that explain a refusal. All or nothing:
// either the whole state is converted or it is left exactly as stored. It routes values only; the crossover maths is in
// the core and the mapping is `SpeakerRoutingMigration`'s.

@MainActor
enum LegacyRoutingConversion: Equatable, Sendable {
    /// The old routing is off or has no enabled route: there is nothing to convert or to explain.
    case notApplicable
    case converted(PlaybackSystemState)
    /// The old routing stays as stored. The text completes "... is not converted: ".
    case refused(String)

    static func convert(_ state: PlaybackSystemState) -> LegacyRoutingConversion {
        guard let legacy = state.outputRouting, legacy.enabled, !legacy.enabledRoutes.isEmpty else { return .notApplicable }
        if state.speakerRouting != nil, !state.speakerRoutingMirrorsLegacy {
            return .refused("another speaker setup is also stored with this system")
        }
        var bass = state.bassManagement
        guard let mode = bass.physicalOutputMode else { return .refused("it has no crossover mode") }
        guard bass.enabled else { return .refused("bass management is off") }
        if let route = legacy.enabledRoutes.first(where: { !mode.supports(bus: $0.bus) }) {
            return .refused("the crossover mode has no \(route.bus.displayName) output")
        }
        if state.outputDeviceProfile?.enabled == true || state.headphoneDeviceProfile?.enabled == true {
            return .refused("an output or headphone profile is also on")
        }
        do {
            try legacy.validateStructure()
            try state.speakerDriverProcessing?.validateStructure()
            _ = try bass.makeSpeakerBusSplitterSnapshot(sampleRate: 384_000)
        } catch {
            return .refused("the old routing cannot run as stored (\(error.localizedDescription))")
        }
        if let reason = arrangementReason(state, legacy: legacy) { return .refused(reason) }

        let migrated = SpeakerRoutingMigration.migrate(
            routing: legacy, bassManagement: bass, driverProcessing: state.speakerDriverProcessing)
        guard var routing = migrated.routing else {
            if case .unsupported(let reason)? = migrated.refusal { return .refused(reason) }
            return .refused("it has no crossover to convert")
        }
        // Driver types and limits the user already set on the copy stored beside the old routing.
        let stored = Dictionary(
            (state.speakerRouting?.speakers.flatMap(\.ways) ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for speaker in routing.speakers.indices {
            for way in routing.speakers[speaker].ways.indices {
                settleDriverType(
                    of: &routing.speakers[speaker].ways[way], stored: stored[routing.speakers[speaker].ways[way].id],
                    mode: mode)
            }
        }
        // The engine may enforce the driver-type rules at Start; a routing it would refuse there must not replace one that plays.
        let context = SpeakerRoutingContext(
            programLanes: 2, subwoofers: 0, sampleRate: 384_000, enforceDriverRoles: true)
        let validation = routing.applyingProtectionDefaults().validate(in: context)
        guard validation.isValid else {
            return .refused(validation.errors.map(SpeakerRoutingEditorModel.describe).joined(separator: " "))
        }

        var converted = state
        converted.outputRouting?.enabled = false
        converted.speakerRouting = routing
        converted.speakerDriverProcessing = nil  // carried into the ways
        bass.releaseOldPhysicalRouting()
        bass.enabled = false  // the old subwoofer output is a speaker of its own in the converted routing
        converted.bassManagement = bass
        return .converted(converted)
    }

    /// What the old routing never said about a driver. A type the user confirmed stays. An inferred one stays
    /// unconfirmed (sweeps refuse it until the user names it) and never outlaws the crossover the driver has played with:
    /// the highs of a mains and sub split are whole speakers, and a corner below the type's usual lowest safe frequency
    /// becomes this way's lowest safe frequency, so it cannot go lower still. The type's limiter is unaffected.
    private static func settleDriverType(of way: inout RoutedWay, stored: RoutedWay?, mode: SpeakerCrossoverMode) {
        if mode == .mainsSub, way.role == .tweeter { way.role = .fullRange }
        if let stored, stored.role != nil, stored.roleInferred != true {
            (way.role, way.roleInferred, way.lowestSafeHz) = (stored.role, stored.roleInferred, stored.lowestSafeHz)
            way.inheritedLowestSafeHz = stored.inheritedLowestSafeHz
            return
        }
        if let limit = stored?.lowestSafeHz { (way.lowestSafeHz, way.ownsLowestSafeHz) = (limit, stored?.ownsLowestSafeHz) }
        guard let safe = way.effectiveLowestSafeHz, let highPass = way.highPass else { return }
        // Type 4 is a high-pass section: a tri-amped tweeter's upper corner.
        let corner = max(highPass.cornerHz, way.eq.filter { $0.type == 4 }.map(\.frequencyHz).max() ?? 0)
        if corner < safe { way.inheritedLowestSafeHz = corner }
    }

    /// Why the old routing was not converted, or nil when it was or there is nothing to convert.
    static func refusal(of state: PlaybackSystemState) -> String? {
        guard case .refused(let reason) = convert(state) else { return nil }
        // Every caller ends the sentence itself.
        return reason.hasSuffix(".") ? String(reason.dropLast()) : reason
    }

    /// What a stored arrangement adds to a stereo session that a speaker routing does not apply.
    private static func arrangementReason(
        _ state: PlaybackSystemState, legacy: MultiOutputRoutingConfiguration
    ) -> String? {
        guard let arrangement = state.systemArrangement else { return nil }
        guard case .success(let compiled) = SystemArrangementCompiler.compile(
            arrangement, preserving: state.outputDeviceProfile, allowsOutputGroups: true) else {
            return "its speaker arrangement is not valid"
        }
        if compiled.stereoAlignment != nil { return "its speaker trims, delays or mono bass cannot be carried over" }
        if arrangement.foldDown != nil { return "its program fold-down cannot be carried over" }
        if arrangement.speaker3D?.enabled == true { return "Speaker 3D cannot be carried over" }
        let group = arrangement.outputs.group
        let devices = Set(legacy.enabledRoutes.map(\.destination.deviceUID))
        if !group.isSingleDevice, !devices.isSubset(of: Set(group.deviceUIDs)) {
            return "its device group does not include every old output device"
        }
        return nil
    }
}

extension BassManagementConfiguration {
    /// Clears what only the old physical routing used, keeping the values that also apply without it.
    mutating func releaseOldPhysicalRouting() {
        physicalOutputMode = nil
        monitorMode = .recombined
        subPhaseAlignmentEnabled = false
        if !lowerFrequencyRange.contains(frequencyHz) { frequencyHz = BassManagementConfiguration().frequencyHz }
    }
}
