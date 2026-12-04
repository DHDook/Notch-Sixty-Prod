import SwiftUI

// E37 S4b: the "Measure offset" sheet, opened from the clock doctor card (behind `e37.clock-sync`). It walks the user through
// the loopback cabling (input, cable plan, wiring, confirmation for a borrowed amplifier) and runs the measurement S4a built.
// Pickers and rows reflow (no fixed-width HStack), so the sheet fits a 1,280 x 800 window.

struct ProductionClockOffsetSheet: View {
    @ObservedObject var model: ClockOffsetSheetModel
    var onClose: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DesignSpacing.s.pt) {
                Text("Measure offset: \(model.masterName) and \(model.satelliteName)").font(DesignType.label.font)
                Text("Two line cables carry a short test sound from each DAC into one interface, so the app can time the gap "
                    + "between the DACs and line them up. The sound is quiet and comes out of an output you pick, not a speaker.")
                    .font(DesignType.caption.font).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Group {
                    inputSection
                    planSection
                    Text(model.wiringText).font(DesignType.caption.font).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("offset-wiring")
                    if model.plan == .borrow {
                        Toggle("This amplifier is switched off or unplugged", isOn: $model.amplifierOffConfirmed)
                            .accessibilityIdentifier("offset-amp-confirm")
                    }
                }
                .disabled(model.phase == .measuring)
                phaseView
                aggregateView
                ViewThatFits(in: .horizontal) {
                    HStack { buttons }
                    VStack(alignment: .leading) { buttons }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(DesignSpacing.m.pt)
        }
        .frame(minWidth: 360, idealWidth: 560, minHeight: 320, idealHeight: 520)
    }

    private var inputSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("1. Loopback input (a device with two line inputs)").font(DesignType.caption.font)
            Picker("Input", selection: $model.inputUID) {
                ForEach(model.inputs) { Text($0.name).tag($0.uid) }
            }
            ViewThatFits(in: .horizontal) {
                HStack { channelPickers }
                VStack(alignment: .leading) { channelPickers }
            }
        }
    }

    @ViewBuilder
    private var channelPickers: some View {
        Picker("Master cable on input", selection: $model.inputChannelA) {
            ForEach(0..<8, id: \.self) { Text("\($0 + 1)").tag(UInt32($0)) }
        }
        Picker("Satellite cable on input", selection: $model.inputChannelB) {
            ForEach(0..<8, id: \.self) { Text("\($0 + 1)").tag(UInt32($0)) }
        }
    }

    private var planSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("2. Cable plan").font(DesignType.caption.font)
            Picker("Plan", selection: $model.plan) {
                ForEach(ClockOffsetSheetModel.Plan.allCases) { Text($0.rawValue).tag($0) }
            }
            .onChange(of: model.plan) { _, _ in model.normaliseChannels() }
            ViewThatFits(in: .horizontal) {
                HStack { outputPickers }
                VStack(alignment: .leading) { outputPickers }
            }
        }
    }

    @ViewBuilder
    private var outputPickers: some View {
        Picker("\(model.masterName) output", selection: $model.masterChannel) {
            ForEach(model.candidates(for: model.masterUID), id: \.self) { Text("\($0 + 1)").tag($0) }
        }
        Picker("\(model.satelliteName) output", selection: $model.satelliteChannel) {
            ForEach(model.candidates(for: model.satelliteUID), id: \.self) { Text("\($0 + 1)").tag($0) }
        }
    }

    @ViewBuilder
    private var phaseView: some View {
        switch model.phase {
        case .setup:
            if let blocker = model.blocker {
                Text(blocker).font(DesignType.caption.font).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        case .measuring:
            ProgressView("Measuring: 8 repeats, about 2 seconds")
        case .done(let text):
            Text(text).font(DesignType.label.font).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("offset-result")
        case .failed(let text):
            Text(text).font(DesignType.caption.font).foregroundStyle(StatusLevel.problem.color)
                .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("offset-failure")
        }
    }

    /// E37 S4c: the Lab (measurement aggregate) offset, offered once the satellite offset is measured.
    @ViewBuilder
    private var aggregateView: some View {
        if model.hasAggregateStep, case .done = model.phase {
            Text("Measure for Lab: with the same cables, time the two devices through the measurement path the Lab uses, so "
                + "Lab measurements of a speaker split over both devices line up. This stops playback for about 5 seconds.")
                .font(DesignType.caption.font).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        switch model.aggregatePhase {
        case .setup: EmptyView()
        case .measuring: ProgressView("Measuring through the measurement path")
        case .done(let text):
            Text(text).font(DesignType.caption.font).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("offset-aggregate-result")
        case .failed(let text):
            Text(text).font(DesignType.caption.font).foregroundStyle(StatusLevel.problem.color)
                .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("offset-aggregate-failure")
        }
    }

    @ViewBuilder
    private var buttons: some View {
        Button("Measure") { Task { await model.measure() } }.disabled(!model.canMeasure)
        if model.hasAggregateStep {
            Button("Measure for Lab") { Task { await model.measureAggregate() } }.disabled(!model.canMeasureAggregate)
        }
        Button(model.phase == .setup ? "Cancel" : "Close", action: onClose)
    }
}
