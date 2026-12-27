import SwiftUI

// E38 S25: how the guided setup is launched, from the Dashboard banner, the Speakers page and the File menu.

/// One request to show the guided setup. The sheet is built from this value alone: separate `@State` preset and entry
/// were read stale by the sheet's content, so the first "Simple setup" opened the full one.
struct SystemSetupRequest: Identifiable, Equatable {
    let id = UUID()
    let preset: SystemSetupPreset
    var entry = SystemSetupEntry.fresh
}

/// Simple setup and Full setup stay reachable from the Speakers page after the Dashboard banner is gone.
struct SystemSetupLaunchRow: View {
    let actions: SystemSetupLaunchActions

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row(showsExplanation: true)
            row(showsExplanation: false)
        }
        .padding(.horizontal, DesignSpacing.m.pt)
        .padding(.vertical, DesignSpacing.s.pt)
        .frame(maxWidth: .infinity, alignment: .leading)
        .designSurface(.large)
    }

    private func row(showsExplanation: Bool) -> some View {
        HStack(spacing: DesignSpacing.m.pt) {
            Label("Set up my system", systemImage: "wand.and.stars").font(DesignType.sectionTitle.font).fixedSize()
            if showsExplanation {
                Text("Simple setup needs no microphone. Full setup measures your room.")
                    .font(DesignType.label.font).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: DesignSpacing.m.pt)
            ForEach(actions.items.indices, id: \.self) { index in
                Button(actions.items[index].title, action: actions.items[index].action)
                    .help(actions.items[index].help).fixedSize()
            }
        }
    }
}
