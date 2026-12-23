import SwiftUI

/// E17 S6 (`e17.dither`): the selected output's physical format, and a menu to change it where the device offers a choice
/// (bit depth, integer or float, at the device's current rate). The format text itself ("24-bit integer · 96 kHz · dither on")
/// is the Outputs-row note from `WirelessOutputNotes`. Nothing here controls dither: it follows the format automatically.
/// Changing the format is allowed only while processing is stopped. One short row that wraps (`AGENTS.md` section 13).
struct OutputFormatPicker: View {
    var engine: AudioIOEngine
    var control: any OutputFormatControlling = CoreAudioOutputFormatControl()
    /// E30 S6: the device's rate now, when the host page follows it. A format is written with a rate, so a stale one would
    /// change the device's rate back. nil uses the engine's device list.
    var liveRate: Double?
    /// E30 S6: a rate change is on its way to the device.
    var rateIsChanging = false
    @State private var options: [OutputFormatOption] = []
    @State private var failed = false

    var body: some View {
        let device = engine.selectedOutputDevice
        Group {
            if FeatureFlags().isEnabled(.autoDither), let device, !options.isEmpty {
                let current = OutputFormatChoicePolicy.selected(in: options, formats: device.physicalFormats)
                VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
                    Menu {
                        ForEach(options) { option in
                            Button {
                                engine.takeDeviceFromProcessingOffHold()  // E38 I6: the device must not be in use
                                failed = !control.apply(option, rate: liveRate ?? device.nominalSampleRate)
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
                    .disabled(engine.lifecycleState != .idle || rateIsChanging)
                    .help("The device's own sample format. Stop processing to change it.")
                    if failed {
                        Text("The device did not accept that format.")
                            .font(DesignType.caption.font).foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .task(id: engine.selectedOutputDevice?.uid) { reload() }
        .onChange(of: engine.selectedOutputDevice) { reload() }
        .onChange(of: liveRate) { reload() }
    }

    private func reload() {
        guard FeatureFlags().isEnabled(.autoDither), let device = engine.selectedOutputDevice else { options = []; return }
        options = OutputFormatChoicePolicy.choices(available: control.options(deviceID: device.deviceID), nominalRate: liveRate ?? device.nominalSampleRate)
    }
}
