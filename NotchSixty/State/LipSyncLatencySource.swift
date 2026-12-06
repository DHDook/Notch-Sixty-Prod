import Foundation

/// E31 S3 (closes E36 G13): the production `latencySource` of `AudioInputPathModel`. While the virtual driver is the input,
/// `DriverInputCoordinator` writes what this returns to the driver (`N60_VD_PROP_LATENCY`), so macOS and video players get
/// the delay "to the speaker": the lip-sync total's "added by Notch Sixty" plus the output device's latency, in frames at
/// the output rate. The coordinator calls it on engage and on its two-second poll, so the value follows rate, buffer,
/// satellite and rack changes within one poll.
///
/// Behind `e31.signal-path` until E31 S7 graduates it: with the flag off it returns nil and nothing is written, as before.
/// Control plane only (main actor); it reads Core Audio properties and takes the graph host's lock, never the audio thread.
@MainActor
enum LipSyncLatencySource {
    static func make(
        enabled: @escaping @MainActor () -> Bool = { FeatureFlags().isEnabled(.signalPath) },
        totals: @escaping @MainActor () -> SignalPathTotals?
    ) -> () -> DriverLatencyInputs? {
        // The coordinator that calls this is main-actor isolated (`DriverInputCoordinator`).
        { MainActor.assumeIsolated { enabled() ? totals()?.driverLatencyInputs : nil } }
    }
}
