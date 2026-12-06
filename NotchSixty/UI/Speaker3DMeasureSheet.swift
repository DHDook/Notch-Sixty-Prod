import SwiftUI

/// E35 S3 part 4 (G5, `e35.speaker-3d`): the guided in-ear measurement that "3D sound from two speakers" designs from.
/// Opened from the Speakers-page card. Two passes (left speaker, then right), each with both ear microphones recording.
struct Speaker3DMeasureSheet: View {
    @ObservedObject var flow: Speaker3DMeasureFlow
    @ObservedObject var microphone: RoomCorrectionCalibrationController
    let onSaved: (Speaker3DMeasurementReference) -> Void
    let onClose: () -> Void

    private var channelOptions: [MeasurementSeat] {
        microphone.inputDevices.flatMap { device in
            (0..<max(device.inputChannelCount ?? 2, 1)).map { MeasurementSeat(device: device, channelIndex: $0) }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.l.pt) {
            HStack {
                Text("Measure at your ears").font(DesignType.sectionTitle.font.bold())
                Spacer()
                Text(flow.step.title).foregroundStyle(.secondary)
            }
            content
            if let problem = flow.problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .font(DesignType.label.font).foregroundStyle(StatusLevel.problem.color).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("speaker3d-measure-problem")
            }
            footer
        }
        .padding(DesignSpacing.xl.pt)
        .frame(minWidth: 520, minHeight: 360)
        .onAppear { microphone.prepareForUse() }
    }

    @ViewBuilder private var content: some View {
        switch flow.step {
        case .microphones: microphonesStep
        case .capture: captureStep
        case .review: reviewStep
        case .saved:
            Label("Saved. 3D sound now designs from your in-ear measurement.", systemImage: "checkmark.circle.fill")
        }
    }

    private var microphonesStep: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
            Text("Put a small in-ear microphone in each ear, both on one audio interface. The measurement plays a short sweep from each front speaker.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if microphone.permissionStatus != .authorized {
                Button("Allow microphone access") {
                    Task { await microphone.requestMicrophonePermission(); microphone.prepareForUse() }
                }
            } else if channelOptions.isEmpty {
                Text("No input devices found.").foregroundStyle(.secondary)
            } else {
                earPicker("Left ear", selection: $flow.leftEar)
                earPicker("Right ear", selection: $flow.rightEar)
                if let blocker = flow.blocker {
                    Text(blocker).font(DesignType.caption.font).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func earPicker(_ title: String, selection: Binding<MeasurementSeat?>) -> some View {
        Picker(title, selection: Binding<String?>(
            get: { selection.wrappedValue?.id },
            set: { id in selection.wrappedValue = channelOptions.first { $0.id == id } }
        )) {
            Text("Choose…").tag(String?.none)
            ForEach(channelOptions) { seat in Text(seat.name).tag(String?.some(seat.id)) }
        }
    }

    private var captureStep: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
            ProgressView(value: flow.progress)
            Text(flow.prompt).fixedSize(horizontal: false, vertical: true)
            if let quality = flow.lastQuality {
                Text("Last pass: \(quality.snrDB.isFinite ? "\(Int(quality.snrDB.rounded())) dB" : "clean") signal-to-noise, \(quality.clippedSamples) clipped samples")
                    .font(DesignType.caption.font.monospacedDigit()).foregroundStyle(.secondary)
                if let warning = quality.dropoutWarning {
                    Label(warning, systemImage: "exclamationmark.triangle")
                        .font(DesignType.caption.font).foregroundStyle(.orange)
                }
            }
            MeasurementDropoutNote(watcher: microphone.dropoutWatcher)
            if flow.isCapturing { ProgressView("Capturing…") }
        }
    }

    @ViewBuilder private var reviewStep: some View {
        if let result = flow.result {
            VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
                Text(String(format: "Predicted separation at your ears: %.1f dB (200 Hz to 8 kHz).", result.design.predictedSeparationDB))
                    .accessibilityIdentifier("speaker3d-measure-separation")
                Text(String(format: "Headroom needed: %.1f dB. Measured at %@ kHz.", result.design.headroomDB,
                            Speaker3DStatus.kilohertz(result.measurement.sampleRate)))
                    .font(DesignType.caption.font).foregroundStyle(.secondary)
                if result.measurement.passOffsetFrames != 0 {
                    Text("The output latency changed by \(result.measurement.passOffsetFrames) samples between the passes; the timing chirp corrected it.")
                        .font(DesignType.caption.font).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var footer: some View {
        HStack {
            Button("Cancel") { flow.cancel(); onClose() }
            Spacer()
            switch flow.step {
            case .microphones:
                Button("Next") { flow.advance() }.disabled(flow.blocker != nil).keyboardShortcut(.defaultAction)
            case .capture:
                Button("Back") { flow.back() }.disabled(flow.isCapturing)
                Button(flow.problem == nil ? "Capture" : "Capture again") { flow.startCapture() }
                    .disabled(flow.isCapturing).keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("speaker3d-measure-capture")
            case .review:
                Button("Save and use") {
                    if let reference = flow.save() { onSaved(reference) }
                }
                .disabled(flow.blocker != nil).keyboardShortcut(.defaultAction)
            case .saved:
                Button("Done") { onClose() }.keyboardShortcut(.defaultAction)
            }
        }
    }
}

/// The calibration controller the Speakers-page 3D sound card measures through; nil hides "Measure at my ears".
private struct Speaker3DCalibrationKey: EnvironmentKey {
    static var defaultValue: MultichannelCalibrationController? { nil }
}

extension EnvironmentValues {
    var speaker3DCalibration: MultichannelCalibrationController? {
        get { self[Speaker3DCalibrationKey.self] }
        set { self[Speaker3DCalibrationKey.self] = newValue }
    }
}
