import SwiftUI

/// E30 S2 (`e30.everyday`): what the Correction strength control says. Kept out of the view so it can be tested.
enum RoomCorrectionStrengthText {
    static func percent(_ strength: Double) -> String { "\(Int((strength * 100).rounded())) %" }

    static func detail(_ strength: Double) -> String {
        switch strength {
        case 1...: return "Full correction. Bass alignment, crossovers and protection are never scaled."
        case 0.0001...: return "Applies \(percent(strength)) of the correction in dB, boost and cut alike. Bass alignment, crossovers and protection are unchanged."
        default: return "Off: the room correction stage is switched off. Everything else stays as set."
        }
    }
}

/// What the control shows. The slider follows the hand; a change waits `delay`, then goes to `apply`. Whatever the
/// Playback System holds afterwards is what it shows: a change that failed goes back with the reason, and a snapshot
/// restore moves the slider too (E30 G41, G43).
@MainActor
final class RoomCorrectionStrengthModel: ObservableObject {
    @Published private(set) var strength = 1.0
    @Published private(set) var errorText: String?
    /// A change the user made is not handed over yet, so the stored value is not followed.
    private(set) var isWaiting = false
    private(set) var pending: Task<Void, Never>?
    private let delay: Duration
    /// The newest change; what an older one reports, or one of another Playback System, is not shown.
    private var generation = 0

    init(delay: Duration = .milliseconds(300)) { self.delay = delay }

    func follow(_ stored: Double) {
        guard !isWaiting, strength != stored else { return }
        strength = stored
    }

    /// Another Playback System: its value, and nothing of the earlier one.
    func reset(to stored: Double) {
        if isWaiting { pending?.cancel() }
        generation += 1
        isWaiting = false
        errorText = nil
        strength = stored
    }

    func change(
        to value: Double, stored: @escaping @MainActor () -> Double, apply: @escaping @MainActor (Double) async throws -> Void
    ) {
        strength = value
        errorText = nil
        // A change already handed over is not cancelled: the newer one replaces it when it arrives.
        if isWaiting { pending?.cancel() }
        isWaiting = true
        generation += 1
        let mine = generation
        // Holds the model: a change made just before the page closes is still applied.
        pending = Task { @MainActor [self, delay] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self.isWaiting = false
            var failure: String?
            do { try await apply(value) } catch { failure = error.localizedDescription }
            guard mine == self.generation else { return }
            if let failure { self.errorText = failure }
            self.follow(stored())
        }
    }
}

/// Correction strength on the Room Correction page, 0 to 100 %. The value belongs to the playback system. A change
/// waits 300 ms, then the core designs the new correction from the stored project off the main actor and the app
/// swaps it in with the usual fade. A later change replaces one that is still running.
struct RoomCorrectionStrengthControl: View {
    @ObservedObject var projects: RoomCorrectionProjectController
    @ObservedObject var profiles: ProductProfileController
    @StateObject private var model = RoomCorrectionStrengthModel()

    var body: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: DesignSpacing.m.pt) { controls }
                VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) { controls }
            }
            Text(RoomCorrectionStrengthText.detail(model.strength)).font(DesignType.caption.font).foregroundStyle(.secondary)
            if let errorText = model.errorText {
                Text(errorText).font(DesignType.caption.font).foregroundStyle(StatusLevel.attention.color)
            }
        }
        .onAppear { model.follow(projects.correctionStrength) }
        .onChange(of: profiles.selectedSystemProfileID) { _, _ in model.reset(to: projects.correctionStrength) }
        .onChange(of: projects.correctionStrength) { _, stored in model.follow(stored) }
    }

    @ViewBuilder private var controls: some View {
        Text("Correction strength").foregroundStyle(.secondary)
        Slider(value: Binding(get: { model.strength }, set: { change(to: $0) }), in: 0...1, step: 0.05)
            .designSlider("Correction strength", spoken: RoomCorrectionStrengthText.percent(model.strength))
            .frame(width: 260)
        Text(RoomCorrectionStrengthText.percent(model.strength)).monospacedDigit().frame(width: 62, alignment: .trailing)
        Button("Full") { change(to: 1) }.disabled(model.strength == 1)
    }

    private func change(to value: Double) {
        let systemID = profiles.selectedSystemProfileID
        model.change(to: value, stored: { projects.correctionStrength }) {
            // The page can be gone by now, and another Playback System selected: that one keeps its own strength.
            guard profiles.selectedSystemProfileID == systemID else { return }
            try await projects.setCorrectionStrength($0)
        }
    }
}
