import SwiftUI

/// E30 S6 (`e30.everyday`): the Speakers page's "Output device" card: the output's sample rate as text, its physical format,
/// and a way out of a rate above 384 kHz. The device and its rate are chosen on the Dashboard only (owner, 23 Dec 2026); the
/// switch buttons use the Dashboard's rate model and the engine's one route for a chosen rate. The row wraps (AGENTS.md
/// section 13).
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
        note("Notch Sixty plays at the device's own rate and never converts it. Choose the rate on the Dashboard.")
    }

    @ViewBuilder
    private func controls(_ model: OutputDeviceCardModel) -> some View {
        let rate = "Sample rate: \(rateModel.current.map(OutputDeviceCardModel.pickerLabel) ?? "unknown")"
        // SwiftUI keeps one view for a selectable text and caches what it tells VoiceOver; on macOS 27.0 that stayed at the
        // first rate after a change. A new identity per text makes a new view.
        Text(rate)
            .textSelection(.enabled)
            .fixedSize()
            .accessibilityIdentifier("speakers.outputRateReadout")
            .id(rate)
        OutputFormatPicker(
            engine: engine, control: formatControl, liveRate: rateModel.current, rateIsChanging: rateModel.isSetting)
    }

    private func note(_ text: String) -> some View {
        Text(text).font(DesignType.caption.font).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}
