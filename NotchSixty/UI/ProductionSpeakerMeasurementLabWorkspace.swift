import SwiftUI
import UniformTypeIdentifiers

private struct SpeakerMeasurementLabExportDocument: FileDocument {
    static var readableContentTypes: [UTType] {
        [.json, .plainText, .data]
    }

    var data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(
        configuration: WriteConfiguration
    ) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

struct ProductionSpeakerMeasurementLabWorkspace: View {
    var engine: AudioIOEngine
    @ObservedObject var microphone: RoomCorrectionCalibrationController
    @ObservedObject var profiles: ProductProfileController
    var roomCorrectionProjects: RoomCorrectionProjectController?
    var multichannelCalibration: MultichannelCalibrationController?
    @StateObject private var lab: SpeakerMeasurementLabController
    @StateObject private var alignment:
        CoherentSubwooferAlignmentGuidedController

    private let store = SpeakerMeasurementLabSessionStore()
    private let reportBuilder = SpeakerMeasurementLabReportBuilder()
    private let exporter = SpeakerMeasurementLabReportExporter()
    private let fullFidelityExporter =
        SpeakerMeasurementLabFullFidelityExporter()
    private let driverCommissioningStore =
        ProtectedDriverCommissioningDraftStore()

    @State private var draft = SpeakerMeasurementLabProtocolDraft()
    @State private var tab: SpeakerMeasurementLabTab = .measure
    @State private var queuedProtocols: [SpeakerMeasurementLabProtocol] = []
    @State private var sharedReferenceEnabled = false
    @State private var referenceInputChannel = 2
    @State private var referenceMinimumSNRDB = 35.0
    @State private var recentSessions: [SpeakerMeasurementLabSession] = []
    @State private var actionError: String?
    @State private var exportDocument: SpeakerMeasurementLabExportDocument?
    @State private var exportContentType: UTType = .json
    @State private var exportFilename = "notch-sixty-speaker-lab"
    @State private var showingExporter = false
    @State private var selectedDetailedCaptureID: UUID?
    @State private var driverCommissioningDraft:
        ProtectedDriverCommissioningDraft?
    @State private var driverCommissioningMessage: String?
    @State private var legacyCommissioningDraft:
        ProtectedDriverLegacyCommissioningDraft?

    init(
        engine: AudioIOEngine,
        microphone: RoomCorrectionCalibrationController,
        profiles: ProductProfileController,
        roomCorrectionProjects: RoomCorrectionProjectController? = nil,
        multichannelCalibration: MultichannelCalibrationController? = nil
    ) {
        self.roomCorrectionProjects = roomCorrectionProjects
        self.multichannelCalibration = multichannelCalibration
        self.engine = engine
        _microphone = ObservedObject(wrappedValue: microphone)
        _profiles = ObservedObject(wrappedValue: profiles)
        _lab = StateObject(
            wrappedValue: SpeakerMeasurementLabController(
                engine: engine,
                profiles: profiles,
                microphone: microphone
            )
        )
        _alignment = StateObject(
            wrappedValue:
                CoherentSubwooferAlignmentGuidedController(
                    profileStore: profiles
                )
        )
    }

    var body: some View {
        ProductionPageContainer {
            VStack(alignment: .leading, spacing: DesignSpacing.xl.pt) {
                header
                tabPicker
                if tab == .analysis {
                    analysisTabView
                } else {
                    if tab == .advanced {
                        advancedNote
                    }
                    environmentCard
                    ProductionMeasurementDriverTypeCard(
                        profiles: profiles, measuring: lab.state == .measuring || lab.state == .analyzing, includesOneDevice: true)
                    if tab == .measure {
                        levelAndNoiseSection
                    }
                    protocolComposerCard
                    sessionCard
                    reportCard
                    if FeatureFlags().isEnabled(.distortionVsLevel), let session = lab.session,
                       !session.levelSeriesIDs.isEmpty {
                        ProductionSpeakerLabLevelSeriesCard(
                            engine: engine, session: session,
                            clearProtectionStop: { try lab.clearProtectionStop(seriesID: $0) })
                    }
                    if tab == .advanced {
                        protectedDriverCommissioningCard
                    } else {
                        coherentAlignmentCard
                    }
                    historyCard
                }

                if let error = actionError
                    ?? alignment.lastErrorDescription
                    ?? lab.lastErrorDescription
                    ?? microphone.lastErrorDescription {
                    Label(
                        error,
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(DesignType.label.font)
                    .foregroundStyle(StatusLevel.problem.color)
                    .selectableText(error)
                    .padding(DesignSpacing.l.pt)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        .red.opacity(0.08),
                        in: RoundedRectangle(cornerRadius: DesignRadius.medium.pt)
                    )
                }
            }
        }
        .task {
            microphone.prepareForUse()
            refreshRecentSessions()
        }
        .task(id: lab.state) {
            guard lab.state == .measuring else { return }
            while !Task.isCancelled && lab.state == .measuring {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled else { break }
                do {
                    if try await lab.finishMeasurementIfComplete() {
                        refreshRecentSessions()
                        break
                    }
                } catch {
                    actionError = error.localizedDescription
                    break
                }
            }
        }
        .task(id: lab.session?.modifiedAt) {
            refreshRecentSessions()
            loadDriverCommissioningDraft()
            reconcileDetailedExportCapture()
        }
        .task(id: profiles.selectedSystemProfileID) {
            loadDriverCommissioningDraft()
        }
        .fileExporter(
            isPresented: $showingExporter,
            document: exportDocument,
            contentType: exportContentType,
            defaultFilename: exportFilename
        ) { result in
            if case .failure(let error) = result {
                actionError = error.localizedDescription
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
            HStack {
                VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
                    Text(
                        "Source-specific acoustic diagnostics, protected-driver measurement, and authenticated mains/sub timing evidence."
                    )
                    .foregroundStyle(.secondary)
                }
                Spacer()
                Label(
                    "MEASURE → REVIEW → VERIFY",
                    systemImage: "checkmark.shield"
                )
                    .font(DesignType.caption.font.bold())
                    .tracking(1.0)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, DesignSpacing.m.pt)
                    .padding(.vertical, DesignSpacing.s.pt)
                    .background(.quaternary, in: Capsule())
            }

            Text(
                "Lab analyses never mutate DSP on their own. Coherent Sub Alignment below can turn authenticated Main/Sub timing evidence into an explicit reviewed transaction, followed by mandatory fresh measured verification."
            )
            .font(DesignType.caption.font)
            .foregroundStyle(.secondary)
        }
    }

    private var environmentCard: some View {
        GroupBox("Measurement Environment") {
            VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
                HStack(spacing: DesignSpacing.xl.pt) {
                    status("System", profiles.selectedSystemProfileName)
                    status(
                        "Output",
                        engine.measurementOutputDevice?.name ?? "Not selected"
                    )
                    status(
                        "Rate",
                        engine.measurementOutputDevice.map {
                            String(
                                format: "%.1f kHz",
                                $0.nominalSampleRate / 1_000
                            )
                        } ?? "—"
                    )
                    status(
                        "DSP",
                        engine.lifecycleState.rawValue.capitalized
                    )
                }
                HStack(spacing: DesignSpacing.xl.pt) {
                    status(
                        "Microphone",
                        microphone.selectedInputDevice?.name
                            ?? "Not selected"
                    )
                    status(
                        "Mic Channel",
                        "\(microphone.selectedInputChannelIndex + 1)"
                    )
                    status(
                        "Calibration",
                        microphone.microphoneCalibration?.sourceName
                            ?? "None"
                    )
                }
                Text(
                    "Normal DSP playback must be stopped for every sweep. The Lab revalidates routing, crossover/limiter protection and reference-clock requirements immediately before acquisition."
                )
                .font(DesignType.caption.font)
                .foregroundStyle(.secondary)
            }
            .padding(DesignSpacing.s.pt)
        }
    }

    private var tabPicker: some View {
        Picker("Speaker lab views", selection: $tab) {
            ForEach(SpeakerMeasurementLabTab.allCases) { tab in
                Text(tab.title).tag(tab)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(maxWidth: 320)
        .onChange(of: tab) { _, tab in
            if !tab.modes.contains(draft.mode), let first = tab.modes.first {
                draft.applyModeDefaults(first)
            }
        }
    }

    /// E24 S4b: the level-setting tools every measurement uses (design note 9, Q6).
    private var levelAndNoiseSection: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
            Text("Level and noise").font(DesignType.sectionTitle.font.bold())
            Text("Check the room noise and set the microphone and playback level before a sweep. The Generator plays through the live correction when one is active.")
                .font(DesignType.label.font).foregroundStyle(.secondary)
            MeasurementRTASPLCard(microphone: microphone)
            MeasurementGeneratorCard(engine: engine, profiles: profiles, microphone: microphone)
        }
    }

    @ViewBuilder private var analysisTabView: some View {
        if let projects = roomCorrectionProjects, let multi = multichannelCalibration {
            ObservedBox(object: projects) { projects in
                ObservedBox(object: multi) { multi in
                    analysisTab(
                        positions: projects.positions, sweep: projects.project?.sweep,
                        measurements: multi.measurements, seats: multi.seats)
                }
            }
        } else if let projects = roomCorrectionProjects {
            ObservedBox(object: projects) { projects in
                analysisTab(positions: projects.positions, sweep: projects.project?.sweep, measurements: [], seats: [])
            }
        } else {
            analysisTab(positions: [], sweep: nil, measurements: [], seats: [])
        }
    }

    private func analysisTab(
        positions: [RoomCorrectionMeasurementPosition], sweep: RoomCorrectionSweepSettings?,
        measurements: [MultichannelCalibrationMeasurement], seats: [MultichannelCalibrationSeat]
    ) -> some View {
        var sources: [MeasurementAnalysisSource] = []
        if let capture = lab.session?.captures.last { sources.append(.speakerLab(capture)) }
        if let position = positions.last {
            if !position.left.impulseResponse.isEmpty { sources.append(.roomCorrection(position: position, left: true, sweep: sweep)) }
            if !position.right.impulseResponse.isEmpty { sources.append(.roomCorrection(position: position, left: false, sweep: sweep)) }
        }
        if let measurement = measurements.last {
            sources.append(.multichannel(measurement, seatName: seats.first { $0.id == measurement.seatID }?.name))
        }
        return MeasurementAnalysisTab(
            liveSources: sources, latestCapture: lab.session?.captures.last, projects: roomCorrectionProjects,
            equalizerBands: engine.stereoEQConfiguration.editableBands,
            outputSampleRate: engine.measurementOutputDevice?.nominalSampleRate ?? 48_000,
            movingMic: MovingMicCaptureLauncher(engine: engine, profiles: profiles, calibration: microphone),
            musicTake: multichannelCalibration.map {
                MusicTakeLauncher(engine: engine, profiles: profiles, calibration: microphone, campaign: $0)
            })
    }

    private var advancedNote: some View {
        Text(
            "Off-axis directivity and per-driver near-field captures. To compare toe-in angles from on- and off-axis captures, use Room Advisor → Measurement-Informed Toe-In, which needs the saved room geometry."
        )
        .font(DesignType.label.font)
        .foregroundStyle(.secondary)
    }

    private var protocolComposerCard: some View {
        GroupBox(FeatureFlags().isEnabled(.systemPages) ? "Measurement plan" : "Protocol Composer") {
            VStack(alignment: .leading, spacing: DesignSpacing.l.pt) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Queue measurement protocols")
                        .font(DesignType.sectionTitle.font)
                    Spacer()
                    Text("\(queuedProtocols.count) queued")
                        .font(DesignType.caption.font.bold())
                        .foregroundStyle(.secondary)
                }

                Grid(
                    alignment: .leading,
                    horizontalSpacing: 14,
                    verticalSpacing: 10
                ) {
                    GridRow {
                        Text("Mode")
                        Picker(
                            "Mode",
                            selection: Binding(
                                get: { draft.mode.rawValue },
                                set: { value in
                                    guard let mode =
                                        SpeakerMeasurementLabMode(
                                            rawValue: value
                                        ) else { return }
                                    draft.applyModeDefaults(mode)
                                    // E38 I15 S36: a per-driver series exists only with `e38.imd`.
                                    if mode == .driverNearField && !FeatureFlags().isEnabled(.imd) {
                                        draft.measuresDistortionVsLevel = false
                                    }
                                }
                            )
                        ) {
                            ForEach(
                                tab.modes,
                                id: \.rawValue
                            ) { mode in
                                Text(modeTitle(mode))
                                    .tag(mode.rawValue)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 280)
                    }

                    GridRow {
                        Text("Name")
                        TextField("Protocol name", text: $draft.name)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 320)
                    }

                    targetEditor

                    GridRow {
                        Text("Distance")
                        HStack {
                            TextField(
                                "Meters",
                                value: $draft.distanceMeters,
                                format: .number.precision(
                                    .fractionLength(2)
                                )
                            )
                            .frame(width: 90)
                            Text("m")
                                .foregroundStyle(.secondary)
                        }
                    }

                    if draft.mode == .wholeSpeakerOffAxis {
                        GridRow {
                            Text("Angles")
                            HStack {
                                Text("H")
                                TextField(
                                    "H",
                                    value:
                                        $draft.horizontalAngleDegrees,
                                    format: .number.precision(
                                        .fractionLength(0)
                                    )
                                )
                                .frame(width: 70)
                                Text("°  V")
                                TextField(
                                    "V",
                                    value:
                                        $draft.verticalAngleDegrees,
                                    format: .number.precision(
                                        .fractionLength(0)
                                    )
                                )
                                .frame(width: 70)
                                Text("°")
                            }
                        }
                    }

                    GridRow {
                        Text("Repeats")
                        Stepper(
                            "\(draft.repeatCount)",
                            value: $draft.repeatCount,
                            in: SpeakerMeasurementLabRequest
                                .minimumRepeatCount...10
                        )
                    }

                    excitationEditor

                    if draft.mode == .subwooferNearField {
                        GridRow {
                            Text("Component")
                            HStack {
                                Picker(
                                    "Component",
                                    selection: Binding(
                                        get: {
                                            draft.nearFieldComponentKind
                                                .rawValue
                                        },
                                        set: { value in
                                            if let kind =
                                                SpeakerMeasurementLabNearFieldComponentKind(
                                                    rawValue: value
                                                ) {
                                                draft.nearFieldComponentKind =
                                                    kind
                                            }
                                        }
                                    )
                                ) {
                                    ForEach(
                                        SpeakerMeasurementLabNearFieldComponentKind
                                            .allCases,
                                        id: \.rawValue
                                    ) { kind in
                                        Text(componentTitle(kind))
                                            .tag(kind.rawValue)
                                    }
                                }
                                .labelsHidden()
                                .frame(minWidth: 150)
                                TextField(
                                    "Optional label",
                                    text:
                                        $draft.nearFieldComponentLabel
                                )
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 180)
                            }
                        }
                    }
                }

                HStack(spacing: DesignSpacing.m.pt) {
                    Button("Add Protocol") {
                        actionError = nil
                        do {
                            queuedProtocols.append(
                                contentsOf: try draft.makeProtocols()
                            )
                        } catch {
                            actionError = error.localizedDescription
                        }
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(!canAddDraft)

                    Button("Clear Queue", role: .destructive) {
                        queuedProtocols.removeAll()
                    }
                    .disabled(queuedProtocols.isEmpty)

                    Spacer()

                    if draft.mode == .coherentMainsSubTiming {
                        Label(
                            "Adds linked Main + Sub legs",
                            systemImage: "link"
                        )
                        .font(DesignType.caption.font)
                        .foregroundStyle(.secondary)
                    }
                }

                if !queuedProtocols.isEmpty {
                    Divider()
                    VStack(spacing: DesignSpacing.s.pt) {
                        ForEach(queuedProtocols) { item in
                            HStack(spacing: DesignSpacing.m.pt) {
                                Image(
                                    systemName:
                                        modeIcon(item.request.mode)
                                )
                                VStack(
                                    alignment: .leading,
                                    spacing: 2
                                ) {
                                    Text(item.name)
                                        .font(DesignType.label.font.bold())
                                    Text(protocolSummary(item))
                                        .font(DesignType.caption.font)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(
                                    "\(item.request.repeatCount)×"
                                )
                                .font(DesignType.caption.font.monospacedDigit())
                                Button {
                                    queuedProtocols.removeAll {
                                        $0.id == item.id
                                    }
                                } label: {
                                    Image(systemName: "xmark.circle")
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.vertical, DesignSpacing.xs.pt)
                        }
                    }
                }

                Divider()

                Toggle(
                    "Simultaneous shared-time electrical reference",
                    isOn: $sharedReferenceEnabled
                )
                .toggleStyle(.switch)

                if sharedReferenceEnabled {
                    HStack(spacing: DesignSpacing.l.pt) {
                        LabeledContent("Reference Input Channel") {
                            Stepper(
                                "\(referenceInputChannel)",
                                value: $referenceInputChannel,
                                in: 1...64
                            )
                        }
                        LabeledContent("Minimum Reference SNR") {
                            HStack {
                                Slider(
                                    value: $referenceMinimumSNRDB,
                                    in: 20...80,
                                    step: 1
                                )
                                .designSlider("Minimum reference SNR", value: referenceMinimumSNRDB, unit: .db)
                                .frame(width: 150)
                                Text(
                                    "\(referenceMinimumSNRDB, specifier: "%.0f") dB"
                                )
                                .monospacedDigit()
                            }
                        }
                    }
                    Text(
                        "The reference must be a different input channel on the same physical ADC as the microphone. Coherent Main/Sub protocols require this option."
                    )
                    .font(DesignType.caption.font)
                    .foregroundStyle(.secondary)
                }

                Button("Start New Lab Session") {
                    startNewSession()
                }
                .buttonStyle(.glassProminent)
                .disabled(
                    queuedProtocols.isEmpty
                        || lab.state == .measuring
                        || lab.state == .analyzing
                        || (queuedProtocols.contains {
                            $0.request.mode == .coherentMainsSubTiming
                        } && !sharedReferenceEnabled)
                )
            }
            .padding(DesignSpacing.s.pt)
        }
    }

    @ViewBuilder
    private var targetEditor: some View {
        switch draft.mode {
        case .wholeSpeakerOnAxis, .wholeSpeakerOffAxis:
            GridRow {
                Text("Speaker")
                speakerPicker
            }
        case .subwooferNearField:
            GridRow {
                Text("Subwoofer")
                subwooferPicker
            }
        case .protectedDriverNearField:
            GridRow {
                Text("Driver")
                routedWayPicker
            }
        case .driverNearField:
            GridRow {
                Text("Driver")
                routedWayPicker
            }
        case .coherentMainsSubTiming:
            GridRow {
                Text("Main / Sub")
                HStack {
                    speakerPicker
                    subwooferPicker
                }
            }
        }
    }

    /// The routed ways of the selected system (its stored routing, which is what the lab sweeps).
    @ViewBuilder
    private var routedWayPicker: some View {
        let routing = profiles.labSpeakerRouting ?? engine.speakerRoutingConfiguration
        let choices = routing.map(SpeakerRoutingEditorModel.driverChoices) ?? []
        if choices.isEmpty {
            Text("Add a speaker with ways in the routing editor first.").foregroundStyle(.secondary)
        } else {
            Picker("Driver", selection: $draft.routedWayID) {
                Text("Choose a driver").tag(UUID?.none)
                ForEach(choices) { Text($0.title).tag(UUID?.some($0.wayID)) }
            }
            .labelsHidden().frame(minWidth: 220)
            speakerPicker
        }
    }

    private var speakerPicker: some View {
        Picker(
            "Speaker",
            selection: Binding(
                get: { draft.speakerRole.rawValue },
                set: { value in
                    if let role = OutputProgramRole(rawValue: value) {
                        draft.speakerRole = role
                    }
                }
            )
        ) {
            ForEach(speakerRoles, id: \.rawValue) { role in
                Text(role.displayName).tag(role.rawValue)
            }
        }
        .labelsHidden()
        .frame(width: 190)
    }

    private var subwooferPicker: some View {
        Picker(
            "Subwoofer",
            selection: $draft.subwooferIndex
        ) {
            ForEach(subwooferIndices, id: \.self) { index in
                Text("Sub \(index + 1)").tag(index)
            }
        }
        .labelsHidden()
        .frame(minWidth: 120)
    }

    @ViewBuilder
    private var excitationEditor: some View {
        let forced =
            draft.mode == .protectedDriverNearField
            || draft.mode == .driverNearField
            || draft.mode == .coherentMainsSubTiming
        // E38 I15 S36 (`e38.imd`): a routed way's driver capture can step the level through its protected render too.
        let seriesMode = draft.mode == .wholeSpeakerOnAxis
            || (draft.mode == .driverNearField && FeatureFlags().isEnabled(.imd))
        if FeatureFlags().isEnabled(.distortionVsLevel), seriesMode {
            GridRow {
                Text("Distortion vs level")
                ViewThatFits(in: .horizontal) {
                    HStack { distortionVsLevelToggle; distortionVsLevelNote }
                    VStack(alignment: .leading) { distortionVsLevelToggle; distortionVsLevelNote }
                }
            }
        }
        if !(FeatureFlags().isEnabled(.distortionVsLevel) && draft.measuresDistortionVsLevel) {
        GridRow {
            Text("Excitation")
            HStack {
                if !forced {
                    Toggle(
                        "Explicit",
                        isOn: $draft.usesExplicitExcitationLevel
                    )
                    .toggleStyle(.switch)
                } else {
                    Label(
                        "Explicit required",
                        systemImage: "lock.shield"
                    )
                    .font(DesignType.caption.font)
                }
                if forced || draft.usesExplicitExcitationLevel {
                    Slider(
                        value: $draft.excitationLevelDBFS,
                        in: -48...(-12),
                        step: 1
                    )
                    .designSlider("Excitation level", value: draft.excitationLevelDBFS, unit: .dbfs)
                    .frame(width: 190)
                    Text(
                        "\(draft.excitationLevelDBFS, specifier: "%.0f") dBFS"
                    )
                    .monospacedDigit()
                } else {
                    Text("Use measurement default")
                        .font(DesignType.caption.font)
                        .foregroundStyle(.secondary)
                }
            }
        }
        }
    }

    /// E11 S12: one protocol per planned level, played lowest first, stopping at the owner's limits.
    private var distortionVsLevelToggle: some View {
        Toggle("Step the level", isOn: $draft.measuresDistortionVsLevel)
            .toggleStyle(.switch)
    }

    private var distortionVsLevelNote: some View {
        Text(SpeakerLabLevelSeriesText.planSummary(.standard))
            .font(DesignType.caption.font)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var sessionCard: some View {
        GroupBox("Lab Session") {
            if let session = lab.session {
                VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
                    HStack(spacing: DesignSpacing.xl.pt) {
                        status(
                            "Session",
                            String(session.id.uuidString.prefix(8))
                        )
                        if let progress = lab.progress {
                            status(
                                "Captures",
                                "\(progress.completedCaptureCount) / \(progress.requiredCaptureCount)"
                            )
                            status(
                                "Protocols",
                                "\(progress.completedProtocolCount) / \(progress.requiredProtocolCount)"
                            )
                        }
                        status(
                            "Reference",
                            session.sharedClockReferenceConfiguration == nil
                                ? "Off" : "Configured"
                        )
                        status("State", lab.state.rawValue.capitalized)
                    }

                    if let progress = lab.progress {
                        ProgressView(value: progress.fractionComplete)
                    }

                    if let step = lab.activeOrNextStep {
                        VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
                            Text(
                                lab.state == .measuring
                                    ? "Measuring \(step.labProtocol.name)"
                                    : "Next: \(step.labProtocol.name)"
                            )
                            .font(DesignType.label.font.bold())
                            Text(step.instruction)
                                .font(DesignType.caption.font)
                                .foregroundStyle(.secondary)
                        }
                    } else if lab.progress?.complete == true {
                        Label(
                            "All queued Lab protocols are complete.",
                            systemImage: "checkmark.circle.fill"
                        )
                        .foregroundStyle(StatusLevel.good.color)
                    }

                    if lab.state == .measuring {
                        ProgressView(value: lab.activeMeasurementProgress) {
                            Text("Current Lab sweep")
                        }
                    }

                    HStack(spacing: DesignSpacing.m.pt) {
                        Button("Measure Next Repeat") {
                            actionError = nil
                            do {
                                try lab.beginNextMeasurement()
                            } catch {
                                actionError = error.localizedDescription
                            }
                        }
                        .buttonStyle(.glassProminent)
                        .disabled(!lab.canBeginMeasurement)

                        if lab.state == .measuring
                            || lab.state == .analyzing {
                            Button("Cancel") {
                                lab.cancelMeasurement()
                            }
                        }
                    }
                    MeasurementReadinessNote(readiness: lab.readiness, playbackNotice: lab.playbackNotice)

                    Divider()

                    ForEach(session.protocols) { item in
                        let captured = session.captures.filter {
                            $0.protocolID == item.id
                        }.count
                        HStack {
                            VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
                                Text(item.name)
                                    .font(DesignType.label.font.bold())
                                Text(protocolSummary(item))
                                    .font(DesignType.caption.font)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(
                                "\(captured) / \(item.request.repeatCount)"
                            )
                            .font(DesignType.caption.font.monospacedDigit())
                            if captured > 0
                                && lab.state != .measuring
                                && lab.state != .analyzing {
                                Button("Retry Latest") {
                                    actionError = nil
                                    do {
                                        try lab.retryLatestCapture(
                                            protocolID: item.id
                                        )
                                    } catch {
                                        actionError =
                                            error.localizedDescription
                                    }
                                }
                                .font(DesignType.caption.font)
                            }
                        }
                        .padding(.vertical, DesignSpacing.xs.pt)
                    }

                    if let blocked =
                            lab.activeCapabilityPlan?.blockReasons.first {
                        Label(
                            blocked.message,
                            systemImage: "lock.shield"
                        )
                        .font(DesignType.caption.font)
                        .foregroundStyle(StatusLevel.attention.color)
                    }
                }
                .padding(DesignSpacing.s.pt)
            } else {
                Text(
                    "No active Lab session. Compose one above or resume a recent session."
                )
                .foregroundStyle(.secondary)
                .padding(DesignSpacing.s.pt)
            }
        }
    }

    private var reportCard: some View {
        GroupBox(FeatureFlags().isEnabled(.systemPages) ? "Results and export" : "Analysis & Export") {
            if let report = currentReport {
                VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
                    HStack(spacing: DesignSpacing.xl.pt) {
                        status(
                            "Protocols",
                            "\(report.protocolSummaries.count)"
                        )
                        status(
                            "Captures",
                            "\(report.captureSummaries.count)"
                        )
                        status(
                            "Analyses",
                            "\(report.analysisSummaries.filter(\.available).count) / \(report.analysisSummaries.count)"
                        )
                        status(
                            "Deploy",
                            report.canDeploy ? "Allowed" : "Never"
                        )
                    }

                    ForEach(
                        Array(report.analysisSummaries.enumerated()),
                        id: \.offset
                    ) { _, analysis in
                        VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
                            HStack {
                                Label(
                                    analysis.title,
                                    systemImage: analysis.available
                                        ? "checkmark.circle.fill"
                                        : "exclamationmark.circle"
                                )
                                .font(DesignType.label.font.bold())
                                .foregroundStyle(
                                    analysis.available
                                        ? .green : .secondary
                                )
                                Spacer()
                                Text(
                                    (
                                        analysis.kind == .protectedDriverOptimization
                                            || analysis.kind == .protectedDriverTiming
                                            || analysis.kind == .protectedDriverCrossoverSum
                                    )
                                        ? (analysis.available ? "REVIEW ONLY" : "UNQUALIFIED")
                                        : (analysis.available ? "AVAILABLE" : "UNAVAILABLE")
                                )
                                .font(DesignType.caption.font.bold())
                                .foregroundStyle(.secondary)
                            }
                            if !analysis.metrics.isEmpty {
                                LazyVGrid(
                                    columns: [GridItem(.adaptive(minimum: 180), spacing: DesignSpacing.m.pt)],
                                    alignment: .leading,
                                    spacing: 10
                                ) {
                                    ForEach(
                                        Array(analysis.metrics.enumerated()),
                                        id: \.offset
                                    ) { _, metric in
                                        status(metric.name, metric.value)
                                    }
                                }
                            }
                            ForEach(analysis.warnings, id: \.self) { warning in
                                Text(warning)
                                    .font(DesignType.caption.font)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(DesignSpacing.m.pt)
                        .background(
                            .quaternary.opacity(0.45),
                            in: RoundedRectangle(cornerRadius: DesignRadius.small.pt)
                        )
                    }

                    Divider()

                    if FeatureFlags().isEnabled(.systemPages) {
                        exportMenu
                    } else {
                    Text("Compact Report")
                        .font(DesignType.label.font.bold())

                    HStack(spacing: DesignSpacing.m.pt) {
                        Button("Export Compact JSON") {
                            prepareExport(json: true)
                        }
                        Button("Export Compact CSV") {
                            prepareExport(json: false)
                        }
                    }

                    Text(
                        "Compact exports intentionally exclude raw impulse arrays and full transfer grids."
                    )
                    .font(DesignType.caption.font)
                    .foregroundStyle(.secondary)

                    Divider()

                    Text("Full-Fidelity Data")
                        .font(DesignType.label.font.bold())

                    HStack(spacing: DesignSpacing.m.pt) {
                        Button("Export Full JSON") {
                            prepareFullJSONExport()
                        }
                        Button("Export Transfer CSV") {
                            prepareTransferCSVExport()
                        }
                        .disabled(
                            lab.session?.captures.isEmpty != false
                        )
                        Button("Export Impulse CSV") {
                            prepareImpulseCSVExport()
                        }
                        .disabled(
                            lab.session?.captures.isEmpty != false
                        )
                    }

                    if let session = lab.session,
                       !session.captures.isEmpty {
                        Picker(
                            "Capture",
                            selection: $selectedDetailedCaptureID
                        ) {
                            ForEach(session.captures) { capture in
                                Text(
                                    detailedCaptureLabel(
                                        capture,
                                        session: session
                                    )
                                )
                                .tag(Optional(capture.id))
                            }
                        }
                        .pickerStyle(.menu)
                        .frame(maxWidth: 430)

                        HStack(spacing: DesignSpacing.m.pt) {
                            Button("Export Capture FRD") {
                                prepareCaptureFRDExport()
                            }
                            Button("Export Impulse WAV") {
                                prepareCaptureWAVExport()
                            }
                        }
                    }

                    Text(
                        "Full-fidelity export preserves every captured impulse sample and transfer-function bin plus the session's routing, microphone-calibration, protected-path and shared-clock provenance. Exports remain measurement-only and cannot Deploy or establish physical acceptance."
                    )
                    .font(DesignType.caption.font)
                    .foregroundStyle(.secondary)
                    }
                }
                .padding(DesignSpacing.s.pt)
            } else {
                Text(
                    "Analysis summaries appear after a valid Lab session exists."
                )
                .foregroundStyle(.secondary)
                .padding(DesignSpacing.s.pt)
            }
        }
    }

    /// E12 S18: the seven export buttons as one menu (`e12.system-pages`). Same actions, same enabled rules.
    private var exportMenu: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
            Menu("Export") {
                Section("Summary") {
                    Button("Summary as JSON") { prepareExport(json: true) }
                    Button("Summary as CSV") { prepareExport(json: false) }
                }
                Section("Everything captured") {
                    Button("All data as JSON") { prepareFullJSONExport() }
                    Button("Transfer function as CSV") { prepareTransferCSVExport() }
                        .disabled(lab.session?.captures.isEmpty != false)
                    Button("Impulse response as CSV") { prepareImpulseCSVExport() }
                        .disabled(lab.session?.captures.isEmpty != false)
                }
                if lab.session?.captures.isEmpty == false {
                    Section("Selected capture") {
                        Button("Frequency response (FRD)") { prepareCaptureFRDExport() }
                        Button("Impulse response (WAV)") { prepareCaptureWAVExport() }
                    }
                }
            }
            .fixedSize()
            .accessibilityIdentifier("measure.lab.exportMenu")
            if let session = lab.session, !session.captures.isEmpty {
                Picker("Capture", selection: $selectedDetailedCaptureID) {
                    ForEach(session.captures) { capture in
                        Text(detailedCaptureLabel(capture, session: session)).tag(Optional(capture.id))
                    }
                }
                .pickerStyle(.menu)
                .frame(maxWidth: 430)
            }
            Text("The summary leaves out the raw impulse arrays and full transfer grids. Exports are measurement-only: they cannot deploy a correction.")
                .font(DesignType.caption.font)
                .foregroundStyle(.secondary)
        }
    }

    static let groupDraftNotice =
        "These speakers play through several output devices, and a crossover draft cannot be prepared or verified for them yet. "
        + "You can still measure each driver here; set the crossover in the routing editor on the Speakers page."

    private var protectedDriverCommissioningCard: some View {
        GroupBox(FeatureFlags().isEnabled(.systemPages) ? "Per-driver set-up preview" : "Per-Driver Commissioning Preview") {
            VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
                HStack(alignment: .top, spacing: DesignSpacing.l.pt) {
                    VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
                        Text("Protected driver optimizer")
                            .font(DesignType.sectionTitle.font)
                        Text(
                            "Build an exact state-bound preview from qualified protected Low/Mid/High measurements. This remote draft snapshots rollback state but cannot Apply until a real combined-driver verification and hardware acceptance exist."
                        )
                        .font(DesignType.caption.font)
                        .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(
                        driverCommissioningDraft == nil
                            ? "NO DRAFT" : "HARDWARE BLOCKED"
                    )
                    .font(DesignType.caption.font.bold())
                    .tracking(0.8)
                    .padding(.horizontal, DesignSpacing.s.pt)
                    .padding(.vertical, DesignSpacing.xs.pt)
                    .background(.quaternary, in: Capsule())
                }

                if engine.activeOutputGroup != nil {
                    Label(Self.groupDraftNotice, systemImage: "info.circle.fill")
                        .font(DesignType.label.font)
                        .selectableText(Self.groupDraftNotice)
                }

                HStack(spacing: DesignSpacing.m.pt) {
                    Button("Prepare Commissioning Draft") {
                        actionError = nil
                        driverCommissioningMessage = nil
                        do {
                            guard let session = lab.session,
                                  let profile =
                                    profiles.selectedSystemProfile else {
                                throw ProtectedDriverCommissioningError
                                    .invalidSession
                            }
                            let prepared =
                                try ProtectedDriverCommissioningPlanner()
                                    .draft(
                                        profile: profile,
                                        session: session
                                    )
                            try driverCommissioningStore.save(prepared)
                            driverCommissioningDraft = prepared
                            driverCommissioningMessage =
                                "Draft saved. No DSP was changed."
                        } catch {
                            driverCommissioningDraft = nil
                            driverCommissioningMessage =
                                error.localizedDescription
                        }
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(
                        engine.activeOutputGroup != nil
                            || lab.progress?.complete != true
                            || profiles.selectedSystemProfile == nil
                            || engine.lifecycleState != .idle
                    )

                    if let draft = driverCommissioningDraft {
                        Button("Check Current State") {
                            actionError = nil
                            do {
                                guard let profile =
                                    profiles.selectedSystemProfile else {
                                    throw ProtectedDriverCommissioningError
                                        .playbackSystemMismatch
                                }
                                try ProtectedDriverCommissioningPlanner()
                                    .validateCurrentState(
                                        profile,
                                        against: draft
                                    )
                                driverCommissioningMessage =
                                    "Playback System still matches the exact rollback snapshot."
                            } catch {
                                driverCommissioningMessage =
                                    error.localizedDescription
                            }
                        }
                        .buttonStyle(.glass)
                    }
                }

                if let draft = driverCommissioningDraft {
                    Divider()
                    LazyVGrid(
                        columns: [
                            GridItem(
                                .adaptive(minimum: 180),
                                spacing: 12
                            )
                        ],
                        alignment: .leading,
                        spacing: 10
                    ) {
                        status(
                            "Affected ways",
                            draft.affectedWayIDs.isEmpty
                                ? "No PEQ cuts"
                                : draft.affectedWayIDs
                                    .map { id in
                                        draft.previewRouting.locateWay(id)
                                            .map {
                                                draft.previewRouting
                                                    .speakers[$0.speaker]
                                                    .ways[$0.way].name
                                            } ?? "Way"
                                    }
                                    .joined(separator: ", ")
                        )
                        status(
                            "Qualified protocols",
                            "\(draft.sourceProtocolIDs.count)"
                        )
                        status(
                            "Qualified captures",
                            "\(draft.sourceCaptureIDs.count)"
                        )
                        status(
                            "Timing models",
                            "\(draft.timingReviews.count)"
                        )
                        status(
                            "Rollback snapshot",
                            draft.rollbackSnapshotAvailable
                                ? "Captured" : "Missing"
                        )
                        status("Apply", "BLOCKED")
                    }

                    ForEach(
                        Array(draft.timingReviews.enumerated()),
                        id: \.offset
                    ) { _, review in
                        VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
                            Text(
                                timingReviewTitle(review, in: draft.previewRouting)
                            )
                            .font(DesignType.caption.font.bold())
                            Text(
                                String(
                                    format:
                                        "Crossover %.0f Hz · modeled Δ %.2f dB · %@",
                                    review.crossoverFrequencyHz,
                                    review.modeledDeficitReductionDB,
                                    review.bestHypothesis.rawValue
                                )
                            )
                            .font(DesignType.caption.font.monospacedDigit())
                            Text(
                                "Combined-driver capture: NOT VERIFIED"
                            )
                            .font(DesignType.caption.font.bold())
                            .foregroundStyle(.secondary)
                        }
                        .padding(DesignSpacing.s.pt)
                        .frame(
                            maxWidth: .infinity,
                            alignment: .leading
                        )
                        .background(
                            .secondary.opacity(0.04),
                            in: RoundedRectangle(cornerRadius: DesignRadius.small.pt)
                        )
                    }

                    Label(
                        "No Apply control exists in this remote preview. The draft cannot change PEQ, delay, polarity, crossover, limiter, routing, or live output.",
                        systemImage: "hand.raised.fill"
                    )
                    .font(DesignType.caption.font.bold())
                    .foregroundStyle(.secondary)
                } else {
                    Text(
                        "Complete a protected-driver Lab session to build a review-only state snapshot."
                    )
                    .font(DesignType.caption.font)
                    .foregroundStyle(.secondary)
                }

                if let message = driverCommissioningMessage {
                    Text(message)
                        .font(DesignType.caption.font)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(DesignSpacing.s.pt)
        }
    }

    private func loadDriverCommissioningDraft() {
        guard let sessionID = lab.session?.id else {
            driverCommissioningDraft = nil
            legacyCommissioningDraft = nil
            driverCommissioningMessage = nil
            return
        }
        legacyCommissioningDraft = nil
        do {
            let entry = try driverCommissioningStore.entry(sessionID)
            if case .legacy(let old)? = entry {
                driverCommissioningDraft = nil
                legacyCommissioningDraft = old
                driverCommissioningMessage = old.statusText
                return
            }
            guard case .current(let loaded)? = entry else {
                driverCommissioningDraft = nil
                driverCommissioningMessage = nil
                return
            }
            driverCommissioningDraft = loaded
            guard let profile = profiles.selectedSystemProfile else {
                driverCommissioningMessage =
                    "Saved draft retained, but its Playback System is not selected."
                return
            }
            do {
                try ProtectedDriverCommissioningPlanner()
                    .validateCurrentState(profile, against: loaded)
                driverCommissioningMessage =
                    "Saved draft matches the current Playback System. Apply remains blocked."
            } catch {
                driverCommissioningMessage =
                    "STALE DRAFT · (error.localizedDescription)"
            }
        } catch {
            driverCommissioningDraft = nil
            driverCommissioningMessage =
                error.localizedDescription
        }
    }

    static let groupAlignmentNotice =
        "These speakers play through several output devices, and this card cannot apply an alignment to them. "
        + "Align them in Full setup, or with Measured alignment in the routing editor on the Speakers page."

    private var coherentAlignmentCard: some View {
        GroupBox("Coherent Sub Alignment") {
            VStack(alignment: .leading, spacing: DesignSpacing.l.pt) {
                HStack(alignment: .top, spacing: DesignSpacing.l.pt) {
                    VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
                        Text("Crossover timing & polarity")
                            .font(DesignType.sectionTitle.font)
                        Text(
                            "Use a completed shared-reference Main/Sub Lab session to review a bounded timing/polarity proposal. Apply is explicit, provisional, and accepted only after a new measured session passes."
                        )
                        .font(DesignType.caption.font)
                        .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(
                        alignment.state.rawValue
                            .replacingOccurrences(
                                of: "([a-z])([A-Z])",
                                with: "$1 $2",
                                options: .regularExpression
                            )
                            .uppercased()
                    )
                    .font(DesignType.caption.font.bold())
                    .tracking(0.8)
                    .padding(.horizontal, DesignSpacing.s.pt)
                    .padding(.vertical, DesignSpacing.xs.pt)
                    .background(.quaternary, in: Capsule())
                }

                if engine.activeOutputGroup != nil {
                    Label(Self.groupAlignmentNotice, systemImage: "info.circle.fill")
                        .font(DesignType.label.font)
                        .selectableText(Self.groupAlignmentNotice)
                }

                HStack(spacing: DesignSpacing.m.pt) {
                    Button("Generate Alignment Proposal") {
                        actionError = nil
                        do {
                            if alignment.state == .rolledBack {
                                alignment.resetAfterRollback()
                            }
                            guard let session = lab.session else {
                                throw CoherentSubwooferAlignmentGuidedError
                                    .coherentEvidenceRequired
                            }
                            try alignment.prepareReview(
                                baselineSession: session
                            )
                        } catch {
                            actionError = error.localizedDescription
                        }
                    }
                    .buttonStyle(.glass)
                    .disabled(!canGenerateAlignmentProposal)

                    if alignment.canRollback {
                        Button("Rollback", role: .destructive) {
                            actionError = nil
                            do {
                                try alignment.rollback()
                            } catch {
                                actionError = error.localizedDescription
                            }
                        }
                    }

                    if alignment.state == .rolledBack {
                        Button("Reset Workflow") {
                            alignment.resetAfterRollback()
                            actionError = nil
                        }
                    }
                }

                if let mode = alignment.mode {
                    Divider()

                    HStack(spacing: DesignSpacing.xl.pt) {
                        status("Mode", mode.displayName)
                        status(
                            "Subs",
                            "\(alignment.subwooferCount)"
                        )
                        status(
                            "Predicted Δ",
                            alignment.predictedImprovementDB.map {
                                String(
                                    format: "%+.2f dB",
                                    $0
                                )
                            } ?? "—"
                        )
                        status(
                            "Common Main Delay",
                            alignment
                                .speakerCommonDelayMilliseconds
                                .map {
                                    String(
                                        format: "%.2f ms",
                                        $0
                                    )
                                } ?? "—"
                        )
                    }

                    alignmentCandidateDetails

                    if alignment.state == .reviewReady {
                        Label(
                            "Preview only. The raw candidate cannot deploy; Apply requires this exact commissioned proposal plus an explicit user action.",
                            systemImage: "hand.raised.fill"
                        )
                        .font(DesignType.caption.font)
                        .foregroundStyle(.secondary)

                        Button("Approve & Apply Provisionally") {
                            actionError = nil
                            do {
                                try alignment.approveAndApply(
                                    userInitiated: true
                                )
                            } catch {
                                actionError =
                                    error.localizedDescription
                            }
                        }
                        .buttonStyle(.glassProminent)
                        .disabled(!alignment.canApproveAndApply)
                    }

                    if alignment.state
                        == .appliedPendingVerification {
                        Divider()

                        Label(
                            "Provisional timing/polarity is live in the Playback System profile. Do not accept by ear alone: capture a fresh coherent verification session.",
                            systemImage:
                                "exclamationmark.shield.fill"
                        )
                        .font(DesignType.label.font.bold())
                        .foregroundStyle(StatusLevel.attention.color)

                        HStack(spacing: DesignSpacing.m.pt) {
                            Button("Start Fresh Verification Session") {
                                startFreshAlignmentVerificationSession()
                            }
                            .buttonStyle(.glassProminent)
                            .disabled(
                                !canStartAlignmentVerificationSession
                            )

                            Button("Verify Current Lab Session") {
                                actionError = nil
                                do {
                                    guard let session = lab.session else {
                                        throw CoherentSubwooferAlignmentGuidedError
                                            .coherentEvidenceRequired
                                    }
                                    try alignment.verify(
                                        freshSession: session
                                    )
                                } catch {
                                    actionError =
                                        error.localizedDescription
                                }
                            }
                            .disabled(
                                !canVerifyCurrentAlignmentSession
                            )
                        }

                        Text(
                            "The verification session clones the approved coherent geometry, repeat count, excitation level and shared electrical-reference configuration, but receives new session and pair identities."
                        )
                        .font(DesignType.caption.font)
                        .foregroundStyle(.secondary)
                    }

                    if alignment.state == .measuredAccepted {
                        Divider()
                        Label(
                            "Fresh measured verification accepted. Timing/polarity provenance is persisted as VERIFIED.",
                            systemImage: "checkmark.shield.fill"
                        )
                        .font(DesignType.label.font.bold())
                        .foregroundStyle(StatusLevel.good.color)

                        if let improvement =
                                alignmentMeasuredImprovementDB {
                            Text(
                                "Measured aggregate crossover-coherence improvement: \(String(format: "%+.2f dB", improvement))."
                            )
                            .font(DesignType.caption.font)
                            .foregroundStyle(.secondary)
                        }
                    }

                    if alignment.state == .rolledBack {
                        Divider()
                        Label(
                            "The provisional crossover alignment was rolled back to the exact pre-Apply Playback System snapshot.",
                            systemImage:
                                "arrow.uturn.backward.circle.fill"
                        )
                        .font(DesignType.label.font.bold())
                        .foregroundStyle(.secondary)
                    }
                } else if let persisted = persistedAlignmentStatus {
                    VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
                        Label(
                            persisted.verified
                                ? "Persisted crossover alignment · VERIFIED"
                                : "Persisted crossover alignment · PROVISIONAL",
                            systemImage: persisted.verified
                                ? "checkmark.shield.fill"
                                : "clock.badge.checkmark"
                        )
                        .font(DesignType.label.font.bold())
                        .foregroundStyle(
                            persisted.verified ? .green : .orange
                        )

                        Text(persisted.detail)
                            .font(DesignType.caption.font)
                            .foregroundStyle(.secondary)

                        Text(
                            "This deployment provenance survived profile reload. A new alignment proposal is blocked while it owns the live timing/polarity calibration. The guided controller does not reconstruct an old Apply receipt after relaunch."
                        )
                        .font(DesignType.caption.font)
                        .foregroundStyle(.secondary)
                    }
                } else {
                    Text(
                        "Complete a coherent Main/Sub Lab session with simultaneous shared-time electrical reference, then generate a proposal here. One Sub uses the single-Sub path; two or more Subs are solved and applied atomically."
                    )
                    .font(DesignType.caption.font)
                    .foregroundStyle(.secondary)
                }
            }
            .padding(DesignSpacing.s.pt)
        }
    }

    @ViewBuilder
    private var alignmentCandidateDetails: some View {
        if let candidate = alignment.singleCandidate {
            HStack(spacing: DesignSpacing.xl.pt) {
                status(
                    "Relative Adjustment",
                    String(
                        format: "%+.2f ms",
                        candidate
                            .signedRelativeDelayAdjustmentMilliseconds
                    )
                )
                status(
                    "Physical Sub Delay",
                    String(
                        format: "+%.2f ms",
                        candidate
                            .subwooferDelayAdjustmentMilliseconds
                    )
                )
                status(
                    "Sub Polarity",
                    candidate.toggleSubwooferPolarity
                        ? "Toggle" : "Keep"
                )
                status(
                    "Predicted",
                    String(
                        format: "%.2f → %.2f dB",
                        candidate.predictedCoherenceBeforeDB,
                        candidate.predictedCoherenceAfterDB
                    )
                )
            }
        } else if let candidate = alignment.multiCandidate {
            VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
                ForEach(
                    candidate.subwoofers,
                    id: \.subwooferIndex
                ) { sub in
                    HStack(spacing: DesignSpacing.l.pt) {
                        Text("Sub \(sub.subwooferIndex + 1)")
                            .font(DesignType.label.font.bold())
                            .frame(width: 70, alignment: .leading)
                        status(
                            "Measured Optimum",
                            String(
                                format: "%+.2f ms",
                                sub
                                    .signedRelativeDelayAdjustmentMilliseconds
                            )
                        )
                        status(
                            "Added Sub Delay",
                            String(
                                format: "+%.2f ms",
                                sub
                                    .subwooferDelayAdjustmentMilliseconds
                            )
                        )
                        status(
                            "Polarity",
                            sub.toggleSubwooferPolarity
                                ? "Toggle" : "Keep"
                        )
                        status(
                            "Predicted Δ",
                            String(
                                format: "%+.2f dB",
                                sub.predictedImprovementDB
                            )
                        )
                    }
                    .padding(.vertical, DesignSpacing.xs.pt)
                }
            }
        }
    }

    private var persistedAlignmentStatus:
        (verified: Bool, detail: String)? {
        guard let output = currentProfile else { return nil }

        if let record = output.coherentMultiSubwooferAlignment {
            return (
                verified: record.verified,
                detail:
                    "Coordinated \(record.subwoofers.count)-Sub provenance · crossover \(String(format: "%.0f Hz", record.crossoverFrequencyHz)) · applied \(record.appliedAt.formatted(date: .abbreviated, time: .shortened))."
            )
        }

        if let record = output.coherentSubwooferAlignment {
            return (
                verified: record.verified,
                detail:
                    "Sub \(record.subwooferIndex + 1) provenance · crossover \(String(format: "%.0f Hz", record.crossoverFrequencyHz)) · applied \(record.appliedAt.formatted(date: .abbreviated, time: .shortened))."
            )
        }

        return nil
    }

    private var canGenerateAlignmentProposal: Bool {
        guard engine.activeOutputGroup == nil,
              lab.progress?.complete == true,
              currentSessionHasCoherentPairs,
              engine.lifecycleState == .idle,
              persistedAlignmentStatus == nil else {
            return false
        }
        switch alignment.state {
        case .idle, .reviewReady, .failed, .rolledBack:
            return true
        case .appliedPendingVerification,
             .measuredAccepted,
             .measuredRejected:
            return false
        }
    }

    private var canStartAlignmentVerificationSession: Bool {
        alignment.state == .appliedPendingVerification
            && engine.lifecycleState == .idle
            && lab.state != .measuring
            && lab.state != .analyzing
            && lab.progress?.complete == true
            && lab.session?.id == alignment.baselineSessionID
    }

    private var canVerifyCurrentAlignmentSession: Bool {
        alignment.canVerify
            && lab.progress?.complete == true
            && currentSessionHasCoherentPairs
            && lab.session?.id != alignment.baselineSessionID
    }

    private var currentSessionHasCoherentPairs: Bool {
        lab.session?.protocols.contains {
            $0.request.mode == .coherentMainsSubTiming
                && $0.coherentPairID != nil
                && $0.coherentLeg != nil
        } == true
    }

    private var alignmentMeasuredImprovementDB: Double? {
        alignment.singleVerificationReport?
            .measuredImprovementDB
            ?? alignment.multiVerificationReport?
                .measuredImprovementDB
    }

    private func startFreshAlignmentVerificationSession() {
        actionError = nil
        do {
            guard let baseline = lab.session,
                  baseline.id == alignment.baselineSessionID,
                  let reference =
                    baseline.sharedClockReferenceConfiguration else {
                throw CoherentSubwooferAlignmentGuidedError
                    .coherentEvidenceRequired
            }

            let coherent = baseline.protocols.filter {
                $0.request.mode == .coherentMainsSubTiming
            }
            let originalPairIDs = Set(
                coherent.compactMap(\.coherentPairID)
            ).sorted {
                $0.uuidString < $1.uuidString
            }
            guard !originalPairIDs.isEmpty else {
                throw CoherentSubwooferAlignmentGuidedError
                    .coherentEvidenceRequired
            }

            var fresh: [SpeakerMeasurementLabProtocol] = []
            for originalPairID in originalPairIDs {
                let pair = coherent.filter {
                    $0.coherentPairID == originalPairID
                }
                guard pair.count == 2 else {
                    throw CoherentSubwooferAlignmentGuidedError
                        .coherentEvidenceShapeMismatch
                }
                let freshPairID = UUID()
                for item in pair.sorted(by: {
                    ($0.coherentLeg == .main ? 0 : 1)
                        < ($1.coherentLeg == .main ? 0 : 1)
                }) {
                    fresh.append(
                        SpeakerMeasurementLabProtocol(
                            name: "Verify · \(item.name)",
                            request: item.request,
                            excitationLevelDBFS:
                                item.excitationLevelDBFS,
                            nearFieldComponent:
                                item.nearFieldComponent,
                            coherentPairID: freshPairID,
                            coherentLeg: item.coherentLeg
                        )
                    )
                }
            }

            try lab.startNewSession(
                protocols: fresh,
                sharedClockReferenceConfiguration: reference
            )
            refreshRecentSessions()
        } catch {
            actionError = error.localizedDescription
        }
    }

    private var historyCard: some View {
        GroupBox("Recent Lab Sessions") {
            VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
                if recentSessions.isEmpty {
                    Text("No saved Lab sessions yet.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(recentSessions) { session in
                        HStack {
                            VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
                                Text(
                                    "\(session.protocols.count) protocols · \(session.captures.count) captures"
                                )
                                .font(DesignType.label.font.bold())
                                Text(
                                    "\(session.modifiedAt.formatted(date: .abbreviated, time: .shortened)) · \(String(session.id.uuidString.prefix(8)))"
                                )
                                .font(DesignType.caption.font)
                                .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Resume") {
                                actionError = nil
                                do {
                                    try lab.resumeSession(session.id)
                                } catch {
                                    actionError =
                                        error.localizedDescription
                                }
                            }
                            .disabled(
                                lab.state == .measuring
                                    || lab.state == .analyzing
                            )
                        }
                        .padding(.vertical, DesignSpacing.xs.pt)
                    }
                }
            }
            .padding(DesignSpacing.s.pt)
        }
    }

    private var currentReport: SpeakerMeasurementLabCompactReport? {
        guard let session = lab.session else { return nil }
        return try? reportBuilder.build(
            session: session,
            generatedAt: session.modifiedAt
        )
    }

    private var currentProfile: OutputDeviceProfileConfiguration? {
        guard engine.activeOutputGroup != nil else { return profiles.selectedSystemProfile?.state.outputDeviceProfile }
        return (try? profiles.labProfile(activeDrivers: true)) ?? nil  // E39 S6c (G21): a group's speakers and subs
    }

    private var speakerRoles: [OutputProgramRole] {
        currentProfile?.programLayout.roles.filter {
            $0 != .lowFrequencyEffects
        } ?? []
    }

    private var subwooferIndices: [UInt32] {
        currentProfile?.subwooferAssignments
            .map(\.index)
            .sorted() ?? []
    }

    private var canAddDraft: Bool {
        switch draft.mode {
        case .wholeSpeakerOnAxis, .wholeSpeakerOffAxis:
            return speakerRoles.contains {
                $0.rawValue == draft.speakerRole.rawValue
            }
        case .subwooferNearField:
            return subwooferIndices.contains(draft.subwooferIndex)
        case .protectedDriverNearField, .driverNearField:
            return draft.routedWayID != nil
        case .coherentMainsSubTiming:
            return speakerRoles.contains {
                $0.rawValue == draft.speakerRole.rawValue
            } && subwooferIndices.contains(draft.subwooferIndex)
        }
    }

    private func startNewSession() {
        actionError = nil
        do {
            try lab.startNewSession(
                protocols: queuedProtocols,
                sharedClockReferenceConfiguration:
                    try makeReferenceConfiguration()
            )
            queuedProtocols.removeAll()
            refreshRecentSessions()
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func makeReferenceConfiguration() throws
        -> SpeakerMeasurementLabSharedClockReferenceConfiguration? {
        guard sharedReferenceEnabled else { return nil }
        guard let input = microphone.selectedInputDevice else {
            throw SpeakerMeasurementLabControllerError
                .measurementInputRequired
        }
        guard let outputUID =
                currentProfile?.referenceDeviceUID
                ?? engine.measurementReferenceUID
                ?? engine.selectedOutputDevice?.uid else {
            throw SpeakerMeasurementLabControllerError.outputRequired
        }
        return SpeakerMeasurementLabSharedClockReferenceConfiguration(
            inputDeviceUID: input.uid,
            inputChannelIndex: max(0, referenceInputChannel - 1),
            outputReferenceDeviceUID: outputUID,
            minimumSNRDB: referenceMinimumSNRDB
        )
    }

    private func refreshRecentSessions() {
        recentSessions = (try? store.listRecentSessions(limit: 10)) ?? []
    }

    private func prepareExport(json: Bool) {
        actionError = nil
        guard let report = currentReport else { return }
        do {
            let data = json
                ? try exporter.jsonData(report)
                : try exporter.csvData(report)
            stageExport(
                data: data,
                contentType: json
                    ? .json
                    : (UTType(filenameExtension: "csv")
                        ?? .plainText),
                filename:
                    "notch-sixty-lab-\(String(report.sessionID.uuidString.prefix(8)))-compact"
                    + (json ? ".json" : ".csv")
            )
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func prepareFullJSONExport() {
        actionError = nil
        guard let session = lab.session else { return }
        do {
            stageExport(
                data: try fullFidelityExporter
                    .fullJSONData(session),
                contentType: .json,
                filename:
                    detailedExportStem(session) + "-full.json"
            )
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func prepareTransferCSVExport() {
        actionError = nil
        guard let session = lab.session else { return }
        do {
            stageExport(
                data: try fullFidelityExporter
                    .transferCSVData(session),
                contentType:
                    UTType(filenameExtension: "csv")
                        ?? .plainText,
                filename:
                    detailedExportStem(session)
                    + "-transfer.csv"
            )
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func prepareImpulseCSVExport() {
        actionError = nil
        guard let session = lab.session else { return }
        do {
            stageExport(
                data: try fullFidelityExporter
                    .impulseCSVData(session),
                contentType:
                    UTType(filenameExtension: "csv")
                        ?? .plainText,
                filename:
                    detailedExportStem(session)
                    + "-impulse.csv"
            )
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func prepareCaptureFRDExport() {
        actionError = nil
        guard let session = lab.session,
              let capture = selectedDetailedCapture(
                  in: session
              ) else { return }
        do {
            stageExport(
                data: try fullFidelityExporter.frdData(
                    session,
                    captureID: capture.id
                ),
                contentType:
                    UTType(filenameExtension: "frd")
                        ?? .plainText,
                filename:
                    detailedCaptureStem(
                        capture,
                        session: session
                    ) + ".frd"
            )
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func prepareCaptureWAVExport() {
        actionError = nil
        guard let session = lab.session,
              let capture = selectedDetailedCapture(
                  in: session
              ) else { return }
        do {
            stageExport(
                data: try fullFidelityExporter
                    .impulseWAVData(
                        session,
                        captureID: capture.id
                    ),
                contentType:
                    UTType(filenameExtension: "wav")
                        ?? .data,
                filename:
                    detailedCaptureStem(
                        capture,
                        session: session
                    ) + "-impulse.wav"
            )
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func stageExport(
        data: Data,
        contentType: UTType,
        filename: String
    ) {
        exportDocument =
            SpeakerMeasurementLabExportDocument(data: data)
        exportContentType = contentType
        exportFilename = filename
        showingExporter = true
    }

    private func reconcileDetailedExportCapture() {
        guard let session = lab.session else {
            selectedDetailedCaptureID = nil
            return
        }
        if let selectedDetailedCaptureID,
           session.captures.contains(where: {
               $0.id == selectedDetailedCaptureID
           }) {
            return
        }
        selectedDetailedCaptureID =
            session.captures.first?.id
    }

    private func selectedDetailedCapture(
        in session: SpeakerMeasurementLabSession
    ) -> SpeakerMeasurementLabCapture? {
        if let selectedDetailedCaptureID,
           let capture = session.captures.first(where: {
               $0.id == selectedDetailedCaptureID
           }) {
            return capture
        }
        return session.captures.first
    }

    private func detailedCaptureLabel(
        _ capture: SpeakerMeasurementLabCapture,
        session: SpeakerMeasurementLabSession
    ) -> String {
        let name = session.protocols.first {
            $0.id == capture.protocolID
        }?.name ?? "Capture"
        return "\(name) · Repeat \(capture.repeatIndex + 1)"
    }

    private func detailedExportStem(
        _ session: SpeakerMeasurementLabSession
    ) -> String {
        "notch-sixty-lab-"
            + String(session.id.uuidString.prefix(8))
    }

    private func detailedCaptureStem(
        _ capture: SpeakerMeasurementLabCapture,
        session: SpeakerMeasurementLabSession
    ) -> String {
        detailedExportStem(session)
            + "-capture-"
            + String(capture.id.uuidString.prefix(8))
    }

    private func timingReviewTitle(
        _ review: ProtectedDriverCommissioningTimingReview,
        in routing: SpeakerRoutingConfiguration
    ) -> String {
        func name(_ id: UUID) -> String {
            guard let located = routing.locateWay(id) else { return "Way" }
            return routing.speakers[located.speaker].ways[located.way].name
        }
        return name(review.firstWayID) + " + " + name(review.secondWayID)
    }

    private func status(
        _ label: String,
        _ value: String
    ) -> some View {
        VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
            Text(label)
                .font(DesignType.caption.font)
                .foregroundStyle(.secondary)
            Text(value)
                .font(DesignType.label.font.bold())
        }
    }

    private func modeTitle(
        _ mode: SpeakerMeasurementLabMode
    ) -> String {
        switch mode {
        case .wholeSpeakerOnAxis: return "Whole Speaker · On-Axis"
        case .wholeSpeakerOffAxis: return "Whole Speaker · Off-Axis"
        case .subwooferNearField: return "Subwoofer · Near-Field"
        case .protectedDriverNearField:
            return "Protected Driver · Near-Field"
        case .driverNearField:
            return "Driver · Near-Field"
        case .coherentMainsSubTiming:
            return "Coherent Main / Sub Timing"
        }
    }

    private func modeIcon(
        _ mode: SpeakerMeasurementLabMode
    ) -> String {
        switch mode {
        case .wholeSpeakerOnAxis: return "scope"
        case .wholeSpeakerOffAxis: return "angle"
        case .subwooferNearField: return "waveform"
        case .protectedDriverNearField: return "lock.shield"
        case .driverNearField: return "speaker.wave.2"
        case .coherentMainsSubTiming: return "link"
        }
    }

    private func componentTitle(
        _ kind: SpeakerMeasurementLabNearFieldComponentKind
    ) -> String {
        switch kind {
        case .radiator: return "Radiator"
        case .port: return "Port"
        case .passiveRadiator: return "Passive Radiator"
        case .other: return "Other"
        }
    }

    private func protocolSummary(
        _ item: SpeakerMeasurementLabProtocol
    ) -> String {
        let geometry = item.request.geometry
        var parts = [
            modeTitle(item.request.mode),
            "\(geometry.distanceMeters.formatted(.number.precision(.fractionLength(2)))) m",
        ]
        if item.request.mode == .wholeSpeakerOffAxis {
            parts.append(
                "H \(geometry.horizontalAngleDegrees.formatted(.number.precision(.fractionLength(0))))° / V \(geometry.verticalAngleDegrees.formatted(.number.precision(.fractionLength(0))))°"
            )
        }
        if let level = item.excitationLevelDBFS {
            parts.append(
                "\(level.formatted(.number.precision(.fractionLength(0)))) dBFS"
            )
        }
        if let bus = item.protectedDriverBus {
            parts.append("\(bus.displayName) (retired bus target)")
        }
        if let leg = item.coherentLeg {
            parts.append(leg == .main ? "Main leg" : "Sub leg")
        }
        return parts.joined(separator: " · ")
    }
}

/// The lab's tabs. Measure holds the captures a typical system needs and the level and noise tools;
/// Analysis reads a capture or library record and has no protocol modes; Advanced holds directivity
/// and per-driver work. Every mode is in exactly one tab.
enum SpeakerMeasurementLabTab: String, CaseIterable, Identifiable {
    case measure
    case analysis
    case advanced

    var id: String { rawValue }

    @MainActor var title: String {
        switch self {
        case .measure: return FeatureFlags().isEnabled(.systemPages) ? "Capture" : "Measure"
        case .analysis: return FeatureFlags().isEnabled(.systemPages) ? "Results" : "Analysis"
        case .advanced: return "Advanced"
        }
    }

    var modes: [SpeakerMeasurementLabMode] {
        SpeakerMeasurementLabMode.allCases.filter { Self.tab(for: $0) == self }
    }

    static func tab(for mode: SpeakerMeasurementLabMode) -> SpeakerMeasurementLabTab {
        switch mode {
        case .wholeSpeakerOnAxis, .subwooferNearField, .coherentMainsSubTiming:
            return .measure
        case .wholeSpeakerOffAxis, .protectedDriverNearField, .driverNearField:
            return .advanced
        }
    }
}

/// Observes an optional-in-the-parent object from a `@ViewBuilder` branch.
private struct ObservedBox<Object: ObservableObject, Content: View>: View {
    @ObservedObject var object: Object
    @ViewBuilder let content: (Object) -> Content
    var body: some View { content(object) }
}
