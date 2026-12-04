import SwiftUI

// E8 `e8/drift-meter`: the measure-only drift meter card, shown on the Routing editor next to the clock check warning and
// on the Hardware Acceptance workspace. Behind `e8.drift-meter`. It reads Core Audio clock time stamps about once a
// second and changes nothing.

/// What the card shows per row; kept apart from the view so tests can read it.
enum ClockDriftRowText {
    static func value(_ state: ClockDriftRow.State) -> String {
        switch state {
        case .reference: return "Reference"
        case .measured(let ppm, let band): return String(format: "%+.1f ppm, %@", ppm, band.label)
        case .settling: return "Measuring"
        case .notRunning: return "Not running, no clock reading"
        case .unavailable: return "Unavailable"
        case .noReference: return "Reference device gave no reading"
        }
    }

    static func color(_ state: ClockDriftRow.State) -> Color {
        switch state {
        case .measured(_, let band):
            switch band {
            case .green: return StatusLevel.good.color
            case .amber: return StatusLevel.attention.color
            case .red: return StatusLevel.problem.color
            }
        default: return .secondary
        }
    }
}

struct ProductionClockDriftCard: View {
    var engine: AudioIOEngine
    @StateObject private var ownMeter: ClockDriftMeter
    /// E37 S5: the Routing editor shares one meter between this card and the clock doctor (no second poller). With
    /// `e37.clock-sync` on the doctor polls it and this card only reads.
    private let shared: ClockDriftMeter?
    private var meter: ClockDriftMeter { shared ?? ownMeter }

    /// Tests supply the device list; production (nil) derives it from the engine's routing and output profile.
    private let targetsOverride: (() -> (devices: [ClockDriftDevice], referenceUID: String?))?

    init(
        engine: AudioIOEngine, source: DeviceClockSource = CoreAudioDeviceClockSource(),
        sharedMeter: ClockDriftMeter? = nil,
        targetsOverride: (() -> (devices: [ClockDriftDevice], referenceUID: String?))? = nil
    ) {
        self.engine = engine
        self.targetsOverride = targetsOverride
        shared = sharedMeter
        _ownMeter = StateObject(wrappedValue: ClockDriftMeter(source: source))
    }

    /// The UIDs of every device the current routing and output profile send audio to.
    private func usedUIDs() -> [String] {
        var uids: [String] = []
        if let routing = engine.speakerRoutingConfiguration, routing.enabled {
            for speaker in routing.speakers { uids += SpeakerRoutingConfiguration.deviceUIDs(of: speaker) }
        }
        if let profile = engine.outputDeviceProfileConfiguration, profile.enabled {
            uids += profile.speakerAssignments.map(\.destination.deviceUID)
            uids += profile.subwooferAssignments.map(\.destination.deviceUID)
        }
        return uids
    }

    private func refresh() {
        if shared != nil, FeatureFlags().isEnabled(.clockSync) { return }
        let targets = targetsOverride?() ?? ClockDriftTargets.resolve(
            outputDevices: engine.outputDevices, usedUIDs: usedUIDs(),
            referenceUID: engine.outputDeviceProfileConfiguration?.referenceDeviceUID,
            selectedUID: engine.selectedOutputDevice?.uid)
        meter.configure(devices: targets.devices, referenceUID: targets.referenceUID)
        meter.poll()
    }

    var body: some View {
        DriftRowsView(meter: meter)
            .task {
                guard FeatureFlags().isEnabled(.driftMeter) else { return }
                while !Task.isCancelled {
                    refresh()
                    try? await Task.sleep(for: .seconds(1))
                }
            }
    }
}

private struct DriftRowsView: View {
    @ObservedObject var meter: ClockDriftMeter

    var body: some View {
        Group {
            if FeatureFlags().isEnabled(.driftMeter), meter.rows.count >= 2 {
                GroupBox("Clock drift (read only)") {
                    VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
                        ForEach(meter.rows) { row in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(row.name).font(DesignType.label.font)
                                Text(ClockDriftRowText.value(row.state))
                                    .font(DesignType.caption.font)
                                    .foregroundStyle(ClockDriftRowText.color(row.state))
                            }
                            .accessibilityElement(children: .combine)
                        }
                        Text(ClockDriftMeter.honestyNote)
                            .font(DesignType.caption.font).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }
}
