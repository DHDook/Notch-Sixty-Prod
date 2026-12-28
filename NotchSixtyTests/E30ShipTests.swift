import SwiftUI
import XCTest
@testable import NotchSixty

/// E30 S7 part 4: the graduated `e30.everyday` at its default, through the product's own wiring (`ProductController`, the
/// shipped root view), and the same with it switched off. What each control does to the sound is tested in its own class;
/// here the point is that the shipped app reaches it, that graduating changes no sound by itself, and where each value is kept.
@MainActor
final class E30ShipTests: XCTestCase {
    private static let sizes = [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)]
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private let flags = FeatureFlags()
    private var suite = testSuiteName(""), defaults = ProductProcessEnvironment.preferences

    override func setUp() async throws {
        suite = testSuiteName("E30ShipTests-\(UUID().uuidString)")
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDown() async throws {
        flags.resetOverrides()
        defaults.removePersistentDomain(forName: suite)
        ProductProcessEnvironment.preferences.removeObject(forKey: CorrectionFreshnessSettings.defaultsKey)
    }

    // MARK: Fixtures

    /// A DAC without a volume of its own.
    private final class NoDeviceVolume: MasterVolumeDeviceControlling {
        var onExternalChange: (() -> Void)?
        func inspect(deviceID: AudioDeviceID) throws -> MasterVolumeDeviceSnapshot { .init(capabilities: .softwareOnly, level: nil, muted: nil) }
        func setVolume(_ level: Double, deviceID: AudioDeviceID) throws { XCTFail("this output has no volume") }
        func setMuted(_ muted: Bool, deviceID: AudioDeviceID) throws {}
        func monitor(deviceID: AudioDeviceID?) throws {}
        func stopMonitoring() {}
    }

    private struct Reader: DefaultOutputDeviceReading {
        var uid: String?
        func defaultOutputDeviceUID() -> String? { uid }
    }

    private final class Observer: DefaultOutputChangeObserving {
        func start(onChange: @escaping @Sendable () -> Void) {}
        func stop() {}
    }

    private final class PreviousOutput: PreviousOutputStoring { var previousOutputUID: String? }

    /// "dac" selected, with `systemOutput` as what macOS plays to.
    private func makeEngine(rate: Double = 48_000, systemOutput: String? = "built-in") throws -> AudioIOEngine {
        let output = AudioOutputDevice(
            deviceID: 41, uid: "dac", name: "Desk DAC", nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: 2)
        let engine = AudioIOEngine(
            deviceCatalog: OfflineOutputCatalog(devices: [output]), masterVolumeController: NoDeviceVolume(),
            masterVolumeStore: UserDefaultsMasterVolumeStore(defaults: defaults))
        let monitor = DefaultOutputMonitor(reader: Reader(uid: systemOutput), observer: Observer())
        engine.volumeSafety.monitor = monitor
        engine.volumeSafety.previousOutput = PreviousOutput()
        engine.volumeSafety.membersOfOutput = { _ in [] }
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: "dac")
        waiting { await monitor.refresh() }
        return engine
    }

    private func waiting(_ work: @escaping @MainActor () async -> Void) {
        let done = expectation(description: "async step")
        Task { @MainActor in await work(); done.fulfill() }
        wait(for: [done], timeout: 20)
    }

    private func texts(_ page: HostedPage) -> [String] { page.selectableTexts.map(\.text) }

    private func assertFits(_ page: HostedPage, _ size: CGSize, _ what: String, line: UInt = #line) {
        for view in page.drawnControls + page.controls.map(\.view) + page.selectableTexts.map(\.view) {
            let frame = page.frame(view)
            guard frame.width > 0 else { continue }
            XCTAssertGreaterThanOrEqual(frame.minX, -0.5, "\(what) at \(size)", line: line)
            XCTAssertLessThanOrEqual(frame.maxX, size.width + 0.5, "\(what) at \(size)", line: line)
        }
    }

    // MARK: Graduation

    func testTheFlagIsGraduatedAndAReleaseUserCanSwitchItOff() {
        XCTAssertTrue(FeatureFlag.all.contains(.everyday))
        XCTAssertTrue(FeatureFlag.everyday.graduated)
        func release(_ arguments: [String]) -> Bool {
            FeatureFlags(known: FeatureFlag.all, defaults: defaults, policy: .launchArgumentOnly, arguments: arguments, environment: [:])
                .isEnabled(.everyday)
        }
        XCTAssertTrue(release([]))
        XCTAssertFalse(release(["-NotchSixtyFeatures", "-e30.everyday"]))
    }

    /// Every part of the epic is on in the product a user starts, and none of it with the flag off.
    func testTheProductTurnsEveryPartOnTogetherAndArmsNothing() throws {
        for on in [true, false] {
            if !on { flags.setEnabled(false, for: .everyday) }
            guard flags.isEnabled(.everyday) == on else { continue }  // the flags-off pass has no "on" half
            let engine = try makeEngine()
            let product = ProductController(audioEngine: engine)
            XCTAssertEqual(product.ambientCompensation.guidedBaselineEnabled, on)
            XCTAssertEqual(product.roomCorrectionProjects.everydayEnabled, on)
            XCTAssertEqual(engine.volumeSafety.isEnabled, on)
            XCTAssertEqual(engine.seatLevel.isEnabled, on)
            XCTAssertFalse(product.ambientCompensation.configuration.enabled, "Playback Adaptation waits for the user")
            XCTAssertNil(engine.volumeSafety.limitDB)
            XCTAssertFalse(engine.volumeSafety.remembersVolumePerSystem)
            XCTAssertNil(engine.seatLevelCalibration)
            XCTAssertEqual(CorrectionFreshnessSettings.months(), 0)
            XCTAssertFalse(product.activeQuietZone.arm.isArmed, "graduating arms nothing")
        }
    }

    /// Nothing chosen: the graph a start builds is the same with the flag on and off, at every rate.
    func testGraduatingChangesNoSoundAtEveryRate() throws {
        try requireGraduated(.everyday)
        for rate in Self.rates {
            func graph(_ on: Bool) throws -> UnifiedGraphSpec {
                if on { flags.resetOverrides() } else { flags.setEnabled(false, for: .everyday) }
                let engine = try makeEngine(rate: rate)
                XCTAssertEqual(engine.volumeSafety.isEnabled, on)
                try engine.setMasterMuted(false)
                try engine.setMasterVolumeLevel(0.5)
                var snapshot = try engine.stereoTransportStartGraph(sampleRate: rate)
                return try UnifiedGraphTranslator.stereoEligibility(snapshot: &snapshot, sampleRate: rate).get().makeSpec()
            }
            XCTAssertEqual(try graph(true), try graph(false), "at \(rate)")
        }
    }

    // MARK: Where each value is kept (design note 7)

    /// Correction strength and the contour's level source are part of a snapshot. The maximum level, the volume, the volume
    /// memory, Playback Adaptation and the reminder are not: a restore leaves them as they are.
    func testSnapshotsCarryWhatTheDesignNoteSaysAndNothingElse() throws {
        try requireGraduated(.everyday)
        let rig = try OfflineSetupRig(rate: 48_000)
        defer { rig.tearDown() }
        let engine = rig.engine, profiles = rig.profiles
        let store = ConfigurationSnapshotStore(url: rig.root.appendingPathComponent("e30-snapshots.json"))
        let snapshots = ConfigurationSnapshotService(engine: engine, profiles: profiles, store: store)
        XCTAssertTrue(snapshots.everydayEnabled)

        func set(strength: Double, source: LoudnessLevelSource) throws {
            profiles.setSelectedSystemCorrectionStrength(strength)
            var dynamics = engine.dynamicsConfiguration
            dynamics.loudnessContour.levelSource = source
            try engine.replaceDynamicsConfiguration(dynamics)
        }
        try set(strength: 0.4, source: .calibrated)
        try engine.setMasterVolumeLevel(0.6)
        let saved = snapshots.save(named: "Evening")

        try set(strength: 0.9, source: .systemVolume)
        let quiet = VolumeSafetyState.limitChoicesDB[3]
        try engine.setVolumeLimit(quiet)
        try engine.setMasterVolumeLevel(0.2)
        engine.volumeSafety.setRemembersVolumePerSystem(true)
        ProductProcessEnvironment.preferences.set(6, forKey: CorrectionFreshnessSettings.defaultsKey)
        let ambient = profiles.selectedSystemProfile?.state.ambientCompensation

        try snapshots.restore(saved.id)
        XCTAssertEqual(profiles.selectedSystemProfile?.state.effectiveCorrectionStrength, 0.4)
        XCTAssertEqual(engine.dynamicsConfiguration.loudnessContour.levelSource, .calibrated)
        XCTAssertEqual(engine.volumeSafety.limitDB, quiet, "a restore never moves the maximum level")
        XCTAssertEqual(engine.masterVolumeConfiguration.level, 0.2, accuracy: 1e-9, "nor the volume")
        XCTAssertTrue(engine.volumeSafety.remembersVolumePerSystem)
        XCTAssertEqual(CorrectionFreshnessSettings.months(), 6)
        XCTAssertEqual(profiles.selectedSystemProfile?.state.ambientCompensation, ambient)
        let written = String(decoding: try JSONEncoder().encode(saved), as: UTF8.self)
        XCTAssertFalse(written.contains("volumeLimit"))
        XCTAssertNil(saved.system.ambientCompensation)
    }

    // MARK: Hosted in the shipped window (G6, G20)

    /// The Dashboard says the correction may be out of date once the reminder is on, and not before.
    func testTheDashboardShowsTheFreshnessNoteOnlyWithTheReminderOn() throws {
        try requireGraduated(.everyday, .dashboardRemote)
        let rig = try OfflineSetupRig(rate: 48_000)
        defer { rig.tearDown() }
        let measured = Date(timeIntervalSince1970: 1_600_000_000)
        rig.profiles.setSelectedSystemRoomCorrectionCalibration(RoomCorrectionCalibrationSummary(
            projectID: UUID(), activeDesignID: UUID(), measurementDate: measured, designDate: measured, positionCount: 3,
            correctionLowHz: 30, correctionHighHz: 300, targetName: "Flat", smoothingOctaves: 0.2, maximumBoostDB: 4, maximumCutDB: 8,
            recommendedHeadroomDB: 2, algorithmVersion: "t",
            measurementContext: MeasurementContext(outputUID: "another", routing: 1, arrangement: 1)))
        for size in Self.sizes {
            for months in [0, 3] {
                ProductProcessEnvironment.preferences.set(months, forKey: CorrectionFreshnessSettings.defaultsKey)
                let page = HostedPage(
                    ProductionStatusDashboardView(
                        engine: rig.engine, profiles: rig.profiles, navigation: ProductionNavigation(), failsafeMessage: nil,
                        resume: ResumeProcessingCoordinator(), inputPath: .tapOnly()),
                    size: size)
                XCTAssertEqual(texts(page).contains { $0.hasPrefix("This room correction may be out of date") }, months > 0, "\(texts(page))")
                assertFits(page, size, "Dashboard, reminder \(months)")
            }
        }
    }

    /// The software volume's warning: once on the shipped Dashboard when macOS itself plays to the output, also with the
    /// same words as the engine's error, and nowhere otherwise.
    func testExactlyOneVolumeWarningIsOnTheShippedDashboard() throws {
        try requireGraduated(.everyday, .dashboardRemote)
        for (system, warned) in [("dac", true), ("built-in", false)] {
            let engine = try makeEngine(systemOutput: system)
            let product = ProductController(audioEngine: engine)
            let reason = engine.softwareVolumeWarning
            XCTAssertEqual(reason != nil, warned, system)
            if let reason { engine.setLastError(reason) }
            for size in Self.sizes {
                let navigation = ProductionNavigation()
                navigation.selection = .dashboard
                let page = HostedPage(ProductionRootView(product: product, navigation: navigation), size: size)
                page.settle()
                XCTAssertEqual(texts(page).filter { $0 == reason }.count, warned ? 1 : 0, "\(system): \(texts(page))")
                assertFits(page, size, "Dashboard with macOS on \(system)")
            }
        }
        var inputs = DashboardInputs()
        inputs.softwareVolumeWarning = "w"
        inputs.lastError = "w"
        let items = DashboardModel.attention(inputs)
        XCTAssertEqual(items.map(\.kind), [.softwareVolume])
        XCTAssertTrue(items[0].isDismissible)
        XCTAssertEqual(items[0].buttonTitle, "", "nothing to go and change")
    }

    /// A dismissed warning stays away for that output, on the Dashboard and on the other pages.
    func testADismissedVolumeWarningStaysAway() throws {
        try requireGraduated(.everyday, .dashboardRemote)
        let key = PreferenceKeys.Application.softwareVolumeWarningDismissedUID
        ProductProcessEnvironment.preferences.removeObject(forKey: key)
        defer { ProductProcessEnvironment.preferences.removeObject(forKey: key) }
        let engine = try makeEngine(systemOutput: "dac")
        let warning = try XCTUnwrap(engine.softwareVolumeWarning)
        func shown() -> Int {
            let history = SessionEventHistory(store: nil)
            let inputs = DashboardInputs.make(
                engine: engine, profiles: ProductController(audioEngine: engine).profiles, history: history,
                telemetry: DashboardTelemetry(), failsafeMessage: nil, usesDecibels: true,
                dismissedVolumeWarningUID: ProductProcessEnvironment.preferences.string(forKey: key))
            return DashboardModel.attention(inputs).filter { $0.text == warning }.count
        }
        XCTAssertEqual(shown(), 1)
        let dashboard = HostedPage(
            ProductionStatusDashboardView(
                engine: engine, profiles: ProductController(audioEngine: engine).profiles, navigation: ProductionNavigation(),
                failsafeMessage: nil, resume: ResumeProcessingCoordinator(), inputPath: .tapOnly()),
            size: Self.sizes[0])
        dashboard.settle()
        XCTAssertEqual(texts(dashboard).filter { $0 == warning }.count, 1)
        // The cross has no title, so it is the one button on the warning's row.
        let row = dashboard.frame(try XCTUnwrap(dashboard.selectableTexts.first { $0.text == warning }).view)
        let crosses = dashboard.controls(of: .button).filter { abs(dashboard.frame($0.view).midY - row.midY) <= row.height }
        XCTAssertEqual(crosses.count, 1, dashboard.outline)
        (try XCTUnwrap(crosses.first?.view as? NSButton)).performClick(nil)
        dashboard.settle()
        XCTAssertEqual(ProductProcessEnvironment.preferences.string(forKey: key), "dac", "the cross dismisses it")
        XCTAssertFalse(texts(dashboard).contains(warning))
        ProductProcessEnvironment.preferences.set("another", forKey: key)
        XCTAssertEqual(shown(), 1, "dismissed for another output only")
        ProductProcessEnvironment.preferences.set("dac", forKey: key)
        XCTAssertEqual(shown(), 0)
        for section in [ProductionSection.dashboard, .equalizer] {
            let navigation = ProductionNavigation()
            navigation.selection = section
            let page = HostedPage(
                ProductionRootView(product: ProductController(audioEngine: engine), navigation: navigation),
                size: Self.sizes[0])
            page.settle()
            XCTAssertFalse(texts(page).contains(warning), "\(section)")
        }
    }

    /// The Quit question through the panel's own guard: Cancel keeps the app and its volume, and "Remember volume" and the
    /// maximum level in Settings act on the engine the product runs.
    func testTheQuitQuestionAndTheSettingsActOnTheProductsEngine() throws {
        try requireGraduated(.everyday)
        let engine = try makeEngine()
        let product = ProductController(audioEngine: engine)
        try engine.setMasterVolumeLevel(0.4)
        let ask = QuitVolumeWarning.ask, previous = QuitVolumeWarning.engine
        defer { QuitVolumeWarning.ask = ask; QuitVolumeWarning.engine = previous }
        QuitVolumeWarning.engine = product.audioEngine  // as NotchSixtyApp.init does
        var asked: [String] = []
        QuitVolumeWarning.ask = { asked.append($0); return false }
        XCTAssertTrue(QuitVolumeWarning.mayQuit(), "nothing plays through the app")
        let session = try CoreAudioTransportSession(testingSelectedOutput: try XCTUnwrap(engine.selectedOutputDevice), sampleRate: 48_000)
        session.markIOStartedForTesting()
        try engine.installTestingStereoSession(session)
        defer { session.stop(fadeOut: false) }
        XCTAssertFalse(QuitVolumeWarning.mayQuit())
        XCTAssertEqual(asked.count, 1)
        XCTAssertTrue(asked[0].hasPrefix("Desk DAC is turned down only by Notch Sixty."))
        XCTAssertTrue(engine.transportSessionBuilt, "Cancel stops nothing")

        let before = VolumeSafetySettings.Choices(limitDB: nil, remembersPerSystem: false)
        try VolumeSafetySettings.apply(.init(limitDB: -20, remembersPerSystem: true), to: product.audioEngine)
        XCTAssertLessThanOrEqual(20 * log10(Double(engine.currentMasterSoftwareGain)), -20 + 1e-4)
        XCTAssertTrue(engine.volumeSafety.remembersVolumePerSystem)
        let held = engine.masterVolumeConfiguration.level
        try VolumeSafetySettings.apply(before, to: product.audioEngine)
        XCTAssertEqual(engine.masterVolumeConfiguration.level, held, "taking the maximum away never raises the volume")
    }

    /// The pages the epic adds or changes, in the shipped window at both sizes, with the flag at its default and off.
    func testTheShippedPagesFitAndFollowTheFlag() throws {
        for on in [true, false] {
            if !on { flags.setEnabled(false, for: .everyday) }
            guard flags.isEnabled(.everyday) == on else { continue }
            let product = ProductController(audioEngine: try makeEngine())
            let listed = ProductionSection.sidebarGroups(playbackAdaptation: flags.isEnabled(.everyday)).flatMap(\.sections)
            XCTAssertEqual(listed.contains(.playbackAdaptation), on)
            for section in [ProductionSection.dashboard, .roomCorrection, .meters] + (on ? [.playbackAdaptation] : []) {
                for size in Self.sizes {
                    let navigation = ProductionNavigation()
                    navigation.selection = section
                    let page = HostedPage(ProductionRootView(product: product, navigation: navigation), size: size)
                    page.settle()
                    XCTAssertFalse(page.drawnControls.isEmpty && page.controls.isEmpty, "\(section)")
                    assertFits(page, size, "\(section), flag \(on)")
                }
            }
        }
    }
}
