import SwiftUI

/// E38 I13: Settings card for the output buffer size. A bigger buffer is safer at high sample rates; a smaller one
/// adds less delay. Auto keeps the buffer near 10.7 ms at every rate.
struct OutputBufferSettingsCard: View {
    @ObservedObject var preferences: ApplicationPreferences
    let engine: AudioIOEngine
    @State private var state: OutputBufferSettingsState?

    var body: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
            Label("Output Buffer", systemImage: "waveform.badge.magnifyingglass")
                .font(DesignType.sectionTitle.font)
            Picker("Buffer size", selection: $preferences.outputBuffer) {
                Text(autoLabel).tag(OutputBufferPreference.auto)
                if let state {
                    ForEach(state.choices, id: \.self) { frames in
                        Text(OutputBufferPolicy.label(frames: frames, sampleRate: state.sampleRate))
                            .tag(OutputBufferPreference.fixed(frames))
                    }
                } else if case let .fixed(frames) = preferences.outputBuffer {
                    Text("\(frames) frames").tag(OutputBufferPreference.fixed(frames))
                }
            }
            .accessibilityIdentifier("settings.outputBufferSize")
            Text("Auto keeps the buffer at about 10.7 ms at every sample rate. A larger buffer is safer with heavy "
                 + "processing at high rates; a smaller one adds less delay. Changing it restarts audio briefly.")
                .font(DesignType.caption.font)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let state, let current = state.currentFrames {
                LabeledContent("Buffer in use") {
                    Text(OutputBufferPolicy.label(frames: current, sampleRate: state.sampleRate))
                        .monospacedDigit().foregroundStyle(.secondary)
                }
            }
            if let note = state?.note {
                Text(note)
                    .font(DesignType.caption.font)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("settings.outputBufferNote")
            }
        }
        .padding(DesignSpacing.l.pt)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: DesignRadius.large.pt))
        .task { refresh() }
        .onChange(of: engine.lifecycleState) { _, _ in refresh() }
        .onChange(of: engine.outputBufferAppliedFrames) { _, _ in refresh() }
        .onChange(of: engine.lowLatencyOutputProfileActive) { _, _ in refresh() }
        .onChange(of: preferences.outputBuffer) { _, _ in refresh() }
    }

    private var autoLabel: String {
        guard let state else { return "Auto" }
        return "Auto · " + OutputBufferPolicy.label(frames: state.autoFrames, sampleRate: state.sampleRate)
    }

    private func refresh() {
        state = engine.outputBufferSettingsState()
    }
}
