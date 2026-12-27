import AppKit
import SwiftUI
import XCTest
@testable import NotchSixty

/// E38 I11 (owner, 11 Dec 2026): simple mode is withdrawn from v1. Everyone gets the full app; an old stored or
/// backed-up "simple" loads cleanly and changes nothing; the graduated `e12.simple-expert-modes` flag stays registered
/// until FC but no code reads it.
@MainActor
final class SimpleModeRemovalTests: XCTestCase {
    private let sizes = [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)]

    private func suite() throws -> (UserDefaults, String) {
        let name = testSuiteName("e38-i11-\(UUID().uuidString)")
        return (try XCTUnwrap(UserDefaults(suiteName: name)), name)
    }

    func testGraduatedFlagStaysRegisteredUntilFlagCleanup() {
        XCTAssertTrue(FeatureFlag.all.contains(.simpleExpertModes))
        XCTAssertTrue(FeatureFlag.simpleExpertModes.graduated)
    }

    func testSidebarListsEveryPageWhateverIsStored() {
        let stored = ProductProcessEnvironment.preferences.object(forKey: PreferenceKeys.Application.interfaceMode)
        defer { ProductProcessEnvironment.preferences.set(stored, forKey: PreferenceKeys.Application.interfaceMode) }
        let full = ProductionSection.sidebarGroups().flatMap(\.sections)
        for value in ["simple", "expert", "junk"] {
            ProductProcessEnvironment.preferences.set(value, forKey: PreferenceKeys.Application.interfaceMode)
            XCTAssertEqual(ProductionSection.sidebarGroups().flatMap(\.sections), full, value)
        }
        for page in [ProductionSection.system, .headphones, .equalizer, .activeAcoustics] {
            XCTAssertTrue(full.contains(page), "\(page) is listed")
        }
    }

    func testStoredSimpleIsNeitherBackedUpNorKeptByReset() throws {
        let (defaults, name) = try suite()
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("simple", forKey: PreferenceKeys.Application.interfaceMode)
        let preferences = ApplicationPreferences(defaults: defaults)
        XCTAssertNil(preferences.makeBackupSnapshot().interfaceMode, "the retired value is never written to a backup")
        XCTAssertTrue(SettingsPreferenceKeys.keys.contains(PreferenceKeys.Application.interfaceMode))
        preferences.restoreDefaultSettings()
        XCTAssertNil(defaults.object(forKey: PreferenceKeys.Application.interfaceMode))
    }

    func testOldBackupWithSimpleDecodesRestoresAndClearsTheValue() throws {
        let (defaults, name) = try suite()
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = ApplicationPreferences(defaults: defaults)
        var snapshot = preferences.makeBackupSnapshot()
        snapshot.appearance = "dark"
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot)) as? [String: Any])
        XCTAssertNil(object["interfaceMode"], "a new backup carries no mode")
        for old in ["simple", "expert", "bogus"] {
            object["interfaceMode"] = old
            let decoded = try JSONDecoder().decode(
                NotchSixtyBackupPreferences.self, from: JSONSerialization.data(withJSONObject: object))
            XCTAssertEqual(decoded.interfaceMode, old, "old backups still decode")
            defaults.set("simple", forKey: PreferenceKeys.Application.interfaceMode)
            try preferences.restoreBackupSnapshot(decoded)
            XCTAssertNil(defaults.object(forKey: PreferenceKeys.Application.interfaceMode), old)
            XCTAssertEqual(preferences.appearance, .dark, "the rest of the backup restores")
        }
    }

    func testSetupGraphsStartPerSeat() throws {
        let rig = try OfflineSetupRig(rate: 48_000, seats: 3, outputChannels: 2)
        defer { rig.tearDown() }
        XCTAssertEqual(rig.model.graphDetail, .expert)
    }

    func testCorrectionLimitOverrideIsClampedAndFeedsTheLimit() throws {
        let rig = try OfflineSetupRig(rate: 48_000, seats: 3, outputChannels: 2)
        defer { rig.tearDown() }
        let model = rig.model
        model.verdictsEnabled = true
        XCTAssertEqual(model.correctionLimitHz, SystemSetupCorrectionLimit.defaultHz)
        model.setCorrectionLimitOverride(500)
        XCTAssertEqual(model.correctionLimitHz, 500)
        model.setCorrectionLimitOverride(5_000)
        XCTAssertEqual(model.correctionLimitHz, 1_000)
        model.setCorrectionLimitOverride(10)
        XCTAssertEqual(model.correctionLimitHz, 60)
        model.setCorrectionLimitOverride(.nan)
        XCTAssertEqual(model.correctionLimitHz, SystemSetupCorrectionLimit.defaultHz)
    }

    /// AGENTS.md section 13: the Correction step, which now always carries the limit control, fits both screens even
    /// with an old "simple" stored.
    func testCorrectionStepWithLimitControlFitsBothScreens() throws {
        let stored = ProductProcessEnvironment.preferences.object(forKey: PreferenceKeys.Application.interfaceMode)
        defer { ProductProcessEnvironment.preferences.set(stored, forKey: PreferenceKeys.Application.interfaceMode) }
        ProductProcessEnvironment.preferences.set("simple", forKey: PreferenceKeys.Application.interfaceMode)
        let rig = try OfflineSetupRig(rate: 48_000, seats: 3, outputChannels: 2)
        defer { rig.tearDown() }
        rig.model.verdictsEnabled = true
        let limit = try XCTUnwrap(rig.model.correctionLimitHz)
        // Hosted SwiftUI sliders are not AppKit controls here, so the row's own ideal width is measured too.
        let ideal = NSHostingView(rootView: SystemSetupCorrectionLimitControl(model: rig.model, limitHz: limit).fixedSize())
            .fittingSize.width
        XCTAssertGreaterThan(ideal, 0)
        for size in sizes {
            XCTAssertLessThanOrEqual(ideal + 2 * DesignSpacing.xl.pt, size.width, "limit row ideal width \(ideal)")
            let page = HostedPage(SystemSetupCorrectionStep(model: rig.model).padding(DesignSpacing.xl.pt), size: size)
            for control in page.controls {
                let frame = control.view.convert(control.view.bounds, to: page.hosting)
                XCTAssertGreaterThanOrEqual(frame.minX, -0.5, "\(control.searchText) at \(size.width)")
                XCTAssertLessThanOrEqual(frame.maxX, size.width + 0.5, "\(control.searchText) at \(size.width)")
            }
        }
    }

    func testSettingsGeneralHasNoInterfaceChoiceAndFits() throws {
        XCTAssertEqual(SettingsTab.general.cardTitles(offersDeveloperSwitch: false).first, "Appearance")
        XCTAssertFalse(SettingsTab.general.cardTitles(offersDeveloperSwitch: true, offersFollowOutput: true).contains("Interface"))
        let (defaults, name) = try suite()
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("simple", forKey: PreferenceKeys.Application.interfaceMode)
        let product = ProductController(audioEngine: AudioIOEngine())
        let flags = FeatureFlags(
            known: FeatureFlag.all, defaults: defaults, policy: .storedOverrides, arguments: [], environment: [:])
        flags.setEnabled(true, for: .settingsPage)
        flags.setEnabled(true, for: .simpleExpertModes)
        let view = ProductionSettingsView(
            preferences: ApplicationPreferences(defaults: defaults), product: product, featureFlags: flags)
        for size in sizes {
            let page = HostedPage(view.tabCards(.general).padding(DesignSpacing.xl.pt), size: size)
            XCTAssertFalse(page.controls.contains { $0.items.contains("Expert") || $0.items.contains("Simple") },
                           "no Simple/Expert picker at \(size.width)")
            for control in page.controls {
                let frame = control.view.convert(control.view.bounds, to: page.hosting)
                XCTAssertLessThanOrEqual(frame.maxX, size.width + 0.5, "\(control.searchText) at \(size.width)")
            }
        }
    }
}
