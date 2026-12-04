import SwiftUI

/// E24 S2: the reason text every disabled measure button shows, plus the notice that a measure
/// path stopped playback. Shared by the setup wizard, Room Correction, multichannel calibration
/// and the Speaker Lab.
struct MeasurementReadinessNote: View {
    let readiness: MeasurementReadiness
    var playbackNotice: String?

    var body: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
            if let reason = readiness.reason {
                Label(reason, systemImage: "exclamationmark.circle")
                    .font(DesignType.caption.font)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("measurement.readiness.reason")
            }
            if let playbackNotice {
                Label(playbackNotice, systemImage: "speaker.slash")
                    .font(DesignType.caption.font)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("measurement.playback.notice")
            }
        }
    }
}


/// E24 S4: how many sweeps are played and averaged with rejection. Shared by the setup wizard and
/// Room Correction; the multichannel campaign reads the same setting.
struct SweepRepeatPicker: View {
    @Binding var repeatCount: Int
    var disabled = false

    var body: some View {
        Picker("Repeats", selection: $repeatCount) {
            ForEach(RoomCorrectionSweepSettings.allowedRepeatCounts, id: \.self) { count in
                Text(count == 1 ? "1 (no averaging)" : "\(count)").tag(count)
            }
        }
        .fixedSize()
        .disabled(disabled)
        .help("Each sweep is played this many times and averaged. Repeats that disagree are rejected. More repeats take longer and lower the noise.")
    }
}

/// One caption line under a measurement result: "3 of 4 repeats kept; repeat 2 rejected (low coherence)".
struct RepeatSummaryNote: View {
    let quality: RoomCorrectionMeasurementQuality

    var body: some View {
        if let summary = quality.repeatSummary {
            Text(summary)
                .font(DesignType.caption.font)
                .foregroundStyle((quality.rejectedRepeats ?? []).isEmpty ? Color.secondary : Color.orange)
        }
    }
}

/// E24 S13: "measuring it again" while a sweep with dropouts is retaken, then the warning when the retake dropped out too.
/// Shared by Room Correction, the multichannel campaign, the setup wizard, the Room Treatment way pass and BRIR capture.
struct MeasurementDropoutNote: View {
    @ObservedObject var watcher: MeasurementDropoutWatcher

    var body: some View {
        if let notice = watcher.notice {
            Label(notice, systemImage: "exclamationmark.triangle")
                .font(DesignType.caption.font)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("measurement.dropout.notice")
        }
    }
}
