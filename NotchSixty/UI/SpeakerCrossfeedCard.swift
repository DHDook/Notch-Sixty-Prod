import SwiftUI

/// E23 S9 part 3 (G104, owner ruling 4 Dec 2026): the Speakers-page control for speaker crossfeed. Listening symmetry
/// was retired; crossfeed stays and gets this small card: on/off and an amount over
/// `PlaybackControlConfiguration.speakerCrossfeedRange`. Both go through the engine setters, which republish the stereo
/// graph (its CROSSFEED stage) when a session runs and are saved with the System profile.
struct SpeakerCrossfeedCard: View {
    var engine: AudioIOEngine
    @State private var error: String?

    private var configuration: PlaybackControlConfiguration { engine.playbackControlConfiguration }

    /// Sets crossfeed on or off. Returns the error text, or nil.
    @MainActor
    static func setEnabled(_ enabled: Bool, on engine: AudioIOEngine) -> String? {
        do { try engine.setSpeakerCrossfeedEnabled(enabled); return nil } catch { return error.localizedDescription }
    }

    /// Sets the amount (clamped into the range the engine accepts). Returns the error text, or nil.
    @MainActor
    static func setAmount(_ amount: Double, on engine: AudioIOEngine) -> String? {
        let range = PlaybackControlConfiguration.speakerCrossfeedRange
        let clamped = min(max(amount.isFinite ? amount : range.lowerBound, range.lowerBound), range.upperBound)
        do { try engine.setSpeakerCrossfeedAmount(clamped); return nil } catch { return error.localizedDescription }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Speaker Crossfeed").font(.headline)
                    Text("Blends a little of each channel into the other speaker to narrow a very wide stereo image.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Toggle("Speaker crossfeed", isOn: Binding(
                    get: { configuration.speakerCrossfeedEnabled },
                    set: { error = Self.setEnabled($0, on: engine) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .accessibilityIdentifier("speaker-crossfeed-toggle")
            }
            ViewThatFits(in: .horizontal) {
                amountRow(sliderWidth: 300)
                amountRow(sliderWidth: 180)
            }
            .disabled(!configuration.speakerCrossfeedEnabled)
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: .rect(cornerRadius: 22))
        .overlay {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .stroke(.quaternary, lineWidth: 0.5)
        }
    }

    private func amountRow(sliderWidth: CGFloat) -> some View {
        HStack(spacing: 12) {
            Text("Amount")
            Slider(value: Binding(
                get: { configuration.speakerCrossfeedAmount },
                set: { error = Self.setAmount($0, on: engine) }
            ), in: PlaybackControlConfiguration.speakerCrossfeedRange, step: 0.01)
            .designSlider("Speaker crossfeed amount", value: configuration.speakerCrossfeedAmount, unit: .percent)
            .frame(width: sliderWidth)
            .accessibilityIdentifier("speaker-crossfeed-amount")
            Text("\(configuration.speakerCrossfeedAmount * 100, specifier: "%.0f") %")
                .monospacedDigit()
                .frame(width: 52, alignment: .trailing)
        }
    }
}
