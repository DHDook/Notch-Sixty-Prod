import SwiftUI
import UniformTypeIdentifiers

// E12 S29: split out of ProductionSystemSetupFlowView.swift with no change in behaviour.

struct SystemSetupOutputStep: View {
    @ObservedObject var model: SystemSetupFlowModel
    private var engine: AudioIOEngine

    init(model: SystemSetupFlowModel) {
        self.model = model
        engine = model.engine
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
            Text("Which output plays your speakers?").font(DesignType.sectionTitle.font)
            Picker("Output", selection: Binding(
                get: { model.chosenOutputDevice?.uid ?? "" },
                set: { if !$0.isEmpty { model.chooseOutput(uid: $0) } }
            )) {
                Text("Choose an output").tag("")
                ForEach(engine.outputDevices) { device in
                    Text(device.name).tag(device.uid)
                }
            }
            if let device = model.chosenOutputDevice {
                Text("Runs at \(device.nominalSampleRate, specifier: "%g") Hz, the device's own rate.")
                    .font(DesignType.caption.font).foregroundStyle(.secondary)
                if SystemSetupEntryPolicy.isHeadphoneOutput(
                    name: device.name, uid: device.uid, state: model.profiles.selectedSystemProfile?.state) {
                    Label("This looks like headphones. Use the Headphones workspace for headphone correction.",
                          systemImage: "headphones")
                        .font(DesignType.label.font)
                }
                if let arrangement = model.arrangement {
                    let detected = model.detectedChannelCount
                    Picker("Output channels in use", selection: Binding(
                        get: { arrangement.outputs.channelsInUse }, set: { model.chooseChannelCount($0) }
                    )) {
                        ForEach(SystemSetupArrangementPlanner.channelChoices(detected: detected), id: \.self) {
                            Text("\($0) channels").tag($0)
                        }
                    }
                    Text(detected > 0
                         ? "This device reports \(detected) output channels. Lower the number if you wire fewer."
                         : "This device did not report its channel count, so two channels are assumed.")
                        .font(DesignType.caption.font).foregroundStyle(.secondary)
                    if arrangement.outputs.channelsInUse == 2 {
                        Text("Two channels can still feed a receiver or a powered subwoofer. Describe that on the next step.")
                            .font(DesignType.caption.font).foregroundStyle(.secondary)
                    }
                }
                if model.outputGroupsEnabled { groupSection }
                if let warning = model.driverCoverageWarning {
                    Label(warning, systemImage: "exclamationmark.triangle")
                        .font(DesignType.label.font).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

/// E39 S4: the device list of a multi-device output (Full setup), or the pointer to it (Simple setup).
extension SystemSetupOutputStep {
    @ViewBuilder
    var groupSection: some View {
        if model.preset == .simple {
            if let pointer = model.simpleGroupPointer {
                VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
                    Label(pointer, systemImage: "info.circle").font(DesignType.label.font)
                    Button("Open Full setup") { model.openFullSetup() }
                }
            }
        } else if model.outputGroup != nil {
            VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
                Text("Output devices").font(DesignType.sectionTitle.font)
                ForEach(model.outputGroupRows) { row in groupRow(row) }
                addDeviceMenu
                if let text = model.outputGroupRateText {
                    Text(text).font(DesignType.caption.font).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func groupRow(_ row: SystemSetupFlowModel.OutputGroupDeviceRow) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: DesignSpacing.m.pt) { groupRowControls(row) }
            VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) { groupRowControls(row) }
        }
    }

    @ViewBuilder
    private func groupRowControls(_ row: SystemSetupFlowModel.OutputGroupDeviceRow) -> some View {
        Text(row.name + (row.isLeader ? " (leader)" : "") + (row.connected ? "" : " (not connected)"))
            .font(DesignType.body.font).fixedSize(horizontal: false, vertical: true)
        Text(row.ratesText).font(DesignType.caption.font).foregroundStyle(.secondary)
        if row.detectedChannels > 0 || row.channelsInUse > 0 {
            Stepper("\(row.channelsInUse) channels in use", value: Binding(
                get: { row.channelsInUse }, set: { model.setOutputChannelsInUse(uid: row.uid, count: $0) }),
                    in: 1...max(row.detectedChannels, row.channelsInUse, 1))
                .fixedSize()
        }
        if !row.isLeader {
            Button("Make leader") { model.setOutputLeader(uid: row.uid) }
                .accessibilityLabel("Make \(row.name) the clock leader")
        }
        if model.outputGroupIsMulti {
            Button("Remove") { model.removeOutputDevice(uid: row.uid) }
                .accessibilityLabel("Remove \(row.name) from the output")
        }
    }

    @ViewBuilder
    private var addDeviceMenu: some View {
        let devices = model.addableOutputDevices
        if !devices.isEmpty {
            Menu("Add an output device") {
                ForEach(devices) { device in
                    Button(device.name) { model.addOutputDevice(uid: device.uid) }
                }
            }
            .fixedSize()
        }
    }
}
