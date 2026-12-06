import Foundation

/// E31 S3 (closes E36 G13): the production `latencySource` of `AudioInputPathModel`. While the virtual driver is the input,
/// `DriverInputCoordinator` writes what this returns to the driver (`N60_VD_PROP_LATENCY`), so macOS and video players get
/// the delay "to the speaker": the lip-sync total's "added by Notch Sixty" plus the output device's latency, in frames at
/// the output rate. The coordinator calls it on engage and on its two-second poll, so the value follows rate, buffer,
/// satellite and rack changes within one poll.
///
/// Behind `e31.signal-path` until E31 S7 graduates it: with the flag off it returns nil and nothing is written, as before.
/// Control plane only (main actor), never the audio thread.
///
/// E31 S7 part 2 (G13, G25): with `offMain`, the poll answers from the last off-main reading (Core Audio reads on a
/// utility task) and starts the next one, so the main actor makes no property reads; the value then follows a change
/// within two polls. The first read, and any read more than `maxAge` after the last reading (an engage after the driver
/// was off), read synchronously, so the driver never starts with a missing or long-stale delay. The source cannot tell an
/// engage from a poll, so an engage within `maxAge` of the last poll reports that poll's off-main reading and corrects on
/// the next poll. A synchronous read runs the core's latency description on the main actor (twice when a rack is staged
/// but not yet in the spec, `SignalPathModel.graphLatencyFrames`).
@MainActor
enum LipSyncLatencySource {
    static func make(
        enabled: @escaping @MainActor () -> Bool = { FeatureFlags().isEnabled(.signalPath) },
        totals: @escaping @MainActor () -> SignalPathTotals?,
        offMain: (@MainActor () async -> SignalPathTotals?)? = nil,
        maxAge: TimeInterval = 5,
        now: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) -> () -> DriverLatencyInputs? {
        guard let offMain else {
            // The coordinator that calls this is main-actor isolated (`DriverInputCoordinator`).
            return { MainActor.assumeIsolated { enabled() ? totals()?.driverLatencyInputs : nil } }
        }
        let cache = LipSyncLatencyCache(totals: totals, offMain: offMain, maxAge: maxAge, now: now)
        return { MainActor.assumeIsolated { enabled() ? cache.value() : nil } }
    }
}

/// The off-main reading behind `LipSyncLatencySource` (G13, G25). Main actor only; one refresh in flight at a time.
@MainActor
final class LipSyncLatencyCache {
    private let totals: @MainActor () -> SignalPathTotals?
    private let offMain: @MainActor () async -> SignalPathTotals?
    private let maxAge: TimeInterval
    private let now: @MainActor () -> TimeInterval
    /// The newest reading and the time its read started; a refresh that finishes after a newer synchronous read is dropped.
    private var cached: (inputs: DriverLatencyInputs?, at: TimeInterval)?
    private(set) var refreshing: Task<Void, Never>?
    /// Synchronous reads made (engage or a stale reading); tests pin that the poll makes none.
    private(set) var synchronousReads = 0

    init(totals: @escaping @MainActor () -> SignalPathTotals?, offMain: @escaping @MainActor () async -> SignalPathTotals?,
         maxAge: TimeInterval, now: @escaping @MainActor () -> TimeInterval) {
        self.totals = totals
        self.offMain = offMain
        self.maxAge = maxAge
        self.now = now
    }

    func value() -> DriverLatencyInputs? {
        let time = now()
        if let cached, time - cached.at <= maxAge {
            startRefresh()
            return cached.inputs
        }
        synchronousReads += 1
        let inputs = totals()?.driverLatencyInputs
        cached = (inputs, time)
        return inputs
    }

    private func startRefresh() {
        guard refreshing == nil else { return }
        let started = now()
        refreshing = Task { @MainActor [weak self] in
            guard let self else { return }
            let inputs = await self.offMain()?.driverLatencyInputs
            if (self.cached?.at ?? -.infinity) <= started { self.cached = (inputs, started) }
            self.refreshing = nil
        }
    }
}
