import CoreAudio
import Foundation

// E38 I13: the user's output buffer size. Applied in `buildTransport` before the tap aggregate matches the output,
// so a rate change (which rebuilds the transport) recomputes Auto. The Quiet Zone low-latency profile keeps
// priority: while active it owns the size, and when it ends the next build puts the user's size back.
extension AudioIOEngine {
    /// Changes the preference. A running transport is rebuilt through the existing planned-change path.
    func setOutputBufferPreference(_ preference: OutputBufferPreference) {
        guard preference != recovery.outputBufferPreference else { return }
        recovery.setOutputBufferPreference(preference)
        recovery.setOutputBufferApplied(frames: nil, note: nil)
        recovery.followerBufferNotes = []  // E39 G13
        if lifecycle.state == .running {
            scheduleSampleRateReconfiguration(countsAsSampleRateChange: false, fadeOut: true, cause: .plannedProfileChange)
        }
    }

    /// Sets the user's size on `output`. Does nothing while the low-latency profile is active. Best effort: a
    /// device that refuses gets the nearest size it takes, and the transport opens at the size it has otherwise.
    func applyUserOutputBuffer(to output: AudioOutputDevice) {
        guard !lowLatencyOutputProfileActive else {
            recovery.setOutputBufferApplied(frames: nil, note: nil)
            return
        }
        let controller = lowLatencyBufferProfile.sizeController
        do {
            let range = try controller.bufferFrameSizeRange(deviceID: output.deviceID)
            let current = try controller.bufferFrameSize(deviceID: output.deviceID)
            let resolution = OutputBufferPolicy.resolve(
                recovery.outputBufferPreference, sampleRate: output.nominalSampleRate, range: range)
            var final = resolution.frames
            var note: String?
            if resolution.clamped {
                note = "This device takes \(range.lowerBound) to \(range.upperBound) frames, so \(final) is used."
            }
            if final != current {
                do {
                    try controller.setBufferFrameSize(final, deviceID: output.deviceID)
                } catch {
                    final = current
                    for other in OutputBufferPolicy.fallbackOrder(from: resolution.frames, range: range) {
                        do {
                            try controller.setBufferFrameSize(other, deviceID: output.deviceID)
                            final = other
                            break
                        } catch { continue }
                    }
                    note = "The device refused \(resolution.frames) frames, so \(final) is used."
                }
            }
            recovery.setOutputBufferApplied(frames: final, note: note)
        } catch {
            recovery.setOutputBufferApplied(frames: nil, note: nil)
        }
    }

    /// What Settings shows for the selected output; nil when no output is selected or the device cannot say.
    func outputBufferSettingsState() -> OutputBufferSettingsState? {
        guard let output = selectedOutputDevice else { return nil }
        let controller = lowLatencyBufferProfile.sizeController
        guard let range = try? controller.bufferFrameSizeRange(deviceID: output.deviceID) else { return nil }
        let rate = output.nominalSampleRate
        return OutputBufferSettingsState(
            sampleRate: rate,
            choices: OutputBufferPolicy.availableSizes(range: range),
            autoFrames: OutputBufferPolicy.resolve(.auto, sampleRate: rate, range: range).frames,
            currentFrames: try? controller.bufferFrameSize(deviceID: output.deviceID),
            note: lowLatencyOutputProfileActive
                ? "Quiet Zone is using its low-latency buffer; your setting returns when it ends."
                : groupBufferNote)
    }

    private var groupBufferNote: String? {
        let notes = [recovery.outputBufferNote].compactMap { $0 } + (activeOutputGroup == nil ? [] : recovery.followerBufferNotes)
        return notes.isEmpty ? nil : notes.joined(separator: " ")
    }
}
