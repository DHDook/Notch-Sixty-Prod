import SwiftUI

/// E33 S27 (G52): the Length picker, the accuracy readout and the "needs a longer length" warning on the details line
/// under the Phase picker (E38 S56), shown in Linear phase mode with the Equalizer enhancements on. The text comes from `EQLinearPhaseLengthReadout`, a
/// plain value the tests check without a view.
struct EQLinearPhaseLengthReadout: Equatable {
    /// "Delay 85 ms", or nil when the design for the current length has not landed yet.
    var delayText: String
    /// How closely the result follows the drawn curve, or nil while the design is pending.
    var accuracyText: String?
    /// A narrow band needs a longer length than the one chosen, or the design misses the curve by more than a dB.
    var warning: String?
    var suggested: EQLinearPhaseLength
    /// E38 S56: the short forms the details line shows; the full sentences stay in the tooltips.
    var shortAccuracyText: String? = nil
    var shortWarning: String? = nil

    static let accuracyWarningDB = 1.0

    static func make(
        length: EQLinearPhaseLength, bands: [EQBand], sampleRate: Double, info: EQLinearPhaseDesignInfo?
    ) -> EQLinearPhaseLengthReadout {
        let delayFrames = length.groupDelayFrames(sampleRate: sampleRate)
        let delayMs = Double(delayFrames) / max(sampleRate, 1) * 1_000
        let landed = info.flatMap { $0.groupDelayFrames == delayFrames ? $0 : nil }
        let bandwidth = EQLinearPhaseLength.narrowestBandwidthHz(bands)
        let suggested = EQLinearPhaseLength.suggested(narrowestBandwidthHz: bandwidth, sampleRate: sampleRate)
        var warning: String?
        var shortWarning: String?
        if let bandwidth, suggested != length,
           Double(delayFrames) < Double(suggested.groupDelayFrames(sampleRate: sampleRate)) {
            let width = bandwidth.formatted(.number.precision(.fractionLength(0)))
            shortWarning = "Too short for a narrow band"
            warning = "A band about \(width) Hz wide needs a longer length to be followed closely. Suggested: \(suggested.displayName)."
        } else if let landed, landed.maxErrorDB > accuracyWarningDB {
            shortWarning = "Off the curve by up to "
                + "\(landed.maxErrorDB.formatted(.number.precision(.fractionLength(1)))) dB"
            warning = "The result differs from the drawn curve by up to "
                + "\(landed.maxErrorDB.formatted(.number.precision(.fractionLength(1)))) dB."
        }
        return EQLinearPhaseLengthReadout(
            delayText: "Delay \(delayMs.formatted(.number.precision(.fractionLength(delayMs < 100 ? 1 : 0)))) ms",
            accuracyText: landed.map {
                "Follows the drawn curve within \($0.maxErrorDB.formatted(.number.precision(.fractionLength(1)))) dB"
            },
            warning: warning,
            suggested: suggested,
            shortAccuracyText: landed.map { "within \($0.maxErrorDB.formatted(.number.precision(.fractionLength(1)))) dB" },
            shortWarning: shortWarning)
    }
}

struct EQLinearPhaseLengthControl: View {
    let engine: AudioIOEngine
    let configuration: StereoEQConfiguration
    let sampleRate: Double
    /// E38 S56: a narrow page drops the delay and accuracy first, then the warning's words; both stay in the tooltips.
    var showsSecondary = true
    var showsWarningText = true
    let choose: @MainActor @Sendable (EQLinearPhaseLength) -> Void

    var body: some View {
        let readout = EQLinearPhaseLengthReadout.make(
            length: configuration.linearPhaseLength, bands: configuration.editableBands, sampleRate: sampleRate,
            info: engine.linearPhaseDesignInfo)
        let figures = [readout.delayText, readout.accuracyText].compactMap { $0 }.joined(separator: ". ")
        HStack(spacing: DesignSpacing.s.pt) {
            Picker("Length", selection: Binding(get: { configuration.linearPhaseLength }, set: choose)) {
                ForEach(EQLinearPhaseLength.allCases) { length in Text(length.displayName).tag(length) }
            }
            .pickerStyle(.menu)
            .fixedSize()
            .help(figures)
            .accessibilityLabel("Linear phase length")
            if showsSecondary {
                Text([readout.delayText, readout.shortAccuracyText].compactMap { $0 }.joined(separator: " · "))
                    .font(DesignType.caption.font.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
                    .help(figures)
                    .accessibilityLabel(figures)
            }
            if let warning = readout.warning {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                    if showsWarningText, let short = readout.shortWarning {
                        Text(short).lineLimit(1).fixedSize()
                    }
                }
                .font(DesignType.caption.font)
                .foregroundStyle(StatusLevel.attention.color)
                .help(warning)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(warning)
                .accessibilityIdentifier("eq.linearPhase.warning")
                .layoutProbe("eq.warning")
                if readout.suggested != configuration.linearPhaseLength {
                    Button("Use \(readout.suggested.displayName)") { choose(readout.suggested) }
                        .buttonStyle(.link)
                        .font(DesignType.caption.font)
                        .fixedSize()
                }
            }
        }
    }
}
