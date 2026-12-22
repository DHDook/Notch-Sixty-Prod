import Foundation

// E39 S6b (G30, G31, G33): what plays before the speakers are changed, and how it is put back. The speaker routing, the
// published output group and the selected output live in the engine only (a playback system never stores them), so a
// guided setup and the arrangement applier each keep a copy. Main actor, control plane only: nothing runs on an audio
// thread and nothing is armed.

/// The engine's wiring at one moment. Stored in a guided setup's session, so it is Codable.
struct SpeakerWiringRecord: Codable, Equatable, Sendable {
    /// nil means no speaker routing was set.
    var routing: SpeakerRoutingConfiguration?
    /// The published output group, exactly as it was.
    var group: OutputGroup?
    var selectedOutputUID: String?
}

/// Why the one device that is left cannot become the selected output.
enum RemainingOutputIssue: Error, Equatable, LocalizedError {
    case stopFirst(String)
    case notConnected(String)

    var errorDescription: String? {
        switch self {
        case .stopFirst(let name): return "Stop processing first: the sound moves to \(name), the output device that is left."
        case .notConnected(let uid): return "Connect the output device that is left (\(uid)) first. Nothing was changed."
        }
    }
}

extension AudioIOEngine {
    var wiringRecord: SpeakerWiringRecord {
        SpeakerWiringRecord(
            routing: speakerRoutingConfiguration, group: recovery.publishedOutputGroup,
            selectedOutputUID: routeConfiguration.selectedOutputUID)
    }

    /// True when `selectOutput(uid:)` takes a new output; otherwise it silently keeps the old one.
    var canSelectOutput: Bool { lifecycle.state == .idle || processingOffHoldBuilt }

    /// Runs `body` with no session built when only the silent one is up, which then starts again with what `body` set.
    func withoutSilentSession<T>(_ body: () throws -> T) rethrows -> T {
        processingOffHoldBuilt ? try rebuildingProcessingOffHold(body) : try body()
    }

    /// With no group the engine plays the selected output, so the device left after a group must be it. Throws before
    /// anything is written when it cannot be: never another device instead.
    func checkRemainingOutput(_ uid: String) throws {
        guard routeConfiguration.selectedOutputUID != uid else { return }
        guard let device = outputDevices.first(where: { $0.uid == uid }) else { throw RemainingOutputIssue.notConnected(uid) }
        guard canSelectOutput else { throw RemainingOutputIssue.stopFirst(device.name) }
    }

    /// Writes the group and the routing of `record`. Bass management must already be the one the routing was used with.
    func restoreWiring(_ record: SpeakerWiringRecord) throws {
        setOutputGroup(record.group)
        try replaceSpeakerRoutingConfiguration(record.routing)
    }
}

/// Everything `SystemArrangementApplier` writes, to put back when one of its writes is refused.
@MainActor
struct SpeakerSettingsSnapshot {
    private let profile: OutputDeviceProfileConfiguration?
    private let bass: BassManagementConfiguration
    private let arrangement: SystemArrangement?
    private let alignment: StereoBassAlignment?
    private let wiring: SpeakerWiringRecord

    init(profiles: ProductProfileController, engine: AudioIOEngine) {
        profile = profiles.selectedSystemOutputDeviceProfile
        bass = engine.bassManagementConfiguration
        arrangement = profiles.selectedSystemProfile?.state.systemArrangement
        alignment = engine.stereoAlignment
        wiring = engine.wiringRecord
    }

    /// Puts each part back even when another is refused. The order keeps every check true: the profile is out of the way
    /// while bass management moves, and the routing follows the bass switch it needs.
    func restore(profiles: ProductProfileController, engine: AudioIOEngine) {
        if engine.routeConfiguration.selectedOutputUID != wiring.selectedOutputUID {
            try? engine.selectOutput(uid: wiring.selectedOutputUID)
        }
        try? profiles.replaceSelectedSystemOutputDeviceProfile(nil)
        try? profiles.replaceSelectedSystemBassManagement(bass)
        try? engine.restoreWiring(wiring)
        try? profiles.replaceSelectedSystemOutputDeviceProfile(profile)
        try? profiles.replaceSelectedSystemArrangement(arrangement)
        try? engine.applyStereoAlignment(alignment)
    }
}
