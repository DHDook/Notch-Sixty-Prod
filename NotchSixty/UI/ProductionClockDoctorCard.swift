import SwiftUI

// E37 S3: the clock doctor card on the Routing editor (behind `e37.clock-sync`). It names the clock master, offers the
// recommended master, shows each satellite's lock state ("Locked to X: no resampling", lock time, the silent lock window,
// blocks without a host time) and, for a device that could follow the master's clock, the steps to set that up. It reads
// and advises; the only thing it can change is the master choice, and only while stopped.

struct ProductionClockDoctorCard: View {
    var engine: AudioIOEngine
    @StateObject private var model = ClockDoctorModel()
    @State private var actionError: String?

    private func refresh() {
        model.update(
            reports: engine.clockDoctorReports(), devices: engine.outputDevices,
            masterUID: engine.clockMasterUID, recommended: engine.recommendedClockMasterUID())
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
