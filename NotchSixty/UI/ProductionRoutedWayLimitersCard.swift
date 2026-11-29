import SwiftUI

/// Rows of the Dynamics page's routed-way limiter card (E8 S16 part 4, G14). A pure function so a test can read it.
struct RoutedWayLimiterRow: Equatable, Identifiable {
    let id: UUID
    let title: String
    let limiterText: String
    let powerText: String?

    /// One row per way of every speaker. The values shown are the ones the way row on the Speakers page edits; this page
    /// never holds a second copy.
    static func rows(
        for routing: SpeakerRoutingConfiguration,
        limiterReductions: [PhysicalOutputEndpoint: Float],
        powerReductions: [PhysicalOutputEndpoint: Float]
    ) -> [RoutedWayLimiterRow] {
        routing.speakers.flatMap { speaker in
            speaker.ways.map { way in
                let name = way.name.isEmpty ? "Way" : way.name
                let limiter: String
                if let l = way.limiter {
                    let gr = limiterReductions[way.endpoint].map { String(format: "GR %.1f dB", $0) } ?? "GR --"
                    limiter = String(format: "Limiter %.1f dBFS, ", l.ceilingDB) + gr
                } else {
                    limiter = "Limiter off"
                }
                let power: String? = way.powerLimit.map { p in
                    let gr = powerReductions[way.endpoint].map { String(format: "GR %.1f dB", $0) } ?? "GR --"
                    return String(format: "Power limit %.0f dBFS, %.0f ms, ", p.levelDB, p.timeConstantMilliseconds) + gr
                }
                return RoutedWayLimiterRow(
                    id: way.id, title: "\(speaker.name.isEmpty ? "Speaker" : speaker.name): \(name)",
                    limiterText: limiter, powerText: power)
            }
        }
    }
}

/// E8 S16 part 4 (G14): while a routed session renders, the Dynamics "Outputs" list is replaced by this read-only card.
/// Each way's limiter and power limit are edited in one place, the way row on the Speakers page, so no second value can
/// disagree with it. Shows live gain reduction. Shows nothing without a routed session or with the flag off.
struct ProductionRoutedWayLimitersCard: View {
    var engine: AudioIOEngine

    var body: some View {
        if FeatureFlags().isEnabled(.activeCommissioning), let routing = engine.speakerRoutingConfiguration, routing.enabled,
           !routing.speakers.isEmpty {
            GroupBox("Outputs") {
                VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
                    Text("This session is routed. Each way's limiter and power limit are set on the Speakers page, on the way row, and shown here live.")
                        .font(DesignType.caption.font).foregroundStyle(.secondary)
                    TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                        let rows = RoutedWayLimiterRow.rows(
                            for: routing, limiterReductions: engine.routedWayGainReductions(),
                            powerReductions: engine.routedWayPowerLimitReductions())
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(rows) { row in
                                VStack(alignment: .leading, spacing: 0) {
                                    Text(row.title).font(.subheadline.weight(.medium))
                                    Text(row.limiterText).font(DesignType.caption.font).monospacedDigit().foregroundStyle(.secondary)
                                    if let power = row.powerText {
                                        Text(power).font(DesignType.caption.font).monospacedDigit().foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(.vertical, DesignSpacing.xs.pt)
            }
            .accessibilityIdentifier("dynamics.routedWayLimiters")
        }
    }
}
