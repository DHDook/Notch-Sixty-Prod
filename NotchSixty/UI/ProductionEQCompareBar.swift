import SwiftUI

/// E27 S3b: the Equalizer page's A/B slots and the Listen audition control.
struct ProductionEQCompareBar: View {
    @ObservedObject var comparison: EQComparisonController
    @ObservedObject var audition: EQAuditionController
    let history: EQEditHistory
    let selectedBand: EQBand?
    /// E38 S24 (G90): runs an action that designs the EQ FIR off the main actor before it applies.
    let performAsync: (@escaping @MainActor () async throws -> Void) -> Void

    var body: some View {
        HStack(spacing: DesignSpacing.m.pt) {
            Text("COMPARE").font(DesignType.caption.font.bold()).tracking(1.2).foregroundStyle(.secondary)

            Picker("EQ slot", selection: Binding(
                get: { comparison.activeSlot },
                set: { slot in performAsync { try await comparison.selectOffMain(slot, history: history) } }
            )) {
                ForEach(EQComparisonSlot.allCases) { slot in Text(slot.displayName).tag(slot) }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()
            .disabled(comparison.isSwitching)
            .help("Switch between two EQ settings. B starts as a copy of A and is not saved with the profile.")

            Button("Toggle") { performAsync { try await comparison.toggleOffMain(history: history) } }
                .keyboardShortcut("b", modifiers: [.command, .option])
                .disabled(comparison.isSwitching)
                .help("Switch to the other slot")

            Menu("Copy") {
                Button("Copy A to B") { performAsync { try await comparison.copyOffMain(from: .a) } }
                Button("Copy B to A") { performAsync { try await comparison.copyOffMain(from: .b) } }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(!comparison.isComparing || comparison.isSwitching)

            Button("Keep A") { performAsync { try await comparison.keepOffMain(.a, history: history) } }
                .disabled(!comparison.isComparing || comparison.isSwitching)
            Button("Keep B") { performAsync { try await comparison.keepOffMain(.b, history: history) } }
                .disabled(!comparison.isComparing || comparison.isSwitching)

            Toggle("Match loudness", isOn: Binding(
                get: { comparison.loudnessMatchEnabled },
                set: { comparison.setLoudnessMatch($0) }
            ))
            .toggleStyle(.checkbox)
            .disabled(!comparison.isComparing)
            .help("Trims the louder slot by the K-weighted pink-noise power difference")

            if comparison.matchTrimDB < -0.05 {
                Text(DesignFormat.db(comparison.matchTrimDB))
                    .font(DesignType.caption.font.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            listenButton
        }
        .padding(.horizontal, DesignSpacing.m.pt)
        .padding(.vertical, DesignSpacing.s.pt)
        .designSurface(.medium)
    }

    /// Press and hold to hear only the selected band's region; release ends it.
    private var listenButton: some View {
        Label(audition.active == nil ? "Listen" : "Listening", systemImage: "ear")
            .font(.body)
            .padding(.horizontal, DesignSpacing.m.pt)
            .padding(.vertical, DesignSpacing.xs.pt)
            .background(audition.active == nil ? Color.secondary.opacity(0.15) : Color.accentColor.opacity(0.35), in: Capsule())
            .opacity(selectedBand == nil ? 0.4 : 1)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard let band = selectedBand, audition.active == nil else { return }
                        audition.start(band: band)
                    }
                    .onEnded { _ in audition.stop() }
            )
            .help("Hold to hear only the region around the selected band (ends on release, after 30 s, or when you leave the page)")
    }
}
