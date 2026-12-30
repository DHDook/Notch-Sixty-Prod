import CoreAudio
import Foundation

// E36 G74: some players (Chromium browsers) read the driver's reported delay only when they open an audio stream, so a
// video already playing keeps compensating for the old delay after it changes. The app cannot make them read it again;
// it asks the user to pause and play. Control plane only: nothing here touches the audio path or what is reported.

/// Whether the note is due. Pure: the caller supplies the delay the driver holds, the path, playback and the time.
struct DriverDelayWatch: Equatable {
    /// The smallest change worth a note. Sound ahead of the picture is noticed from about 45 ms (ITU-R BT.1359), so a
    /// change just under that is the least that can put a synchronised video visibly out.
    static let thresholdSeconds = 0.040
    /// How long nothing must play before the next playback counts as a new stream. Chromium closes an idle stream after
    /// about 5 s. Kept under 6 s so the 2 s poll, which can see the stop 2 s late, clears the note within the 10 s pause
    /// it asks for.
    static let streamCloseSeconds = 5.5

    /// The delay in force when playback began; nil while nothing has played.
    private var baseline: Double?
    private var current: Double?
    private var stoppedSince: TimeInterval?
    private var dismissedAt: Double?
    /// How far the delay has moved, either way, since playback began; nil when there is nothing to say.
    private(set) var changeSeconds: Double?

    mutating func update(delaySeconds: Double?, driverInUse: Bool, playing: Bool, now: TimeInterval) {
        guard driverInUse, let delay = delaySeconds else { return self = DriverDelayWatch() }
        if playing {
            stoppedSince = nil
            if baseline == nil { baseline = delay }
        } else if baseline != nil {
            let since = stoppedSince ?? now
            stoppedSince = since
            if now - since >= Self.streamCloseSeconds { return self = DriverDelayWatch() }
        }
        guard let baseline else { return }
        current = delay
        let change = abs(delay - baseline)
        guard change >= Self.thresholdSeconds else {
            dismissedAt = nil
            changeSeconds = nil
            return
        }
        if let dismissedAt, abs(delay - dismissedAt) < Self.thresholdSeconds {
            changeSeconds = nil
            return
        }
        dismissedAt = nil
        changeSeconds = change
    }

    /// Stays away until the delay changes by the threshold again.
    mutating func dismiss() {
        dismissedAt = current
        changeSeconds = nil
    }
}

/// The note's words. One wording for both directions, and conditional: the app cannot tell whether the video is out.
struct DriverDelayNoteText: Equatable {
    let title: String
    let message = "If a video is out of sync, pause it for about 10 seconds, then play. If it is still out, reload the page."

    init(changeSeconds: Double) {
        let milliseconds = Int((changeSeconds * 100).rounded()) * 10
        title = "Sound delay changed by about \(milliseconds) ms"
    }
}

/// Whether any app has audio running on the virtual device. The app never does: it reads the driver's shared ring and
/// plays to the DAC. A read-only property read that can wait on coreaudiod, so callers make it off the main thread.
enum DriverPlaybackProbe {
    static let system: @Sendable () -> Bool = {
        guard let device = DriverRateFollowingSystem.virtualDevice() else { return false }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &running)
        return status == noErr && running != 0
    }
}
