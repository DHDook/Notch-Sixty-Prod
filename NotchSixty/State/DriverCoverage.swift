import Foundation

// E36 S14 (G81): choosing devices that carry only part of a speaker leaves a driver silent. This only says which; the
// refusals and questions that protect a driver's filter are elsewhere. Control plane.

enum DriverCoverage {
    static let unnamedNote =
        "Notch Sixty can't check that the chosen devices carry every driver, because some have no driver type."

    /// The drivers left out when `chosen` carries only part of a speaker that has separate drivers
    /// (`separateDriverKinds`, the one rule); nil for whole speakers and for full-range speakers, with or without subs.
    static func warning(
        routing: SpeakerRoutingConfiguration?, chosen: Set<String>, deviceName: (String) -> String
    ) -> String? {
        guard let routing, routing.enabled else { return nil }
        let subs = routing.speakers.filter { $0.source.kind != .program }
        var lines: [String] = []
        var unnamed = false
        for speaker in routing.speakers where speaker.source.kind == .program {
            let missing = speaker.ways.filter { !chosen.contains($0.endpoint.deviceUID) }
            guard !missing.isEmpty, missing.count < speaker.ways.count else { continue }
            var alone = routing
            alone.speakers = [speaker] + subs
            let fed = ActiveSpeakerFailsafe.separateDriverUIDs(alone)
            guard speaker.ways.contains(where: { fed.contains($0.endpoint.deviceUID) }) else { continue }
            unnamed = unnamed || speaker.ways.contains { $0.role == nil || $0.roleInferred == true }
            lines += missing.map {
                "The \(SpeakerSetupPlanner.driverName(speaker, $0)) is on \(deviceName($0.endpoint.deviceUID)), "
                    + "which is not selected."
            }
        }
        if unnamed { lines.append(unnamedNote) }
        return lines.isEmpty ? nil : lines.joined(separator: " ")
    }
}
