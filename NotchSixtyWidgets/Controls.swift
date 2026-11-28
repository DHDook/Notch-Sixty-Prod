import AppIntents
import SwiftUI
import WidgetKit

// Control Centre controls. Each reads the state file; each runs one intent from `NotchSixtyShared`.

struct StateValueProvider: ControlValueProvider {
    var previewValue: WidgetDisplay { .message(WidgetDisplay.openApp) }
    func currentValue() async throws -> WidgetDisplay { WidgetDisplay(WidgetStateStore().read()) }
}

struct ProcessingControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: WidgetShared.processingControlKind, provider: StateValueProvider()) { display in
            let on: Bool = { if case .state(let s) = display { return s.processing } else { return false } }()
            ControlWidgetToggle("Processing", isOn: on, action: WidgetSetProcessingIntent()) { isOn in
                Label(isOn ? "On" : "Off", systemImage: "power")
            }
        }
        .displayName("Notch Sixty Processing")
        .description("Turns Notch Sixty processing on or off.")
    }
}

struct MuteControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: WidgetShared.muteControlKind, provider: StateValueProvider()) { display in
            let on: Bool = { if case .state(let s) = display { return s.muted } else { return false } }()
            ControlWidgetToggle("Mute", isOn: on, action: WidgetSetMuteIntent()) { isOn in
                Label(isOn ? "Muted" : "Sound on", systemImage: isOn ? "speaker.slash.fill" : "speaker.wave.2.fill")
            }
        }
        .displayName("Notch Sixty Mute")
        .description("Mutes or unmutes Notch Sixty.")
    }
}

struct RoomCorrectionControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: WidgetShared.roomCorrectionControlKind, provider: StateValueProvider()) { display in
            let on: Bool = { if case .state(let s) = display { return s.roomCorrection } else { return false } }()
            ControlWidgetToggle("Room Correction", isOn: on, action: WidgetSetRoomCorrectionIntent()) { isOn in
                Label(isOn ? "On" : "Off", systemImage: "waveform")
            }
        }
        .displayName("Notch Sixty Room Correction")
        .description("Turns room correction on or off.")
    }
}

struct PresetControlConfiguration: ControlConfigurationIntent {
    static let title: LocalizedStringResource = "Preset"
    @Parameter(title: "Preset") var preset: WidgetPresetEntity?
}

struct PresetControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        AppIntentControlConfiguration(kind: WidgetShared.presetControlKind, intent: PresetControlConfiguration.self) { configuration in
            ControlWidgetButton(action: WidgetSelectPresetIntent(preset: configuration.preset)) {
                Label(configuration.preset?.name ?? "Choose preset", systemImage: "slider.horizontal.3")
            }
        }
        .displayName("Notch Sixty Preset")
        .description("Switches to a preset.")
    }
}
