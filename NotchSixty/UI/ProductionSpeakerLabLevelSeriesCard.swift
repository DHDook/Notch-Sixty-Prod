import SwiftUI

/// E11 S12 (`e11.distortion-vs-level`): strings for the distortion-vs-level series, kept here so tests read the same text.
enum SpeakerLabLevelSeriesText {
    static func planSummary(_ rules: MeasurementCore.LevelSeriesRules) -> String {
        "\(dbfs(rules.startDBFS)) to \(dbfs(rules.capDBFS)) in \(Int(rules.stepDB.rounded())) dB steps; "
            + "stops at \(Int(rules.thdStopPercent.rounded())) % THD or \(Int(rules.compressionStopDB.rounded())) dB compression"
    }

    static func dbfs(_ value: Double) -> String { "\(Int(value.rounded())) dBFS" }

    static func outcome(_ report: SpeakerMeasurementLabLevelSeriesReport) -> String {
        guard report.finished else { return "In progress" }
        if let stop = report.stop {
            return "Stopped at \(dbfs(stop.levelDBFS)): \(stop.reason.displayText)"
        }
        return report.verdict?.reachedCap == true ? "Reached the \(dbfs(MeasurementCore.LevelSeriesRules.hardCapDBFS)) cap cleanly" : "Finished"
    }

    static func cleanLevel(_ report: SpeakerMeasurementLabLevelSeriesReport) -> String {
        guard report.finished else { return "Pending" }
        return report.cleanLevelDBFS.map(dbfs) ?? "None (the lowest step did not pass)"
    }

    /// E38 I15: "0.42 %", or "<= 0.05 %" when a product is under the noise floor (an upper bound, never a value).
    static let smpteNotMeasurableNote = "SMPTE IMD not measurable for this way: its pass band cannot hold the low tone and a high tone more than four times higher. DFD is reported instead."

    static let perDriverNote = "Per-driver series: played through the way's protected render at no more than -24 dBFS, stopping on THD only (compression is a whole-speaker measure); there is no multitone."

    static func twoTonePercent(_ result: MeasurementCore.TwoToneResult?, notMeasurable: Bool = false) -> String {
        if notMeasurable { return "not measurable" }
        guard let result else { return "–" }
        return String(format: result.totalIsUpperBound ? "<= %.2f %%" : "%.2f %%", result.totalPercent)
    }

    static let dfdUnmeasuredNote = "DFD: the upper third-order product is above 0.45 of the sample rate, so only the lower one is counted."

    static let sharedClockNote = "n/a: a shared-clock reference capture uses its own transport, which plays no multitone, so those steps report THD and compression only."

    static func offerMessage(_ offer: SpeakerMeasurementLabLevelSeriesProtection.Offer) -> String {
        var text = "Sets the \(offer.laneLabel) output's protection ceiling to \(dbfs(offer.ceilingDB))."
        if offer.turnsOnIndependent { text += " This turns on Independent per output." }
        if offer.needsLimiter { text += " The ceiling acts only while the program limiter is on; it stays off until you turn it on." }
        return text + " You can change it on the Dynamics page at any time."
    }
}

/// The card in the Speaker Lab for every series in the session. The offer is applied only through the confirmation.
struct ProductionSpeakerLabLevelSeriesCard: View {
    var engine: AudioIOEngine
    var session: SpeakerMeasurementLabSession
    /// E11 S12b (G6): continues a series that stopped at the protection ceiling (nil: no control).
    var clearProtectionStop: ((UUID) throws -> Void)?
    @State private var message: String?

    var body: some View {
        let reports = SpeakerMeasurementLabLevelSeriesEvaluator().reports(for: session)
        let lanes = engine.outputProtectionLanes
        GroupBox("Distortion vs level") {
            VStack(alignment: .leading, spacing: DesignSpacing.l.pt) {
                ForEach(reports, id: \.seriesID) { report in
                    SpeakerLabLevelSeriesReportView(
                        report: report,
                        offer: SpeakerMeasurementLabLevelSeriesProtection.offer(
                            for: report, dynamics: engine.dynamicsConfiguration, lanes: lanes),
                        accept: accept,
                        canClearStop: clearProtectionStop != nil && SpeakerMeasurementLabLevelSeriesProtection.canClearStop(
                            report, in: session, dynamics: engine.dynamicsConfiguration, lanes: lanes),
                        clearStop: { clear(report.seriesID) })
                }
                if let message {
                    Text(message)
                        .font(DesignType.caption.font)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(DesignSpacing.s.pt)
        }
    }

    private func clear(_ seriesID: UUID) {
        do {
            try clearProtectionStop?(seriesID)
            message = "The series is open again from the step that was above the ceiling."
        } catch {
            message = error.localizedDescription
        }
    }

    private func accept(_ offer: SpeakerMeasurementLabLevelSeriesProtection.Offer) {
        do {
            try engine.replaceDynamicsConfiguration(offer.applied(to: engine.dynamicsConfiguration))
            message = "\(offer.laneLabel) protection ceiling set to \(SpeakerLabLevelSeriesText.dbfs(offer.ceilingDB))."
        } catch {
            message = error.localizedDescription
        }
    }
}

/// One series: summary, per-step table, THD and multitone plots, and the offer button. Pure view of its inputs.
struct SpeakerLabLevelSeriesReportView: View {
    var report: SpeakerMeasurementLabLevelSeriesReport
    var offer: SpeakerMeasurementLabLevelSeriesProtection.Offer?
    var accept: (SpeakerMeasurementLabLevelSeriesProtection.Offer) -> Void
    var canClearStop = false
    var clearStop: () -> Void = {}
    @State private var confirming = false

    var body: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: DesignSpacing.xl.pt) { summaryItems }
                VStack(alignment: .leading, spacing: DesignSpacing.s.pt) { summaryItems }
            }
            stepTable
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: DesignSpacing.l.pt) { plots }
                VStack(alignment: .leading, spacing: DesignSpacing.l.pt) { plots }
            }
            if let offer {
                Button("Use \(SpeakerLabLevelSeriesText.dbfs(offer.ceilingDB)) as the \(offer.laneLabel) protection ceiling…") {
                    confirming = true
                }
                .confirmationDialog(
                    "Set the \(offer.laneLabel) protection ceiling?", isPresented: $confirming, titleVisibility: .visible
                ) {
                    Button("Set ceiling to \(SpeakerLabLevelSeriesText.dbfs(offer.ceilingDB))") { accept(offer) }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text(SpeakerLabLevelSeriesText.offerMessage(offer))
                }
            }
            if canClearStop {
                Button("Continue the series (the protection ceiling no longer stops it)", action: clearStop)
            }
            if report.steps.contains(where: { $0.dfd?.upperProductUnmeasured == true }) {
                Text(SpeakerLabLevelSeriesText.dfdUnmeasuredNote)
                    .font(DesignType.caption.font)
                    .foregroundStyle(.secondary)
            }
            if report.steps.contains(where: \.smpteNotMeasurable) {
                Text(SpeakerLabLevelSeriesText.smpteNotMeasurableNote)
                    .font(DesignType.caption.font)
                    .foregroundStyle(.secondary)
            }
            if report.perDriver {
                Text(SpeakerLabLevelSeriesText.perDriverNote)
                    .font(DesignType.caption.font)
                    .foregroundStyle(.secondary)
            }
            if report.steps.contains(where: \.sharedClockReference) {
                Text(SpeakerLabLevelSeriesText.sharedClockNote)
                    .font(DesignType.caption.font)
                    .foregroundStyle(.secondary)
            }
            Text("Measurement only: nothing here changes playback unless you accept the ceiling.")
                .font(DesignType.caption.font)
                .foregroundStyle(.secondary)
        }
        .padding(DesignSpacing.m.pt)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: DesignRadius.small.pt))
    }

    @ViewBuilder private var summaryItems: some View {
        item("Speaker", report.source.displayName)
        item("Result", SpeakerLabLevelSeriesText.outcome(report))
        item("Clean level", SpeakerLabLevelSeriesText.cleanLevel(report))
    }

    private var stepTable: some View {
        Grid(alignment: .leading, horizontalSpacing: DesignSpacing.l.pt, verticalSpacing: DesignSpacing.xs.pt) {
            GridRow {
                ForEach(["Level", "Captures", "Max THD", "Max compression", "Multitone D+N"]
                        + (hasTwoTone ? ["IMD (SMPTE)", "DFD"] : []), id: \.self) {
                    Text($0).font(DesignType.caption.font).foregroundStyle(.secondary)
                }
            }
            ForEach(report.steps, id: \.protocolID) { step in
                GridRow {
                    Text(SpeakerLabLevelSeriesText.dbfs(step.levelDBFS)).monospacedDigit()
                    Text(step.closed && step.captureCount == 0 ? "not played" : "\(step.captureCount) / \(step.repeatCount)")
                        .monospacedDigit()
                    Text(step.assessment.map { String(format: "%.2f %% at %.0f Hz", $0.maxTHDPercent, $0.maxTHDFrequencyHz) } ?? "–")
                        .monospacedDigit()
                    Text(compressionText(step)).monospacedDigit()
                    Text(step.multitone?.multitoneTotalDistortionAndNoisePercent.map { String(format: "%.2f %%", $0) }
                         ?? (step.sharedClockReference ? "n/a" : "–"))
                        .monospacedDigit()
                    if hasTwoTone {
                        Text(SpeakerLabLevelSeriesText.twoTonePercent(step.imd, notMeasurable: step.smpteNotMeasurable)).monospacedDigit()
                        Text(SpeakerLabLevelSeriesText.twoTonePercent(step.dfd)).monospacedDigit()
                    }
                }
                .font(DesignType.label.font)
            }
        }
    }

    /// Any step played the two-tone periods (`e38.imd` was on when it ran); the columns and plot exist only then.
    private var hasTwoTone: Bool { report.steps.contains { $0.imd != nil || $0.dfd != nil || $0.smpteNotMeasurable } }

    @ViewBuilder private var plots: some View {
        if hasTwoTone {
            SpeakerLabTwoToneLevelPlot(
                imd: report.steps.compactMap { step in step.imd.map { (step.levelDBFS, $0.totalPercent) } },
                dfd: report.steps.compactMap { step in step.dfd.map { (step.levelDBFS, $0.totalPercent) } })
        }
        SpeakerLabLevelCurvesPlot(
            title: "THD against frequency, per level",
            curves: report.steps.compactMap { step in
                step.thdFrequencyHz.isEmpty ? nil
                    : (step.levelDBFS, step.thdFrequencyHz, step.thdPercent.map { n60_measure_gain_to_db(max($0, 1e-6) / 100) })
            })
        SpeakerLabLevelCurvesPlot(
            title: "Multitone distortion and noise, per level",
            curves: report.steps.compactMap { step in
                guard let multitone = step.multitone, let frequency = multitone.multitoneFrequencyHz,
                      let level = multitone.multitoneDistortionAndNoiseDB else { return nil }
                return (step.levelDBFS, frequency, level)
            })
    }

    private func compressionText(_ step: SpeakerMeasurementLabLevelSeriesStepResult) -> String {
        guard let assessment = step.assessment, step.levelDBFS > (report.steps.first?.levelDBFS ?? 0),
              assessment.bandCompressionDB.contains(where: { $0 != nil }) else { return "–" }
        return String(format: "%.2f dB at %.0f Hz", assessment.maxCompressionDB, assessment.maxCompressionFrequencyHz)
    }

    private func item(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
            Text(label).font(DesignType.caption.font).foregroundStyle(.secondary)
            Text(value).font(DesignType.label.font.bold()).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A log-frequency plot of one dB curve per level (dB re the fundamental or the tones), 20 Hz to 20 kHz, 0 to -100 dB.
struct SpeakerLabLevelCurvesPlot: View {
    var title: String
    var curves: [(level: Double, frequencyHz: [Double], db: [Double])]

    private static let topDB = 0.0
    private static let bottomDB = -100.0
    private static let palette: [Color] = [.blue, .teal, .green, .orange, .red, .purple, .pink, .brown]

    var body: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
            Text(title).font(DesignType.caption.font).foregroundStyle(.secondary)
            Canvas { context, size in
                for db in stride(from: Self.topDB, through: Self.bottomDB, by: -20) {
                    let y = Self.y(db, size.height)
                    context.stroke(Path { $0.move(to: CGPoint(x: 0, y: y)); $0.addLine(to: CGPoint(x: size.width, y: y)) },
                                   with: .color(.secondary.opacity(0.2)))
                }
                for (index, curve) in curves.enumerated() {
                    var path = Path()
                    for (frequency, db) in zip(curve.frequencyHz, curve.db) where frequency >= 20 && frequency <= 20_000 {
                        let point = CGPoint(x: Self.x(frequency, size.width), y: Self.y(db, size.height))
                        if path.isEmpty { path.move(to: point) } else { path.addLine(to: point) }
                    }
                    context.stroke(path, with: .color(Self.palette[index % Self.palette.count]), lineWidth: 1.5)
                }
            }
            .frame(minWidth: 280, maxWidth: 560, minHeight: 160, maxHeight: 160)
            .background(.background.opacity(0.4), in: RoundedRectangle(cornerRadius: DesignRadius.small.pt))
            HStack(spacing: DesignSpacing.m.pt) {
                ForEach(Array(curves.enumerated()), id: \.offset) { index, curve in
                    Label(SpeakerLabLevelSeriesText.dbfs(curve.level), systemImage: "circle.fill")
                        .foregroundStyle(Self.palette[index % Self.palette.count])
                        .font(DesignType.caption.font)
                }
            }
        }
    }

    private static func x(_ frequency: Double, _ width: CGFloat) -> CGFloat {
        CGFloat(log10(frequency / 20) / 3) * width
    }

    private static func y(_ db: Double, _ height: CGFloat) -> CGFloat {
        let clamped = min(max(db, bottomDB), topDB)
        return CGFloat((topDB - clamped) / (topDB - bottomDB)) * height
    }
}

/// E38 I15: IMD % (SMPTE) and DFD % against level, log percent from 0.001 % to 100 %. Upper bounds plot at their value.
struct SpeakerLabTwoToneLevelPlot: View {
    var imd: [(level: Double, percent: Double)]
    var dfd: [(level: Double, percent: Double)]

    private static let bottomPercent = 0.001
    private static let topPercent = 100.0

    var body: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
            Text("IMD and DFD against level (percent)").font(DesignType.caption.font).foregroundStyle(.secondary)
            Canvas { context, size in
                let levels = (imd + dfd).map(\.level)
                guard let low = levels.min(), let high = levels.max() else { return }
                for decade in stride(from: -3, through: 2, by: 1) {
                    let y = Self.y(pow(10, Double(decade)), size.height)
                    context.stroke(Path { $0.move(to: CGPoint(x: 0, y: y)); $0.addLine(to: CGPoint(x: size.width, y: y)) },
                                   with: .color(.secondary.opacity(0.2)))
                }
                for (points, color) in [(imd, Color.blue), (dfd, Color.orange)] {
                    var path = Path()
                    for point in points {
                        let x = high > low ? CGFloat((point.level - low) / (high - low)) * size.width : size.width / 2
                        let p = CGPoint(x: x, y: Self.y(point.percent, size.height))
                        if path.isEmpty { path.move(to: p) } else { path.addLine(to: p) }
                    }
                    context.stroke(path, with: .color(color), lineWidth: 1.5)
                }
            }
            .frame(minWidth: 280, maxWidth: 560, minHeight: 160, maxHeight: 160)
            .background(.background.opacity(0.4), in: RoundedRectangle(cornerRadius: DesignRadius.small.pt))
            HStack(spacing: DesignSpacing.m.pt) {
                Label("IMD (SMPTE)", systemImage: "circle.fill").foregroundStyle(.blue).font(DesignType.caption.font)
                Label("DFD", systemImage: "circle.fill").foregroundStyle(.orange).font(DesignType.caption.font)
            }
        }
    }

    private static func y(_ percent: Double, _ height: CGFloat) -> CGFloat {
        let clamped = min(max(percent, bottomPercent), topPercent)
        let span = log10(topPercent / bottomPercent)
        return CGFloat(log10(topPercent / clamped) / span) * height
    }
}
