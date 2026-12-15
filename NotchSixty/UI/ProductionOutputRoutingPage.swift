import SwiftUI

// E39 S2 (design note 8): the Output Routing page, Devices and Speakers parts, stacked vertically (Connections arrives in
// S3). Shown on the System area behind `e39.multi-dac`. It edits the shared `OutputSetupDocument` through
// `OutputRoutingPageModel`; it keeps no copy of the setup. Control rows reflow with `ViewThatFits`, so no row needs
// horizontal scrolling at 1,280 pt (AGENTS.md section 13).

struct ProductionOutputRoutingPage: View {
    @ObservedObject var model: OutputRoutingPageModel
    let devices: [AudioOutputDevice]

    @State private var newType: OutputSpeakerType = .fullRange
    @State private var newPosition: OutputSpeakerPosition = .left

    var body: some View {
        ProductionPageContainer {
            VStack(alignment: .leading, spacing: DesignSpacing.l.pt) {
                Text("Build one output from up to \(OutputGroup.maxMembers) devices with one clock leader, then describe the speakers on it.")
                    .font(DesignType.label.font)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if model.document == nil {
                    Text("Choose an output device first.")
                        .foregroundStyle(.secondary)
                } else {
                    devicesPart
                    speakersPart
                }
                if let error = model.errorText {
                    Text(error)
                        .font(DesignType.label.font)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .onAppear { model.reload(devices: devices) }
        .onChange(of: devices) { _, new in model.reload(devices: new) }
    }

    // MARK: Devices

    private var devicesPart: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
                Text("Devices").font(DesignType.sectionTitle.font)
                if let warning = model.rateWarning {
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .font(DesignType.label.font)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                } else if let group = model.group, !group.isSingleDevice, case .success(let rate)? = model.rateResult {
                    Text("Common sample rate: \(Self.rateText(rate)). Devices never resample to match each other.")
                        .font(DesignType.caption.font)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let group = model.group, !group.isSingleDevice, !model.allShareLeaderClock {
                    Text("Some devices run their own clock and follow the leader. Quiet Zone and live MIMO need every device on one clock.")
                        .font(DesignType.caption.font)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(model.deviceRows) { row in deviceRow(row) }
                Text("The clock leader sets the group's clock. Playback follows the selected output until group playback is switched on.")
                    .font(DesignType.caption.font)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(DesignSpacing.xs.pt)
        }
    }

    private func deviceRow(_ row: OutputRoutingPageModel.DeviceRow) -> some View {
        VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
            HStack(spacing: DesignSpacing.s.pt) {
                Image(systemName: row.connected ? "circle.fill" : "circle")
                    .foregroundStyle(row.connected ? .green : .secondary)
                    .accessibilityLabel(row.connected ? "Connected" : "Not connected")
                Text(row.name).font(DesignType.body.font).lineLimit(2)
                if row.isLeader { Text("Leader").font(DesignType.caption.font).foregroundStyle(.secondary) }
                Spacer(minLength: 0)
            }
            Text("\(row.detectedChannels) channels · \(row.ratesText) · \(row.clockText)")
                .font(DesignType.caption.font)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if row.inGroup {
                Text("Drift: \(row.driftText) · Delay: \(row.delayText)")
                    .font(DesignType.caption.font)
                    .foregroundStyle(.secondary)
            }
            controls(for: row)
        }
        .padding(.vertical, DesignSpacing.xs.pt)
    }

    @ViewBuilder
    private func controls(for row: OutputRoutingPageModel.DeviceRow) -> some View {
        if row.inGroup {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: DesignSpacing.m.pt) { groupControls(row) }
                VStack(alignment: .leading, spacing: DesignSpacing.s.pt) { groupControls(row) }
            }
        } else {
            Button("Add to output") { model.addDevice(row.uid) }
                .accessibilityLabel("Add \(row.name) to the output")
        }
    }

    @ViewBuilder
    private func groupControls(_ row: OutputRoutingPageModel.DeviceRow) -> some View {
        Stepper(
            "Channels in use: \(row.channelsInUse)",
            value: Binding(get: { row.channelsInUse }, set: { model.setChannelsInUse(row.uid, $0) }),
            in: 1...max(1, row.detectedChannels > 0 ? row.detectedChannels : 64))
            .fixedSize()
        if !row.isLeader {
            Button("Make clock leader") { model.setLeader(row.uid) }
                .accessibilityLabel("Make \(row.name) the clock leader")
            Button("Remove") { model.removeDevice(row.uid) }
                .accessibilityLabel("Remove \(row.name) from the output")
        }
    }

    // MARK: Speakers

    private var speakersPart: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
                Text("Speakers").font(DesignType.sectionTitle.font)
                if model.arrangementBacked {
                    Text("Subwoofers are edited here. The main speakers follow the speaker layout in Full setup.")
                        .font(DesignType.label.font)
                        .foregroundStyle(.secondary)
                }
                ForEach(model.speakerRows) { row in speakerRow(row) }
                if model.speakerRows.isEmpty {
                    Text("No speakers yet.").font(DesignType.label.font).foregroundStyle(.secondary)
                }
                if model.canEditSpeakers { addSpeakerRow }
            }
            .padding(DesignSpacing.xs.pt)
        }
    }

    private func speakerRow(_ row: OutputRoutingPageModel.SpeakerRow) -> some View {
        VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
            Text("\(row.name) · \(row.type?.title ?? "Custom") · \(row.position?.title ?? "Custom")")
                .font(DesignType.body.font)
                .fixedSize(horizontal: false, vertical: true)
            Text(row.wiringText)
                .font(DesignType.caption.font)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if model.canEditSpeakers, let type = row.type, let position = row.position,
               !model.arrangementBacked || type == .subwoofer {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: DesignSpacing.m.pt) { rowControls(row, type, position) }
                    VStack(alignment: .leading, spacing: DesignSpacing.s.pt) { rowControls(row, type, position) }
                }
            }
        }
        .padding(.vertical, DesignSpacing.xs.pt)
    }

    @ViewBuilder
    private func rowControls(
        _ row: OutputRoutingPageModel.SpeakerRow, _ type: OutputSpeakerType, _ position: OutputSpeakerPosition
    ) -> some View {
        if !model.arrangementBacked {
            Picker("Type", selection: Binding(
                get: { type }, set: { model.changeSpeaker(row.id, type: $0, position: $0.allowedPositions.contains(position) ? position : $0.allowedPositions[0]) })
            ) {
                ForEach(OutputSpeakerType.allCases) { Text($0.title).tag($0) }
            }
            .frame(maxWidth: 260)
            Picker("Position", selection: Binding(
                get: { position }, set: { model.changeSpeaker(row.id, type: type, position: $0) })
            ) {
                ForEach(type.allowedPositions) { Text($0.title).tag($0) }
            }
            .frame(maxWidth: 200)
        }
        Button("Remove speaker") { model.removeSpeaker(row.id) }
            .accessibilityLabel("Remove \(row.name)")
    }

    private var addSpeakerRow: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: DesignSpacing.m.pt) { addControls }
            VStack(alignment: .leading, spacing: DesignSpacing.s.pt) { addControls }
        }
    }

    private var effectiveNewType: OutputSpeakerType { model.addableTypes.contains(newType) ? newType : model.addableTypes[0] }

    @ViewBuilder
    private var addControls: some View {
        Picker("New speaker type", selection: Binding(
            get: { effectiveNewType },
            set: { newType = $0; if !$0.allowedPositions.contains(newPosition) { newPosition = $0.allowedPositions[0] } })
        ) {
            ForEach(model.addableTypes) { Text($0.title).tag($0) }
        }
        .frame(maxWidth: 300)
        Picker("New speaker position", selection: $newPosition) {
            ForEach(effectiveNewType.allowedPositions) { Text($0.title).tag($0) }
        }
        .frame(maxWidth: 220)
        Button("Add speaker") {
            model.addSpeaker(type: effectiveNewType, position: effectiveNewType.allowedPositions.contains(newPosition) ? newPosition : effectiveNewType.allowedPositions[0])
        }
    }

    static func rateText(_ rate: Double) -> String {
        let kHz = rate / 1_000
        return (kHz.rounded() == kHz ? String(Int(kHz)) : String(format: "%g", kHz)) + " kHz"
    }
}

/// Owns the page model for the System area: reads and writes the shared document on the profile controller.
struct ProductionOutputRoutingHost: View {
    var engine: AudioIOEngine
    @ObservedObject var profiles: ProductProfileController
    @StateObject private var model: OutputRoutingPageModel

    init(engine: AudioIOEngine, profiles: ProductProfileController) {
        self.engine = engine
        self.profiles = profiles
        _model = StateObject(wrappedValue: OutputRoutingPageModel(
            load: { profiles.selectedOutputSetupDocument() },
            store: { try profiles.replaceSelectedOutputSetupDocument($0) }))
    }

    var body: some View {
        ProductionOutputRoutingPage(model: model, devices: engine.outputDevices)
    }
}
