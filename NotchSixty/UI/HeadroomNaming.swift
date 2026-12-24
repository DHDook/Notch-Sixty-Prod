import SwiftUI

// E38 S43: the three headroom figures under distinct names, each with one line on what it covers. Words and the link
// only; the figures are computed where they were before.

/// Names and coverage lines, each true to the calculation behind its figure.
enum HeadroomNaming {
    /// Equalizer page: `EQHeadroomPredictor` against the preamp and headroom attenuation.
    static let eq = "EQ headroom"
    static let eqLine = "Counts only this page's EQ boosts, against the preamp and headroom attenuation. "
        + "Imported FIR bands and processing outside the EQ are left out."
    /// Dynamics page, Outputs card: `HeadroomModel` over the published graph.
    static let output = "Output headroom"
    static let outputLine = "Worst case at each output for a full-scale input, counting EQ, room correction, crossover, "
        + "bass management, gains, software volume and what Quiet Zone or a room treatment adds. An output it cannot "
        + "fully count, such as one behind an Audio Unit rack, reads incomplete. The device's own volume is not counted."
    /// Meters page: `HeadroomAssistantController`, from the true peak at the program limiter (stereo sessions).
    static let measured = "Measured headroom"
    static let measuredLine = "Observe a loud passage: reads the true peak reaching the limiter and advises on Headroom "
        + "Attenuation. Counts both outputs, and only what plays. Stereo speaker sessions only."
    /// The output an observation's highest peak came from.
    static func outputName(_ lane: Int?) -> String {
        switch lane {
        case 0: return "Left"
        case 1: return "Right"
        default: return "—"
        }
    }
    static let outputLink = "See Output headroom"
}

private struct OpenOutputHeadroomKey: EnvironmentKey {
    static let defaultValue: (@MainActor @Sendable () -> Void)? = nil
}

extension EnvironmentValues {
    /// Set once at the root: shows the Dynamics page at its Output headroom card. nil: no link.
    var openOutputHeadroom: (@MainActor @Sendable () -> Void)? {
        get { self[OpenOutputHeadroomKey.self] }
        set { self[OpenOutputHeadroomKey.self] = newValue }
    }
}

extension View {
    /// The wiring of every "See Output headroom" link to the window's navigation.
    func outputHeadroomLinks(_ navigation: ProductionNavigation) -> some View {
        environment(\.openOutputHeadroom, { navigation.openOutputHeadroom() })
    }
}

/// The link from another headroom figure to the Output headroom one. Shown only while the Dynamics page has that card
/// (no card with output protection off, or on a headphone program session).
struct OutputHeadroomLink: View {
    var engine: AudioIOEngine
    var identifier: String
    @Environment(\.openOutputHeadroom) private var open

    var body: some View {
        if let open, !engine.outputProtectionLanes.isEmpty || engine.showsRoutedOutputHeadroom {
            Button(HeadroomNaming.outputLink) { open() }
                .buttonStyle(.link)
                .fixedSize()
                .help("Opens the Dynamics page at the fullest estimate, per output.")
                .accessibilityIdentifier(identifier)
        }
    }
}
