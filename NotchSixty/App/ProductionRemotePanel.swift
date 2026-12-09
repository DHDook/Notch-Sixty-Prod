import AppKit
import SwiftUI

/// E12 S13 (behind `e12.dashboard-remote`): the remote-control panel. One component, hosted by the menu bar item or, when
/// that is off in Settings, by a toolbar popover. Header, Processing, Volume, Output, Preset, Open and Quit only
/// (owner, 7 Dec 2026); everything else lives in the main window.
struct ProductionRemotePanel: View {
    let product: ProductController
    @ObservedObject private var profiles: ProductProfileController
    private var engine: AudioIOEngine
    @Environment(\.openWindow) private var openWindow
    @AppStorage(PreferenceKeys.Application.volumeStepResolution)
    private var storedVolumeStepResolution = ApplicationVolumeStepResolution.standard.rawValue
    @State private var commandError: String?
    @State private var switchingOutput = false
    private let flags: FeatureFlags

    @MainActor init(product: ProductController, flags: FeatureFlags? = nil) {
        let flags = flags ?? FeatureFlags()
        self.product = product
        self.flags = flags
        _profiles = ObservedObject(wrappedValue: product.profiles)
        engine = product.audioEngine
    }

    /// E12 S14 (G10): fade out, stop, select and start again; a failed switch returns to the previous device.
    private func switchOutput(to uid: String?) {
        guard !switchingOutput else { return }
        switchingOutput = true
        let switcher = LiveOutputSwitch(transport: OutputSwitchEngineTransport(
            engine: engine, start: { try await product.startProcessing() }))
        Task { @MainActor in
            let outcome = await switcher.switchOutput(to: uid)
            commandError = outcome.errorMessage
            switchingOutput = false
        }
    }

    private func perform(_ action: () throws -> Void) {
        do {
            try action()
            commandError = nil
        } catch {
            commandError = error.localizedDescription
        }
    }

    private var processingActive: Bool {
        switch engine.lifecycleState {
        case .starting, .running, .reconfiguring, .recoveringOutput, .outputHeldByAnotherApp: return true
        default: return false
        }
    }

    private var canToggleProcessing: Bool {
        guard !product.recovery.safeLaunchActive else { return false }
        switch engine.lifecycleState {
        case .idle, .running, .reconfiguring, .recoveringOutput, .outputHeldByAnotherApp, .failed: return true
        default: return false
        }
    }

    private var processingBinding: Binding<Bool> {
        Binding(
            get: { processingActive },
            set: { enabled in
                Task { @MainActor in
                    await Task.yield()
                    if enabled {
                        if engine.lifecycleState == .failed { engine.stop() }
                        guard engine.lifecycleState == .idle else { return }
                        do {
                            try await product.startProcessing()
                            commandError = nil
                        } catch {
                            commandError = error.localizedDescription
                        }
                    } else {
                        engine.switchProcessingOff()  // E38 I6: the user's Stop
                        commandError = nil
                    }
                }
            }
        )
    }

    private var presetSelection: Binding<UUID?> {
        Binding(
            get: { profiles.selectedContentPresetID },
            set: { id in
                guard let id else { return }
                Task { @MainActor in
                    do {
                        try await product.selectContentPreset(id)
                        commandError = nil
                    } catch {
                        commandError = error.localizedDescription
                    }
                }
            }
        )
    }

    private var statusLabel: String {
        if product.recovery.safeLaunchActive { return "Safe Launch" }
        switch engine.lifecycleState {
        case .idle: return "Stopped"
        case .running: return "Processing"
        case .failed: return "Failed"
        case .requestingPermission: return "Requesting Permission"
        case .creatingTap, .creatingAggregate, .openingOutput, .starting: return "Starting"
        case .reconfiguring: return "Reconfiguring"
        case .switchingInput: return "Switching Input"
        case .waitingForInputDevice: return "Waiting for Input"
        case .outputHeldByAnotherApp: return "Output in Use by Another App"
        case .recoveringOutput: return "Recovering Output"
        case .stopping: return "Stopping"
        }
    }

    /// E38 I6: the processing-off status line; nil with `e38.silence-when-off` off or while processing runs.
    private var processingOffHeadline: String? {
        guard flags.isEnabled(.silenceWhenOff), ProcessingOffPresentation.isProcessingOff(engine.lifecycleState),
              let silence = product.processingOffSilence else { return nil }
        return ProcessingOffPresentation.headline(silence.status)
    }

    /// E38 I6: the volume and mute controls are greyed while processing is off (they act only on processed audio).
    private var volumeControlsLive: Bool {
        ProcessingOffPresentation.volumeControlsLive(
            flagEnabled: flags.isEnabled(.silenceWhenOff), lifecycle: engine.lifecycleState)
    }

    private var usesDecibelScale: Bool {
        engine.masterVolumeCapabilities.controlMode == .softwareDSP
            && ApplicationVolumeStepResolution(storedValue: storedVolumeStepResolution)?.usesDecibels == true
    }

    private var volumePosition: Binding<Double> {
        let decibelLinear = usesDecibelScale
        return Binding(
            get: {
                let level = engine.masterVolumeConfiguration.level
                return decibelLinear ? MasterVolumeConfiguration.decibelFaderPosition(forLevel: level) : level
            },
            set: { position in
                let level = decibelLinear
                    ? MasterVolumeConfiguration.level(forDecibelFaderPosition: position) : position
                perform { try engine.setMasterVolumeLevel(level) }
            }
        )
    }

    private var volumeReadout: String {
        let level = engine.masterVolumeConfiguration.level
        if usesDecibelScale {
            return VolumeFeedbackPresentation.decibelReadout(
                MasterVolumeConfiguration.softwareTaperDB(forLevel: level), alwaysTenths: true)
        }
        return String(format: "%.0f%%", level * 100)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("NOTCH SIXTY").font(.headline)
                Label(statusLabel, systemImage: processingActive ? "waveform.circle.fill" : "stop.circle")
                    .font(.caption)
                    .foregroundStyle(engine.lifecycleState == .failed ? .red : .secondary)
                if let headline = processingOffHeadline {
                    Label(headline, systemImage: "speaker.slash")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("remote.processingOff")
                }
            }

            Divider()

            Toggle("Processing", isOn: processingBinding)
                .toggleStyle(.switch)
                .disabled(!canToggleProcessing)

            volumeRow
                .disabled(!volumeControlsLive)
                .help(volumeControlsLive ? "" : "The volume control works only while processing is on.")
            outputRow
            presetRow

            Divider()

            HStack(spacing: 8) {
                Button {
                    openWindow(id: "main")
                    NSApplication.shared.activate(ignoringOtherApps: true)
                } label: {
                    Label("Open Notch Sixty", systemImage: "macwindow").frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .accessibilityLabel("Open Notch Sixty")

                // Normal quit path: fade and stop audio first, then terminate (willTerminate runs the same shutdown again).
                Button(role: .destructive) {
                    product.shutdownForTermination()
                    NSApplication.shared.terminate(nil)
                } label: {
                    Image(systemName: "power").frame(width: 18, height: 18)
                }
                .buttonStyle(.glass)
                .foregroundStyle(.red)
                .help("Quit Notch Sixty")
                .accessibilityLabel("Quit Notch Sixty")
            }
        }
        .padding(14)
        .frame(width: 300)
        .designMessage("Processing Error", message: $commandError)
    }

    private var volumeRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Volume").font(.subheadline.weight(.semibold))
                Spacer()
                Text(volumeReadout).monospacedDigit().foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Button {
                    perform { try engine.setMasterMuted(!engine.masterVolumeConfiguration.muted) }
                } label: {
                    Image(systemName: engine.masterVolumeConfiguration.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.glass)
                .accessibilityLabel(engine.masterVolumeConfiguration.muted ? "Unmute" : "Mute")
                Slider(value: volumePosition, in: MasterVolumeConfiguration.levelRange)
                    .accessibilityLabel("Master volume")
                    .accessibilityValue(volumeReadout)
            }
        }
    }

    private var outputRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Output").font(.subheadline.weight(.semibold))
            Picker("Output device", selection: Binding(
                get: { engine.routeConfiguration.selectedOutputUID },
                set: { uid in switchOutput(to: uid) }
            )) {
                Text("No Output").tag(String?.none)
                ForEach(engine.outputDevices) { device in
                    Text(device.name).tag(Optional(device.uid))
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(maxWidth: .infinity)
            .disabled(!MenuBarRemoteModel.outputPickerEnabled(lifecycle: engine.lifecycleState, switching: switchingOutput))
            .accessibilityLabel("Output device")
            if switchingOutput {
                Text("Switching output…").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var presetRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Preset").font(.subheadline.weight(.semibold))
            Picker("Preset", selection: presetSelection) {
                ForEach(profiles.contentPresets) { preset in
                    Text(preset.name).tag(Optional(preset.id))
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(maxWidth: .infinity)
            .accessibilityLabel("Preset")
            if profiles.selectedContentPresetIsDirty {
                Text("Current preset has unsaved changes.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

/// Toolbar button that opens the same panel in a popover when the menu bar item is off.
struct ProductionRemoteToolbarButton: View {
    let product: ProductController
    @State private var shown = false

    var body: some View {
        Button {
            shown.toggle()
        } label: {
            Label("Remote", systemImage: "slider.horizontal.3")
        }
        .buttonStyle(.glass)
        .help("Volume, output and preset")
        .popover(isPresented: $shown, arrowEdge: .bottom) {
            ProductionRemotePanel(product: product).productionToggleStyle()
        }
    }
}
