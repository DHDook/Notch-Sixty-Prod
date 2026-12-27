import Foundation

// E37 S6 (G32): the engine's own reading of how far each satellite's device clock runs from the master's, for the
// implausible-drift alarm. The clock doctor card gets this from the UI's `ClockDriftMeter`, which polls only while the
// card is on screen; the Dashboard attention item and the Transport card need it without that card. A satellite that
// never locks (its clock is far off) reports no resampler ratio, so the ratio alone cannot raise the alarm for it.
// Control plane only: read from the main actor when the Dashboard or Transport page refreshes, never from an audio thread.

/// Smoothed Core Audio clock readings per satellite against the master, same maths as `ClockDriftMeter`
/// (`ppm = (master / device - 1) * 1e6`, exponential smoothing, a value only after a few readings).
@MainActor
final class SatelliteDriftWatch {
    static let smoothing = 0.1
    static let settleReadings = 3

    /// The engine reads this one watch (there is one engine); a test swaps `source` and calls `reset()`.
    static let shared = SatelliteDriftWatch()

    /// Production reads Core Audio; a test injects a fake clock source.
    var source: DeviceClockSource = CoreAudioDeviceClockSource()
    private var averages: [String: (ppm: Double, count: Int)] = [:]
    /// The clock `pacedPoll` spaces its samples by, in seconds; a test injects its own.
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    private var last: (time: TimeInterval, readings: [String: Double])?

    func reset() {
        averages = [:]
        last = nil
    }

    /// E39 S8: for readers that refresh on a timer (the group's health lights, on several pages): no new sample within
    /// a second of the last one, from any reader, so they do not shorten the smoothing. Gives the held readings then.
    func pacedPoll(master: ClockDriftDevice, satellites: [ClockDriftDevice]) -> [String: Double] {
        if let last, now() - last.time < 1 {
            return last.readings.filter { entry in satellites.contains { $0.uid == entry.key } }
        }
        return poll(master: master, satellites: satellites)
    }

    /// One poll: the settled smoothed ppm of each satellite whose clock and the master's could be read. A satellite
    /// that cannot be read (not running, gone, or no master reading) loses its history.
    func poll(master: ClockDriftDevice, satellites: [ClockDriftDevice]) -> [String: Double] {
        last = (now(), [:])
        averages = averages.filter { entry in satellites.contains { $0.uid == entry.key } }
        guard case .rateScalar(let masterScalar) = source.reading(for: master) else {
            averages = [:]
            return [:]
        }
        var settled: [String: Double] = [:]
        for device in satellites {
            guard case .rateScalar(let scalar) = source.reading(for: device) else {
                averages[device.uid] = nil
                continue
            }
            let ppm = n60_measure_clock_ppm(masterScalar, scalar)
            let previous = averages[device.uid]
            let smoothed = previous.map { n60_measure_smooth_step($0.ppm, ppm, Self.smoothing) } ?? ppm
            let count = (previous?.count ?? 0) + 1
            averages[device.uid] = (smoothed, count)
            if count >= Self.settleReadings { settled[device.uid] = smoothed }
        }
        last?.readings = settled
        return settled
    }
}
