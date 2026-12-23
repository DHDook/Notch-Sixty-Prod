import CoreAudio
import Foundation

/// E38 S38: the engine-backed environment of a music take. Lanes are the measurement sources of the output profile; the
/// transport is the campaign controller's (the same factory the room sweep uses), so the graph is bypassed (Q51).
@MainActor
final class EngineMusicTakeEnvironment: MusicTakeEnvironment {
    private let engine: AudioIOEngine
    private let profiles: ProductProfileController
    private let calibration: RoomCorrectionCalibrationController
    private let campaign: MultichannelCalibrationController
    private var watch: MeasurementTakeWatch?

    init(
        engine: AudioIOEngine, profiles: ProductProfileController, calibration: RoomCorrectionCalibrationController,
        campaign: MultichannelCalibrationController
    ) {
        self.engine = engine
        self.profiles = profiles
        self.calibration = calibration
        self.campaign = campaign
    }

    var readinessReason: String? {
        let output = engine.selectedOutputDevice
        let busy: String? = switch calibration.state {
        case .arming, .measuring, .analyzing: "running"
        default: nil
        }
        return MeasurementReadiness.evaluate(.init(
            permission: calibration.permissionStatus,
            hasInputDevice: calibration.selectedInputDevice != nil,
            inputChannelIndex: calibration.selectedInputChannelIndex,
            inputChannelCount: calibration.selectedInputDevice?.inputChannelCount,
            hasOutputDevice: output != nil,
            outputIsWireless: WirelessOutputPolicy.applies(output?.transport, flagOn: FeatureFlags().isEnabled(.followOutput)),
            busyDescription: busy)).reason
            ?? (campaign.profile == nil ? campaign.outputGroupRefusal ?? "Set up the output speakers first." : nil)
    }

    var laneChoices: [MusicTakeLane] {
        campaign.sources.enumerated().map { MusicTakeLane(index: $0.offset, name: $0.element.displayName) }
    }

    var outputSampleRate: Double? { engine.measurementOutputDevice?.nominalSampleRate }
    var sweepLevelDBFS: Double { calibration.sweepLevelDBFS }
    var microphoneName: String? { calibration.selectedInputDevice?.name }
    var microphoneCalibration: RoomCorrectionMicrophoneCalibration? { calibration.microphoneCalibration }
    var captureStamp: RoomCaptureStamp? {
        RoomCaptureStamp(
            timingTier: nil, sessionID: nil, outputDeviceUID: engine.selectedOutputDevice?.uid,
            arrangementRevision: RoomModelArrangementRevision.revision(of: profiles.selectedSystemProfile?.state.systemArrangement))
    }

    func makeTransport(lane: Int, program: RoomCorrectionSweepProgram) throws
        -> (transport: any MultichannelCalibrationTransporting, notice: String?) {
        let sources = campaign.sources
        guard sources.indices.contains(lane) else { throw MultichannelCalibrationCampaignError.campaignComplete }
        return try campaign.makeStandaloneTransport(source: sources[lane], program: program)
    }

    /// The room-measurement transport carries no loopback reference channel, so the core searches for the delay (G141).
    func loopbackDelaySamples(capture: MultichannelCalibrationCapture, prerollFrames: Int) -> Double? { nil }

    func observeOutputUID(_ onChange: @escaping @MainActor (String?) -> Void) -> AnyObject {
        ObservationSubscription(value: { [engine] in engine.routeConfiguration.selectedOutputUID }, onChange: onChange)
    }

    func beginDropoutWatch(ioDevice: UInt32?) {
        _ = endDropoutWatch()
        watch = calibration.dropoutWatcher.begin(ioDevice: ioDevice)
    }

    func endDropoutWatch() -> UInt64 {
        guard let watch else { return 0 }
        self.watch = nil
        return calibration.dropoutWatcher.finish(watch)
    }
}
