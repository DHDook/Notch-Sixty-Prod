import SwiftUI

// E36 S13: separate drivers play only through the virtual audio driver. The refusal offers to turn it on; there is no
// link to the driver here (the one in Settings stays the only one).

/// The action beside a refusal: turn the installed driver on, or say that it is an optional add-on.
struct DriverOfferView: View {
    @ObservedObject var model: AudioInputPathModel

    static let turnOnTitle = "Turn the Driver On"

    static func note(_ status: DriverStatus) -> String {
        "The virtual audio driver is an optional add-on. \(AudioInputPathPresentation(status: status).headline)."
    }

    var body: some View {
        if model.selectedPath == .virtualDriver {
            if let waiting = model.waitingMessage { caption(waiting) }
        } else if model.status.isUsable {
            Button(Self.turnOnTitle) { model.select(.virtualDriver) }
                .controlSize(.small)
                .accessibilityIdentifier("turn-driver-on")
        } else {
            caption(Self.note(model.status))
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

/// Above every page while the current settings hold separate drivers and the driver is not carrying the audio.
struct SeparateDriversBanner: View {
    let engine: AudioIOEngine
    @ObservedObject var profiles: ProductProfileController
    @ObservedObject var model: AudioInputPathModel

    /// Nil hides the banner. The stored-crossover banner comes first; its crossover is not in the engine yet.
    static func text(engine: AudioIOEngine, model: AudioInputPathModel) -> String? {
        guard model.selectedPath != .virtualDriver || model.waitingMessage != nil,
              let uid = engine.separateDriverOutputUIDs.sorted().first else { return nil }
        return SeparateDriversNeedDriverError(
            outputName: engine.outputDevices.first { $0.uid == uid }?.name ?? uid,
            driverInstalled: model.status.isUsable).errorDescription
    }

    var body: some View {
        if profiles.storedCrossoverBlock == nil, let text = Self.text(engine: engine, model: model) {
            VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
                Label(text, systemImage: "exclamationmark.shield.fill")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                DriverOfferView(model: model)
            }
            .padding(10)
            .background(Color.orange.opacity(0.25))
            .accessibilityIdentifier("separate-drivers-banner")
        }
    }
}

extension EnvironmentValues {
    /// Set by the root view so a page deep in the hierarchy can offer the driver; nil in hosted tests of a single page.
    @Entry var audioInputPath: AudioInputPathModel?
}
