import Combine
import Foundation

// E35 S3 (`e35.speaker-3d`): the Speakers-page control for "3D sound from two speakers". It writes
// `SystemArrangement.speaker3D` on the selected System profile and calls `applySpeaker3D`, putting both back together
// when either refuses. Control plane only (main actor).

/// What the controller needs from the engine. `AudioIOEngine` conforms; tests inject a fake.
@MainActor
protocol Speaker3DEngine: AnyObject {
    var speaker3DSettings: Speaker3DSettings { get }
    var speaker3DStatus: Speaker3DStatus { get }
    func applySpeaker3D(_ settings: Speaker3DSettings) throws
    /// Reads and designs a saved measurement off the main actor so the graph build that follows hits the cache (G13).
    func prepareMeasuredDesign(_ reference: Speaker3DMeasurementReference) async
    /// Deletes a saved measurement's file and its cached design (G11).
    func discardMeasurement(_ reference: Speaker3DMeasurementReference) throws
}

extension Speaker3DEngine {
    func prepareMeasuredDesign(_ reference: Speaker3DMeasurementReference) async {}
    func discardMeasurement(_ reference: Speaker3DMeasurementReference) throws {}
}

extension AudioIOEngine: Speaker3DEngine {
    func prepareMeasuredDesign(_ reference: Speaker3DMeasurementReference) async {
        await speaker3DRuntime.prepareMeasured(reference)
    }

    func discardMeasurement(_ reference: Speaker3DMeasurementReference) throws {
        speaker3DRuntime.forgetMeasured(reference.id)
        try speaker3DRuntime.measurementStore.delete(reference)
    }
}

@MainActor
final class Speaker3DController: ObservableObject {
    @Published private(set) var lastError: String?
    /// The outcome of the last "Use room positions".
    @Published private(set) var positionsNote: String?

    private let engine: any Speaker3DEngine
    private let profiles: ProductProfileController
    private let roomGeometry: () -> RoomGeometryModel?

    init(
        engine: any Speaker3DEngine, profiles: ProductProfileController,
        roomGeometry: @escaping () -> RoomGeometryModel? = Speaker3DController.latestRoomGeometry
    ) {
        self.engine = engine
        self.profiles = profiles
        self.roomGeometry = roomGeometry
    }

    var arrangement: SystemArrangement? { profiles.selectedSystemProfile?.state.systemArrangement }
    /// The settings in force: the engine's (they follow the profile on load and launch).
    var settings: Speaker3DSettings { engine.speaker3DSettings }
    var status: Speaker3DStatus { engine.speaker3DStatus }
    /// Edits need a speaker setup to save into.
    var canEdit: Bool { arrangement != nil }

    /// "Compare blind…" (E35 S3, needs `e12.blind-listening`): only while the canceller runs at a strength above 0.
    var canCompareBlind: Bool {
        guard case .active = status else { return false }
        return settings.enabled && settings.strength > 0
    }

    /// Opens the Blind Listening page with 3D sound on and off as A and B. Returns false, asking nothing, when the
    /// canceller is not running.
    @discardableResult
    func requestBlindComparison(_ request: BlindListeningRequest? = nil) -> Bool {
        guard canCompareBlind else { return false }
        (request ?? .shared).requestSpeaker3D()
        return true
    }

    static let explanation = "Cancels the sound of each speaker at the opposite ear, so a stereo recording can place sounds around you. It works for one listener sitting centered between the speakers; moving off center or turning your head weakens it."

    func setEnabled(_ enabled: Bool) { edit { $0.enabled = enabled } }
    func setStrength(_ strength: Double) {
        edit { $0.strength = Speaker3DSettings.clamp(strength, Speaker3DSettings.strengthRange, 1) }
    }
    func setHalfAngle(_ degrees: Double) {
        edit { $0.halfAngleDegrees = Speaker3DSettings.clamp(degrees, Speaker3DSettings.halfAngleRange, 30) }
    }
    func setDistance(_ meters: Double) {
        edit { $0.distanceMeters = Speaker3DSettings.clamp(meters, Speaker3DSettings.distanceRange, 2) }
    }

    /// E35 S3 part 4: design from the speaker angle or from the in-ear measurement. Measured needs a measurement.
    func setSource(_ source: Speaker3DDesignSource) {
        if source == .measured, (arrangement?.speaker3D ?? settings).measurement == nil {
            lastError = Speaker3DError.noMeasurement.errorDescription
            objectWillChange.send()
            return
        }
        edit { $0.source = source }
    }

    /// A finished in-ear measurement becomes the design source (and turns the canceller on: the user measured for it).
    /// The design is made off the main actor first (G13), so the publish that follows does not stall on the file. The
    /// measurement it replaces is deleted when no System profile refers to it any more (G11).
    func useMeasurement(_ reference: Speaker3DMeasurementReference) async {
        let replaced = (arrangement?.speaker3D ?? settings).measurement
        await engine.prepareMeasuredDesign(reference)
        edit {
            $0.measurement = reference
            $0.source = .measured
            $0.enabled = true
        }
        if let replaced, replaced.id != reference.id { discardIfUnreferenced(replaced) }
    }

    /// G11: removes the saved in-ear measurement from this profile's settings (the design goes back to the speaker
    /// angle) and deletes its file unless another System profile still uses it.
    func deleteMeasurement() {
        guard let reference = (arrangement?.speaker3D ?? settings).measurement else { return }
        edit {
            $0.measurement = nil
            $0.source = .model
        }
        guard settings.measurement == nil else { return }
        discardIfUnreferenced(reference)
    }

    private func discardIfUnreferenced(_ reference: Speaker3DMeasurementReference) {
        let used = profiles.systemProfiles.contains { $0.state.systemArrangement?.speaker3D?.measurement?.id == reference.id }
        guard !used else { return }
        do { try engine.discardMeasurement(reference) } catch { lastError = error.localizedDescription }
    }

    /// What the card says about the stored measurement, or nil.
    var measurementNote: String? {
        guard let reference = settings.measurement else { return nil }
        let date = reference.createdAt.formatted(date: .abbreviated, time: .shortened)
        return "In-ear measurement of \(date) at \(Speaker3DStatus.kilohertz(reference.sampleRate)) kHz."
    }

    static let noRoomPositionsNote = "No room positions are saved yet. Enter them under Room Correction, Room geometry."
    static let unusableRoomPositionsNote = "The saved room positions do not put one speaker on each side in front of the seat, within 3° to 60° and 0.3 to 6 m."

    /// Takes the angle and distance from the room geometry the user entered for room correction (E29).
    func useRoomPositions() {
        guard let geometry = roomGeometry() else {
            positionsNote = Self.noRoomPositionsNote
            return
        }
        guard let positions = Speaker3DSettings.positions(from: geometry) else {
            positionsNote = Self.unusableRoomPositionsNote
            return
        }
        positionsNote = String(
            format: "From your room positions: %.1f° each side, %.2f m.", positions.halfAngleDegrees, positions.distanceMeters)
        edit {
            $0.halfAngleDegrees = positions.halfAngleDegrees
            $0.distanceMeters = positions.distanceMeters
        }
    }

    private func edit(_ change: (inout Speaker3DSettings) -> Void) {
        guard var arrangement else {
            lastError = Speaker3DError.noSpeakerSetup.errorDescription
            return
        }
        let previous = arrangement
        let previousSettings = engine.speaker3DSettings
        var settings = arrangement.speaker3D ?? previousSettings
        change(&settings)
        arrangement.speaker3D = settings == Speaker3DSettings() ? nil : settings
        guard arrangement != previous || settings != previousSettings else { return }
        do {
            try profiles.replaceSelectedSystemArrangement(arrangement)
            try engine.applySpeaker3D(settings)
            lastError = nil
        } catch {
            // Stored state and the engine go back together.
            try? profiles.replaceSelectedSystemArrangement(previous)
            try? engine.applySpeaker3D(previousSettings)
            lastError = error.localizedDescription
        }
        objectWillChange.send()
    }

    /// The most recently edited room geometry across the room-correction projects, or nil.
    nonisolated static func latestRoomGeometry() -> RoomGeometryModel? {
        let store = RoomCorrectionProjectStore()
        let geometry = RoomGeometryStore(projectStore: store)
        let ids = (try? store.existingProjectIDs()) ?? []
        return ids.compactMap { try? geometry.load(projectID: $0) }.max { $0.modifiedAt < $1.modifiedAt }
    }
}
