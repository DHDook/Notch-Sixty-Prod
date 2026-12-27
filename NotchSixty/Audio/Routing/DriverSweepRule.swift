/// G125 and G143: with one device, a sweep that plays the full range straight to the outputs never reaches one whose
/// routed driver nobody named, nor one named as a tweeter or midrange. A group's route plan asks this itself.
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
