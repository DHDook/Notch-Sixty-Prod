import SwiftUI

// E39 S6d (G44): what the user sees when a Playback System's saved crossover is not loaded, and the notice after an
// upgrade from a version that never saved it.

/// The Speakers page card shown while playback is refused: the reason and both ways out.
struct StoredCrossoverBlockCard: View {
    let engine: AudioIOEngine
    @ObservedObject var profiles: ProductProfileController
    @State private var confirmingRemoval = false
    @State private var confirmingParts = false
    @State private var actionError: String?

    var body: some View {
        if let block = profiles.storedCrossoverBlock {
            VStack(alignment: .leading, spacing: 10) {
                Label(block.missingParts.isEmpty ? "Crossover not loaded" : "Speaker setup not complete", systemImage: "exclamationmark.shield.fill").font(.headline)
                Text(actionError ?? block.localizedDescription)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .selectableText(actionError ?? block.localizedDescription)
                if !block.needsReview {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) { buttons(block) }
                        VStack(alignment: .leading, spacing: 8) { buttons(block) }
                    }
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.regularMaterial, in: .rect(cornerRadius: 22))
            .overlay {
                RoundedRectangle(cornerRadius: 22, style: .continuous).stroke(.orange.opacity(0.6), lineWidth: 1)
            }
            .accessibilityIdentifier("stored-crossover-block")
            .confirmationDialog("Remove the saved crossover?", isPresented: $confirmingRemoval) {
                Button("Remove Crossover", role: .destructive) { remove() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Every output will then play the full frequency range. Do this only if no tweeter or midrange is wired straight to an amplifier channel.")
            }
            .confirmationDialog("Play without these settings?", isPresented: $confirmingParts) {
                Button("Play Without Them", role: .destructive) {
                    actionError = nil
                    profiles.playWithoutMissingParts()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("These settings are not as the Playback System stores them: \(block.missingParts.joined(separator: ", ")). Check them and turn the volume down before you play.")
            }
        }
    }

    @ViewBuilder private func buttons(_ block: StoredCrossoverMissingError) -> some View {
        Button("Load System Again") { reload() }
            .buttonStyle(.glass)
            .accessibilityIdentifier("stored-crossover-reload")
        if block.missingParts.isEmpty {
            Button("Remove Crossover…") { confirmingRemoval = true }
                .buttonStyle(.glass)
                .accessibilityIdentifier("stored-crossover-remove")
        } else {
            Button("Play Without Them…") { confirmingParts = true }
                .buttonStyle(.glass)
                .accessibilityIdentifier("setup-parts-accept")
        }
    }

    private func reload() {
        // E36 G67: the stored system may be saved for another output.
        SilentOutputChange.run(
            to: profiles.outputASwitchWouldSelect(profiles.selectedSystemProfile?.state), engine: profiles.engine,
            change: { profiles.loadStoredCrossoverAgain() },
            finished: { result in
                switch result {
                case .success(let reason): actionError = reason
                case .failure(let error): actionError = error.localizedDescription
                }
            })
    }

    private func remove() {
        actionError = nil
        do { try profiles.removeStoredCrossover() } catch { actionError = error.localizedDescription }
    }
}

/// The window banner: the block on every page, or a notice with its own dismissal: saved data that was left out or came back
/// without its crossover (E39 S6f, G76 and G78), then the upgrade notice.
struct StoredCrossoverBanner: View {
    let engine: AudioIOEngine
    @ObservedObject var profiles: ProductProfileController

    var body: some View {
        if let block = profiles.storedCrossoverBlock {
            banner(block.localizedDescription) { EmptyView() }
        } else if let notice = profiles.storageNotice {
            banner(notice) {
                Button("Dismiss") { profiles.dismissStorageNotice() }
                    .controlSize(.small)
                    .accessibilityIdentifier("storage-notice-dismiss")
            }
        } else if let notice = profiles.lostCrossoverNotice() {
            banner(notice) {
                Button("Not Needed") { profiles.dismissLostCrossoverNotice() }
                    .controlSize(.small)
                    .accessibilityIdentifier("lost-crossover-dismiss")
            }
        }
    }

    private func banner(_ text: String, @ViewBuilder action: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Label(text, systemImage: "exclamationmark.shield.fill")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            action()
        }
        .padding(10)
        .background(Color.orange.opacity(0.25))
        .accessibilityIdentifier("stored-crossover-banner")
    }
}
