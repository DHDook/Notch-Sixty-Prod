import SwiftUI

/// E25 S5: what the selected system's arrangement allows for the features a surface offers, from
/// `SystemCapabilityMatrix`. Empty (and so invisible) when the system has no arrangement.
struct SystemCapabilityNoteCard: View {
    let title: String
    let features: [SystemFeature]
    @ObservedObject var profiles: ProductProfileController
    var deviceChannelCount: Int = 0
    /// Adds the arrangement sentence and receiver advice (room advisor, profile summary).
    var includeArrangement = false
    @Environment(\.openUpmixer) private var openUpmixer

    private var rows: [SystemCapabilityText.Row] {
        SystemCapabilityText.rows(
            features, profile: profiles.selectedSystemProfile,
            deviceChannelCount: deviceChannelCount, subAwareQuietZone: FeatureFlags().isEnabled(.subAwareAnc),
            // E14 S3: the live setting (the page writes it through the engine), or "not in this build" with the flag off.
            upmixer: !FeatureFlags().isEnabled(.upmixer) ? .unreleased : (profiles.engine.playbackControlConfiguration.upmixEnabled ? .on : .off))
    }

    var body: some View {
        let rows = rows
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
                Text(title).font(DesignType.sectionTitle.font)
                if includeArrangement,
                   let a = SystemCapabilityText.arrangement(for: profiles.selectedSystemProfile, deviceChannelCount: deviceChannelCount) {
                    Text(SystemCapabilityText.arrangementSentence(a)).font(DesignType.caption.font).foregroundStyle(.secondary)
                    if a.bass.isDownstream {
                        Text(SystemCapabilityMatrix.receiverAdvice).font(DesignType.caption.font).foregroundStyle(.secondary)
                    }
                }
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    HStack(alignment: .firstTextBaseline, spacing: DesignSpacing.s.pt) {
                        Image(systemName: row.availability.isUsable ? "checkmark.circle" : "xmark.circle")
                            .foregroundStyle(row.availability.isUsable ? Color.green : Color.secondary)
                        VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
                            Text(row.feature.displayName).font(DesignType.label.font)
                            Text(row.availability.text).font(DesignType.caption.font).foregroundStyle(.secondary)
                            if case .unavailable(_, let fix?) = row.availability {
                                Text(fix).font(DesignType.caption.font).foregroundStyle(.secondary)
                            }
                            // E14 S3: the Speakers-tab upmixer row links to the page.
                            if row.feature == .upmixer, row.availability.isUsable, let openUpmixer {
                                Button("Open Upmixer") { openUpmixer() }
                                    .controlSize(.small)
                                    .accessibilityIdentifier("upmixer-open")
                            }
                        }
                    }
                }
            }
            .padding(DesignSpacing.l.pt)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: DesignRadius.medium.pt))
        }
    }
}
