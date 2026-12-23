import SwiftUI

/// E10 S11 (`e10.seat-presets`): named seat weightings, right under the positions whose weights they name. The page's
/// Included switches and Weight steppers stay the only weight editor; this card names what they are set to, designs it
/// once and plays it. A preset that no longer fits the measurements or the system says why and offers a redesign.
struct RoomCorrectionSeatPresetsCard: View {
    @ObservedObject var projects: RoomCorrectionProjectController
    /// The page's current "Correct" choice and design settings, used by Save and Update.
    var kind: RoomCorrectionDesignKind
    var parameters: RoomCorrectionDesignParameters
    var onError: (String?) -> Void = { _ in }

    @State private var newName = ""
    @State private var working: String?
    @State private var renaming: RoomCorrectionSeatPreset?
    @State private var renameText = ""
    @State private var deleting: RoomCorrectionSeatPreset?
    /// E31: undo of a save, switch, update, rename or delete. A switch is undone to the exact earlier correction.
    @State private var history = EditHistory<RoomCorrectionSeatPresetEditState>()
    @Environment(\.undoManager) private var undoManager

    private var busy: Bool { projects.isSeatPresetBusy }
    private var canDesign: Bool { projects.target != nil && projects.positions.contains { $0.included && $0.weight > 0 } }
    private var trimmedName: String { newName.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        // One stamp for every row; it hashes the arrangement and routing.
        let stamp = projects.profiles.currentCalibrationStamp()
        VStack(alignment: .leading, spacing: DesignSpacing.l.pt) {
            VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
                Text("Seat presets").font(DesignType.sectionTitle.font)
                caption("Set the weights above, then save them under a name, for example \"Just me\" or \"Whole sofa\". Each "
                    + "preset is designed once from these measurements, and you can switch without measuring again. "
                    + "Presets belong to this project; a new project starts without them.")
            }

            ForEach(projects.seatPresets) { preset in
                row(preset, reasons: projects.seatPresetReasons(preset, stamp: stamp))
                Divider()
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: DesignSpacing.m.pt) { nameField.frame(width: 260); saveButton }
                VStack(alignment: .leading, spacing: DesignSpacing.s.pt) { nameField.frame(maxWidth: 260); saveButton }
            }
            if projects.target == nil { caption("Choose a target in Target & Design below before saving a preset.") }
            if let working {
                HStack(spacing: DesignSpacing.s.pt) {
                    ProgressView().controlSize(.small)
                    caption(working)
                }
            }
        }
        .padding(DesignSpacing.xl.pt)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: .rect(cornerRadius: DesignRadius.large.pt))
        .overlay {
            RoundedRectangle(cornerRadius: DesignRadius.large.pt, style: .continuous)
                .stroke(.quaternary, lineWidth: 0.5)
        }
        .alert("Rename Seat Preset", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $renameText)
            Button("Rename") {
                guard let id = renaming?.id else { return }
                let name = renameText
                edit("Rename Seat Preset") { try projects.renameSeatPreset(id: id, to: name) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog(
            "Delete this seat preset?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
            titleVisibility: .visible, presenting: deleting
        ) { preset in
            Button("Delete \"\(preset.name)\"", role: .destructive) {
                edit("Delete Seat Preset") { try projects.deleteSeatPreset(id: preset.id) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Its design stays in Generated Designs, and what plays now does not change.")
        }
        .onAppear { configureHistory() }
        .onChange(of: undoManager.map(ObjectIdentifier.init)) { _, _ in configureHistory() }
        .onDisappear { history.clear() }
    }

    private var nameField: some View {
        TextField("Seat preset name", text: $newName)
            .textFieldStyle(.roundedBorder)
            .onSubmit { save() }
            .disabled(busy)
    }

    private var saveButton: some View {
        Button("Save Weights as Preset") { save() }
            .buttonStyle(.glass)
            .disabled(busy || !canDesign || trimmedName.isEmpty)
            .fixedSize()
            .accessibilityIdentifier("roomCorrection.seatPresets.save")
    }

    private func row(_ preset: RoomCorrectionSeatPreset, reasons: [String]) -> some View {
        VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: DesignSpacing.m.pt) {
                    title(preset)
                    Spacer(minLength: DesignSpacing.m.pt)
                    actions(preset, outOfDate: !reasons.isEmpty)
                }
                VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
                    title(preset)
                    actions(preset, outOfDate: !reasons.isEmpty)
                }
            }
            if !reasons.isEmpty {
                Label("Needs a redesign. " + reasons.joined(separator: " "), systemImage: "exclamationmark.triangle.fill")
                    .font(DesignType.caption.font)
                    .foregroundStyle(StatusLevel.attention.color)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let note = projects.seatPresetTargetNote(preset) {
                caption(note)
            }
        }
    }

    private func title(_ preset: RoomCorrectionSeatPreset) -> some View {
        VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
            Text(preset.name).font(DesignType.label.font.weight(.semibold))
            caption(Self.seatSummary(preset, positions: projects.positions))
        }
    }

    @ViewBuilder
    private func actions(_ preset: RoomCorrectionSeatPreset, outOfDate: Bool) -> some View {
        let status = projects.seatPresetStatus(preset)
        HStack(spacing: DesignSpacing.m.pt) {
            if let text = Self.statusText(status) {
                Label(text, systemImage: status == .playing ? "speaker.wave.2.fill" : "speaker.slash")
                    .font(DesignType.caption.font.weight(.semibold))
                    .foregroundStyle((status == .playing ? StatusLevel.good : .off).color)
                    .fixedSize()
            }
            if outOfDate {
                Button("Redesign") {
                    run("Redesign Seat Preset", "Designing \"\(preset.name)\"") { _ = try await projects.redesignSeatPreset(id: preset.id) }
                }
                .disabled(busy || projects.target == nil)
                .fixedSize()
            } else if status != .playing {
                Button("Play") {
                    run("Play Seat Preset", "Checking \"\(preset.name)\"") { try await projects.useSeatPreset(id: preset.id) }
                }
                .buttonStyle(.glassProminent)
                .disabled(busy)
                .fixedSize()
                .accessibilityLabel("Play \(preset.name)")
            }
            Menu {
                Button("Update to the Current Weights and Settings") {
                    run("Update Seat Preset", "Designing \"\(preset.name)\"") {
                        try await projects.updateSeatPreset(id: preset.id, kind: kind, parameters: parameters)
                    }
                }
                .disabled(!canDesign)
                if !outOfDate {
                    Button("Redesign with the Current Target") {
                        run("Redesign Seat Preset", "Designing \"\(preset.name)\"") {
                            try await projects.redesignSeatPreset(id: preset.id)
                        }
                    }
                    .disabled(projects.target == nil)
                }
                Button("Rename...") { renameText = preset.name; renaming = preset }
                Divider()
                Button("Delete...", role: .destructive) { deleting = preset }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(busy)
            .accessibilityLabel("More for \(preset.name)")
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(DesignType.caption.font)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    static func statusText(_ status: RoomCorrectionSeatPresetStatus) -> String? {
        switch status {
        case .playing: return "Playing"
        case .installedOff: return "Chosen, correction off"
        case .playingEarlierDesign: return "Playing its earlier design"
        case .idle: return nil
        }
    }

    /// "Center 1 · Left 0.5", with the positions that take part; the names are the project's current ones.
    static func seatSummary(_ preset: RoomCorrectionSeatPreset, positions: [RoomCorrectionMeasurementPosition]) -> String {
        preset.seats.filter(\.contributes).map { seat in
            let name = positions.first { $0.id == seat.id }?.name ?? "Removed position"
            return "\(name) \(seat.weight.formatted(.number.precision(.fractionLength(0...2))))"
        }.joined(separator: " · ")
    }

    // MARK: Actions

    private func save() {
        guard !busy, canDesign, !trimmedName.isEmpty else { return }
        let name = trimmedName
        run("Save Seat Preset", "Designing \"\(name)\"") {
            try await projects.saveSeatPreset(name: name, kind: kind, parameters: parameters)
            newName = ""
        }
    }

    private func run(_ stepName: String, _ progress: String, _ work: @escaping @MainActor () async throws -> Void) {
        onError(nil)
        working = progress
        Task { @MainActor in
            defer { working = nil }
            let before = undoSide
            do { try await work() } catch { onError(error.localizedDescription) }
            record(before, stepName)
        }
    }

    private func edit(_ stepName: String, _ work: () throws -> Void) {
        onError(nil)
        let before = undoSide
        do { try work() } catch { onError(error.localizedDescription) }
        record(before, stepName)
    }

    // MARK: Undo

    private var undoSide: RoomCorrectionSeatPresetEditState? {
        FeatureFlags.isEnabledProcessWide(.signalPath) ? projects.seatPresetEditState : nil
    }

    private func record(_ before: RoomCorrectionSeatPresetEditState?, _ name: String) {
        guard let before, let after = undoSide, before.systemID == after.systemID, before.projectID == after.projectID,
              before.stamp == after.stamp else { return }
        let step = RoomCorrectionSeatPresetEditState.step(before: before, after: after)
        history.record(before: step.before, after: step.after, name: name)
    }

    private func configureHistory() {
        guard undoSide != nil else { return }
        history.configure(
            undoManager: undoManager,
            live: { projects.seatPresetEditState },
            apply: { try projects.applySeatPresetEditState($0) })
    }
}
