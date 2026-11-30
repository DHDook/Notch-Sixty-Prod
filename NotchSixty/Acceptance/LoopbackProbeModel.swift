import AVFoundation
import Foundation

/// E22 S0b (`e22.bench-kit`): runs one loopback capture and turns it into a `LoopbackProbeReport`. The reference is
/// either a second captured channel (a direct, unprocessed leg of the same cable pair, so the difference of delays is
/// the processing latency and needs no knowledge of when playback started) or an imported offline render (E17 WAV
/// sets), which gives null depth against that render.
@MainActor
final class LoopbackProbeModel: ObservableObject {
    enum Phase: Equatable { case idle, capturing, failed(String) }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var report: LoopbackProbeReport?

    private let capture: LoopbackCapturing

    init(capture: LoopbackCapturing) { self.capture = capture }

    /// Captures for `seconds` (clamped to the session limit), then analyses. `referenceChannel` nil with a
    /// `renderReference` compares the probe channel with the render; both nil reports levels only.
    func run(
        device: AudioInputDevice, probeChannel: Int, referenceChannel: Int?, seconds: Double,
        expectedLatencyMs: Double?, renderReference: [Float]? = nil, fitGain: Bool = false,
        wait: (Double) async -> Void = { try? await Task.sleep(for: .seconds($0)) }
    ) async {
        guard phase != .capturing else { return }
        let channels = referenceChannel.map { [$0, probeChannel] } ?? [probeChannel]
        do { try capture.start(device: device, channels: channels) } catch {
            phase = .failed((error as? LocalizedError)?.errorDescription ?? "\(error)")
            return
        }
        phase = .capturing
        await wait(min(max(seconds, 1), LoopbackCaptureSession.maxSeconds))
        let result = capture.stop()
        phase = .idle
        report = Self.analyse(
            result, hasReferenceChannel: referenceChannel != nil, renderReference: renderReference,
            expectedLatencyMs: expectedLatencyMs, fitGain: fitGain)
    }

    nonisolated static func analyse(
        _ capture: LoopbackCapture, hasReferenceChannel: Bool, renderReference: [Float]?, expectedLatencyMs: Double?,
        fitGain: Bool
    ) -> LoopbackProbeReport {
        let probe = capture.channels.last ?? []
        let reference: [Float]? = hasReferenceChannel ? capture.channels.first : renderReference
        let expected = expectedLatencyMs.map { $0 / 1_000 }
        guard let reference, !reference.isEmpty else {
            return LoopbackProbeReport(
                sampleRate: capture.sampleRate, frames: probe.count, latencyMs: nil,
                expectedLatencyMs: expectedLatencyMs, latencyErrorMs: nil,
                samplePeakDBFS: LoopbackProbe.samplePeakDBFS(probe), truePeakDBFS: LoopbackProbe.truePeakDBFS(probe),
                nullDepthDB: nil, stepCount: 0, firstStepSeconds: nil, driftPPM: nil,
                overrunFrames: capture.overrunFrames)
        }
        return LoopbackProbeReport.analyse(
            reference: reference, captured: probe, sampleRate: capture.sampleRate, expectedLatencySeconds: expected,
            fitGain: fitGain, overrunFrames: capture.overrunFrames)
    }

    /// First channel of a WAV render as floats, with its rate. Refuses an unreadable or empty file.
    nonisolated static func loadRender(_ url: URL) throws -> (samples: [Float], sampleRate: Double) {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let frames = AVAudioFrameCount(file.length)
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames) else {
            throw LoopbackCaptureError.allocationFailed
        }
        try file.read(into: buffer)
        guard let data = buffer.floatChannelData?[0] else { throw LoopbackCaptureError.unsupportedFormat }
        return (Array(UnsafeBufferPointer(start: data, count: Int(buffer.frameLength))), file.processingFormat.sampleRate)
    }
}
