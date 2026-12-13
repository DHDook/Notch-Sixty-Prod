import SwiftUI
import UniformTypeIdentifiers

// E12 S29: split out of ProductionSystemSetupFlowView.swift with no change in behaviour.

// MARK: - Entry cards (design note 10)

/// The "Set up my system" card shown on the Dashboard and System Overview. Hidden with the flag
/// off; shows a pointer to Headphones for headphone outputs.
struct SystemSetupEntryCard: View {
    let availability: SystemSetupEntryPolicy.Availability
    let start: () -> Void
    /// E38 S22: set when `e12.setup-flow` is on; adds the Simple setup (no microphone, no measurement) beside the full flow.
    var startSimple: (() -> Void)?
    let openHeadphones: () -> Void
    /// E38 S25: hides the banner for this system; nil shows no dismiss button.
    var dismiss: (() -> Void)?
    /// E12 S31: the shortcuts a set-up system gets (Measure again, Change the sound, Change speakers).
    var startEntry: ((SystemSetupEntry) -> Void)?

    private func offerRow(showsExplanation: Bool) -> some View {
        HStack(spacing: DesignSpacing.m.pt) {
            Label("Set up my system", systemImage: "wand.and.stars").font(DesignType.sectionTitle.font).fixedSize()
            if showsExplanation {
                Text("Simple setup needs no microphone. Full setup measures your room in one guided flow.")
                    .font(DesignType.label.font).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: DesignSpacing.m.pt)
            if let startSimple {
                Button("Simple setup", action: startSimple)
                    .help("A few minutes, no microphone and no measuring: output, speakers, crossover and levels by ear. You can measure your room afterwards.")
                Button("Full setup", action: start)
            } else {
                Button("Start", action: start)
            }
            if let dismiss {
                Button(action: dismiss) { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .help("Hide this banner. Simple setup and Full setup stay available on the Speakers page.")
                    .accessibilityLabel("Dismiss")
            }
        }
    }

    private func setUpRow(_ start: @escaping (SystemSetupEntry) -> Void, showsExplanation: Bool) -> some View {
        HStack(spacing: DesignSpacing.m.pt) {
            Label("Your system is set up", systemImage: "checkmark.seal").font(DesignType.sectionTitle.font).fixedSize()
            if showsExplanation {
                Text("Change one thing without starting over.")
                    .font(DesignType.label.font).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: DesignSpacing.m.pt)
            ForEach([SystemSetupEntry.measureAgain, .changeSound, .changeSpeakers], id: \.self) { entry in
                Button(entry.title) { start(entry) }.help(entry.explanation).fixedSize()
            }
        }
    }

    var body: some View {
        switch availability {
        case .hidden:
            EmptyView()
        case .headphonesPointer:
            GroupBox {
                HStack {
                    Label("This output looks like headphones. Headphone correction lives in Headphones.",
                          systemImage: "headphones")
                    Spacer()
                    Button("Open Headphones", action: openHeadphones)
                }.padding(DesignSpacing.xs.pt)
            }
        case .setUp:
            if let startEntry {
                ViewThatFits(in: .horizontal) {
                    setUpRow(startEntry, showsExplanation: true)
                    setUpRow(startEntry, showsExplanation: false)
                }
                .padding(.horizontal, DesignSpacing.m.pt)
                .padding(.vertical, DesignSpacing.s.pt)
                .frame(maxWidth: .infinity, alignment: .leading)
                .designSurface(.large)
            }
        case .offer:
            // One line when there is room (the explanation drops first), so the card costs about 40 pt of page height.
            ViewThatFits(in: .horizontal) {
                offerRow(showsExplanation: true)
                offerRow(showsExplanation: false)
            }
            .padding(.horizontal, DesignSpacing.m.pt)
            .padding(.vertical, DesignSpacing.s.pt)
            .frame(maxWidth: .infinity, alignment: .leading)
            .designSurface(.large)
        }
    }
}
