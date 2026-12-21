import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// E38 S38 (design note I16): what the library's "Measure with music..." entry needs to build its controller. The entry shows
/// only while `e38.measure-with-music` is on and a campaign controller (the room sweep's transport) is available.
@MainActor
struct MusicTakeLauncher {
    let engine: AudioIOEngine
    let profiles: ProductProfileController
    let calibration: RoomCorrectionCalibrationController
    let campaign: MultichannelCalibrationController

    static var isAvailable: Bool { FeatureFlags().isEnabled(.measureWithMusic) }

    func makeController() -> MusicTakeController {
        MusicTakeController(
            environment: EngineMusicTakeEnvironment(
                engine: engine, profiles: profiles, calibration: calibration, campaign: campaign))
    }
}

/// Owns the controller for one presentation of the sheet. Closing the sheet cancels any take and saves nothing.
struct MusicTakeSheetHost: View {
    @StateObject private var controller: MusicTakeController
    let library: MeasurementLibrary
    var onSaved: () -> Void = {}
    @Environment(\.dismiss) private var dismiss

    init(launcher: MusicTakeLauncher, library: MeasurementLibrary, onSaved: @escaping () -> Void = {}) {
        _controller = StateObject(wrappedValue: launcher.makeController())
        self.library = library
        self.onSaved = onSaved
    }

    var body: some View {
        MusicTakeSheet(controller: controller, library: library, onSaved: onSaved, onClose: { dismiss() })
            .onDisappear { controller.cancel() }
    }
}

/// Where the music take is not trustworthy, as ranges inside a plot's span (the complement of the confident ranges).
enum MusicTakeShading {
    static func lowConfidenceRanges(_ confident: [MusicTakeConfidence.MusicTakeRange], low: Double, high: Double)
        -> [MusicTakeConfidence.MusicTakeRange] {
        var out: [MusicTakeConfidence.MusicTakeRange] = []
        var cursor = low
        for range in confident.sorted(by: { $0.lowHz < $1.lowHz }) {
            if range.lowHz > cursor { out.append(.init(lowHz: cursor, highHz: min(range.lowHz, high))) }
            cursor = max(cursor, range.highHz)
            if cursor >= high { break }
        }
        if cursor < high { out.append(.init(lowHz: cursor, highHz: high)) }
        return out
    }
}

/// Setup, progress and result of one music take.
struct MusicTakeSheet: View {
    @ObservedObject var controller: MusicTakeController
    let library: MeasurementLibrary
    var onSaved: () -> Void = {}
    var onClose: () -> Void = {}
    @State private var saveError: String?
    @State private var saved = false

    static let width: CGFloat = 560

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DesignSpacing.l.pt) {
                Text("Measure with music").font(DesignType.sectionTitle.font)
                switch controller.phase {
                case .setup: setup
                case .preparing: ProgressView("Preparing the track…")
                case .playing(let progress): playing(progress)
                case .analysing: ProgressView("Analysing the take…")
                case .result: result
                case .failed(let message): failed(message)
                }
                if let notice = controller.notice {
                    Text(notice).font(DesignType.caption.font).foregroundStyle(.secondary)
                }
            }
            .padding(DesignSpacing.xl.pt)
        }
        .frame(width: Self.width)
        .frame(minHeight: 320, maxHeight: 640)
        .task(id: isPlaying) {
            while !Task.isCancelled, isPlaying {
                await controller.poll()
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    private var isPlaying: Bool {
        if case .playing = controller.phase { return true }
        return false
    }

    // MARK: - Setup

    private var setup: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
            Picker("Speaker", selection: $controller.lane) {
                ForEach(controller.laneChoices, id: \.index) { Text($0.name).tag($0.index) }
            }
            .pickerStyle(.menu)
            Picker("Source", selection: sourceKind) {
                Text("Pink noise").tag(false)
                Text("Music file").tag(true)
            }
            .pickerStyle(.segmented)
            if case .file(let url) = controller.settings.source {
                HStack {
                    Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Choose file...") { chooseFile() }
                }
                HStack {
                    Text("Start at")
                    TextField("Seconds", value: $controller.settings.startSeconds, format: .number).frame(width: 70)
                    Text("s")
                }
            }
            HStack {
                Text("Length")
                Slider(
                    value: $controller.settings.durationSeconds,
                    in: MusicTakeSettings.minimumSeconds...MusicTakeSettings.maximumSeconds, step: 5)
                Text("\(Int(controller.settings.durationSeconds)) s").monospacedDigit().frame(width: 50, alignment: .trailing)
            }
            Text("Plays through the speaker you chose, with room correction and EQ bypassed, at the same level as a room sweep. Keep the room quiet for the first 3 seconds, which measure the room's noise.")
                .font(DesignType.caption.font).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let refusal = controller.startRefusal {
                Text(refusal).font(DesignType.caption.font).foregroundStyle(StatusLevel.attention.color)
            }
            HStack {
                Button("Close", role: .cancel) { onClose() }
                Spacer()
                Button("Start") { Task { await controller.start() } }
                    .buttonStyle(.glassProminent)
                    .disabled(controller.startRefusal != nil)
            }
        }
    }

    private var sourceKind: Binding<Bool> {
        Binding(
            get: { if case .file = controller.settings.source { return true } else { return false } },
            set: { wantsFile in
                if wantsFile {
                    chooseFile()
                } else {
                    controller.settings.source = .pink
                }
            })
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.allowsMultipleSelection = false
        panel.message = "Choose a music file to play through the speaker."
        if panel.runModal() == .OK, let url = panel.url { controller.settings.source = .file(url) }
    }

    // MARK: - Running

    private func playing(_ progress: Double) -> some View {
        VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
            ProgressView(value: progress) { Text(progress < 0.1 ? "Measuring the room's noise, then playing…" : "Playing and capturing…") }
            HStack { Spacer(); Button("Cancel", role: .cancel) { controller.cancel() } }
        }
    }

    // MARK: - Result

    private var result: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
            if let analysis = controller.analysis {
                plot(analysis)
                Text(rangesText(analysis.confidence))
                    .font(DesignType.caption.font).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(controller.warnings, id: \.self) {
                    Text($0).font(DesignType.caption.font).foregroundStyle(StatusLevel.attention.color)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let saveError { Text(saveError).font(DesignType.caption.font).foregroundStyle(StatusLevel.attention.color) }
            HStack {
                Button("Retake") { controller.retake() }
                Spacer()
                Button("Close", role: .cancel) { onClose() }
                Button(saved ? "Saved" : "Save to library") { save() }
                    .buttonStyle(.glassProminent)
                    .disabled(saved)
            }
        }
    }

    private func plot(_ analysis: MusicTakeAnalysis) -> some View {
        let curve = RoomCorrectionFrequencyResponse(
            frequenciesHz: analysis.frequenciesHz, magnitudeDB: analysis.magnitudeDB, phaseRadians: nil)
        let shaded = MusicTakeShading.lowConfidenceRanges(analysis.confidence.confidentRanges, low: 20, high: 20_000)
        let reference = analysis.magnitudeDB.sorted()[analysis.magnitudeDB.count / 2]
        return Canvas { context, size in
            let lo = log10(20.0), hi = log10(20_000.0)
            for range in shaded {
                let x0 = size.width * CGFloat((log10(max(20, range.lowHz)) - lo) / (hi - lo))
                let x1 = size.width * CGFloat((log10(min(20_000, range.highHz)) - lo) / (hi - lo))
                context.fill(Path(CGRect(x: x0, y: 0, width: max(0, x1 - x0), height: size.height)), with: .color(.gray.opacity(0.25)))
            }
            let shifted = RoomCorrectionFrequencyResponse(
                frequenciesHz: curve.frequenciesHz, magnitudeDB: curve.magnitudeDB.map { $0 - reference }, phaseRadians: nil)
            let points = MeasurementPlotLayout.points(shifted, size: size, minDB: -30, maxDB: 30)
            guard let first = points.first else { return }
            var path = Path()
            path.move(to: first)
            points.dropFirst().forEach { path.addLine(to: $0) }
            context.stroke(path, with: .color(.blue), lineWidth: 1.5)
        }
        .frame(height: 180)
        .background(Color.black.opacity(0.06), in: RoundedRectangle(cornerRadius: DesignRadius.small.pt))
        .accessibilityLabel("Music measurement response; shaded where it is not trustworthy")
    }

    private func rangesText(_ confidence: MusicTakeConfidence) -> String {
        guard !confidence.confidentRanges.isEmpty else { return "No frequency range was trustworthy." }
        let text = confidence.confidentRanges.map { "\(Self.hz($0.lowHz)) to \(Self.hz($0.highHz))" }.joined(separator: ", ")
        return "Trustworthy where unshaded: \(text). The music did not excite, or the room drowned out, the shaded ranges."
    }

    private static func hz(_ value: Double) -> String {
        value >= 1000 ? String(format: "%.1f kHz", value / 1000) : "\(Int(value.rounded())) Hz"
    }

    private func save() {
        do {
            _ = try controller.save(to: library)
            saved = true
            saveError = nil
            onSaved()
        } catch {
            saveError = (error as? LocalizedError)?.errorDescription ?? "\(error)"
        }
    }

    private func failed(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
            Text(message).foregroundStyle(StatusLevel.attention.color).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Close", role: .cancel) { onClose() }
                Spacer()
                Button("Try again") { controller.retake() }
            }
        }
    }
}
