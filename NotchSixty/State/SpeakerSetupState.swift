import Foundation

// E39 S6e: one value for a speaker setup. Pure and rate-free: no engine access except `capture`, no Core Audio.
// The setup of one or more DACs is spread over nine places today; this value holds
// every piece that decides how the outputs are wired, so one check (`SpeakerSetupPlanner`) and one write can cover it.
// Processing choices (EQ, dynamics, gain) are not part of it. Nor are the settings of other pages (S6f, G86): the legacy
// physical routing, the headphone profile, driver processing and speaker IR keep their own writers. `commit` leaves them
// as they are, and the planner refuses a routing that cannot run beside them.

/// One piece of a setup. *Not captured* is different from *none*: a part that was not captured is never written, while a
/// captured `nil` (no group, no routing) is written as "none". Encoded as `{"captured": false}` or
/// `{"captured": true, "value": ...}`, so a stored value keeps the difference.
enum SetupPart<Value: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
    case notCaptured
    case captured(Value)

    var isCaptured: Bool { if case .captured = self { return true } else { return false } }
    var value: Value? { if case .captured(let value) = self { return value } else { return nil } }

    private enum CodingKeys: String, CodingKey { case captured, value }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self = try c.decode(Bool.self, forKey: .captured) ? .captured(try c.decode(Value.self, forKey: .value)) : .notCaptured
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .notCaptured: try c.encode(false, forKey: .captured)
        case .captured(let value):
            try c.encode(true, forKey: .captured)
            try c.encode(value, forKey: .value)
        }
    }
}

/// What a setup holds. Each part is `SetupPart`; an optional inside a part is a real "none".
struct SpeakerSetupState: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int = SpeakerSetupState.currentSchemaVersion
    /// The device the engine plays through (the leader of a group).
    var selectedOutputUID: SetupPart<String?> = .notCaptured
    /// The output the Playback System remembers (`PlaybackSystemState.associatedOutputUID`).
    var associatedOutputUID: SetupPart<String?> = .notCaptured
    /// The output group; nil is a single device.
    var group: SetupPart<OutputGroup?> = .notCaptured
    var arrangement: SetupPart<SystemArrangement?> = .notCaptured
    var routing: SetupPart<SpeakerRoutingConfiguration?> = .notCaptured
    var bass: SetupPart<BassManagementConfiguration> = .notCaptured
    /// E36 S14 (G84): the old routing's driver settings, so going back over a new speaker setup brings them back.
    var driverProcessing: SetupPart<SpeakerDriverProcessingConfiguration?> = .notCaptured
    var outputDeviceProfile: SetupPart<OutputDeviceProfileConfiguration?> = .notCaptured
    /// The stereo alignment the arrangement compiles to (mono bass filter and speaker feed trims).
    var stereoAlignment: SetupPart<StereoBassAlignment?> = .notCaptured
    var roomCorrection: SetupPart<RoomCorrectionConfiguration> = .notCaptured
    var roomCorrectionCalibration: SetupPart<RoomCorrectionCalibrationSummary?> = .notCaptured

    init() {}

    /// A decode refuses a version this build does not know (it never reads a newer value as if it were its own).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let version = try c.decode(Int.self, forKey: .schemaVersion)
        guard version >= 1, version <= Self.currentSchemaVersion else {
            throw DecodingError.dataCorruptedError(
                forKey: .schemaVersion, in: c, debugDescription: "unsupported speaker setup schema \(version)")
        }
        schemaVersion = version
        func part<T: Codable & Equatable & Sendable>(_ key: CodingKeys) throws -> SetupPart<T> {
            try c.decodeIfPresent(SetupPart<T>.self, forKey: key) ?? .notCaptured
        }
        selectedOutputUID = try part(.selectedOutputUID)
        associatedOutputUID = try part(.associatedOutputUID)
        group = try part(.group)
        arrangement = try part(.arrangement)
        routing = try part(.routing)
        bass = try part(.bass)
        driverProcessing = try part(.driverProcessing)
        outputDeviceProfile = try part(.outputDeviceProfile)
        stereoAlignment = try part(.stereoAlignment)
        roomCorrection = try part(.roomCorrection)
        roomCorrectionCalibration = try part(.roomCorrectionCalibration)
    }

    /// The group in effect: the stored group, else the arrangement's, else the routing's (the order the engine uses).
    /// nil when none is captured or the setup is a single device (a group of one is no group).
    var effectiveGroup: OutputGroup? {
        if let group = group.value ?? nil, !group.isSingleDevice { return group }
        if let arrangement = arrangement.value ?? nil, !arrangement.outputs.group.isSingleDevice {
            return arrangement.outputs.group
        }
        if let routing = routing.value ?? nil, let group = routing.outputGroup, !group.isSingleDevice { return group }
        return nil
    }

    /// Every device the setup plays through: the group's members, else the selected output.
    var deviceUIDs: [String] {
        if let group = effectiveGroup { return group.orderedForTransport.map(\.deviceUID) }
        if let arrangement = arrangement.value ?? nil { return arrangement.outputs.group.deviceUIDs }
        return (selectedOutputUID.value ?? nil).map { [$0] } ?? []
    }

    /// The devices something plays on: the outputs of the routing, or else the selected one. An arrangement can name another
    /// device than the one selected since, and a group can have a device without a speaker.
    var playedDeviceUIDs: Set<String> {
        if let routing = routing.value ?? nil, routing.enabled {
            return Set((routing.speakers.flatMap { $0.ways.map(\.endpoint) } + routing.matrix.map(\.output)).map(\.deviceUID))
        }
        if let selected = selectedOutputUID.value ?? nil { return [selected] }
        return Set(deviceUIDs)
    }

    /// The part values of `base` with every part this value captured written over them. A part this value did not
    /// capture keeps `base`'s. Used by the planner so the target is always complete.
    func overlaid(on base: SpeakerSetupState) -> SpeakerSetupState {
        var result = base
        if selectedOutputUID.isCaptured { result.selectedOutputUID = selectedOutputUID }
        if associatedOutputUID.isCaptured { result.associatedOutputUID = associatedOutputUID }
        if group.isCaptured { result.group = group }
        if arrangement.isCaptured { result.arrangement = arrangement }
        if routing.isCaptured { result.routing = routing }
        if bass.isCaptured { result.bass = bass }
        if driverProcessing.isCaptured { result.driverProcessing = driverProcessing }
        if outputDeviceProfile.isCaptured { result.outputDeviceProfile = outputDeviceProfile }
        if stereoAlignment.isCaptured { result.stereoAlignment = stereoAlignment }
        if roomCorrection.isCaptured { result.roomCorrection = roomCorrection }
        if roomCorrectionCalibration.isCaptured { result.roomCorrectionCalibration = roomCorrectionCalibration }
        return result
    }

    /// The speaker lanes fed by the bass-managed subwoofer lanes of a routing.
    static func subLaneCount(_ routing: SpeakerRoutingConfiguration?) -> Int {
        guard let routing, routing.enabled else { return 0 }
        return Set(routing.speakers.filter { $0.source.kind == .sub }.map(\.source.index)).count
    }
}

extension SpeakerSetupState {
    /// The one capture. Every part is read from the engine, or, where the engine does not hold it (the arrangement and
    /// the calibration summary), from the selected Playback System. Nothing is left "not captured".
    @MainActor
    static func capture(engine: AudioIOEngine, profiles: ProductProfileController) -> SpeakerSetupState {
        var state = SpeakerSetupState()
        let stored = profiles.selectedSystemProfile?.state
        let arrangement = stored?.systemArrangement
        let routing = engine.speakerRoutingConfiguration
        state.selectedOutputUID = .captured(engine.routeConfiguration.selectedOutputUID)
        state.associatedOutputUID = .captured(stored?.associatedOutputUID)
        // A single device is no group; a group lives in the arrangement, else in a routing-only system's routing.
        let group = arrangement?.outputs.group ?? routing?.outputGroup
        state.group = .captured(group?.isSingleDevice == false ? group : nil)
        state.arrangement = .captured(arrangement)
        state.routing = .captured(routing)
        state.bass = .captured(engine.bassManagementConfiguration)
        state.outputDeviceProfile = .captured(engine.outputDeviceProfileConfiguration)
        let drivers = engine.speakerDriverProcessingConfiguration
        // Left out when there is none, so a setup without old driver settings records as it did before.
        if !drivers.isNeutral { state.driverProcessing = .captured(drivers) }
        var alignment: StereoBassAlignment?
        if let arrangement, case .success(let compiled) = SystemArrangementCompiler.compile(
            arrangement, preserving: engine.outputDeviceProfileConfiguration, allowsOutputGroups: true) {
            alignment = compiled.stereoAlignment
        }
        state.stereoAlignment = .captured(alignment)
        state.roomCorrection = .captured(engine.roomCorrectionConfiguration)
        // The summary of what plays: after a snapshot restore that can be another seat preset's (E10 G12).
        state.roomCorrectionCalibration = .captured(profiles.playingCorrectionCalibration)
        return state
    }
}

extension SpeakerSetupState {
    /// The setup a Playback System has stored, which can differ from what plays.
    init(stored state: PlaybackSystemState) {
        selectedOutputUID = .captured(state.associatedOutputUID)
        associatedOutputUID = .captured(state.associatedOutputUID)
        group = .captured(state.storedOutputGroup)
        arrangement = .captured(state.systemArrangement)
        routing = .captured(state.speakerRouting)
        bass = .captured(state.bassManagement)
        if let drivers = state.speakerDriverProcessing { driverProcessing = .captured(drivers) }
        outputDeviceProfile = .captured(state.outputDeviceProfile)
        roomCorrection = .captured(state.roomCorrection)
        roomCorrectionCalibration = .captured(state.roomCorrectionCalibration)
    }
}

extension PlaybackSystemState {
    /// E39 S6i (G109): what a setup run stores beside the speakers: the correction strength, and the feeds and verification
    /// it recorded. "I moved something" pressed since then stays.
    mutating func takeSetupRecords(from earlier: PlaybackSystemState) {
        correctionStrength = earlier.correctionStrength
        let moved = calibrationRecord?.movedDate
        calibrationRecord = earlier.calibrationRecord
        guard let moved, earlier.calibrationRecord?.movedDate == nil else { return }
        var record = calibrationRecord ?? SystemCalibrationRecord()
        record.movedDate = moved
        calibrationRecord = record
    }

    /// Every part a system stores that `setup` captured.
    mutating func takeSetup(from setup: SpeakerSetupState) {
        if case .captured(let value) = setup.associatedOutputUID { associatedOutputUID = value }
        if case .captured(let value) = setup.arrangement { systemArrangement = value }
        if case .captured(let value) = setup.routing { speakerRouting = value }
        if case .captured(let value) = setup.bass { bassManagement = value }
        // Only ever puts them back; removing them is the writer's decision (E36 G84).
        if case .captured(let value?) = setup.driverProcessing { speakerDriverProcessing = value }
        if case .captured(let value) = setup.outputDeviceProfile { outputDeviceProfile = value }
        if case .captured(let value) = setup.roomCorrection { roomCorrection = value }
        if case .captured(let value) = setup.roomCorrectionCalibration { roomCorrectionCalibration = value }
    }
}
