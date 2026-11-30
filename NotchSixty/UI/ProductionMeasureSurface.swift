import SwiftUI

/// E12 S18 part 2: what a calibration workspace shows when the System area's single capture place is on
/// (`e12.system-pages`). `full` is the old page with its own capture steps (flag off, and the guided flow's
/// own screens); `captureOnly` is the capture half, hosted on the Measure tab; `designOnly` is the rest, hosted
/// on the Calibrate tab behind a `MeasurementSourceOffer`. Both halves drive the same controllers, so the
/// E24 S2b playback-idle rule of each path is unchanged.
enum CalibrationWorkspaceMode: Equatable {
    case full
    case captureOnly
    case designOnly
    /// E12 S18 part 3: the Speaker Optimizer, whole-speaker characterization and verification repeat captures.
    case tuningCapture

    var showsCapture: Bool { self == .full || self == .captureOnly }
    var showsTuning: Bool { self == .full || self == .tuningCapture }
    /// E12 S18 part 4 (G131): the PEQ and FIR apply, verify and rollback cards sit with the design, on Calibrate > Alignment.
    var showsTuningApply: Bool { self == .full || self == .designOnly }
    var showsDesign: Bool { self == .full || self == .designOnly }
}

/// The three captures on the Measure tab (flag on).
enum ProductionMeasureSection: String, CaseIterable, Identifiable, Hashable {
    case speakerLab
    case positions
    case campaign
    case speakerTuning

    var id: String { rawValue }

    var title: String {
        switch self {
        case .speakerLab: return "Speaker lab"
        case .positions: return "Listening positions"
        case .campaign: return "Speaker campaign"
        case .speakerTuning: return "Speaker tuning"
        }
    }

    /// One line under the picker saying which Calibrate step reads this capture.
    var usedBy: String {
        switch self {
        case .speakerLab: return "Per-speaker sweeps and analysis. Results are stored with the profile."
        case .positions: return "Positions kept here feed Calibrate > Bass and correction."
        case .campaign: return "Seat and speaker sweeps captured here feed Calibrate > Alignment."
        case .speakerTuning: return "Baseline and whole-speaker captures. Calibrate > Alignment reviews, applies and verifies from them."
        }
    }
}

/// "Use measurements" or "Measure now" at the top of an Alignment or Bass and correction page.
/// The capture itself lives on the Measure tab; "Measure now" opens it.
struct MeasurementSourceOffer: View {
    let title: String
    /// What the shared store holds, for example "3 positions kept". Nil when it holds nothing.
    let stored: String?
    /// Why measuring is not possible right now (the controller's readiness reason), shown under the button.
    let readiness: MeasurementReadiness
    var playbackNotice: String?
    var busy = false
    let useMeasurements: () -> Void
    let measureNow: () -> Void
    @State private var used = false

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
                Text(title).font(DesignType.sectionTitle.font)
                if let stored {
                    Label(stored, systemImage: "tray.full")
                        .font(DesignType.label.font)
                        .accessibilityIdentifier("measurement.offer.stored")
                } else {
                    Label("Nothing measured yet for this system.", systemImage: "tray")
                        .font(DesignType.label.font)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("measurement.offer.empty")
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: DesignSpacing.m.pt) { buttons }
                    VStack(alignment: .leading, spacing: DesignSpacing.s.pt) { buttons }
                }
                if used, stored != nil {
                    Text("Using the stored measurements.")
                        .font(DesignType.caption.font)
                        .foregroundStyle(.secondary)
                }
                MeasurementReadinessNote(readiness: readiness, playbackNotice: playbackNotice)
            }
            .padding(DesignSpacing.s.pt)
        }
    }

    @ViewBuilder private var buttons: some View {
        Button("Use measurements") {
            used = true
            useMeasurements()
        }
        .buttonStyle(.glassProminent)
        .disabled(stored == nil || busy)
        .accessibilityIdentifier("measurement.offer.use")
        Button("Measure now", action: measureNow)
            .buttonStyle(.glass)
            .accessibilityIdentifier("measurement.offer.measureNow")
    }
}

/// The Measure tab with `e12.system-pages` on: one picker over the three captures.
struct ProductionMeasureSurfaceView: View {
    @ObservedObject var navigation: ProductionNavigation
    let speakerLab: AnyView
    let positions: AnyView
    let campaign: AnyView
    let speakerTuning: AnyView

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
                Picker("Measure", selection: $navigation.measureSection) {
                    ForEach(ProductionMeasureSection.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                Text(navigation.measureSection.usedBy)
                    .font(DesignType.caption.font)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, DesignSpacing.xl.pt)
            .padding(.vertical, DesignSpacing.s.pt)
            Divider()
            switch navigation.measureSection {
            case .speakerLab: speakerLab
            case .positions: positions
            case .campaign: campaign
            case .speakerTuning: speakerTuning
            }
        }
    }
}

extension ProductionNavigation {
    /// "Measure now": opens the Measure tab on the capture that feeds the page the user is on.
    func openMeasure(_ section: ProductionMeasureSection) {
        measureSection = section
        systemTab = .measure
    }
}
