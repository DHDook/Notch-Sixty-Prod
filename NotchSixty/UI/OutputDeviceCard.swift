import SwiftUI

/// E30 S6 (`e30.everyday`): the Speakers page's "Output device" card: the output's sample rate and physical format. It uses the
/// Dashboard's rate model and the engine's one route for a chosen rate, so both pickers do the same thing. Which device plays
/// is chosen on the Dashboard. The row wraps (AGENTS.md section 13).
struct OutputDeviceCard: View {
    var engine: AudioIOEngine
    var formatControl: any OutputFormatControlling
    var followsPlayerRate: () -> Bool
    @State private var rateModel: OutputSampleRatePickerModel

    init(
        engine: AudioIOEngine,
        rateModel: OutputSampleRatePickerModel = OutputSampleRatePickerModel(),
        formatControl: any OutputFormatControlling = CoreAudioOutputFormatControl(),
        followsPlayerRate: @escaping () -> Bool = { UserDefaultsRateFollowingStore().isEnabled }
    ) {
        self.engine = engine
        self.formatControl = formatControl
        self.followsPlayerRate = followsPlayerRate
        _rateModel = State(initialValue: rateModel)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
            Text("Output device").font(DesignType.sectionTitle.font)
            if let device = engine.selectedOutputDevice {
                content(device, OutputDeviceCardModel.make(
                    device: device, rates: rateModel.rates, current: rateModel.current,
                    companions: engine.outputRateCompanions, followsPlayerRate: followsPlayerRate()))
            } else {
                note("No output is selected. Choose one on the Dashboard.")
            }
        }
        .padding(DesignSpacing.l.pt)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: .rect(cornerRadius: 22))
        .overlay { RoundedRectangle(cornerRadius: 22, style: .continuous).stroke(.quaternary, lineWidth: 0.5) }
        .accessibilityIdentifier("output-device-card")
        .task(id: engine.selectedOutputDevice?.deviceID) {
            rateModel.route = engine.userRateRoute
            rateModel.bind(deviceID: engine.selectedOutputDevice?.deviceID)
        }
        .onChange(of: rateModel.current) { _, rate in engine.followStoppedDeviceRate(rate) }
    }

    private var busy: Bool {
        rateModel.isSetting || ![.idle, .running, .failed].contains(engine.lifecycleState)
    }

    @ViewBuilder
    private func content(_ device: AudioOutputDevice, _ model: OutputDeviceCardModel) -> some View {
        Text(device.name).font(DesignType.label.font).foregroundStyle(.secondary)
        if let warning = model.warning {
            Label(warning, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            if !model.switchRates.isEmpty {
                HStack(spacing: DesignSpacing.s.pt) {
                    ForEach(model.switchRates, id: \.self) { rate in
                        Button("Switch to \(OutputDeviceCardModel.label(rate))") { rateModel.choose(rate) }
                            .buttonStyle(.glass)
                            .disabled(busy)
                    }
                }
            }
        }
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: DesignSpacing.l.pt) { controls(model) }
            VStack(alignment: .leading, spacing: DesignSpacing.s.pt) { controls(model) }
        }
        if let error = rateModel.error {
            Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
        ForEach([model.unsupportedNote, model.companionNote, model.followingNote].compactMap { $0 }, id: \.self) { note($0) }
        note("Notch Sixty plays at the device's own rate and never converts it. While playing, a change fades out and back in.")
    }

    @ViewBuilder
    private func controls(_ model: OutputDeviceCardModel) -> some View {
        HStack(spacing: DesignSpacing.xs.pt) {
            Text("Sample rate").fixedSize()
            Picker("Sample rate", selection: Binding(
                get: { rateModel.current ?? 0 },
                set: { rateModel.choose($0) }
            )) {
                if rateModel.current == nil { Text("Unknown").tag(0.0) }
                ForEach(model.pickerRates, id: \.self) { Text(OutputDeviceCardModel.pickerLabel($0)).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
            .disabled(model.pickerRates.isEmpty || busy)
            .accessibilityLabel("Device sample rate")
            .accessibilityIdentifier("speakers.outputRate")
        }
        OutputFormatPicker(
            engine: engine, control: formatControl, liveRate: rateModel.current, rateIsChanging: rateModel.isSetting)
    }

    private func note(_ text: String) -> some View {
        Text(text).font(DesignType.caption.font).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}
