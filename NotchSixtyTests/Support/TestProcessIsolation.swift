import Foundation
import XCTest
@testable import NotchSixty

/// E1 S12 (E23 G72): the test bundle's principal class (`INFOPLIST_KEY_NSPrincipalClass`). It puts every test back on the
/// state the test host launched with, so a test sees the same process-wide state whichever worker runs it and in whatever
/// order parallel testing hands it the classes.
///
/// Two kinds of state leaked between tests before:
/// - Feature-flag overrides. They now live in a per-process suite (`FeatureFlags.overrideDefaults`), not in the app's
///   `.standard` domain that every parallel worker shares; this observer empties that suite after each test.
/// - The process-wide graph policies the app copies from the flags once at launch (`UnifiedGraphFIRScheme`,
///   `UnifiedGraphOutputProtection`, `ParallelRenderPolicy`, `IdleRenderPolicy`, `UnifiedGraphLiveHeadphoneTuning`). A test
///   that switched one off and "restored" it to off (for example output protection) left later tests in the same worker
///   with a graph that refuses a MIMO stage (no hard limit), which is the G72 failure. They are re-read from the flags
///   after each test, as `ProductController` reads them at launch.
@objc(N60TestProcessIsolation)
final class TestProcessIsolation: NSObject, XCTestObservation {
    override init() {
        super.init()
        XCTestObservationCenter.shared.addTestObserver(self)
    }

    func testCaseDidFinish(_ testCase: XCTestCase) {
        Self.onMain { Self.restoreLaunchState() }
    }

    func testBundleDidFinish(_ testBundle: Bundle) {
        let process = ProcessInfo.processInfo
        if let name = FeatureFlags.overrideSuiteName(environment: process.environment, processIdentifier: process.processIdentifier) {
            FeatureFlags.overrideDefaults.removePersistentDomain(forName: name)
        }
    }

    /// Clears every stored flag override of this process and re-reads the launch-time graph policies from the flags.
    @MainActor static func restoreLaunchState() {
        clearFlagOverrides()
        UnifiedGraphFIRScheme.refresh()
        UnifiedGraphOutputProtection.refresh(settings: OutputProtectionSettings())
        ParallelRenderPolicy.refresh()
        IdleRenderPolicy.refresh()
        UnifiedGraphLiveHeadphoneTuning.refresh()
    }

    /// Removes every `feature.` key from this process's override store (never `.standard` while hosting tests).
    static func clearFlagOverrides() {
        let store = FeatureFlags.overrideDefaults
        for key in store.dictionaryRepresentation().keys where key.hasPrefix(PreferenceKeys.featureFlagPrefix) {
            store.removeObject(forKey: key)
        }
    }

    private static func onMain(_ body: @MainActor @Sendable () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated(body)
        } else {
            DispatchQueue.main.sync { MainActor.assumeIsolated(body) }
        }
    }
}
