import SwiftUI

/// E38 S27: the Dashboard's Playback controls row (owner, 12 Dec 2026): Input, Output, Rate, Balance and Mono,
/// left to right as the sound flows (owner, 30 Dec 2026). Rate is the output device's, so it stays beside Output.
/// Output and Input are pickers that work while audio plays (E36 S10, owner, 28 Dec 2026).
/// Reuses the engine setters and `ProductionBalanceBar` of the legacy dashboard; Mono sits beside Balance. E38 S56: one
/// card, one line with each control under its label, messages below; Balance and Mono wrap to a second line when narrow
/// (AGENTS section 13).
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
            VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
                controls
                messages
            }
            .padding(DesignSpacing.l.pt)
            .frame(maxWidth: .infinity, alignment: .leading)
            .designSurface(.large)
            .layoutProbe("playback.card")
        }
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

    private var controls: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: DesignSpacing.l.pt) {
                inputColumn
                outputColumn
                rateColumn
                balanceColumn
                monoColumn
            }
            VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
                HStack(alignment: .top, spacing: DesignSpacing.l.pt) {
                    inputColumn
                    outputColumn
                    rateColumn
                }
                HStack(alignment: .top, spacing: DesignSpacing.l.pt) {
                    balanceColumn
                    monoColumn
                }
            }
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text).font(DesignType.caption.font.weight(.semibold)).foregroundStyle(.secondary).fixedSize()
    }

    /// A control under its label. The control area has one height, so labels and controls line up across the row.
    private func column<Control: View>(
        _ title: String, probe: String, @ViewBuilder control: () -> Control
    ) -> some View {
        VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
            caption(title)
            control().frame(height: Self.controlHeight)
        }
        .layoutProbe(probe)
    }

    private static let controlHeight: CGFloat = 24

    private var outputColumn: some View {
        column("Output", probe: "playback.output") { outputMenu }
    }

    private var rateColumn: some View {
        column("Rate", probe: "playback.rate") { ratePicker }
    }

    private var inputColumn: some View {
        column("Input", probe: "playback.input") {
            DashboardInputLine(model: inputPath)
                .disabled(engine.transport.outputSwitchInProgress)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("dashboard.input")
    }

    /// The output picker, with "Rescan devices" as the last item of its menu: an action, so it selects nothing.
    private var outputMenu: some View {
        let pickable = DashboardOutputChoice.isEnabled(engine: engine, playsGroup: playsGroup, followingMacOS: followingMacOS)
        let rescannable = Self.canRescan(engine.lifecycleState)
        let name = engine.outputDevices.first { $0.uid == engine.routeConfiguration.selectedOutputUID }?.name ?? "No Output"
        return Menu {
            Picker("Output device", selection: Binding(
                get: { engine.routeConfiguration.selectedOutputUID },
                set: { uid in chooseOutput(uid) }
            )) {
                Text("No Output").tag(String?.none)
                ForEach(engine.outputDevices) { device in Text(device.name).tag(Optional(device.uid)) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
            .disabled(!pickable)
            Divider()
            Button("Rescan devices") { actionError = Self.rescan(engine) }
                .disabled(!rescannable)
        } label: {
            Text(name)
        }
        .fixedSize()
        .disabled(!pickable && !rescannable)
        .help(outputHelp)
        .accessibilityLabel("Output device")
        .accessibilityValue(name)
        .accessibilityIdentifier("dashboard.output")
    }

    /// Rescanning is for an idle engine, for example after plugging in a DAC.
    static func canRescan(_ state: AudioLifecycleState) -> Bool { state == .idle }

    /// Rescans the output devices and returns the error to show, if any. It changes no selection.
    static func rescan(_ engine: AudioIOEngine) -> String? {
        do { _ = try engine.refreshOutputDevices(); return nil } catch { return error.localizedDescription }
    }

    private var balanceColumn: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
            HStack(spacing: DesignSpacing.s.pt) {
                caption("Balance")
                Spacer(minLength: 0)
                Text(ProductionDashboardView.balanceReadout(engine.playbackControlConfiguration.balance))
                    .font(DesignType.caption.font.monospacedDigit()).foregroundStyle(.secondary)
                    .fixedSize()
                    .accessibilityIdentifier("dashboard.balanceReadout")
            }
            HStack(spacing: DesignSpacing.s.pt) {
                caption("L")
                ProductionBalanceBar(balance: Binding(
                    get: { engine.playbackControlConfiguration.balance },
                    set: { value in perform { try engine.setChannelBalance(value) } }))
                    .help("Balance: \(ProductionDashboardView.balanceReadout(engine.playbackControlConfiguration.balance)). Center is unity on both channels. Double-click to re-center.")
                caption("R")
            }
            .frame(height: Self.controlHeight)
        }
        .frame(minWidth: 220, idealWidth: 220, maxWidth: .infinity)
        .layoutProbe("playback.balance")
    }

    private var monoColumn: some View {
        column("Mono", probe: "playback.mono") {
            Toggle("Mono", isOn: Binding(
                get: { engine.playbackControlConfiguration.monoOutput },
                set: { on in perform { try engine.setMonoOutput(on) } }))
                .toggleStyle(.switch)
                .labelsHidden()
                .fixedSize()
                .help("Mono: play the sum of left and right on both speakers.")
                .accessibilityLabel("Mono")
                .accessibilityHint("Plays the sum of left and right on both speakers")
                .accessibilityIdentifier("dashboard.mono")
        }
    }

    /// Every message, full width below the controls, so none of them moves a control sideways.
    @ViewBuilder private var messages: some View {
        if let message = engine.transport.macOutputHold?.message {
            Text(message).font(DesignType.caption.font).foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("dashboard.holdMessage")
        } else if let hold = engine.transport.macOutputHold, let note = hold.launchNote, !followingMacOS {
            HStack(alignment: .top, spacing: DesignSpacing.s.pt) {
                Text(note).font(DesignType.caption.font).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Dismiss") { hold.dismissLaunchNote() }
                    .buttonStyle(.glass)
            }
            .accessibilityIdentifier("dashboard.launchNote")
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
        DashboardInputLine(model: inputPath, part: .caption)
    }
}

/// The Input picker (E36 S10), observing the input path model by itself (E36 G57). Where the driver path is not offered
/// it is the plain line naming the path.
struct DashboardInputLine: View {
    /// E38 S56: the control sits in the row, its caption below the row with the other messages.
    enum Part { case picker, caption }

    @ObservedObject var model: AudioInputPathModel
    var part = Part.picker

    /// The same `select` the switch in Settings used.
    var selection: Binding<AudioInputPath> {
        Binding(get: { model.selectedPath }, set: { model.select($0) })
    }

    var body: some View {
        let _ = ViewBodyProbe.tick("inputLine.body")
        switch part {
        case .picker: picker
        case .caption:
            if model.offersDriverPath, let caption = model.dashboardInputCaption {
                Text(caption).font(DesignType.caption.font).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("dashboard.inputCaption")
            }
        }
    }

    @ViewBuilder private var picker: some View {
        let line = model.dashboardInput
        if model.offersDriverPath {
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
        } else {
            Text(line.text).foregroundStyle(.secondary)
                .help(line.help)
        }
    }
}
