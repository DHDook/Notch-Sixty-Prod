import SwiftUI

/// E14 S3 (`e14.upmixer`): the Playback > Upmixer page. On/off, a strength slider with typed entry, a status line read from
/// the stage's readback, and the layout's speakers drawn with the ones that receive the centre and the ambience. It sits
/// on the shared page container (AGENTS.md section 13). Control path: the switch and the slider call
/// `AudioIOEngine.setUpmixEnabled` and `setUpmixStrength`, which republish the live graph (`UnifiedGraphUpmix.plan` adds or
/// removes the UPMIX stage; strength is a live parameter) and are saved with the System profile.
struct ProductionUpmixerView: View {
    @StateObject private var controller: UpmixController
    @ObservedObject var profiles: ProductProfileController

    init(engine: AudioIOEngine, profiles: ProductProfileController) {
        _controller = StateObject(wrappedValue: UpmixController(engine: engine, profiles: profiles))
        self.profiles = profiles
    }

    var body: some View {
        ProductionPageContainer {
            VStack(alignment: .leading, spacing: DesignSpacing.xl.pt) {
                Text("Spread a stereo source over every speaker you have.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                UpmixerCard(controller: controller)
                UpmixSpeakerPlanCard(controller: controller)
            }
        }
    }
}

struct UpmixerCard: View {
    @ObservedObject var controller: UpmixController
    @State private var draft: Double?
    @State private var typed = ""
    @FocusState private var typing: Bool

    private var shown: Double { draft ?? controller.strength }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Upmixer").font(.headline)
                    Text(UpmixController.explanation)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Toggle("Upmixer", isOn: Binding(get: { controller.enabled }, set: { controller.setEnabled($0) }))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .disabled(!controller.canEdit)
                    .accessibilityIdentifier("upmixer-toggle")
                    .accessibilityLabel("Upmixer")
                    .accessibilityValue(controller.enabled ? "On" : "Off")
            }
            ViewThatFits(in: .horizontal) {
                strengthRow(sliderWidth: 320)
                strengthRow(sliderWidth: 180)
            }
            .disabled(!controller.canEdit || !controller.enabled)
            // Re-read the readback twice a second while the page shows.
            TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                let status = controller.status
                Label(status.text, systemImage: status.symbol)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("upmixer-status")
            }
            if let error = controller.lastError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: .rect(cornerRadius: 22))
        .overlay { RoundedRectangle(cornerRadius: 22, style: .continuous).stroke(.quaternary, lineWidth: 0.5) }
        .onAppear { typed = Self.percentText(controller.strength) }
    }

    static func percentText(_ strength: Double) -> String { String(format: "%.0f", strength * 100) }

    /// Typed percent to a strength; nil for text that is not a number.
    static func strength(fromPercentText text: String) -> Double? {
        guard let value = Double(text.trimmingCharacters(in: .whitespaces)), value.isFinite else { return nil }
        return min(max(value / 100, 0), 1)
    }

    private func strengthRow(sliderWidth: CGFloat) -> some View {
        HStack(spacing: 12) {
            Text("Strength")
            Slider(
                value: Binding(get: { shown }, set: { draft = $0; typed = Self.percentText($0) }),
                in: PlaybackControlConfiguration.upmixStrengthRange, step: 0.01,
                onEditingChanged: { editing in
                    guard !editing, let value = draft else { return }
                    controller.setStrength(value)
                    draft = nil
                }
            )
            .designSlider("Upmix strength", value: shown, unit: .percent)
            .frame(width: sliderWidth)
            .accessibilityIdentifier("upmixer-strength")
            TextField("Percent", text: $typed)
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing)
                .frame(width: 56)
                .focused($typing)
                .onSubmit {
                    if let value = Self.strength(fromPercentText: typed) { controller.setStrength(value) }
                    typed = Self.percentText(controller.strength)
                }
                .accessibilityLabel("Upmix strength, percent")
                .accessibilityIdentifier("upmixer-strength-field")
            Text("%").foregroundStyle(.secondary)
        }
    }
}

/// The layout's speakers on a plan view: the front pair, the ones that receive the centre, and the ones that receive ambience.
struct UpmixSpeakerPlanCard: View {
    @ObservedObject var controller: UpmixController

    private static let side: CGFloat = 220

    var body: some View {
        let speakers = controller.speakers
        VStack(alignment: .leading, spacing: 12) {
            Text("Where the sound goes").font(.headline)
            if speakers.isEmpty {
                Text("Describe your speakers in system setup to see how the upmix reaches them.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 24) { plan(speakers); legend(speakers) }
                    VStack(alignment: .leading, spacing: 12) { plan(speakers); legend(speakers) }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: .rect(cornerRadius: 22))
        .overlay { RoundedRectangle(cornerRadius: 22, style: .continuous).stroke(.quaternary, lineWidth: 0.5) }
    }

    static func color(_ share: UpmixSpeakerRole.Share) -> Color {
        switch share {
        case .front: return .blue
        case .centre: return .orange
        case .ambience: return .green
        case .none: return .gray
        }
    }

    private func plan(_ speakers: [UpmixSpeakerRole]) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12).fill(.quaternary.opacity(0.3))
            Text("Screen").font(.caption2).foregroundStyle(.secondary).frame(maxHeight: .infinity, alignment: .top).padding(.top, 2)
            ForEach(speakers) { speaker in
                Circle()
                    .fill(Self.color(speaker.share))
                    .overlay { if speaker.isHeight { Circle().stroke(.white, lineWidth: 2).padding(3) } }
                    .frame(width: 20, height: 20)
                    .position(x: 14 + speaker.x * (Self.side - 28), y: 18 + speaker.y * (Self.side - 36))
            }
        }
        .frame(width: Self.side, height: Self.side)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Speaker layout")
        .accessibilityValue(speakers.map { "\($0.role.displayName): \($0.shareText)" }.joined(separator: ", "))
        .accessibilityIdentifier("upmixer-plan")
    }

    private func legend(_ speakers: [UpmixSpeakerRole]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 230), alignment: .leading)], alignment: .leading, spacing: 6) {
                ForEach(speakers) { speaker in
                    HStack(spacing: 8) {
                        Circle().fill(Self.color(speaker.share)).frame(width: 10, height: 10)
                        Text(speaker.role.displayName + (speaker.isHeight ? " (height)" : ""))
                        Text(speaker.shareText).foregroundStyle(.secondary)
                    }
                    .font(.caption)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct OpenUpmixerKey: EnvironmentKey {
    static var defaultValue: (@MainActor () -> Void)? { nil }
}

extension EnvironmentValues {
    /// E14 S3: set once at the root while `e14.upmixer` is on; the Speakers-page capability row uses it to open the Upmixer
    /// page. nil: no link.
    var openUpmixer: (@MainActor () -> Void)? {
        get { self[OpenUpmixerKey.self] }
        set { self[OpenUpmixerKey.self] = newValue }
    }
}
