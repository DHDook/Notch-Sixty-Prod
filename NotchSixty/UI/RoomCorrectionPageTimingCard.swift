import SwiftUI

// E38 S7 (I3, design note 4): the "Correct" picker on the Room Correction design card, the reason a kind is not
// available, and the selected lane design's latency and group-delay graph. Main-actor views over value types; the
// design itself is `RoomCorrectionProjectController.generateKindDesign`.

struct RoomCorrectionCorrectKindPicker: View {
    @Binding var kind: RoomCorrectionDesignKind
    let availability: [(kind: RoomCorrectionDesignKind, reason: String?)]
    let notice: String?

    private var reasons: [String] {
        availability.compactMap { entry in entry.reason.map { "\(entry.kind.title): \($0)" } }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
            HStack(spacing: DesignSpacing.m.pt) {
                Text("Correct").foregroundStyle(.secondary)
                Picker("Correct", selection: $kind) {
                    ForEach(availability, id: \.kind) { entry in
                        Text(entry.kind.title).tag(entry.kind)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
                .accessibilityIdentifier("room-correction-correct-kind")
            }
            if let reason = availability.first(where: { $0.kind == kind })?.reason {
                Label(reason, systemImage: "info.circle")
                    .font(DesignType.caption.font)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if kind == .timingOnly {
                Text("Timing only keeps the tone of your own EQ and corrects only the arrival of each frequency.")
                    .font(DesignType.caption.font)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let notice {
                Label(notice, systemImage: "exclamationmark.triangle")
                    .font(DesignType.caption.font)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// The selected lane design: its kind, added latency and (timing graph) group delay. A lane design has no per-seat
/// prediction; it is checked at every output rate when it is designed and again when it is applied (G22).
struct RoomCorrectionLaneDesignSummary: View {
    let design: RoomCorrectionDesign

    var body: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
            HStack(spacing: DesignSpacing.m.pt) {
                Label(design.effectiveKind.title, systemImage: "waveform.path")
                    .font(DesignType.label.font.bold())
                if let latency = RoomCorrectionPageTimingPresentation.latencyMilliseconds(design) {
                    Text("Adds up to \(Int(latency.rounded())) ms of delay")
                        .font(DesignType.caption.font.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            Text("This design is checked at every output rate when it is made and again when you deploy it. "
                + "It has no per-position prediction.")
                .font(DesignType.caption.font)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if design.effectiveKind == .timingOnly,
               let series = RoomCorrectionPageTimingPresentation.groupDelay(design) {
                Text("Group delay the correction adds").font(DesignType.caption.font.weight(.semibold))
                RoomCorrectionDiagnosticLineChart(
                    series: series, xAxis: .logFrequency, yRange: nil, timeWindowMilliseconds: nil, yLabel: "ms")
                    .frame(maxWidth: .infinity)
            }
        }
    }
}
