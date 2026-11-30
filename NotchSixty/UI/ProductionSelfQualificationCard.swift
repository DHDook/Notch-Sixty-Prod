import SwiftUI

/// E19 S12c-ui-b: the self-qualification steps on Active Acoustics > Room Treatment, behind `e19.self-qualification`. Five rows
/// (measure and design, check the design, untreated check, treated check, ask for approval), each with its state in words and,
/// where the user acts, one button. The treated check is the only step that turns the treatment on, for the measurement only, and
/// only when the user presses it. Rows reflow (`ViewThatFits`), so nothing forces the page wider.
struct ProductionSelfQualificationCard: View {
    @ObservedObject var flow: MIMOTreatmentSelfQualificationFlow

    var body: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
            Text("Self-qualification").font(DesignType.sectionTitle.font)
            Text("Qualify this setup yourself: Notch Sixty checks your measurements and design, then measures the treated result at each seat before it lets you arm. Programme audio stops while it measures.")
                .font(DesignType.caption.font).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ForEach(flow.steps) { line in row(line) }
            if !flow.evidenceSummary.isEmpty {
                VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
                    Text("Evidence so far").font(DesignType.label.font.bold())
                    ForEach(flow.evidenceSummary, id: \.self) {
                        Text($0).font(DesignType.caption.font).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityElement(children: .combine)
            }
            ForEach(flow.notes, id: \.self) { note in
                Label(note, systemImage: "exclamationmark.triangle").font(DesignType.caption.font)
                    .foregroundStyle(StatusLevel.attention.color).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(DesignSpacing.l.pt)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: DesignRadius.large.pt))
        .accessibilityIdentifier("acoustics.selfqualification.card")
    }

    private func row(_ line: MIMOTreatmentSelfQualificationFlow.Line) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: DesignSpacing.m.pt) {
                text(line)
                Spacer(minLength: DesignSpacing.m.pt)
                action(line)
            }
            VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
                text(line)
                action(line)
            }
        }
    }

    private func text(_ line: MIMOTreatmentSelfQualificationFlow.Line) -> some View {
        HStack(alignment: .top, spacing: DesignSpacing.s.pt) {
            Image(systemName: icon(line.status)).foregroundStyle(color(line.status)).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
                Text("\(line.step.rawValue + 1). \(line.step.title)").font(DesignType.label.font.bold())
                Text(line.detail).font(DesignType.caption.font).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(line.step.title): \(word(line.status)). \(line.detail)")
    }

    @ViewBuilder private func action(_ line: MIMOTreatmentSelfQualificationFlow.Line) -> some View {
        let idle = flow.running == nil
        switch line.step {
        case .measure:
            EmptyView()
        case .checkDesign:
            Button("Check design") { flow.checkDesign() }
                .disabled(!idle || line.status == .blocked || line.status == .failed)
                .accessibilityLabel("Check the design for self-qualification")
        case .untreatedCheck:
            Button(line.status == .running ? "Measuring" : "Start untreated check") { Task { await flow.takeUntreatedCheck() } }
                .disabled(!idle || line.status == .blocked)
                .accessibilityLabel("Take the untreated check at every seat")
        case .treatedCheck:
            if line.status == .running {
                Button("Stop") { flow.stopTreatedCheck() }.accessibilityLabel("Stop the treated check")
            } else {
                Button("Start treated check") { Task { await flow.takeTreatedCheck() } }
                    .disabled(!idle || line.status == .blocked)
                    .accessibilityLabel("Start the treated check. The treatment fades in for the measurement only")
            }
        case .permit:
            Button("Ask for approval") { flow.requestPermit() }
                .disabled(!idle || line.status == .blocked || line.status == .done)
                .accessibilityLabel("Ask for the approval that Arm needs")
        }
    }

    private func icon(_ status: MIMOTreatmentSelfQualificationFlow.Status) -> String {
        switch status {
        case .done: return "checkmark.circle.fill"
        case .failed: return "xmark.octagon"
        case .running: return "hourglass"
        case .ready: return "circle"
        case .blocked: return "circle.dashed"
        }
    }

    private func color(_ status: MIMOTreatmentSelfQualificationFlow.Status) -> Color {
        switch status {
        case .done: return StatusLevel.good.color
        case .failed: return StatusLevel.problem.color
        default: return .secondary
        }
    }

    private func word(_ status: MIMOTreatmentSelfQualificationFlow.Status) -> String {
        switch status {
        case .done: return "done"
        case .failed: return "needs attention"
        case .running: return "in progress"
        case .ready: return "ready"
        case .blocked: return "waiting for the earlier steps"
        }
    }
}
