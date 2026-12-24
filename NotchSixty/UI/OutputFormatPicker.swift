import SwiftUI

/// E17 S6 (`e17.dither`): the selected output's physical format, and a menu to change it where the device offers a choice
/// (bit depth, integer or float, at the device's current rate). The format text itself ("24-bit integer · 96 kHz · dither on")
/// is the Outputs-row note from `WirelessOutputNotes`. Nothing here controls dither: it follows the format automatically.
/// Changing the format is allowed only while processing is stopped. One short row that wraps (`AGENTS.md` section 13).
struct OutputFormatPicker: View {
    var engine: AudioIOEngine
    /// One device of an output group (E39 S6h); nil is the selected output.
    var deviceUID: String?
    var control: any OutputFormatControlling = CoreAudioOutputFormatControl()
    @State private var options: [OutputFormatOption] = []
    @State private var failed = false

    private var device: AudioOutputDevice? {
        guard let deviceUID else { return engine.selectedOutputDevice }
        return engine.outputDevices.first { $0.uid == deviceUID }
    }

    var body: some View {
        let device = device
        // A stack, not a Group: a Group with nothing in it has no view for `.task` to run on, so inside a page the formats
        // were never read and the menu never showed (E39 S6h).
        VStack(alignment: .leading, spacing: 0) {
            if FeatureFlags().isEnabled(.autoDither), let device, !options.isEmpty {
                let current = OutputFormatChoicePolicy.selected(in: options, formats: device.physicalFormats)
                VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
                    Menu {
                        ForEach(options) { option in
                            Button {
                                engine.takeDeviceFromProcessingOffHold()  // E38 I6: the device must not be in use
                                failed = !control.apply(option, rate: device.nominalSampleRate)
                                _ = try? engine.refreshOutputDevices()
                            } label: {
                                Text(option.label + (option == current ? " ✓" : ""))
                            }
                        }
                    } label: {
                        Label("Device format: \(current?.label ?? "choose")", systemImage: "waveform.badge.magnifyingglass")
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .disabled(engine.lifecycleState != .idle)
                    .help("The device's own sample format. Stop processing to change it.")
                    if failed {
                        Text("The device did not accept that format.")
                            .font(DesignType.caption.font).foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .task(id: device?.uid) { reload() }
        .onChange(of: device) { reload() }
    }

    private func reload() {
        guard FeatureFlags().isEnabled(.autoDither), let device else { options = []; return }
        options = OutputFormatChoicePolicy.choices(available: control.options(deviceID: device.deviceID), nominalRate: device.nominalSampleRate)
    }
}
