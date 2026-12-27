/// G125, G143 and G153: with one device, a sweep that plays the full range straight to the outputs never reaches one whose
/// routed driver nobody named, nor one named as a tweeter or midrange. A group's route plan refuses such speakers too.
enum DriverSweepRule {
    static func refusal(behind outputs: [PhysicalOutputEndpoint], routing: SpeakerRoutingConfiguration?) -> (any Error)? {
        guard let routing, routing.enabled else { return nil }
        for speaker in routing.speakers {
            for way in speaker.ways where outputs.contains(way.endpoint) {
                if !way.isDriverTypeKnown {
                    return SpeakerMeasurementLabRoutedWayError.driverTypeUnknown(SpeakerSetupPlanner.driverName(speaker, way))
                }
                if way.role == .tweeter || way.role == .midrange {
                    return OutputGroupMeasurementIssue.activeSpeaker(speaker.name)
                }
            }
        }
        return nil
    }
}

extension DriverSweepRule {
    /// The two-sweep tools (Room Correction, the feed-forward survey) play straight to a device's first two channels.
    static func refusal(behindFirstPairOf uid: String, routing: SpeakerRoutingConfiguration?) -> (any Error)? {
        refusal(behind: (0...1).map { PhysicalOutputEndpoint(deviceUID: uid, channelIndex: $0) }, routing: routing)
    }

    /// The physical output behind a route plan's channel. A plan's channels run through its devices in order.
    static func endpoint(
        ofChannel channel: UInt32, in plan: LiveNChannelOutputRoutePlan, outputs: [AudioOutputDevice]
    ) -> PhysicalOutputEndpoint? {
        var remaining = Int(channel)
        for uid in plan.orderedDeviceUIDs {
            let count = outputs.first { $0.uid == uid }.map { Int($0.outputChannelCount) }
            if plan.orderedDeviceUIDs.count == 1 || remaining < (count ?? 0) {
                return PhysicalOutputEndpoint(deviceUID: uid, channelIndex: UInt32(remaining))
            }
            guard let count else { return nil }
            remaining -= count
        }
        return nil
    }
}

extension AudioIOEngine {
    /// G153 (owner, 27 Dec 2026): every one-device tool that sends a sweep or test noise past the crossover asks this
    /// first, about the channels it is going to drive. With a group as well: a tool that plans its own route on the
    /// selected output does not go through the group's plan.
    func requireSweepableDrivers(_ channels: [UInt32], of plan: LiveNChannelOutputRoutePlan) throws {
        let endpoints = channels.compactMap { DriverSweepRule.endpoint(ofChannel: $0, in: plan, outputs: outputDevices) }
        if let refusal = DriverSweepRule.refusal(behind: endpoints, routing: speakerRoutingConfiguration) { throw refusal }
    }
}
