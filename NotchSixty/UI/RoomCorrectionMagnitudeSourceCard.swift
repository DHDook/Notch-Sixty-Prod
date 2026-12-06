import SwiftUI

/// E38 S3 (design note 10): the Room Correction page's magnitude-source picker. "Sweep positions" is today's
/// behaviour; "Moving-mic average" uses the project's moving-mic pair above the sub split and the sweep positions
/// below it. Shown while the moving-mic entries are available and the library or the project holds a pair.
struct RoomCorrectionMagnitudeSourceCard: View {
    @ObservedObject var projects: RoomCorrectionProjectController
    /// Saved Left and Right moving-mic pairs, newest first (loaded off the view body by the page).
    var pairs: [(left: MeasurementRecord, right: MeasurementRecord)]
    var onError: (String?) -> Void = { _ in }

    static func shows(projects: RoomCorrectionProjectController, pairCount: Int) -> Bool {
        MovingMicCaptureLauncher.isAvailable && (projects.magnitudeSource != nil || pairCount > 0)
    }

    private var usesMovingMic: Binding<Bool> {
        Binding(
            get: { projects.magnitudeSource?.active == true },
            set: { active in
                do { try projects.setMagnitudeSourceActive(active); onError(nil) }
                catch { onError(error.localizedDescription) }
            })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
            Text("Correction source").font(DesignType.sectionTitle.font)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: DesignSpacing.m.pt) { picker; pairMenu }
                VStack(alignment: .leading, spacing: DesignSpacing.s.pt) { picker; pairMenu }
            }
            Text(summary)
                .font(DesignType.caption.font)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(projects.magnitudeSourceNotes, id: \.self) { note in
                Label(note, systemImage: "exclamationmark.triangle.fill")
                    .font(DesignType.caption.font)
                    .foregroundStyle(StatusLevel.attention.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(DesignSpacing.xl.pt)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: .rect(cornerRadius: DesignRadius.large.pt))
        .overlay {
            RoundedRectangle(cornerRadius: DesignRadius.large.pt, style: .continuous)
                .stroke(.quaternary, lineWidth: 0.5)
        }
    }

    private var picker: some View {
        Picker("Source", selection: usesMovingMic) {
            Text("Sweep positions").tag(false)
            Text(RoomCorrectionMagnitudeSource.displayName).tag(true)
        }
        .pickerStyle(.segmented)
        .fixedSize()
        .disabled(projects.magnitudeSource == nil)
        .accessibilityIdentifier("roomCorrection.magnitudeSource.picker")
    }

    private var pairMenu: some View {
        Menu(projects.magnitudeSource == nil ? "Choose a Moving-Mic Pair" : "Replace the Pair") {
            ForEach(pairs, id: \.left.id) { pair in
                Button(pair.left.name.replacingOccurrences(of: " · Left", with: "")) {
                    do { try projects.useMovingMicPair(left: pair.left, right: pair.right); onError(nil) }
                    catch { onError(error.localizedDescription) }
                }
            }
        }
        .fixedSize()
        .disabled(pairs.isEmpty)
    }

    private var summary: String {
        guard let source = projects.magnitudeSource else {
            return "Choose a saved moving-mic pair to correct from an average over the listening area."
        }
        guard source.active else { return "Designs use the sweep positions. The moving-mic pair is kept." }
        let split = projects.magnitudeSourceSplit
        let band = String(format: "usable %.0f Hz to %.1f kHz", source.usableLowHz, source.usableHighHz / 1000)
        if projects.positions.isEmpty, !split.hasSubwoofer {
            return "Designs use the moving-mic average over the whole band (\(band)). Minimum-phase only: mixed-phase "
                + "and joint-bass designs need sweep positions."
        }
        return String(format: "Designs use the moving-mic average above %.0f Hz and the sweep positions below it, "
                      + "joined over one octave (%@). Magnitude only: phase and timing still come from the sweeps.",
                      split.frequencyHz, band)
    }
}
