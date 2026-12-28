import SwiftUI

/// E38 S27: the Dashboard's Playback controls row (owner, 12 Dec 2026): Output device, Input, Balance and Mono.
/// Output and Input are pickers that work while audio plays (E36 S10, owner, 28 Dec 2026).
/// Reuses the engine setters and `ProductionBalanceBar` of the legacy dashboard; Mono sits beside Balance. The row reflows
/// (AGENTS section 13): one line when wide, two groups stacked when narrow.
struct ProductionPlaybackControlsRow: View {
    var engine: AudioIOEngine
    /// Not observed here: only `DashboardInputLine` redraws when the input path changes (E23 G127).
    private let inputPath: AudioInputPathModel
    @AppStorage(OutputSelectionMode.defaultsKey,
        store: ProductProcessEnvironment.preferences)
    private var storedOutputMode = OutputSelectionMode.fixed.rawValue
    @Environment(\.undoManager) private var undoManager
    @State private var actionError: String?
    @State private var rateModel: OutputSampleRatePickerModel
    /// A rate change is taking long enough to say so.
    @State private var showsRateChanging = false
    private let followsPlayerRate: () -> Bool
    /// E39 S6h: with a group of devices as the output, choosing another one is a setup change.
    private let profiles: ProductProfileController?
    @State private var leavingGroup: OutputGroupLeave?

    init(
        engine: AudioIOEngine, inputPath: AudioInputPathModel, profiles: ProductProfileController? = nil, rateModel: OutputSampleRatePickerModel = OutputSampleRatePickerModel(),
        followsPlayerRate: @escaping () -> Bool = { UserDefaultsRateFollowingStore().isEnabled }
    ) {
        self.engine = engine
        self.inputPath = inputPath
        self.profiles = profiles
        self.followsPlayerRate = followsPlayerRate
        _rateModel = State(initialValue: rateModel)
    }

    private var followingMacOS: Bool {
        OutputSelectionMode.effective(
            stored: OutputSelectionMode(rawValue: storedOutputMode) ?? .fixed,
            flagEnabled: FeatureFlags().isEnabled(.followOutput)) == .followSystem
    }

    private var playsGroup: Bool { profiles != nil && engine.activeOutputGroup != nil }

    private var outputHelp: String {
        if playsGroup {
            return "The clock leader of the group of devices Notch Sixty plays to. Choosing a device outside the group leaves it."
        }
        return followingMacOS ? "Following macOS: change the output in System Settings."
            : "The output device Notch Sixty plays to; your Mac's sound output moves with it. While processing runs, "
                + "it fades out, stays silent while it moves, and starts again. While processing is off and your Mac is "
                + "kept silent, it stays silent and processing stays off."
    }

    private func chooseOutput(_ uid: String?) {
        DashboardOutputChoice.choose(uid, engine: engine, profiles: profiles,
                                     finished: { actionError = $0 }, leaveGroup: { leavingGroup = $0 })
    }

    private func perform(_ action: () throws -> Void) {
        do { try action(); actionError = nil } catch { actionError = error.localizedDescription }
    }

    var body: some View {
        let _ = ViewBodyProbe.tick("playbackRow.body")
        VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
            Text("Playback").font(DesignType.sectionTitle.font)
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
            if FeatureFlags().isEnabled(.everyday) { rateNotices }
            if let rateError = rateModel.message {
                Label(rateError, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    .accessibilityIdentifier("dashboard.rateError")
            }
            if let actionError {
                Label(actionError, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("dashboard.outputError")
            }
            if let note = DashboardOutputChoice.correctionNote(engine: engine, profiles: profiles) {
                Label(note, systemImage: "info.circle").foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("dashboard.correctionNote")
            }
        }
        .padding(DesignSpacing.m.pt)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("dashboard.playbackControls")
        .leaveOutputGroupDialog($leavingGroup, profiles: profiles, error: $actionError) {
            engine.transport.macOutputHold?.notePick($0)
        }
        .task(id: engine.selectedOutputDevice?.deviceID) {
            if FeatureFlags().isEnabled(.everyday) { rateModel.route = engine.userRateRoute }  // E30 S6: fades a playing change
            rateModel.bind(deviceID: engine.selectedOutputDevice?.deviceID)
            rateModel.attachUndo(undoManager)
        }
        .onChange(of: undoManager.map(ObjectIdentifier.init)) { _, _ in rateModel.attachUndo(undoManager) }
        .onDisappear { rateModel.detachUndo() }
        .task(id: rateModel.isSetting) {
            showsRateChanging = false
            guard rateModel.isSetting, (try? await Task.sleep(for: .seconds(0.6))) != nil else { return }
            showsRateChanging = true
        }
        .onChange(of: rateModel.current) { _, rate in
            if FeatureFlags().isEnabled(.everyday) { engine.followStoppedDeviceRate(rate) }
        }
    }

    /// The device's nominal sample rate. Disabled with no output, while the engine is reconfiguring or recovering, and while a
    /// change is being applied; the engine's rate listener does the rebuild.
    private var ratePicker: some View {
        let choice = Self.rateChoice(engine: engine, rateModel: rateModel, followsPlayerRate: followsPlayerRate())
        return Picker("Output sample rate", selection: Binding(
            get: { rateModel.current ?? 0 },
            set: { rateModel.choose($0) }
        )) {
            if rateModel.current == nil { Text("Rate").tag(0.0) }
            ForEach(choice.rates, id: \.self) { Text(choice.label($0)).tag($0) }
        }
        .labelsHidden()
        .fixedSize()
        .disabled(engine.selectedOutputDevice == nil || rateModel.displayedRates.isEmpty || rateBusy)
        .help(choice.help)
        .accessibilityLabel("Output sample rate")
        .accessibilityIdentifier("dashboard.outputRate")
    }

    private var rateBusy: Bool {
        let state = engine.lifecycleState
        // E30 S6: also after a failed start, which another rate may cure.
        let settled = [.idle, .running].contains(state) || (state == .failed && FeatureFlags().isEnabled(.everyday))
        return !settled || rateModel.isSetting
    }

    /// E30 S7: why the output cannot play above 384 kHz, with the rates to switch to, and a word while a slow device changes
    /// its rate with the sound off. The text wraps, and the buttons go below each other when narrow.
    @ViewBuilder private var rateNotices: some View {
        if let choice = OutputRateChoiceModel.make(engine: engine, rateModel: rateModel), let warning = choice.warning {
            Label(warning, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("dashboard.rateWarning")
            if !choice.switchRates.isEmpty {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: DesignSpacing.s.pt) { switchButtons(choice.switchRates) }
                    VStack(alignment: .leading, spacing: DesignSpacing.s.pt) { switchButtons(choice.switchRates) }
                }
            }
        }
        if showsRateChanging {
            Text(engine.lifecycleState == .running
                 ? "Changing the sample rate. The sound is off until the device is ready." : "Changing the sample rate.")
                .font(DesignType.caption.font).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("dashboard.rateChanging")
        }
    }

    private func switchButtons(_ rates: [Double]) -> some View {
        ForEach(rates, id: \.self) { rate in
            Button("Switch to \(OutputRateChoiceModel.label(rate))") { rateModel.choose(rate) }
                .buttonStyle(.glass)
                .disabled(rateModel.rates.isEmpty || rateBusy)
                .accessibilityIdentifier("dashboard.switchRate.\(Int(rate))")
        }
    }

    /// The rates offered, their labels and the help text. With `e30.everyday` on, rates another
    /// device of the setup cannot run are left out and the help says why.
    static func rateChoice(
        engine: AudioIOEngine, rateModel: OutputSampleRatePickerModel, followsPlayerRate: Bool = false
    ) -> (rates: [Double], label: (Double) -> String, help: String) {
        guard FeatureFlags().isEnabled(.everyday),
              let model = OutputRateChoiceModel.make(engine: engine, rateModel: rateModel, followsPlayerRate: followsPlayerRate) else {
            return (rateModel.displayedRates, OutputSampleRateList.label, "The output device's sample rate. Notch Sixty never changes it on its own.")
        }
        return (model.pickerRates, OutputRateChoiceModel.pickerLabel, model.pickerHelp)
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
                    set: { uid in chooseOutput(uid) }
                )) {
                    Text("No Output").tag(String?.none)
                    ForEach(engine.outputDevices) { device in Text(device.name).tag(Optional(device.uid)) }
                }
                .labelsHidden()
                .fixedSize()
                .disabled(!DashboardOutputChoice.isEnabled(engine: engine, playsGroup: playsGroup, followingMacOS: followingMacOS))
                .help(outputHelp)
                Button { perform { try engine.refreshOutputDevices() } } label: {
                    Label("Refresh outputs", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                }
                .buttonStyle(.glass)
                .help("Rescan for output devices, for example after plugging in a DAC")
                .disabled(engine.lifecycleState != .idle)
                rateLabelled
            }
            if let message = engine.transport.macOutputHold?.message {
                // A set width, so it wraps instead of widening the column (AGENTS.md section 13).
                Text(message).font(DesignType.caption.font).foregroundStyle(.red)
                    .frame(width: 380, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("dashboard.holdMessage")
            } else if let hold = engine.transport.macOutputHold, let note = hold.launchNote, !followingMacOS {
                HStack(alignment: .top, spacing: DesignSpacing.s.pt) {
                    Text(note).font(DesignType.caption.font).foregroundStyle(.secondary)
                        .frame(width: 380, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Dismiss") { hold.dismissLaunchNote() }
                        .buttonStyle(.glass)
                }
                .accessibilityIdentifier("dashboard.launchNote")
            }
            HStack(alignment: .firstTextBaseline, spacing: DesignSpacing.s.pt) {
                Text("Input").font(DesignType.caption.font.weight(.semibold)).foregroundStyle(.secondary)
                    .frame(width: 44, alignment: .leading)
                DashboardInputLine(model: inputPath)
                    .disabled(engine.transport.outputSwitchInProgress)
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .contain)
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

/// The Input picker (E36 S10), observing the input path model by itself (E36 G57). Where the driver path is not offered
/// it is the plain line naming the path.
struct DashboardInputLine: View {
    @ObservedObject var model: AudioInputPathModel

    /// The same `select` the switch in Settings used.
    var selection: Binding<AudioInputPath> {
        Binding(get: { model.selectedPath }, set: { model.select($0) })
    }

    var body: some View {
        let _ = ViewBodyProbe.tick("inputLine.body")
        let line = model.dashboardInput
        if model.offersDriverPath {
            VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
                Picker("Input path", selection: selection) {
                    Text(DashboardInputPresentation(driverInUse: false).text).tag(AudioInputPath.processTap)
                    Text(model.driverChoiceTitle).tag(AudioInputPath.virtualDriver)
                        .selectionDisabled(!model.canChooseDriver)
                }
                .labelsHidden()
                .fixedSize()
                .help(line.help)
                .accessibilityLabel("Input path")
                .accessibilityIdentifier("dashboard.inputPicker")
                if let caption = model.dashboardInputCaption {
                    // A set width, so a long reason wraps instead of widening the column (AGENTS.md section 13).
                    Text(caption).font(DesignType.caption.font).foregroundStyle(.secondary)
                        .frame(width: 320, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("dashboard.inputCaption")
                }
            }
        } else {
            Text(line.text).foregroundStyle(.secondary)
                .help(line.help)
        }
    }
}
