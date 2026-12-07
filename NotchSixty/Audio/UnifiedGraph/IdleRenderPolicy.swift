import Foundation

/// E23 S5b: Swift's half of the idle render path (design note Q14). The core decides from the live snapshot whether a block of
/// exact digital silence may be skipped; Swift owns one switch, `n60_graph_set_idle_policy`, and holds it off while an ANC lane
/// feed needs every block. The engine never reads the flag.
///
/// The switch is on only when all of these hold: the `e23.idle-render` flag (read once at launch, like
/// `ParallelRenderPolicy`), the host belongs to a live transport (stereo, N-channel or binaural; measurement, export and
/// offline hosts never opt in), and no ANC lane feed is bound to the host. E23 S9 (G70): there is no other hold. A measurement through the live path
/// either runs the generator (a core blocker) or plays program audio (not silence), and an idle block's output equals the
/// rendered one within 2^-24 (`IdleRenderWiringTests`), so a capture never needs the graph held out of idle.
enum IdleRenderPolicy {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var flagOn = false

    static var isEnabled: Bool {
        lock.lock(); defer { lock.unlock() }
        return flagOn
    }

    @MainActor static func refresh(_ flags: FeatureFlags? = nil) {
        let value = (flags ?? FeatureFlags()).isEnabled(.idleRender)
        lock.lock(); flagOn = value; lock.unlock()
    }

    /// Test seam: sets the launch value directly.
    static func setEnabledForTesting(_ value: Bool) {
        lock.lock(); flagOn = value; lock.unlock()
    }

    /// The value posted to the core. Pure, so a test checks every combination.
    static func policy(flag: Bool, optedIn: Bool, ancFeedBound: Bool) -> Bool {
        flag && optedIn && !ancFeedBound
    }
}
