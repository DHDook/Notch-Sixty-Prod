import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct ProductionRoomCorrectionWorkspace: View {
    var engine: AudioIOEngine
    @ObservedObject var calibration: RoomCorrectionCalibrationController
    @ObservedObject var projects: RoomCorrectionProjectController
    @ObservedObject var profiles: ProductProfileController

    /// E12 S18: capture half (Measure tab), design half (Calibrate > Bass and correction) or the whole page.
    var mode: CalibrationWorkspaceMode = .full
    /// Set with `.designOnly`: "Measure now" opens the Measure tab through it.
    var navigation: ProductionNavigation?

    @State private var actionError: String?
    @State private var positionName = ""
    @State private var showsMovingMic = false
    @State private var movingMicPairs: [(left: MeasurementRecord, right: MeasurementRecord)] = []
    @State private var importingMicrophoneCalibration = false
    @State private var importingTargetCurve = false
    @State private var targetEditorText = ""
    @State private var correctionLowHz = 30.0
    @State private var correctionHighHz = 20_000.0
    @State private var smoothingOctaves = 1.0 / 6.0
    @State private var maximumBoostDB = 4.0
    @State private var maximumCutDB = 8.0
    @State private var requestedTapCount = 4_096
    /// E31 S4: undo and redo of the target, shaping and design settings, behind `e31.signal-path`.
    @State private var history = EditHistory<RoomCorrectionPageEditState>()
    @Environment(\.undoManager) private var undoManager
    @State private var designName = ""
    @State private var designKind: RoomCorrectionDesignKind = .levelOnly
    @State private var designPreview: RoomCorrectionCorrectionPreview?
    @State private var intelligentTargetPreference:
        IntelligentTargetPreference = .neutral

    private var selectedInputBinding: Binding<String?> {
        Binding(
            get: { calibration.selectedInputUID },
            set: { calibration.selectInput(uid: $0) }
        )
    }

    private var inputChannelBinding: Binding<Int> {
        Binding(
            get: { calibration.selectedInputChannelIndex + 1 },
            set: { value in try? calibration.selectInputChannel(index: value - 1) }
        )
    }

    var body: some View {
        ProductionPageContainer {
            VStack(alignment: .leading, spacing: DesignSpacing.xl.pt) {
                header
                if mode.showsDesign { dailyPlaybackCard }
                if mode == .designOnly, let navigation { positionsOffer(navigation) }
                if mode.showsCapture {
                    setupCard
                    ProductionMeasurementDriverTypeCard(
                        profiles: profiles, measuring: calibration.state == .measuring || calibration.state == .analyzing,
                        includesOneDevice: true)
                    measurementCard

                    if calibration.state == .reviewing, let analysis = calibration.latestAnalysis {
                        reviewCard(analysis)
                    }
                }

                if !projects.positions.isEmpty {
                    positionsCard
                    if mode.showsDesign, projects.seatPresetsEnabled {
                        RoomCorrectionSeatPresetsCard(
                            projects: projects, kind: designKind, parameters: currentDesignParameters
                        ) { actionError = $0 }
                    }
                }

                if mode.showsDesign,
                   RoomCorrectionMagnitudeSourceCard.shows(projects: projects, pairCount: movingMicPairs.count) {
                    RoomCorrectionMagnitudeSourceCard(projects: projects, pairs: movingMicPairs) { actionError = $0 }
                }

                if mode.showsDesign, projects.aggregate != nil {
                    targetDesignCard
                    RoomCorrectionTargetEditorCard(
                        channelNames: ["Left", "Right"],
                        shaping: Binding(
                            get: { projects.targetShaping },
                            set: { try? projects.setTargetShaping($0) }),
                        target: Binding(
                            get: { projects.target },
                            set: { if let t = $0 { try? projects.setTarget(t, modifiedAt: Date()) } }))
                }

                if let error = actionError ?? calibration.lastErrorDescription ?? projects.lastErrorDescription {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(DesignType.label.font)
                        .foregroundStyle(StatusLevel.problem.color)
                        .selectableText(error)
                        .padding(DesignSpacing.l.pt)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.red.opacity(0.08), in: RoundedRectangle(cornerRadius: DesignRadius.medium.pt))
                }
            }
        }
        .task { calibration.prepareForUse() }
        .task { reloadMovingMicPairs() }
        .task(id: profiles.selectedSystemProfileID) {
            projects.prepareForUse()
            do {
                try calibration.setMicrophoneCalibration(projects.project?.microphone?.calibration)
            } catch {
                actionError = error.localizedDescription
            }
        }
        .fileImporter(
            isPresented: $importingMicrophoneCalibration,
            allowedContentTypes: [.data],
            allowsMultipleSelection: false
        ) { result in
            importMicrophoneCalibrationFile(result)
        }
        .fileImporter(
            isPresented: $importingTargetCurve,
            allowedContentTypes: [.plainText, .data],
            allowsMultipleSelection: false
        ) { result in
            importTargetCurveFile(result)
        }
        .task(id: projects.target?.id) {
            syncTargetEditorFromProject()
        }
        .task(id: projects.selectedDesign?.id) {
            syncDesignControlsFromProject()
            if undoEnabled { history.rebase() }
        }
        .onAppear { configureHistory() }
        .onChange(of: undoManager.map(ObjectIdentifier.init)) { _, _ in configureHistory() }
        .onChange(of: undoState) { _, _ in
            if undoEnabled { history.observeEdit(describe: RoomCorrectionPageEditState.describe) }
        }
        .undoRefusalBanner(clearsOnChangeOf: undoState)
        .onDisappear { history.clear() }
        .task(id: projects.project?.modifiedAt) {
            designPreview = nil
        }
        .task(id: calibration.state) {
            switch calibration.state {
            case .measuring:
                while !Task.isCancelled && calibration.state == .measuring {
                    try? await Task.sleep(for: .milliseconds(100))
                    guard !Task.isCancelled else { break }
                    do {
                        if try calibration.finishMeasurementIfComplete() { break }
                    } catch {
                        actionError = error.localizedDescription
                        break
                    }
                }

            case .analyzing:
                _ = await calibration.analyzeLatestCapture()

            default:
                break
            }
        }
    }

    private func positionsOffer(_ navigation: ProductionNavigation) -> some View {
        let count = projects.positions.count
        return MeasurementSourceOffer(
            title: "Measurements for correction",
            stored: count > 0 ? "\(count) listening position\(count == 1 ? "" : "s") stored." : nil,
            readiness: calibration.readiness,
            playbackNotice: calibration.playbackNotice,
            busy: calibration.state == .measuring || calibration.state == .analyzing,
            useMeasurements: { projects.prepareForUse() },
            measureNow: { navigation.openMeasure(.positions) })
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
            Text("Measure the physical stereo playback system independently from daily content DSP, then analyze and design a reproducible correction filter.")
                .foregroundStyle(.secondary)
        }
    }

    private var dailyPlaybackCard: some View {
        let deployed = deployedRoomCorrection
        let summary = deployedCalibrationSummary
        return VStack(alignment: .leading, spacing: DesignSpacing.l.pt) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
                    Text("Daily Playback").font(DesignType.sectionTitle.font)
                    Text(deployed.lanes?.name ?? deployed.filter?.name ?? "No correction filter deployed")
                        .foregroundStyle(.secondary)
                    if deployed.enabled, let reason = engine.roomCorrectionInactiveReason {
                        Text(reason.message).font(DesignType.caption.font).foregroundStyle(StatusLevel.attention.color)
                    }
                }
                Spacer()
                Toggle(
                    "Correction Enabled",
                    isOn: Binding(
                        get: { deployed.enabled },
                        set: { setDailyPlaybackEnabled($0) }
                    )
                )
                .toggleStyle(.switch)
                .disabled(deployed.filter == nil && deployed.lanes == nil)
            }

            if FeatureFlags().isEnabled(.everyday) {
                RoomCorrectionStrengthControl(projects: projects, profiles: profiles)
            }

            HStack(spacing: DesignSpacing.xl.pt) {
                statusValue("Playback System", profiles.selectedSystemProfileName)
                statusValue(
                    "Playback System Output",
                    calibration.selectedOutputDevice?.name ?? "Not selected"
                )
                statusValue(
                    "Native Rate",
                    deployed.filter?.sampleRate.map(formattedRate)
                        ?? calibration.selectedOutputDevice.map { formattedRate($0.nominalSampleRate) }
                        ?? "—"
                )
                statusValue("DSP State", engine.lifecycleState.rawValue.capitalized)
            }

            if let summary {
                Divider()
                HStack(spacing: DesignSpacing.xl.pt) {
                    statusValue("Target", summary.targetName)
                    statusValue(
                        "Positions",
                        "\(summary.positionCount) position\(summary.positionCount == 1 ? "" : "s")"
                    )
                    statusValue(
                        "Correction Range",
                        "\(formattedFrequency(summary.correctionLowHz)) – \(formattedFrequency(summary.correctionHighHz))"
                    )
                    statusValue(
                        "Embedded Safety",
                        String(format: "%.1f dB", summary.recommendedHeadroomDB)
                    )
                }
                HStack(spacing: DesignSpacing.xl.pt) {
                    statusValue("Measured", formattedDate(summary.measurementDate))
                    statusValue("Designed", formattedDate(summary.designDate))
                    statusValue("Algorithm", summary.algorithmVersion)
                }
                if FeatureFlags().isEnabled(.everyday) {
                    RoomCorrectionFreshnessRow(summary: summary, profiles: profiles)
                }
                Text("This summary comes from the deployed Playback System profile. Project edits, design selection, and Content Preset changes do not alter daily room correction until you explicitly deploy again.")
                    .font(DesignType.caption.font)
                    .foregroundStyle(.secondary)
            } else {
                Text("No room-correction design is deployed to this Playback System. Generated project candidates remain offline until you deploy one explicitly.")
                    .font(DesignType.caption.font)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(DesignSpacing.xl.pt)
        .background(.regularMaterial, in: .rect(cornerRadius: DesignRadius.large.pt))
        .overlay {
            RoundedRectangle(cornerRadius: DesignRadius.large.pt, style: .continuous)
                .stroke(.quaternary, lineWidth: 0.5)
        }
    }

    private var setupCard: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.l.pt) {
            HStack {
                Text("1. Setup").font(DesignType.sectionTitle.font)
                Spacer()
                calibrationStateBadge
            }

            MeasurementMicrophoneCard(
                microphone: calibration,
                locked: calibration.state == .measuring || calibration.state == .arming,
                onImportCalibration: { importingMicrophoneCalibration = true },
                onError: { actionError = $0 })

            Divider()

            LabeledContent("Sweep Duration") {
                Picker("Sweep Duration", selection: $calibration.sweepDurationSeconds) {
                    Text("5 s").tag(5.0)
                    Text("10 s").tag(10.0)
                    Text("15 s").tag(15.0)
                    Text("20 s").tag(20.0)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
                .disabled(calibration.state == .measuring || calibration.state == .arming)
            }

            LabeledContent("Repeats") {
                SweepRepeatPicker(
                    repeatCount: $calibration.sweepRepeatCount,
                    disabled: calibration.state == .measuring || calibration.state == .arming)
            }

            LabeledContent("Sweep Level") {
                HStack(spacing: DesignSpacing.m.pt) {
                    Slider(value: $calibration.sweepLevelDBFS, in: -36 ... -6, step: 1)
                    .designSlider("Sweep level", value: calibration.sweepLevelDBFS, unit: .dbfs)
                        .frame(width: 280)
                    Text("\(calibration.sweepLevelDBFS, specifier: "%.0f") dBFS")
                        .monospacedDigit()
                        .frame(width: 72, alignment: .trailing)
                }
            }

            Text("Measurement uses two sequential sweeps at the current native output rate: Left speaker first, then Right. Captured microphone audio is never routed into playback. Start conservatively and raise the level only if measurement quality requires it.")
                .font(DesignType.caption.font)
                .foregroundStyle(.secondary)
        }
        .padding(DesignSpacing.xl.pt)
        .background(.regularMaterial, in: .rect(cornerRadius: DesignRadius.large.pt))
        .overlay {
            RoundedRectangle(cornerRadius: DesignRadius.large.pt, style: .continuous)
                .stroke(.quaternary, lineWidth: 0.5)
        }
    }

    /// E38 S3: the library's saved moving-mic pairs for the source card (read when the page opens and after a save).
    private func reloadMovingMicPairs() {
        guard MovingMicCaptureLauncher.isAvailable,
              let records = try? MeasurementLibrary(root: MeasurementLibrary.defaultRoot()).load().records else {
            movingMicPairs = []
            return
        }
        movingMicPairs = RoomCorrectionMagnitudeSource.pairs(in: records)
    }

    private var measurementCard: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.l.pt) {
            Text("2. Measure").font(DesignType.sectionTitle.font)

            if engine.lifecycleState != .idle {
                Label(
                    "Stop normal DSP playback before calibration can take exclusive ownership of the physical output.",
                    systemImage: "stop.circle"
                )
                .foregroundStyle(StatusLevel.attention.color)
            } else {
                Label(
                    "Normal DSP is idle. Calibration may claim the selected output without changing your Playback System settings.",
                    systemImage: "checkmark.circle"
                )
                .foregroundStyle(.secondary)
            }

            switch calibration.state {
            case .arming:
                ProgressView("Preparing dedicated calibration transport…")

            case .measuring:
                ProgressView(value: calibration.measurementProgress) {
                    Text("Capturing sequential Left / Right sweeps")
                } currentValueLabel: {
                    Text("\(calibration.measurementProgress * 100, specifier: "%.0f")%")
                        .monospacedDigit()
                }
                Text("Keep the microphone stationary until both sweeps and the decay tail finish.")
                    .font(DesignType.caption.font)
                    .foregroundStyle(.secondary)
                MeasurementDropoutNote(watcher: calibration.dropoutWatcher)
                Button("Cancel Measurement", role: .cancel) {
                    calibration.cancelMeasurement()
                }

            case .analyzing:
                ProgressView("Extracting impulse responses and transfer functions…")
                if let capture = calibration.latestCapture {
                    Text("Left: \(capture.left.count) samples · Right: \(capture.right.count) samples")
                        .font(.system(.body, design: .monospaced))
                }
                Text("Analysis runs off the realtime audio path. The captured sweeps are being deconvolved and checked for clipping, noise, usable bandwidth, and direct-arrival timing.")
                    .font(DesignType.caption.font)
                    .foregroundStyle(.secondary)

            case .reviewing:
                Label("Measurement and analysis complete", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(StatusLevel.good.color)
                Text("Review the measured Left / Right quality below before keeping this position or measuring again.")
                    .font(DesignType.caption.font)
                    .foregroundStyle(.secondary)
                Button {
                    actionError = nil
                    do { try calibration.beginMeasurement() }
                    catch { actionError = error.localizedDescription }
                } label: {
                    Label("Measure Current Position Again", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.glass)
                .disabled(!calibration.canBeginMeasurement)
                MeasurementReadinessNote(readiness: calibration.readiness, playbackNotice: calibration.playbackNotice)

            case .failed:
                Button("Reset Calibration") {
                    actionError = nil
                    calibration.resetAfterFailure()
                    calibration.prepareForUse()
                }

            default:
                Button {
                    actionError = nil
                    do { try calibration.beginMeasurement() }
                    catch { actionError = error.localizedDescription }
                } label: {
                    Label("Measure Current Position", systemImage: "waveform.badge.magnifyingglass")
                }
                .buttonStyle(.glassProminent)
                .disabled(!calibration.canBeginMeasurement)
                MeasurementReadinessNote(readiness: calibration.readiness, playbackNotice: calibration.playbackNotice)

                Text("This capture measures one listening position. After analysis, keep it as a named position below, then repeat for additional seats.")
                    .font(DesignType.caption.font)
                    .foregroundStyle(.secondary)
                if MovingMicCaptureLauncher.isAvailable {
                    // E38 S2: a magnitude-only Left and Right average over the listening area, saved to the library.
                    Button("Measure a Moving-Mic Average...") { showsMovingMic = true }
                        .sheet(isPresented: $showsMovingMic) {
                            MovingMicCaptureSheetHost(
                                launcher: MovingMicCaptureLauncher(engine: engine, profiles: profiles, calibration: calibration),
                                mode: .pair, library: MeasurementLibrary(root: MeasurementLibrary.defaultRoot()),
                                onSaved: { reloadMovingMicPairs() },
                                onUseAsSource: { try projects.useMovingMicPair(left: $0, right: $1) })
                        }
                }
            }
        }
        .padding(DesignSpacing.xl.pt)
        .background(.regularMaterial, in: .rect(cornerRadius: DesignRadius.large.pt))
        .overlay {
            RoundedRectangle(cornerRadius: DesignRadius.large.pt, style: .continuous)
                .stroke(.quaternary, lineWidth: 0.5)
        }
    }

    private func reviewCard(_ analysis: RoomCorrectionMeasurementAnalysis) -> some View {
        let warnings = analysisWarnings(analysis)
        return VStack(alignment: .leading, spacing: DesignSpacing.l.pt) {
            HStack {
                Text("3. Review").font(DesignType.sectionTitle.font)
                Spacer()
                Text(formattedRate(analysis.sampleRate))
                    .font(DesignType.caption.font.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            channelReview("Left", measurement: analysis.left)
            Divider()
            channelReview("Right", measurement: analysis.right)

            RoomCorrectionAcousticDiagnosticsPanel(analysis: analysis)

            if !warnings.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
                    Label("Measurement notes", systemImage: "exclamationmark.triangle")
                        .font(DesignType.label.font.weight(.semibold))
                    ForEach(warnings, id: \.self) { warning in
                        Text("• \(warning)")
                            .font(DesignType.caption.font)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Divider()

            if projects.contains(analysis) {
                Label("Current measurement retained in the Playback System project", systemImage: "tray.and.arrow.down.fill")
                    .font(DesignType.label.font.weight(.semibold))
                    .foregroundStyle(.secondary)
            } else {
                HStack(spacing: DesignSpacing.m.pt) {
                    TextField(projects.suggestedPositionName, text: $positionName)
                        .frame(maxWidth: 280)
                    Button {
                        retainReviewedMeasurement(analysis)
                    } label: {
                        Label("Keep Position", systemImage: "tray.and.arrow.down")
                    }
                    .buttonStyle(.glassProminent)
                }
                Text("Leave the name blank to use \(projects.suggestedPositionName). Raw capture, impulse response, transfer function, and quality metadata are retained together.")
                    .font(DesignType.caption.font)
                    .foregroundStyle(.secondary)
            }

            Text("This review is the measured response for the current position only. Retain the position, then use Target & Design below to shape and generate correction explicitly.")
                .font(DesignType.caption.font)
                .foregroundStyle(.secondary)
        }
        .padding(DesignSpacing.xl.pt)
        .background(.regularMaterial, in: .rect(cornerRadius: DesignRadius.large.pt))
        .overlay {
            RoundedRectangle(cornerRadius: DesignRadius.large.pt, style: .continuous)
                .stroke(.quaternary, lineWidth: 0.5)
        }
    }

    @ViewBuilder
    private func channelReview(
        _ name: String,
        measurement: RoomCorrectionChannelMeasurement
    ) -> some View {
        VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
            HStack {
                Text(name).font(DesignType.label.font.weight(.semibold))
                Spacer()
                if measurement.quality.clipped {
                    Label("Clipped", systemImage: "waveform.path.badge.exclamationmark")
                        .font(DesignType.caption.font.weight(.semibold))
                        .foregroundStyle(StatusLevel.problem.color)
                } else {
                    Label("No clipping", systemImage: "checkmark.circle")
                        .font(DesignType.caption.font)
                        .foregroundStyle(.secondary)
                }
            }

            RepeatSummaryNote(quality: measurement.quality)

            HStack(spacing: DesignSpacing.xl.pt) {
                statusValue("SNR", formattedDB(measurement.quality.estimatedSNRDB))
                statusValue("Capture Peak", formattedDB(measurement.quality.capturePeakDBFS))
                statusValue(
                    "Direct Arrival",
                    formattedMilliseconds(measurement.quality.directArrivalSeconds)
                )
                statusValue(
                    "Usable Band",
                    formattedBand(
                        low: measurement.quality.usableLowHz,
                        high: measurement.quality.usableHighHz
                    )
                )
                statusValue(
                    "Response Points",
                    String(measurement.transferFunction?.frequenciesHz.count ?? 0)
                )
            }
        }
    }

    private var positionsCard: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.l.pt) {
            HStack {
                VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
                    Text("4. Positions").font(DesignType.sectionTitle.font)
                    Text(projects.project?.name ?? "No room-correction project")
                        .font(DesignType.caption.font)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Start New Project") {
                    actionError = nil
                    do {
                        try projects.startNewProject()
                        positionName = ""
                    } catch {
                        actionError = error.localizedDescription
                    }
                }
                .buttonStyle(.glass)
            }

            ForEach(projects.positions) { position in
                RoomCorrectionPositionRow(
                    position: position,
                    projects: projects,
                    onError: { actionError = $0 }
                )
            }

            Divider()
            if let aggregate = projects.aggregate {
                Label(
                    "Weighted magnitude aggregate ready from \(aggregate.includedPositionIDs.count) included position\(aggregate.includedPositionIDs.count == 1 ? "" : "s")",
                    systemImage: "sum"
                )
                .font(DesignType.label.font.weight(.semibold))
                Text("Weights are normalized before averaging magnitude in dB. Seat phase and timing remain attached to each individual measurement.")
                    .font(DesignType.caption.font)
                    .foregroundStyle(.secondary)
            } else {
                Text("No aggregate is active. Include at least one retained position with weight greater than zero.")
                    .font(DesignType.caption.font)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(DesignSpacing.xl.pt)
        .background(.regularMaterial, in: .rect(cornerRadius: DesignRadius.large.pt))
        .overlay {
            RoundedRectangle(cornerRadius: DesignRadius.large.pt, style: .continuous)
                .stroke(.quaternary, lineWidth: 0.5)
        }
    }

    private var targetDesignCard: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.l.pt) {
            HStack {
                VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
                    Text("5. Target & Design").font(DesignType.sectionTitle.font)
                    Text("Shape the retained aggregate, preview safety limits, then generate a bounded minimum-phase FIR candidate.")
                        .font(DesignType.caption.font)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Menu {
                    ForEach(RoomCorrectionBuiltInTarget.allCases) { builtIn in
                        Button(builtIn.curve.name) {
                            applyTarget(builtIn.curve)
                        }
                    }
                    Divider()
                    Button("Import Target…") {
                        actionError = nil
                        importingTargetCurve = true
                    }
                } label: {
                    Label(projects.target?.name ?? "Choose Target", systemImage: "scope")
                }
                .buttonStyle(.glass)
            }

            GroupBox("Adaptive Target") {
                VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
                    HStack(spacing: DesignSpacing.m.pt) {
                        Picker(
                            "Voicing",
                            selection: $intelligentTargetPreference
                        ) {
                            ForEach(IntelligentTargetPreference.allCases) {
                                preference in
                                Text(preference.displayName)
                                    .tag(preference)
                            }
                        }
                        .pickerStyle(.segmented)
                        .frame(maxWidth: 360)

                        Button {
                            generateIntelligentTarget()
                        } label: {
                            Label(
                                "Generate from Measurements",
                                systemImage: "waveform.badge.magnifyingglass"
                            )
                        }
                        .buttonStyle(.glassProminent)
                        .disabled(projects.aggregate == nil || projects.isDesigning)
                    }

                    Text(
                        "Analyzes the measured system's broad tonal trend, usable bandwidth and listening-position variance. It does not trace narrow room modes, and the resulting target remains editable."
                    )
                    .font(DesignType.caption.font)
                    .foregroundStyle(.secondary)

                    if let report = projects.lastGeneratedTargetReport {
                        Divider()
                        HStack(spacing: DesignSpacing.xl.pt) {
                            statusValue(
                                "Confidence",
                                "\(Int((report.confidence * 100).rounded()))%"
                            )
                            statusValue(
                                "Bass Extension",
                                formattedFrequency(
                                    report.estimatedBassExtensionHz
                                )
                            )
                            statusValue(
                                "Bass Shelf",
                                String(
                                    format: "%+.2f dB",
                                    report.generatedBassShelfDB
                                )
                            )
                            statusValue(
                                "20 kHz Tilt",
                                String(
                                    format: "%+.2f dB",
                                    report.generatedTrebleAt20KDB
                                )
                            )
                        }
                        HStack(spacing: DesignSpacing.xl.pt) {
                            statusValue(
                                "Target Band",
                                "\(formattedFrequency(report.effectiveLowHz)) – \(formattedFrequency(report.effectiveHighHz))"
                            )
                            statusValue(
                                "Spatial Variation",
                                String(
                                    format: "%.2f dB",
                                    report.meanSpatialDeviationDB
                                )
                            )
                            statusValue(
                                "Max Requested Boost",
                                String(
                                    format: "%.2f dB",
                                    report.maximumRequestedBoostDB
                                )
                            )
                            statusValue(
                                "Max Requested Cut",
                                String(
                                    format: "%.2f dB",
                                    report.maximumRequestedCutDB
                                )
                            )
                        }

                        if report.fallbackUsed {
                            Label(
                                "Conservative fallback shaping is active because measurement confidence is limited.",
                                systemImage: "shield.lefthalf.filled"
                            )
                            .font(DesignType.caption.font)
                            .foregroundStyle(.secondary)
                        }

                        if !report.clampDecisions.isEmpty {
                            VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
                                ForEach(
                                    Array(
                                        report.clampDecisions.enumerated()
                                    ),
                                    id: \.offset
                                ) { _, decision in
                                    Label(
                                        decision,
                                        systemImage: "arrow.left.and.right"
                                    )
                                    .font(DesignType.caption.font)
                                    .foregroundStyle(.secondary)
                                }
                            }
                        }

                        if !report.warnings.isEmpty {
                            VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
                                ForEach(
                                    Array(report.warnings.enumerated()),
                                    id: \.offset
                                ) { _, warning in
                                    Label(
                                        warning,
                                        systemImage:
                                            "exclamationmark.triangle"
                                    )
                                    .font(DesignType.caption.font)
                                    .foregroundStyle(StatusLevel.attention.color)
                                }
                            }
                        }
                    }
                }
                .padding(DesignSpacing.xs.pt)
            }

            if let target = projects.target {
                HStack(spacing: DesignSpacing.xl.pt) {
                    statusValue("Target", target.name)
                    statusValue("Points", String(target.points.count))
                    if let aggregate = projects.aggregate {
                        statusValue(
                            "Aggregate",
                            "\(aggregate.includedPositionIDs.count) position\(aggregate.includedPositionIDs.count == 1 ? "" : "s")"
                        )
                    }
                }

                DisclosureGroup("Edit target points") {
                    VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
                        Text("One frequency/gain pair per line. Frequencies are interpolated in log space; duplicate frequencies are averaged when applied.")
                            .font(DesignType.caption.font)
                            .foregroundStyle(.secondary)
                        TextEditor(text: $targetEditorText)
                            .font(.system(.caption, design: .monospaced))
                            .frame(minHeight: 110, maxHeight: 170)
                            .padding(DesignSpacing.s.pt)
                            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: DesignRadius.small.pt))
                        HStack {
                            Button("Apply Edited Points") { applyEditedTarget() }
                                .disabled(targetEditorText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            Button("Revert Editor") { syncTargetEditorFromProject() }
                        }
                    }
                    .padding(.top, DesignSpacing.s.pt)
                }
            } else {
                Text("Choose a built-in target or import a UTF-8 two-column frequency/gain target before previewing correction.")
                    .font(DesignType.caption.font)
                    .foregroundStyle(.secondary)
            }

            Divider()

            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 12) {
                GridRow {
                    Text("Correction range").foregroundStyle(.secondary)
                    HStack(spacing: DesignSpacing.s.pt) {
                        TextField("Low", value: $correctionLowHz, format: .number)
                            .frame(width: 90)
                        Text("Hz –")
                        TextField("High", value: $correctionHighHz, format: .number)
                            .frame(width: 100)
                        Text("Hz")
                    }
                }
                GridRow {
                    Text("Smoothing").foregroundStyle(.secondary)
                    Picker("Smoothing", selection: $smoothingOctaves) {
                        Text("Off").tag(0.0)
                        Text("1/12 oct").tag(1.0 / 12.0)
                        Text("1/6 oct").tag(1.0 / 6.0)
                        Text("1/3 oct").tag(1.0 / 3.0)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                }
                GridRow {
                    Text("Maximum boost").foregroundStyle(.secondary)
                    HStack(spacing: DesignSpacing.m.pt) {
                        Slider(value: $maximumBoostDB, in: 0...12, step: 0.5)
                        .designSlider("Maximum boost", value: maximumBoostDB, unit: .db)
                            .frame(width: 260)
                        Text("\(maximumBoostDB, specifier: "%.1f") dB")
                            .monospacedDigit()
                            .frame(width: 62, alignment: .trailing)
                    }
                }
                GridRow {
                    Text("Maximum cut").foregroundStyle(.secondary)
                    HStack(spacing: DesignSpacing.m.pt) {
                        Slider(value: $maximumCutDB, in: 0...24, step: 0.5)
                        .designSlider("Maximum cut", value: maximumCutDB, unit: .db)
                            .frame(width: 260)
                        Text("\(maximumCutDB, specifier: "%.1f") dB")
                            .monospacedDigit()
                            .frame(width: 62, alignment: .trailing)
                    }
                }
                GridRow {
                    Text("FIR length").foregroundStyle(.secondary)
                    Picker("FIR length", selection: $requestedTapCount) {
                        ForEach([1_024, 2_048, 4_096, 8_192, 16_384, 32_768, 65_536, 131_072, 262_144], id: \.self) { taps in
                            Text(firLengthLabel(taps)).tag(taps)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 180)
                }
            }

            if FeatureFlags().isEnabled(.pageTimingCorrection) {
                RoomCorrectionCorrectKindPicker(
                    kind: $designKind,
                    availability: RoomCorrectionPageTimingPresentation.availability(
                        positions: projects.positions, hasLanes: projects.laneEnvironment() != nil),
                    notice: projects.laneDesignNotice)
            }

            HStack(spacing: DesignSpacing.m.pt) {
                Button {
                    previewCurrentDesign()
                } label: {
                    Label("Preview Correction", systemImage: "waveform.path.ecg")
                }
                .buttonStyle(.glass)
                .disabled(projects.target == nil || projects.aggregate == nil || projects.isDesigning)

                TextField("Design name", text: $designName)
                    .frame(maxWidth: 260)

                Button {
                    generateCurrentDesign()
                } label: {
                    Label(designKind.isLaneKind ? "Generate correction" : "Generate FIR", systemImage: "wand.and.stars")
                }
                .buttonStyle(.glassProminent)
                .disabled(projects.target == nil || projects.aggregate == nil || projects.isDesigning)
            }

            if let preview = designPreview {
                Divider()
                HStack(spacing: DesignSpacing.xl.pt) {
                    statusValue(
                        "Effective Range",
                        "\(formattedFrequency(preview.effectiveCorrectionLowHz)) – \(formattedFrequency(preview.effectiveCorrectionHighHz))"
                    )
                    statusValue(
                        "Preview Max Boost",
                        String(format: "%.2f dB", preview.maximumPositiveCorrectionDB)
                    )
                    statusValue(
                        "Preview Headroom",
                        String(format: "%.1f dB", preview.estimatedHeadroomDB)
                    )
                }
                Text("Preview headroom is advisory only. Content Preset headroom is not changed by Room Correction.")
                    .font(DesignType.caption.font)
                    .foregroundStyle(.secondary)
            }

            if !projects.listedDesigns.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
                    Text("Generated Designs").font(DesignType.label.font.weight(.semibold))
                    ForEach(Array(projects.listedDesigns.reversed())) { design in
                        HStack(spacing: DesignSpacing.m.pt) {
                            VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
                                Text(design.name).font(DesignType.label.font.weight(.medium))
                                Text(design.effectiveKind.isLaneKind
                                    ? "\(design.effectiveKind.title) · \(formattedRate(design.sampleRate))"
                                    : "\(design.parameters.requestedTapCount.formatted()) taps · \(formattedRate(design.sampleRate)) · headroom \(design.recommendedHeadroomDB, specifier: "%.1f") dB")
                                    .font(DesignType.caption.font)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if projects.selectedDesign?.id == design.id {
                                Label("Selected", systemImage: "checkmark.circle.fill")
                                    .font(DesignType.caption.font.weight(.semibold))
                                    .foregroundStyle(StatusLevel.good.color)
                            } else {
                                Button("Select") {
                                    actionError = nil
                                    do { try projects.selectDesign(id: design.id) }
                                    catch { actionError = error.localizedDescription }
                                }
                            }
                            Button(role: .destructive) {
                                actionError = nil
                                do { try projects.deleteDesign(id: design.id) }
                                catch { actionError = error.localizedDescription }
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                        }
                        .padding(.vertical, DesignSpacing.xs.pt)
                    }
                }
            }

            if let selected = projects.selectedDesign {
                Divider()
                if selected.effectiveKind.isLaneKind {
                    RoomCorrectionLaneDesignSummary(design: selected)
                }
                if let verification = projects.selectedDesignVerification {
                    HStack(spacing: DesignSpacing.m.pt) {
                        Label(
                            verification.accepted
                                ? "Prediction Verified"
                                : "Prediction Blocked",
                            systemImage: verification.accepted
                                ? "checkmark.shield.fill"
                                : "exclamationmark.shield.fill"
                        )
                        .font(DesignType.label.font.bold())
                        .foregroundStyle(
                            verification.accepted ? .green : .red
                        )
                        Spacer()
                        Text(
                            "Confidence \(Int((verification.confidence * 100).rounded()))%"
                        )
                        .font(DesignType.caption.font.monospacedDigit())
                        .foregroundStyle(.secondary)
                    }
                    HStack(spacing: DesignSpacing.xl.pt) {
                        statusValue(
                            "Independent RMS",
                            String(
                                format: "%.2f → %.2f dB",
                                verification.rmsErrorBeforeDB,
                                verification.rmsErrorAfterDB
                            )
                        )
                        statusValue(
                            "Improvement",
                            String(
                                format: "%+.2f dB",
                                verification.improvementDB
                            )
                        )
                        statusValue(
                            "Max Residual",
                            String(
                                format: "%.2f dB",
                                verification.maximumAbsoluteErrorAfterDB
                            )
                        )
                        statusValue(
                            "Stereo Match",
                            String(
                                format: "%.2f → %.2f dB",
                                verification.stereoMismatchBeforeDB,
                                verification.stereoMismatchAfterDB
                            )
                        )
                    }
                    HStack(spacing: DesignSpacing.xl.pt) {
                        statusValue(
                            "FIR Peak",
                            String(
                                format: "%.2f dB",
                                verification.maximumUnscaledFilterGainDB
                            )
                        )
                        statusValue(
                            "Deployed Peak",
                            String(
                                format: "%.2f dB",
                                verification.maximumDeploymentFilterGainDB
                            )
                        )
                        statusValue(
                            "Out-of-band",
                            String(
                                format: "%.2f dB",
                                verification.maximumOutOfBandDeviationDB
                            )
                        )
                    }
                    if !verification.blockingReasons.isEmpty {
                        VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
                            ForEach(
                                Array(
                                    verification.blockingReasons.enumerated()
                                ),
                                id: \.offset
                            ) { _, reason in
                                Label(
                                    reason,
                                    systemImage: "xmark.octagon.fill"
                                )
                                .font(DesignType.caption.font)
                                .foregroundStyle(StatusLevel.problem.color)
                            }
                        }
                    }
                    if !verification.warnings.isEmpty {
                        VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
                            ForEach(
                                Array(
                                    verification.warnings.enumerated()
                                ),
                                id: \.offset
                            ) { _, warning in
                                Label(
                                    warning,
                                    systemImage:
                                        "exclamationmark.triangle"
                                )
                                .font(DesignType.caption.font)
                                .foregroundStyle(.secondary)
                            }
                        }
                    }
                } else if !selected.effectiveKind.isLaneKind && projects.isVerifying {
                    // E38 S23 (I9): the prediction is checked off the main actor; the page stays live meanwhile.
                    HStack(spacing: DesignSpacing.s.pt) {
                        ProgressView().controlSize(.small)
                        Text("Checking prediction…")
                            .font(DesignType.caption.font)
                            .foregroundStyle(.secondary)
                    }
                }

                HStack(alignment: .center, spacing: DesignSpacing.l.pt) {
                    VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
                        Text("Selected candidate: \(selected.name)")
                            .font(DesignType.label.font.weight(.semibold))
                        if selectedDesignIsDeployed {
                            Label("This exact design is deployed to \(profiles.selectedSystemProfileName).", systemImage: "checkmark.seal.fill")
                                .font(DesignType.caption.font)
                                .foregroundStyle(StatusLevel.good.color)
                        } else if let deployedName = deployedRoomCorrection.filter?.name {
                            Text("Daily playback is still using \(deployedName) until you deploy this candidate.")
                                .font(DesignType.caption.font)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("Daily playback is unchanged until you deploy this candidate.")
                                .font(DesignType.caption.font)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button {
                        deploySelectedDesign()
                    } label: {
                        Label(
                            selectedDesignIsDeployed ? "Deployed" : "Deploy to \(profiles.selectedSystemProfileName)",
                            systemImage: selectedDesignIsDeployed ? "checkmark.circle.fill" : "arrow.down.to.line"
                        )
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(
                        selectedDesignIsDeployed
                            || profiles.selectedSystemProfile == nil
                            || projects.isDesigning || projects.isVerifying
                            || (!selected.effectiveKind.isLaneKind && projects.selectedDesignVerification?.accepted != true)
                    )
                }
                Text("Deployment embeds the design's recommended safety attenuation in the room-owned FIR. Content Preset preamp/headroom remain unchanged, and the deployed filter remains available even if the room-project sidecar is later unavailable.")
                    .font(DesignType.caption.font)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(DesignSpacing.xl.pt)
        .background(.regularMaterial, in: .rect(cornerRadius: DesignRadius.large.pt))
        .overlay {
            RoundedRectangle(cornerRadius: DesignRadius.large.pt, style: .continuous)
                .stroke(.quaternary, lineWidth: 0.5)
        }
    }

    private var deployedRoomCorrection: RoomCorrectionConfiguration {
        profiles.selectedSystemProfile?.state.roomCorrection ?? RoomCorrectionConfiguration()
    }

    private var deployedCalibrationSummary: RoomCorrectionCalibrationSummary? {
        profiles.selectedSystemProfile?.state.roomCorrectionCalibration
    }

    private var selectedDesignIsDeployed: Bool {
        guard let selected = projects.selectedDesign,
              let summary = deployedCalibrationSummary else { return false }
        return summary.activeDesignID == selected.id
    }

    private func deploySelectedDesign() {
        actionError = nil
        guard projects.selectedDesign != nil else {
            actionError = "Select a generated room-correction design before deploying."
            return
        }
        // E38 S23 (I9): the verification a deploy needs runs off the main actor (a remembered report is reused).
        Task { @MainActor in
            do {
                try await projects.deploySelectedDesignOffMain()
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func setDailyPlaybackEnabled(_ enabled: Bool) {
        actionError = nil
        // E30 S2: switching correction on while strength 0 parked it brings back the full design.
        if enabled, FeatureFlags().isEnabled(.everyday), projects.correctionStrength == 0 {
            Task { @MainActor in
                do { try await projects.setCorrectionStrength(1) } catch { actionError = error.localizedDescription }
            }
            return
        }
        do {
            try profiles.setSelectedSystemRoomCorrectionEnabled(enabled)
        } catch {
            actionError = error.localizedDescription
            return
        }
        guard enabled else { return }
        Task { @MainActor in  // E30 G46
            do { try await projects.correctionSwitchedOn() } catch { actionError = error.localizedDescription }
        }
    }

    private var undoEnabled: Bool { FeatureFlags.isEnabledProcessWide(.signalPath) }

    private var undoState: RoomCorrectionPageEditState {
        RoomCorrectionPageEditState(
            projectID: projects.project?.id,
            target: projects.target,
            shaping: projects.targetShaping,
            parameters: currentDesignParameters,
            strength: projects.everydayEnabled ? projects.correctionStrength : 1
        )
    }

    private func configureHistory() {
        guard undoEnabled else { return }
        history.configure(
            undoManager: undoManager,
            live: { undoState },
            apply: { state in
                if state.shaping != projects.targetShaping { try projects.setTargetShaping(state.shaping) }
                if let target = state.target, target != projects.target { try projects.setTarget(target) }
                correctionLowHz = state.parameters.correctionLowHz
                correctionHighHz = state.parameters.correctionHighHz
                smoothingOctaves = state.parameters.smoothingOctaves
                maximumBoostDB = state.parameters.maximumBoostDB
                maximumCutDB = state.parameters.maximumCutDB
                requestedTapCount = state.parameters.requestedTapCount
                if let change = projects.storeCorrectionStrength(state.strength) {  // E30 G4
                    Task { @MainActor in
                        do { try await projects.finish(change) } catch { actionError = error.localizedDescription }
                    }
                }
                targetEditorText = projects.target.map(serializedTarget) ?? ""
                designPreview = nil
            }
        )
    }

    private var currentDesignParameters: RoomCorrectionDesignParameters {
        RoomCorrectionDesignParameters(
            correctionLowHz: correctionLowHz,
            correctionHighHz: correctionHighHz,
            smoothingOctaves: smoothingOctaves,
            maximumBoostDB: maximumBoostDB,
            maximumCutDB: maximumCutDB,
            requestedTapCount: requestedTapCount
        )
    }

    /// E38 S22 (I9): the target, preview and design run off the main actor; the page only gathers and shows.
    private func generateIntelligentTarget() {
        actionError = nil
        let preference = intelligentTargetPreference
        let parameters = currentDesignParameters
        Task { @MainActor in
            do {
                let report = try await projects.generateIntelligentTargetOffMain(
                    preference: preference, parameters: parameters)
                targetEditorText = serializedTarget(report.target)
                designPreview = nil
                if designName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    designName = "\(report.target.name) Correction"
                }
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func applyTarget(_ target: RoomCorrectionTargetCurve) {
        actionError = nil
        do {
            try projects.setTarget(target)
            targetEditorText = serializedTarget(target)
            designPreview = nil
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func applyEditedTarget() {
        actionError = nil
        guard let current = projects.target else {
            actionError = "Choose a target before editing target points."
            return
        }
        do {
            let edited = try RoomCorrectionTargetCurveParser().parse(
                targetEditorText,
                name: current.name,
                id: current.id
            )
            try projects.setTarget(edited)
            targetEditorText = serializedTarget(edited)
            designPreview = nil
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func previewCurrentDesign() {
        actionError = nil
        let parameters = currentDesignParameters
        Task { @MainActor in
            do {
                designPreview = try await projects.previewDesignOffMain(parameters: parameters)
            } catch {
                designPreview = nil
                actionError = error.localizedDescription
            }
        }
    }

    private func generateCurrentDesign() {
        actionError = nil
        let trimmed = designName.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = projects.target.map { "\($0.name) Correction" } ?? "Room Correction"
        let name = trimmed.isEmpty ? fallback : trimmed
        let parameters = currentDesignParameters
        // E38 S7: the lane kinds design off the main actor; level and timing falls back with a notice (Q22).
        // E38 S22 (I9): level only designs off the main actor too.
        let laneKind = FeatureFlags().isEnabled(.pageTimingCorrection) && designKind.isLaneKind
        if !laneKind { projects.laneDesignNotice = nil }
        let kind = designKind
        Task { @MainActor in
            do {
                if laneKind {
                    _ = try await projects.generateKindDesign(kind: kind, parameters: parameters, name: name)
                } else {
                    _ = try await projects.generateDesignOffMain(parameters: parameters, name: name)
                }
                designName = ""
                designPreview = try? await projects.previewDesignOffMain(parameters: parameters)
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func syncTargetEditorFromProject() {
        targetEditorText = projects.target.map(serializedTarget) ?? ""
    }

    private func syncDesignControlsFromProject() {
        if let selected = projects.selectedDesign {
            let parameters = selected.parameters
            correctionLowHz = parameters.correctionLowHz
            correctionHighHz = parameters.correctionHighHz
            smoothingOctaves = parameters.smoothingOctaves
            maximumBoostDB = parameters.maximumBoostDB
            maximumCutDB = parameters.maximumCutDB
            requestedTapCount = parameters.requestedTapCount
            return
        }
        if let sampleRate = projects.project?.sweep?.sampleRate {
            correctionHighHz = min(correctionHighHz, sampleRate * 0.45)
        }
    }

    private func serializedTarget(_ target: RoomCorrectionTargetCurve) -> String {
        target.points.map {
            String(format: "%.3f %.3f", $0.frequencyHz, $0.gainDB)
        }.joined(separator: "\n")
    }

    private func importTargetCurveFile(_ result: Result<[URL], Error>) {
        actionError = nil
        do {
            let urls = try result.get()
            guard let url = urls.first else {
                actionError = "Choose a target curve file."
                return
            }
            let accessed = url.startAccessingSecurityScopedResource()
            defer {
                if accessed { url.stopAccessingSecurityScopedResource() }
            }
            let data = try Data(contentsOf: url)
            guard let targetText = String(data: data, encoding: .utf8) else {
                actionError = "Target files must be UTF-8 text with frequency and gain columns."
                return
            }
            let sourceName = url.deletingPathExtension().lastPathComponent
            let target = try RoomCorrectionTargetCurveParser().parse(
                targetText,
                name: sourceName.isEmpty ? "Imported Target" : sourceName
            )
            try projects.setTarget(target)
            targetEditorText = serializedTarget(target)
            designPreview = nil
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func importMicrophoneCalibrationFile(_ result: Result<[URL], Error>) {
        actionError = nil
        do {
            let urls = try result.get()
            guard let url = urls.first else {
                actionError = "Choose a microphone calibration file."
                return
            }
            let accessed = url.startAccessingSecurityScopedResource()
            defer {
                if accessed { url.stopAccessingSecurityScopedResource() }
            }
            let data = try Data(contentsOf: url)
            guard let text = String(data: data, encoding: .utf8) else {
                actionError = "Microphone calibration files must be UTF-8 text with frequency and gain columns."
                return
            }
            _ = try calibration.importMicrophoneCalibration(
                text: text,
                sourceName: url.lastPathComponent
            )
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func retainReviewedMeasurement(_ analysis: RoomCorrectionMeasurementAnalysis) {
        actionError = nil
        guard let input = calibration.selectedInputDevice,
              let sweep = calibration.activePlan?.program.settings else {
            actionError = "The reviewed measurement no longer has its originating microphone or sweep metadata. Measure the position again before retaining it."
            return
        }

        let microphone = RoomCorrectionMicrophone(
            stableID: input.uid,
            displayName: input.name,
            manufacturer: nil,
            inputChannelIndex: calibration.selectedInputChannelIndex,
            calibration: calibration.microphoneCalibration
        )
        let proposed = positionName.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try projects.retainMeasurement(
                analysis,
                sweep: sweep,
                microphone: microphone,
                name: proposed.isEmpty ? nil : proposed
            )
            positionName = ""
        } catch {
            actionError = error.localizedDescription
        }
    }

    private var calibrationStateBadge: some View {
        Text(calibration.state.rawValue.capitalized)
            .font(DesignType.caption.font.weight(.semibold))
            .padding(.horizontal, DesignSpacing.m.pt)
            .padding(.vertical, DesignSpacing.xs.pt)
            .background(.quaternary, in: Capsule())
    }

    private var permissionLabel: String {
        switch calibration.permissionStatus {
        case .notDetermined: return "Not requested"
        case .restricted: return "Restricted"
        case .denied: return "Denied"
        case .authorized: return "Authorized"
        }
    }

    @ViewBuilder
    private func statusValue(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
            Text(label)
                .font(DesignType.caption.font)
                .foregroundStyle(.secondary)
            Text(value)
                .font(DesignType.label.font.weight(.medium))
                .lineLimit(1)
        }
    }

    private func analysisWarnings(_ analysis: RoomCorrectionMeasurementAnalysis) -> [String] {
        Array(Set(analysis.left.quality.warnings + analysis.right.quality.warnings)).sorted()
    }

    private func formattedDB(_ value: Double?) -> String {
        guard let value else { return "—" }
        return String(format: "%.1f dB", value)
    }

    private func formattedMilliseconds(_ seconds: Double?) -> String {
        guard let seconds else { return "—" }
        return String(format: "%.2f ms", seconds * 1_000)
    }

    private func formattedBand(low: Double?, high: Double?) -> String {
        guard let low, let high else { return "—" }
        return "\(formattedFrequency(low)) – \(formattedFrequency(high))"
    }

    private func formattedFrequency(_ frequency: Double) -> String {
        if frequency >= 1_000 {
            return String(format: "%.1f kHz", frequency / 1_000)
        }
        return String(format: "%.0f Hz", frequency)
    }

    /// Tap count plus the span it covers at the measured rate; resolution at
    /// low frequencies follows the span, not the tap count.
    private func firLengthLabel(_ taps: Int) -> String {
        let note = RoomCorrectionRateCache.stageNote(taps: taps, scheme: UnifiedGraphFIRScheme.current())
            .map { " · \($0)" } ?? ""
        guard let rate = projects.project?.sweep?.sampleRate, rate > 0 else {
            return "\(taps.formatted()) taps\(note)"
        }
        let milliseconds = Double(taps) / rate * 1_000
        return "\(taps.formatted()) taps · \(Int(milliseconds.rounded())) ms\(note)"
    }

    private func formattedRate(_ rate: Double) -> String {
        if rate >= 1_000 {
            return String(format: "%.1f kHz", rate / 1_000)
        }
        return String(format: "%.0f Hz", rate)
    }

    private func formattedDate(_ date: Date?) -> String {
        guard let date else { return "—" }
        return date.formatted(date: .abbreviated, time: .omitted)
    }
}


private struct RoomCorrectionPositionRow: View {
    let positionID: UUID
    @ObservedObject var projects: RoomCorrectionProjectController
    let onError: (String) -> Void
    @State private var nameDraft: String

    init(
        position: RoomCorrectionMeasurementPosition,
        projects: RoomCorrectionProjectController,
        onError: @escaping (String) -> Void
    ) {
        positionID = position.id
        self.projects = projects
        self.onError = onError
        _nameDraft = State(initialValue: position.name)
    }

    private var position: RoomCorrectionMeasurementPosition? {
        projects.positions.first { $0.id == positionID }
    }

    var body: some View {
        if let position {
            VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
                HStack(spacing: DesignSpacing.m.pt) {
                    Toggle("Included", isOn: includedBinding)
                        .toggleStyle(.switch)
                        .controlSize(.small)

                    TextField("Position name", text: $nameDraft)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 260)
                        .onSubmit { commitName() }

                    Button("Rename") { commitName() }
                        .buttonStyle(.glass)
                        .disabled(nameDraft.trimmingCharacters(in: .whitespacesAndNewlines) == position.name)

                    Spacer()

                    Stepper(value: weightBinding, in: 0...10, step: 0.25) {
                        Text("Weight \(position.weight, specifier: "%.2f")")
                            .monospacedDigit()
                    }
                    .frame(width: 170)
                }

                HStack(spacing: DesignSpacing.l.pt) {
                    Text("L SNR \(formattedDB(position.left.quality.estimatedSNRDB))")
                    Text("R SNR \(formattedDB(position.right.quality.estimatedSNRDB))")
                    Text("\(position.sampleRate / 1_000, specifier: "%.1f") kHz")
                    Text(position.included ? "Included in aggregate" : "Retained · excluded")
                }
                .font(DesignType.caption.font)
                .foregroundStyle(.secondary)
                RepeatSummaryNote(quality: position.left.quality)
            }
            .padding(DesignSpacing.m.pt)
            .background(.quaternary.opacity(0.18), in: .rect(cornerRadius: DesignRadius.medium.pt))
            .onChange(of: position.name) { _, newName in
                if nameDraft != newName { nameDraft = newName }
            }
        }
    }

    private var includedBinding: Binding<Bool> {
        Binding(
            get: { position?.included ?? false },
            set: { included in
                do { try projects.setMeasurementIncluded(id: positionID, included: included) }
                catch { onError(error.localizedDescription) }
            }
        )
    }

    private var weightBinding: Binding<Double> {
        Binding(
            get: { position?.weight ?? 0 },
            set: { weight in
                do { try projects.setMeasurementWeight(id: positionID, weight: weight) }
                catch { onError(error.localizedDescription) }
            }
        )
    }

    private func commitName() {
        do {
            try projects.renameMeasurement(id: positionID, to: nameDraft)
        } catch {
            onError(error.localizedDescription)
            if let position { nameDraft = position.name }
        }
    }

    private func formattedDB(_ value: Double?) -> String {
        guard let value else { return "—" }
        return String(format: "%.1f dB", value)
    }
}


// MARK: - PR43 advanced acoustic diagnostics UI

private struct RoomCorrectionAcousticDiagnosticsPanel: View {
    private enum Channel: String, CaseIterable, Identifiable {
        case left = "Left"
        case right = "Right"
        var id: String { rawValue }
    }

    private enum Metric: String, CaseIterable, Identifiable {
        case impulse = "Impulse"
        case step = "Step"
        case energyTime = "ETC"
        case energyDecay = "EDC"
        case groupDelay = "Group Delay"

        var id: String { rawValue }

        var description: String {
            switch self {
            case .impulse:
                return "Time-domain impulse response aligned so the measured direct arrival is 0 ms."
            case .step:
                return "Normalized integral of the impulse response, useful for observing settling and polarity behavior."
            case .energyTime:
                return "1 ms smoothed Energy Time Curve, normalized to the strongest measured energy."
            case .energyDecay:
                return "Schroeder reverse-integrated Energy Decay Curve, normalized to 0 dB at total captured energy."
            case .groupDelay:
                return "Group delay derived from the unwrapped measured transfer-function phase."
            }
        }
    }

    let analysis: RoomCorrectionMeasurementAnalysis

    @State private var expanded = false
    @State private var selectedChannel: Channel = .left
    @State private var selectedMetric: Metric = .impulse
    @State private var diagnostics: RoomCorrectionAcousticDiagnosticsPair?
    @State private var analysisError: String?

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            if expanded {
                VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
                    HStack(spacing: DesignSpacing.m.pt) {
                        Picker("Channel", selection: $selectedChannel) {
                            ForEach(Channel.allCases) { channel in
                                Text(channel.rawValue).tag(channel)
                            }
                        }
                        .pickerStyle(.segmented)
                        .fixedSize()

                        Picker("Diagnostic", selection: $selectedMetric) {
                            ForEach(Metric.allCases) { metric in
                                Text(metric.rawValue).tag(metric)
                            }
                        }
                        .pickerStyle(.menu)
                        .frame(minWidth: 180)
                    }

                    Text(selectedMetric.description)
                        .font(DesignType.caption.font)
                        .foregroundStyle(.secondary)

                    if let diagnostics {
                        diagnosticChart(diagnostics)
                    } else if let analysisError {
                        Label(analysisError, systemImage: "exclamationmark.triangle.fill")
                            .font(DesignType.caption.font)
                            .foregroundStyle(StatusLevel.problem.color)
                    } else {
                        ProgressView("Deriving acoustic diagnostics…")
                    }
                }
                .padding(.top, DesignSpacing.m.pt)
                .task(id: analysis.left.capturedAt) {
                    guard diagnostics == nil, analysisError == nil else { return }
                    let snapshot = analysis
                    let result: (RoomCorrectionAcousticDiagnosticsPair?, String?) = await Task.detached(priority: .utility) {
                        do {
                            let value = try RoomCorrectionAcousticDiagnosticsAnalyzer().analyze(snapshot)
                            return (Optional(value), nil)
                        } catch {
                            return (nil, error.localizedDescription)
                        }
                    }.value
                    diagnostics = result.0
                    analysisError = result.1
                }
            }
        } label: {
            Label("Advanced Acoustic Diagnostics", systemImage: "waveform.path.ecg.rectangle")
                .font(DesignType.label.font.weight(.semibold))
        }
    }

    @ViewBuilder
    private func diagnosticChart(
        _ pair: RoomCorrectionAcousticDiagnosticsPair
    ) -> some View {
        let channel = selectedChannel == .left ? pair.left : pair.right
        switch selectedMetric {
        case .impulse:
            RoomCorrectionDiagnosticLineChart(
                series: channel.impulse,
                xAxis: .time,
                yRange: -1.05 ... 1.05,
                timeWindowMilliseconds: -20 ... 300,
                yLabel: "Normalized amplitude"
            )
        case .step:
            RoomCorrectionDiagnosticLineChart(
                series: channel.step,
                xAxis: .time,
                yRange: -1.05 ... 1.05,
                timeWindowMilliseconds: -20 ... 300,
                yLabel: "Normalized step"
            )
        case .energyTime:
            RoomCorrectionDiagnosticLineChart(
                series: channel.energyTimeCurveDB,
                xAxis: .time,
                yRange: -80 ... 2,
                timeWindowMilliseconds: -20 ... 500,
                yLabel: "Energy · dB"
            )
        case .energyDecay:
            RoomCorrectionDiagnosticLineChart(
                series: channel.energyDecayDB,
                xAxis: .time,
                yRange: -80 ... 2,
                timeWindowMilliseconds: -20 ... 500,
                yLabel: "Decay · dB"
            )
        case .groupDelay:
            if let groupDelay = channel.groupDelayMilliseconds {
                RoomCorrectionDiagnosticLineChart(
                    series: groupDelay,
                    xAxis: .logFrequency,
                    yRange: nil,
                    timeWindowMilliseconds: nil,
                    yLabel: "Delay · ms"
                )
            } else {
                Text("Group delay is unavailable because this measurement does not contain phase data.")
                    .font(DesignType.caption.font)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

struct RoomCorrectionDiagnosticLineChart: View {
    enum XAxis: Equatable {
        case time
        case logFrequency
    }

    let series: RoomCorrectionDiagnosticSeries
    let xAxis: XAxis
    let yRange: ClosedRange<Double>?
    let timeWindowMilliseconds: ClosedRange<Double>?
    let yLabel: String

    private var displayPoints: [(x: Double, y: Double)] {
        zip(series.x, series.y).compactMap { x, y in
            guard x.isFinite, y.isFinite else { return nil }
            if let timeWindowMilliseconds,
               !timeWindowMilliseconds.contains(x) {
                return nil
            }
            if xAxis == .logFrequency, x <= 0 { return nil }
            return (x, y)
        }
    }

    var body: some View {
        let points = displayPoints
        let resolvedY = resolvedYRange(points)
        VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
            Canvas { context, size in
                guard points.count >= 2 else { return }
                let xValues = points.map { transformedX($0.x) }
                guard let xMin = xValues.min(), let xMax = xValues.max(), xMax > xMin else { return }
                let yMin = resolvedY.lowerBound
                let yMax = resolvedY.upperBound
                guard yMax > yMin else { return }

                var path = Path()
                for index in points.indices {
                    let px = (xValues[index] - xMin) / (xMax - xMin) * size.width
                    let py = size.height - (points[index].y - yMin) / (yMax - yMin) * size.height
                    let point = CGPoint(x: px, y: py)
                    if index == points.startIndex {
                        path.move(to: point)
                    } else {
                        path.addLine(to: point)
                    }
                }
                context.stroke(path, with: .color(.accentColor), lineWidth: 1.5)
            }
            .frame(height: 230)
            .background(.quaternary.opacity(0.14), in: .rect(cornerRadius: DesignRadius.medium.pt))

            HStack {
                Text(xAxis == .time ? "Time · ms" : "Frequency · Hz (log)")
                Spacer()
                Text(yLabel)
            }
            .font(DesignType.caption.font)
            .foregroundStyle(.secondary)
        }
    }

    private func transformedX(_ value: Double) -> Double {
        switch xAxis {
        case .time: return value
        case .logFrequency: return log10(value)
        }
    }

    private func resolvedYRange(_ points: [(x: Double, y: Double)]) -> ClosedRange<Double> {
        if let yRange { return yRange }
        let values = points.map(\.y).sorted()
        guard let minimum = values.first, let maximum = values.last else { return -1 ... 1 }
        if abs(maximum - minimum) < 1.0e-9 {
            return (minimum - 1) ... (maximum + 1)
        }
        // Robust plotting prevents isolated phase-derivative spikes from making
        // the useful group-delay structure unreadable while preserving the data.
        let lowIndex = min(values.count - 1, Int(Double(values.count - 1) * 0.02))
        let highIndex = min(values.count - 1, Int(Double(values.count - 1) * 0.98))
        let low = values[lowIndex]
        let high = values[max(lowIndex, highIndex)]
        let span = max(high - low, 1.0e-6)
        return (low - span * 0.08) ... (high + span * 0.08)
    }
}
