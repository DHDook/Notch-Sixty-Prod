import XCTest
@testable import NotchSixty

/// E12 S31b: `e12.setup-flow` and `e12.simple-expert-modes` are graduated (default on, available, never armed).
/// Flag-on cases skip under the nightly flags-off matrix (`NOTCHSIXTY_GRADUATED_FLAGS_OFF`); the flags-off path is
/// covered by `testFlagsOffPathStaysReachable` and the launch-argument case.
@MainActor
final class SetupModesGraduationTests: XCTestCase {
    private static var rates: [Double] { SystemSetupEndToEndTests.rates }
    private let flags = [FeatureFlag.setupFlow, FeatureFlag.simpleExpertModes]

    private func skipUnderFlagsOffMatrix() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] == "1",
                      "the flags-off matrix forces graduated flags off")
    }

    func testFlagsAreGraduatedAndStayRegistered() {
        for flag in flags {
            XCTAssertTrue(flag.graduated, flag.id)
            XCTAssertTrue(FeatureFlag.all.contains(flag), flag.id)
        }
    }

    func testReleaseDefaultsOnAndLaunchArgumentSwitchesEachOff() throws {
        let store = try XCTUnwrap(UserDefaults(suiteName: "s31b-\(UUID().uuidString)"))
        let on = FeatureFlags(known: FeatureFlag.all, defaults: store, policy: .launchArgumentOnly, arguments: [], environment: [:])
        for flag in flags {
            XCTAssertTrue(on.isEnabled(flag), flag.id)
            let off = FeatureFlags(known: FeatureFlag.all, defaults: store, policy: .launchArgumentOnly,
                                   arguments: ["-NotchSixtyFeatures", "-\(flag.id)"], environment: [:])
            XCTAssertFalse(off.isEnabled(flag), flag.id)
        }
    }

    func testFlagsOffPathStaysReachable() {
        let overrides = FeatureFlags()
        overrides.resetOverrides()
        defer { overrides.resetOverrides() }
        for flag in flags {
            overrides.setEnabled(false, for: flag)
            XCTAssertFalse(overrides.isEnabled(flag), flag.id)
            // Off wins over on under the flags-off matrix, so the switch back on is checked only outside it.
            if ProcessInfo.processInfo.environment[FeatureFlags.graduatedOffEnvironmentKey] != "1" {
                overrides.setEnabled(true, for: flag)
                XCTAssertTrue(overrides.isEnabled(flag), flag.id)
            }
        }
        // Flag off: always expert, whatever is stored.
        XCTAssertEqual(InterfaceMode.effective(stored: "simple", flagEnabled: false), .expert)
        XCTAssertEqual(InterfaceMode.effective(stored: nil, flagEnabled: true), .simple)
        XCTAssertEqual(InterfaceMode.effective(stored: "expert", flagEnabled: true), .expert)
    }

    /// Menu command to a saved, verified profile through the production model, at the eight standard rates, with the
    /// graduated flag read as production reads it (no override set here).
    func testMenuCommandToSavedVerifiedProfileAtEveryRate() async throws {
        try skipUnderFlagsOffMatrix()
        XCTAssertTrue(FeatureFlags.isEnabledProcessWide(.setupFlow), "the menu command is listed by default")
        for rate in Self.rates {
            let label = "\(rate) Hz"
            let navigation = ProductionNavigation()
            navigation.selection = .dashboard
            SystemSetupMenuCommand.perform(navigation: navigation)
            XCTAssertEqual(navigation.requestedGuidedSetup, .full, label)
            XCTAssertEqual(navigation.selection, .system, label)

            let rig = try OfflineSetupRig(rate: rate)
            defer { rig.tearDown() }
            let model = rig.model
            XCTAssertTrue(model.verdictsEnabled, "\(label): verdicts are on by default once graduated")
            try await SystemSetupShellTests.driveToCorrectionApplied(rig, label: label)
            rig.trialPlayer.mainDelaySeconds = rig.engine.roomCorrectionConfiguration.lanes?.laneDelays.first { $0.lane == 0 }?.seconds ?? 0
            model.next()
            XCTAssertEqual(model.step, .verify, "\(label): \(model.message ?? "")")
            model.runVerification()
            for _ in 0..<600 where model.isVerifying { try? await Task.sleep(for: .milliseconds(50)) }
            XCTAssertEqual(model.choices.verificationPassed, true, "\(label): \(model.message ?? "")")
            model.next()
            XCTAssertEqual(model.step, .save, "\(label): \(model.message ?? "")")
            model.setProfileName("Graduation \(Int(rate))")
            model.save()
            XCTAssertNotNil(model.savedProfileName, "\(label): \(model.message ?? "")")
            XCTAssertNotNil(model.summary, label)
            XCTAssertNotNil(rig.profiles.selectedSystemProfile, "\(label): the saved profile is the selected one")
        }
    }

    /// Simple mode is the fresh-install default and hides pages only; expert shows all.
    func testSimpleModeIsTheFreshInstallDefaultAndHidesOnlyPages() throws {
        try skipUnderFlagsOffMatrix()
        XCTAssertEqual(InterfaceMode.effective(stored: nil, flagEnabled: FeatureFlags().isEnabled(.simpleExpertModes)), .simple)
        let groups = ProductionSection.sidebarGroups()
        let simple = InterfaceMode.simple.filtered(groups).flatMap(\.sections)
        XCTAssertEqual(Set(simple), InterfaceMode.simpleSections.subtracting([.dashboard, .speaker3D, .upmixer]),
                       "the Dashboard is its own sidebar row, outside the groups")
        XCTAssertEqual(InterfaceMode.expert.filtered(groups).flatMap(\.sections), groups.flatMap(\.sections))
    }

    /// G108: the stored mode is a setting. It travels in the backup, and "Restore default settings" removes it.
    func testInterfaceModeTravelsInBackupAndResetsToDefault() throws {
        let suite = "s31b-prefs-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = ApplicationPreferences(defaults: defaults)
        defaults.set(InterfaceMode.expert.rawValue, forKey: PreferenceKeys.Application.interfaceMode)
        let snapshot = preferences.makeBackupSnapshot()
        XCTAssertEqual(snapshot.interfaceMode, "expert")
        XCTAssertTrue(SettingsPreferenceKeys.keys.contains(PreferenceKeys.Application.interfaceMode))

        preferences.restoreDefaultSettings()
        XCTAssertNil(defaults.string(forKey: PreferenceKeys.Application.interfaceMode))
        try preferences.restoreBackupSnapshot(snapshot)
        XCTAssertEqual(defaults.string(forKey: PreferenceKeys.Application.interfaceMode), "expert")

        // An unknown value is ignored.
        var bad = snapshot
        bad.interfaceMode = "bogus"
        defaults.set("simple", forKey: PreferenceKeys.Application.interfaceMode)
        try preferences.restoreBackupSnapshot(bad)
        XCTAssertEqual(defaults.string(forKey: PreferenceKeys.Application.interfaceMode), "simple")
    }
}
