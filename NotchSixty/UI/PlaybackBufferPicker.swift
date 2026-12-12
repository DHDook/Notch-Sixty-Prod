import SwiftUI

private struct ApplicationPreferencesKey: EnvironmentKey {
    static let defaultValue: ApplicationPreferences? = nil
}

extension EnvironmentValues {
    /// E38: the app's preferences, injected at the window root so Dashboard controls bind the same settings as Settings.
    var applicationPreferences: ApplicationPreferences? {
        get { self[ApplicationPreferencesKey.self] }
        set { self[ApplicationPreferencesKey.self] = newValue }
    }
}

/// E38: the Dashboard Audio Path row's output buffer size picker. It binds `ApplicationPreferences.outputBuffer`, the same
/// setting as the Settings card (`OutputBufferSettingsCard`), which applies it to the engine. Sizes and the Auto rule come
/// from `OutputBufferPolicy`; the tooltip reuses its millisecond helper.
struct PlaybackBufferPicker: View {
    @ObservedObject var preferences: ApplicationPreferences
    let engine: AudioIOEngine
    @State private var state: OutputBufferSettingsState?

    var body: some View {
        Picker("Buffer", selection: $preferences.outputBuffer) {
            Text(autoLabel).tag(OutputBufferPreference.auto)
            if let state {
                ForEach(state.choices, id: \.self) { Text("\($0)").tag(OutputBufferPreference.fixed($0)) }
            } else if case let .fixed(frames) = preferences.outputBuffer {
                Text("\(frames)").tag(OutputBufferPreference.fixed(frames))
            }
        }
        .labelsHidden()
        .fixedSize()
        .disabled(engine.selectedOutputDevice == nil)
        .help(helpText)
        .accessibilityLabel("Output buffer size")
        .accessibilityIdentifier("dashboard.outputBuffer")
        .task { refresh() }
        .onChange(of: engine.lifecycleState) { _, _ in refresh() }
        .onChange(of: engine.outputBufferAppliedFrames) { _, _ in refresh() }
        .onChange(of: engine.lowLatencyOutputProfileActive) { _, _ in refresh() }
        .onChange(of: preferences.outputBuffer) { _, _ in refresh() }
        .onChange(of: engine.selectedOutputDevice?.deviceID) { _, _ in refresh() }
    }

    var autoLabel: String {
        guard let frames = state?.currentFrames else { return "Auto" }
        return "Auto (\(frames))"
    }

    private var helpText: String {
        let base = "Output buffer size in frames. Auto keeps it near 10.7 ms. Changing it restarts audio briefly."
        guard let state, let frames = state.currentFrames else { return base }
        let ms = OutputBufferPolicy.milliseconds(frames: frames, sampleRate: state.sampleRate)
        return base + String(format: " Now %u frames, %.1f ms.", frames, ms)
    }

    private func refresh() { state = engine.outputBufferSettingsState() }
}
