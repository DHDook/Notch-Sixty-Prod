import SwiftUI

// E37 S3: the clock doctor card on the Routing editor (behind `e37.clock-sync`). It names the clock master, offers the
// recommended master, shows each satellite's lock state ("Locked to X: no resampling", lock time, the silent lock window,
// blocks without a host time) and, for a device that could follow the master's clock, the steps to set that up. It reads
// and advises; it can change the master choice (only while stopped) and, through the "Measure offset" sheet (E37 S4b),
// measure and store a device offset.

struct ProductionClockDoctorCard: View {
    var engine: AudioIOEngine
    /// E39 S6h: a group's leader is part of its setup, so the change goes through the profile controller.
    var profiles: ProductProfileController?
    /// E37 S5: the drift meter shared with the drift card (one poller). The doctor configures and polls it with the clock
    /// master as the reference, and reads each satellite's drift from it.
    var meter: ClockDriftMeter?
    /// Where the satellite reports come from: the engine's running session; a test (E37 G29) passes a fake report.
    var reportSource: (() -> [SatelliteReport])?
    @StateObject private var model: ClockDoctorModel
    @State private var actionError: String?
    @Environment(\.deviceOffsetStore) private var storeOffsets
    @State private var sheetModel: ClockOffsetSheetModel?
    @State private var showSheet = false
    @State private var autoRechecking = false
    @Environment(\.openSignalPath) private var openSignalPath

    init(
        engine: AudioIOEngine, profiles: ProductProfileController? = nil, meter: ClockDriftMeter? = nil, model: ClockDoctorModel? = nil,
        reportSource: (() -> [SatelliteReport])? = nil
    ) {
        self.engine = engine
        self.profiles = profiles
        self.meter = meter
        self.reportSource = reportSource
        _model = StateObject(wrappedValue: model ?? ClockDoctorModel())
    }

    private func reports() -> [SatelliteReport] { reportSource?() ?? engine.clockDoctorReports() }

    private func refresh() {
        let table = engine.storedDeviceOffsets
        // Only a stored loopback needs the input list (to know the cabled interface is connected).
        let inputUIDs: Set<String> = table?.loopback == nil
            ? [] : Set(((try? CoreAudioInputDeviceCatalog().inputDevices()) ?? []).map(\.uid))
        var drift: [String: ClockDriftRow.State] = [:]
        if let meter, let masterUID = engine.clockMasterUID {
            let used = ([masterUID] + reports().map(\.uid))
            let targets = ClockDriftTargets.resolve(
                outputDevices: engine.outputDevices, usedUIDs: used, referenceUID: masterUID, selectedUID: masterUID)
            meter.configure(devices: targets.devices, referenceUID: targets.referenceUID)
            meter.poll()
            drift = Dictionary(meter.rows.map { ($0.uid, $0.state) }, uniquingKeysWith: { first, _ in first })
        }
        model.update(
            reports: reports(), devices: engine.outputDevices,
            masterUID: engine.clockMasterUID, recommended: engine.recommendedClockMasterUID(),
            offsets: table, showOffsets: true, inputUIDs: inputUIDs, measuring: autoRechecking || showSheet,
            drift: drift, crossovers: ClockHealth.crossovers(routing: engine.speakerRoutingConfiguration))
        runAutomaticRechecks()
    }

    /// A permanent (spare) loopback re-checks a stale offset by itself once the satellite is locked: inaudible, no prompt.
    private func runAutomaticRechecks() {
        guard !autoRechecking, let uid = model.recheckUIDs.first,
              let setup = engine.storedDeviceOffsets?.loopback else { return }
        autoRechecking = true
        model.markRecheckAttempted(uid: uid)
        Task { @MainActor in
            defer { autoRechecking = false }
            do {
                _ = try await engine.measureDeviceOffsetOutcome(satelliteUID: uid, setup: setup, amplifierOffConfirmed: false)
                if let table = engine.storedDeviceOffsets { storeOffsets?(table) }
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
                            ClockDoctorRowView(row: row, measuring: autoRechecking) { openSheet(for: row.uid) }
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
                        if let openSignalPath {
                            Button("Show the whole signal path…") { openSignalPath() }
                                .buttonStyle(.link).accessibilityIdentifier("clockdoctor.signalpath")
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

    /// Set while the output is a group: its leader may change while it plays.
    private var groupProfiles: ProductProfileController? { engine.activeOutputGroup == nil ? nil : profiles }

    /// The button without a group: with the Mac kept silent the Mac's output moves behind the holding tap (E36 G67).
    @discardableResult
    static func useAsMaster(
        _ uid: String, engine: AudioIOEngine, finished: @escaping (Result<Void, Error>) -> Void
    ) -> Task<Void, Never>? {
        SilentOutputChange.run(
            to: uid, engine: engine, change: { try engine.useAsClockMaster(uid: uid) }, finished: finished)
    }

    /// The button with a group: the new leader is the output, so it is protected the same way (E36 G71).
    @discardableResult
    static func useAsGroupLeader(
        _ uid: String, profiles: ProductProfileController, engine: AudioIOEngine,
        finished: @escaping (Result<Void, Error>) -> Void
    ) -> Task<Void, Never>? {
        SilentOutputChange.run(
            to: uid, engine: engine, change: { try profiles.makeGroupLeader(uid) }, finished: finished)
    }

    @ViewBuilder
    private func recommendation(name: String, uid: String) -> some View {
        Text("The device with the most main speaker drivers is \(name); it keeps the sharpest sound unresampled.")
            .font(DesignType.caption.font).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        Button("Use \(name) as master") {
            if let groupProfiles {
                Self.useAsGroupLeader(uid, profiles: groupProfiles, engine: engine) { result in
                    switch result {
                    case .success:
                        actionError = nil
                        refresh()
                    case .failure(let error): actionError = error.localizedDescription
                    }
                }
                return
            }
            Self.useAsMaster(uid, engine: engine) { result in
                switch result {
                case .success:
                    actionError = nil
                    refresh()
                case .failure(let refused as SilentOutputChangeRefused):
                    actionError = refused.localizedDescription
                case .failure:
                    actionError = "Stop playback first: the master can change only while stopped."
                }
            }
        }
        .disabled(engine.lifecycleState != .idle && groupProfiles == nil)
    }
}

/// One device's block on the clock doctor card. Every line wraps (`fixedSize` vertical), so a long device name or note never
/// widens the page (AGENTS.md section 13).
struct ClockDoctorRowView: View {
    let row: ClockDoctorRow
    var measuring = false
    var onMeasure: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(row.isMaster ? "\(row.name) (master)" : row.name).font(DesignType.label.font)
                .fixedSize(horizontal: false, vertical: true)
            Text(row.status).font(DesignType.caption.font).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let alarm = row.alarm {
                Label(alarm, systemImage: "exclamationmark.triangle.fill")
                    .font(DesignType.caption.font).foregroundStyle(StatusLevel.problem.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let line = row.driftLine { caption(line) }
            ForEach(row.phaseLines, id: \.self) { caption($0) }
            ForEach(row.notes, id: \.self) { caption($0) }
            if let line = row.aggregateLine { caption(line, problem: row.offsetIsStale) }
            if let line = row.offsetLine { caption(line, problem: row.offsetIsStale) }
            if !row.isMaster, row.offsetLine != nil {
                Button("Measure offset…", action: onMeasure).disabled(!row.canMeasureOffset || measuring)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func caption(_ text: String, problem: Bool = false) -> some View {
        Text(text).font(DesignType.caption.font)
            .foregroundStyle(problem ? StatusLevel.problem.color : .secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
