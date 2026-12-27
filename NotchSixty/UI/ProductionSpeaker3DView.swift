import SwiftUI

/// E35 S3 (`e35.speaker-3d`, G8): the Playback > 3D sound page. It holds the "3D Sound from Two Speakers" card (on/off,
/// strength, speaker angle and distance, the one-listener note and status) on the shared page container, so it fits the
/// 1,280 x 800 and 1,920 x 1,000 windows (AGENTS.md section 13). Control path: the card's `Speaker3DController` writes
/// the selected System profile and calls `AudioIOEngine.applySpeaker3D`, which designs the canceller and publishes it
/// to the running session.
struct ProductionSpeaker3DView: View {
    let engine: AudioIOEngine
    @ObservedObject var profiles: ProductProfileController

    var body: some View {
        ProductionPageContainer {
            VStack(alignment: .leading, spacing: DesignSpacing.xl.pt) {
                Text("Widen the sound stage from your two speakers by canceling the sound each speaker leaks to the far ear.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ProductionMeasurementDriverTypeCard(profiles: profiles, includesOneDevice: true)  // E39 S8 (G153)
                Speaker3DCard(engine: engine, profiles: profiles)
            }
        }
    }
}
