import SwiftUI

/// E38 S27: the Dashboard's Audio Path row (owner, 12 Dec 2026): Output device, Input, Balance and Mono.
/// Reuses the engine setters and `ProductionBalanceBar` of the legacy dashboard; Mono sits beside Balance. The row reflows
/// (AGENTS section 13): one line when wide, two groups stacked when narrow.
struct ProductionAudioPathRow: View {
    var engine: AudioIOEngine
    @AppStorage(OutputSelectionMode.defaultsKey) private var storedOutputMode = OutputSelectionMode.fixed.rawValue
    @State private var actionError: String?
    @State private var rateModel = OutputSampleRatePickerModel()
    @Environment(\.applicationPreferences) private var preferences

    private var followingMacOS: Bool {
        OutputSelectionMode.effective(
            stored: OutputSelectionMode(rawValue: storedOutputMode) ?? .fixed,
            flagEnabled: FeatureFlags().isEnabled(.followOutput)) == .followSystem
    }

    private func perform(_ action: () throws -> Void) {
        do { try action(); actionError = nil } catch { actionError = error.localizedDescription }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
            Text("Audio Path").font(DesignType.sectionTitle.font)
            ViewThatFits(in: .horizontal) {
                // Two columns: Output and Input on the left, Balance and Mono on the right, both left-aligned to a column.
                HStack(alignment: .firstTextBaseline, spacing: DesignSpacing.l.pt) {
                    devices.fixedSize(horizontal: true, vertical: false)
                    // A rule between the device controls and Balance, so Balance does not read as the refresh button's label.
                    Divider().frame(height: 22)
                    balanceAndMono.frame(minWidth: 400, maxWidth: 480, alignment: .leading)
                    Spacer(minLength: 0)
                }
                VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
                    devices
                    balanceAndMono
                }
            }
            if let rateError = rateModel.error {
                Label(rateError, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    .accessibilityIdentifier("dashboard.rateError")
            }
            if let actionError {
                Label(actionError, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
        }
        .padding(DesignSpacing.m.pt)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("dashboard.audioPath")
        .task(id: engine.selectedOutputDevice?.deviceID) { rateModel.bind(deviceID: engine.selectedOutputDevice?.deviceID) }
    }

    /// The device's nominal sample rate. Disabled with no output, while the engine is reconfiguring or recovering, and while a
    /// change is being applied; the engine's rate listener does the rebuild.
    private var ratePicker: some View {
        let state = engine.lifecycleState
        let busy = ![.idle, .running].contains(state) || rateModel.isSetting
        return Picker("Output sample rate", selection: Binding(
            get: { rateModel.current ?? 0 },
            set: { rateModel.choose($0) }
        )) {
            if rateModel.current == nil { Text("Rate").tag(0.0) }
            ForEach(rateModel.displayedRates, id: \.self) { Text(OutputSampleRateList.label($0)).tag($0) }
        }
        .labelsHidden()
        .fixedSize()
        .disabled(engine.selectedOutputDevice == nil || rateModel.displayedRates.isEmpty || busy)
        .help("The output device's sample rate. Notch Sixty never changes it on its own.")
        .accessibilityLabel("Output sample rate")
        .accessibilityIdentifier("dashboard.outputRate")
    }

    /// The rate picker with a visible "Rate" label styled like "Output" (owner, 12 Dec 2026).
    private var rateLabelled: some View {
        HStack(spacing: DesignSpacing.xs.pt) {
            Text("Rate").font(DesignType.caption.font.weight(.semibold)).foregroundStyle(.secondary)
                .fixedSize()
            ratePicker
        }
    }

    private var devices: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
            HStack(spacing: DesignSpacing.s.pt) {
                Text("Output").font(DesignType.caption.font.weight(.semibold)).foregroundStyle(.secondary)
                    .frame(width: 44, alignment: .leading)
                Picker("Output device", selection: Binding(
                    get: { engine.routeConfiguration.selectedOutputUID },
                    set: { uid in perform { try engine.selectOutput(uid: uid) } }
                )) {
                    Text("No Output").tag(String?.none)
                    ForEach(engine.outputDevices) { device in Text(device.name).tag(Optional(device.uid)) }
                }
                .labelsHidden()
                .fixedSize()
                .disabled(engine.lifecycleState != .idle || followingMacOS)
                .help(followingMacOS ? "Following macOS: change the output in System Settings." : "The output device Notch Sixty plays to. Change it while processing is stopped.")
                Button { perform { try engine.refreshOutputDevices() } } label: {
                    Label("Refresh outputs", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                }
                .buttonStyle(.glass)
                .help("Rescan for output devices, for example after plugging in a DAC")
                .disabled(engine.lifecycleState != .idle)
                rateLabelled
                if let preferences {
                    HStack(spacing: DesignSpacing.xs.pt) {
                        Text("Buffer").font(DesignType.caption.font.weight(.semibold)).foregroundStyle(.secondary)
                            .fixedSize()
                        PlaybackBufferPicker(preferences: preferences, engine: engine)
                    }
                }
            }
            HStack(spacing: DesignSpacing.s.pt) {
                Text("Input").font(DesignType.caption.font.weight(.semibold)).foregroundStyle(.secondary)
                    .frame(width: 44, alignment: .leading)
                // The engine has one program input today: the device-scoped process tap on the selected output. A choice
                // between the tap and the optional virtual driver arrives with E36 (G100).
                Text("System audio (process tap)").foregroundStyle(.secondary)
                    .help("Notch Sixty hears the audio your apps send to the selected output.")
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("dashboard.input")
        }
    }

    private var balanceAndMono: some View {
        // One line, like Output, Rate and Buffer: Balance, the slider with its offset readout below it, Mono (owner, 12 Dec 2026).
        HStack(spacing: DesignSpacing.s.pt) {
                Text("Balance").font(DesignType.caption.font.weight(.semibold)).foregroundStyle(.secondary)
                Text("L").font(DesignType.caption.font.weight(.semibold)).foregroundStyle(.secondary)
                ProductionBalanceBar(balance: Binding(
                    get: { engine.playbackControlConfiguration.balance },
                    set: { value in perform { try engine.setChannelBalance(value) } }))
                    .frame(minWidth: 140)
                    // The offset reads under the bar, centered, only when off center (owner, 12 Dec 2026). An overlay, so the row keeps
                    // its height and Balance stays level with Output; the space below is free because Input fills only the left column.
                    .overlay(alignment: .bottom) {
                        let readout = ProductionDashboardView.balanceRowReadout(engine.playbackControlConfiguration.balance)
                        if !readout.isEmpty {
                            Text(readout).font(DesignType.caption.font).monospacedDigit().foregroundStyle(.secondary)
                                .fixedSize()
                                .offset(y: 18)
                                .accessibilityIdentifier("dashboard.balanceReadout")
                        }
                    }
                    .help("Balance: \(ProductionDashboardView.balanceReadout(engine.playbackControlConfiguration.balance)). Center is unity on both channels. Double-click to re-center.")
                Text("R").font(DesignType.caption.font.weight(.semibold)).foregroundStyle(.secondary)
                Toggle("Mono", isOn: Binding(
                    get: { engine.playbackControlConfiguration.monoOutput },
                    set: { on in perform { try engine.setMonoOutput(on) } }))
                    .toggleStyle(.switch)
                    .fixedSize()
                    .help("Mono: play the sum of left and right on both speakers.")
                    .accessibilityLabel("Mono")
                    .accessibilityHint("Plays the sum of left and right on both speakers")
                    .accessibilityIdentifier("dashboard.mono")
        }
    }
}
