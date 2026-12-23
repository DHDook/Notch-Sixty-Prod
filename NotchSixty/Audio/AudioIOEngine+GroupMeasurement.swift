import CoreAudio
import Foundation

// E39 S6b (Q13): the engine's one answer to "what does a measurement play through" for an output group. Control plane only;
// kept out of `AudioIOEngine.swift`. Every member is nil or empty without an active group (`e39.multi-dac` off, or one
// device), so a single device keeps its own measurement path.
extension AudioIOEngine {
    /// The program layout a routed session plays: an enabled output device profile's, else stereo.
    var routedProgramLayout: OutputProgramLayout {
        guard let profile = outputDeviceProfileConfiguration, profile.enabled else { return .stereo }
        return profile.programLayout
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
        try requireNoSetupChange()  // E39 S6f: playback is about to start again on these outputs
        try requireOutputGroupPresent()
        guard let leader = measurementOutputDevice else {
            throw AudioRouteSelectionError.outputDeviceUnavailable(uid: outputGroupReferenceUID ?? "")
        }
        return try profile.makeLivePlan(
            availableDevices: outputDevices, sampleRate: leader.nominalSampleRate, selectedOutputUID: leader.uid,
            bassManagementEnabled: profile.physicalSubwooferCount > 0)
    }

    /// The offset a capture of `channel` carries, for a group plan: the stored aggregate record, else the reported latency
    /// difference marked as an estimate. `.none` for a plan with one device, and when playback uses an aggregate (the same
    /// switch as the transport and `deviceLatencyEntries`): that playback has the offset too, so it must stay measured.
    func measurementOffset(
        ofPhysicalChannel channel: UInt32, routePlan: LiveNChannelOutputRoutePlan, sampleRate: Double,
        latencySeconds: (AudioOutputDevice) -> Double? = AudioIOEngine.reportedOutputLatencySeconds
    ) -> MeasurementOffsetCorrection {
        let outputs = outputDevices
        guard activeOutputGroup != nil, FeatureFlags().isEnabled(.clockSync), routePlan.orderedDeviceUIDs.count > 1,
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
