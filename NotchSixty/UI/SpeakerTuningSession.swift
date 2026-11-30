import SwiftUI

/// E12 S18 part 4 (G131): the six Speaker tuning controllers, shared by the capture half (System > Measure) and
/// the apply half (System > Calibrate > Alignment). Their measurement sets live in memory, so the two halves must
/// drive the same objects; each half is a `ProductionMultichannelCalibrationWorkspace` over this session.
/// Main actor only; nothing here is reachable from an audio callback.
@MainActor
final class SpeakerTuningSession {
    let optimizer: SpeakerOptimizerMeasurementController
    let characterization: SpeakerOptimizerCharacterizationController
    let guidedOptimizer: SpeakerOptimizerGuidedPEQController
    let verification: SpeakerOptimizerVerificationController
    let guidedFIR: SpeakerOptimizerGuidedFIRController
    let firVerification: SpeakerOptimizerFIRVerificationController

    init(engine: AudioIOEngine, profiles: ProductProfileController, microphone: RoomCorrectionCalibrationController) {
        optimizer = SpeakerOptimizerMeasurementController(engine: engine, profiles: profiles, microphone: microphone)
        characterization = try! SpeakerOptimizerCharacterizationController(
            engine: engine, profiles: profiles, microphone: microphone)
        guidedOptimizer = SpeakerOptimizerGuidedPEQController(profileStore: profiles)
        verification = SpeakerOptimizerVerificationController(engine: engine, profiles: profiles, microphone: microphone)
        guidedFIR = SpeakerOptimizerGuidedFIRController.production(engine: engine, profileStore: profiles)
        firVerification = SpeakerOptimizerFIRVerificationController(
            engine: engine, profiles: profiles, microphone: microphone)
    }
}

/// Holds one `SpeakerTuningSession` for the life of the root view.
@MainActor
final class SpeakerTuningSessionHolder: ObservableObject {
    private var session: SpeakerTuningSession?

    func session(engine: AudioIOEngine, profiles: ProductProfileController,
                 microphone: RoomCorrectionCalibrationController) -> SpeakerTuningSession {
        if let session { return session }
        let made = SpeakerTuningSession(engine: engine, profiles: profiles, microphone: microphone)
        session = made
        return made
    }
}
