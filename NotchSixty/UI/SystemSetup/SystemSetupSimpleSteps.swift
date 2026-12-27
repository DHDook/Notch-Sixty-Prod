import SwiftUI

// E38 S22: the simple setup's own pages (Speakers, Levels by ear and Done). They only gather choices and call the
// flow model; the arrangement, crossover and trims are written by the same applier the full flow uses.

struct SystemSetupSimpleSpeakersStep: View {
    @ObservedObject var model: SystemSetupFlowModel

    var body: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
            Text("What speakers do you have?").font(DesignType.sectionTitle.font)
            if let pointer = model.simpleGroupPointer {
                Label(pointer, systemImage: "info.circle").font(DesignType.label.font)
                Button("Open Full setup") { model.openFullSetup() }
            }
            Picker("Speakers", selection: Binding(
                get: { model.simpleHasSub }, set: { model.chooseSimpleSpeakers(withSub: $0) })) {
                Text("Stereo").tag(false)
                Text("Stereo + sub").tag(true)
            }
            .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 320)
            if model.simpleHasSub {
                Stepper("Crossover \(Int(model.topologyPreset.crossoverHz)) Hz",
                        value: $model.topologyPreset.crossoverHz,
                        in: SystemSetupTopologyPreset.crossoverRangeHz, step: 5)
                Text("Bass below this frequency goes to the subwoofer. 80 Hz suits most speakers.")
                    .font(DesignType.caption.font).foregroundStyle(.secondary)
                if model.simpleSubIsMonoBassOnPair {
                    Text("This output has two channels, so the bass is shared as mono bass on the pair.")
                        .font(DesignType.caption.font).foregroundStyle(.secondary)
                }
            }
            Text("Nothing is measured and no microphone is needed. Measure my room afterwards for better sound.")
                .font(DesignType.label.font).foregroundStyle(.secondary)
        }
    }
}

struct SystemSetupLevelsByEarStep: View {
    @ObservedObject var model: SystemSetupFlowModel

    var body: some View {
        let trims = model.speakersToTrim
        VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
            Text("Levels by ear (optional)").font(DesignType.sectionTitle.font)
            Text("Play a quiet tone on each speaker and nudge a speaker's trim until they sound equally loud from your seat. The tone stays between \(Int(SystemSetupLevelPlan.byEarFloorDB)) and \(Int(SystemSetupLevelPlan.ceilingDB)) \(SystemSetupTerm.dBFS.technicalName). Skip this if you would rather not.")
                .font(DesignType.label.font).foregroundStyle(.secondary)
            ProductionMeasurementDriverTypeCard(  // E39 S8 (G153): with playback idle the tone refuses a driver nobody named
                profiles: model.profiles, measuring: model.noiseIsPlaying, includesOneDevice: true)
            if let reference = trims.first {
                Text("Compare each speaker with \(reference.role.displayName). Trims turn a speaker down: when one sounds quieter, lower the louder ones to match it.")
                    .font(DesignType.label.font).foregroundStyle(.secondary)
                Grid(alignment: .leading, horizontalSpacing: DesignSpacing.m.pt, verticalSpacing: DesignSpacing.s.pt) {
                    ForEach(model.noiseChannels, id: \.index) { channel in
                        speakerRow(channel, trim: trims.first { $0.lane == channel.index })
                    }
                }
            } else {
                pairRows
            }
            HStack {
                Button("Quieter") { model.lowerByEarTone() }
                Text("\(Int(model.level.levelDB)) dBFS").monospacedDigit()
                Button("Louder") { model.raiseLevel() }.disabled(model.level.atCeiling)
            }
            if !trims.isEmpty, model.simpleHasSub || model.noiseChannels.contains(where: \.isLFE) {
                Text("The subwoofer's level is set under Calibrate > Alignment.")
                    .font(DesignType.caption.font).foregroundStyle(.secondary)
            } else if trims.isEmpty, !model.simpleCanTrim {
                Text("Per-speaker trims for this layout are set under Calibrate > Alignment.")
                    .font(DesignType.caption.font).foregroundStyle(.secondary)
            }
        }
        .onDisappear { model.stopNoise() }
    }

    private var pairRows: some View {
        ForEach(model.noiseChannels, id: \.index) { channel in
            HStack(spacing: DesignSpacing.s.pt) {
                playButton(channel.index)
                Text(channel.name).font(DesignType.label.font)
                if let side = trimSide(for: channel.name), model.simpleCanTrim {
                    Spacer(minLength: DesignSpacing.m.pt)
                    Button("Trim -1 dB") { model.nudgeSimpleTrim(side, byDB: -1) }
                    Text("\(model.simpleTrimDB(side), specifier: "%+.1f") dB").monospacedDigit()
                    Button("Trim +1 dB") { model.nudgeSimpleTrim(side, byDB: 1) }
                }
            }
        }
    }

    /// One speaker of a wide layout: a grid row, so 15 speakers line up and stay narrow.
    @ViewBuilder
    private func speakerRow(
        _ channel: (index: Int, name: String, isLFE: Bool), trim: SystemSetupSpeakerTrim?
    ) -> some View {
        GridRow {
            playButton(channel.index)
                .accessibilityLabel("\(isPlaying(channel.index) ? "Stop" : "Play") the tone on \(channel.name)")
            Text(channel.name).font(DesignType.label.font)
            if let trim {
                Button("Trim -1 dB") { model.nudgeSpeakerTrim(trim.role, byDB: -1) }
                    .disabled(!trim.canLower)
                    .accessibilityLabel("Turn \(channel.name) down 1 dB")
                Text("\(trim.trimDB, specifier: "%+.1f") dB").monospacedDigit()
                    .accessibilityLabel("\(channel.name) trim \(String(format: "%+.1f", trim.trimDB)) dB")
                Button("Trim +1 dB") { model.nudgeSpeakerTrim(trim.role, byDB: 1) }
                    .disabled(!trim.canRaise)
                    .accessibilityLabel("Turn \(channel.name) up 1 dB")
            }
        }
    }

    private func isPlaying(_ lane: Int) -> Bool { model.noiseIsPlaying && model.level.target == .lane(lane) }

    private func playButton(_ lane: Int) -> some View {
        Button(isPlaying(lane) ? "Stop" : "Play") { model.playByEarTone(lane: lane) }
    }

    private func trimSide(for name: String) -> SpeakerFeedRow.Side? {
        let lower = name.lowercased()
        if lower.contains("left") { return .left }
        if lower.contains("right") { return .right }
        return nil
    }
}

struct SystemSetupSimpleDoneStep: View {
    @ObservedObject var model: SystemSetupFlowModel

    var body: some View {
        VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
            Text("Done").font(DesignType.sectionTitle.font)
            Text("Save these choices as a profile. You can run the full setup later; nothing you set here is reset.")
                .font(DesignType.label.font).foregroundStyle(.secondary)
            TextField("Profile name", text: Binding(
                get: { model.choices.profileName }, set: { model.setProfileName($0) }))
            ForEach(model.simpleSummaryLines.dropLast(), id: \.self) { Text($0).font(DesignType.label.font) }
        }
    }
}
