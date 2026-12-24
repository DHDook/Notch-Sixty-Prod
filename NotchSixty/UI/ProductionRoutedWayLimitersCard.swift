import SwiftUI

/// Rows of the Dynamics page's routed-way limiter card (E8 S16 part 4, G14). A pure function so a test can read it.
struct RoutedWayLimiterRow: Equatable, Identifiable {
    let id: UUID
    let title: String
    let limiterText: String
    let powerText: String?
    /// E38 S42 (G168): Output headroom of the way's output; nil while nothing plays.
    var headroomText: String?
    var headroomNeedsAttention = false

    /// One row per way of every speaker. The values shown are the ones the way row on the Speakers page edits; this page
    /// never holds a second copy.
    static func rows(
        for routing: SpeakerRoutingConfiguration,
        limiterReductions: [PhysicalOutputEndpoint: Float],
        powerReductions: [PhysicalOutputEndpoint: Float],
        headroom: [PhysicalOutputEndpoint: OutputHeadroom] = [:]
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
                let estimate = headroom[way.endpoint]
                return RoutedWayLimiterRow(
                    id: way.id, title: "\(speaker.name.isEmpty ? "Speaker" : speaker.name): \(name)",
                    limiterText: limiter, powerText: power,
                    headroomText: estimate.map { ProductionOutputProtectionSection.headroomText($0) },
                    headroomNeedsAttention: estimate.map { $0.limiterPredicted || !$0.isComplete } ?? false)
            }
        }
    }

    /// The trims an earlier stereo or multichannel session saved: they act on the programme, ahead of the crossover. nil with none.
    static func programmeTrimText(labels: [String], settings: OutputProtectionSettings) -> String? {
        let trims = labels.enumerated().compactMap { index, label -> String? in
            let trim = settings.lane(index).trimDB
            return trim < 0 ? String(format: "%@ %.1f dB", label, trim) : nil
        }
        guard !trims.isEmpty else { return nil }
        return "Trims applied earlier still lower the programme ahead of the crossover, and the figures count them: \(trims.joined(separator: ", "))."
    }

    /// E38 S45 (G177): the settings without the trims `programmeTrimText` names. Ceilings, switches and other outputs keep theirs.
    static func clearingProgrammeTrims(count: Int, settings: OutputProtectionSettings) -> OutputProtectionSettings {
        var next = settings
        for index in 0..<count {
            var lane = settings.lane(index)
            lane.trimDB = 0
            next.set(lane, at: index)
        }
        return next
    }

    static let trimsClearedText = "Trims cleared. The programme ahead of the crossover plays at its full level again."

    static let headroomApplyText = "Apply does not work here: a crossover output has no trim of its own, because trims act on the programme "
        + "ahead of the crossover. To make room, lower the way's gain on the Speakers page or Headroom Attenuation."
}

/// E8 S16 part 4 (G14): while a routed session renders, the Dynamics "Outputs" list is replaced by this card.
/// Each way's limiter and power limit are edited in one place, the way row on the Speakers page, so no second value can
/// disagree with it. Shows live gain reduction and, since E38 S42, each output's Output headroom. Shows nothing without a routed session or with the flag off.
struct ProductionRoutedWayLimitersCard: View {
    var engine: AudioIOEngine
    /// Stores the changed settings, as the stereo list's edits do.
    var apply: (OutputProtectionSettings) -> Void
    var profiles: ProductProfileController?
    @State private var headroom: [PhysicalOutputEndpoint: OutputHeadroom] = [:]

    var body: some View {
        if engine.showsRoutedOutputHeadroom, let routing = engine.speakerRoutingConfiguration {
            GroupBox("Outputs") {
                VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
                    Text("This session is routed. Each way's limiter and power limit are set on the Speakers page, on the way row, and shown here live.")
                        .font(DesignType.caption.font).foregroundStyle(.secondary)
                    Text(HeadroomNaming.output).font(.subheadline.weight(.medium)).textSelection(.enabled)
                    Text(HeadroomNaming.outputLine + " " + RoutedWayLimiterRow.headroomApplyText)
                        .font(DesignType.caption.font).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                    RoutedProgrammeTrimsLine(labels: engine.routedProgrammeLabels, settings: settings, apply: apply, profiles: profiles)
                    TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                        let rows = RoutedWayLimiterRow.rows(
                            for: routing, limiterReductions: engine.routedWayGainReductions(),
                            powerReductions: engine.routedWayPowerLimitReductions(), headroom: headroom)
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(rows) { row in
                                VStack(alignment: .leading, spacing: 0) {
                                    Text(row.title).font(.subheadline.weight(.medium))
                                    Text(row.limiterText).font(DesignType.caption.font).monospacedDigit().foregroundStyle(.secondary)
                                    if let text = row.headroomText {
                                        Text(text).font(DesignType.caption.font).monospacedDigit()
                                            .foregroundStyle(row.headroomNeedsAttention ? StatusLevel.attention.color : Color.secondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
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
            .task(id: settings.headroomStrict) { await followHeadroom() }
        }
    }

    private var settings: OutputProtectionSettings { engine.dynamicsConfiguration.outputProtection ?? OutputProtectionSettings() }

    @MainActor
    private func followHeadroom() async {
        let strict = settings.headroomStrict
        var lanes: [PhysicalOutputEndpoint: Int] = [:]
        await HeadroomFollower.run(read: {
            guard engine.lifecycleState == .running, let snapshot = engine.routedHeadroomSnapshot() else { return nil }
            lanes = snapshot.lanes
            return HeadroomFollower.Input(spec: snapshot.spec, laneCount: (snapshot.lanes.values.max() ?? -1) + 1, strict: strict)
        }, publish: { results in
            headroom = lanes.compactMapValues { lane in results.first { $0.lane == lane } }
        })
    }
}

/// E38 S45 (G177): the saved trims with a way to remove them, because a crossover session has no output row that shows them.
/// Shows nothing without a trim, except Undo right after a Clear.
struct RoutedProgrammeTrimsLine: View {
    var labels: [String]
    var settings: OutputProtectionSettings
    var apply: (OutputProtectionSettings) -> Void
    var profiles: ProductProfileController?
    /// The settings before and after the last Clear. Undo is offered only while nothing else has changed them.
    @State private var cleared: (before: OutputProtectionSettings, after: OutputProtectionSettings)?

    var body: some View {
        // Any other change ends the offer, so a later return to the same values cannot bring back an old Undo.
        content.onChange(of: settings) { _, new in
            if let cleared, cleared.after != new { self.cleared = nil }
        }
        .background { PresetChangeObserver(profiles: profiles) { cleared = nil } }
    }

    @ViewBuilder private var content: some View {
        if let text = RoutedWayLimiterRow.programmeTrimText(labels: labels, settings: settings) {
            line(text) {
                Button("Clear trims") {
                    let after = RoutedWayLimiterRow.clearingProgrammeTrims(count: labels.count, settings: settings)
                    cleared = (settings, after)
                    apply(after)
                }
                .accessibilityIdentifier("dynamics.routedWayLimiters.clearTrims")
            }
        } else if let cleared, cleared.after == settings {
            line(RoutedWayLimiterRow.trimsClearedText) {
                Button("Undo") { apply(cleared.before) } // the change itself ends the offer; a refused one leaves it
                .accessibilityLabel("Undo clearing the trims")
                .accessibilityIdentifier("dynamics.routedWayLimiters.undoClearTrims")
            }
        }
    }

    private func line(_ text: String, @ViewBuilder button: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(text).font(DesignType.caption.font).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer()
            button().fixedSize()
        }
    }
}

/// Calls `onChange` when another preset or profile is selected (or the current one is saved as a new one). It observes the
/// controller itself: two presets with the same settings change nothing else on the page, and an Undo left over from the
/// first would write its trims into the second.
struct PresetChangeObserver: View {
    var profiles: ProductProfileController?
    var onChange: () -> Void

    var body: some View {
        if let profiles { Observed(profiles: profiles, onChange: onChange) }
    }

    private struct Observed: View {
        @ObservedObject var profiles: ProductProfileController
        var onChange: () -> Void

        var body: some View {
            Color.clear
                .onChange(of: [profiles.selectedContentPresetID, profiles.selectedSystemProfileID]) { onChange() }
                .accessibilityHidden(true)
        }
    }
}
