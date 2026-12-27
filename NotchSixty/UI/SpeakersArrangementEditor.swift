import Combine
import SwiftUI

// E12 S16 (G17): the speaker arrangement editor on the Speakers tab. The views are the wizard's Speakers step (they
// take any `SpeakerArrangementEditing`), and every change is written by `SystemArrangementApplier`, the same code the
// wizard uses. A change marks the calibration out of date through the stamp (E12 S15).

/// What the Speakers step reads and edits. The wizard's flow model and the tab's editor model both conform.
@MainActor
protocol SpeakerArrangementEditing: ObservableObject {
    var topologyPreset: SystemSetupTopologyPreset { get set }
    var speakerChoices: SystemSetupSpeakerChoices { get }
    var arrangement: SystemArrangement? { get }
    var capabilityRows: [(feature: SystemFeature, availability: CapabilityAvailability)] { get }
    func chooseLayout(_ layout: OutputProgramLayout)
    func chooseBass(_ bass: BassHandling)
    func chooseReceiverBass(_ receiverBass: ReceiverBass)
    func chooseSubwooferCount(_ count: Int)
    /// E38 S12: the suggested crossover under the Crossover control; nil hides it.
    var speakersCrossoverSuggestion: CrossoverSuggestionLine? { get }
    /// E38 S12: Use on that line.
    func useSpeakersCrossoverSuggestion()
    /// E38 S9: what the crossover phase picker needs; nil hides it (`e38.crossover-phase-modes` off).
    var crossoverPhaseContext: CrossoverPhaseContext? { get }
    /// E39 S4: `e39.multi-dac` is on, so a two-channel output offers "Sub on another output device".
    var outputGroupsEnabled: Bool { get }
    /// E39 S4: the output has more than one device.
    var outputGroupIsMulti: Bool { get }
    /// E39 S4: the group outputs sub `subIndex` can use, as "Device · channel N".
    func subOutputChoices(subIndex: Int) -> [(endpoint: PhysicalOutputEndpoint, label: String)]
    func subOutput(index: Int) -> PhysicalOutputEndpoint?
    func chooseSubOutput(index: Int, endpoint: PhysicalOutputEndpoint)
    /// E39 S4: shown under "Sub on another output device" while the output has only one device.
    var subOnAnotherDeviceHint: String? { get }
}

extension SpeakerArrangementEditing {
    /// The wizard's Speakers step comes before any measurement, so it shows no suggestion (the Bass step does).
    var speakersCrossoverSuggestion: CrossoverSuggestionLine? { nil }
    func useSpeakersCrossoverSuggestion() {}
    var outputGroupsEnabled: Bool { false }
    var outputGroupIsMulti: Bool { false }
    func subOutputChoices(subIndex: Int) -> [(endpoint: PhysicalOutputEndpoint, label: String)] { [] }
    func subOutput(index: Int) -> PhysicalOutputEndpoint? { nil }
    func chooseSubOutput(index: Int, endpoint: PhysicalOutputEndpoint) {}
    var subOnAnotherDeviceHint: String? { nil }
}

@MainActor
final class SpeakersArrangementEditorModel: ObservableObject, SpeakerArrangementEditing {
    private let engine: AudioIOEngine
    private let profiles: ProductProfileController
    @Published var topologyPreset = SystemSetupTopologyPreset(topology: .stereo) {
        didSet {
            if topologyPreset != oldValue, !isLoading {
                // E38 S9: a phase-only edit (mode, budget, Video mode) leaves the arrangement and the calibration alone.
                var others = topologyPreset
                others.phase = oldValue.phase
                if others == oldValue { applyPhaseChoice(previous: oldValue.phase) } else { crossoverChanged() }
            }
            if topologyPreset.crossoverHz != oldValue.crossoverHz || topologyPreset.slope != oldValue.slope {
                refreshCrossoverSuggestion()
            }
        }
    }
    /// E38 S12: set from `e38.crossover-suggest`; tests switch it directly.
    var crossoverSuggestEnabled = FeatureFlags().isEnabled(.crossoverSuggest)
    /// E38 S12: the suggestion from the guided seat captures, nil when there are none (or no subwoofer).
    @Published private(set) var speakersCrossoverSuggestion: CrossoverSuggestionLine?
    /// E38 S12: the running suggestion scan (tests await it).
    private(set) var crossoverSuggestionTask: Task<Void, Never>?
    private var crossoverSuggestionGeneration = 0
    private weak var calibration: MultichannelCalibrationController?
    private var calibrationWatch: AnyCancellable?
    @Published private(set) var speakerChoices = SystemSetupSpeakerChoices()
    @Published private(set) var arrangement: SystemArrangement?
    @Published var message: String?
    private var isLoading = false
    /// E38 S9: set from `e38.crossover-phase-modes`; tests switch it directly.
    var crossoverPhaseEnabled = FeatureFlags().isEnabled(.crossoverPhaseModes)
    /// E38 S9 (Q18): shown after a phase change while a timing room correction is installed; cleared by the next change.
    @Published private(set) var crossoverPhaseNotice: String?

    var crossoverPhaseContext: CrossoverPhaseContext? {
        crossoverPhaseEnabled ? .current(engine: engine, notice: crossoverPhaseNotice) : nil
    }

    init(engine: AudioIOEngine, profiles: ProductProfileController) {
        self.engine = engine
        self.profiles = profiles
        reload()
    }

    private var detectedChannelCount: Int { Int(engine.selectedOutputDevice?.outputChannelCount ?? 0) }

    /// Reads the stored arrangement (or derives one from the stored bass settings, as the wizard does).
    func reload() {
        isLoading = true
        defer { isLoading = false }
        let snapshot = profiles.captureSystemState()
        topologyPreset = SystemSetupTopologyPreset.current(from: snapshot)
        let stored = profiles.selectedSystemProfile?.state.systemArrangement
        let resolved = stored
            ?? SystemArrangementMigration.derive(from: snapshot, detectedChannelCount: detectedChannelCount)
            ?? SystemSetupArrangementPlanner.arrangement(
                deviceUID: engine.selectedOutputDevice?.uid ?? "", detectedChannelCount: detectedChannelCount,
                channelsInUse: 2, choices: SystemSetupSpeakerChoices())
        arrangement = resolved
        speakerChoices = SystemSetupArrangementPlanner.choices(from: resolved)
    }

    var capabilityRows: [(feature: SystemFeature, availability: CapabilityAvailability)] {
        guard let arrangement else { return [] }
        return SystemSetupArrangementPlanner.capabilityRows(arrangement, deviceChannelCount: detectedChannelCount)
    }

    func chooseLayout(_ layout: OutputProgramLayout) { speakerChoices.layout = layout; rebuildAndApply() }

    func chooseBass(_ bass: BassHandling) {
        speakerChoices.bass = bass
        if bass == .dspToSubOutputs || bass.isDownstream, speakerChoices.subwooferCount == 0 {
            speakerChoices.subwooferCount = 1
        }
        rebuildAndApply()
    }

    func chooseReceiverBass(_ receiverBass: ReceiverBass) {
        speakerChoices.receiverBass = receiverBass
        rebuildAndApply()
    }

    func chooseSubwooferCount(_ count: Int) {
        speakerChoices.subwooferCount = min(max(count, 0), SystemArrangement.maxSubwoofers)
        rebuildAndApply()
    }

    // MARK: E38 S12 suggested crossover

    /// Reads the guided seat captures from `calibration` (the Speakers page's environment controller) and works out the
    /// suggestion again whenever they change.
    func attach(calibration: MultichannelCalibrationController?) {
        guard calibration !== self.calibration || calibrationWatch == nil else { return }
        self.calibration = calibration
        calibrationWatch = calibration.map { controller in
            // dropFirst: the current captures are read by the refresh below; only later changes re-run the scan.
            controller.$measurements.combineLatest(controller.$seats).dropFirst()
                .debounce(for: .milliseconds(200), scheduler: RunLoop.main)
                .sink { [weak self] _, _ in self?.refreshCrossoverSuggestion() }
        }
        refreshCrossoverSuggestion()
    }

    /// Works out the suggestion off the main actor for the crossover in use; hidden unless bass goes to subwoofer outputs.
    func refreshCrossoverSuggestion() {
        crossoverSuggestionGeneration += 1
        let generation = crossoverSuggestionGeneration
        crossoverSuggestionTask?.cancel()
        guard crossoverSuggestEnabled, speakerChoices.bass == .dspToSubOutputs, let calibration,
              !calibration.measurements.isEmpty else {
            speakersCrossoverSuggestion = nil
            crossoverSuggestionTask = nil
            return
        }
        let sources = calibration.sources, seats = calibration.seats, measurements = calibration.measurements
        let bass = profiles.captureSystemState().bassManagement
        crossoverSuggestionTask = Task { [weak self] in
            let line = await Task.detached(priority: .userInitiated) {
                CrossoverSuggestionPlanner.bassLine(
                    sources: sources, seats: seats, measurements: measurements, sampleRate: nil, bass: bass)
            }.value
            guard let self, !Task.isCancelled, generation == self.crossoverSuggestionGeneration else { return }
            self.speakersCrossoverSuggestion = line
        }
    }

    /// Use sets the crossover to the suggestion through the same path as the Crossover control (the calibration is then
    /// out of date; the Bass step redesigns from the same captures without measuring again).
    func useSpeakersCrossoverSuggestion() {
        guard crossoverSuggestEnabled, let line = speakersCrossoverSuggestion, line.canUse, let hz = line.suggestedHz
        else { return }
        topologyPreset.crossoverHz = min(max(hz, SystemSetupTopologyPreset.crossoverRangeHz.lowerBound),
                                         SystemSetupTopologyPreset.crossoverRangeHz.upperBound)
    }

    /// E38 S9: writes the phase choice onto the stored bass settings (the engine republishes the graph). A refusal puts
    /// the choice back and says why. A timing room correction measured with the earlier phase gets a notice (Q18), not a
    /// refusal.
    private func applyPhaseChoice(previous: CrossoverPhaseChoice) {
        var bass = profiles.captureSystemState().bassManagement
        topologyPreset.phase.write(to: &bass)
        do {
            try profiles.replaceSelectedSystemBassManagement(bass)
            message = nil
            let modeChanged = topologyPreset.phase.mode != previous.mode
            crossoverPhaseNotice = modeChanged && CrossoverPhaseNotice.applies(to: engine.roomCorrectionConfiguration)
                ? CrossoverPhaseNotice.message : nil
        } catch {
            message = error.localizedDescription
            isLoading = true
            topologyPreset.phase = previous
            isLoading = false
        }
    }

    private func crossoverChanged() {
        guard arrangement != nil else { return }
        rebuildAndApply()
    }

    /// Rebuilds the arrangement from the choices and writes it. A refusal puts everything back and says why.
    private func rebuildAndApply() {
        // E39 S6h: from the stored arrangement, so an edit never brings back a group another page or an undo has changed.
        let asOneChange = FeatureFlags().isEnabled(.multiDAC)
        let stored = asOneChange ? profiles.selectedSystemProfile?.state.systemArrangement : nil
        let previousArrangement = stored ?? arrangement
        let previousChoices = SystemSetupArrangementPlanner.choices(
            from: previousArrangement ?? SystemSetupArrangementPlanner.arrangement(
                deviceUID: "", detectedChannelCount: detectedChannelCount, channelsInUse: 2,
                choices: SystemSetupSpeakerChoices()))
        // E39 S6d (G68): the stored crossover is not loaded: nothing to apply, and nothing to put back.
        if let block = profiles.storedCrossoverBlock {
            message = block.localizedDescription
            speakerChoices = previousChoices
            return
        }
        let base = profiles.captureSystemState()
        let uid = engine.selectedOutputDevice?.uid ?? previousArrangement?.outputs.deviceUID ?? ""
        var updated = SystemSetupArrangementPlanner.arrangement(
            deviceUID: uid, detectedChannelCount: detectedChannelCount,
            channelsInUse: previousArrangement?.outputs.channelsInUse ?? 2,
            choices: speakerChoices, keeping: previousArrangement,
            group: asOneChange ? previousArrangement?.outputs.group : nil)
        let hadConfiguration = SpeakerFeedTable.hadConfiguration(
            arrangement: profiles.selectedSystemProfile?.state.systemArrangement, bass: base.bassManagement)
        // E39 S6h: one checked change, so a refusal leaves nothing to put back. It never asks about a crossover: an edit here
        // that would leave a driver without one is refused, and only the routing editor can take it away (G105).
        if !asOneChange { profiles.stampBeforeManualChange(hadConfiguration: hadConfiguration) }
        do {
            var resetNote: String?
            if asOneChange {
                let speakers = try SpeakerSetupTargets.speakers(
                    updated, base: base, topologyPreset: topologyPreset, chosenOutput: nil, engine: engine, profiles: profiles)
                updated = speakers.arrangement
                resetNote = speakers.resetNote
                let stamp = profiles.manualChangeStamp(hadConfiguration: hadConfiguration)  // of the setup before the change
                try profiles.changeSetup(speakers.target)
                profiles.store(manualChangeStamp: stamp)
            } else {
                try SystemArrangementApplier.apply(
                    updated, base: base, topologyPreset: topologyPreset, profiles: profiles, engine: engine)
            }
            arrangement = updated
            let layout = speakerChoices.layout
            speakerChoices = SystemSetupArrangementPlanner.choices(from: updated)
            speakerChoices.layout = layout
            message = resetNote
        } catch {
            message = error.localizedDescription
            if !asOneChange { restore(base: base, previous: previousArrangement) }
            arrangement = previousArrangement
            speakerChoices = previousChoices
        }
        refreshCrossoverSuggestion()
    }

    /// E39 S6h: a setup change of any page has ended; one that was undone brings the earlier speakers back here as well.
    func setupChanged(_ status: SetupChangeStatus) {
        guard status.failure != nil || profiles.selectedSystemProfile?.state.systemArrangement != arrangement
                || SystemSetupTopologyPreset.current(from: profiles.captureSystemState()) != topologyPreset else { return }
        reload()
        refreshCrossoverSuggestion()
        if let failure = status.failure { message = failure }
    }

    /// Flag off: puts the stored bass settings and arrangement back after a refused edit.
    private func restore(base: PlaybackSystemState, previous: SystemArrangement?) {
        try? profiles.replaceSelectedSystemOutputDeviceProfile(nil)
        try? profiles.replaceSelectedSystemBassManagement(base.bassManagement)
        if let profile = base.outputDeviceProfile { try? profiles.replaceSelectedSystemOutputDeviceProfile(profile) }
        try? profiles.replaceSelectedSystemArrangement(previous)
    }
}

/// The editor card on the Speakers tab: the wizard's Speakers step in a titled box.
struct SpeakersArrangementEditorCard: View {
    @StateObject private var model: SpeakersArrangementEditorModel
    @ObservedObject var profiles: ProductProfileController
    /// E38 S12: the guided seat captures the suggested crossover reads.
    @Environment(\.speaker3DCalibration) private var calibration

    init(engine: AudioIOEngine, profiles: ProductProfileController) {
        self.profiles = profiles
        _model = StateObject(wrappedValue: SpeakersArrangementEditorModel(engine: engine, profiles: profiles))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
            Text("Speaker arrangement").font(DesignType.sectionTitle.font)
            Text("Changing this marks your calibration out of date; measure again afterwards.")
                .font(DesignType.caption.font).foregroundStyle(.secondary)
            SystemSetupSpeakersStep(model: model)
            if let message = model.message {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(DesignType.label.font)
                    .foregroundStyle(StatusLevel.problem.color)
            }
        }
        .padding(DesignSpacing.l.pt)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: .rect(cornerRadius: DesignRadius.medium.pt))
        .onChange(of: profiles.selectedSystemProfileID) { _, _ in model.reload(); model.refreshCrossoverSuggestion() }
        .onChange(of: profiles.setupChangeStatus) { _, status in model.setupChanged(status) }
        .onAppear { model.attach(calibration: calibration) }
    }
}
