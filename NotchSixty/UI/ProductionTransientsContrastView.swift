import Foundation
import SwiftUI

/// E38 S14: the words of the Transients & Contrast card (owner decisions of 8 Dec 2026), kept apart so tests read them.
enum TransientsContrastText {
    static let attacksHelp = "A transient shaper. Above 0 (Punch) the start of each note is raised, by as much as Range; below 0 (Soften) it is turned down. Punch and Contrast restore over-compressed masters; Soften tames sharp, clicky attacks."
    static let contrastHelp = "Brings back the swell between loud and quiet passages that heavy compression flattened. It raises a passage only when it is louder than the running level around it."
    /// E38 S19: the separation engine (Q31) adds about 120 ms of delay and is music only.
    static let separationLimits = "Punch and Contrast never make the sound quieter than the input; a safety ceiling removes lift instead of clipping. Soften can turn onsets down by up to Range. About 120 ms of latency while on, included in the lip-sync delay; music only, so it is off in Video mode and with the low-latency profile."

    static func limits(separation: Bool) -> String { separation ? separationLimits : limits }

    /// G66: the low band's Attacks amount cannot act below about a stage-B bin and a third, whatever the low crossover says.
    static func effectiveCornerLine(_ configuration: DynamicsRestoreConfiguration, sampleRate: Double) -> String {
        let effective = configuration.effectiveLowCornerHz(sampleRate: sampleRate)
        guard effective > configuration.lowCornerHz + 0.5 else { return "The low band acts from the low crossover." }
        return String(format: "At this sample rate the low band acts below about %.0f Hz, not at %.0f Hz.", effective, configuration.lowCornerHz)
    }

    static let limits = "Punch and Contrast never make the sound quieter than the input; a safety ceiling removes lift instead of clipping. Soften can turn onsets down by up to Range. About 1 ms of latency while on."

    /// The notice for the modules that are on and level the dynamics this one restores; empty when none is on.
    static func notices(for configuration: DynamicsConfiguration) -> [String] {
        let names = DynamicsRestoreConfiguration.conflictingModules(in: configuration)
        guard !names.isEmpty else { return [] }
        let list = names.count == 1 ? names[0] : names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
        let verb = names.count == 1 ? "is" : "are"
        let pronoun = names.count == 1 ? "It levels" : "They level"
        return ["\(list) \(verb) on. \(pronoun) the dynamics this module restores, so Punch and Contrast will add less."]
    }

    /// The average-lift line: how much louder the module makes the music on average, or why there is no figure.
    static func averageLiftLine(_ reading: UnifiedGraphRestoreReading?, isOn: Bool, isRunning: Bool) -> String {
        guard isOn else { return "Off." }
        guard isRunning, let reading else { return "Start processing to see the average lift." }
        if reading.engineKind == 1 {
            return String(format: "Average lift %+.1f dB, Contrast gain %+.1f dB", Double(reading.averageLiftDB), Double(reading.contrastGainDB))
        }
        return String(format: "Average lift %+.1f dB", Double(reading.averageLiftDB))
    }
}

/// E38 S14: the per-band lift meter and the average-lift line. Control plane: it polls the stage's readback about 8 times a second.
struct ProductionTransientsContrastMeter: View {
    var engine: AudioIOEngine
    let isOn: Bool
    @State private var reading: UnifiedGraphRestoreReading?

    private static let bandNames = ["Low", "Mid", "High"]
    /// The meter spans a soften of -12 dB to a lift of +12 dB.
    private static let span = 12.0

    var body: some View {
        GroupBox("Live Status") {
            VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
                ForEach(0..<3, id: \.self) { band in
                    bandRow(band)
                }
                Text(TransientsContrastText.averageLiftLine(reading, isOn: isOn, isRunning: engine.lifecycleState == .running))
                    .font(DesignType.caption.font).foregroundStyle(.secondary)
                    .accessibilityIdentifier("dynamics.transientsContrast.averageLift")
            }
            .padding(.vertical, DesignSpacing.xs.pt)
        }
        .task(id: isOn) {
            while !Task.isCancelled {
                reading = isOn ? engine.restoreReading() : nil
                try? await Task.sleep(for: .milliseconds(125))
            }
        }
    }

    private func bandRow(_ band: Int) -> some View {
        let now = Double(reading?.liftNowDB[band] ?? 0)
        return HStack(spacing: DesignSpacing.s.pt) {
            Text(Self.bandNames[band]).font(DesignType.caption.font).foregroundStyle(.secondary)
                .frame(width: 36, alignment: .leading)
            GeometryReader { proxy in
                let centre = proxy.size.width / 2
                let length = min(abs(now) / Self.span, 1) * centre
                ZStack(alignment: .leading) {
                    Capsule().fill(.quaternary)
                    Rectangle().fill(now >= 0 ? Color.accentColor : Color.orange)
                        .frame(width: length, height: proxy.size.height)
                        .offset(x: now >= 0 ? centre : centre - length)
                }
                .clipShape(Capsule())
            }
            .frame(height: 8)
            Text(String(format: "%+.1f dB", now))
                .font(.system(.caption, design: .monospaced)).monospacedDigit().frame(width: 64, alignment: .trailing)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(Self.bandNames[band]) band lift")
        .accessibilityValue(String(format: "%.1f decibels", now))
    }
}
