import SwiftUI

/// E23 S7c (design note 7; behind `e23.overload-step-down`): the Transport card for the overload step-down. It shows the
/// load, the engine's late blocks and Core Audio's overload notices, what was paused and why, and Restore all. Control plane
/// only; nothing here reads the audio thread.
enum OverloadCardText {
    static func load(_ status: OverloadStepDownStatus) -> String {
        String(format: "%.0f%% (peak %.0f%%)", Double(status.meanLoad) * 100, Double(status.peakLoad) * 100)
    }

    /// What the card says about the state: what is paused and why, or that nothing is.
    static func summary(_ status: OverloadStepDownStatus) -> String {
        if let notice = status.notice { return notice }
        if status.held {
            return "A measurement or test signal is running, so nothing is paused. Late blocks are still counted."
        }
        return "Nothing is paused. If the Mac cannot keep up, optional processing is paused in a fixed order: analysis and meters, then Denoiser and Multiband, then De-esser, Stereo image, Crosstalk and Crossfeed."
    }

    static let restoreNote = "Restore all brings every paused stage back at once. Nothing returns on its own, and a stopped treatment stays stopped until you arm it again."
}

struct ProductionOverloadCard: View {
    @ObservedObject var coordinator: OverloadStepDownCoordinator

    var body: some View {
        let status = coordinator.status
        VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
            HStack(alignment: .firstTextBaseline) {
                Text("Processing load").font(DesignType.sectionTitle.font)
                Spacer()
                Button("Restore all") { coordinator.restoreAll() }
                    .disabled(!status.isSteppedDown)
                    .accessibilityIdentifier("meters.overload.restoreAll")
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: DesignSpacing.m.pt)], spacing: DesignSpacing.m.pt) {
                tile("Load", OverloadCardText.load(status), id: "meters.overload.load")
                tile("Late blocks", "\(status.lateBlocks)", id: "meters.overload.late")
                tile("Core Audio overloads", "\(status.coreAudioOverloads)", id: "meters.overload.coreAudio")
                tile("Paused", status.pausedNames.isEmpty ? "None" : "\(status.pausedNames.count)", id: "meters.overload.paused")
            }
            Text(OverloadCardText.summary(status))
                .font(DesignType.label.font)
                .foregroundStyle(status.isSteppedDown || status.exhausted ? StatusLevel.attention.color : Color.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("meters.overload.summary")
            Text(OverloadCardText.restoreNote).font(DesignType.caption.font).foregroundStyle(.secondary)
        }
        .padding(DesignSpacing.l.pt)
        .designSurface(.large)
    }

    private func tile(_ title: String, _ value: String, id: String) -> some View {
        VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
            Text(title).font(DesignType.caption.font).foregroundStyle(.secondary)
            Text(value).font(.system(.title3, design: .monospaced).weight(.semibold)).monospacedDigit()
                .accessibilityIdentifier(id)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
