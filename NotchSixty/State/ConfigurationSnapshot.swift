import CryptoKit
import Foundation

// E31 S6 (design note 7), behind `e31.signal-path`: named snapshots of the whole configuration. Control plane only, main
// actor. Allocation: allocates (offline). Synchronisation: none. No audio thread reads any of this; a restore goes through
// the same validated, faded setters a Playback System switch uses. Reset: the user deletes snapshots from the page.
//
// Never captured: preferences, undo history, the live treatment arm (`LiveTreatmentArm`), ANC authorisation, the
// Active Quiet Zone and ambient settings (they stay as the profile has them). Correction filters are not copied: the
// snapshot keeps a content hash and the restore finds the filter again among the filters already stored.

/// Which stored correction a snapshot uses: the SHA-256 of its encoded filter or lane plan, and a short label.
struct ConfigurationSnapshotCorrection: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case filter, lanes }
    var kind: Kind
    var sha256: String
    var label: String
}

struct ConfigurationSnapshot: Codable, Equatable, Identifiable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int = currentSchemaVersion
    var id: UUID
    var name: String
    var createdAt: Date
    /// True for the "Before restoring <name>" snapshots the app makes itself.
    var automatic: Bool = false
    /// The output the snapshot was taken on. A restore on another output is refused (Q4).
    var outputDeviceUID: String?
    var content: ContentPresetState
    /// The playback system, with the correction filter taken out (see `correction`) and no ANC or ambient settings.
    var system: PlaybackSystemState
    var correction: ConfigurationSnapshotCorrection?
    /// E30 G41: true when `system` holds the correction strength and the arrangement, so that an unset one means the
    /// default. Older snapshots have no value here, and an unset one leaves the stored setting as it is.
    var holdsSystemSettings: Bool?

    /// Everything a restore sets, without the name, id and date; two captures of the same configuration are equal here.
    var configuration: ConfigurationSnapshotPayload {
        ConfigurationSnapshotPayload(outputDeviceUID: outputDeviceUID, content: content, system: system, correction: correction)
    }
}

struct ConfigurationSnapshotPayload: Equatable, Sendable {
    var outputDeviceUID: String?
    var content: ContentPresetState
    var system: PlaybackSystemState
    var correction: ConfigurationSnapshotCorrection?
}

enum ConfigurationSnapshotHash {
    private struct Body: Codable { var filter: RoomCorrectionFilter?; var lanes: RoomCorrectionLaneInstall? }

    static func reference(of configuration: RoomCorrectionConfiguration) -> ConfigurationSnapshotCorrection? {
        guard configuration.filter != nil || configuration.lanes != nil else { return nil }
        let kind: ConfigurationSnapshotCorrection.Kind = configuration.filter != nil ? .filter : .lanes
        return ConfigurationSnapshotCorrection(
            kind: kind, sha256: hash(configuration),
            label: kind == .filter ? "Room correction filter" : "Room correction lane plan")
    }

    /// The stored correction a reference names: the live one or any Playback System's, matched by kind and hash.
    static func resolve(
        _ reference: ConfigurationSnapshotCorrection, among candidates: [RoomCorrectionConfiguration]
    ) -> RoomCorrectionConfiguration? {
        candidates.first { hash($0) == reference.sha256 && self.reference(of: $0)?.kind == reference.kind }
    }

    @MainActor
    static func resolve(
        _ reference: ConfigurationSnapshotCorrection, engine: AudioIOEngine, profiles: ProductProfileController,
        restoring system: PlaybackSystemState? = nil
    ) -> RoomCorrectionConfiguration? {
        switch profiles.seatPresetSnapshotLookup?(reference, system) {
        case .current(let configuration): return configuration
        case .outOfDate: return nil
        case nil: break
        }
        return resolve(reference, among: [engine.roomCorrectionConfiguration] + profiles.systemProfiles.map(\.state.roomCorrection))
            ?? profiles.snapshotDesignLookup?(reference)
    }

    static func hash(_ configuration: RoomCorrectionConfiguration) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = (try? encoder.encode(Body(filter: configuration.filter, lanes: configuration.lanes))) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// Why a restore was refused. Restore is all or nothing: any reason refuses the whole restore.
enum ConfigurationSnapshotRefusal: Equatable, LocalizedError, Sendable {
    case differentOutput(snapshot: String?, current: String?)
    case correctionMissing(label: String)
    case seatPresetOutOfDate(name: String, reasons: [String])
    case unknownSnapshot

    var errorDescription: String? {
        switch self {
        case .differentOutput:
            return "This snapshot was taken on a different output device. Select that output first."
        case .correctionMissing(let label):
            return "\(label) used by this snapshot is no longer stored on this Mac."
        case .seatPresetOutOfDate(let name, let reasons):
            return "The seat preset \"\(name)\" in this snapshot no longer fits, so nothing was restored: "
                + reasons.joined(separator: " ")
        case .unknownSnapshot:
            return "That snapshot no longer exists."
        }
    }
}

struct ConfigurationSnapshotRestoreRefused: LocalizedError, Equatable {
    var reasons: [ConfigurationSnapshotRefusal]
    var errorDescription: String? { reasons.compactMap(\.errorDescription).joined(separator: " ") }
}

/// The saved list, one JSON file in the app's own folder. Newest first.
@MainActor
final class ConfigurationSnapshotStore: ObservableObject {
    static let shared = ConfigurationSnapshotStore()
    /// Automatic "Before restoring" snapshots kept; older ones are dropped.
    static let automaticLimit = 10

    private let url: URL
    @Published private(set) var snapshots: [ConfigurationSnapshot]

    init(url: URL = ConfigurationSnapshotStore.defaultURL()) {
        self.url = url
        snapshots = Self.read(url)
    }

    nonisolated static func defaultURL() -> URL {
        let base = ProductProcessEnvironment.applicationSupport
        return base.appendingPathComponent("NotchSixty", isDirectory: true)
            .appendingPathComponent("configuration-snapshots.json")
    }

    func snapshot(_ id: UUID) -> ConfigurationSnapshot? { snapshots.first { $0.id == id } }

    func add(_ snapshot: ConfigurationSnapshot) {
        guard !snapshots.contains(where: { $0.id == snapshot.id }) else { return }
        snapshots.insert(snapshot, at: 0)
        trimAutomatic()
        persist()
    }

    func rename(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = snapshots.firstIndex(where: { $0.id == id }) else { return }
        snapshots[index].name = trimmed
        persist()
    }

    func remove(_ id: UUID) {
        snapshots.removeAll { $0.id == id }
        persist()
    }

    /// Backup restore: snapshots with a known id are replaced, the rest are kept.
    func merge(_ incoming: [ConfigurationSnapshot]) {
        var byID = Dictionary(uniqueKeysWithValues: snapshots.map { ($0.id, $0) })
        for snapshot in incoming { byID[snapshot.id] = snapshot }
        snapshots = byID.values.sorted { $0.createdAt > $1.createdAt }
        trimAutomatic()
        persist()
    }

    private func trimAutomatic() {
        var kept = 0
        snapshots = snapshots.filter { snapshot in
            guard snapshot.automatic else { return true }
            kept += 1
            return kept <= Self.automaticLimit
        }
    }

    private func persist() {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Self.encoder().encode(snapshots).write(to: url, options: .atomic)
        } catch {
            // A failed save leaves the list in memory; the page still works for the session.
        }
    }

    /// Unreadable entries (damaged, or a newer schema) are skipped one by one, so one bad snapshot never hides the rest.
    private static func read(_ url: URL) -> [ConfigurationSnapshot] {
        guard let data = try? Data(contentsOf: url),
              let items = try? decoder().decode([Lossy].self, from: data) else { return [] }
        return items.compactMap(\.value).filter { $0.schemaVersion <= ConfigurationSnapshot.currentSchemaVersion }
    }

    private struct Lossy: Decodable {
        var value: ConfigurationSnapshot?
        init(from decoder: Decoder) throws { value = try? ConfigurationSnapshot(from: decoder) }
    }

    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .millisecondsSince1970
        return encoder
    }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return decoder
    }
}

/// Capture, restore, rename and delete over the live engine and profile controller.
@MainActor
final class ConfigurationSnapshotService: ObservableObject {
    private let engine: AudioIOEngine
    private let profiles: ProductProfileController
    let store: ConfigurationSnapshotStore
    var now: () -> Date = { Date() }
    /// E30 G41: off, a restore leaves the correction strength and the arrangement of a single device as they are.
    var everydayEnabled = FeatureFlags().isEnabled(.everyday)
    /// E38 S29: bumped by every off-main restore; a restore superseded while it designed applies nothing.
    private var restoreRevision = 0

    init(engine: AudioIOEngine, profiles: ProductProfileController, store: ConfigurationSnapshotStore) {
        self.engine = engine
        self.profiles = profiles
        self.store = store
    }

    /// The live configuration as a snapshot value (not stored).
    func capture(name: String, id: UUID = UUID(), automatic: Bool = false) -> ConfigurationSnapshot {
        var system = profiles.captureSystemState()
        system.speakerRouting = engine.speakerRoutingConfiguration
        // A new strength that still designs is not the one of the correction captured here.
        system.correctionStrength = profiles.settledCorrectionStrength
        // Never captured: Quiet Zone settings (the arm and its authorisation are not stored anywhere) and ambient.
        system.activeQuietZone = nil
        system.ambientCompensation = nil
        let correction = ConfigurationSnapshotHash.reference(of: system.roomCorrection)
        system.roomCorrection.filter = nil
        system.roomCorrection.lanes = nil
        return ConfigurationSnapshot(
            id: id, name: name, createdAt: now(), automatic: automatic,
            outputDeviceUID: engine.routeConfiguration.selectedOutputUID,
            content: profiles.captureContentState(), system: system, correction: correction,
            holdsSystemSettings: true)
    }

    @discardableResult
    func save(named proposed: String) -> ConfigurationSnapshot {
        let trimmed = proposed.trimmingCharacters(in: .whitespacesAndNewlines)
        let snapshot = capture(name: trimmed.isEmpty ? "Snapshot" : trimmed)
        store.add(snapshot)
        return snapshot
    }

    func rename(_ id: UUID, to name: String) { store.rename(id, to: name) }
    func delete(_ id: UUID) { store.remove(id) }

    /// Every reason a restore of `snapshot` would be refused now. Empty means it can go ahead.
    func refusals(for snapshot: ConfigurationSnapshot) -> [ConfigurationSnapshotRefusal] {
        var reasons: [ConfigurationSnapshotRefusal] = []
        let current = engine.routeConfiguration.selectedOutputUID
        if snapshot.outputDeviceUID != current {
            reasons.append(.differentOutput(snapshot: snapshot.outputDeviceUID, current: current))
        }
        if let correction = snapshot.correction, resolveCorrection(correction, in: snapshot) == nil {
            if case .outOfDate(let name, let why)? = profiles.seatPresetSnapshotLookup?(correction, settledSystem(of: snapshot)) {
                reasons.append(.seatPresetOutOfDate(name: name, reasons: why))
            } else {
                reasons.append(.correctionMissing(label: correction.label))
            }
        }
        return reasons
    }

    /// Restores `id` all or nothing. It first stores "Before restoring <name>" so the restore can be reversed, then applies
    /// the configuration through the same transactional path a Playback System switch uses. On any failure nothing is
    /// changed and the automatic snapshot is removed again. E39 S6f (G79, G93): one setup change, with every flag off too.
    @discardableResult
    func restore(_ id: UUID) throws -> ConfigurationSnapshot {
        let (snapshot, system) = try restorePlan(id)
        let (before, write) = try writeRestore(snapshot, system: system)
        // Playback starts again on its own; a failed start puts the earlier setup back and shows why.
        let ended = profiles.finishSetupIfNothingToStart(write)
        if ended == nil {
            Task { [profiles, store] in
                if case .committed = await profiles.finishSetup(write).outcome { return }
                store.remove(before.id)
            }
        }
        if let failure = write.failure {
            store.remove(before.id)
            if case .stopped(let reason)? = ended?.outcome { throw SpeakerSetupRefusal.profile(reason) }
            throw failure
        }
        return before
    }

    /// E38 S29 (G124): `restore` with the EQ FIR the snapshot renders designed off the main actor first. The restore
    /// then re-reads the live state, so a change made while it designed is honoured (the apply designs it on the main
    /// actor at worst, as before).
    @discardableResult
    func restoreOffMain(_ id: UUID) async throws -> ConfigurationSnapshot {
        let (snapshot, system) = try restorePlan(id)
        restoreRevision &+= 1
        let mine = restoreRevision
        let switches = profiles.systemSwitchRevision
        await profiles.prepareEQDesignOffMain(content: snapshot.content, system: system)
        // A newer restore or a system switch made while it designed wins.
        guard mine == restoreRevision, switches == profiles.systemSwitchRevision else { throw CancellationError() }
        // E39 S6f: re-read as `restore` does, then wait for playback, so a setup that cannot start is reported here.
        let (current, currentSystem) = try restorePlan(id)
        let (before, write) = try writeRestore(current, system: currentSystem)
        let outcome = await profiles.finishSetup(write).outcome
        switch outcome {
        case .committed: return before
        case .refused(let reason), .rolledBack(let reason):
            store.remove(before.id)
            throw write.failure ?? SpeakerSetupRefusal.profile(reason)
        case .stopped(let reason):  // it names what could not be put back
            store.remove(before.id)
            throw SpeakerSetupRefusal.profile(reason)
        }
    }

    /// E39 S6f (G36, G79): the restore as one setup change (`ProductProfileController.writeSnapshot`).
    private func writeRestore(
        _ snapshot: ConfigurationSnapshot, system: PlaybackSystemState
    ) throws -> (ConfigurationSnapshot, SpeakerSetupWrite) {
        let before = capture(name: "Before restoring \(snapshot.name)", automatic: true)
        let write = try profiles.writeSnapshot(content: snapshot.content, system: system)
        store.add(before)
        return (before, write)
    }

    private func restorePlan(_ id: UUID) throws -> (ConfigurationSnapshot, PlaybackSystemState) {
        guard let snapshot = store.snapshot(id) else {
            throw ConfigurationSnapshotRestoreRefused(reasons: [.unknownSnapshot])
        }
        try profiles.engine.requireNoSetupChange()
        // E39 S6d: with the stored crossover not loaded, the "Before restoring" snapshot and a rollback would hold none.
        if let block = profiles.storedCrossoverBlock { throw block }
        let reasons = refusals(for: snapshot)
        guard reasons.isEmpty else { throw ConfigurationSnapshotRestoreRefused(reasons: reasons) }
        var system = settledSystem(of: snapshot)
        if let correction = snapshot.correction, let resolved = resolveCorrection(correction, in: snapshot) {
            system.roomCorrection.filter = resolved.filter
            system.roomCorrection.lanes = resolved.lanes
        }
        // What the snapshot never captured stays exactly as the live profile has it.
        system.activeQuietZone = profiles.selectedSystemProfile?.state.activeQuietZone
        system.ambientCompensation = profiles.selectedSystemProfile?.state.ambientCompensation
        // E36 S12: an old crossover is restored as what a launch and a backup restore make of it.
        if case .converted(let converted) = LegacyRoutingConversion.convert(system) { system = converted }
        return (snapshot, system)
    }

    private func resolveCorrection(
        _ reference: ConfigurationSnapshotCorrection, in snapshot: ConfigurationSnapshot
    ) -> RoomCorrectionConfiguration? {
        ConfigurationSnapshotHash.resolve(reference, engine: engine, profiles: profiles, restoring: settledSystem(of: snapshot))
    }

    /// The snapshot's system with the strength and arrangement a restore gives it: the snapshot's, or the stored ones
    /// where it holds none. Without a correction in the snapshot the strength stays with the stored correction, which the
    /// On switch brings back.
    private func settledSystem(of snapshot: ConfigurationSnapshot) -> PlaybackSystemState {
        var system = snapshot.system.numberingLanesWithLFE  // saved by an earlier version, maybe (E39 S6c, G23)
        guard let stored = profiles.selectedSystemProfile?.state else { return system }
        let holds = snapshot.holdsSystemSettings == true
        let keepsCorrection = snapshot.correction == nil
            && (stored.roomCorrection.filter != nil || stored.roomCorrection.lanes != nil)
        if !everydayEnabled || keepsCorrection || (!holds && system.correctionStrength == nil) {
            system.correctionStrength = profiles.settledCorrectionStrength
        }
        let hasGroup = system.storedOutputGroup != nil || stored.storedOutputGroup != nil
        if !hasGroup, !everydayEnabled || (!holds && system.systemArrangement == nil) {
            system.systemArrangement = stored.systemArrangement
        }
        return system
    }
}
