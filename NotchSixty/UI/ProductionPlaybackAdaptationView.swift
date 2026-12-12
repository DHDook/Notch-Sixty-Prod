import AppKit
import SwiftUI

/// E30 S1 (`e30.everyday`): what the Playback Adaptation page says. Kept out of the view so it can be tested.
enum PlaybackAdaptationPageModel {
    static func modeDescription(_ mode: ActiveAcousticsPlaybackAdaptationMode) -> String {
        switch mode {
        case .off:
            return "Playback is never changed. Pick Music Focus or Conversation Focus to adapt to the room."
        case .musicFocus:
            return "Keeps music clear as the room gets noisier, with a small bounded lift."
        case .conversationFocus:
            return "Turns music down a little and makes room for voices while people talk."
        }
    }

    static func holdText(_ reason: AmbientCompensationHoldReason) -> String {
        switch reason {
        case .disabled: return "Playback Adaptation is off."
        case .baselineRequired: return "Measure the quiet room first."
        case .playbackModelRequired:
            return "Waiting: choose a measured listening position so the microphone can tell the music from the room."
        case .lowSeparationConfidence: return "Waiting: the microphone cannot tell the music from the room well enough."
        case .nonstationaryTransient: return "Waiting: a short loud sound was ignored."
        case .invalidEvidence: return "Waiting for the microphone."
        case .noAvailableHeadroom: return "No headroom left for a level lift."
        }
    }

    /// The baseline card's one line of status.
    static func baselineStatus(
        capture: QuietBaselineCaptureState,
        record: QuietBaselineRecord?,
        legacyLevelDBFS: Double?,
        needsNewMicrophone: Bool
    ) -> String {
        switch capture {
        case .collecting(let progress):
            return "Listening to the room… \(Int((progress * 100).rounded()))%"
        case .refused(let reason):
            return reason.message
        case .idle, .captured:
            break
        }
        if needsNewMicrophone {
            return "The quiet room was measured with another microphone. Measure it again with this one."
        }
        if let record {
            let when = record.capturedAt.formatted(date: .abbreviated, time: .shortened)
            return String(format: "Quiet room measured %@ at %.1f dBFS.", when, record.levelDBFS)
        }
        if let legacyLevelDBFS {
            return String(format: "Quiet room set at %.1f dBFS (no band detail). Measure again for a better match.", legacyLevelDBFS)
        }
        return "Not measured yet. Pause your music, keep the room quiet and measure for 3 seconds."
    }
}

/// E30 S1 (`e30.everyday`): Playback Adaptation on its own page in the Playback group, after Dynamics. Mode, Strength,
/// Maximum lift, the guided quiet baseline, live status and hold-to-compare. Edits go through the same controller setters
/// as Active Acoustics, with undo (E31 `ActiveAcousticsEditState`). Nothing here touches Quiet Zone or the arm.
struct ProductionPlaybackAdaptationView: View {
    var engine: AudioIOEngine
    @ObservedObject var ambient: AmbientCompensationController
    @ObservedObject var quietZone: ActiveQuietZoneController
    @ObservedObject var microphone: RoomCorrectionCalibrationController
    @ObservedObject var projects: RoomCorrectionProjectController

    @State private var actionError: String?
    @State private var history = EditHistory<ActiveAcousticsEditState>()
    @Environment(\.undoManager) private var undoManager

    var body: some View {
        ProductionPageContainer {
            VStack(alignment: .leading, spacing: DesignSpacing.xl.pt) {
                Text("Adapts your music to the noise in the room, using a microphone. It never makes music louder than the limit you set.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                ProductionAcousticsMicrophoneCard(ambient: ambient, microphone: microphone)

                if microphone.permissionStatus != .authorized {
                    Button("Allow Microphone Access") {
                        Task {
                            await microphone.requestMicrophonePermission()
                            if microphone.permissionStatus == .authorized { ambient.prepareForUse() }
                        }
                    }
                    .buttonStyle(.glassProminent)
                }

                modeCard
                ProductionAcousticsResultCard(
                    lines: AcousticsResultModel.playbackAdaptation(
                        target: ambient.appliedTarget, monitoring: ambient.playbackAdaptationActive).map { [$0] } ?? [],
                    emptyText: "No change to your music right now.",
                    history: [],
                    compare: .init(
                        isHeld: ambient.compareHeld,
                        unavailableReason: ambient.playbackAdaptationActive ? nil : "Turn Playback Adaptation on to compare.",
                        setHeld: { ambient.setCompareHeld($0) }),
                    compareNote: nil)
                baselineCard
                tuningCard

                if let actionError {
                    Label(actionError, systemImage: "exclamationmark.triangle")
                        .font(DesignType.caption.font)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .onAppear { configureHistory() }
        .onChange(of: undoManager.map(ObjectIdentifier.init)) { _, _ in configureHistory() }
        .onChange(of: undoState) { _, _ in
            if undoEnabled { history.observeEdit(describe: ActiveAcousticsEditState.describe) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .editHistoryRefused)) { note in
            if let reason = note.userInfo?["reason"] as? String { actionError = reason }
        }
        .onDisappear {
            history.clear()
            ambient.setCompareHeld(false)
            ambient.cancelGuidedQuietBaseline()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            ambient.setCompareHeld(false)
        }
    }

    // MARK: Cards

    private var modeCard: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
            HStack(alignment: .firstTextBaseline) {
                Text("Mode").font(DesignType.sectionTitle.font)
                Spacer()
                Text(ambient.monitorStatus.displayName.uppercased())
                    .font(DesignType.caption.font.bold())
                    .foregroundStyle(ambient.monitorStatus == .failed ? .red
                        : ambient.monitorStatus == .compensating ? .green : .secondary)
                    .accessibilityIdentifier("playbackAdaptation.status")
            }
            Picker("Playback Adaptation", selection: Binding(
                get: { ambient.playbackAdaptationMode },
                set: { mode in perform { try ambient.setPlaybackAdaptationMode(mode) } })
            ) {
                ForEach(ActiveAcousticsPlaybackAdaptationMode.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 520)
            Text(PlaybackAdaptationPageModel.modeDescription(ambient.playbackAdaptationMode))
                .font(DesignType.caption.font)
                .foregroundStyle(.secondary)
            if ambient.playbackAdaptationActive, let reason = ambient.appliedTarget.holdReason {
                Label(PlaybackAdaptationPageModel.holdText(reason), systemImage: "pause.circle")
                    .font(DesignType.caption.font)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("playbackAdaptation.hold")
            }
        }
        .padding(DesignSpacing.l.pt)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: DesignRadius.large.pt))
    }

    private var baselineCard: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
            Text("Quiet room").font(DesignType.sectionTitle.font)
            Text(PlaybackAdaptationPageModel.baselineStatus(
                capture: ambient.baselineCapture,
                record: ambient.storedQuietBaseline,
                legacyLevelDBFS: ambient.configuration.baselineAmbientLevelDBFS,
                needsNewMicrophone: ambient.quietBaselineNeedsNewMicrophone))
                .font(DesignType.caption.font)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("playbackAdaptation.baseline")
            if case .collecting(let progress) = ambient.baselineCapture {
                ProgressView(value: progress).frame(maxWidth: 320)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: DesignSpacing.m.pt) { baselineButtons }
                VStack(alignment: .leading, spacing: DesignSpacing.s.pt) { baselineButtons }
            }
        }
        .padding(DesignSpacing.l.pt)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: DesignRadius.large.pt))
    }

    @ViewBuilder private var baselineButtons: some View {
        if ambient.guidedQuietBaselineRunning {
            Button("Cancel") { ambient.cancelGuidedQuietBaseline() }
                .buttonStyle(.glass)
        } else {
            Button("Measure Quiet Room") { perform { try ambient.beginGuidedQuietBaseline() } }
                .buttonStyle(.glassProminent)
                .disabled(microphone.permissionStatus != .authorized || microphone.selectedInputDevice == nil)
            if ambient.configuration.baselineAmbientLevelDBFS != nil {
                Button("Clear") { perform { try ambient.clearQuietBaseline() } }
                    .buttonStyle(.glass)
            }
        }
    }

    private var tuningCard: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
            Text("Tuning").font(DesignType.sectionTitle.font)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: DesignSpacing.m.pt) { modelLabel; modelPicker }
                VStack(alignment: .leading, spacing: DesignSpacing.s.pt) { modelLabel; modelPicker }
            }
            HStack(spacing: DesignSpacing.m.pt) {
                Text("Strength").frame(width: 110, alignment: .leading)
                Slider(
                    value: Binding(get: { ambient.configuration.strength },
                                   set: { value in perform { try ambient.setStrength(value) } }),
                    in: 0...1, step: 0.05)
                    .designSlider("Strength", value: ambient.configuration.strength, unit: .percent)
                    .frame(maxWidth: 420)
                Text("\(Int((ambient.configuration.strength * 100).rounded()))%")
                    .monospacedDigit()
                    .frame(width: 54, alignment: .trailing)
            }
            if ambient.playbackAdaptationMode != .conversationFocus {
                Toggle("Allow a small level lift", isOn: Binding(
                    get: { ambient.configuration.levelCompensationEnabled },
                    set: { value in perform { try ambient.setLevelCompensationEnabled(value) } }))
                    .toggleStyle(.switch)
                HStack(spacing: DesignSpacing.m.pt) {
                    Text("Maximum lift").frame(width: 110, alignment: .leading)
                    Slider(
                        value: Binding(get: { ambient.configuration.maximumLevelCompensationDB },
                                       set: { value in perform { try ambient.setMaximumLevelCompensationDB(value) } }),
                        in: 0...6, step: 0.5)
                        .designSlider("Maximum lift", value: ambient.configuration.maximumLevelCompensationDB, unit: .db)
                        .frame(maxWidth: 420)
                        .disabled(!ambient.configuration.levelCompensationEnabled)
                    Text("\(ambient.configuration.maximumLevelCompensationDB, specifier: "%.1f") dB")
                        .monospacedDigit()
                        .frame(width: 62, alignment: .trailing)
                }
                Text("The lift never exceeds the smaller of this limit and the headroom left in your Content Preset (\(engine.ambientCompensationAvailableHeadroomDB, specifier: "%.1f") dB now).")
                    .font(DesignType.caption.font)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Conversation Focus only turns music down, never up.")
                    .font(DesignType.caption.font)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(DesignSpacing.l.pt)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: DesignRadius.large.pt))
    }

    private var modelLabel: some View {
        Text("Listening position").frame(width: 110, alignment: .leading)
    }

    private var modelPicker: some View {
        Picker("Listening position", selection: Binding(
            get: { ambient.configuration.playbackModelPositionID },
            set: { id in perform { try ambient.setPlaybackModelPosition(id) } })
        ) {
            Text("Observe only").tag(UUID?.none)
            ForEach(ambient.availableModelPositions) { Text($0.name).tag(UUID?.some($0.id)) }
        }
        .labelsHidden()
        .frame(maxWidth: 300)
    }

    // MARK: Actions and undo

    private func perform(_ operation: () throws -> Void) {
        actionError = nil
        do { try operation() } catch { actionError = error.localizedDescription }
    }

    private var undoEnabled: Bool { FeatureFlags.isEnabledProcessWide(.signalPath) }

    private var undoState: ActiveAcousticsEditState {
        ActiveAcousticsEditState.current(ambient: ambient, quietZone: quietZone)
    }

    private func configureHistory() {
        guard undoEnabled else { return }
        history.configure(
            undoManager: undoManager,
            live: { undoState },
            apply: { target in try ActiveAcousticsEditState.apply(target, ambient: ambient, quietZone: quietZone) })
    }
}
