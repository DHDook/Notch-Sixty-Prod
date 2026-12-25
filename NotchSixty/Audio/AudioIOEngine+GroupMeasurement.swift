import CoreAudio
import Foundation

// E39 S6b (Q13): the engine's one answer to "what does a measurement play through" for an output group. Control plane only;
// kept out of `AudioIOEngine.swift`. Every member is nil or empty without an active group (`e39.multi-dac` off, or one
// device), so a single device keeps its own measurement path.
extension AudioIOEngine {
    /// The program layout a routed session plays: an enabled output device profile's, else the one a group's arrangement
    /// was compiled for (S6c, G23), else stereo.
    var routedProgramLayout: OutputProgramLayout {
        routedProgramLayout(profile: outputDeviceProfileConfiguration, routing: speakerRoutingConfiguration)
    }

    func routedProgramLayout(
        profile: OutputDeviceProfileConfiguration?, routing: SpeakerRoutingConfiguration?
    ) -> OutputProgramLayout {
        if let profile, profile.enabled { return profile.programLayout }
        guard activeOutputGroup != nil else { return .stereo }
        return routing?.programLayout ?? .stereo
    }

    /// The profile the measurement path runs on, derived from the live routing. nil without a group; throws the reason
    /// when the group cannot be measured (a speaker with separate driver outputs, no speakers yet, or a stored crossover
    /// that is not loaded: the routing here is then not the selected system's, E39 S6d).
    func measurementGroupProfile() throws -> OutputDeviceProfileConfiguration? {
        guard let group = activeOutputGroup else { return nil }
        if let block = transport.storedCrossoverBlock?() { throw block }
        return try OutputGroupMeasurement.profile(
            group: group, routing: speakerRoutingConfiguration, layout: routedProgramLayout)
    }

    /// `measurementGroupProfile()` for the Speaker Lab, which also sweeps the drivers of an active speaker one by one (S6c,
    /// G22). It names the group's outputs only; a route to sweep through comes from `measurementLabRoutePlan(for:)`.
    func measurementLabGroupProfile() throws -> OutputDeviceProfileConfiguration? {
        guard let group = activeOutputGroup else { return nil }
        if let block = transport.storedCrossoverBlock?() { throw block }
        return try OutputGroupMeasurement.profile(
            group: group, routing: speakerRoutingConfiguration, layout: routedProgramLayout, namesOnly: true)
    }

    /// The device uid a measurement's route is planned on: the group's leader, else the selected output.
    var measurementReferenceUID: String? { outputGroupReferenceUID ?? routeConfiguration.selectedOutputUID }

    /// The device whose clock and rate a measurement uses: the group's leader, else the selected output.
    var measurementOutputDevice: AudioOutputDevice? {
        guard let uid = outputGroupReferenceUID else { return selectedOutputDevice }
        return outputDevices.first { $0.uid == uid }
    }

    /// The rates a correction is planned at: the output's, or those every member of the group can run.
    var measurementCorrectionSampleRates: [Double] {
        let rates = measurementOutputDevice?.correctionSampleRates ?? []
        guard let group = activeOutputGroup else { return rates }
        let members = outputDevices.filter { group.deviceUIDs.contains($0.uid) }
        return rates.filter { rate in members.allSatisfy { $0.supports(sampleRate: rate) } }
    }

    /// `measurementCorrectionSampleRates` for the setup: one device keeps its own list, `fallback` standing in for no device.
    func setupCorrectionSampleRates(fallback: Double?) -> [Double] {
        guard activeOutputGroup != nil else { return selectedOutputDevice?.correctionSampleRates ?? [fallback ?? 48_000] }
        return measurementCorrectionSampleRates
    }

    /// The group's route plan with real program and sub channels, at the leader's current rate; nil without a group.
    func measurementRoutePlan() throws -> LiveNChannelOutputRoutePlan? {
        guard let profile = try measurementGroupProfile() else { return nil }
        return try groupRoutePlan(profile)
    }

    /// The Speaker Lab's route plan on a group; nil without a group. `source` is what an ordinary full-range sweep is about
    /// to play, and it throws the named reason when that speaker's driver must not get one. nil is for a driver's own
    /// protected sweep, which plays only that driver's output through its filters.
    func measurementLabRoutePlan(for source: MultichannelCalibrationSource?) throws -> LiveNChannelOutputRoutePlan? {
        guard let profile = try measurementLabGroupProfile() else { return nil }
        if let source {
            let layout = routedProgramLayout
            guard let routing = speakerRoutingConfiguration,
                  let speaker = OutputGroupMeasurement.speaker(for: source, in: routing, layout: layout) else {
                throw OutputGroupMeasurementIssue.unsupportedSpeaker(source.displayName)
            }
            _ = try OutputGroupMeasurement.measuredWay(speaker)
        }
        return try groupRoutePlan(profile)
    }

    private func groupRoutePlan(_ profile: OutputDeviceProfileConfiguration) throws -> LiveNChannelOutputRoutePlan {
        try requireNoSetupChange()  // E39 S6f: playback is about to start again on these outputs
        try requireOutputGroupPresent()
        guard let leader = measurementOutputDevice else {
            throw AudioRouteSelectionError.outputDeviceUnavailable(uid: outputGroupReferenceUID ?? "")
        }
        return try profile.makeLivePlan(
            availableDevices: outputDevices, sampleRate: leader.nominalSampleRate, selectedOutputUID: leader.uid,
            bassManagementEnabled: profile.physicalSubwooferCount > 0, allowsSilentReference: true)
    }

    /// The offset a capture of `channel` carries, for a group plan: the stored aggregate record, else the reported latency
    /// difference marked as an estimate. `.none` for a plan with one device, and when playback uses an aggregate
    /// (`playsOnSatellites`, the session's own rule; S6c, G49): that playback has the offset too, so it must stay measured.
    func measurementOffset(
        ofPhysicalChannel channel: UInt32, routePlan: LiveNChannelOutputRoutePlan, sampleRate: Double,
        latencySeconds: (AudioOutputDevice) -> Double? = AudioIOEngine.reportedOutputLatencySeconds
    ) -> MeasurementOffsetCorrection {
        let outputs = outputDevices
        guard activeOutputGroup != nil, playsOnSatellites(routePlan),
              let uid = routePlan.deviceUID(ofPhysicalChannel: channel, outputs: outputs) else { return .none }
        return .resolve(
            deviceUID: uid, referenceUID: routePlan.referenceDeviceUID, sampleRate: sampleRate,
            table: aggregateOffsetTableForAlignment(),
            reportedLatencySeconds: { uid in outputs.first { $0.uid == uid }.flatMap(latencySeconds) })
    }

    /// Device latency, safety offset and stream latency as the HAL reports them; nil where they cannot be read.
    nonisolated static func reportedOutputLatencySeconds(_ device: AudioOutputDevice) -> Double? {
        CoreAudioSatelliteDriver().outputTiming(of: device.deviceID)?.latencySeconds
    }
}
