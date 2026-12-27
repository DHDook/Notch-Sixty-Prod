import AppKit
import SwiftUI
import XCTest
@testable import NotchSixty

@MainActor
final class SettingsTabsTests: XCTestCase {
    private var suiteName = testSuiteName("")
    private var defaults: UserDefaults!

    override func setUp() async throws {
        suiteName = testSuiteName("SettingsTabsTests.\(UUID().uuidString)")
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    /// E12 S25: graduated (E12 S25b). Available by default in release builds; a launch argument switches it off.
    func testFlagIsRegisteredAndGraduated() throws {
        XCTAssertTrue(FeatureFlag.all.contains(.settingsPage))
        XCTAssertTrue(FeatureFlag.settingsPage.graduated)
        XCTAssertTrue(FeatureFlag.settingsPage.resolvedDefault)
        let on = FeatureFlags(known: FeatureFlag.all, defaults: defaults, policy: .launchArgumentOnly, arguments: [], environment: [:])
        XCTAssertTrue(on.isEnabled(.settingsPage))
        let off = FeatureFlags(
            known: FeatureFlag.all, defaults: defaults, policy: .launchArgumentOnly,
            arguments: ["-NotchSixtyFeatures", "-\(FeatureFlag.settingsPage.id)"], environment: [:])
        XCTAssertFalse(off.isEnabled(.settingsPage))
    }

    func testFiveTabsInOrderWithTheirCards() {
        XCTAssertEqual(
            SettingsTab.visible(automationEnabled: false).map(\.title), ["General", "Volume", "Privacy", "Data", "About"])
        XCTAssertEqual(
            SettingsTab.visible(automationEnabled: true).map(\.title),
            ["General", "Volume", "Shortcuts", "Privacy", "Data", "About"])
        XCTAssertEqual(SettingsTab.volume.cardTitles(offersDeveloperSwitch: false), ["Volume & Feedback"])
        XCTAssertEqual(SettingsTab.privacy.cardTitles(offersDeveloperSwitch: false), ["Permissions"])
        XCTAssertEqual(
            SettingsTab.data.cardTitles(offersDeveloperSwitch: false),
            ["Backup & Restore", "Automatic Backups", "Reset & Erase"])
        let general = SettingsTab.general.cardTitles(offersDeveloperSwitch: false)
        XCTAssertEqual(general, ["Appearance", "App Presence", "Startup", "Presets", "Page Displays"])
        XCTAssertTrue(SettingsTab.general.cardTitles(offersDeveloperSwitch: true).contains("Developer Tools"))
        XCTAssertEqual(
            SettingsTab.about.cardTitles(offersDeveloperSwitch: true),
            ["About", "Licenses", "Privacy Statement", "Help & Support"])
    }

    /// E15 S4 (G9, G14): the Follow macOS Output and Schedules cards belong to the General tab while the flag is on.
    func testGeneralTabListsFollowOutputAndSchedulesWhenOffered() {
        let general = SettingsTab.general.cardTitles(offersDeveloperSwitch: false, offersFollowOutput: true)
        XCTAssertEqual(
            general, ["Appearance", "App Presence", "Startup", "Presets", "Follow macOS Output", "Page Displays"])
    }

    func testReleaseBuildOffersNoDeveloperSwitchAndIgnoresStoredValue() {
        XCTAssertFalse(DeveloperToolsPolicy.offersSwitch(policy: .launchArgumentOnly))
        XCTAssertTrue(DeveloperToolsPolicy.offersSwitch(policy: .storedOverrides))
        // A stored "on" from an older build is ignored in release.
        XCTAssertFalse(DeveloperToolsPolicy.isShown(
            stored: true, settingsPageEnabled: true, policy: .launchArgumentOnly, arguments: []))
        // The launch argument shows the menu in release.
        XCTAssertTrue(DeveloperToolsPolicy.isShown(
            stored: false, settingsPageEnabled: true, policy: .launchArgumentOnly,
            arguments: ["NotchSixty", DeveloperToolsPolicy.launchArgument]))
        // Debug builds keep the stored switch.
        XCTAssertTrue(DeveloperToolsPolicy.isShown(
            stored: true, settingsPageEnabled: true, policy: .storedOverrides, arguments: []))
        XCTAssertFalse(DeveloperToolsPolicy.isShown(
            stored: false, settingsPageEnabled: true, policy: .storedOverrides, arguments: []))
    }

    func testFlagOffKeepsTodaysDeveloperBehaviour() {
        XCTAssertTrue(DeveloperToolsPolicy.isShown(
            stored: true, settingsPageEnabled: false, policy: .launchArgumentOnly, arguments: []))
        XCTAssertFalse(DeveloperToolsPolicy.isShown(
            stored: false, settingsPageEnabled: false, policy: .launchArgumentOnly, arguments: []))
    }

    func testDisplayResetRemovesOnlyDisplayKeys() {
        let others = [
            PreferenceKeys.Application.appearance, PreferenceKeys.Application.showDeveloperTools,
            PreferenceKeys.abComparisonEnabled, PreferenceKeys.vuMetersEnabled,
            PreferenceKeys.quietZoneSurveys, "feature.e12.settings-page"
        ]
        for key in PageDisplayPreferences.keys { defaults.set("x", forKey: key) }
        for key in others { defaults.set("keep", forKey: key) }

        PageDisplayPreferences.reset(defaults)

        for key in PageDisplayPreferences.keys {
            XCTAssertNil(defaults.object(forKey: key), key)
        }
        for key in others {
            XCTAssertEqual(defaults.string(forKey: key), "keep", key)
        }
    }

    func testDisplayKeysCoverMetersEqualizerAndEveryCurvePanel() {
        let keys = Set(PageDisplayPreferences.keys)
        XCTAssertTrue(keys.contains(PreferenceKeys.Meters.scaleFloorDB))
        XCTAssertTrue(keys.contains(PreferenceKeys.Equalizer.graphYRange))
        XCTAssertTrue(keys.contains(PreferenceKeys.Equalizer.programAnalyser))
        for source in GainReductionSource.allCases {
            XCTAssertTrue(keys.contains(PreferenceKeys.Dynamics.showTransferCurve(source.rawValue)))
        }
        XCTAssertEqual(keys.count, PageDisplayPreferences.keys.count)
    }

    func testAboutContentHasLicencesAndPrivacyStatement() throws {
        let licences = try XCTUnwrap(SettingsAboutContent.licenceText(bundle: Bundle(for: FeatureFlags.self)))
        XCTAssertTrue(licences.contains("Third-Party Notices"))
        XCTAssertFalse(licences.contains("libmysofa"), "the vendored SOFA reader was retired in E21 G66b")
        XCTAssertFalse(SettingsAboutContent.privacyStatement.isEmpty)
        XCTAssertTrue(SettingsAboutContent.privacyStatement.contains("does not send"))
    }

    func testAboutPageFitsTheMinimumSettingsWidth() {
        let view = SettingsAboutView(version: "1.0", build: "1", onCopyDiagnostics: {}, licenceText: "text")
            .frame(width: 520)
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: 520, height: 900)
        host.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(host.fittingSize.width, 520.5)
    }
}
