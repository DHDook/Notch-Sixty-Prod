import SwiftUI
import UniformTypeIdentifiers

// E12 S29: split out of ProductionSystemSetupFlowView.swift with no change in behaviour.

struct SystemSetupSpeakersStep<Model: SpeakerArrangementEditing>: View {
    @ObservedObject var model: Model

    var body: some View {
        let inUse = model.arrangement?.outputs.channelsInUse ?? 2
        let choices = model.speakerChoices
        VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
            Text("What speakers do you have?").font(DesignType.sectionTitle.font)
            Picker("Speaker layout", selection: Binding(get: { choices.layout }, set: { model.chooseLayout($0) })) {
                ForEach(OutputProgramLayout.allCases) { Text($0.displayName).tag($0) }
            }
            Text("How is bass handled?").font(DesignType.sectionTitle.font)
            ForEach(SystemSetupArrangementPlanner.bassChoices(
                channelsInUse: inUse, layout: choices.layout, allowsSubOnAnotherDevice: model.outputGroupsEnabled), id: \.self) { bass in
                Button { model.chooseBass(bass) } label: {
                    Label(SystemSetupArrangementPlanner.title(bass, leaderChannels: inUse),
                          systemImage: choices.bass == bass ? "largecircle.fill.circle" : "circle")
                }
                .buttonStyle(.plain)
            }
            if inUse == 2, let hint = model.subOnAnotherDeviceHint {
                Text(hint).font(DesignType.caption.font).foregroundStyle(.secondary)
            }
            if choices.bass == .dspToSubOutputs || choices.bass.isDownstream {
                Stepper("Subwoofers: \(choices.subwooferCount)",
                        value: Binding(get: { choices.subwooferCount }, set: { model.chooseSubwooferCount($0) }),
                        in: 1...SystemArrangement.maxSubwoofers)
            }
            if model.outputGroupIsMulti, choices.bass == .dspToSubOutputs {
                subOutputPickers
            }
            if choices.bass == .dspMonoToMains || choices.bass == .dspToSubOutputs {
                Stepper(
                    "Crossover \(Int(model.topologyPreset.crossoverHz)) Hz",
                    value: $model.topologyPreset.crossoverHz,
                    in: SystemSetupTopologyPreset.crossoverRangeHz, step: 5)
                // E38 S12: the suggestion from the guided seat captures (Speakers page only).
                if let line = model.speakersCrossoverSuggestion {
                    CrossoverSuggestionLineView(line: line) { model.useSpeakersCrossoverSuggestion() }
                    if line.canUse {
                        Text("After Use, the guided setup's Bass step redesigns the subwoofer blend from the same measurements.")
                            .font(DesignType.caption.font).foregroundStyle(.secondary)
                    }
                }
                // E12 S16b: the slope the retired Crossover Design card used to set.
                Picker("Crossover slope", selection: $model.topologyPreset.slope) {
                    ForEach(CrossoverTopology.allCases) { Text($0.displayName).tag($0) }
                }
                .accessibilityIdentifier("speakers-crossover-slope")
                // E38 S9: the crossover phase, on the N-channel graph's subwoofer outputs.
                if choices.bass == .dspToSubOutputs, let phase = model.crossoverPhaseContext {
                    CrossoverPhasePicker(
                        choice: $model.topologyPreset.phase, crossoverHz: model.topologyPreset.crossoverHz,
                        slope: model.topologyPreset.slope, sampleRate: phase.sampleRate, lowLatency: phase.lowLatency,
                        notice: phase.notice, unsupportedPath: phase.unsupportedPath, restoreFrames: phase.restoreFrames)
                }
            }
            if choices.bass == .downstreamReceiver {
                Text(SystemCapabilityMatrix.receiverAdvice).font(DesignType.caption.font).foregroundStyle(.secondary)
            }
            if choices.bass.isDownstream {
                SystemSetupReceiverBassPicker(receiverBass: choices.receiverBass) { model.chooseReceiverBass($0) }
            }
            Divider()
            Text("What this arrangement can do").font(DesignType.sectionTitle.font)
            ForEach(Array(model.capabilityRows.enumerated()), id: \.offset) { _, row in
                HStack(alignment: .firstTextBaseline, spacing: DesignSpacing.s.pt) {
                    Image(systemName: row.availability.isUsable ? "checkmark.circle" : "xmark.circle")
                        .foregroundStyle(row.availability.isUsable ? Color.green : Color.secondary)
                    VStack(alignment: .leading, spacing: DesignSpacing.xs.pt) {
                        Text(row.feature.displayName).font(DesignType.label.font)
                        Text(row.availability.text).font(DesignType.caption.font).foregroundStyle(.secondary)
                        if case .unavailable(_, let fix?) = row.availability {
                            Text(fix).font(DesignType.caption.font).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }
}

extension SystemSetupSpeakersStep {
    /// E39 S4: one picker per sub, each listing every free output of the group as "Device · channel N".
    @ViewBuilder
    var subOutputPickers: some View {
        ForEach(Array((model.arrangement?.subOutputs ?? []).enumerated()), id: \.offset) { index, _ in
            let options = model.subOutputChoices(subIndex: index)
            Picker("Sub \(index + 1) output", selection: Binding(
                get: { model.subOutput(index: index) ?? options.first?.endpoint ?? PhysicalOutputEndpoint(deviceUID: "", channelIndex: 0) },
                set: { model.chooseSubOutput(index: index, endpoint: $0) })) {
                ForEach(options, id: \.endpoint) { Text($0.label).tag($0.endpoint) }
            }
            .frame(maxWidth: 420)
        }
    }
}

/// E26 S1: declares how the receiver (or powered sub) handles bass. Quiet Zone is refused through it until this is set.
/// The crossover entry appears only for calibrated LFE out.
struct SystemSetupReceiverBassPicker: View {
    let receiverBass: ReceiverBass
    let onChange: (ReceiverBass) -> Void

    private enum Kind: Hashable { case undeclared, openPreout, calibratedLFE }
    private var kind: Kind {
        switch receiverBass {
        case .undeclared: return .undeclared
        case .openPreout: return .openPreout
        case .calibratedLFE: return .calibratedLFE
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
            Text("How does it handle bass?").font(DesignType.label.font.bold())
            Picker("Receiver bass", selection: Binding(
                get: { kind },
                set: { newKind in
                    switch newKind {
                    case .undeclared: onChange(.undeclared)
                    case .openPreout: onChange(.openPreout)
                    case .calibratedLFE: onChange(.calibratedLFE(crossoverHz: ReceiverBass.defaultCrossoverHz))
                    }
                })) {
                Text("Not set").tag(Kind.undeclared)
                Text("\(SystemSetupTerm.openSubPreout.plainLabel) (open sub pre-out)").tag(Kind.openPreout)
                Text("\(SystemSetupTerm.calibratedLFEOut.plainLabel) (calibrated LFE out)").tag(Kind.calibratedLFE)
            }
            if case .calibratedLFE(let hz) = receiverBass {
                Stepper(
                    "Receiver crossover \(Int(hz)) Hz",
                    value: Binding(get: { hz }, set: { onChange(.calibratedLFE(crossoverHz: $0)) }),
                    in: ReceiverBass.crossoverRangeHz, step: 5)
            }
            if !receiverBass.isDeclared {
                Text(TwoChannelAncArming.undeclaredReceiverRefusal).font(DesignType.caption.font).foregroundStyle(StatusLevel.attention.color)
            }
            Text(ReceiverBass.setupNote).font(DesignType.caption.font).foregroundStyle(.secondary)
            SystemSetupTermNotes(step: .topology)
        }
    }
}
