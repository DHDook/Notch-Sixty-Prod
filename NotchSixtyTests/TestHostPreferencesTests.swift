import XCTest
@testable import NotchSixty

/// E40 S7 (G16): a test host keeps its own preferences, so tests and the test host's window never read or write the
/// installed app's settings. In the app the store is `.standard`, as before.
@MainActor
final class TestHostPreferencesTests: XCTestCase {
    private var processIdentifier: Int32 { ProcessInfo.processInfo.processIdentifier }
    private var suiteName: String { ProductProcessEnvironment.testPreferencesSuiteName(processIdentifier: processIdentifier) }

    /// The suite alone: `object(forKey:)` would also search the global domain.
    private var stored: [String: Any] {
        ProductProcessEnvironment.preferences.persistentDomain(forName: suiteName) ?? [:]
    }

    func testTheAppKeepsStandard() {
        XCTAssertTrue(
            ProductProcessEnvironment.preferences(isHostingTests: false, processIdentifier: processIdentifier)
                === UserDefaults.standard)
    }

    func testThisTestHostUsesASuiteOfItsOwn() {
        XCTAssertFalse(ProductProcessEnvironment.preferences === UserDefaults.standard)
        XCTAssertNotEqual(
            suiteName,
            ProductProcessEnvironment.testPreferencesSuiteName(processIdentifier: processIdentifier + 1),
            "two workers get two suites")
        let key = "e40.s7.probe.\(UUID().uuidString)"
        ProductProcessEnvironment.preferences.set(true, forKey: key)
        XCTAssertEqual(stored[key] as? Bool, true)
        XCTAssertNil(UserDefaults.standard.object(forKey: key), "nothing written to the shared domain")
    }

    func testTheSuitesFileIsInTheTemporaryDirectory() {
        ProductProcessEnvironment.preferences.set(true, forKey: "e40.s7.file")
        CFPreferencesAppSynchronize(suiteName as CFString)
        XCTAssertTrue(suiteName.hasPrefix(FileManager.default.temporaryDirectory.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: suiteName + ".plist"))
    }

    /// Stores made without one, under the keys the app uses.
    func testStoresMadeWithoutOneUseTheSuite() {
        UserDefaultsRateFollowingStore().isEnabled = true
        MeterHoldChoice.default.store()
        ApplicationPreferences().volumeStepResolution = .fine
        OutputSelectionMode.store(.fixed)
        XCTAssertNotNil(stored[PreferenceKeys.Meters.peakHold])
        XCTAssertNotNil(stored[OutputSelectionMode.defaultsKey])
        XCTAssertEqual(
            stored[PreferenceKeys.Application.volumeStepResolution] as? Int,
            ApplicationVolumeStepResolution.fine.rawValue)
        XCTAssertTrue(UserDefaultsRateFollowingStore().isEnabled)
    }

    func testTheResetAfterEachTestEmptiesTheSuite() {
        ProductProcessEnvironment.preferences.set(3, forKey: CorrectionFreshnessSettings.defaultsKey)
        TestProcessIsolation.clearPreferences()
        XCTAssertTrue(stored.isEmpty, "\(stored.keys.sorted())")
    }
}
