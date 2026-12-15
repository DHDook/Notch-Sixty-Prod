import SwiftUI

/// E31 S6 (design note 7): the Snapshots list on the Signal path page. Behind `e31.signal-path`.
@MainActor
final class SignalPathSnapshotsModel: ObservableObject {
    let service: ConfigurationSnapshotService
    @Published var newName = ""
    @Published var message: String?
    @Published var renaming: UUID?
    @Published var renameText = ""
    @Published var confirmRestore: UUID?

    init(service: ConfigurationSnapshotService) { self.service = service }

    func save() {
        let saved = service.save(named: newName)
        newName = ""
        message = "Saved \(saved.name)."
    }

    /// The restore, with every refusal named. Nothing changes when it is refused.
    func restore(_ id: UUID) {
        Task { await restoreOffMain(id) }  // E38 S29 (G124): the EQ FIR designs off the main actor
    }

    func restoreOffMain(_ id: UUID) async {
        let name = service.store.snapshot(id)?.name ?? "snapshot"
        do {
            let before = try await service.restoreOffMain(id)
            message = "Restored \(name). \(before.name) was saved so you can go back."
        } catch is CancellationError {
            return  // a newer restore or system switch took over
        } catch let refused as ConfigurationSnapshotRestoreRefused {
            message = "Not restored. " + (refused.errorDescription ?? "")
        } catch {
            message = "Not restored: \(error.localizedDescription)"
        }
    }

    func commitRename() {
        if let renaming { service.rename(renaming, to: renameText) }
        renaming = nil
    }
}

struct SignalPathSnapshotsCard: View {
    @StateObject private var model: SignalPathSnapshotsModel
    @ObservedObject private var store: ConfigurationSnapshotStore

    init(service: ConfigurationSnapshotService) {
        _model = StateObject(wrappedValue: SignalPathSnapshotsModel(service: service))
        _store = ObservedObject(wrappedValue: service.store)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
            Text("Snapshots").font(.headline)
            Text("A snapshot keeps the current sound and speaker setup. Restoring one saves the current setup first, so you can go back.")
                .font(.caption).foregroundStyle(.secondary)
            ViewThatFits(in: .horizontal) {
                HStack { nameField; saveButton }
                VStack(alignment: .leading) { nameField; saveButton }
            }
            if let message = model.message {
                Text(message).font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("signalpath.snapshots.message")
            }
            ForEach(store.snapshots) { snapshot in row(snapshot) }
        }
        .accessibilityIdentifier("signalpath.snapshots")
    }

    private var nameField: some View {
        TextField("Snapshot name", text: $model.newName).frame(maxWidth: 280)
            .accessibilityIdentifier("signalpath.snapshots.name")
    }

    private var saveButton: some View {
        Button("Save snapshot") { model.save() }.accessibilityIdentifier("signalpath.snapshots.save")
    }

    @ViewBuilder private func row(_ snapshot: ConfigurationSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if model.renaming == snapshot.id {
                HStack {
                    TextField("Name", text: $model.renameText).frame(maxWidth: 280)
                    Button("Done") { model.commitRename() }
                }
            } else {
                Text(snapshot.name).font(.body)
                Text(snapshot.createdAt.formatted(date: .abbreviated, time: .shortened) + (snapshot.automatic ? " · automatic" : ""))
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button("Restore") { model.confirmRestore = snapshot.id }
                Button("Rename") { model.renaming = snapshot.id; model.renameText = snapshot.name }
                Button("Delete", role: .destructive) { model.service.delete(snapshot.id) }
            }
            .controlSize(.small)
        }
        .accessibilityElement(children: .contain)
        .confirmationDialog(
            "Restore \(snapshot.name)?",
            isPresented: Binding(
                get: { model.confirmRestore == snapshot.id }, set: { if !$0 { model.confirmRestore = nil } })
        ) {
            Button("Restore") { model.restore(snapshot.id) }
        } message: {
            Text("This changes the sound and speaker setup. The current setup is saved first.")
        }
    }
}
