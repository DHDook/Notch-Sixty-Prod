import SwiftUI

/// E38 S2 (design note 7): what a moving-mic entry needs to build its controller. Both entries (the Room Correction
/// "2. Measure" card and the measurement library) show only while `e38.moving-mic-average` is on.
@MainActor
struct MovingMicCaptureLauncher {
    let engine: AudioIOEngine
    let profiles: ProductProfileController
    let calibration: RoomCorrectionCalibrationController

    static var isAvailable: Bool { FeatureFlags().isEnabled(.movingMicAverage) }

    func makeController(_ mode: MovingMicCaptureController.Mode) -> MovingMicCaptureController {
        MovingMicCaptureController(
            mode: mode,
            environment: EngineMovingMicEnvironment(engine: engine, profiles: profiles, calibration: calibration),
            monitor: MeasurementInputMonitor())
    }
}

/// Owns the controller for one presentation of the sheet. Closing the sheet stops any take and saves nothing.
struct MovingMicCaptureSheetHost: View {
    @StateObject private var controller: MovingMicCaptureController
    let library: MeasurementLibrary
    var onSaved: () -> Void = {}
    var onUseAsSource: MovingMicCaptureSheet.UseAsSource?
    @Environment(\.dismiss) private var dismiss

    init(launcher: MovingMicCaptureLauncher, mode: MovingMicCaptureController.Mode, library: MeasurementLibrary,
         onSaved: @escaping () -> Void = {}, onUseAsSource: MovingMicCaptureSheet.UseAsSource? = nil) {
        _controller = StateObject(wrappedValue: launcher.makeController(mode))
        self.library = library
        self.onSaved = onSaved
        self.onUseAsSource = onUseAsSource
    }

    var body: some View {
        MovingMicCaptureSheet(
            controller: controller, library: library, onSaved: onSaved, onUseAsSource: onUseAsSource,
            onClose: { dismiss() })
            .onDisappear { controller.cancel() }
    }
}

/// E38 S2: setup, countdown, live view and result of a moving-mic take (or a left-then-right pair).
struct MovingMicCaptureSheet: View {
    @ObservedObject var controller: MovingMicCaptureController
    let library: MeasurementLibrary
    var onSaved: () -> Void = {}
    /// E38 S3: "Use in Room Correction" for a finished pair: saves it, then makes it the correction source.
    typealias UseAsSource = @MainActor (MeasurementRecord, MeasurementRecord) throws -> Void
    var onUseAsSource: UseAsSource?
    var onClose: () -> Void = {}
    @State private var saveError: String?

    static let width: CGFloat = 560

    var body: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.l.pt) {
            Text(controller.mode == .pair ? "Moving-mic average: Left and Right" : "Moving-mic average")
                .font(DesignType.sectionTitle.font)
            switch controller.phase {
            case .setup: setup
            case .preparing(let progress): preparing(progress)
            case .capturing: capturing
            case .finishing:
                ProgressView("Fading the noise out…")
            case .betweenTakes: betweenTakes
            case .result: result
            case .failed(let message): failed(message)
            }
            if let notice = controller.notice {
                Text(notice).font(DesignType.caption.font).foregroundStyle(.secondary)
            }
        }
        .padding(DesignSpacing.xl.pt)
        .frame(width: Self.width, alignment: .topLeading)
    }

    // MARK: - Setup

    private var setup: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
            if controller.mode == .single {
                Picker("Lane", selection: $controller.lane) {
                    ForEach(controller.laneChoices, id: \.index) { Text($0.name).tag($0.index) }
                }
                .pickerStyle(.menu)
            } else {
                Text("Measures Left, then Right, from the same area. Both are saved as a pair.")
                    .font(DesignType.label.font).foregroundStyle(.secondary)
            }
            TextField("Area (for example Sofa)", text: $controller.areaLabel).textFieldStyle(.roundedBorder)
            Picker("Length", selection: $controller.captureSeconds) {
                ForEach(MovingMicTimeline.captureChoices, id: \.self) { Text("\(Int($0)) s").tag($0) }
            }
            .pickerStyle(.segmented)
            HStack {
                Text("Level")
                Slider(value: $controller.levelDB, in: MovingMicTimeline.levelRange, step: 1)
                Text("\(Int(controller.levelDB.rounded())) dBFS").monospacedDigit().frame(width: 80, alignment: .trailing)
            }
            Text("Hold the microphone pointing up at ear height. When the capture starts, move it slowly and steadily through the listening area: a sphere about 60 cm across around the seat. Keep it away from your body and do not tap it.")
                .font(DesignType.caption.font).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let refusal = controller.startRefusal {
                Text(refusal).font(DesignType.caption.font).foregroundStyle(StatusLevel.attention.color)
            }
            HStack {
                Button("Close", role: .cancel) { onClose() }
                Spacer()
                Button("Start") { controller.start() }
                    .buttonStyle(.glassProminent)
                    .disabled(controller.startRefusal != nil)
            }
        }
    }

    // MARK: - Running

    private func preparing(_ progress: Double) -> some View {
        VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
            Text(takeTitle).font(DesignType.label.font)
            ProgressView(value: progress) {
                Text(progress == 0 ? "Measuring the room's noise floor…" : "Fading the noise in…")
            }
            Text("Get in place. Start moving the microphone when the capture begins.")
                .font(DesignType.caption.font).foregroundStyle(.secondary)
            cancelRow
        }
    }

    private var capturing: some View {
        let frames = controller.timeline?.captureFrames ?? 1
        let done = controller.live?.framesDone ?? 0
        let left = controller.timeline.map { Double((frames - done) * $0.periodFrames) / $0.sampleRate } ?? 0
        return VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
            Text(takeTitle).font(DesignType.label.font)
            ProgressView(value: Double(done), total: Double(frames)) {
                Text("Capturing: keep moving slowly")
            } currentValueLabel: {
                Text("\(Int(left.rounded(.up))) s left").monospacedDigit()
            }
            HStack(spacing: DesignSpacing.l.pt) {
                Text("Accepted \(controller.live?.status.acceptedFrames ?? 0)").monospacedDigit()
                Text("Rejected \(controller.live?.status.rejectedFrames ?? 0)").monospacedDigit()
                if let spl = controller.splDB, spl.isFinite {
                    Text(String(format: "%.0f dB SPL", spl)).monospacedDigit()
                }
            }
            .font(DesignType.caption.font)
            curvePlot([controller.live?.curve].compactMap { $0 }, label: "Running average")
            cancelRow
        }
    }

    private var betweenTakes: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
            Label("Left is done.", systemImage: "checkmark.circle.fill").foregroundStyle(StatusLevel.good.color)
            Text(MovingMicCaptureController.betweenTakesPrompt).font(DesignType.label.font)
            HStack {
                Button("Cancel", role: .cancel) { controller.cancel() }
                Spacer()
                Button("Continue") { controller.continuePair() }.buttonStyle(.glassProminent)
            }
        }
    }

    // MARK: - Result

    private var result: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
            curvePlot(controller.takes.map {
                RoomCorrectionFrequencyResponse(
                    frequenciesHz: $0.result.frequenciesHz,
                    magnitudeDB: MeasurementComparison.smooth(
                        RoomCorrectionFrequencyResponse(frequenciesHz: $0.result.frequenciesHz,
                                                        magnitudeDB: $0.result.magnitudeDB, phaseRadians: nil), .octave6),
                    phaseRadians: nil)
            }, label: "Average (1/6 octave)")
            ForEach(Array(controller.takes.enumerated()), id: \.offset) { _, take in
                Text(String(format: "%@: %d periods accepted, %d rejected, usable %.0f Hz to %.1f kHz",
                            take.laneName, take.result.status.acceptedFrames, take.result.status.rejectedFrames,
                            take.result.status.usableLowHz, take.result.status.usableHighHz / 1000))
                    .font(DesignType.caption.font).monospacedDigit()
            }
            Text("Magnitude only: no phase or timing. Use sweeps for alignment and decay views.")
                .font(DesignType.caption.font).foregroundStyle(.secondary)
            if let saveError { Text(saveError).font(DesignType.caption.font).foregroundStyle(StatusLevel.attention.color) }
            HStack {
                Button("Retake") { saveError = nil; controller.retake() }
                Spacer()
                if let onUseAsSource, controller.takes.count == 2 {
                    Button("Save and Use in Room Correction") {
                        do {
                            let saved = try controller.save(to: library)
                            onSaved()
                            if let pair = RoomCorrectionMagnitudeSource.pairs(in: saved).first {
                                try onUseAsSource(pair.left, pair.right)
                            }
                            onClose()
                        } catch {
                            saveError = error.localizedDescription
                        }
                    }
                }
                Button("Save") {
                    do {
                        try controller.save(to: library)
                        onSaved()
                        onClose()
                    } catch {
                        saveError = error.localizedDescription
                    }
                }
                .buttonStyle(.glassProminent)
            }
        }
    }

    private func failed(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
            Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(StatusLevel.attention.color)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Close", role: .cancel) { onClose() }
                Spacer()
                Button("Retake") { controller.retake() }.buttonStyle(.glassProminent)
            }
        }
    }

    // MARK: - Parts

    private var takeTitle: String {
        guard let lane = controller.activeLane else { return "" }
        return "Measuring \(controller.laneName(lane))"
    }

    private var cancelRow: some View {
        HStack {
            Spacer()
            Button("Cancel", role: .cancel) { controller.cancel() }
        }
    }

    private func curvePlot(_ curves: [RoomCorrectionFrequencyResponse], label: String) -> some View {
        let all = curves.flatMap(\.magnitudeDB).filter(\.isFinite)
        let top = ((all.max() ?? 0) / 5).rounded(.up) * 5 + 5
        let colours: [Color] = [.blue, .orange]
        return Canvas { context, size in
            for (index, curve) in curves.enumerated() {
                let points = MeasurementPlotLayout.points(curve, size: size, minDB: top - 40, maxDB: top)
                guard let first = points.first else { continue }
                var path = Path()
                path.move(to: first)
                points.dropFirst().forEach { path.addLine(to: $0) }
                context.stroke(path, with: .color(colours[index % colours.count]), lineWidth: 1.5)
            }
        }
        .frame(height: 160)
        .background(Color.black.opacity(0.06), in: RoundedRectangle(cornerRadius: DesignRadius.small.pt))
        .accessibilityLabel("\(label), \(curves.count) curves")
    }
}
