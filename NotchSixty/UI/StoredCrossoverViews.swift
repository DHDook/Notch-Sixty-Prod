import SwiftUI

// E39 S6d (G44): what the user sees when a Playback System's saved crossover is not loaded, and the notice after an
// upgrade from a version that never saved it.

/// The Speakers page card shown while playback is refused: the reason and both ways out.
struct StoredCrossoverBlockCard: View {
    let engine: AudioIOEngine
    @ObservedObject var profiles: ProductProfileController
    @State private var confirmingRemoval = false
    @State private var actionError: String?

    var body: some View {
        if let block = profiles.storedCrossoverBlock {
            VStack(alignment: .leading, spacing: 10) {
                Label("Crossover not loaded", systemImage: "exclamationmark.shield.fill").font(.headline)
                Text(actionError ?? block.localizedDescription)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                if !block.needsReview {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) { buttons }
                        VStack(alignment: .leading, spacing: 8) { buttons }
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
        }
    }

    @ViewBuilder private var buttons: some View {
        Button("Load System Again") { reload() }
            .buttonStyle(.glass)
            .accessibilityIdentifier("stored-crossover-reload")
        Button("Remove Crossover…") { confirmingRemoval = true }
            .buttonStyle(.glass)
            .accessibilityIdentifier("stored-crossover-remove")
    }

    private func reload() {
        actionError = profiles.loadStoredCrossoverAgain()
    }

    private func remove() {
        actionError = nil
        do { try profiles.removeStoredCrossover() } catch { actionError = error.localizedDescription }
    }
}

/// The window banner: the block on every page, or the upgrade notice with its own dismissal.
struct StoredCrossoverBanner: View {
    let engine: AudioIOEngine
    @ObservedObject var profiles: ProductProfileController

    var body: some View {
        if let block = profiles.storedCrossoverBlock {
            banner(block.localizedDescription) { EmptyView() }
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
