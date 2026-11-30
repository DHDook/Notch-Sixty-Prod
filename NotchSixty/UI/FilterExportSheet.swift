import AppKit
import SwiftUI

/// E17 S2 (behind `e17.export`): the export sheet. Target, rate, format, layout, length, the list of what the export cannot
/// carry, a folder panel and the result. Rows wrap (AGENTS.md section 13): nothing is a bare fixed-width row.
struct FilterExportSheet: View {
    @ObservedObject var model: FilterExportModel
    var onClose: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Export Filters").font(.title3.weight(.semibold))
            if let reason = model.unavailableReason {
                Text(reason).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Picker("Target", selection: $model.target) {
                ForEach(FilterExportModel.Target.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .accessibilityLabel("Export target")

            switch model.target {
            case .wavSet: wavOptions
            case .equalizerAPO: apoOptions
            case .miniDSP: miniDSPOptions
            case .camillaDSP, .biquadsAndFIR: correctionOptions
            }

            Picker("Length", selection: $model.lengthFrames) {
                ForEach(FilterExportModel.lengthChoices, id: \.self) { Text(FilterExportModel.lengthText($0)).tag($0) }
            }
            .accessibilityLabel("Impulse length")

            exclusionList

            if let message = model.message {
                ScrollView { Text(message).font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(maxHeight: 140)
            }
            HStack {
                Spacer()
                Button("Close") { onClose() }.keyboardShortcut(.cancelAction)
                Button("Export…") { chooseFolderAndExport() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canExport)
            }
        }
        .padding(20)
        .frame(minWidth: 420, idealWidth: 560, maxWidth: 680)
    }

    private var formatPicker: some View {
        Picker("Format", selection: $model.format) {
            ForEach(FilterExportModel.FormatChoice.allCases) { Text($0.rawValue).tag($0) }
        }
        .accessibilityLabel("Sample format")
    }

    private var wavOptions: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Sample rates").font(.callout.weight(.medium))
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), alignment: .leading)], alignment: .leading, spacing: 4) {
                ForEach(model.rateOptions, id: \.self) { rate in
                    Toggle(FilterExportModel.rateText(rate) + (rate == model.liveRate ? " (live)" : ""), isOn: Binding(
                        get: { model.wavRates.contains(rate) },
                        set: { on in if on { model.wavRates.insert(rate) } else { model.wavRates.remove(rate) } }))
                        .toggleStyle(.checkbox)
                }
            }
            formatPicker
            Toggle("One interleaved file per input", isOn: $model.interleavedPerInput).toggleStyle(.checkbox)
        }
    }

    private var apoOptions: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Convolution file rate", selection: $model.apoRate) {
                ForEach(model.rateOptions, id: \.self) { Text(FilterExportModel.rateText($0)).tag($0) }
            }
            .accessibilityLabel("Convolution file rate")
            formatPicker
            Toggle("Convolution only (one WAV per channel, no parametric filters)", isOn: $model.convolutionOnly).toggleStyle(.checkbox)
        }
    }

    /// E17 S8: CamillaDSP and the biquad list share the rate and sample format; FIR lanes are written at that rate.
    private var correctionOptions: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("File rate", selection: $model.apoRate) {
                ForEach(model.rateOptions, id: \.self) { Text(FilterExportModel.rateText($0)).tag($0) }
            }
            .accessibilityLabel("File rate")
            formatPicker
            Text(model.target == .camillaDSP
                 ? "One camilladsp.yml with biquad filters and a mixer, plus an ir folder of WAV files for lanes that need a FIR."
                 : "One biquad list per channel and one FIR WAV per channel that needs it, with a summary of the routing.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var miniDSPOptions: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Device", selection: $model.miniDSPProfileID) {
                ForEach(MiniDSPDeviceProfile.all) { Text($0.name).tag($0.id) }
            }
            .accessibilityLabel("miniDSP device")
            let p = model.miniDSPProfile
            Text("\(FilterExportModel.rateText(p.sampleRate)), \(p.biquadsPerChannel) biquads per channel" + (p.firTaps > 0 ? ", FIR \(p.firTaps) taps" : ", no FIR"))
                .font(.caption).foregroundStyle(.secondary)
            if let caution = p.cautionText {
                Text(caution)
                    .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            if let refusal = model.miniDSPRefusal {
                Text(refusal).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private var exclusionList: some View {
        if let refusal = model.licenceRefusal {
            Text(refusal).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
        }
        if !model.exclusions.isEmpty || !model.staticOnlyNames.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("Not in this export").font(.callout.weight(.medium))
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(model.exclusions, id: \.name) { item in
                            Text("\(item.name): \(item.reason)" + (item.advice.map { " \($0)" } ?? ""))
                                .font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if !model.staticOnlyNames.isEmpty {
                            Text("Static, no head tracking: \(model.staticOnlyNames.joined(separator: ", ")).")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 120)
            }
        }
    }

    private func chooseFolderAndExport() {
        let panel = NSOpenPanel()
        panel.title = "Export Filters"
        panel.prompt = "Export Here"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let accessed = url.startAccessingSecurityScopedResource()
        Task { @MainActor in
            await model.export(into: url)
            if accessed { url.stopAccessingSecurityScopedResource() }
        }
    }
}
