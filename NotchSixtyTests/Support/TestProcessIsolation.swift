import Foundation
import XCTest
@testable import NotchSixty

/// E1 S12 (E23 G72): the test bundle's principal class (`INFOPLIST_KEY_NSPrincipalClass`). It puts every test back on the
/// state the test host launched with, so a test sees the same process-wide state whichever worker runs it and in whatever
/// order parallel testing hands it the classes.
///
/// Two kinds of state leaked between tests before:
/// - Preferences, feature-flag overrides among them. They live in a per-process suite
///   (`ProductProcessEnvironment.preferences`, E40 G16), not in the app's `.standard` domain that the installed app and
///   every parallel worker share; this observer empties that suite after each test and removes its file at the end.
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
        let name = ProductProcessEnvironment.testPreferencesSuiteName(
            processIdentifier: ProcessInfo.processInfo.processIdentifier)
        ProductProcessEnvironment.preferences.removePersistentDomain(forName: name)
        CFPreferencesAppSynchronize(name as CFString)
        try? FileManager.default.removeItem(atPath: name + ".plist")
        TestSuiteNames.removeAll()
    }

    /// Clears every stored preference of this process and re-reads the launch-time graph policies from the flags.
    @MainActor static func restoreLaunchState() {
        clearPreferences()
        UnifiedGraphFIRScheme.refresh()
        UnifiedGraphOutputProtection.refresh(settings: OutputProtectionSettings())
        ParallelRenderPolicy.refresh()
        IdleRenderPolicy.refresh()
        UnifiedGraphLiveHeadphoneTuning.refresh()
    }

    /// Removes every key this process stored in its own suite (never `.standard`).
    static func clearPreferences() {
        let store = ProductProcessEnvironment.preferences
        let name = ProductProcessEnvironment.testPreferencesSuiteName(
            processIdentifier: ProcessInfo.processInfo.processIdentifier)
        for key in (store.persistentDomain(forName: name) ?? [:]).keys {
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
