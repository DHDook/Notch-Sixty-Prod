import Foundation
import Synchronization

/// E23 S5b: Swift's half of the idle render path (design note Q14). The core decides from the live snapshot whether a block of
/// exact digital silence may be skipped; Swift owns one switch, `n60_graph_set_idle_policy`. The engine never reads the flag.
///
/// The switch is on only when both hold: the `e23.idle-render` flag (read once at launch, like `ParallelRenderPolicy`) and
/// the host belongs to a live transport (stereo, N-channel or binaural; measurement, export and offline hosts never opt in).
/// A bound ANC lane feed does not hold it off (E23 G126): the core asks the feed on every silent block whether it is
/// quiescent (`N60AncLaneFeedQuiescent`), and a processor bound without such a query blocks idle. E23 S9 (G70): there is no
/// other hold. A measurement through the live path either runs the generator (a core blocker) or plays program audio (not
/// silence), and an idle block's output equals the rendered one within 2^-24 (`IdleRenderWiringTests`), so a capture never
/// needs the graph held out of idle.
enum IdleRenderPolicy {
    private static let flagOn = Mutex(false)

    static var isEnabled: Bool { flagOn.withLock { $0 } }

    @MainActor static func refresh(_ flags: FeatureFlags? = nil) {
        let value = (flags ?? FeatureFlags()).isEnabled(.idleRender)
        flagOn.withLock { $0 = value }
    }

    /// Test seam: sets the launch value directly.
    static func setEnabledForTesting(_ value: Bool) {
        flagOn.withLock { $0 = value }
    }

    /// The value posted to the core. Pure, so a test checks every combination.
    static func policy(flag: Bool, optedIn: Bool) -> Bool {
        flag && optedIn
    }
}
