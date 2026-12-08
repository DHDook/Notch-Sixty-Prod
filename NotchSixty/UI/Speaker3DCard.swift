import SwiftUI

/// E35 S3 (`e35.speaker-3d`): the Speakers-page card for "3D sound from two speakers": on/off, strength, the speaker
/// angle and distance (typed, or taken from the room geometry), and the status line (running with the predicted
/// separation, or the named reason it is off on this setup). Sliders apply when released, so a drag designs once.
struct Speaker3DCard: View {
    @StateObject private var controller: Speaker3DController
    @State private var draft: Speaker3DSettings?
    @Environment(\.speaker3DCalibration) private var calibration
    @State private var measureFlow: Speaker3DMeasureFlow?

    init(engine: AudioIOEngine, profiles: ProductProfileController) {
        _controller = StateObject(wrappedValue: Speaker3DController(engine: engine, profiles: profiles))
    }

    private var shown: Speaker3DSettings { draft ?? controller.settings }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("3D Sound from Two Speakers").font(.headline)
                    Text(Speaker3DController.explanation)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Toggle("3D sound from two speakers", isOn: Binding(
                    get: { controller.settings.enabled },
                    set: { controller.setEnabled($0) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .disabled(!controller.canEdit)
                .accessibilityIdentifier("speaker3d-toggle")
            }
            // Measuring is allowed while 3D sound is off: saving a measurement switches it on.
            sourceRow.disabled(!controller.canEdit)
            Group {
                sliderRow(
                    "Strength", value: \.strength, range: Speaker3DSettings.strengthRange, step: 0.01, unit: .percent,
                    text: String(format: "%.0f %%", shown.strength * 100), id: "speaker3d-strength"
                ) { controller.setStrength($0) }
                Group {
                sliderRow(
                    "Speaker angle (each side)", value: \.halfAngleDegrees, range: Speaker3DSettings.halfAngleRange,
                    step: 0.5, unit: .degrees, text: String(format: "%.1f°", shown.halfAngleDegrees), id: "speaker3d-angle"
                ) { controller.setHalfAngle($0) }
                sliderRow(
                    "Distance to each speaker", value: \.distanceMeters, range: Speaker3DSettings.distanceRange,
                    step: 0.05, unit: .plain("metres"), text: String(format: "%.2f m", shown.distanceMeters),
                    id: "speaker3d-distance"
                ) { controller.setDistance($0) }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) { positionsButton; positionsNote }
                    VStack(alignment: .leading, spacing: 6) { positionsButton; positionsNote }
                }
                }
                .disabled(shown.source == .measured)
            }
            .disabled(!controller.canEdit || !controller.settings.enabled)
            Label(controller.status.text, systemImage: statusSymbol)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("speaker3d-status")
            if FeatureFlags().isEnabled(.blindListening) {
                Button("Compare blind…") { controller.requestBlindComparison() }
                    .controlSize(.small)
                    .disabled(!controller.canCompareBlind)
                    .help("Listen to your own music with 3D sound on and off, without knowing which is which. Level is matched; playback must be running.")
                    .accessibilityIdentifier("speaker3d-compare-blind")
            }
            if let error = controller.lastError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .sheet(isPresented: Binding(get: { measureFlow != nil }, set: { if !$0 { measureFlow = nil } })) {
            if let measureFlow, let calibration {
                Speaker3DMeasureSheet(
                    flow: measureFlow, microphone: calibration.microphone,
                    onSaved: { reference in Task { await controller.useMeasurement(reference) } }, onClose: { self.measureFlow = nil })
            }
        }
        .background(.regularMaterial, in: .rect(cornerRadius: 22))
        .overlay {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .stroke(.quaternary, lineWidth: 0.5)
        }
    }

    private var statusSymbol: String {
        switch controller.status {
        case .off: return "circle"
        case .waitingForPlayback: return "clock"
        case .active: return "checkmark.circle"
        case .refused: return "info.circle"
        }
    }

    /// E35 S3 part 4: design from the speaker angle or from the in-ear measurement, and the button that takes one.
    private var sourceRow: some View {
        let picker = Picker("Design from", selection: Binding(
            get: { controller.settings.source }, set: { controller.setSource($0) }
        )) {
            ForEach(Speaker3DDesignSource.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented)
        .fixedSize()
        .accessibilityIdentifier("speaker3d-source")
        return VStack(alignment: .leading, spacing: 4) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { Text("Design from").frame(width: 190, alignment: .leading); picker; measureButton }
                VStack(alignment: .leading, spacing: 6) { HStack(spacing: 12) { Text("Design from"); picker }; measureButton }
                VStack(alignment: .leading, spacing: 6) { Text("Design from"); picker; measureButton }
            }
            if let note = controller.measurementNote {
                HStack(spacing: 12) {
                    Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("speaker3d-measurement-note")
                    Button("Delete measurement", role: .destructive) { controller.deleteMeasurement() }
                        .controlSize(.small)
                        .accessibilityIdentifier("speaker3d-delete-measurement")
                }
            }
        }
    }

    @ViewBuilder
    private var measureButton: some View {
        if let calibration {
            Button("Measure at my ears…") {
                measureFlow = Speaker3DMeasureLauncher.makeFlow(calibration: calibration)
            }
            .disabled(calibration.engine.selectedOutputDevice?.nominalSampleRate ?? 0 <= 0)
            .accessibilityIdentifier("speaker3d-measure")
        }
    }

    private var positionsButton: some View {
        Button("Use room positions") { controller.useRoomPositions() }
            .accessibilityIdentifier("speaker3d-use-room-positions")
    }

    @ViewBuilder
    private var positionsNote: some View {
        if let note = controller.positionsNote {
            Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func sliderRow(
        _ title: String, value: WritableKeyPath<Speaker3DSettings, Double>, range: ClosedRange<Double>, step: Double,
        unit: DesignSliderUnit, text: String, id: String, commit: @escaping (Double) -> Void
    ) -> some View {
        let slider = Slider(
            value: Binding(
                get: { shown[keyPath: value] },
                set: { newValue in
                    var next = shown
                    next[keyPath: value] = newValue
                    draft = next
                }),
            in: range, step: step,
            onEditingChanged: { editing in
                guard !editing, let pending = draft else { return }
                commit(pending[keyPath: value])
                draft = nil
            })
            .designSlider(title, value: shown[keyPath: value], unit: unit)
            .accessibilityIdentifier(id)
        let label = Text(text).monospacedDigit().frame(width: 64, alignment: .trailing)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { Text(title).frame(width: 190, alignment: .leading); slider.frame(width: 300); label }
            HStack(spacing: 12) { Text(title); slider.frame(minWidth: 120); label }
            VStack(alignment: .leading, spacing: 4) { Text(title); HStack { slider; label } }
        }
    }
}
