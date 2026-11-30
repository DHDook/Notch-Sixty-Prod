import SwiftUI
import UniformTypeIdentifiers

/// E22 S0b (`e22.bench-kit`): the loopback probe in the Hardware Acceptance workspace. Pick the capture device and the
/// channels a cable returns to, optionally import an offline render, run, and read latency, peaks, null depth, steps
/// and drift. Capture only: it opens an input IOProc and nothing else, and never changes DSP, routing or arming.
struct ProductionLoopbackProbeCard: View {
    @StateObject private var model: LoopbackProbeModel
    @State private var devices: [AudioInputDevice] = []
    @State private var deviceUID = ""
    @State private var probeChannel = "1"
    @State private var referenceChannel = ""
    @State private var seconds = "10"
    @State private var expectedLatency = ""
    @State private var fitGain = false
    @State private var render: (name: String, samples: [Float], rate: Double)?
    @State private var importing = false
    @State private var message: String?

    init(capture: LoopbackCapturing? = nil) {
        _model = StateObject(wrappedValue: LoopbackProbeModel(capture: capture ?? LoopbackCaptureSession()))
    }

    private var device: AudioInputDevice? { devices.first { $0.uid == deviceUID } }

    var body: some View {
        GroupBox("Loopback probe") {
            VStack(alignment: .leading, spacing: DesignSpacing.m.pt) {
                Text("Cable an output to an input. With a reference channel, latency is the difference of the two channels' delays (the processing latency); with an imported render, null depth is against that render. Capture only.")
                    .font(DesignType.caption.font)
                    .foregroundStyle(.secondary)
                    .benchRow("loopback.note")
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), alignment: .leading)], alignment: .leading,
                          spacing: DesignSpacing.s.pt) {
                    Picker("Capture device", selection: $deviceUID) {
                        Text("Choose").tag("")
                        ForEach(devices) { Text($0.name).tag($0.uid) }
                    }
                    TextField("Probe channel (1-based)", text: $probeChannel)
                    TextField("Reference channel (blank: none)", text: $referenceChannel)
                    TextField("Seconds", text: $seconds)
                    TextField("Reported latency (ms)", text: $expectedLatency)
                    Toggle("Fit gain before null", isOn: $fitGain)
                }
                .textFieldStyle(.roundedBorder)
                .benchRow("loopback.fields")
                ViewThatFits(in: .horizontal) {
                    buttons
                    VStack(alignment: .leading, spacing: DesignSpacing.s.pt) { buttons }
                }
                .benchRow("loopback.buttons")
                if let report = model.report {
                    Text(report.summary).font(DesignType.caption.font).benchRow("loopback.report")
                }
                if let text = message ?? failure {
                    Text(text).font(DesignType.caption.font).foregroundStyle(.secondary).benchRow("loopback.message")
                }
            }
            .padding(DesignSpacing.s.pt)
        }
        .benchCardSpace()
        .onAppear { loadDevices() }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.wav, .audio]) { result in
            switch result {
            case .success(let url): importRender(url)
            case .failure(let error): message = error.localizedDescription
            }
        }
    }

    private var failure: String? {
        if case .failed(let text) = model.phase { return text }
        return nil
    }

    @ViewBuilder private var buttons: some View {
        Button(model.phase == .capturing ? "Capturing..." : "Run Probe") { run() }
            .buttonStyle(.glassProminent)
            .disabled(model.phase == .capturing || device == nil)
        Button(render.map { "Render: \($0.name)" } ?? "Import Render WAV") { importing = true }
            .buttonStyle(.glass)
    }

    private func loadDevices() {
        devices = (try? CoreAudioInputDeviceCatalog().inputDevices()) ?? []
    }

    private func importRender(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let loaded = try LoopbackProbeModel.loadRender(url)
            render = (url.lastPathComponent, loaded.samples, loaded.sampleRate)
            message = nil
        } catch {
            message = "Could not read the render: \(error.localizedDescription)"
        }
    }

    private func run() {
        guard let device, let probe = Int(probeChannel), probe >= 1 else { message = "Enter a probe channel of 1 or more."; return }
        let reference = Int(referenceChannel).flatMap { $0 >= 1 ? $0 - 1 : nil }
        if let render, abs(render.rate - device.nominalSampleRate) > 0.5, reference == nil {
            message = "The render is \(render.rate) Hz and the device runs at \(device.nominalSampleRate) Hz; no resampling is done."
            return
        }
        message = nil
        let renderSamples = render?.samples
        Task {
            await model.run(
                device: device, probeChannel: probe - 1, referenceChannel: reference, seconds: Double(seconds) ?? 10,
                expectedLatencyMs: Double(expectedLatency), renderReference: renderSamples, fitGain: fitGain)
        }
    }
}
