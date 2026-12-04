import XCTest
@testable import NotchSixty

/// E1 S12 (E23 G72): parallel XCTest workers and consecutive tests never see each other's feature-flag overrides or the
/// process-wide graph policies another test changed. Each worker keeps its overrides in a suite of its own process
/// (`FeatureFlags.overrideDefaults`), and the bundle's principal class (`TestProcessIsolation`) puts the overrides and the
/// launch-time policies back after every test. The app outside XCTest still uses `.standard`.
@MainActor
final class FeatureFlagIsolationTests: XCTestCase {
    /// A graduated flag, so "on" is its launch value outside the flags-off matrix.
    private let flag = FeatureFlag.mimoTreatment
    private static let leftoverFlag = FeatureFlag.idleRender

    func testTheAppKeepsStandardAndEachWorkerProcessGetsItsOwnSuite() throws {
        XCTAssertNil(FeatureFlags.overrideSuiteName(environment: [:], processIdentifier: 4_321), "the app keeps .standard")
        let hosting = ["XCTestConfigurationFilePath": "/tmp/x.xctestconfiguration"]
        let first = try XCTUnwrap(FeatureFlags.overrideSuiteName(environment: hosting, processIdentifier: 4_321))
        let second = try XCTUnwrap(FeatureFlags.overrideSuiteName(environment: hosting, processIdentifier: 4_322))
        XCTAssertNotEqual(first, second, "two workers (two processes) get two suites")
        XCTAssertTrue(first.hasPrefix(FeatureFlags.testOverrideSuitePrefix))
        XCTAssertFalse(FeatureFlags.overrideDefaults === UserDefaults.standard, "this test host does not use the shared domain")
        let process = ProcessInfo.processInfo
        XCTAssertEqual(
            FeatureFlags.overrideSuiteName(environment: process.environment, processIdentifier: process.processIdentifier),
            FeatureFlags.testOverrideSuitePrefix + String(process.processIdentifier))
    }

    /// Two worker processes, each with the store its process id names: an override in one is invisible to the other.
    func testAnOverrideInOneWorkersStoreIsInvisibleToAnother() throws {
        let hosting = ["XCTestConfigurationFilePath": "/tmp/x.xctestconfiguration"]
        let names = try [90_001, 90_002].map {
            try XCTUnwrap(FeatureFlags.overrideSuiteName(environment: hosting, processIdentifier: Int32($0)))
        }
        let stores = try names.map { try XCTUnwrap(UserDefaults(suiteName: $0)) }
        defer { for (store, name) in zip(stores, names) { store.removePersistentDomain(forName: name) } }
        let workerA = FeatureFlags(defaults: stores[0], policy: .storedOverrides, arguments: [], environment: [:])
        let workerB = FeatureFlags(defaults: stores[1], policy: .storedOverrides, arguments: [], environment: [:])
        XCTAssertTrue(workerA.isEnabled(flag))
        workerA.setEnabled(false, for: flag)
        XCTAssertFalse(workerA.isEnabled(flag))
        XCTAssertTrue(workerB.isEnabled(flag), "worker B never sees worker A's override")
        XCTAssertTrue(FeatureFlags(defaults: stores[1], policy: .storedOverrides, arguments: [], environment: [:]).isEnabled(flag))
    }

    /// Another worker writing an override into the app's shared `.standard` domain (where every worker's overrides used to
    /// go) changes nothing here, for the instance read and for the process-wide read the graph builders use.
    func testAWriteToTheSharedDomainDoesNotReachThisWorker() {
        let key = FeatureFlags.key(for: flag)
        let saved = UserDefaults.standard.object(forKey: key)
        defer { if let saved { UserDefaults.standard.set(saved, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) } }
        let instanceBefore = FeatureFlags().isEnabled(flag)
        let processWideBefore = FeatureFlags.isEnabledProcessWide(flag)
        UserDefaults.standard.set(!processWideBefore, forKey: key)
        XCTAssertEqual(FeatureFlags().isEnabled(flag), instanceBefore)
        XCTAssertEqual(FeatureFlags.isEnabledProcessWide(flag), processWideBefore)
    }

    /// This worker's override stays in its own suite, so it cannot reach another worker through `.standard`.
    func testThisWorkersOverrideStaysOutOfTheSharedDomain() throws {
        let flags = FeatureFlags()
        try XCTSkipUnless(flags.canEditOverrides, "release builds store no overrides")
        let key = FeatureFlags.key(for: flag)
        let sharedBefore = UserDefaults.standard.object(forKey: key) as? Bool
        flags.setEnabled(false, for: flag)
        XCTAssertEqual(FeatureFlags.overrideDefaults.object(forKey: key) as? Bool, false)
        XCTAssertEqual(UserDefaults.standard.object(forKey: key) as? Bool, sharedBefore, "nothing written to the shared domain")
        XCTAssertFalse(FeatureFlags.isEnabledProcessWide(flag))
    }

    /// The reset the principal class runs after each test: no override left, and the launch policies re-read.
    func testTheResetClearsOverridesAndRestoresTheLaunchPolicies() throws {
        let flags = FeatureFlags()
        try XCTSkipUnless(flags.canEditOverrides, "release builds store no overrides")
        flags.setEnabled(false, for: .outputProtection)
        UnifiedGraphOutputProtection.refresh(flags)
        XCTAssertNil(UnifiedGraphOutputProtection.current())
        ParallelRenderPolicy.setEnabledForTesting(!FeatureFlags.isEnabledProcessWide(.parallelRender))
        IdleRenderPolicy.setEnabledForTesting(!FeatureFlags.isEnabledProcessWide(.idleRender))

        TestProcessIsolation.restoreLaunchState()

        XCTAssertNil(FeatureFlags.overrideDefaults.object(forKey: FeatureFlags.key(for: .outputProtection)))
        let launch = FeatureFlags()
        XCTAssertEqual(UnifiedGraphOutputProtection.current(),
                       launch.isEnabled(.outputProtection) ? UnifiedGraphOutputProtection() : nil)
        XCTAssertEqual(ParallelRenderPolicy.isEnabled, launch.isEnabled(.parallelRender))
        XCTAssertEqual(IdleRenderPolicy.isEnabled, launch.isEnabled(.idleRender))
    }

    func testTheBundleInstallsTheIsolationObserver() {
        let principal = Bundle(for: Self.self).object(forInfoDictionaryKey: "NSPrincipalClass") as? String
        XCTAssertEqual(principal, "N60TestProcessIsolation")
        XCTAssertTrue(NSClassFromString("N60TestProcessIsolation") is TestProcessIsolation.Type)
    }

    // Two consecutive tests (methods run in name order within a class): the first leaves an override and a changed policy
    // behind on purpose; the second sees neither, because the observer reset them in between.

    func testZ1LeavesAnOverrideAndAPolicyBehind() throws {
        let flags = FeatureFlags()
        try XCTSkipUnless(flags.canEditOverrides, "release builds store no overrides")
        flags.setEnabled(!flags.isEnabled(Self.leftoverFlag), for: Self.leftoverFlag)
        UnifiedGraphOutputProtection.refresh(
            FeatureFlags(policy: .launchArgumentOnly, arguments: [FeatureFlags.launchArgument, "-" + FeatureFlag.outputProtection.id]))
        XCTAssertNotNil(FeatureFlags.overrideDefaults.object(forKey: FeatureFlags.key(for: Self.leftoverFlag)))
        XCTAssertNil(UnifiedGraphOutputProtection.current())
    }

    func testZ2SeesNothingTheEarlierTestLeft() {
        XCTAssertNil(FeatureFlags.overrideDefaults.object(forKey: FeatureFlags.key(for: Self.leftoverFlag)),
                     "an override from the previous test is gone")
        XCTAssertEqual(UnifiedGraphOutputProtection.current(),
                       FeatureFlags().isEnabled(.outputProtection) ? UnifiedGraphOutputProtection() : nil,
                       "the output protection policy is back at its launch value")
    }
}
