import SwiftUI

/// E30 S3 (`e30.everyday`): the correction's age, the stale note (only when the reminder is on) and the reminder
/// interval. Never modal and never changes sound.
struct RoomCorrectionFreshnessRow: View {
    let summary: RoomCorrectionCalibrationSummary
    @ObservedObject var profiles: ProductProfileController
    @AppStorage(CorrectionFreshnessSettings.defaultsKey,
        store: ProductProcessEnvironment.preferences)
    private var months = 0

    var body: some View {
        let report = CorrectionFreshness.report(
            summary: summary, current: MeasurementContext(stamp: profiles.currentCalibrationStamp()),
            intervalMonths: CorrectionFreshnessSettings.choices.contains(months) ? months : 0)
        VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: DesignSpacing.m.pt) { row(report) }
                VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) { row(report) }
            }
            if let note = report.note {
                Text(note).font(DesignType.caption.font).foregroundStyle(StatusLevel.attention.color).selectableText(note)
            }
        }
    }

    @ViewBuilder private func row(_ report: CorrectionFreshnessReport) -> some View {
        if let age = report.ageText { Text(age).foregroundStyle(.secondary) }
        Text("Remind me to measure again").foregroundStyle(.secondary)
        Picker("Remind me to measure again", selection: $months) {
            ForEach(CorrectionFreshnessSettings.choices, id: \.self) { Text(CorrectionFreshnessSettings.label($0)).tag($0) }
        }
        .labelsHidden()
        .frame(width: 120)
    }
}
