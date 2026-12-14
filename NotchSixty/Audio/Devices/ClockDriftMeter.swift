import CoreAudio
import Foundation

// E8 `e8/drift-meter` (owner approved 1 Dec 2026): a measure-only meter of how fast each output device's clock runs
// compared with the reference device, in ppm. Control plane only: it is polled about once a second from the main actor,
// never from an audio thread, and it never changes audio (it publishes nothing to the engine).
//
// What Core Audio gives. `AudioDeviceGetCurrentTime` returns an `AudioTimeStamp` whose `mRateScalar` is the ratio of
// actual host ticks per sample frame to the nominal host ticks per sample frame, as the HAL measures it for that one
// device. It is the device's own clock against the host clock (a raw clock offset, filtered by the HAL). It is not the
// residual after an aggregate's drift compensation: compensation is applied to the aggregate's sub-device streams, and a
// sub-device's own timestamp is not rewritten. A device that is not running returns an error, and a device with a virtual
// clock can report exactly 1.0, so the UI says "as reported by Core Audio" and never claims a lock verdict.
// Sign: a faster device clock needs fewer host ticks per sample, so its scalar is smaller; `ppm = (ref / device - 1) * 1e6`
// reads positive when the device runs fast against the reference. The sign needs a bench check (E22).

/// One reading of one device's clock.
enum DeviceClockReading: Equatable, Sendable {
    /// `mRateScalar` from the device's current time stamp.
    case rateScalar(Double)
    /// The device exists but is not running IO, so Core Audio has no time stamp for it.
    case notRunning
    /// The device is gone or the call failed.
    case unavailable
}

/// Where readings come from. Injected: production uses `CoreAudioDeviceClockSource`, tests a fake.
protocol DeviceClockSource {
    func reading(for device: ClockDriftDevice) -> DeviceClockReading
}

struct ClockDriftDevice: Equatable, Identifiable, Sendable {
    var uid: String
    var deviceID: AudioDeviceID
    var name: String
    var id: String { uid }
}

/// Reads `AudioDeviceGetCurrentTime`. No allocation worth noting and no audio-thread use: called from the main actor.
struct CoreAudioDeviceClockSource: DeviceClockSource {
    func reading(for device: ClockDriftDevice) -> DeviceClockReading {
        var stamp = AudioTimeStamp()
        let status = AudioDeviceGetCurrentTime(device.deviceID, &stamp)
        if status == kAudioHardwareNotRunningError { return .notRunning }
        guard status == noErr else { return .unavailable }
        let scalar = stamp.mRateScalar
        guard stamp.mFlags.contains(.rateScalarValid), scalar.isFinite, scalar > 0.5, scalar < 2 else { return .unavailable }
        return .rateScalar(scalar)
    }
}

enum ClockDriftBand: String, Equatable, Sendable {
    case green, amber, red

    /// Green under 50 ppm (ordinary crystal-to-crystal spread), amber to 200 ppm, red above: 200 ppm is the implausible
    /// limit E37 (Q5) uses, which usually means a wrong nominal rate.
    static let amberFromPPM = 50.0
    static let redFromPPM = 200.0

    static func band(forPPM ppm: Double) -> ClockDriftBand {
        let a = abs(ppm)
        return a >= redFromPPM ? .red : (a >= amberFromPPM ? .amber : .green)
    }

    var label: String {
        switch self {
        case .green: return "Close"
        case .amber: return "Noticeable"
        case .red: return "Implausible or large"
        }
    }
}

struct ClockDriftRow: Equatable, Identifiable, Sendable {
    enum State: Equatable, Sendable {
        case reference
        /// Smoothed ppm against the reference and its band.
        case measured(ppm: Double, band: ClockDriftBand)
        /// First reading received, the average is not settled yet.
        case settling
        case notRunning
        case unavailable
        /// The reference device gave no reading, so there is nothing to compare with.
        case noReference
    }
    var uid: String
    var name: String
    var state: State
    var id: String { uid }
}

/// Smoothed drift per device against one reference, polled by the caller about once a second. Never touches audio.
@MainActor
final class ClockDriftMeter: ObservableObject {
    /// Wording shown beside every reading (the UI must not call this a lock or a residual).
    static let honestyNote = "Clock rate as Core Audio reports it for each device, compared with the reference device. This is the raw clock offset, not what is left after drift compensation, and it is read only: nothing is corrected."

    /// Exponential smoothing: at one reading a second this settles in about ten seconds.
    static let smoothing = 0.1
    /// Readings before a value is shown (the first ones swing while the HAL's own estimate settles).
    static let settleReadings = 3

    @Published private(set) var rows: [ClockDriftRow] = []

    private let source: DeviceClockSource
    private var devices: [ClockDriftDevice] = []
    private var referenceUID: String?
    private var averages: [String: (ppm: Double, count: Int)] = [:]
    private var pollTask: Task<Void, Never>?

    init(source: DeviceClockSource) { self.source = source }

    deinit { pollTask?.cancel() }

    /// The devices to watch, the reference among them. A device that leaves the list loses its history; one that returns
    /// starts again.
    func configure(devices: [ClockDriftDevice], referenceUID: String?) {
        let uids = Set(devices.map(\.uid))
        averages = averages.filter { uids.contains($0.key) }
        if referenceUID != self.referenceUID { averages = [:] }
        self.devices = devices
        self.referenceUID = referenceUID
        if devices.count < 2 { rows = [] }
    }

    /// One poll: read every device, update the averages, publish the rows.
    func poll() {
        guard devices.count >= 2, let referenceUID, let reference = devices.first(where: { $0.uid == referenceUID }) else {
            rows = []
            return
        }
        var referenceScalar: Double?
        if case .rateScalar(let scalar) = source.reading(for: reference) { referenceScalar = scalar }
        var next: [ClockDriftRow] = []
        for device in devices {
            if device.uid == referenceUID {
                next.append(ClockDriftRow(uid: device.uid, name: device.name, state: .reference))
                continue
            }
            let reading = source.reading(for: device)
            switch reading {
            case .unavailable:
                averages[device.uid] = nil
                next.append(ClockDriftRow(uid: device.uid, name: device.name, state: .unavailable))
            case .notRunning:
                averages[device.uid] = nil
                next.append(ClockDriftRow(uid: device.uid, name: device.name, state: .notRunning))
            case .rateScalar(let scalar):
                guard let referenceScalar else {
                    averages[device.uid] = nil
                    next.append(ClockDriftRow(uid: device.uid, name: device.name, state: .noReference))
                    continue
                }
                let ppm = n60_measure_clock_ppm(referenceScalar, scalar)
                let previous = averages[device.uid]
                let smoothed = previous.map { n60_measure_smooth_step($0.ppm, ppm, Self.smoothing) } ?? ppm
                let count = (previous?.count ?? 0) + 1
                averages[device.uid] = (smoothed, count)
                let state: ClockDriftRow.State = count >= Self.settleReadings
                    ? .measured(ppm: smoothed, band: ClockDriftBand.band(forPPM: smoothed))
                    : .settling
                next.append(ClockDriftRow(uid: device.uid, name: device.name, state: state))
            }
        }
        rows = next
    }

    /// Polls once now, then about once a second until `stop()`.
    func start(interval: Duration = .seconds(1)) {
        pollTask?.cancel()
        poll()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                if Task.isCancelled { return }
                self?.poll()
            }
        }
    }

    func stop() {
        pollTask?.cancel()
        pollTask = nil
    }
}

/// Which devices the meter watches: the devices a routing or output profile uses, with the profile's reference first.
enum ClockDriftTargets {
    static func resolve(
        outputDevices: [AudioOutputDevice], usedUIDs: [String], referenceUID: String?, selectedUID: String?
    ) -> (devices: [ClockDriftDevice], referenceUID: String?) {
        var seen = Set<String>()
        var ordered: [String] = []
        for uid in [referenceUID, selectedUID].compactMap({ $0 }) + usedUIDs where seen.insert(uid).inserted { ordered.append(uid) }
        let devices = ordered.compactMap { uid in
            outputDevices.first { $0.uid == uid }.map { ClockDriftDevice(uid: $0.uid, deviceID: $0.deviceID, name: $0.name) }
        }
        let reference = [referenceUID, selectedUID].compactMap { $0 }.first { uid in devices.contains { $0.uid == uid } } ?? devices.first?.uid
        return (devices, reference)
    }
}
