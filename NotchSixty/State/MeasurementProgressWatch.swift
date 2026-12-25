import Foundation

// E39 S6c (G48): notices that a running sweep has stopped, so a measurement ends with a reason instead of staying in
// "measuring". Main actor, control plane; it reads device lists and the transport's snapshot, never the audio thread.

enum MeasurementInterruption: Error, Equatable, LocalizedError {
    case outputGone(String)
    case microphoneGone(String)
    /// Every device is still listed, but the audio has stopped moving.
    case stalled

    var errorDescription: String? {
        switch self {
        case .outputGone(let name):
            return "\(name) was disconnected during the measurement, so it stopped. Connect it again, then measure again."
        case .microphoneGone(let name):
            return "The microphone \(name) was disconnected during the measurement, so it stopped. Connect it again, then measure again."
        case .stalled:
            return "The audio devices stopped responding during the measurement, so it stopped. Check their connections, then measure again."
        }
    }
}

struct MeasurementProgressWatch {
    struct Device: Equatable { var uid: String, name: String }

    /// The outputs `route` plays through (`output` alone without one) and the microphone.
    static func watching(
        route: LiveNChannelOutputRoutePlan?, output: AudioOutputDevice, devices: [AudioOutputDevice], input: AudioInputDevice,
        now: Double
    ) -> MeasurementProgressWatch {
        let uids = route?.orderedDeviceUIDs ?? [output.uid]
        return .init(
            outputs: uids.map { uid in Device(uid: uid, name: devices.first { $0.uid == uid }?.name ?? output.name) },
            input: Device(uid: input.uid, name: input.name), now: now)
    }

    /// How long the frame cursor may stand still. The first callback may take longer (an aggregate or Bluetooth start).
    static let stallSeconds = 2.0
    static let startSeconds = 6.0

    var outputs: [Device]
    var input: Device
    private var cursor: UInt64 = 0
    private var movedAt: Double

    init(outputs: [Device], input: Device, now: Double) {
        self.outputs = outputs
        self.input = input
        movedAt = now
    }

    /// A new take on the same devices.
    mutating func restart(now: Double) {
        cursor = 0
        movedAt = now
    }

    /// Why the take has ended, or nil while it runs. The two closures ask Core Audio, so they are read only once the cursor
    /// stands still; nil means the list could not be read.
    mutating func check(
        cursor now: UInt64, at time: Double, outputUIDs: Set<String>, freshOutputUIDs: () -> Set<String>?,
        inputUIDs: () -> Set<String>?
    ) -> MeasurementInterruption? {
        if let gone = outputs.first(where: { !outputUIDs.contains($0.uid) }) { return .outputGone(gone.name) }
        if now != cursor {
            cursor = now
            movedAt = time
            return nil
        }
        guard time - movedAt >= (cursor == 0 ? Self.startSeconds : Self.stallSeconds) else { return nil }
        if let present = freshOutputUIDs(), let gone = outputs.first(where: { !present.contains($0.uid) }) {
            return .outputGone(gone.name)
        }
        if let present = inputUIDs(), !present.contains(input.uid) { return .microphoneGone(input.name) }
        return .stalled
    }

    /// Seconds on a clock that a change of the date does not move.
    static func uptime() -> Double { ProcessInfo.processInfo.systemUptime }
}
