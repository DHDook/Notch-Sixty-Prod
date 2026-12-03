import Foundation

// E37 S3: the engine's read side for the clock doctor and the master choice. Kept out of `AudioIOEngine.swift`.
extension AudioIOEngine {
    /// One report per satellite device; empty when the route does not use the satellite path.
    func clockDoctorReports() -> [SatelliteReport] { nChannelTransportSession?.satelliteReports() ?? [] }

    /// The device that runs the graph's clock: the selected output (a multi-device route requires it to be the reference).
    var clockMasterUID: String? { selectedOutputDevice?.uid }

    /// The device the master rule recommends for the current routing; nil with fewer than two devices.
    func recommendedClockMasterUID() -> String? {
        ClockMasterAdvisor.recommendedMaster(
            scores: ClockMasterAdvisor.scores(routing: speakerRoutingConfiguration, profile: outputDeviceProfileConfiguration),
            selectedUID: selectedOutputDevice?.uid)
    }

    /// The user override: make `uid` the clock master. Changes the selected output and the profile's reference device
    /// together, only while stopped (the same rule as every routing change).
    func useAsClockMaster(uid: String) throws {
        guard lifecycleState == .idle else { throw MultiOutputRoutingError.routingChangeRequiresIdle }
        if var profile = outputDeviceProfileConfiguration, profile.enabled, profile.referenceDeviceUID != uid {
            profile.referenceDeviceUID = uid
            try replaceOutputDeviceProfileConfiguration(profile)
        }
        try selectOutput(uid: uid)
    }
}
