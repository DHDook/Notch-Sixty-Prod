import XCTest
@testable import NotchSixty

/// E12 S31b: `e12.setup-flow` and `e12.simple-expert-modes` are graduated (default on, available, never armed).
/// E38 I11 (owner, 11 Dec 2026): simple mode is withdrawn; `e12.simple-expert-modes` stays registered until FC but
/// nothing reads it. `SimpleModeRemovalTests` covers the full app and the old stored values.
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
}
