import SwiftUI

/// E38 S27: the Dashboard's Playback controls row (owner, 12 Dec 2026): Output device, Input, Balance and Mono.
/// Reuses the engine setters and `ProductionBalanceBar` of the legacy dashboard; Mono sits beside Balance. The row reflows
/// (AGENTS section 13): one line when wide, two groups stacked when narrow.
struct ProductionPlaybackControlsRow: View {
    var engine: AudioIOEngine
    @AppStorage(OutputSelectionMode.defaultsKey) private var storedOutputMode = OutputSelectionMode.fixed.rawValue
    @State private var actionError: String?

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
            Text("Playback").font(DesignType.sectionTitle.font)
            ViewThatFits(in: .horizontal) {
                // Two columns: Output and Input on the left, Balance and Mono on the right, both left-aligned to a column.
                HStack(alignment: .top, spacing: DesignSpacing.xl.pt) {
                    devices.frame(width: 420, alignment: .leading)
                    balanceAndMono.frame(width: 420, alignment: .leading)
                    Spacer(minLength: 0)
                }
                VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
                    devices
                    balanceAndMono
                }
            }
            if let actionError {
                Label(actionError, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
        }
        .padding(DesignSpacing.m.pt)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("dashboard.playbackControls")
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
                .frame(maxWidth: 300, alignment: .leading)
                .disabled(engine.lifecycleState != .idle || followingMacOS)
                .help(followingMacOS ? "Following macOS: change the output in System Settings." : "The output device Notch Sixty plays to. Change it while processing is stopped.")
                Button { perform { try engine.refreshOutputDevices() } } label: {
                    Label("Refresh outputs", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                }
                .buttonStyle(.glass)
                .help("Refresh outputs")
                .disabled(engine.lifecycleState != .idle)
                Spacer(minLength: 0)
            }
            HStack(spacing: DesignSpacing.s.pt) {
                Text("Input").font(DesignType.caption.font.weight(.semibold)).foregroundStyle(.secondary)
                    .frame(width: 44, alignment: .leading)
                // The engine has one program input today: the device-scoped process tap on the selected output. A choice
                // between the tap and the optional virtual driver arrives with E36 (G95).
                Text("System audio (process tap)").foregroundStyle(.secondary)
                    .help("Notch Sixty hears the audio your apps send to the selected output.")
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("dashboard.input")
        }
    }

    private var balanceAndMono: some View {
        let mono = engine.playbackControlConfiguration.monoOutput
        return VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
            HStack {
                Text("Balance").font(DesignType.caption.font.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                Text(ProductionDashboardView.balanceReadout(engine.playbackControlConfiguration.balance))
                    .monospacedDigit().foregroundStyle(.secondary)
            }
            HStack(spacing: DesignSpacing.s.pt) {
                Text("L").font(DesignType.caption.font.weight(.semibold)).foregroundStyle(.secondary)
                ProductionBalanceBar(balance: Binding(
                    get: { engine.playbackControlConfiguration.balance },
                    set: { value in perform { try engine.setChannelBalance(value) } }))
                    .frame(minWidth: 140)
                    .help("Left/right balance. Centre is unity on both channels. Double-click to recentre.")
                Text("R").font(DesignType.caption.font.weight(.semibold)).foregroundStyle(.secondary)
                Button { perform { try engine.setMonoOutput(!mono) } } label: {
                    Label("Mono", systemImage: mono ? "checkmark.circle.fill" : "circle")
                        .font(DesignType.caption.font.weight(.semibold))
                }
                .buttonStyle(.glass)
                .tint(mono ? Color.accentColor : nil)
                .fixedSize()
                .help("Mono: play the sum of left and right on both speakers.")
                .accessibilityLabel("Mono")
                .accessibilityValue(mono ? "On" : "Off")
                .accessibilityAddTraits(.isToggle)
                .accessibilityIdentifier("dashboard.mono")
            }
        }
    }
}
