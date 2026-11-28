import AppIntents
import Foundation
import Security

// E16 S3 (behind `e16.automation`): the types the app and the `NotchSixtyWidgets` extension both compile. The app writes a
// small state file into the shared app group; the widget only reads it and never touches audio. Buttons and controls
// run intents that hand a `WidgetCommand` to the app (through `WidgetCommandBridge`), which maps it to a `ControlCommand`
// for `ControlService`. `WidgetCommand` has no Quiet Zone, MIMO, arm or output case, so no widget action can reach them.

/// The state every surface reads. Versioned so the widget file and the API can evolve additively.
struct ControlStateSnapshot: Codable, Equatable, Sendable {
    static let currentVersion = 1

    struct Named: Codable, Equatable, Sendable {
        var id: UUID
        var name: String
    }

    var version = ControlStateSnapshot.currentVersion
    var processing: Bool
    var bypassed: Bool
    var roomCorrection: Bool
    /// 0...1 on the same scale as the volume slider.
    var volumeLevel: Double
    var muted: Bool
    /// How volume reaches the output: "softwareDSP" or "device".
    var controlMode: String
    var outputName: String?
    var outputUID: String?
    var system: Named?
    var preset: Named?
    /// Read-only text. No command arms either feature.
    var quietZoneStatus: String
    var roomTreatmentStatus: String
}

// MARK: State file

enum WidgetShared {
    /// The group suffix; the full id carries the team prefix (`<TeamID>.group.notchsixty.shared`), read from the
    /// entitlements so no team id is written in source. The E36 driver group (`group.n60vd`) stays separate.
    static let appGroupSuffix = "group.notchsixty.shared"
    static let stateFileName = "widget-state.json"
    static let statusWidgetKind = "com.dhdook.NotchSixty.status"
    static let processingControlKind = "com.dhdook.NotchSixty.control.processing"
    static let muteControlKind = "com.dhdook.NotchSixty.control.mute"
    static let roomCorrectionControlKind = "com.dhdook.NotchSixty.control.room-correction"
    static let presetControlKind = "com.dhdook.NotchSixty.control.preset"
    static let allControlKinds = [processingControlKind, muteControlKind, roomCorrectionControlKind, presetControlKind]

    static func appGroupID(from groups: [String]?) -> String? {
        groups?.first { $0.hasSuffix(appGroupSuffix) }
    }

    static func appGroupID() -> String? {
        guard let task = SecTaskCreateFromSelf(nil),
              let value = SecTaskCopyValueForEntitlement(task, "com.apple.security.application-groups" as CFString, nil)
        else { return nil }
        return appGroupID(from: value as? [String])
    }

    static func defaultDirectory() -> URL? {
        appGroupID().flatMap { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) }
    }
}

/// What the app writes. `version` is checked before anything else is decoded.
struct WidgetStateFile: Codable, Equatable, Sendable {
    static let currentVersion = 1

    var version = WidgetStateFile.currentVersion
    /// `e16.automation` at write time.
    var automationEnabled: Bool
    /// False once the app has quit.
    var appRunning: Bool
    var writtenAt: Date
    var snapshot: ControlStateSnapshot?
    /// Presets the Control Centre picker offers.
    var presets: [ControlStateSnapshot.Named]
}

enum WidgetStateReadResult: Equatable, Sendable {
    case missing
    case unreadable
    case versionMismatch(Int)
    case file(WidgetStateFile)
}

/// Reads and writes the state file. Writes replace the file atomically, so the widget never sees half a file.
struct WidgetStateStore: Sendable {
    let directory: URL?

    init(directory: URL? = WidgetShared.defaultDirectory()) { self.directory = directory }

    private var fileURL: URL? { directory?.appendingPathComponent(WidgetShared.stateFileName) }

    @discardableResult
    func write(_ file: WidgetStateFile) -> Bool {
        guard let url = fileURL else { return false }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(file) else { return false }
        return (try? data.write(to: url, options: .atomic)) != nil
    }

    func read() -> WidgetStateReadResult {
        guard let url = fileURL, let data = try? Data(contentsOf: url) else { return .missing }
        struct Header: Decodable { var version: Int }
        guard let header = try? JSONDecoder().decode(Header.self, from: data) else { return .unreadable }
        guard header.version == WidgetStateFile.currentVersion else { return .versionMismatch(header.version) }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let file = try? decoder.decode(WidgetStateFile.self, from: data) else { return .unreadable }
        return .file(file)
    }
}

/// What a widget shows, decided from the file in one place so the text is testable.
enum WidgetDisplay: Equatable, Sendable {
    /// Plain text only: no buttons.
    case message(String)
    case state(ControlStateSnapshot)

    static let openApp = "Open Notch Sixty"
    static let turnOn = "Turn on in Notch Sixty"

    init(_ result: WidgetStateReadResult) {
        switch result {
        case .missing, .unreadable, .versionMismatch:
            self = .message(Self.openApp)
        case .file(let file):
            if !file.automationEnabled { self = .message(Self.turnOn) }
            else if !file.appRunning { self = .message(Self.openApp) }
            else if let snapshot = file.snapshot, snapshot.version == ControlStateSnapshot.currentVersion { self = .state(snapshot) }
            else { self = .message(Self.openApp) }
        }
    }
}

// MARK: Widget commands

/// Every action a widget or Control Centre control can ask for. Deliberately small.
enum WidgetCommand: Equatable, Sendable {
    case setProcessing(Bool)
    case setMuted(Bool)
    case setRoomCorrection(Bool)
    case selectPreset(UUID)

    /// Names of every case, for the test that proves nothing else is offered.
    static let allKindNames = ["setProcessing", "setMuted", "setRoomCorrection", "selectPreset"]
}

/// The app installs a handler at launch; in the extension process it stays nil and the intents explain that.
enum WidgetCommandBridge {
    @MainActor static var handler: (@MainActor (WidgetCommand) async -> String?)?
    static let notRunning = "Open Notch Sixty first."
}

private struct WidgetIntentError: Error, CustomLocalizedStringResourceConvertible {
    let message: String
    var localizedStringResource: LocalizedStringResource { "\(message)" }
}

@MainActor
private func runWidgetCommand(_ command: WidgetCommand) async throws {
    guard let handler = WidgetCommandBridge.handler else { throw WidgetIntentError(message: WidgetCommandBridge.notRunning) }
    if let reason = await handler(command) { throw WidgetIntentError(message: reason) }
}

struct WidgetSetProcessingIntent: SetValueIntent {
    static let title: LocalizedStringResource = "Set Processing"
    @Parameter(title: "On") var value: Bool
    init() {}
    init(value: Bool) { self.value = value }
    @MainActor func perform() async throws -> some IntentResult {
        try await runWidgetCommand(.setProcessing(value))
        return .result()
    }
}

struct WidgetSetMuteIntent: SetValueIntent {
    static let title: LocalizedStringResource = "Set Mute"
    @Parameter(title: "Muted") var value: Bool
    init() {}
    init(value: Bool) { self.value = value }
    @MainActor func perform() async throws -> some IntentResult {
        try await runWidgetCommand(.setMuted(value))
        return .result()
    }
}

struct WidgetSetRoomCorrectionIntent: SetValueIntent {
    static let title: LocalizedStringResource = "Set Room Correction"
    @Parameter(title: "On") var value: Bool
    init() {}
    init(value: Bool) { self.value = value }
    @MainActor func perform() async throws -> some IntentResult {
        try await runWidgetCommand(.setRoomCorrection(value))
        return .result()
    }
}

struct WidgetPresetEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Preset"
    static let defaultQuery = WidgetPresetQuery()

    var id: UUID
    var name: String

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }
}

struct WidgetPresetQuery: EntityQuery {
    private func all() -> [WidgetPresetEntity] {
        guard case .file(let file) = WidgetStateStore().read() else { return [] }
        return file.presets.map { WidgetPresetEntity(id: $0.id, name: $0.name) }
    }

    func entities(for identifiers: [UUID]) async throws -> [WidgetPresetEntity] {
        all().filter { identifiers.contains($0.id) }
    }

    func suggestedEntities() async throws -> [WidgetPresetEntity] { all() }
}

struct WidgetSelectPresetIntent: AppIntent {
    static let title: LocalizedStringResource = "Select Preset"
    @Parameter(title: "Preset") var preset: WidgetPresetEntity?
    init() {}
    init(preset: WidgetPresetEntity?) { self.preset = preset }
    @MainActor func perform() async throws -> some IntentResult {
        guard let preset else { throw WidgetIntentError(message: "Choose a preset in the control's settings.") }
        try await runWidgetCommand(.selectPreset(preset.id))
        return .result()
    }
}
