import SwiftUI

// E37 S3: the clock doctor card on the Routing editor (behind `e37.clock-sync`). It names the clock master, offers the
// recommended master, shows each satellite's lock state ("Locked to X: no resampling", lock time, the silent lock window,
// blocks without a host time) and, for a device that could follow the master's clock, the steps to set that up. It reads
// and advises; it can change the master choice (only while stopped) and, through the "Measure offset" sheet (E37 S4b),
// measure and store a device offset.

struct ProductionClockDoctorCard: View {
    var engine: AudioIOEngine
    @StateObject private var model = ClockDoctorModel()
    @State private var actionError: String?
    @Environment(\.deviceOffsetStore) private var storeOffsets
    @State private var sheetModel: ClockOffsetSheetModel?
    @State private var showSheet = false
    @State private var autoRechecking = false

    private func refresh() {
        let table = engine.outputDeviceProfileConfiguration?.deviceOffsets
        // Only a stored loopback needs the input list (to know the cabled interface is connected).
        let inputUIDs: Set<String> = table?.loopback == nil
            ? [] : Set(((try? CoreAudioInputDeviceCatalog().inputDevices()) ?? []).map(\.uid))
        model.update(
            reports: engine.clockDoctorReports(), devices: engine.outputDevices,
            masterUID: engine.clockMasterUID, recommended: engine.recommendedClockMasterUID(),
            offsets: table, showOffsets: true, inputUIDs: inputUIDs, measuring: autoRechecking || showSheet)
        runAutomaticRechecks()
    }

    /// A permanent (spare) loopback re-checks a stale offset by itself once the satellite is locked: inaudible, no prompt.
    private func runAutomaticRechecks() {
        guard !autoRechecking, let uid = model.recheckUIDs.first,
              let setup = engine.outputDeviceProfileConfiguration?.deviceOffsets?.loopback else { return }
        autoRechecking = true
        model.markRecheckAttempted(uid: uid)
        Task { @MainActor in
            defer { autoRechecking = false }
            do {
                _ = try await engine.measureDeviceOffsetOutcome(satelliteUID: uid, setup: setup, amplifierOffConfirmed: false)
                if let table = engine.outputDeviceProfileConfiguration?.deviceOffsets { storeOffsets?(table) }
                actionError = nil
            } catch {
                actionError = "Automatic offset re-check failed: " + ClockOffsetText.refusal(error)
            }
            refresh()
        }
    }

    private func openSheet(for uid: String) {
        sheetModel = engine.makeOffsetSheetModel(satelliteUID: uid, store: storeOffsets)
        showSheet = sheetModel != nil
    }

    private var recommendationNeedsChange: Bool {
        guard let recommended = model.recommendedMasterUID, let master = model.masterUID else { return false }
        return recommended != master
    }

    var body: some View {
        Group {
            if FeatureFlags().isEnabled(.clockSync), engine.recommendedClockMasterUID() != nil {
                GroupBox("Clock master and sync") {
                    VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
                        ForEach(model.rows) { row in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(row.isMaster ? "\(row.name) (master)" : row.name).font(DesignType.label.font)
                                Text(row.status).font(DesignType.caption.font).foregroundStyle(.secondary)
                                ForEach(row.notes, id: \.self) { note in
                                    Text(note).font(DesignType.caption.font).foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                if let line = row.offsetLine {
                                    Text(line).font(DesignType.caption.font)
                                        .foregroundStyle(row.offsetIsStale ? StatusLevel.problem.color : .secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                if !row.isMaster, row.offsetLine != nil {
                                    Button("Measure offset…") { openSheet(for: row.uid) }
                                        .disabled(!row.canMeasureOffset || autoRechecking)
                                }
                            }
                            .accessibilityElement(children: .combine)
                        }
                        if recommendationNeedsChange, let recommended = model.recommendedMasterUID {
                            let name = engine.outputDevices.first { $0.uid == recommended }?.name ?? recommended
                            ViewThatFits(in: .horizontal) {
                                HStack { recommendation(name: name, uid: recommended) }
                                VStack(alignment: .leading) { recommendation(name: name, uid: recommended) }
                            }
                        }
                        if let actionError {
                            Text(actionError).font(DesignType.caption.font).foregroundStyle(StatusLevel.problem.color)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .sheet(isPresented: $showSheet, onDismiss: { refresh() }) {
            if let sheetModel {
                ProductionClockOffsetSheet(model: sheetModel) { showSheet = false }
            }
        }
        .task {
            while !Task.isCancelled {
                if FeatureFlags().isEnabled(.clockSync) { refresh() }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    @ViewBuilder
    private func recommendation(name: String, uid: String) -> some View {
        Text("The device with the most main speaker drivers is \(name); it keeps the sharpest sound unresampled.")
            .font(DesignType.caption.font).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        Button("Use \(name) as master") {
            do {
                try engine.useAsClockMaster(uid: uid)
                actionError = nil
                refresh()
            } catch {
                actionError = "Stop playback first: the master can change only while stopped."
            }
        }
        .disabled(engine.lifecycleState != .idle)
    }
}
