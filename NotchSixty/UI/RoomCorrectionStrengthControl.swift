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

/// Correction strength on the Room Correction page, 0 to 100 %. The value belongs to the playback system. A change
/// waits 300 ms, then the core designs the new correction from the stored project off the main actor and the app
/// swaps it in with the usual fade. A later change replaces one that is still running.
struct RoomCorrectionStrengthControl: View {
    @ObservedObject var projects: RoomCorrectionProjectController
    @ObservedObject var profiles: ProductProfileController
    @State private var strength = 1.0
    @State private var pending: Task<Void, Never>?
    @State private var errorText: String?

    var body: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: DesignSpacing.m.pt) { controls }
                VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) { controls }
            }
            Text(RoomCorrectionStrengthText.detail(strength)).font(DesignType.caption.font).foregroundStyle(.secondary)
            if let errorText { Text(errorText).font(DesignType.caption.font).foregroundStyle(StatusLevel.attention.color) }
        }
        .onAppear { strength = projects.correctionStrength }
        .onChange(of: profiles.selectedSystemProfileID) { _, _ in strength = projects.correctionStrength }
    }

    @ViewBuilder private var controls: some View {
        Text("Correction strength").foregroundStyle(.secondary)
        Slider(value: Binding(get: { strength }, set: { schedule($0) }), in: 0...1, step: 0.05)
            .designSlider("Correction strength", spoken: RoomCorrectionStrengthText.percent(strength))
            .frame(width: 260)
        Text(RoomCorrectionStrengthText.percent(strength)).monospacedDigit().frame(width: 62, alignment: .trailing)
        Button("Full") { schedule(1) }.disabled(strength == 1)
    }

    private func schedule(_ value: Double) {
        strength = value
        errorText = nil
        pending?.cancel()
        pending = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            do { try await projects.setCorrectionStrength(value) } catch { errorText = error.localizedDescription }
        }
    }
}
