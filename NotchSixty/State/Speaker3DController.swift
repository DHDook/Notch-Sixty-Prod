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
}

extension AudioIOEngine: Speaker3DEngine {}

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

    static let explanation = "Cancels the sound of each speaker at the opposite ear, so a stereo recording can place sounds around you. It works for one listener sitting centred between the speakers; moving off centre or turning your head weakens it."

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
    func useMeasurement(_ reference: Speaker3DMeasurementReference) {
        edit {
            $0.measurement = reference
            $0.source = .measured
            $0.enabled = true
        }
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
