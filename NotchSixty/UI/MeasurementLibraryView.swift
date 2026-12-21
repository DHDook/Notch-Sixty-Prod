import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// E11 S5: Library tab. Saves captures, groups and annotates them, overlays up to eight curves,
/// and shows the difference of each overlay against one reference (A/B).
@MainActor
final class MeasurementLibraryModel: ObservableObject {
    @Published private(set) var records: [MeasurementRecord] = []
    @Published private(set) var loadErrors: [String] = []
    @Published var overlays = MeasurementOverlaySet()
    @Published var smoothing: MeasurementSmoothing = .octave3
    @Published var message: String?

    let library: MeasurementLibrary

    init(library: MeasurementLibrary = MeasurementLibrary(root: MeasurementLibrary.defaultRoot())) {
        self.library = library
    }

    func reload() {
        do {
            let contents = try library.load()
            records = contents.records
            loadErrors = contents.errors
        } catch {
            records = []
            loadErrors = [error.localizedDescription]
        }
    }

    func save(capture: SpeakerMeasurementLabCapture, name: String, group: String) {
        let record = MeasurementRecord(
            name: name, group: group, createdAt: capture.capturedAt, sampleRate: capture.sampleRate,
            channel: capture.source.displayName, microphone: capture.microphone.deviceUID,
            quality: capture.quality, response: capture.transferFunction)
        perform { _ = try library.save(record, impulseResponse: capture.impulseResponse) }
    }

    /// Saves an Analysis source with its raw capture and sweep settings, so distortion works on the record later.
    func save(source: MeasurementAnalysisSource, name: String, group: String) {
        var record = MeasurementRecord(
            name: name, group: group, createdAt: Date(), sampleRate: source.sampleRate, channel: source.title)
        record.sweep = source.sweep
        record.quality.directArrivalSeconds = source.arrivalSeconds
        perform {
            _ = try library.save(
                record, impulseResponse: source.impulseResponse,
                rawCapture: source.rawCapture.isEmpty ? nil : source.rawCapture)
        }
    }

    func rename(_ id: UUID, to name: String) { perform { try library.updateMetadata(id: id) { $0.name = name } } }
    func setNotes(_ id: UUID, _ notes: String) { perform { try library.updateMetadata(id: id) { $0.notes = notes } } }
    func setGroup(_ id: UUID, _ group: String) { perform { try library.updateMetadata(id: id) { $0.group = group } } }

    func delete(_ id: UUID) {
        overlays.remove(id)
        perform { try library.delete(id: id) }
    }

    func toggleOverlay(_ id: UUID) {
        if overlays.overlayIDs.contains(id) { overlays.remove(id) } else {
            do { try overlays.add(id) } catch { message = error.localizedDescription }
        }
    }

    func differenceCurves() -> [(id: UUID, curve: RoomCorrectionFrequencyResponse)] {
        guard let referenceID = overlays.referenceID,
              let reference = records.first(where: { $0.id == referenceID })?.response else { return [] }
        return overlays.overlayIDs.compactMap { id in
            guard id != referenceID, let response = records.first(where: { $0.id == id })?.response else { return nil }
            return (id, MeasurementComparison.difference(response, reference: reference, smoothing: smoothing))
        }
    }

    /// E38 S3: sets a moving-mic pair as the Room Correction magnitude source.
    func useMovingMicPair(left: MeasurementRecord, right: MeasurementRecord, projects: RoomCorrectionProjectController) {
        perform {
            try projects.useMovingMicPair(left: left, right: right)
            message = "The Room Correction project now uses \(RoomCorrectionMagnitudeSource.displayName.lowercased()) \(left.name.replacingOccurrences(of: " · Left", with: ""))."
        }
    }

    func useInRoomCorrection(
        left: UUID, right: UUID, projects: RoomCorrectionProjectController
    ) {
        perform {
            guard let l = records.first(where: { $0.id == left }), let r = records.first(where: { $0.id == right }) else {
                throw MeasurementLibraryError.notFound(left)
            }
            let analysis = try library.roomCorrectionAnalysis(left: l, right: r)
            try projects.retainMeasurement(
                analysis, sweep: l.sweep ?? RoomCorrectionSweepSettings(sampleRate: l.sampleRate),
                microphone: RoomCorrectionMicrophone(stableID: l.microphone, displayName: l.microphone ?? "Library measurement"),
                name: l.seat ?? l.name)
            message = "Copied \(l.name) and \(r.name) into the Room Correction project."
        }
    }

    /// E11 S6: imports REW text, FRD, ZMA or WAV impulse responses chosen by the user.
    func importFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.plainText, .wav, UTType(filenameExtension: "frd"), UTType(filenameExtension: "zma")].compactMap { $0 }
        guard panel.runModal() == .OK else { return }
        perform {
            var notes: [String] = []
            for url in panel.urls {
                let data = try Data(contentsOf: url)
                let name = url.deletingPathExtension().lastPathComponent
                switch url.pathExtension.lowercased() {
                case "wav": _ = try library.importImpulseWAV(data, name: name)
                case "frd", "zma":
                    let result = try importCurveAskingForRate(data, format: url.pathExtension.lowercased() == "zma" ? .zma : .frd, name: name)
                    notes += result.issues.map { "\(name) \($0.description)" }
                default:
                    let result = try importCurveAskingForRate(data, format: .rew, name: name)
                    notes += result.issues.map { "\(name) \($0.description)" }
                }
            }
            message = notes.isEmpty ? "Imported \(panel.urls.count) file(s)." : notes.prefix(5).joined(separator: "\n")
        }
    }

    /// E17 S5 (G23): a text curve carries no sample rate, so when the file does not declare one the user picks it.
    private func importCurveAskingForRate(_ data: Data, format: MeasurementTextFormat, name: String) throws
        -> (record: MeasurementRecord, issues: [MeasurementParseIssue]) {
        do { return try library.importCurve(data, format: format, name: name) }
        catch MeasurementLibraryError.needsSampleRate {
            let alert = NSAlert()
            alert.messageText = "Sample rate for \(name)"
            alert.informativeText = "This file does not state the rate it was measured at. Choose it so overlays and A/B line up."
            let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 160, height: 26))
            let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
            for rate in rates { popup.addItem(withTitle: String(format: "%g kHz", rate / 1000)) }
            popup.selectItem(at: 1)
            alert.accessoryView = popup
            alert.addButton(withTitle: "Import")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { throw CancellationError() }
            return try library.importCurve(data, format: format, name: name, sampleRate: rates[popup.indexOfSelectedItem])
        }
    }

    func export(_ id: UUID, kind: String) {
        let panel = NSSavePanel()
        let base = records.first(where: { $0.id == id })?.name ?? "measurement"
        let data: () throws -> Data
        switch kind {
        case "frd": panel.nameFieldStringValue = base + ".frd"; data = { try self.library.exportCurve(id: id, format: .frd) }
        case "zma": panel.nameFieldStringValue = base + ".zma"; data = { try self.library.exportCurve(id: id, format: .zma) }
        case "wav": panel.nameFieldStringValue = base + ".wav"; data = { try self.library.exportImpulseWAV(id: id) }
        case "raw": panel.nameFieldStringValue = base + "-raw.wav"; data = { try self.library.exportRawWAV(id: id) }
        default: panel.nameFieldStringValue = base + ".txt"; data = { try self.library.exportCurve(id: id, format: .rew) }
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        perform { try data().write(to: url, options: .atomic); message = "Exported \(url.lastPathComponent)." }
    }

    private func perform(_ work: () throws -> Void) {
        do { try work() }
        catch is CancellationError { message = "Import canceled." }
        catch { message = error.localizedDescription }
        reload()
    }
}

enum MeasurementPlotLayout {
    /// Log-frequency x (20 Hz to 20 kHz) and dB y across `size`, auto-ranged to `rangeDB`.
    static func points(_ curve: RoomCorrectionFrequencyResponse, size: CGSize, minDB: Double, maxDB: Double) -> [CGPoint] {
        let lo = log10(20.0), hi = log10(20_000.0)
        return zip(curve.frequenciesHz, curve.magnitudeDB).compactMap { f, db in
            guard f >= 20, f <= 20_000, db.isFinite, maxDB > minDB else { return nil }
            let x = size.width * CGFloat((log10(f) - lo) / (hi - lo))
            let y = size.height * CGFloat(1 - (min(maxDB, max(minDB, db)) - minDB) / (maxDB - minDB))
            return CGPoint(x: x, y: y)
        }
    }
}

struct MeasurementLibraryView: View {
    @ObservedObject var model: MeasurementLibraryModel
    let latestCapture: SpeakerMeasurementLabCapture?
    var projects: RoomCorrectionProjectController?
    /// E11 S10: current EQ bands and output rate, for the "predicted with current EQ" overlay.
    var equalizerBands: [EQBand] = []
    var outputSampleRate: Double = 48_000
    /// E38 S2: the moving-mic entry (single lane); nil hides it.
    var movingMic: MovingMicCaptureLauncher?
    /// E38 S38: the "Measure with music" entry; nil hides it.
    var musicTake: MusicTakeLauncher?
    @State private var showsPredicted = false
    @State private var showsMovingMic = false
    @State private var showsMusicTake = false

    /// E38 S2: the moving-mic entry shows only with a launcher and the `e38.moving-mic-average` flag on.
    var showsMovingMicEntry: Bool { movingMic != nil && MovingMicCaptureLauncher.isAvailable }

    /// E38 S38: the music-take entry shows only with a launcher and the `e38.measure-with-music` flag on.
    var showsMusicTakeEntry: Bool { musicTake != nil && MusicTakeLauncher.isAvailable }

    @State private var newName = ""
    @State private var newGroup = ""
    @State private var leftID: UUID?
    @State private var rightID: UUID?
    @State private var movingMicPairID: UUID?

    private static let palette: [Color] = [.blue, .orange, .green, .pink, .purple, .teal, .yellow, .red]

    var body: some View {
        GroupBox("Measurement library") {
            VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
                saveRow
                Button("Import REW, FRD, ZMA or WAV...") { model.importFiles() }
                if showsMovingMicEntry {
                    Button("Measure a moving-mic average...") { showsMovingMic = true }
                }
                if showsMusicTakeEntry {
                    Button("Measure with music...") { showsMusicTake = true }
                }
                Toggle("Show predicted response with current EQ", isOn: $showsPredicted)
                plot(title: showsPredicted ? "Overlays (predicted with current EQ)" : "Overlays",
                     curves: showsPredicted ? predictedCurves : overlayCurves, minDB: -30, maxDB: 30, relative: true,
                     shading: overlayShading)
                if model.overlays.referenceID != nil {
                    Picker("Smoothing", selection: $model.smoothing) {
                        ForEach(MeasurementSmoothing.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.menu)
                    plot(title: "Difference from reference (dB)", curves: differenceCurves, minDB: -12, maxDB: 12, relative: false)
                }
                ForEach(model.records) { record in row(record) }
                if model.records.isEmpty { Text("No saved measurements yet.").foregroundStyle(.secondary) }
                if projects != nil { roomCorrectionRow }
                if projects != nil, MovingMicCaptureLauncher.isAvailable, !movingMicPairs.isEmpty { movingMicSourceRow }
                ForEach(model.loadErrors, id: \.self) { Text("Skipped: \($0)").font(DesignType.caption.font).foregroundStyle(StatusLevel.attention.color) }
                if let message = model.message { Text(message).font(DesignType.caption.font).foregroundStyle(.secondary) }
            }
        }
        .onAppear { model.reload() }
        .sheet(isPresented: $showsMusicTake) {
            if let musicTake {
                MusicTakeSheetHost(launcher: musicTake, library: model.library) { model.reload() }
            }
        }
        .sheet(isPresented: $showsMovingMic) {
            if let movingMic {
                MovingMicCaptureSheetHost(launcher: movingMic, mode: .single, library: model.library) { model.reload() }
            }
        }
    }

    private var saveRow: some View {
        HStack {
            TextField("Name", text: $newName).textFieldStyle(.roundedBorder)
            TextField("Group", text: $newGroup).textFieldStyle(.roundedBorder)
            Button("Save latest capture") {
                if let latestCapture {
                    model.save(capture: latestCapture, name: newName, group: newGroup)
                    newName = ""
                }
            }
            .disabled(latestCapture == nil || newName.trimmingCharacters(in: .whitespaces).isEmpty)
        }
    }

    private var overlayCurves: [(id: UUID, curve: RoomCorrectionFrequencyResponse)] {
        model.overlays.overlayIDs.compactMap { id in
            model.records.first(where: { $0.id == id })?.response.map { (id, $0) }
        }
    }

    private var predictedCurves: [(id: UUID, curve: RoomCorrectionFrequencyResponse)] {
        let program = ProductionEQResponseMath.compile(bands: equalizerBands, sampleRate: outputSampleRate)
        return overlayCurves.map {
            ($0.id, MeasurementOverlays.predicted(measurement: $0.curve, program: program, sampleRate: outputSampleRate))
        }
    }

    private var differenceCurves: [(id: UUID, curve: RoomCorrectionFrequencyResponse)] { model.differenceCurves() }

    private func colour(_ id: UUID) -> Color {
        Self.palette[(model.overlays.overlayIDs.firstIndex(of: id) ?? 0) % Self.palette.count]
    }

    /// E38 S39: the ranges a music measurement in the overlay cannot be trusted at, drawn in its own colour behind the curves.
    private var overlayShading: [MeasurementOverlayShading.Band] {
        MeasurementOverlayShading.bands(records: model.records, overlayIDs: model.overlays.overlayIDs)
    }

    private func plot(
        title: String, curves: [(id: UUID, curve: RoomCorrectionFrequencyResponse)], minDB: Double, maxDB: Double, relative: Bool,
        shading: [MeasurementOverlayShading.Band] = []
    ) -> some View {
        VStack(alignment: .leading) {
            Text(title).font(DesignType.sectionTitle.font)
            Canvas { context, size in
                for band in shading {
                    MeasurementOverlayShading.fill(band.ranges, in: &context, size: size, color: colour(band.id).opacity(0.12))
                }
                var shift = 0.0
                for entry in curves {
                    if relative, let mid = entry.curve.magnitudeDB.sorted().dropFirst(entry.curve.magnitudeDB.count / 2).first {
                        shift = mid
                    }
                    let shifted = RoomCorrectionFrequencyResponse(
                        frequenciesHz: entry.curve.frequenciesHz, magnitudeDB: entry.curve.magnitudeDB.map { $0 - shift }, phaseRadians: nil)
                    let pts = MeasurementPlotLayout.points(shifted, size: size, minDB: minDB, maxDB: maxDB)
                    guard let first = pts.first else { continue }
                    var path = Path()
                    path.move(to: first)
                    pts.dropFirst().forEach { path.addLine(to: $0) }
                    context.stroke(path, with: .color(colour(entry.id)), lineWidth: 1.5)
                }
            }
            .frame(height: 160)
            .background(Color.black.opacity(0.06), in: RoundedRectangle(cornerRadius: DesignRadius.small.pt))
            .accessibilityLabel("\(title), \(curves.count) curves")
        }
    }

    private func row(_ record: MeasurementRecord) -> some View {
        let isOverlay = model.overlays.overlayIDs.contains(record.id)
        return VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
            HStack {
                Toggle(isOn: Binding(get: { isOverlay }, set: { _ in model.toggleOverlay(record.id) })) {
                    Text(record.name).bold()
                }
                .disabled(record.response == nil)
                if isOverlay { Circle().fill(colour(record.id)).frame(width: 10, height: 10) }
                if record.isMagnitudeOnly && record.resolvedMethod == .movingMicrophone {
                    Text("Magnitude only")
                        .font(DesignType.caption.font)
                        .padding(.horizontal, 6)
                        .background(Color.secondary.opacity(0.15), in: Capsule())
                        .help(MeasurementRecord.magnitudeOnlyRefusal)
                }
                Spacer()
                Text(record.group.isEmpty ? "Ungrouped" : record.group).font(DesignType.caption.font).foregroundStyle(.secondary)
                Text(String(format: "%.1f kHz", record.sampleRate / 1000)).font(DesignType.caption.font).foregroundStyle(.secondary)
                Button(model.overlays.referenceID == record.id ? "Clear reference" : "Use as reference") {
                    model.overlays.setReference(model.overlays.referenceID == record.id ? nil : record.id)
                    if model.overlays.referenceID == record.id { try? model.overlays.add(record.id) }
                }
                .disabled(record.response == nil)
                Menu("Export") {
                    Button("REW text") { model.export(record.id, kind: "rew") }.disabled(record.response == nil)
                    Button("FRD") { model.export(record.id, kind: "frd") }.disabled(record.response == nil)
                    Button("ZMA") { model.export(record.id, kind: "zma") }.disabled(record.response == nil)
                    Button("Impulse response WAV") { model.export(record.id, kind: "wav") }.disabled(!record.hasImpulseResponse)
                    Button("Raw capture WAV") { model.export(record.id, kind: "raw") }.disabled(!record.hasRawCapture)
                }
                Button("Delete", role: .destructive) { model.delete(record.id) }
            }
            TextField("Notes", text: Binding(get: { record.notes }, set: { model.setNotes(record.id, $0) }))
                .textFieldStyle(.roundedBorder).font(DesignType.caption.font)
        }
    }

    private var sweepRecords: [MeasurementRecord] { model.records.filter { $0.hasImpulseResponse && !$0.isMagnitudeOnly } }

    /// E38 S39 (Q49): a music measurement that does not cover the correction band is listed with a mark, and choosing it shows why.
    private func pickerName(_ record: MeasurementRecord) -> String {
        MusicTakeCoverage.refusal(for: record) == nil ? record.name : record.name + " (not enough coverage)"
    }

    /// The named refusal for the chosen Left or Right record, or nil.
    private var pickerRefusal: String? {
        [leftID, rightID].compactMap { id in id.flatMap { id in model.records.first { $0.id == id } } }
            .compactMap(MusicTakeCoverage.refusal(for:)).first
    }

    private var roomCorrectionRow: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
            roomCorrectionPickers
            if let pickerRefusal {
                Label(pickerRefusal, systemImage: "exclamationmark.triangle.fill")
                    .font(DesignType.caption.font)
                    .foregroundStyle(StatusLevel.attention.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var roomCorrectionPickers: some View {
        HStack {
            // E38 S2: a magnitude-only record cannot feed the sweep-based correction (S3: moving-mic pairs use the row below).
            Picker("Left", selection: $leftID) { Text("None").tag(UUID?.none); ForEach(sweepRecords) { Text(pickerName($0)).tag(UUID?.some($0.id)) } }
            Picker("Right", selection: $rightID) { Text("None").tag(UUID?.none); ForEach(sweepRecords) { Text(pickerName($0)).tag(UUID?.some($0.id)) } }
            Button("Use in Room Correction") {
                if let leftID, let rightID, let projects { model.useInRoomCorrection(left: leftID, right: rightID, projects: projects) }
            }
            .disabled(leftID == nil || rightID == nil || projects == nil)
        }
    }

    /// E38 S3: a saved moving-mic Left and Right pair becomes the Room Correction magnitude source.
    private var movingMicPairs: [(left: MeasurementRecord, right: MeasurementRecord)] {
        RoomCorrectionMagnitudeSource.pairs(in: model.records)
    }

    private var movingMicSourceRow: some View {
        HStack {
            Picker("Moving-mic pair", selection: $movingMicPairID) {
                Text("None").tag(UUID?.none)
                ForEach(movingMicPairs, id: \.left.id) { pair in
                    Text(pair.left.name.replacingOccurrences(of: " · Left", with: "")).tag(UUID?.some(pair.left.id))
                }
            }
            Button("Use in Room Correction") {
                if let projects, let pair = movingMicPairs.first(where: { $0.left.id == movingMicPairID }) {
                    model.useMovingMicPair(left: pair.left, right: pair.right, projects: projects)
                }
            }
            .disabled(movingMicPairID == nil || projects == nil)
        }
    }
}
