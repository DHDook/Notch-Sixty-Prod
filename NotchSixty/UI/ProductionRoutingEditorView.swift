import SwiftUI
import UniformTypeIdentifiers

// E8 S6: the routing and crossover editor, shown on the Speakers tab. It edits a
// `SpeakerRoutingConfiguration` through `SpeakerRoutingEditorModel` and hands each edit to the engine, which republishes
// live where it can and reconfigures with the shutdown fade where it must.

struct ProductionRoutingEditorView: View {
    var engine: AudioIOEngine
    @ObservedObject var profiles: ProductProfileController
    @StateObject private var model: SpeakerRoutingEditorModel
    @StateObject private var commissioning: SpeakerCommissioningController
    @StateObject private var alignment: SpeakerRoutingAlignmentController
    /// E37 S5: one drift meter for the drift card and the clock doctor.
    @StateObject private var driftMeter = ClockDriftMeter(source: CoreAudioDeviceClockSource())
    @State private var actionError: String?
    /// E36 S13 (G78): the refusal below offers to turn the driver on.
    @Environment(\.audioInputPath) private var inputPath
    @State private var interchangeNotes: [String] = []
    @State private var pendingSafe: PendingSafeChange?
    /// E8 S16 (G11): the family and slope a new template is built with.
    @State private var templateFamily: CrossoverCore.Family = .linkwitzRiley
    @State private var templateOrder = 4
    /// E8 S16 part 3 (G9): the last FIR import refusal, by way.
    @State private var firImportNotes: [UUID: String] = [:]

    /// E39 S6f (G87): an edit that waits for the user's answer.
    @State private var pendingLowering: PendingHighPassLowering?

    private struct PendingHighPassLowering {
        var configuration: SpeakerRoutingConfiguration
        var lowering: HighPassLowering
    }

    private struct PendingSafeChange: Identifiable {
        var id = UUID()
        var speaker: UUID
        var way: UUID
        var hz: Double?
        var message: String
    }

    init(engine: AudioIOEngine, profiles: ProductProfileController) {
        self.engine = engine
        self.profiles = profiles
        let configuration = profiles.speakerRoutingForEditing ?? SpeakerRoutingConfiguration(enabled: false)
        let model = SpeakerRoutingEditorModel(
            configuration: configuration,
            context: SpeakerRoutingContext(programLanes: 2, subwoofers: 0, sampleRate: 48_000))
        Self.syncContext(model, engine: engine)
        _model = StateObject(wrappedValue: model)
        _commissioning = StateObject(wrappedValue: SpeakerCommissioningController(host: engine))
        _alignment = StateObject(wrappedValue: SpeakerRoutingAlignmentController(
            model: model, aggregateOffsets: { [weak engine] in engine?.aggregateOffsetTableForAlignment() }))
    }

    /// E8 A5: the model follows the live profile, layout, bass management and device rate; it is never re-created.
    private static func syncContext(_ model: SpeakerRoutingEditorModel, engine: AudioIOEngine) {
        let profile = engine.outputDeviceProfileConfiguration
        let active = profile?.enabled == true ? profile : nil
        let layout = model.configuration.programLayout ?? active?.programLayout
        model.updateContext(
            programLanes: layout?.roles.count ?? 2,
            profileSubwoofers: active?.subwooferAssignments.count ?? 0,
            sampleRate: engine.selectedOutputDevice?.nominalSampleRate ?? 48_000,
            programLaneNames: layout?.roles.map(\.displayName) ?? [],
            bassManagementEnabled: engine.bassManagementConfiguration.enabled,
            lowLatency: engine.lowLatencyOutputProfileActive && FeatureFlags().isEnabled(.activeCommissioning))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.l.pt) {
            header
            templateCard
            if model.context.enforceDriverRoles { commissioningCard }
            ForEach(model.configuration.speakers) { speaker in
                speakerCard(speaker)
            }
            speakersFooter
            subwooferCard
            matrixCard
            pipelineCard
            camillaCard
            if !model.messages.isEmpty { messagesCard }
            if FeatureFlags().isEnabled(.clockSync), hasSplitGuidance { splitGuidanceCard }
            ProductionClockDriftCard(engine: engine, sharedMeter: driftMeter)
            ProductionClockDoctorCard(engine: engine, profiles: profiles, meter: driftMeter)
            if let refusal = model.roleRefusal {
                Label(refusal, systemImage: "exclamationmark.shield.fill")
                    .font(.callout).foregroundStyle(.orange).selectableText(refusal)
            }
            if let refusal = model.failsafeRefusal {
                Label(refusal, systemImage: "exclamationmark.shield.fill")
                    .font(DesignType.label.font).foregroundStyle(StatusLevel.attention.color).selectableText(refusal)
                if let inputPath { DriverOfferView(model: inputPath) }
            }
            if let actionError {
                Label(actionError, systemImage: "exclamationmark.triangle.fill")
                    .font(DesignType.label.font).foregroundStyle(StatusLevel.problem.color).selectableText(actionError)
            }
        }
        .onAppear {
            model.onCommit = commit
            if FeatureFlags().isEnabled(.outputProtection) {
                let monitor = DefaultOutputMonitor.shared
                monitor.start()
                model.failsafe = (
                    defaultOutputUID: { monitor.uidForGate() },
                    devices: { engine.outputDevices })
            } else {
                model.failsafe = nil
            }
            let commissioning = FeatureFlags().isEnabled(.activeCommissioning)
            if model.context.enforceDriverRoles != commissioning { model.context.enforceDriverRoles = commissioning }
            fillMissingRolesAndProtection()
            Self.syncContext(model, engine: engine)
        }
        .onChange(of: profiles.storedCrossoverBlock) { _, _ in
            // G69: show the system that is selected now first; the editor may still hold the previous one's crossover.
            model.revert(to: profiles.speakerRoutingForEditing ?? SpeakerRoutingConfiguration(enabled: false))
            fillMissingRolesAndProtection()
        }
        .confirmationDialog(
            "Lower the safe frequency?", isPresented: Binding(
                get: { pendingSafe != nil }, set: { if !$0 { pendingSafe = nil } }),
            presenting: pendingSafe
        ) { change in
            Button("Lower it", role: .destructive) {
                model.setLowestSafeHz(change.hz, way: change.way, speaker: change.speaker, confirmed: true)
            }
            Button("Cancel", role: .cancel) {}
        } message: { change in
            Text(change.message)
        }
        .confirmationDialog(
            pendingLowering?.lowering.title ?? "", isPresented: Binding(
                get: { pendingLowering != nil }, set: { if !$0 { pendingLowering = nil } }),
            presenting: pendingLowering
        ) { change in
            Button(change.lowering.confirmTitle, role: .destructive) {
                pendingLowering = nil
                commit(change.configuration, lowerHighPass: .confirmed)
            }
            Button("Cancel", role: .cancel) {}
        } message: { change in
            Text(change.lowering.message)
        }
        .onChange(of: engine.lifecycleState) { _, state in
            if state == .idle { commissioning.sessionStopped() }
            commissioning.refresh()
        }
        .onChange(of: profiles.speakerRoutingForEditing) { _, configuration in
            commissioning.refresh()
            // E31 S4: an undo or redo of the Speakers page changes the engine's matrix; show it in the editor. An undo of
            // the first edit leaves no matrix at all, which the editor shows as its empty, switched-off one.
            let shown = configuration ?? SpeakerRoutingConfiguration(enabled: false)
            if shown != model.configuration { model.revert(to: shown) }
            Self.syncContext(model, engine: engine)  // a wide routing names its own lanes (E39 S6c, G23)
        }
        .onChange(of: engine.outputDeviceProfileConfiguration) { _, _ in Self.syncContext(model, engine: engine) }
        .onChange(of: engine.selectedOutputDevice) { _, _ in Self.syncContext(model, engine: engine) }
        .onChange(of: engine.bassManagementConfiguration.enabled) { _, _ in Self.syncContext(model, engine: engine) }
        .onChange(of: engine.lowLatencyOutputProfileActive) { _, _ in Self.syncContext(model, engine: engine) }
    }

    /// E39 S6d: both write the routing, so they wait while the stored crossover is not loaded: opening the page must not
    /// load it on its own, without the rest of its system.
    private func fillMissingRolesAndProtection() {
        guard model.context.enforceDriverRoles, profiles.storedCrossoverBlock == nil else { return }
        model.inferMissingRoles()
        model.applyProtectionDefaults()
    }

    private func commit(_ configuration: SpeakerRoutingConfiguration) { commit(configuration, lowerHighPass: .ask) }

    private func commit(_ configuration: SpeakerRoutingConfiguration, lowerHighPass: HighPassConsent) {
        do {
            if try !profiles.changeGroupWiring(configuration, lowersHighPass: lowerHighPass == .confirmed) {
                try profiles.replaceSelectedSystemSpeakerRouting(configuration, lowerHighPass: lowerHighPass)
            }
            actionError = nil
        } catch SpeakerSetupRefusal.highPassLowered(let lowering) {
            // G87: nothing was changed. The editor goes back until the user has answered.
            model.revert(to: profiles.speakerRoutingForEditing ?? SpeakerRoutingConfiguration(enabled: false))
            pendingLowering = PendingHighPassLowering(configuration: configuration, lowering: lowering)
        } catch {
            // The engine refused: show its reason and put the engine's configuration back in the editor.
            model.revert(to: profiles.speakerRoutingForEditing ?? SpeakerRoutingConfiguration(enabled: false))
            actionError = error.localizedDescription
        }
    }

    private func report(_ outcome: RoutingEditOutcome) {
        if case .refused(let reason) = outcome { actionError = reason }
    }

    // MARK: Cards

    private var header: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
            Text("Routing and crossovers").font(DesignType.sectionTitle.font.weight(.semibold))
            Toggle("Use the routing matrix", isOn: Binding(
                get: { model.configuration.enabled }, set: { model.setEnabled($0) }))
            Text("Each speaker has a source and one to eight ways. Every way has its own output, filters, EQ, trim, polarity and delay.")
                .font(DesignType.label.font).foregroundStyle(.secondary)
        }
    }

    private var templateCard: some View {
        GroupBox("System template") {
            // Reflows: the pickers wrap onto further lines instead of widening the page (AGENTS.md section 13).
            VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
                EQControlFlowLayout(spacing: DesignSpacing.m.pt, lineSpacing: DesignSpacing.s.pt) {
                    Picker("System template", selection: Binding(
                        get: { model.currentTemplate },
                        set: { choice in
                            guard let choice else { return }
                            guard let device = engine.selectedOutputDevice else {
                                actionError = "Select an output device first."
                                return
                            }
                            if !model.applyTemplate(choice, deviceUID: device.uid, family: templateFamily, order: templateOrder) {
                                actionError = "That template does not fit this layout."
                            }
                        }
                    )) {
                        if model.currentTemplate == nil {
                            Text("Custom").tag(SpeakerRoutingTemplate?.none)
                        }
                        ForEach(SpeakerRoutingTemplate.allCases) { template in
                            Text(template.displayName).tag(Optional(template))
                        }
                    }
                    .labelsHidden()
                    .frame(width: 200)
                    if model.context.enforceDriverRoles {
                        Picker("Family", selection: $templateFamily) {
                            Text("Linkwitz-Riley").tag(CrossoverCore.Family.linkwitzRiley)
                            Text("Butterworth").tag(CrossoverCore.Family.butterworth)
                            Text("Bessel").tag(CrossoverCore.Family.bessel)
                        }
                        .frame(width: 220)
                        Picker("Slope", selection: $templateOrder) {
                            ForEach([2, 4, 6, 8], id: \.self) { Text("\(6 * $0) dB/oct").tag($0) }
                        }
                        .frame(width: 180)
                    }
                }
                VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
                    Text("Choosing a template rebuilds the speakers; outputs are assigned in channel order on the selected device.")
                    Text("Changing outputs or subwoofers restarts the output with a short fade.")
                }
                .font(DesignType.caption.font).foregroundStyle(.secondary)
            }
            .padding(.vertical, DesignSpacing.xs.pt)
        }
    }

    private func speakerCard(_ speaker: RoutedSpeaker) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
                HStack {
                    Text(speaker.name.isEmpty ? "Speaker" : speaker.name).font(DesignType.sectionTitle.font)
                    Picker("Source", selection: Binding(
                        get: { speaker.source }, set: { model.setSource($0, speaker: speaker.id) })) {
                        ForEach(model.matrixSources, id: \.self) {
                            Text(SpeakerRoutingEditorModel.sourceName($0)).tag($0)
                        }
                        if !model.matrixSources.contains(speaker.source) {
                            Text(SpeakerRoutingEditorModel.sourceName(speaker.source) + " (unavailable)").tag(speaker.source)
                        }
                    }
                    .labelsHidden().frame(width: 150)
                    Spacer()
                    Button("Add way") {
                        report(model.addWayOnFreeOutput(
                            speaker: speaker.id, devices: engine.outputDevices, selected: engine.selectedOutputDevice))
                    }
                    Button("Remove speaker", role: .destructive) { model.removeSpeaker(speaker.id) }
                        .disabled(model.removeSpeakerBlockReason(speaker.id) != nil)
                        .help(model.removeSpeakerBlockReason(speaker.id) ?? "")
                }
                if let reason = model.removeSpeakerBlockReason(speaker.id), speaker.source.kind == .program {
                    Text(reason).font(DesignType.caption.font).foregroundStyle(.secondary)
                }
                phaseRow(speaker)
                if model.context.enforceDriverRoles, speaker.ways.count >= 2 {
                    ProductionRoutingAlignmentCard(model: model, controller: alignment, speaker: speaker)
                    Divider()
                }
                RoutingResponsePlot(model: model, speaker: speaker)
                    .frame(height: 140)
                RoutingCrossoverSuggestionRows(model: model, speaker: speaker)
                ForEach(speaker.ways) { way in
                    wayRow(speaker: speaker, way: way)
                    Divider()
                }
            }
            .padding(.vertical, DesignSpacing.xs.pt)
        }
    }

    /// E8 A5: one linear-phase choice per speaker, with the latency it adds at the current rate.
    @ViewBuilder
    private func phaseRow(_ speaker: RoutedSpeaker) -> some View {
        if let choice = model.realisationChoice(speaker) {
            VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
                HStack(spacing: DesignSpacing.m.pt) {
                    Picker("Crossover phase", selection: Binding<RoutingRealisation?>(
                        get: {
                            switch choice {
                            case .mixed: return nil
                            case .fir: return .fir
                            case .compensated: return .phaseCompensated
                            case .iir: return .iir
                            }
                        },
                        set: { if let r = $0 { model.setRealisation(r, speaker: speaker.id) } })) {
                        if choice == .mixed { Text("Mixed").tag(RoutingRealisation?.none) }
                        ForEach(SpeakerRoutingEditorModel.realisationOptions(
                            choice, flagOn: CrossoverPhaseResolver.flagEnabled), id: \.self) { option in
                            Text(SpeakerRoutingEditorModel.realisationTitle(option)).tag(Optional(option))
                        }
                    }
                    .frame(width: 330)
                    if let latency = model.linearPhaseLatency(speaker) {
                        Text(String(format: "Adds %.1f ms", Double(latency.frames) / model.context.sampleRate * 1000)
                             + (latency.twoBand ? " (two-band)" : ""))
                            .font(DesignType.caption.font).monospacedDigit().foregroundStyle(.secondary)
                        Text("Plays as minimum phase in low-latency mode").font(DesignType.caption.font).foregroundStyle(.secondary)
                    }
                }
                if choice == .compensated { compensationRow(speaker) }
            }
        }
    }

    /// E38 S10: the weighting and the design's added latency for a phase-compensated speaker.
    @ViewBuilder
    private func compensationRow(_ speaker: RoutedSpeaker) -> some View {
        let _ = model.phaseDesignRevision
        HStack(spacing: DesignSpacing.m.pt) {
            Picker("Compensate", selection: Binding<CrossoverPhaseCompensation>(
                get: { speaker.phaseCompensation ?? .full },
                set: { model.setPhaseCompensation($0, speaker: speaker.id) })) {
                Text("Full").tag(CrossoverPhaseCompensation.full)
                Text("Above the crossover").tag(CrossoverPhaseCompensation.aboveCrossover)
            }
            .frame(width: 280)
            Text(Self.compensationFigure(model.phaseCompensationDesign(speaker), sampleRate: model.context.sampleRate))
                .font(DesignType.caption.font).monospacedDigit().foregroundStyle(.secondary)
        }
        .task(id: model.configuration) { model.requestPhaseCompensationDesign(speaker) }
        Text("Low-latency output and Video mode play minimum phase; the choice is kept.")
            .font(DesignType.caption.font).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    static func compensationFigure(_ outcome: RoutedPhaseDesignOutcome?, sampleRate: Double) -> String {
        guard let outcome else { return "Designing..." }
        switch outcome {
        case .designed:
            let ms = (outcome.addedSeconds(sampleRate: sampleRate) ?? 0) * 1_000
            return String(format: "Adds %.1f ms", ms)
        case .exceedsLargestBudget: return "Needs more latency than any budget allows"
        case .failed: return "Cannot be designed for these crossovers"
        }
    }

    private var speakersFooter: some View {
        HStack {
            Button("Add speaker") {
                report(model.addSpeakerOnFreeOutput(selected: engine.selectedOutputDevice))
            }
            Text("A new speaker reads the first program lane no speaker reads, on the next free output.")
                .font(DesignType.caption.font).foregroundStyle(.secondary)
        }
    }

    /// E8 A5: the routing's own subwoofers. The profile's subwoofers are edited in the card below this editor.
    private var subwooferCard: some View {
        GroupBox("Subwoofers") {
            VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
                ForEach(model.subwooferSpeakers) { sub in
                    HStack {
                        Text(sub.name.isEmpty ? SpeakerRoutingEditorModel.sourceName(sub.source) : sub.name)
                            .frame(width: 80, alignment: .leading)
                        if let way = sub.ways.first {
                            Picker("Output", selection: Binding(
                                get: { way.endpoint },
                                set: { model.setEndpoint($0, way: way.id, speaker: sub.id) })) {
                                ForEach(RoutingOutputChoice.choices(devices: engine.outputDevices, current: way.endpoint)) {
                                    Text($0.title).tag($0.endpoint)
                                }
                            }
                            .labelsHidden().frame(width: 260)
                        }
                        Spacer()
                        Button("Remove", role: .destructive) { report(model.removeSubwoofer(index: sub.source.index)) }
                            .disabled(model.subwooferRemoveBlockReason(index: sub.source.index) != nil)
                            .help(model.subwooferRemoveBlockReason(index: sub.source.index) ?? "")
                    }
                }
                if model.subwooferSpeakers.isEmpty { Text("No subwoofers.").foregroundStyle(.secondary) }
                HStack {
                    Button("Add subwoofer") { report(model.addSubwooferOnFreeOutput(selected: engine.selectedOutputDevice)) }
                        .disabled(model.subwooferAddBlockReason != nil)
                    if let reason = model.subwooferAddBlockReason {
                        Text(reason).font(DesignType.caption.font).foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func wayRow(speaker: RoutedSpeaker, way: RoutedWay) -> some View {
        VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
            HStack {
                Text(way.name.isEmpty ? "Way" : way.name).font(DesignType.label.font.weight(.semibold))
                Picker("Output", selection: Binding(
                    get: { way.endpoint },
                    set: { model.setEndpoint($0, way: way.id, speaker: speaker.id) })) {
                    ForEach(RoutingOutputChoice.choices(devices: engine.outputDevices, current: way.endpoint)) {
                        Text($0.title).tag($0.endpoint)
                    }
                }
                .labelsHidden().frame(width: 260)
                Spacer()
                Button("Remove") { _ = model.removeWay(way.id, speaker: speaker.id) }
                    .disabled(speaker.ways.count < 2)
            }
            HStack(spacing: DesignSpacing.l.pt) {
                filterEditor("High-pass", spec: way.highPass, edge: .highPass, speaker: speaker, way: way)
                filterEditor("Low-pass", spec: way.lowPass, edge: .lowPass, speaker: speaker, way: way)
            }
            HStack(spacing: DesignSpacing.l.pt) {
                numberField("Trim dB", value: way.trimDB) { v in
                    model.editWay(way.id, speaker: speaker.id) { $0.trimDB = v }
                }
                numberField("Delay ms", value: way.delayMilliseconds) { v in
                    model.editWay(way.id, speaker: speaker.id) { $0.delayMilliseconds = v }
                }
                Toggle("Invert polarity", isOn: Binding(
                    get: { way.polarityInverted },
                    set: { v in model.editWay(way.id, speaker: speaker.id) { $0.polarityInverted = v } }))
                Spacer()
                Text("EQ sections: \(way.eq.count)").font(DesignType.caption.font).foregroundStyle(.secondary)
                Button("Add EQ") {
                    model.addEQ(RoutingEQSection(type: 0, frequencyHz: 1_000, gainDB: 0, q: 1),
                                way: way.id, speaker: speaker.id)
                }
                .disabled(way.eq.count >= Int(N60_PEQ_MAX_SECTIONS))
            }
            if model.context.enforceDriverRoles {
                roleRow(speaker: speaker, way: way)
                protectionRow(speaker: speaker, way: way)
                linkwitzRow(speaker: speaker, way: way)
                firImportRow(speaker: speaker, way: way)
                commissioningRow(way: way)
            }
            linearisationRow(way: way)
            ForEach(Array(way.eq.enumerated()), id: \.offset) { index, section in
                HStack(spacing: DesignSpacing.m.pt) {
                    Text("EQ \(index + 1)").font(DesignType.caption.font).frame(width: 40, alignment: .leading)
                    numberField("Hz", value: section.frequencyHz) { v in
                        model.editWay(way.id, speaker: speaker.id) { $0.eq[index].frequencyHz = v }
                    }
                    numberField("Gain dB", value: section.gainDB) { v in
                        model.editWay(way.id, speaker: speaker.id) { $0.eq[index].gainDB = v }
                    }
                    numberField("Q", value: section.q) { v in
                        model.editWay(way.id, speaker: speaker.id) { $0.eq[index].q = v }
                    }
                    Button("Remove") { model.removeEQ(at: index, way: way.id, speaker: speaker.id) }
                }
            }
        }
    }

    /// E8 S14: mute, solo and Identify for one way. Reflows (`ViewThatFits`) so it never widens the page.
    private func commissioningRow(way: RoutedWay) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { commissioningButtons(way: way) }
            VStack(alignment: .leading, spacing: 6) { commissioningButtons(way: way) }
        }
    }

    @ViewBuilder
    private func commissioningButtons(way: RoutedWay) -> some View {
        Toggle("Mute", isOn: Binding(get: { commissioning.isMuted(way.id) }, set: { _ in commissioning.toggleMute(way.id) }))
            .toggleStyle(.button)
        Toggle("Solo", isOn: Binding(get: { commissioning.isSoloed(way.id) }, set: { _ in commissioning.toggleSolo(way.id) }))
            .toggleStyle(.button)
        if commissioning.isIdentifying(way.id) {
            Button("Stop identify") { commissioning.endIdentify() }
        } else {
            Button("Identify") { commissioning.identify(way.id) }
                .disabled(engine.lifecycleState != .running || !way.isProtectedMeasurementCandidate)
                .help(way.isProtectedMeasurementCandidate
                    ? "Plays quiet noise inside this driver's protected band, with every other driver silent."
                    : "Give this driver a high-pass or low-pass and switch its limiter on first.")
        }
        if commissioning.needsConfirmation(way.id) {
            Label("Not identified yet", systemImage: "questionmark.circle").font(DesignType.caption.font).foregroundStyle(.orange)
        }
    }

    /// E8 S14: the safe first start. While any way is new or changed since it was confirmed, programme audio is held at
    /// silence; the check plays Identify on each way in turn and asks which driver sounded.
    private var commissioningCard: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
            if commissioning.state.hasMuteOrSolo {
                HStack {
                    Label("Some drivers are muted or soloed.", systemImage: "speaker.slash").font(DesignType.label.font)
                    Button("Clear mute and solo") { commissioning.clearAll() }
                }
            }
            if !commissioning.unconfirmed.isEmpty {
                Label(
                    "Program audio is held until each new or changed driver is identified (\(commissioning.unconfirmed.count) to go).",
                    systemImage: "shield.lefthalf.filled").font(DesignType.label.font).foregroundStyle(.orange)
                if let id = commissioning.checkWay {
                    Text("Identify \(commissioning.wayName(id)) and say whether that driver sounded.").font(DesignType.label.font)
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 12) { checkButtons(id) }
                        VStack(alignment: .leading, spacing: 6) { checkButtons(id) }
                    }
                } else {
                    Button("Start the check") { commissioning.beginCheck() }
                        .disabled(engine.lifecycleState != .running)
                    if engine.lifecycleState != .running {
                        Text("Start audio first. Program audio stays silent until the check is done.")
                            .font(DesignType.caption.font).foregroundStyle(.secondary)
                    }
                }
            }
            if let message = commissioning.message {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(DesignType.label.font).foregroundStyle(StatusLevel.attention.color).selectableText(message)
            }
        }
    }

    @ViewBuilder
    private func checkButtons(_ id: UUID) -> some View {
        Button("Play identify") { commissioning.identify(id) }
            .disabled(commissioning.isIdentifying(id))
        Button("Yes, the right driver sounded") { commissioning.confirmCheckWay() }
        Button("No, a different driver sounded", role: .destructive) { commissioning.reportWrongDriver() }
        Button("Close") { commissioning.closeCheck() }
    }

    /// E8 S12: driver role, lowest safe frequency and the one-time confirmation of an inferred role.
    private func roleRow(speaker: RoutedSpeaker, way: RoutedWay) -> some View {
        ViewThatFits(in: .horizontal) {
            roleControls(speaker: speaker, way: way)
            VStack(alignment: .leading, spacing: 6) { roleControls(speaker: speaker, way: way) }
        }
    }

    @ViewBuilder
    private func roleControls(speaker: RoutedSpeaker, way: RoutedWay) -> some View {
        EQControlFlowLayout(spacing: 12, lineSpacing: 6) {
            // E36 S14 (G91): an untyped way of a split or copied speaker shows no type, so Full range can be picked.
            Picker("Driver", selection: Binding<DriverRole?>(
                get: { way.role ?? (ActiveSpeakerFailsafe.onlyMainWay(of: speaker)?.id == way.id ? .fullRange : nil) },
                set: { if let role = $0 { model.setRole(role, way: way.id, speaker: speaker.id) } })) {
                if way.role == nil, ActiveSpeakerFailsafe.onlyMainWay(of: speaker)?.id != way.id {
                    Text("Not set").tag(DriverRole?.none)
                }
                ForEach(DriverRole.allCases, id: \.self) { Text($0.displayName).tag(Optional($0)) }
            }
            .frame(width: 220)
            if way.role != nil {
                numberField("Lowest safe Hz", value: way.declaredLowestSafeHz ?? 0) { v in
                    let hz: Double? = v > 0 ? v : nil
                    if case .needsConfirmation(let message) = model.setLowestSafeHz(
                        hz, way: way.id, speaker: speaker.id) {
                        pendingSafe = PendingSafeChange(speaker: speaker.id, way: way.id, hz: hz, message: message)
                    }
                }
                // E38 S12 (Q21): the suggested crossover never goes below this.
                .help("The lowest frequency from the driver's spec sheet. The suggested crossover never goes below it.")
            }
            // E36 S13: the picker already reads Full range for a way with no type, so choosing it again does nothing.
            if way.roleInferred == true
                || (way.role == nil && ActiveSpeakerFailsafe.onlyMainWay(of: speaker)?.id == way.id) {
                Text(Self.unconfirmedCaption(way))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true).frame(maxWidth: 420, alignment: .leading)
                Button(way.role == nil || (way.role == .fullRange && way.rebuiltFromOutput != nil) ? "Confirm full range" : "Confirm") {
                    model.confirmRole(way: way.id, speaker: speaker.id)
                }
                if let inherited = way.inheritedLowestSafeHz {
                    Text("Plays the old crossover at \(Int(inherited.rounded())) Hz. To confirm, raise the crossover or "
                        + "enter the driver's own lowest safe frequency.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true).frame(maxWidth: 420, alignment: .leading)
                }
            } else if way.role == nil {
                Text("Driver type not set.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    static func unconfirmedCaption(_ way: RoutedWay) -> String {
        if let old = way.rebuiltFromOutput {
            return "This was the old \(old.displayName) output, so it may be a bare driver. Audio stays off until you "
                + "name it: never pick Full range for a tweeter, midrange or woofer."
        }
        return way.role == nil ? "Driver type not confirmed." : "Suggested from this way's position."
    }

    /// E8 S16: the way's optional Linkwitz transform (f0, Q0 of the driver; fp, Qp of the target). Reflows like the
    /// protection row.
    private func linkwitzRow(speaker: RoutedSpeaker, way: RoutedWay) -> some View {
        ViewThatFits(in: .horizontal) {
            linkwitzControls(speaker: speaker, way: way)
            VStack(alignment: .leading, spacing: 6) { linkwitzControls(speaker: speaker, way: way) }
        }
    }

    @ViewBuilder
    private func linkwitzControls(speaker: RoutedSpeaker, way: RoutedWay) -> some View {
        EQControlFlowLayout(spacing: 12, lineSpacing: 6) {
            Toggle("Linkwitz transform", isOn: Binding(
                get: { way.linkwitz != nil },
                set: { model.setLinkwitzEnabled($0, way: way.id, speaker: speaker.id) }))
            if let lt = way.linkwitz {
                numberField("f0 Hz", value: lt.f0Hz) { model.setLinkwitz(f0Hz: $0, way: way.id, speaker: speaker.id) }
                numberField("Q0", value: lt.q0) { model.setLinkwitz(q0: $0, way: way.id, speaker: speaker.id) }
                numberField("fp Hz", value: lt.fpHz) { model.setLinkwitz(fpHz: $0, way: way.id, speaker: speaker.id) }
                numberField("Qp", value: lt.qp) { model.setLinkwitz(qp: $0, way: way.id, speaker: speaker.id) }
            }
        }
    }

    /// E8 S16 part 3 (G9): import a WAV or text impulse response as the way's FIR. Reflows like the other rows.
    private func firImportRow(speaker: RoutedSpeaker, way: RoutedWay) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ViewThatFits(in: .horizontal) {
                firImportControls(speaker: speaker, way: way)
                VStack(alignment: .leading, spacing: 6) { firImportControls(speaker: speaker, way: way) }
            }
            if let note = firImportNotes[way.id] {
                Label(note, systemImage: "exclamationmark.triangle").font(DesignType.label.font).foregroundStyle(.orange)
            }
        }
    }

    @ViewBuilder
    private func firImportControls(speaker: RoutedSpeaker, way: RoutedWay) -> some View {
        EQControlFlowLayout(spacing: 12, lineSpacing: 6) {
            Text("Imported FIR").font(DesignType.caption.font)
            if let fir = way.importedFIR {
                Text("\(fir.name): \(fir.taps.count) taps, \(String(format: "%.1f", fir.latencyMilliseconds)) ms")
                    .font(DesignType.caption.font).foregroundStyle(.secondary)
                Button("Remove") {
                    model.clearImportedFIR(way: way.id, speaker: speaker.id)
                    firImportNotes[way.id] = nil
                }
            }
            Button(way.importedFIR == nil ? "Import WAV or text…" : "Replace…") { importFIR(speaker: speaker, way: way) }
        }
    }

    private func importFIR(speaker: RoutedSpeaker, way: RoutedWay) {
        let panel = NSOpenPanel()
        panel.title = "Import an impulse response"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = ["wav", "txt", "csv"].compactMap { UTType(filenameExtension: $0) }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            firImportNotes[way.id] = model.importFIR(data, fileName: url.lastPathComponent, way: way.id, speaker: speaker.id)
        } catch {
            firImportNotes[way.id] = "The file cannot be read: \(error.localizedDescription)."
        }
    }

    /// E8 S13: the way's limiter (on by default, with live gain reduction) and its optional long-term power limit.
    private func protectionRow(speaker: RoutedSpeaker, way: RoutedWay) -> some View {
        ViewThatFits(in: .horizontal) {
            protectionControls(speaker: speaker, way: way)
            VStack(alignment: .leading, spacing: 6) { protectionControls(speaker: speaker, way: way) }
        }
    }

    @ViewBuilder
    private func protectionControls(speaker: RoutedSpeaker, way: RoutedWay) -> some View {
        EQControlFlowLayout(spacing: 12, lineSpacing: 6) {
            Toggle("Limiter", isOn: Binding(
                get: { way.limiter != nil },
                set: { model.setLimiterEnabled($0, way: way.id, speaker: speaker.id) }))
            if let limiter = way.limiter {
                numberField("Ceiling dB", value: limiter.ceilingDB) { v in
                    model.setLimiterCeiling(v, way: way.id, speaker: speaker.id)
                }
                TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                    let reduction = engine.routedWayGainReductions()[way.endpoint]
                    Text(reduction.map { String(format: "GR %.1f dB", $0) } ?? "GR --")
                        .font(DesignType.caption.font).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            Toggle("Power limit", isOn: Binding(
                get: { way.powerLimit != nil },
                set: { model.setPowerLimitEnabled($0, way: way.id, speaker: speaker.id) }))
            if let power = way.powerLimit {
                numberField("Level dBFS", value: power.levelDB) { v in
                    model.setPowerLimit(levelDB: v, way: way.id, speaker: speaker.id)
                }
                numberField("Time ms", value: power.timeConstantMilliseconds) { v in
                    model.setPowerLimit(timeConstantMilliseconds: v, way: way.id, speaker: speaker.id)
                }
                TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                    let reduction = engine.routedWayPowerLimitReductions()[way.endpoint]
                    Text(reduction.map { String(format: "Power GR %.1f dB", $0) } ?? "Power GR --")
                        .font(DesignType.caption.font).monospacedDigit().foregroundStyle(.secondary)
                        .accessibilityIdentifier("routing.way.powerGR")
                }
            } else if way.role == .tweeter {
                Text("Suggested for a tweeter.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    /// E8 B3: apply, remove and A/B for the way's driver linearisation.
    private func linearisationRow(way: RoutedWay) -> some View {
        let state = model.linearisationState(way.id)
        return HStack(spacing: DesignSpacing.m.pt) {
            Text("Driver linearization").font(DesignType.caption.font)
            Text(state == .active ? "On" : state == .bypassed ? "Bypassed (A)" : "Off")
                .font(DesignType.caption.font).foregroundStyle(.secondary)
            Spacer()
            if state != .none {
                Picker("A/B", selection: Binding(
                    get: { state == .bypassed },
                    set: { model.setLinearisationBypassed($0, way: way.id) })) {
                    Text("A: off").tag(true)
                    Text("B: on").tag(false)
                }
                .pickerStyle(.segmented).frame(width: 150)
                Button("Remove") { model.removeLinearisation(way: way.id) }
            }
            Button(state == .none ? "Apply from Lab" : "Re-apply from Lab") {
                let store = SpeakerMeasurementLabSessionStore()
                do {
                    let sessions = try store.listRecentSessions(limit: 25)
                    let result = try model.applyLabCapture(wayID: way.id, sessions: sessions)
                    interchangeNotes = result.warnings
                    actionError = nil
                } catch {
                    actionError = error.localizedDescription
                }
            }
        }
    }

    private func filterEditor(
        _ title: String, spec: CrossoverCore.FilterSpec?, edge: SpeakerRoutingEditorModel.Edge,
        speaker: RoutedSpeaker, way: RoutedWay
    ) -> some View {
        let fallback = CrossoverCore.FilterSpec(family: .linkwitzRiley, order: 4, cornerHz: 1_000)
        return HStack(spacing: DesignSpacing.s.pt) {
            Toggle(title, isOn: Binding(
                get: { spec != nil },
                set: { on in model.setFilter(on ? fallback : nil, edge: edge, way: way.id, speaker: speaker.id) }))
            if let spec {
                Picker("Family", selection: Binding(
                    get: { spec.family },
                    set: { f in var s = spec; s.family = f
                        model.setFilter(s, edge: edge, way: way.id, speaker: speaker.id) })) {
                    Text("Butterworth").tag(CrossoverCore.Family.butterworth)
                    Text("Bessel").tag(CrossoverCore.Family.bessel)
                    Text("Linkwitz-Riley").tag(CrossoverCore.Family.linkwitzRiley)
                }
                .labelsHidden().frame(width: 130)
                Picker("Slope", selection: Binding(
                    get: { spec.order },
                    set: { o in var s = spec; s.order = o
                        model.setFilter(s, edge: edge, way: way.id, speaker: speaker.id) })) {
                    ForEach(spec.family.orders, id: \.self) { Text("\($0 * 6) dB/oct").tag($0) }
                }
                .labelsHidden().frame(width: 100)
                numberField("Hz", value: spec.cornerHz) { v in
                    var s = spec; s.cornerHz = v
                    model.setFilter(s, edge: edge, way: way.id, speaker: speaker.id)
                }
            }
        }
    }

    private func numberField(_ title: String, value: Double, set: @escaping @MainActor @Sendable (Double) -> Void) -> some View {
        HStack(spacing: DesignSpacing.xs.pt) {
            Text(title).font(DesignType.caption.font).foregroundStyle(.secondary)
            TextField(title, value: Binding(get: { value }, set: set), format: .number.precision(.fractionLength(0...2)))
                .textFieldStyle(.roundedBorder).frame(width: 72)
        }
    }

    /// E8 S14: marks an output whose way is silenced by mute, solo, Identify or the held first start.
    private func silencedSuffix(_ output: PhysicalOutputEndpoint) -> String {
        guard model.context.enforceDriverRoles,
              let way = model.configuration.allWays.first(where: { $0.endpoint == output }),
              commissioning.state.isSilenced(way.id) else { return "" }
        return " (silent)"
    }

    private var matrixCard: some View {
        GroupBox("Matrix") {
            let outputs = model.configuration.outputEndpoints
            if outputs.isEmpty {
                Text("No outputs yet.").foregroundStyle(.secondary)
            } else {
                ScrollView(.horizontal) {
                    Grid(alignment: .center, horizontalSpacing: 8, verticalSpacing: 6) {
                        GridRow {
                            Text("")
                            ForEach(Array(outputs.enumerated()), id: \.offset) { _, output in
                                Text("Out \(output.channelIndex + 1)\(silencedSuffix(output))").font(DesignType.caption.font)
                            }
                        }
                        ForEach(Array(model.matrixCells.enumerated()), id: \.offset) { _, row in
                            GridRow {
                                Text(row.first.map { SpeakerRoutingEditorModel.sourceName($0.source) } ?? "")
                                    .font(DesignType.caption.font).frame(width: 110, alignment: .leading)
                                ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                                    matrixCell(cell)
                                }
                            }
                        }
                    }
                    .padding(.vertical, DesignSpacing.xs.pt)
                }
                Text("A dot is a feed from a speaker's way. Type a gain in dB to add a raw feed; clear it to remove.")
                    .font(DesignType.caption.font).foregroundStyle(.secondary)
            }
        }
    }

    private func matrixCell(_ cell: SpeakerRoutingEditorModel.MatrixCell) -> some View {
        HStack(spacing: DesignSpacing.xs.pt) {
            if cell.fedByWay { Image(systemName: "circle.fill").font(DesignType.caption.font) }
            TextField("", text: Binding(
                get: { cell.rawGain.map { String(format: "%.1f", n60_measure_gain_to_db(max(1e-6, abs($0)))) } ?? "" },
                set: { text in
                    if let db = Double(text) {
                        model.setMatrixGain(source: cell.source, output: cell.output, gain: n60_measure_db_to_gain(db))
                    } else if text.isEmpty {
                        model.removeMatrixEntry(source: cell.source, output: cell.output)
                    }
                }))
                .textFieldStyle(.roundedBorder).frame(width: 56)
        }
    }

    private var pipelineCard: some View {
        let rows = SpeakerRoutingPipeline.rows(
            model.configuration, context: model.context,
            programStages: DynamicsLatency.stages(
                engine.dynamicsConfiguration, sampleRate: model.context.sampleRate, flagOn: FeatureFlags().isEnabled(.dynamicsExtras)))
        return DisclosureGroup("Pipeline") {
            VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
                if rows.isEmpty { Text("Nothing is routed yet.").foregroundStyle(.secondary) }
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
                        Text("\(row.title) (output \(row.output.channelIndex + 1))").font(DesignType.sectionTitle.font)
                        ForEach(Array(row.steps.enumerated()), id: \.offset) { _, step in
                            HStack(alignment: .firstTextBaseline) {
                                Text(step.title).frame(width: 90, alignment: .leading)
                                Text(step.detail).foregroundStyle(.secondary)
                                Spacer()
                                if step.latencyFrames > 0 {
                                    Text(String(format: "%.2f ms", step.latencyFrames / model.context.sampleRate * 1000))
                                        .monospacedDigit().foregroundStyle(.secondary)
                                }
                            }
                            .font(DesignType.label.font)
                        }
                        ForEach(Array(row.notes.enumerated()), id: \.offset) { _, note in
                            Label(note, systemImage: "exclamationmark.triangle").font(DesignType.caption.font)
                        }
                        Text(String(format: "Total latency %.2f ms", row.totalLatencyMilliseconds(sampleRate: model.context.sampleRate)))
                            .font(DesignType.caption.font).foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, DesignSpacing.s.pt)
        }
    }

    private var camillaCard: some View {
        GroupBox("CamillaDSP") {
            VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
                HStack {
                    Button("Import YAML…") { importCamilla() }
                    Button("Export YAML…") { exportCamilla() }
                        .disabled(model.configuration.speakers.isEmpty && model.configuration.matrix.isEmpty)
                }
                ForEach(Array(interchangeNotes.enumerated()), id: \.offset) { _, note in
                    Label(note, systemImage: "info.circle").font(DesignType.label.font)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func importCamilla() {
        let panel = NSOpenPanel()
        panel.title = "Import CamillaDSP YAML"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = ["yml", "yaml"].compactMap { UTType(filenameExtension: $0) }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        do {
            let text = try String(contentsOf: url, encoding: .utf8)
            let uid = engine.selectedOutputDevice?.uid ?? ""
            let imported = try CamillaDSPRouting.importRouting(text, context: model.context, deviceUID: uid)
            interchangeNotes = imported.warnings
            if let routing = imported.routing {
                var next = routing
                next.enabled = model.configuration.enabled
                if let note = model.applyImportedRouting(next) { interchangeNotes.append(note) }
            } else {
                interchangeNotes.append("The file has no routing to import.")
            }
            if !imported.programEQ.isEmpty {
                interchangeNotes.append("Program EQ in the file was not applied; import it from the Equalizer tab.")
            }
        } catch {
            interchangeNotes = ["Import failed: \(error.localizedDescription)"]
        }
    }

    private func exportCamilla() {
        let exported = CamillaDSPRouting.exportRouting(
            model.configuration, context: model.context, playbackDeviceName: engine.selectedOutputDevice?.name)
        let panel = NSSavePanel()
        panel.title = "Export CamillaDSP YAML"
        panel.nameFieldStringValue = "NotchSixty-routing.yml"
        panel.allowedContentTypes = ["yml", "yaml"].compactMap { UTType(filenameExtension: $0) }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        do {
            try Data(exported.yaml.utf8).write(to: url, options: .atomic)
            interchangeNotes = exported.warnings
        } catch {
            interchangeNotes = ["Export failed: \(error.localizedDescription)"]
        }
    }

    /// E37 S5: the fix for a speaker split over two devices, and where the subwoofers belong.
    private var hasSplitGuidance: Bool {
        !model.splitFixes(devices: engine.outputDevices, masterUID: engine.clockMasterUID).isEmpty
            || model.subwooferHint(devices: engine.outputDevices, masterUID: engine.clockMasterUID) != nil
    }

    private var splitGuidanceCard: some View {
        GroupBox("Speakers on more than one device") {
            VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) { splitGuidance }
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private var splitGuidance: some View {
        let master = engine.clockMasterUID
        ForEach(model.splitFixes(devices: engine.outputDevices, masterUID: master)) { fix in
            VStack(alignment: .leading, spacing: 2) {
                if let blocker = fix.blocker {
                    Text("\(fix.speakerName) cannot be put on one device: \(blocker)")
                        .font(DesignType.caption.font).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Button(fix.summary) {
                        if !model.applySplitFix(fix) { actionError = "The routing changed; check it and try again." }
                    }
                    .disabled(engine.lifecycleState != .idle)
                    Text("Keeps all of \(fix.speakerName)'s drivers on one clock, so the crossover phase no longer depends on drift compensation.")
                        .font(DesignType.caption.font).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        if let hint = model.subwooferHint(devices: engine.outputDevices, masterUID: master) {
            Label(hint.text, systemImage: "lightbulb").font(DesignType.caption.font)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var messagesCard: some View {
        GroupBox("Checks") {
            VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
                ForEach(Array(model.messages.enumerated()), id: \.offset) { _, line in
                    Label(line, systemImage: "exclamationmark.circle").font(DesignType.label.font)
                }
                if !model.pendingClockWarnings.isEmpty {
                    Button("I understand: acknowledge the clock warning") { model.acknowledgeClockWarnings() }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Per-way curves (thin) and the summed response (bold) of one speaker, 20 Hz to 20 kHz, 24 dB span.
private struct RoutingResponsePlot: View {
    @ObservedObject var model: SpeakerRoutingEditorModel
    let speaker: RoutedSpeaker

    var body: some View {
        let freqs = model.plotFrequencies()
        let ways = speaker.ways.map { model.wayMagnitudesDB($0, frequencies: freqs) ?? freqs.map { _ in -60 } }
        let sum = model.summedMagnitudesDB(speaker, frequencies: freqs) ?? freqs.map { _ in -60 }
        Canvas { context, size in
            func path(_ values: [Double]) -> Path {
                var p = Path()
                for (i, v) in values.enumerated() {
                    let x = size.width * CGFloat(i) / CGFloat(max(1, values.count - 1))
                    let y = size.height * CGFloat((12 - min(12, max(-36, v))) / 48)
                    i == 0 ? p.move(to: CGPoint(x: x, y: y)) : p.addLine(to: CGPoint(x: x, y: y))
                }
                return p
            }
            var zero = Path()
            let y0 = size.height * 12 / 48
            zero.move(to: CGPoint(x: 0, y: y0)); zero.addLine(to: CGPoint(x: size.width, y: y0))
            context.stroke(zero, with: .color(.secondary.opacity(0.4)), lineWidth: 0.5)
            for values in ways { context.stroke(path(values), with: .color(.secondary), lineWidth: 1) }
            context.stroke(path(sum), with: .color(.accentColor), lineWidth: 2)
        }
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: DesignRadius.small.pt))
        .accessibilityLabel("Crossover response for \(speaker.name)")
    }
}
