import SwiftUI

/// E8 S15: drives the alignment card of one speaker. The steps are suggest (from the per-driver Lab captures), accept
/// (one commit through the editor model), revert and verify (a combined Lab capture taken after accepting).
@MainActor
final class SpeakerRoutingAlignmentController: ObservableObject {
    @Published private(set) var plan: SpeakerRoutingAlignmentPlan?
    @Published private(set) var refusal: String?
    @Published private(set) var verdict: SpeakerRoutingAlignmentVerdict?
    @Published private(set) var verifyNote: String?

    private let model: SpeakerRoutingEditorModel
    private let sessions: () throws -> [SpeakerMeasurementLabSession]
    /// E37 S4c: the measured aggregate offsets (nil with `e37.clock-sync` off), read at each suggestion.
    private let aggregateOffsets: () -> DeviceOffsetTable?

    init(
        model: SpeakerRoutingEditorModel,
        sessions: @escaping () throws -> [SpeakerMeasurementLabSession] = {
            try SpeakerMeasurementLabSessionStore().listRecentSessions(limit: 25)
        },
        aggregateOffsets: @escaping () -> DeviceOffsetTable? = { nil }
    ) {
        self.model = model
        self.sessions = sessions
        self.aggregateOffsets = aggregateOffsets
    }

    var accepted: SpeakerRoutingAlignmentRecord? { model.alignmentRecord }

    func suggest(speaker: RoutedSpeaker) {
        verdict = nil
        verifyNote = nil
        do {
            var planner = SpeakerRoutingAlignmentPlanner()
            planner.aggregateOffsets = aggregateOffsets()
            plan = try planner.plan(speaker: speaker, sessions: try sessions())
            refusal = nil
        } catch {
            plan = nil
            refusal = error.localizedDescription
        }
    }

    func accept() {
        guard let plan else { return }
        switch model.acceptAlignment(plan) {
        case .applied:
            refusal = nil
            verdict = nil
            verifyNote = "Alignment installed. Measure the whole speaker in the Lab, then choose Verify."
        case .refused(let reason):
            refusal = reason
        }
    }

    func revert() {
        switch model.revertAlignment() {
        case .applied:
            refusal = nil
            plan = nil
            verdict = nil
            verifyNote = "The previous delay, polarity and trim are back."
        case .refused(let reason):
            refusal = reason
        }
    }

    func verify() {
        verdict = nil
        guard let record = model.alignmentRecord else { refusal = "Accept an alignment first."; return }
        do {
            let all = try sessions()
            var newest: SpeakerMeasurementLabCapture?
            for session in all {
                let whole = Set(session.protocols.filter { $0.sweptWayID == nil }.map(\.id))
                for capture in session.captures where whole.contains(capture.protocolID)
                    && capture.routedWayProvenance == nil && capture.capturedAt > record.acceptedAt
                    && capture.sampleRate == record.plan.sampleRate {
                    if newest == nil || capture.capturedAt > newest!.capturedAt { newest = capture }
                }
            }
            guard let capture = newest else {
                refusal = "No measurement of the whole speaker was taken after the alignment was accepted. Measure it in the Lab first."
                return
            }
            if let reason = SpeakerRoutingVerifyProtection.refusal(
                speaker: model.configuration.speakers.first { $0.id == record.plan.speakerID }, capture: capture) {
                refusal = reason
                return
            }
            let quality = capture.quality
            guard !quality.clipped, quality.sweepComplete, (quality.estimatedSNRDB ?? 0) >= SpeakerRoutingAlignmentPlanner.minimumSNRDB else {
                refusal = "The measurement of the whole speaker was clipped, incomplete or too noisy to compare. Measure it again."
                return
            }
            verdict = try SpeakerRoutingAlignmentVerifier.verify(plan: record.plan, measured: capture.transferFunction)
            refusal = nil
            verifyNote = nil
        } catch {
            refusal = error.localizedDescription
        }
    }
}

struct ProductionRoutingAlignmentCard: View {
    @ObservedObject var model: SpeakerRoutingEditorModel
    @ObservedObject var controller: SpeakerRoutingAlignmentController
    let speaker: RoutedSpeaker

    var body: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
            Text("Measured alignment").font(DesignType.sectionTitle.font)
            Text("Suggests delay, polarity and level for each driver from its own measurement, shows the predicted sum, and checks it afterwards.")
                .font(DesignType.caption.font).foregroundStyle(.secondary)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: DesignSpacing.s.pt) { buttons }
                VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) { buttons }
            }
            if let refusal = controller.refusal {
                Text(refusal).font(DesignType.caption.font).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let note = controller.verifyNote {
                Text(note).font(DesignType.caption.font).foregroundStyle(.secondary)
            }
            if let plan = controller.plan, plan.speakerID == speaker.id { planView(plan) }
            if let verdict = controller.verdict { verdictView(verdict) }
        }
        .padding(.vertical, DesignSpacing.xs.pt)
    }

    @ViewBuilder
    private var buttons: some View {
        Button("Suggest from Lab") { controller.suggest(speaker: speaker) }
        Button("Accept") { controller.accept() }
            .disabled(controller.plan?.changesAnything != true || controller.accepted != nil)
        Button("Revert") { controller.revert() }
            .disabled(controller.accepted == nil)
        Button("Verify") { controller.verify() }
            .disabled(controller.accepted == nil)
    }

    private func planView(_ plan: SpeakerRoutingAlignmentPlan) -> some View {
        VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
            ForEach(plan.changes, id: \.wayID) { change in
                Text(Self.describe(change)).font(DesignType.caption.font).monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(Array(plan.crossovers.enumerated()), id: \.offset) { _, crossover in
                VStack(alignment: .leading, spacing: 2) {
                    Text(Self.describe(crossover)).font(DesignType.caption.font)
                        .fixedSize(horizontal: false, vertical: true)
                    AlignmentSumPlot(crossover: crossover).frame(height: 110)
                }
            }
            ForEach(plan.warnings, id: \.self) {
                Text($0).font(DesignType.caption.font).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func verdictView(_ verdict: SpeakerRoutingAlignmentVerdict) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verdict.passed ? "Verified: the speaker matches the prediction." : "Not verified: the speaker differs from the prediction.")
                .font(DesignType.caption.font.weight(.semibold))
                .foregroundStyle(verdict.passed ? Color.green : Color.orange)
            ForEach(Array(verdict.corners.enumerated()), id: \.offset) { _, corner in
                Text(corner.advice).font(DesignType.caption.font).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    static func describe(_ change: SpeakerRoutingAlignmentPlan.WayChange) -> String {
        guard change.changes else { return "\(change.name): no change" }
        var parts = [String(format: "delay %.2f to %.2f ms", change.before.delayMilliseconds, change.after.delayMilliseconds),
                     String(format: "trim %+.1f to %+.1f dB", change.before.trimDB, change.after.trimDB)]
        if change.before.polarityInverted != change.after.polarityInverted {
            parts.append(change.after.polarityInverted ? "invert polarity" : "restore polarity")
        }
        return "\(change.name): " + parts.joined(separator: ", ")
    }

    static func describe(_ c: SpeakerRoutingAlignmentPlan.Crossover) -> String {
        String(
            format: "%@ and %@ at %.0f Hz: deepest cancellation %.1f dB now, %.1f dB after alignment.",
            c.lowerName, c.upperName, c.cornerHz, c.suggestion.notchBeforeDB, c.suggestion.notchAfterDB)
    }
}

/// Predicted sum before (grey) and after (accent) alignment, with the electrical target dashed.
private struct AlignmentSumPlot: View {
    let crossover: SpeakerRoutingAlignmentPlan.Crossover

    var body: some View {
        Canvas { context, size in
            let hz = crossover.gridHz
            guard hz.count > 1, let first = hz.first, let last = hz.last else { return }
            let curves = [crossover.beforeDB, crossover.afterDB, crossover.targetDB]
            let values = curves.flatMap { $0 }.filter { $0 > -150 }
            guard let top = values.max(), let low = values.min() else { return }
            let maxDB = top + 3, minDB = max(low - 3, maxDB - 40)
            func point(_ i: Int, _ db: Double) -> CGPoint {
                CGPoint(
                    x: size.width * log(hz[i] / first) / log(last / first),
                    y: size.height * (1 - (min(max(db, minDB), maxDB) - minDB) / (maxDB - minDB)))
            }
            func path(_ db: [Double]) -> Path {
                var p = Path()
                for i in hz.indices { i == 0 ? p.move(to: point(i, db[i])) : p.addLine(to: point(i, db[i])) }
                return p
            }
            context.stroke(path(crossover.beforeDB), with: .color(.gray), lineWidth: 1)
            context.stroke(path(crossover.targetDB), with: .color(.secondary), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
            context.stroke(path(crossover.afterDB), with: .color(.accentColor), lineWidth: 1.5)
        }
        .background(Color.primary.opacity(0.04))
        .accessibilityLabel("Predicted sum of \(crossover.lowerName) and \(crossover.upperName)")
    }
}
