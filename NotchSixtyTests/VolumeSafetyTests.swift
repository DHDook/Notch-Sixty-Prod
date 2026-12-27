import CoreAudio
import SwiftUI
import XCTest
@testable import NotchSixty

/// E30 S5 (`e30.everyday`): the maximum-level limit, the crash gate, the volume per Playback System, the Quit question and
/// the contour gaps G7 and G8. The core laws are in `core/tests/test_volume_safety.cpp`.
@MainActor
final class VolumeSafetyTests: XCTestCase {
    private static let rates = EQRenderHarness.rates
    private let volume = Device()
    private var catalog = Catalog(devices: [])
    private var defaults: UserDefaults!
    private var suite = testSuiteName("")
    private var root: URL!

    override func setUp() async throws {
        suite = testSuiteName("VolumeSafetyTests.\(UUID().uuidString)")
        defaults = UserDefaults(suiteName: suite)
        root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: Fakes

    /// Device volumes: linear in dB over 60 dB, so -30 dB is level 0.5. Devices not listed have no volume of their own.
    private final class Device: MasterVolumeDeviceControlling {
        var onExternalChange: (() -> Void)?
        var levels: [AudioDeviceID: Double] = [:]
        var loudest: [AudioDeviceID: Double] = [:]
        var reportsDecibels = true
        var writes: [Double] = []
        var unreadable: Set<AudioDeviceID> = []
        /// What the device makes of a written level.
        var stored: (Double) -> Double = { $0 }
        /// `stored` sets `loudest` itself.
        var keepsLoudest = false
        /// Every write is reported at once as a change, also a refused one.
        var reportsWrites = false

        func inspect(deviceID: AudioDeviceID) throws -> MasterVolumeDeviceSnapshot {
            if unreadable.contains(deviceID) { throw MasterVolumeDeviceError.operationFailed(operation: "test", status: -1) }
            guard let level = levels[deviceID] else { return MasterVolumeDeviceSnapshot(capabilities: .softwareOnly, level: nil, muted: nil) }
            return MasterVolumeDeviceSnapshot(
                capabilities: MasterVolumeDeviceCapabilities(volumeReadable: true, volumeWritable: true), level: level, muted: nil,
                levelDB: reportsDecibels ? -60 * (1 - level) : nil, loudestLevel: loudest[deviceID] ?? level)
        }
        func setVolume(_ level: Double, deviceID: AudioDeviceID) throws {
            defer { if reportsWrites { onExternalChange?() } }
            writes.append(level)
            guard levels[deviceID] != nil else { return }
            levels[deviceID] = stored(level)
            if !keepsLoudest { loudest[deviceID] = nil }
        }
        /// `loudest` is one channel and `levels` the mean of two, so the other is their difference.
        func lowerVolume(above limit: Double, to level: Double, deviceID: AudioDeviceID) throws {
            guard !keepsLoudest, let mean = levels[deviceID], let loud = loudest[deviceID] else { return try setVolume(level, deviceID: deviceID) }
            writes.append(level)
            let quiet = 2 * mean - loud
            let after = [loud > limit ? stored(level) : loud, quiet > limit ? stored(level) : quiet]
            levels[deviceID] = (after[0] + after[1]) / 2
            loudest[deviceID] = after.max()
        }
        func setMuted(_ muted: Bool, deviceID: AudioDeviceID) throws {}
        func monitor(deviceID: AudioDeviceID?) throws {}
        func stopMonitoring() {}
        func volumeLevel(forDecibels decibels: Double, deviceID: AudioDeviceID) -> Double? {
            reportsDecibels && levels[deviceID] != nil ? 1 + decibels / 60 : nil
        }
    }

    private final class Reader: DefaultOutputDeviceReading, @unchecked Sendable {
        private let lock = NSLock()
        private var value: String?
        init(_ uid: String?) { value = uid }
        var uid: String? {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
        func defaultOutputDeviceUID() -> String? { uid }
    }

    private final class Observer: DefaultOutputChangeObserving {
        func start(onChange: @escaping @Sendable () -> Void) {}
        func stop() {}
    }

    private final class PreviousOutput: PreviousOutputStoring {
        var previousOutputUID: String?
        init(_ uid: String?) { previousOutputUID = uid }
    }

    private final class Catalog: OutputDeviceCataloging {
        var devices: [AudioOutputDevice]
        init(devices: [AudioOutputDevice]) { self.devices = devices }
        func outputDevices() throws -> [AudioOutputDevice] { devices }
    }

    private var store: UserDefaultsMasterVolumeStore { UserDefaultsMasterVolumeStore(defaults: defaults) }

    /// "dac" (41) and "other" (42), 77 "fixture". `systemOutput` is the macOS default.
    private func makeEngine(
        rate: Double = 48_000, systemOutput: String? = "built-in", enabled: Bool = true, select: String = "dac"
    ) async throws -> (engine: AudioIOEngine, system: Reader) {
        let ranges = [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)]
        let devices = [(41, "dac"), (42, "other"), (77, "fixture")].map {
            AudioOutputDevice(deviceID: AudioDeviceID($0.0), uid: $0.1, name: $0.1, nominalSampleRate: rate,
                              availableSampleRateRanges: ranges, outputChannelCount: 2)
        }
        catalog = Catalog(devices: devices)
        let engine = AudioIOEngine(
            deviceCatalog: catalog, masterVolumeController: volume, masterVolumeStore: store)
        let reader = Reader(systemOutput)
        engine.volumeSafety.isEnabled = enabled
        engine.seatLevel.isEnabled = enabled
        engine.volumeSafety.monitor = DefaultOutputMonitor(reader: reader, observer: Observer())
        engine.volumeSafety.previousOutput = PreviousOutput(nil)
        engine.volumeSafety.membersOfOutput = { $0 == "multi-output" ? ["built-in", "dac"] : [] }
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: select)
        await engine.volumeSafety.monitor.refresh()
        return (engine, reader)
    }

    private func setSystemOutput(_ uid: String?, _ made: (engine: AudioIOEngine, system: Reader)) async {
        made.system.uid = uid
        await made.engine.volumeSafety.monitor.refresh()
    }

    private func level(dB: Double) -> Double { MasterVolumeConfiguration.level(forSoftwareTaperDB: dB) }

    // MARK: The limit

    func testTheLimitHoldsForEverySoftwarePathAndSurvivesARelaunch() async throws {
        let (engine, _) = try await makeEngine()
        XCTAssertNil(engine.volumeSafety.limitDB, "off by default")
        try engine.setMasterVolumeLevel(1)
        XCTAssertEqual(engine.masterVolumeConfiguration.level, 1)
        try engine.setVolumeLimit(-20)
        let cap = level(dB: -20)
        XCTAssertEqual(engine.masterVolumeConfiguration.level, cap, accuracy: 1e-9, "a new limit acts at once")
        XCTAssertEqual(20 * log10(Double(engine.currentMasterSoftwareGain)), -20, accuracy: 1e-4)

        try engine.setMasterVolumeLevel(1)
        XCTAssertEqual(engine.masterVolumeConfiguration.level, cap, accuracy: 1e-9, "slider and remote")
        engine.applySoftwareVolumeKey(level: 0.95)
        XCTAssertEqual(engine.masterVolumeConfiguration.level, cap, accuracy: 1e-9, "volume keys")
        try engine.setMasterMuted(true)
        try engine.setMasterMuted(false)
        XCTAssertEqual(engine.masterVolumeConfiguration.level, cap, accuracy: 1e-9, "unmute")

        // Another output, and a louder level already stored for it.
        store.storeSoftwareVolume(MasterVolumeConfiguration(level: 0.9, muted: false), forOutputUID: "other")
        try engine.selectOutput(uid: "other")
        XCTAssertEqual(engine.masterVolumeConfiguration.level, cap, accuracy: 1e-9, "device switch")

        store.storeSoftwareVolume(MasterVolumeConfiguration(level: 0.9, muted: false), forOutputUID: "dac")
        let (relaunched, _) = try await makeEngine()
        XCTAssertEqual(relaunched.volumeSafety.limitDB, -20)
        XCTAssertEqual(relaunched.masterVolumeConfiguration.level, cap, accuracy: 1e-9, "relaunch")
        XCTAssertEqual(try XCTUnwrap(store.restoredSoftwareVolume(forOutputUID: "dac")).level, cap, accuracy: 1e-9, "and it is stored")
        try relaunched.setVolumeLimit(-10)
        try relaunched.setVolumeLimit(nil)
        XCTAssertEqual(relaunched.masterVolumeConfiguration.level, cap, accuracy: 1e-9, "a higher limit or none never raises the level")
        XCTAssertThrowsError(try relaunched.setVolumeLimit(3))
        XCTAssertThrowsError(try relaunched.setVolumeLimit(.nan))
    }

    func testAnUnreadableStoredLimitIsTheLowestOne() {
        defaults.set("loud", forKey: UserDefaultsMasterVolumeStore.volumeLimitKey)
        XCTAssertEqual(store.volumeLimitDB, -60)
        defaults.set(12.0, forKey: UserDefaultsMasterVolumeStore.volumeLimitKey)
        XCTAssertEqual(store.volumeLimitDB, 0)
        XCTAssertNil(UserDefaultsMasterVolumeStore(defaults: UserDefaults(suiteName: suite + ".none")!).volumeLimitDB)
    }

    func testTheLimitHoldsOnADeviceVolumeAndSetsAnExternalRaiseBack() async throws {
        volume.levels = [41: 0.3, 42: 0.9]
        let (engine, _) = try await makeEngine(systemOutput: "dac")
        XCTAssertNil(engine.softwareVolumeWarning, "the device keeps its own volume without the app")
        try engine.setVolumeLimit(-30)
        XCTAssertEqual(volume.levels[41], 0.3)
        try engine.setMasterVolumeLevel(0.8)
        XCTAssertEqual(try XCTUnwrap(volume.levels[41]), 0.5, accuracy: 1e-9, "in the device's own decibels")

        volume.levels[41] = 0.7
        engine.handleMasterVolumeDeviceChange()
        XCTAssertEqual(try XCTUnwrap(volume.levels[41]), 0.5, accuracy: 1e-9)
        XCTAssertEqual(engine.masterVolumeConfiguration.level, 0.5, accuracy: 1e-9)

        try engine.selectOutput(uid: "other")
        XCTAssertEqual(try XCTUnwrap(volume.levels[42]), 0.5, accuracy: 1e-9, "a device switch")
        // One channel above the limit while the mean is under it.
        volume.levels[42] = 0.4
        volume.loudest[42] = 0.8
        engine.handleMasterVolumeDeviceChange()
        XCTAssertEqual(try XCTUnwrap(volume.loudest[42]), 0.5, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(volume.levels[42]), 0.25, accuracy: 1e-9, "the quieter channel stays at zero")
        volume.loudest[42] = nil

        volume.reportsDecibels = false
        engine.handleMasterVolumeDeviceChange()
        try engine.setMasterVolumeLevel(1)
        XCTAssertEqual(try XCTUnwrap(volume.levels[42]), level(dB: -30), accuracy: 1e-9, "no decibels: the taper's position")
    }

    func testADeviceThatRoundsUpIsBroughtUnderAndOneThatRefusesIsToldOnce() async throws {
        volume.levels = [41: 0.3]
        let (engine, _) = try await makeEngine()
        try engine.setVolumeLimit(-30)
        volume.stored = { ($0 * 16).rounded(.up) / 16 + 0.01 }
        volume.levels[41] = 0.9
        engine.handleMasterVolumeDeviceChange()
        XCTAssertLessThanOrEqual(try XCTUnwrap(volume.levels[41]), 0.5 + VolumeSafetyState.deviceTolerance)
        XCTAssertNil(engine.lastErrorDescription)

        volume.stored = { _ in 0.9 }
        volume.levels[41] = 0.9
        volume.writes = []
        engine.handleMasterVolumeDeviceChange()
        XCTAssertEqual(volume.writes.count, 4)
        XCTAssertNotNil(engine.lastErrorDescription)
        engine.handleMasterVolumeDeviceChange()
        XCTAssertEqual(volume.writes.count, 4, "no write loop with a device that will not come down")
        XCTAssertNotNil(engine.lastErrorDescription, "and its message stays")
        volume.stored = { $0 }
        volume.levels[41] = 0.8
        engine.handleMasterVolumeDeviceChange()
        XCTAssertEqual(try XCTUnwrap(volume.levels[41]), 0.5, accuracy: 1e-9, "a new level is tried again")
        XCTAssertNil(engine.lastErrorDescription)
    }

    func testAnExclusiveHoldRestoreIsLimited() async throws {
        volume.levels = [41: 0.3]
        let (engine, _) = try await makeEngine()
        let output = try XCTUnwrap(engine.selectedOutputDevice)
        let record = ExclusiveOutputAccess.ProtectionRestore(uid: "dac", unmute: true, volume: 0.9, userLevel: 0.8, userMuted: nil)
        XCTAssertEqual(engine.limitingVolume(of: record, output: output).volume, 0.9)
        try engine.setVolumeLimit(-30)
        let limited = engine.limitingVolume(of: record, output: output)
        XCTAssertEqual(try XCTUnwrap(limited.volume), 0.5, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(limited.userLevel), 0.5, accuracy: 1e-9)
        XCTAssertTrue(limited.unmute)
    }

    // MARK: The full-level warning (nothing is locked)

    func testSoftwareVolumeOnTheMacOSDefaultOutputMovesBothWaysAndOnlyWarns() async throws {
        let made = try await makeEngine(systemOutput: "dac")
        let engine = made.engine
        let held = engine.masterVolumeConfiguration.level
        XCTAssertEqual(held, UserDefaultsMasterVolumeStore.firstUseSoftwareLevel, "launch never moves it to 0 dB")
        XCTAssertNotNil(engine.softwareVolumeWarning)
        XCTAssertEqual(engine.softwareVolumeWarningUID, "dac")

        for new in [1.0, held / 2, 0.6] {
            try engine.setMasterVolumeLevel(new)
            XCTAssertEqual(engine.masterVolumeConfiguration.level, new, "up and down: slider and remote")
        }
        engine.applySoftwareVolumeKey(level: 0.9)
        XCTAssertEqual(engine.masterVolumeConfiguration.level, 0.9, "volume keys, up")
        engine.applySoftwareVolumeKey(level: 0.4)
        XCTAssertEqual(engine.masterVolumeConfiguration.level, 0.4, "and down")
        XCTAssertNil(engine.lastErrorDescription)
        try engine.setMasterMuted(true)
        XCTAssertEqual(engine.currentMasterSoftwareGain, 0)
        try engine.setMasterMuted(false)

        try engine.setVolumeLimit(-40)
        XCTAssertEqual(engine.masterVolumeConfiguration.level, level(dB: -40), accuracy: 1e-9, "a maximum can be set here")
        try engine.setMasterVolumeLevel(1)
        XCTAssertEqual(engine.masterVolumeConfiguration.level, level(dB: -40), accuracy: 1e-9, "and holds")
        try engine.setVolumeLimit(nil)
        try engine.setMasterVolumeLevel(0.3)

        for output in ["built-in", "dac", nil, "dac"] {
            await setSystemOutput(output, made)
            XCTAssertEqual(engine.masterVolumeConfiguration.level, 0.3, "a default output change moves nothing")
            XCTAssertEqual(engine.softwareVolumeWarning != nil, output == "dac")
        }
        let (relaunched, _) = try await makeEngine(systemOutput: "dac")
        XCTAssertEqual(relaunched.masterVolumeConfiguration.level, 0.3, "nor does a relaunch")
    }

    func testTheGateCoversTheOutputBehindTheVirtualDriverAndBeforeTheFirstRead() async throws {
        let made = try await makeEngine(systemOutput: N60_VD_DEVICE_UID)
        XCTAssertNil(made.engine.softwareVolumeWarning)
        made.engine.volumeSafety.previousOutput = PreviousOutput("dac")
        XCTAssertNotNil(made.engine.softwareVolumeWarning, "macOS goes back to it when the virtual device leaves")

        let fresh = VolumeSafetyState()
        fresh.monitor = DefaultOutputMonitor(reader: Reader("dac"), observer: Observer())
        fresh.membersOfOutput = { _ in [] }
        fresh.refreshSystemOutputs()
        XCTAssertEqual(fresh.systemOutputUIDs, ["dac"], "read directly before the monitor's first value")
    }

    func testTheGateSeesThroughAMultiOutputDevice() async throws {
        let made = try await makeEngine(systemOutput: "multi-output")
        XCTAssertNotNil(made.engine.softwareVolumeWarning)
        await setSystemOutput("built-in", made)
        XCTAssertNil(made.engine.softwareVolumeWarning)

        // Behind the virtual driver, and as the selected output itself.
        made.engine.volumeSafety.previousOutput = PreviousOutput("multi-output")
        await setSystemOutput(N60_VD_DEVICE_UID, made)
        XCTAssertNotNil(made.engine.softwareVolumeWarning)
        await setSystemOutput("built-in", made)
        made.engine.volumeSafety.membersOfOutput = { $0 == "other" ? ["built-in"] : [] }
        try made.engine.selectOutput(uid: "other")
        XCTAssertNotNil(made.engine.softwareVolumeWarning)
        try made.engine.selectOutput(uid: "dac")
        XCTAssertNil(made.engine.softwareVolumeWarning)
    }

    func testALowerLevelOrAMuteSetWhileTheOutputIsAwayIsKept() async throws {
        let (engine, _) = try await makeEngine()
        try engine.setMasterVolumeLevel(0.5)
        let all = catalog.devices
        catalog.devices = all.filter { $0.uid != "dac" }
        engine.handleDeviceListChanged()
        try engine.setMasterVolumeLevel(0.1)
        try engine.setMasterMuted(true)
        catalog.devices = all
        engine.handleDeviceListChanged()
        XCTAssertEqual(engine.masterVolumeConfiguration.level, 0.1)
        XCTAssertTrue(engine.masterVolumeConfiguration.muted)
        XCTAssertEqual(store.restoredSoftwareVolume(forOutputUID: "dac")?.level, 0.1)
    }

    /// The level held for an output that cannot be read is never taken for the previous output's own.
    func testAnUnreadableOutputBetweenLeavesThePreviousLevelAlone() async throws {
        let (engine, _) = try await makeEngine(select: "other")
        try engine.setMasterVolumeLevel(0.6)
        try engine.selectOutput(uid: "dac")
        try engine.setMasterVolumeLevel(0.1)
        volume.unreadable = [42]
        XCTAssertThrowsError(try engine.selectOutput(uid: "other"))
        XCTAssertEqual(engine.masterVolumeConfiguration.level, 0.6)
        try engine.setMasterVolumeLevel(0.2)
        XCTAssertThrowsError(try engine.synchronizeMasterVolumeFromSelectedDevice())
        XCTAssertEqual(engine.masterVolumeConfiguration.level, 0.2, "a second failed read does not go back up")
        try engine.selectOutput(uid: "dac")
        XCTAssertEqual(engine.masterVolumeConfiguration.level, 0.1)
    }

    /// The driver of a device goes away: its slider position is not a software level.
    func testALostDeviceVolumeContinuesAtTheStoredSoftwareLevel() async throws {
        volume.levels = [41: 0.9]
        let (engine, _) = try await makeEngine()
        volume.levels = [:]
        try engine.synchronizeMasterVolumeFromSelectedDevice()
        XCTAssertEqual(engine.masterVolumeConfiguration.level, UserDefaultsMasterVolumeStore.firstUseSoftwareLevel)
    }

    /// Unplugged: the default output may look safe and the slider moves freely, but the output comes back at its own level.
    func testAnOutputThatLeavesComesBackAtItsStoredLevelStillWarned() async throws {
        let made = try await makeEngine(systemOutput: N60_VD_DEVICE_UID)
        let engine = made.engine
        try engine.setMasterVolumeLevel(0.3)
        engine.volumeSafety.previousOutput = PreviousOutput("dac")
        XCTAssertNotNil(engine.softwareVolumeWarning)
        let all = catalog.devices
        catalog.devices = all.filter { $0.uid != "dac" }
        engine.handleDeviceListChanged()
        XCTAssertNil(engine.selectedOutputDevice)
        try? engine.setMasterVolumeLevel(1)
        catalog.devices = all
        engine.handleDeviceListChanged()
        XCTAssertEqual(engine.masterVolumeConfiguration.level, 0.3)
        XCTAssertNotNil(engine.softwareVolumeWarning)

        engine.volumeSafety.previousOutput = PreviousOutput(nil)
        try engine.setVolumeLimit(-20)
        catalog.devices = all.filter { $0.uid != "dac" }
        engine.handleDeviceListChanged()
        try engine.setMasterVolumeLevel(1)
        XCTAssertLessThanOrEqual(engine.masterVolumeConfiguration.level, level(dB: -20) + 1e-9, "limited without an output too")
    }

    /// From a device volume near the top to an output that cannot be read: not full scale in software.
    func testAnUnreadableOutputStartsAtItsStoredSoftwareLevel() async throws {
        volume.levels = [41: 0.9]
        let (engine, _) = try await makeEngine()
        XCTAssertEqual(engine.currentMasterSoftwareGain, 1)
        volume.unreadable = [42]
        XCTAssertThrowsError(try engine.selectOutput(uid: "other"))
        XCTAssertEqual(engine.masterVolumeConfiguration.level, UserDefaultsMasterVolumeStore.firstUseSoftwareLevel)
        XCTAssertLessThan(engine.currentMasterSoftwareGain, 0.2)
    }

    func testADeviceTurnedUpUnseenIsLimitedBeforeASessionIsBuilt() async throws {
        volume.levels = [41: 0.3]
        let (engine, _) = try await makeEngine()
        try engine.setVolumeLimit(-30)
        volume.levels[41] = 0.9
        engine.applyVolumeSafetyBeforeBuild()
        XCTAssertEqual(try XCTUnwrap(volume.levels[41]), 0.5, accuracy: 1e-9)
    }

    func testFlagOffChangesNothing() async throws {
        store.volumeLimitDB = -40
        store.remembersVolumePerSystem = true
        let (engine, _) = try await makeEngine(systemOutput: "dac", enabled: false)
        try engine.setMasterVolumeLevel(1)
        XCTAssertEqual(engine.masterVolumeConfiguration.level, 1)
        XCTAssertNil(engine.softwareVolumeWarning)
        XCTAssertNil(engine.volumeSafety.limitDB)
        XCTAssertNil(engine.currentSystemVolume)
        XCTAssertNil(engine.contourSourceNote)
        try engine.setVolumeLimit(-20)
        XCTAssertEqual(store.volumeLimitDB, -40)
        let session = try CoreAudioTransportSession(testingSelectedOutput: try XCTUnwrap(engine.selectedOutputDevice), sampleRate: 48_000)
        session.markIOStartedForTesting()
        try engine.installTestingStereoSession(session)
        defer { session.stop(fadeOut: false) }
        try engine.setMasterVolumeLevel(0.2)
        XCTAssertFalse(engine.quitEndsAttenuation)
    }

    // MARK: Quit

    func testQuitAsksOnlyWhileTheSoftwareVolumeIsTurningARunningSessionDown() async throws {
        let made = try await makeEngine()
        let engine = made.engine
        try engine.setMasterVolumeLevel(0.3)
        XCTAssertNil(QuitVolumeWarning.message(for: engine), "nothing is playing through the app")
        let session = try CoreAudioTransportSession(testingSelectedOutput: try XCTUnwrap(engine.selectedOutputDevice), sampleRate: 48_000)
        session.markIOStartedForTesting()
        try engine.installTestingStereoSession(session)
        defer { session.stop(fadeOut: false) }
        let safe = try XCTUnwrap(QuitVolumeWarning.message(for: engine))
        await setSystemOutput("dac", made)
        XCTAssertNotEqual(try XCTUnwrap(QuitVolumeWarning.message(for: engine)), safe)

        let ask = QuitVolumeWarning.ask, previous = QuitVolumeWarning.engine
        defer { QuitVolumeWarning.ask = ask; QuitVolumeWarning.engine = previous }
        QuitVolumeWarning.engine = engine
        var asked = 0
        QuitVolumeWarning.ask = { _ in asked += 1; return false }
        XCTAssertFalse(QuitVolumeWarning.mayQuit())
        try engine.setMasterVolumeLevel(1)
        XCTAssertTrue(QuitVolumeWarning.mayQuit(), "at full level there is nothing to warn about")
        XCTAssertEqual(asked, 1)
    }

    func testLoggingOutAndShuttingDownAreNeverHeldUp() {
        func quit(_ reason: Int?) -> NSAppleEventDescriptor {
            let event = NSAppleEventDescriptor(
                eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEQuitApplication), targetDescriptor: nil,
                returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
            if let reason { event.setAttribute(NSAppleEventDescriptor(enumCode: OSType(reason)), forKeyword: AEKeyword(kAEQuitReason)) }
            return event
        }
        XCTAssertTrue(QuitVolumeWarning.isSystemQuit(quit(Int(kAEReallyLogOut))))
        XCTAssertTrue(QuitVolumeWarning.isSystemQuit(quit(Int(kAEShutDown))))
        XCTAssertTrue(QuitVolumeWarning.isSystemQuit(quit(Int(kAERestart))))
        XCTAssertFalse(QuitVolumeWarning.isSystemQuit(quit(nil)))
        XCTAssertFalse(QuitVolumeWarning.isSystemQuit(nil))
    }

    // MARK: Volume per Playback System

    private func makeProfiles(_ engine: AudioIOEngine) throws -> (ProductProfileController, UUID, UUID) {
        let profiles = ProductProfileController(engine: engine, storageURL: root.appendingPathComponent("\(UUID()).json"))
        let first = try XCTUnwrap(profiles.selectedSystemProfileID)
        let second = profiles.saveCurrentSystemProfile(named: "Second")
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(profiles.selectSystemProfile(first), .applied)
        return (profiles, first, second)
    }

    func testEachSystemGetsItsOwnVolumeBackOnlyOnASwitch() async throws {
        let made = try await makeEngine()
        let engine = made.engine
        let (profiles, first, second) = try makeProfiles(engine)
        try engine.setMasterVolumeLevel(0.3)
        XCTAssertEqual(profiles.selectSystemProfile(second), .applied)
        XCTAssertEqual(engine.masterVolumeConfiguration.level, 0.3, "off by default")

        engine.volumeSafety.setRemembersVolumePerSystem(true)
        try engine.setMasterVolumeLevel(0.5)
        XCTAssertEqual(profiles.selectSystemProfile(first), .applied)
        XCTAssertEqual(engine.masterVolumeConfiguration.level, 0.5, "nothing remembered yet for the first")
        try engine.setMasterVolumeLevel(0.2)
        XCTAssertEqual(profiles.selectSystemProfile(second), .applied)
        XCTAssertEqual(engine.masterVolumeConfiguration.level, 0.5)
        XCTAssertEqual(profiles.selectSystemProfile(second), .applied)
        try engine.setMasterVolumeLevel(0.1)
        XCTAssertEqual(profiles.selectSystemProfile(second), .applied)
        XCTAssertEqual(engine.masterVolumeConfiguration.level, 0.1, "the same system again keeps the volume")

        try engine.setVolumeLimit(-40)
        XCTAssertEqual(profiles.selectSystemProfile(first), .applied)
        XCTAssertLessThanOrEqual(engine.masterVolumeConfiguration.level, level(dB: -40) + 1e-9, "limited")
        try engine.setVolumeLimit(nil)

        engine.volumeSafety.setSystemVolumes([
            second.uuidString: SystemVolumeRecord(outputUID: "dac", controlMode: MasterVolumeControlMode.softwareDSP.rawValue, level: 0.9),
        ])
        let before = engine.masterVolumeConfiguration.level
        await setSystemOutput("dac", made)
        XCTAssertNotEqual(before, 0.9)
        XCTAssertEqual(profiles.selectSystemProfile(second), .applied)
        XCTAssertEqual(engine.masterVolumeConfiguration.level, 0.9, "the remembered volume also comes back on macOS's output")
        await setSystemOutput("built-in", made)

        XCTAssertEqual(profiles.selectSystemProfile(first), .applied)
        for record in [SystemVolumeRecord(outputUID: "other", controlMode: MasterVolumeControlMode.softwareDSP.rawValue, level: 0.9),
                       SystemVolumeRecord(outputUID: "dac", controlMode: MasterVolumeControlMode.device.rawValue, level: 0.9)] {
            let now = engine.masterVolumeConfiguration.level
            XCTAssertFalse(try engine.restoreSystemVolume(record), "another output or kind of volume")
            XCTAssertEqual(engine.masterVolumeConfiguration.level, now)
        }
        engine.volumeSafety.setRemembersVolumePerSystem(false)
        XCTAssertTrue(store.systemVolumes.isEmpty, "turning it off forgets them")
    }

    /// Follow switches by itself, so it never raises a software volume; choosing the system does.
    func testFollowingAnOutputNeverRaisesASoftwareVolume() async throws {
        let made = try await makeEngine(systemOutput: "dac")
        let engine = made.engine
        let (profiles, first, second) = try makeProfiles(engine)
        engine.volumeSafety.setRemembersVolumePerSystem(true)
        func remember(_ level: Double) {
            engine.volumeSafety.setSystemVolumes([second.uuidString: SystemVolumeRecord(
                outputUID: "dac", controlMode: MasterVolumeControlMode.softwareDSP.rawValue, level: level)])
        }
        func follow(_ id: UUID) throws {
            try engine.switchFollowedOutput(to: "dac", resume: false) { try profiles.applyBoundSystem(id) }
        }
        try engine.setMasterVolumeLevel(0.2)
        remember(0.8)
        try follow(second)
        XCTAssertEqual(engine.masterVolumeConfiguration.level, 0.2)
        XCTAssertEqual(profiles.selectSystemProfile(first), .applied)
        XCTAssertEqual(engine.volumeSafety.systemVolumes[second.uuidString]?.level, 0.8, "still the one it remembered")
        remember(0.1)
        try follow(second)
        XCTAssertEqual(engine.masterVolumeConfiguration.level, 0.1, "a quieter one still comes back")
        XCTAssertEqual(profiles.selectSystemProfile(first), .applied)
        remember(0.8)
        XCTAssertEqual(profiles.selectSystemProfile(second), .applied)
        XCTAssertEqual(engine.masterVolumeConfiguration.level, 0.8, "the user's own switch")
    }

    func testARefusedStartPutsTheVolumeBackAndASnapshotCarriesNone() async throws {
        let (engine, _) = try await makeEngine()
        let (profiles, first, second) = try makeProfiles(engine)
        engine.volumeSafety.setRemembersVolumePerSystem(true)
        try engine.setMasterVolumeLevel(0.6)
        XCTAssertEqual(profiles.selectSystemProfile(second), .applied)
        try engine.setMasterVolumeLevel(0.2)
        XCTAssertEqual(profiles.selectSystemProfile(first), .applied)
        XCTAssertEqual(engine.masterVolumeConfiguration.level, 0.6)
        profiles.reportRestartFailure(VolumeSafetyError.invalidLimit)
        XCTAssertEqual(engine.masterVolumeConfiguration.level, 0.2)
        XCTAssertNotNil(profiles.lastErrorDescription)

        XCTAssertEqual(profiles.selectSystemProfile(second), .applied)
        XCTAssertEqual(profiles.selectSystemProfile(first), .applied)
        try engine.setMasterVolumeLevel(0.4)
        profiles.reportRestartFailure(VolumeSafetyError.invalidLimit)
        XCTAssertEqual(engine.masterVolumeConfiguration.level, 0.4, "a change since then is the user's")

        let state = profiles.captureSystemState()
        let text = String(decoding: try JSONEncoder().encode(state), as: UTF8.self)
        XCTAssertFalse(text.contains("limitDB"))
        XCTAssertFalse(text.contains("bySystemID"))
    }

    /// Taking a restored volume back only ever turns down, and the level left playing is not taken for the system's own.
    func testARefusedStartNeverRaisesTheLevelNorOverwritesTheSystemsVolume() async throws {
        let (engine, _) = try await makeEngine()
        let (profiles, first, second) = try makeProfiles(engine)
        engine.volumeSafety.setRemembersVolumePerSystem(true)
        func remembered(_ id: UUID) -> Double? { store.systemVolumes[id.uuidString]?.level }
        try engine.setMasterVolumeLevel(0.6)
        XCTAssertEqual(profiles.selectSystemProfile(second), .applied)
        try engine.setMasterVolumeLevel(0.2)
        XCTAssertEqual(profiles.selectSystemProfile(first), .applied)
        XCTAssertEqual(profiles.selectSystemProfile(second), .applied)
        XCTAssertEqual(engine.masterVolumeConfiguration.level, 0.2)
        profiles.reportRestartFailure(VolumeSafetyError.invalidLimit)
        XCTAssertEqual(engine.masterVolumeConfiguration.level, 0.2, "0.6 does not come back")
        XCTAssertEqual(profiles.selectSystemProfile(first), .applied)
        XCTAssertEqual(remembered(second), 0.2)

        // The other way: 0.6 is taken back to 0.2, and the first system still remembers 0.6, also after a mute.
        XCTAssertEqual(profiles.selectSystemProfile(second), .applied)
        XCTAssertEqual(profiles.selectSystemProfile(first), .applied)
        profiles.reportRestartFailure(VolumeSafetyError.invalidLimit)
        XCTAssertEqual(engine.masterVolumeConfiguration.level, 0.2)
        try engine.setMasterMuted(true)
        try engine.setMasterMuted(false)
        XCTAssertEqual(profiles.selectSystemProfile(second), .applied)
        XCTAssertEqual(remembered(first), 0.6)
        XCTAssertEqual(remembered(second), 0.2)

        // A level the user sets there is the system's own again.
        XCTAssertEqual(profiles.selectSystemProfile(first), .applied)
        profiles.reportRestartFailure(VolumeSafetyError.invalidLimit)
        try engine.setMasterVolumeLevel(0.3)
        try engine.setMasterVolumeLevel(0.2)
        XCTAssertEqual(profiles.selectSystemProfile(second), .applied)
        XCTAssertEqual(remembered(first), 0.2)
    }

    /// The same for a device's own volume, through Start in the controller: the refusal leaves the DAC at the lower level.
    func testAManualStartThatIsRefusedTakesADeviceVolumeBack() async throws {
        try await refusedStart { try await $0.startProcessing() }
    }

    /// G55: the same for the silent start while processing is off, through the product's own wiring.
    func testASilentStartThatIsRefusedTakesADeviceVolumeBack() async throws {
        try requireGraduated(.silenceWhenOff)
        try await refusedStart { try await XCTUnwrap($0.processingOffSilence?.startSilent)() }
    }

    private func refusedStart(_ start: (ProductController) async throws -> Void) async throws {
        volume.levels = [41: 0.2]
        let (engine, _) = try await makeEngine()
        let controller = ProductController(audioEngine: engine, processingOffSilenceDefaults: defaults)
        let profiles = controller.profiles
        engine.volumeSafety.setRemembersVolumePerSystem(true)
        // The controller's profile store is the test host's own, so both systems are made here for this output.
        let first = profiles.saveCurrentSystemProfile(named: "Volume test A")
        let second = profiles.saveCurrentSystemProfile(named: "Volume test B")
        defer {
            for id in [first, second] {
                _ = profiles.selectSystemProfile(id)
                if profiles.selectedSystemProfileID == id { profiles.deleteSelectedSystemProfile() }
            }
        }
        XCTAssertEqual(profiles.selectSystemProfile(first), .applied)
        try engine.setMasterVolumeLevel(0.2)
        engine.volumeSafety.setSystemVolumes([
            second.uuidString: SystemVolumeRecord(outputUID: "dac", controlMode: MasterVolumeControlMode.device.rawValue, level: 0.6),
        ])
        XCTAssertEqual(profiles.selectSystemProfile(second), .applied)
        XCTAssertEqual(volume.levels[41], 0.6)
        // The DAC is still there, at a rate no graph can run at, so the start is refused.
        let refused = try XCTUnwrap(catalog.devices.first { $0.uid == "dac" })
        catalog.devices = [AudioOutputDevice(
            deviceID: refused.deviceID, uid: refused.uid, name: refused.name, nominalSampleRate: 0,
            availableSampleRateRanges: refused.availableSampleRateRanges, outputChannelCount: 2)]
        do {
            try await start(controller)
            XCTFail("the start is refused")
        } catch {}
        XCTAssertEqual(volume.levels[41], 0.2)
        XCTAssertNil(engine.volumeSafety.switchToUndo)
    }

    /// Switches from a system at 0.2 to one at 0.6 on the "dac" with its own volume; both ids and the profiles come back.
    private func switchedLouder(_ engine: AudioIOEngine) throws -> (ProductProfileController, UUID, UUID) {
        let (profiles, first, second) = try makeProfiles(engine)
        engine.volumeSafety.setRemembersVolumePerSystem(true)
        try engine.setMasterVolumeLevel(0.2)
        engine.volumeSafety.setSystemVolumes([
            second.uuidString: SystemVolumeRecord(outputUID: "dac", controlMode: MasterVolumeControlMode.device.rawValue, level: 0.6),
        ])
        XCTAssertEqual(profiles.selectSystemProfile(second), .applied)
        XCTAssertEqual(try XCTUnwrap(volume.levels[41]), 0.6, accuracy: 0.05)
        return (profiles, first, second)
    }

    /// G24: the output has gone before the refusal, so its own volume cannot be written; it is lowered when it returns.
    func testAnOutputThatLeftBeforeARefusedStartIsTurnedBackDownWhenItReturns() async throws {
        for changedMeanwhile in [nil, 0.4, 0.1] as [Double?] {
            volume.levels = [41: 0.2]
            let (engine, _) = try await makeEngine()
            let (profiles, first, second) = try switchedLouder(engine)
            let all = catalog.devices
            catalog.devices = all.filter { $0.uid != "dac" }
            engine.handleDeviceListChanged()
            XCTAssertNil(engine.selectedOutputDevice)
            profiles.reportRestartFailure(VolumeSafetyError.invalidLimit)
            XCTAssertEqual(volume.levels[41], 0.6, "nothing can be written while it is away")
            if let changedMeanwhile { volume.levels[41] = changedMeanwhile }
            catalog.devices = all
            engine.handleDeviceListChanged()
            XCTAssertEqual(engine.selectedOutputDevice?.uid, "dac")
            XCTAssertEqual(volume.levels[41], changedMeanwhile ?? 0.2, "a volume changed meanwhile is somebody's choice")
            XCTAssertTrue(engine.volumeSafety.returnsToUndo.isEmpty, "once")
            if changedMeanwhile == nil {
                XCTAssertEqual(profiles.selectSystemProfile(first), .applied)
                XCTAssertEqual(store.systemVolumes[second.uuidString]?.level, 0.6, "the level left playing is not taken for its own")
            }
        }
    }

    /// G24: another output is selected, by hand or by a followed output, before the refusal.
    func testTheReturnIsRememberedWhenAnotherOutputWasSelectedMeanwhile() async throws {
        for followed in [false, true] {
            volume.levels = [41: 0.2]
            let (engine, _) = try await makeEngine()
            let (profiles, _, _) = try switchedLouder(engine)
            let all = catalog.devices
            catalog.devices = all.filter { $0.uid != "dac" }
            engine.handleDeviceListChanged()
            if followed { profiles.rememberSystemVolume() }
            try engine.selectOutput(uid: "other")
            if !followed { profiles.reportRestartFailure(VolumeSafetyError.invalidLimit) }
            catalog.devices = all
            engine.handleDeviceListChanged()
            try engine.selectOutput(uid: "dac")
            XCTAssertEqual(volume.levels[41], 0.2, "followed \(followed)")
        }
    }

    /// G24: a device that refuses the first write is reported and asked again before anything plays.
    func testAReturnedDeviceThatRefusesIsAskedAgain() async throws {
        volume.levels = [41: 0.2]
        let (engine, _) = try await makeEngine()
        let (profiles, _, _) = try switchedLouder(engine)
        let all = catalog.devices
        catalog.devices = all.filter { $0.uid != "dac" }
        engine.handleDeviceListChanged()
        profiles.reportRestartFailure(VolumeSafetyError.invalidLimit)
        // It keeps its level and reports every write as a change.
        volume.stored = { [volume] _ in
            volume.onExternalChange?()
            return 0.6
        }
        volume.writes.removeAll()
        catalog.devices = all
        engine.handleDeviceListChanged()
        volume.onExternalChange?()
        XCTAssertEqual(volume.levels[41], 0.6)
        XCTAssertEqual(volume.writes.count, 1, "asked once, not at every reading, and not lower and lower (G56)")
        engine.applyVolumeSafetyBeforeBuild()
        XCTAssertEqual(volume.writes.count, 2, "and once before a start")
        XCTAssertEqual(engine.exclusiveRestoreMessageAfterRebuild(), engine.lastErrorDescription, "a start that works keeps the message")
        XCTAssertNotNil(engine.volumeSafety.returnsToUndo["dac"])
        XCTAssertTrue(engine.lastErrorDescription?.contains("Turn it down on the device") == true)
        volume.stored = { $0 }
        engine.applyVolumeSafetyBeforeBuild()
        XCTAssertEqual(volume.levels[41], 0.2)
        XCTAssertNil(engine.volumeSafety.returnsToUndo["dac"])
        XCTAssertNil(engine.lastErrorDescription)
    }

    /// G24: a device that comes down only part of the way keeps the message until somebody turns it down.
    func testAPartlyLoweredDeviceKeepsTheMessageUntilItIsTurnedDown() async throws {
        volume.levels = [41: 0.2]
        let (engine, _) = try await makeEngine()
        var clock = 100.0
        engine.volumeSafety.now = { clock }
        let (profiles, _, _) = try switchedLouder(engine)
        let all = catalog.devices
        catalog.devices = all.filter { $0.uid != "dac" }
        engine.handleDeviceListChanged()
        profiles.reportRestartFailure(VolumeSafetyError.invalidLimit)
        volume.stored = { max($0, 0.55) }
        catalog.devices = all
        engine.handleDeviceListChanged()
        XCTAssertEqual(volume.levels[41], 0.55)
        XCTAssertEqual(engine.volumeSafety.returnsToUndo["dac"]?.appLevels.last, 0.55)
        let writes = volume.writes.count
        volume.onExternalChange?()
        XCTAssertEqual(volume.writes.count, writes)
        XCTAssertTrue(engine.volumeSafetyMessageShown)
        clock += VolumeSafetyState.Settling.longest  // no longer on its way (G56): this is somebody's hand
        volume.levels[41] = 0.3
        volume.onExternalChange?()
        XCTAssertNil(engine.volumeSafety.returnsToUndo["dac"])
        XCTAssertNil(engine.lastErrorDescription)
        XCTAssertEqual(volume.levels[41], 0.3)
    }

    /// The "dac" back at 0.6 after a refused start that should have left 0.2; `prepare` runs just before it returns.
    private func returnedLouder(_ engine: AudioIOEngine, prepare: () -> Void) throws -> (ProductProfileController, UUID, UUID) {
        let made = try switchedLouder(engine)
        let all = catalog.devices
        catalog.devices = all.filter { $0.uid != "dac" }
        engine.handleDeviceListChanged()
        made.0.reportRestartFailure(VolumeSafetyError.invalidLimit)
        prepare()
        catalog.devices = all
        engine.handleDeviceListChanged()
        return made
    }

    // MARK: Outputs that are not selected (G54), a refused silent start (G55) and late devices (G56)

    /// A device that owes a lower level and comes back while another output leads: turned down without being selected.
    func testAReturnedDeviceIsTurnedDownWhileAnotherOutputLeads() async throws {
        for refuses in [false, true] {
            volume.levels = [41: 0.2, 42: 0.5]
            volume.stored = { $0 }
            let (engine, _) = try await makeEngine()
            var clock = 100.0
            engine.volumeSafety.now = { clock }
            let (profiles, _, _) = try switchedLouder(engine)
            let all = catalog.devices
            catalog.devices = all.filter { $0.uid != "dac" }
            engine.handleDeviceListChanged()
            profiles.reportRestartFailure(VolumeSafetyError.invalidLimit)
            try engine.selectOutput(uid: "other")
            engine.transport.setSpeakerRoutingConfiguration(SpeakerRoutingTemplate.twoWay.build(
                mains: [.init(lane: 0, name: "Left", endpoints: ["other", "dac"].map { PhysicalOutputEndpoint(deviceUID: $0, channelIndex: 0) }),
                        .init(lane: 1, name: "Right", endpoints: ["other", "dac"].map { PhysicalOutputEndpoint(deviceUID: $0, channelIndex: 1) })],
                crossoverHz: [2_000]))
            if refuses { volume.stored = { $0 == 0.2 ? 0.6 : $0 } }
            catalog.devices = all
            engine.handleDeviceListChanged()
            XCTAssertEqual(engine.selectedOutputDevice?.uid, "other")
            XCTAssertEqual(volume.levels[42], 0.5, "the leading output is not touched")
            XCTAssertEqual(volume.levels[41], refuses ? 0.6 : 0.2)
            XCTAssertEqual(engine.volumeSafety.returnsToUndo["dac"] != nil, refuses)
            XCTAssertEqual(engine.lastErrorDescription?.contains("dac is still at the louder volume") == true, refuses)
            guard refuses else { continue }
            // Nothing reports the volume of an output that is not selected, so it is read again.
            clock += 10
            volume.levels[41] = 0.1
            engine.lookAtReturns()
            XCTAssertNil(engine.volumeSafety.returnsToUndo["dac"])
            XCTAssertNil(engine.lastErrorDescription, "turned down on the device")
            XCTAssertEqual(volume.levels[41], 0.1)
        }
    }

    /// Also right before a build, for a device that only then follows.
    func testAStartAsksEveryOutputThatStillOwesALowerLevel() async throws {
        volume.levels = [41: 0.2, 42: 0.5]
        let (engine, _) = try await makeEngine()
        _ = try returnedLouder(engine) { volume.stored = { _ in 0.6 } }
        try engine.selectOutput(uid: "other")
        XCTAssertEqual(volume.levels[41], 0.6)
        volume.stored = { $0 }
        engine.applyVolumeSafetyBeforeBuild()
        XCTAssertEqual(volume.levels[41], 0.2)
        XCTAssertEqual(volume.levels[42], 0.5)
        XCTAssertTrue(engine.volumeSafety.returnsToUndo.isEmpty)
    }

    /// G56: the device follows a write only later, or in steps. A level on the way is nobody's choice, one write is enough
    /// and the quieter level it ends at is not remembered as the louder system's own.
    func testADeviceThatRampsDownEndsAtTheQuieterLevel() async throws {
        let engine = try await makeDeviceEngine()
        var clock = 100.0
        engine.volumeSafety.now = { clock }
        volume.writes.removeAll()
        let (profiles, _, second) = try returnedLouder(engine) { [volume] in
            volume.writes.removeAll()
            volume.stored = { _ in volume.levels[41] ?? 0 }  // no write shows yet
        }
        XCTAssertEqual(volume.writes, [0.2], "asked once")
        for level in [0.6, 0.5, 0.42, 0.3] {
            clock += 0.4
            volume.levels[41] = level
            volume.onExternalChange?()
            XCTAssertNotNil(engine.volumeSafety.returnsToUndo["dac"], "\(level) is on the way")
        }
        clock += 0.4
        volume.levels[41] = 0.2
        volume.onExternalChange?()
        XCTAssertNil(engine.volumeSafety.returnsToUndo["dac"])
        XCTAssertNil(engine.lastErrorDescription)
        XCTAssertEqual(volume.writes, [0.2])
        profiles.rememberSystemVolume()
        XCTAssertNotEqual(engine.volumeSafety.systemVolumes[second.uuidString]?.level, 0.2, "not the second system's own level")
    }

    /// A device that stays halfway for a while was set there by somebody.
    func testALevelThatStaysIsSomebodysChoice() async throws {
        let engine = try await makeDeviceEngine()
        var clock = 100.0
        engine.volumeSafety.now = { clock }
        _ = try returnedLouder(engine) { [volume] in volume.stored = { _ in volume.levels[41] ?? 0 } }
        clock += 0.2
        volume.levels[41] = 0.4
        volume.onExternalChange?()
        XCTAssertNotNil(engine.volumeSafety.returnsToUndo["dac"])
        clock += VolumeSafetyState.Settling.still + 0.1
        engine.lookAtReturns()
        XCTAssertNil(engine.volumeSafety.returnsToUndo["dac"], "read again without a report from the device")
        XCTAssertEqual(volume.levels[41], 0.4)
        XCTAssertNil(engine.lastErrorDescription)
    }

    /// The read-again needs no report and no clock of the test: the scheduled look runs by itself.
    func testTheLookAtALateDeviceIsScheduled() async throws {
        let engine = try await makeDeviceEngine()
        _ = try returnedLouder(engine) { [volume] in volume.stored = { _ in volume.levels[41] ?? 0 } }
        XCTAssertNotNil(engine.volumeSafety.returnLook)
        volume.levels[41] = 0.2
        await until("the device was read again") { engine.volumeSafety.returnsToUndo["dac"] == nil }
        XCTAssertNil(engine.lastErrorDescription)
    }

    /// Steps of 0.1, rounded up: 0.32 becomes 0.4 at first. Once the device stopped there it is asked for less, one time.
    func testACoarseDeviceThatRoundsUpEndsUnderTheQuieterLevel() async throws {
        for refuses in [false, true] {
            let engine = try await makeDeviceEngine()
            var clock = 100.0
            engine.volumeSafety.now = { clock }
            _ = try returnedLouder(engine) { volume.stored = { _ in 0.6 } }
            volume.stored = { max(($0 * 10 - 1e-9).rounded(.up) / 10, refuses ? 0.3 : 0) }
            clock += 10
            engine.volumeSafety.returnsToUndo["dac"]?.target = 0.12
            engine.applyVolumeSafetyBeforeBuild()
            XCTAssertEqual(volume.levels[41], refuses ? 0.3 : 0.2)
            volume.writes.removeAll()
            for _ in 0..<6 {
                clock += 1.1
                engine.lookAtReturns()
            }
            XCTAssertEqual(volume.levels[41], refuses ? 0.3 : 0.1)
            XCTAssertLessThanOrEqual(volume.writes.count, 4, "one round, not one at every look")
            XCTAssertFalse(volume.writes.isEmpty)
            XCTAssertEqual(engine.volumeSafety.returnsToUndo["dac"] != nil, refuses)
            XCTAssertEqual(engine.volumeSafetyMessageShown, refuses)
        }
    }

    /// The same for a level chosen in the app: it ends just under that one, not at the owed one, and never louder.
    func testACoarseDeviceComesDownToTheLevelTheUserChose() async throws {
        let engine = try await makeDeviceEngine()
        var clock = 100.0
        engine.volumeSafety.now = { clock }
        _ = try returnedLouder(engine) { volume.stored = { _ in 0.6 } }
        volume.stored = { ($0 * 10 - 1e-9).rounded(.up) / 10 }
        try engine.setMasterVolumeLevel(0.32)
        XCTAssertEqual(volume.levels[41], 0.4)
        for _ in 0..<3 {
            clock += 1.1
            engine.lookAtReturns()
        }
        XCTAssertEqual(try XCTUnwrap(volume.levels[41]), 0.3, accuracy: 1e-9)
        XCTAssertNil(engine.volumeSafety.returnsToUndo["dac"])
        XCTAssertNil(engine.lastErrorDescription)
    }

    /// Late and rounding up: the level just above the one asked for is the app's own doing, not the system's volume.
    func testALateDeviceThatRoundsUpIsNotTakenForAChoice() async throws {
        let engine = try await makeDeviceEngine()
        var clock = 100.0
        engine.volumeSafety.now = { clock }
        let (profiles, _, second) = try returnedLouder(engine) { [volume] in volume.stored = { _ in volume.levels[41] ?? 0 } }
        clock += 0.3
        volume.levels[41] = 0.21
        volume.onExternalChange?()
        XCTAssertNotNil(engine.volumeSafety.returnsToUndo["dac"], "on the way")
        volume.stored = { $0 + 0.01 }
        for _ in 0..<2 {
            clock += 1.1
            engine.lookAtReturns()
        }
        XCTAssertLessThanOrEqual(try XCTUnwrap(volume.levels[41]), 0.202, "asked for less")
        XCTAssertNil(engine.volumeSafety.returnsToUndo["dac"])
        profiles.rememberSystemVolume()
        let remembered = engine.volumeSafety.systemVolumes[second.uuidString]?.level ?? 0.6
        XCTAssertEqual(remembered, 0.6, "still the second system's own")
    }

    /// The selected output refuses the maximum level; one that is not selected coming down does not take that message away.
    func testAnotherOutputsSuccessKeepsTheMaximumLevelMessage() async throws {
        let engine = try await makeDeviceEngine()
        volume.levels[42] = 0.9
        _ = try returnedLouder(engine) { volume.stored = { _ in 0.6 } }
        try engine.selectOutput(uid: "other")
        volume.stored = { _ in 0.9 }
        try engine.setVolumeLimit(-30)
        let message = try XCTUnwrap(engine.lastErrorDescription)
        XCTAssertTrue(message.contains("louder than your maximum level"))
        XCTAssertNotNil(engine.volumeSafety.returnsToUndo["dac"])
        volume.levels[41] = 0.1
        engine.takeBackOtherReturns()
        XCTAssertNil(engine.volumeSafety.returnsToUndo["dac"])
        XCTAssertEqual(engine.lastErrorDescription, message)
        XCTAssertEqual(engine.volumeRefusalMessage, message)
        volume.stored = { $0 }
        try engine.setVolumeLimit(nil)
    }

    private func makeDeviceEngine() async throws -> AudioIOEngine {
        volume.levels = [41: 0.2]
        volume.loudest = [:]
        volume.unreadable = []
        volume.stored = { $0 }
        return try await makeEngine().engine
    }

    /// G24: while the returned device cannot be read the slider moves software volume only, so nothing is settled by it.
    func testASliderMoveWhileTheReturnedDeviceIsUnreadableDoesNotForgetTheTakeBack() async throws {
        let engine = try await makeDeviceEngine()
        _ = try returnedLouder(engine) { volume.unreadable = [41] }
        XCTAssertEqual(engine.masterVolumeCapabilities.controlMode, .softwareDSP)
        try engine.setMasterVolumeLevel(0.1)
        volume.unreadable = []
        engine.applyVolumeSafetyBeforeBuild()
        XCTAssertEqual(volume.levels[41], 0.2)
    }

    /// G24: a level asked for in the app counts only when the device follows it.
    func testALevelARefusingDeviceIgnoresKeepsTheWarningAndTheTakeBack() async throws {
        let engine = try await makeDeviceEngine()
        _ = try returnedLouder(engine) { volume.stored = { _ in 0.6 } }
        try engine.setMasterVolumeLevel(0.3)
        XCTAssertEqual(engine.masterVolumeConfiguration.level, 0.6, "what the device plays at")
        XCTAssertTrue(engine.volumeSafetyMessageShown)
        try engine.setMasterMuted(true)
        try engine.setMasterMuted(false)
        XCTAssertTrue(engine.volumeSafetyMessageShown, "a mute changes nothing about it")
        try engine.selectOutput(uid: "other")
        XCTAssertNil(engine.lastErrorDescription)
        try engine.selectOutput(uid: "dac")
        XCTAssertTrue(engine.volumeSafetyMessageShown, "choosing the output again")
        volume.stored = { $0 }
        engine.applyVolumeSafetyBeforeBuild()
        XCTAssertEqual(volume.levels[41], 0.2, "the request was never followed, so the quieter level still holds")
        XCTAssertNil(engine.lastErrorDescription)

        // One that follows, also roughly, ends it; and louder than before is a choice as well.
        for chosen in [0.3, 0.7] {
            let engine = try await makeDeviceEngine()
            _ = try returnedLouder(engine) { volume.stored = { _ in 0.6 } }
            volume.stored = { $0 + 0.01 }
            try engine.setMasterVolumeLevel(chosen)
            XCTAssertNil(engine.volumeSafety.returnsToUndo["dac"])
            XCTAssertNil(engine.lastErrorDescription)
            engine.applyVolumeSafetyBeforeBuild()
            let level = try XCTUnwrap(volume.levels[41])
            XCTAssertLessThanOrEqual(level, chosen + 0.002, "never louder than asked")
            XCTAssertGreaterThan(level, chosen - 0.04)
        }
    }

    /// G24: a device that follows a request but reports it only later: the warning goes with the late report.
    func testALateReportOfTheRequestedLevelEndsTheWarning() async throws {
        let engine = try await makeDeviceEngine()
        _ = try returnedLouder(engine) { volume.stored = { _ in 0.6 } }
        try engine.setMasterVolumeLevel(0.3)
        XCTAssertTrue(engine.volumeSafetyMessageShown)
        let writes = volume.writes.count
        volume.levels[41] = 0.3
        volume.onExternalChange?()
        XCTAssertEqual(engine.masterVolumeConfiguration.level, 0.3)
        XCTAssertNil(engine.volumeSafety.returnsToUndo["dac"])
        XCTAssertNil(engine.lastErrorDescription)
        XCTAssertEqual(volume.writes.count, writes, "nothing more to ask for")
    }

    /// G24: a device that comes partly down and goes back up is still at the volume nobody chose.
    func testADeviceThatGoesBackUpIsStillTakenBack() async throws {
        let engine = try await makeDeviceEngine()
        _ = try returnedLouder(engine) { volume.stored = { max($0, 0.55) } }
        volume.levels[41] = 0.6
        volume.onExternalChange?()
        XCTAssertNotNil(engine.volumeSafety.returnsToUndo["dac"])
        XCTAssertTrue(engine.volumeSafetyMessageShown)
        volume.stored = { $0 }
        engine.applyVolumeSafetyBeforeBuild()
        XCTAssertEqual(volume.levels[41], 0.2)
    }

    /// G24 with the maximum level: the limit's own write is not somebody's choice, and it goes down to the lower of the two.
    func testTheLimitAndATakeBackEndAtTheLowerLevel() async throws {
        for (limit, expected) in [(-30.0, 0.2), (-54.0, 0.1)] {
            let engine = try await makeDeviceEngine()
            _ = try returnedLouder(engine) { volume.stored = { _ in 0.6 } }
            volume.stored = { $0 }
            try engine.setVolumeLimit(limit)
            XCTAssertEqual(try XCTUnwrap(volume.levels[41]), expected, accuracy: 1e-9)
            XCTAssertNil(engine.volumeSafety.returnsToUndo["dac"])
            XCTAssertNil(engine.lastErrorDescription)
            try engine.setVolumeLimit(nil)
        }
        // Both refused, then a mute, which the limit turns into a level: still the lower one, and no level goes up.
        let engine = try await makeDeviceEngine()
        _ = try returnedLouder(engine) { volume.stored = { _ in 0.6 } }
        try engine.setVolumeLimit(-30)
        XCTAssertTrue(engine.volumeSafetyMessageShown)
        volume.stored = { $0 }
        try engine.setMasterMuted(true)
        XCTAssertEqual(volume.levels[41], 0.2)
        XCTAssertNil(engine.volumeSafety.returnsToUndo["dac"])
    }

    /// G24: only one of two channels comes down. The loudest one decides, not their mean.
    func testOneChannelThatStaysLoudIsNotASuccess() async throws {
        let engine = try await makeDeviceEngine()
        _ = try returnedLouder(engine) {
            // The left channel accepts, the right stays at 0.35: the mean of the two is under the target.
            volume.stored = { [volume] _ in
                volume.loudest[41] = 0.35
                return 0.175
            }
            volume.keepsLoudest = true
        }
        XCTAssertEqual(volume.levels[41], 0.175)
        XCTAssertEqual(engine.volumeSafety.returnsToUndo["dac"]?.appLevels.last, 0.35)
        volume.onExternalChange?()
        XCTAssertNotNil(engine.volumeSafety.returnsToUndo["dac"], "also at the next reading")
        XCTAssertTrue(engine.volumeSafetyMessageShown)
        volume.keepsLoudest = false
    }

    /// G24: another louder system is chosen before the first volume came down; its refused start goes back to the first level.
    func testASecondRefusedSwitchGoesBackToTheFirstQuietLevel() async throws {
        let engine = try await makeDeviceEngine()
        let (profiles, first, _) = try returnedLouder(engine) { volume.stored = { _ in 0.6 } }
        volume.stored = { $0 }
        engine.volumeSafety.setSystemVolumes([
            first.uuidString: SystemVolumeRecord(outputUID: "dac", controlMode: MasterVolumeControlMode.device.rawValue, level: 0.8),
        ])
        XCTAssertEqual(profiles.selectSystemProfile(first), .applied)
        XCTAssertEqual(volume.levels[41], 0.8)
        profiles.reportRestartFailure(VolumeSafetyError.invalidLimit)
        XCTAssertEqual(volume.levels[41], 0.2)
    }

    /// G24: a slider step smaller than the tolerance is not seen as followed by a device that stays where it is.
    func testATinyStepOnARefusingDeviceKeepsTheTakeBack() async throws {
        let engine = try await makeDeviceEngine()
        _ = try returnedLouder(engine) { volume.stored = { _ in 0.6 } }
        for level in [0.599, 0.601] {
            try engine.setMasterVolumeLevel(level)
            XCTAssertNotNil(engine.volumeSafety.returnsToUndo["dac"], "\(level)")
            XCTAssertTrue(engine.volumeSafetyMessageShown)
        }
        volume.stored = { $0 }
        engine.applyVolumeSafetyBeforeBuild()
        XCTAssertEqual(volume.levels[41], 0.2)
    }

    /// G24: a device that goes only part of the way to the chosen level is not done.
    func testADeviceThatStopsAboveTheChosenLevelIsStillOwed() async throws {
        let engine = try await makeDeviceEngine()
        _ = try returnedLouder(engine) { volume.stored = { _ in 0.6 } }
        volume.stored = { max($0, 0.44) }
        try engine.setMasterVolumeLevel(0.3)
        XCTAssertEqual(engine.masterVolumeConfiguration.level, 0.44, "what the device plays at")
        XCTAssertTrue(engine.volumeSafetyMessageShown)
        volume.stored = { $0 }
        engine.applyVolumeSafetyBeforeBuild()
        XCTAssertEqual(volume.levels[41], 0.2)
        XCTAssertNil(engine.lastErrorDescription)
    }

    /// G24: when the device cannot be read after a write, nothing is known, so the message and the take-back stay.
    func testAnUnreadableAnswerKeepsTheWarning() async throws {
        let engine = try await makeDeviceEngine()
        _ = try returnedLouder(engine) { volume.stored = { _ in 0.6 } }
        volume.stored = { [volume] in volume.unreadable = [41]; return $0 }
        try engine.setMasterVolumeLevel(0.3)
        XCTAssertNotNil(engine.volumeSafety.returnsToUndo["dac"])
        XCTAssertTrue(engine.volumeSafetyMessageShown)
        volume.unreadable = []
        volume.levels[41] = 0.6
        volume.stored = { $0 }
        try engine.synchronizeMasterVolumeFromSelectedDevice()
        XCTAssertEqual(volume.levels[41], 0.2, "asked again once it can be read")
        XCTAssertNil(engine.lastErrorDescription)
    }

    /// G24: a device that refuses and reports every write as a change is asked a few times, not for ever, with a limit
    /// above and below the quieter level.
    func testARefusingDeviceThatReportsEveryWriteIsNotAskedForEver() async throws {
        for limit in [-20.0, -54.0] {
            let engine = try await makeDeviceEngine()
            defer { volume.reportsWrites = false }
            volume.reportsWrites = true
            _ = try returnedLouder(engine) { volume.stored = { _ in 0.6 } }
            var writes = volume.writes.count
            try engine.setVolumeLimit(limit)
            XCTAssertLessThanOrEqual(volume.writes.count - writes, 4, "\(limit)")
            XCTAssertTrue(engine.volumeSafetyMessageShown)
            writes = volume.writes.count
            for _ in 0..<5 { volume.onExternalChange?() }
            XCTAssertEqual(volume.writes.count, writes, "only read")
            try engine.setMasterVolumeLevel(0.1)
            XCTAssertLessThanOrEqual(volume.writes.count - writes, 1)
            XCTAssertEqual(engine.masterVolumeConfiguration.level, 0.6)
            XCTAssertTrue(engine.volumeSafetyMessageShown)
            volume.stored = { $0 }
            engine.applyVolumeSafetyBeforeBuild()
            XCTAssertEqual(try XCTUnwrap(volume.levels[41]), 0.1, accuracy: 1e-9, "\(limit)")
            XCTAssertNil(engine.lastErrorDescription)
            try engine.setVolumeLimit(nil)
        }
    }

    /// The limit alone on a device that refuses and reports every write.
    func testALimitOnARefusingDeviceThatReportsEveryWriteEnds() async throws {
        let engine = try await makeDeviceEngine()
        defer { volume.reportsWrites = false }
        volume.reportsWrites = true
        volume.levels[41] = 0.8
        try engine.synchronizeMasterVolumeFromSelectedDevice()
        volume.stored = { _ in 0.8 }
        let writes = volume.writes.count
        try engine.setVolumeLimit(-20)
        XCTAssertLessThanOrEqual(volume.writes.count - writes, 4)
        XCTAssertTrue(engine.volumeSafetyMessageShown)
        try engine.setVolumeLimit(nil)
    }

    /// G24: another app holds the returned device: nothing is written to it, and once it is free it is turned down.
    func testATakeBackAskedForWhileTheDeviceIsHeldHappensOnRelease() async throws {
        let engine = try await makeDeviceEngine()
        _ = try returnedLouder(engine) { volume.stored = { _ in 0.6 } }
        volume.stored = { $0 }
        engine.recovery.setExclusiveHoldRestore(
            ExclusiveOutputAccess.ProtectionRestore(uid: "dac", unmute: false, volume: 0.6, userLevel: 0.6), for: "dac")
        let writes = volume.writes.count
        engine.applyVolumeSafetyBeforeBuild()
        XCTAssertEqual(volume.writes.count, writes, "held")
        XCTAssertEqual(engine.volumeSafety.returnsToUndo["dac"]?.asksAgain, true)
        engine.retryPendingExclusiveRestore()
        try engine.synchronizeMasterVolumeFromSelectedDevice()
        XCTAssertLessThanOrEqual(volume.writes.dropFirst(writes).max() ?? 0, 0.2)
        XCTAssertEqual(volume.levels[41], 0.2)
        XCTAssertNil(engine.volumeSafety.returnsToUndo["dac"])
        XCTAssertNil(engine.lastErrorDescription)
    }

    /// G24: while a device refuses to come down, the level it stays at is not remembered for the systems chosen meanwhile.
    func testTheLevelOfADeviceThatRefusesIsNotStoredForAQuietSystem() async throws {
        let engine = try await makeDeviceEngine()
        let (profiles, first, second) = try returnedLouder(engine) { volume.stored = { _ in 0.6 } }
        XCTAssertEqual(profiles.selectSystemProfile(first), .applied)
        XCTAssertEqual(profiles.selectSystemProfile(second), .applied)
        XCTAssertEqual(store.systemVolumes[first.uuidString]?.level, 0.2)
        XCTAssertEqual(store.systemVolumes[second.uuidString]?.level, 0.6)
        volume.stored = { $0 }
        XCTAssertEqual(profiles.selectSystemProfile(first), .applied)
        XCTAssertEqual(volume.levels[41], 0.2)
    }

    /// The same undo with the device still there but refusing: it says so instead of showing a level that does not play.
    func testARefusedStartOnADeviceThatRefusesTooIsReported() async throws {
        let engine = try await makeDeviceEngine()
        let (profiles, _, _) = try switchedLouder(engine)
        volume.stored = { _ in 0.6 }
        profiles.reportRestartFailure(VolumeSafetyError.invalidLimit)
        XCTAssertEqual(engine.masterVolumeConfiguration.level, 0.6)
        XCTAssertTrue(engine.volumeSafetyMessageShown)
        volume.stored = { $0 }
        engine.applyVolumeSafetyBeforeBuild()
        XCTAssertEqual(volume.levels[41], 0.2)
    }

    /// G24 for an output without a volume of its own: the level stored for it goes back.
    func testASoftwareVolumeOfAnOutputThatLeftComesBackQuieter() async throws {
        let (engine, _) = try await makeEngine()
        let (profiles, _, second) = try makeProfiles(engine)
        engine.volumeSafety.setRemembersVolumePerSystem(true)
        try engine.setMasterVolumeLevel(0.2)
        engine.volumeSafety.setSystemVolumes([
            second.uuidString: SystemVolumeRecord(outputUID: "dac", controlMode: MasterVolumeControlMode.softwareDSP.rawValue, level: 0.6),
        ])
        XCTAssertEqual(profiles.selectSystemProfile(second), .applied)
        XCTAssertEqual(engine.masterVolumeConfiguration.level, 0.6)
        let all = catalog.devices
        catalog.devices = all.filter { $0.uid != "dac" }
        engine.handleDeviceListChanged()
        profiles.reportRestartFailure(VolumeSafetyError.invalidLimit)
        catalog.devices = all
        engine.handleDeviceListChanged()
        XCTAssertEqual(engine.masterVolumeConfiguration.level, 0.2)
        XCTAssertEqual(store.restoredSoftwareVolume(forOutputUID: "dac")?.level, 0.2)
    }

    /// G26: a device that keeps the level it was given only roughly still gets the quieter one back.
    func testADeviceThatRoundsGetsTheQuieterVolumeBack() async throws {
        volume.levels = [41: 0.2]
        volume.stored = { ($0 * 32).rounded() / 32 }
        let (engine, _) = try await makeEngine()
        let (profiles, _, _) = try switchedLouder(engine)
        XCTAssertNotEqual(volume.levels[41], 0.6)
        profiles.reportRestartFailure(VolumeSafetyError.invalidLimit)
        XCTAssertEqual(try XCTUnwrap(volume.levels[41]), 0.2, accuracy: 1.0 / 32)
    }

    /// G27: the reason for the refused start is still there after the volume was put back.
    func testTheReasonOfARefusedStartStaysOnShowAfterTheVolumeIsPutBack() async throws {
        volume.levels = [41: 0.2]
        let (engine, _) = try await makeEngine()
        let (profiles, _, _) = try switchedLouder(engine)
        engine.setLastError("refused for the test")
        profiles.reportRestartFailure(VolumeSafetyError.invalidLimit)
        XCTAssertEqual(volume.levels[41], 0.2)
        XCTAssertEqual(engine.lastErrorDescription, "refused for the test")
    }

    // MARK: What an output consists of (G18, G22) and what the limit covers (G17, G19)

    private final class FakeAggregate: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [String] = ["built-in"]
        private var listener: AudioPropertyListener?
        private var queue: DispatchQueue?
        private var mainReads = 0
        private var reads = 0
        var members: [String] {
            get { lock.withLock { list } }
            set { lock.withLock { list = newValue } }
        }
        var counts: (main: Int, all: Int) { lock.withLock { (mainReads, reads) } }
        var isWatched: Bool { lock.withLock { listener != nil } }
        func read(_ uid: String) -> [String] {
            lock.withLock {
                reads += 1
                if Thread.isMainThread { mainReads += 1 }
                return uid == "multi-output" ? list : []
            }
        }
        var listeners: AudioPropertyListeners {
            AudioPropertyListeners(
                add: { [self] _, _, queue, listener in lock.withLock { self.listener = listener; self.queue = queue }; return noErr },
                remove: { [self] _, _, _, _ in lock.withLock { listener = nil } })
        }
        /// As Core Audio does after an edit in Audio MIDI Setup: the block runs on the queue it was added with.
        func edited(_ list: [String]) {
            members = list
            lock.withLock { queue }?.async { [self] in
                var address = AggregateOutputMembers.listAddress
                lock.withLock { listener }?(1, &address)
            }
        }
    }

    private func until(_ what: String, _ done: () -> Bool) async {
        let deadline = Date().addingTimeInterval(4)
        while !done(), Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(done(), what)
    }

    func testAnEditOfTheMultiOutputDeviceIsNoticedAtOnceAndReadOffTheMainThread() async throws {
        let aggregate = FakeAggregate()
        let made = try await makeEngine(), engine = made.engine
        engine.volumeSafety.membersOfOutput = { aggregate.read($0) }
        engine.volumeSafety.membersWatcher = AggregateMembersWatcher(
            listeners: aggregate.listeners, aggregateID: { $0 == "multi-output" ? 900 : nil })
        try engine.setMasterVolumeLevel(0.2)
        await setSystemOutput("multi-output", made)
        XCTAssertNil(engine.softwareVolumeWarning)
        await until("watched") { aggregate.isWatched && aggregate.counts.all >= 2 }
        let first = aggregate.counts.main

        aggregate.edited(["built-in", "dac"])
        await until("warned by the edit alone") { engine.softwareVolumeWarning != nil }
        XCTAssertEqual(engine.masterVolumeConfiguration.level, 0.2, "nothing moves it")
        aggregate.edited(["built-in"])
        await until("cleared by the edit alone") { engine.softwareVolumeWarning == nil }
        XCTAssertEqual(engine.masterVolumeConfiguration.level, 0.2)
        _ = try engine.refreshOutputDevices()
        await until("read again") { aggregate.counts.all >= 5 }
        XCTAssertEqual(aggregate.counts.main, first, "only an output seen for the first time is read on the main thread")
        await setSystemOutput("built-in", made)
        await until("let go") { !aggregate.isWatched }
    }

    func testTheCardSaysWhenItIsNotKnownWhatMacOSPlaysTo() async throws {
        let made = try await makeEngine(), engine = made.engine
        XCTAssertNil(engine.volumeSafety.unknownFallbackReason)
        await setSystemOutput(nil, made)
        XCTAssertNotNil(engine.volumeSafety.unknownFallbackReason)
        await setSystemOutput(N60_VD_DEVICE_UID, made)
        XCTAssertNotNil(engine.volumeSafety.unknownFallbackReason, "the driver, and nothing stored behind it")
        engine.volumeSafety.previousOutput = PreviousOutput("built-in")
        XCTAssertNil(engine.volumeSafety.unknownFallbackReason)
    }

    func testTheCardNamesTheOutputsTheLimitDoesNotCover() async throws {
        let (engine, _) = try await makeEngine()
        XCTAssertTrue(engine.otherSetupOutputs.isEmpty)
        XCTAssertNil(VolumeSafetySettings.otherOutputsNote([]))
        engine.transport.setSpeakerRoutingConfiguration(SpeakerRoutingTemplate.twoWay.build(
            mains: [.init(lane: 0, name: "Left", endpoints: ["dac", "other"].map { PhysicalOutputEndpoint(deviceUID: $0, channelIndex: 0) }),
                    .init(lane: 1, name: "Right", endpoints: ["dac", "other"].map { PhysicalOutputEndpoint(deviceUID: $0, channelIndex: 1) })],
            crossoverHz: [2_000]))
        XCTAssertEqual(engine.otherSetupOutputs.map(\.uid), ["other"])
        XCTAssertTrue(try XCTUnwrap(VolumeSafetySettings.otherOutputsNote(["B", "C"])).contains("B and C, which keep their own"))
    }

    func testUndoAndRedoOfTheLimitNeverRaiseTheVolume() async throws {
        let (engine, _) = try await makeEngine()
        try engine.setMasterVolumeLevel(0.9)
        let off = VolumeSafetySettings.Choices(limitDB: nil, remembersPerSystem: false)
        let low = VolumeSafetySettings.Choices(limitDB: -30, remembersPerSystem: true)
        let higher = VolumeSafetySettings.Choices(limitDB: -10, remembersPerSystem: false)
        var last = engine.masterVolumeConfiguration.level
        for step in [low, off, higher, low, higher, off] {
            try VolumeSafetySettings.apply(step, to: engine)
            XCTAssertEqual(engine.volumeSafety.limitDB, step.limitDB)
            XCTAssertEqual(engine.volumeSafety.remembersVolumePerSystem, step.remembersPerSystem)
            XCTAssertLessThanOrEqual(engine.masterVolumeConfiguration.level, last)
            last = engine.masterVolumeConfiguration.level
        }
        XCTAssertEqual(last, level(dB: -30), accuracy: 1e-9)
    }

    /// G21: a device that reads back the earlier level for a while ends a few steps low at most, and never above the limit.
    func testADeviceThatReportsLateEndsAtMostAFewStepsUnderTheLimit() async throws {
        for late in 1...8 {
            let device = LateDevice(level: 1, late: late)
            let monitor = Reader("built-in")
            catalog = Catalog(devices: [AudioOutputDevice(
                deviceID: 41, uid: "dac", name: "dac", nominalSampleRate: 48_000,
                availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: 2)])
            let engine = AudioIOEngine(deviceCatalog: catalog, masterVolumeController: device, masterVolumeStore: store)
            engine.volumeSafety.isEnabled = true
            engine.volumeSafety.monitor = DefaultOutputMonitor(reader: monitor, observer: Observer())
            engine.volumeSafety.previousOutput = PreviousOutput(nil)
            engine.volumeSafety.membersOfOutput = { _ in [] }
            _ = try engine.refreshOutputDevices()
            try engine.selectOutput(uid: "dac")
            try engine.setVolumeLimit(-20)
            let cap = 1 - 20.0 / 60
            XCTAssertLessThanOrEqual(device.level, cap + 1e-9, "\(late) late reads")
            XCTAssertGreaterThanOrEqual(device.level, cap - 6.0 / 64 - 1e-9, "\(late) late reads")
            try engine.setVolumeLimit(nil)
        }
    }

    private final class LateDevice: MasterVolumeDeviceControlling {
        var onExternalChange: (() -> Void)?
        private(set) var level: Double
        private var reported: Double, pending = 0
        private let late: Int
        init(level: Double, late: Int) { self.level = level; reported = level; self.late = late }
        func inspect(deviceID: AudioDeviceID) throws -> MasterVolumeDeviceSnapshot {
            if pending > 0 { pending -= 1 } else { reported = level }
            return MasterVolumeDeviceSnapshot(
                capabilities: MasterVolumeDeviceCapabilities(volumeReadable: true, volumeWritable: true), level: reported, muted: nil,
                levelDB: -60 * (1 - reported), loudestLevel: reported)
        }
        func setVolume(_ level: Double, deviceID: AudioDeviceID) throws { self.level = level; pending = late }
        func lowerVolume(above limit: Double, to level: Double, deviceID: AudioDeviceID) throws { try setVolume(level, deviceID: deviceID) }
        func setMuted(_ muted: Bool, deviceID: AudioDeviceID) throws {}
        func monitor(deviceID: AudioDeviceID?) throws {}
        func stopMonitoring() {}
        func volumeLevel(forDecibels decibels: Double, deviceID: AudioDeviceID) -> Double? { 1 + decibels / 60 }
    }

    /// A mute writes no level, so a channel that is quieter than the other stays so.
    func testAMuteLeavesUnevenDeviceChannelsAlone() async throws {
        volume.levels = [41: 0.4]
        volume.loudest = [41: 0.5]
        let (engine, _) = try await makeEngine()
        volume.writes.removeAll()
        try engine.setMasterMuted(true)
        try engine.setMasterMuted(false)
        XCTAssertTrue(volume.writes.isEmpty)
        XCTAssertEqual(volume.loudest[41], 0.5)
        try engine.setMasterVolumeLevel(0.3)
        XCTAssertEqual(volume.writes, [0.3])
    }

    /// The restore uses the running graph's own faded gain change: no rebuild, and the new gain is the one asked for.
    func testARestoredVolumeIsPostedToTheRunningGraphAtEveryRate() async throws {
        for rate in Self.rates {
            let (engine, _) = try await makeEngine(rate: rate)
            try engine.setMasterVolumeLevel(0.5)
            let session = try CoreAudioTransportSession(testingSelectedOutput: try XCTUnwrap(engine.selectedOutputDevice), sampleRate: rate)
            session.markIOStartedForTesting()
            try engine.installTestingStereoSession(session)
            defer { session.stop(fadeOut: false) }
            try engine.setMasterVolumeLevel(0.4)
            let host = try XCTUnwrap(session.unifiedGraphReadback)
            XCTAssertTrue(host.waitForDeferredBuilds())
            func render(_ blocks: Int) throws -> [Float] {
                try (0..<blocks).flatMap { _ in
                    try host.processOffline(input: [[Float]](repeating: [Float](repeating: 0.1, count: 512), count: 2), frames: 512)[0]
                }
            }
            let settle = Int(rate * 0.3 / 512) + 1
            let before = try XCTUnwrap(try render(settle).last)
            let record = SystemVolumeRecord(outputUID: "dac", controlMode: MasterVolumeControlMode.softwareDSP.rawValue, level: 0.8)
            XCTAssertTrue(try engine.restoreSystemVolume(record))
            XCTAssertTrue(session.unifiedGraphReadback === host)
            let after = try render(settle)
            let steps = zip([before] + after, after).map { abs($0 - $1) }.max() ?? 1
            let end = try XCTUnwrap(after.last)
            XCTAssertGreaterThan(end, before, "at \(rate)")
            XCTAssertLessThan(steps, (end - before) / 20, "a fade, not a step, at \(rate)")
        }
    }

    // MARK: The core's taper and the order of the last stages

    /// The Swift taper is a wrapper of the core's; both must agree with the published law, and the limit with both.
    func testTheTaperIsTheCoresToOneInABillion() {
        for step in 1...200 {
            let level = Double(step) / 200
            let dB = 20 / (2 * log10(2)) * log10(level)
            XCTAssertEqual(MasterVolumeConfiguration.softwareTaperDB(forLevel: level) ?? .nan, dB, accuracy: 1e-9)
            XCTAssertEqual(n60_measure_volume_limit_level(1, dB), level, accuracy: 1e-9)
            XCTAssertEqual(n60_measure_volume_limit_level(level / 2, dB), level / 2)
        }
    }

    func testTheVolumeIsAppliedBeforeDitherAtEveryRate() async throws {
        for rate in Self.rates {
            let (engine, _) = try await makeEngine(rate: rate)
            try engine.setMasterVolumeLevel(0.3)
            var snapshot = try engine.stereoTransportStartGraph(sampleRate: rate)
            let configuration = try XCTUnwrap(UnifiedGraphTranslator.stereoConfiguration(snapshot: &snapshot, sampleRate: rate))
            let host = try UnifiedGraphHost(spec: try configuration.makeSpec())
            try host.setDither([OutputDitherGroup(bits: 16, laneMask: 0b11)])
            XCTAssertTrue(host.waitForDeferredBuilds())
            let kinds = host.appliedSpec.stages.map(\.kind)
            let gain = try XCTUnwrap(kinds.lastIndex(of: N60_STAGE_OUTPUT_GAIN.rawValue), "at \(rate)")
            let dither = try XCTUnwrap(kinds.firstIndex(of: N60_STAGE_DITHER.rawValue), "at \(rate)")
            XCTAssertLessThan(gain, dither)
            var out: [Float] = []
            for _ in 0..<(Int(rate * 0.2 / 512) + 1) {
                out = try host.processOffline(input: [[Float]](repeating: [Float](repeating: 0.1, count: 512), count: 2), frames: 512)[0]
            }
            // Dithered to 16 bits after the gain: every sample is a whole 16-bit step.
            XCTAssertLessThan(out.map { abs($0 * 32_768 - ($0 * 32_768).rounded()) }.max() ?? 1, 1e-3, "at \(rate)")
        }
    }

    // MARK: The contour gaps

    private func useContour(_ source: LoudnessLevelSource, headroom: Bool, on engine: AudioIOEngine) throws {
        var dynamics = engine.dynamicsConfiguration
        dynamics.loudnessContour.enabled = true
        dynamics.loudnessContour.levelSource = source
        dynamics.automaticHeadroom.enabled = headroom
        try engine.replaceDynamicsConfiguration(dynamics)
    }

    private func stereo(_ engine: AudioIOEngine, rate: Double) throws -> (loudness: [Float], headroomDB: Double) {
        var snapshot = try engine.stereoTransportStartGraph(sampleRate: rate)
        let spec = try XCTUnwrap(UnifiedGraphTranslator.stereoConfiguration(snapshot: &snapshot, sampleRate: rate)).makeSpec()
        let loudness = try XCTUnwrap(spec.stages.first { $0.stageId == UnifiedGraphConfiguration.loudnessStageId }).params
        return (loudness, 20 * log10(Double(try engine.stereoTransportStartGraph(sampleRate: rate).headroomGainLinear)))
    }

    /// G7: the boost of Integrated Loudness is reserved. G8: System Volume follows the device's own volume, and reserves too.
    func testStereoContourFollowsTheDeviceVolumeAndReservesItsBoostAtEveryRate() async throws {
        for rate in Self.rates {
            for enabled in [true, false] {
                volume.levels = [41: 1]
                let (engine, _) = try await makeEngine(rate: rate, enabled: enabled)
                try useContour(.systemVolume, headroom: true, on: engine)
                let full = try stereo(engine, rate: rate)
                volume.levels[41] = 1.0 / 3  // -40 dB
                engine.handleMasterVolumeDeviceChange()
                let low = try stereo(engine, rate: rate)
                XCTAssertEqual(20 * log10(Double(low.loudness[13] / full.loudness[13])), enabled ? -40 : 0, accuracy: 1e-3, "\(rate)")
                if enabled { XCTAssertLessThan(low.headroomDB, full.headroomDB - 3) } else { XCTAssertEqual(low.headroomDB, full.headroomDB) }

                try useContour(.integrated, headroom: true, on: engine)
                let integrated = try stereo(engine, rate: rate)
                if enabled { XCTAssertLessThan(integrated.headroomDB, -3, "\(rate)") } else { XCTAssertEqual(integrated.headroomDB, 0, accuracy: 1e-6) }
                XCTAssertNil(engine.contourSourceNote, "Automatic Headroom covers it")
                try useContour(.integrated, headroom: false, on: engine)
                XCTAssertEqual(engine.contourSourceNote != nil, enabled)
            }
        }
    }

    func testSystemVolumeSaysWhenTheOutputDoesNotReportItsVolume() async throws {
        volume.levels = [41: 0.5]
        volume.reportsDecibels = false
        let (engine, _) = try await makeEngine()
        try useContour(.systemVolume, headroom: true, on: engine)
        XCTAssertNotNil(engine.contourSourceNote)
        XCTAssertNil(engine.contourLaterVolumeDB(wide: false))
    }

    /// G8, N-channel: the software volume comes after the graph, and now reaches the contour as one posted parameter.
    func testAWideSessionsSystemVolumeFollowsTheSoftwareVolumeAtEveryRate() async throws {
        for rate in Self.rates {
            for headroom in [false, true] {
                let (engine, _) = try await makeEngine(rate: rate, select: "fixture")
                try engine.setMasterVolumeLevel(1)
                var bass = BassManagementConfiguration()
                bass.enabled = true
                try engine.replaceBassManagementConfiguration(bass)
                let session = try WideSessionFixture.make(device: try XCTUnwrap(engine.selectedOutputDevice), rate: rate)
                try engine.installTestingNChannelSession(session)
                defer { engine.removeTestingNChannelSession() }
                try useContour(.systemVolume, headroom: headroom, on: engine)
                let host = try XCTUnwrap(session.unifiedGraphReadback)
                func gains() throws -> (contour: Double, reserveDB: Double) {
                    XCTAssertTrue(host.waitForDeferredBuilds())
                    let stages = host.spec.stages
                    let loudness = try XCTUnwrap(stages.first { $0.stageId == UnifiedGraphConfiguration.loudnessStageId })
                    let reserve = stages.first { $0.stageId == UnifiedGraphProgramDSP.headroomStageId }?.params[0] ?? 1
                    return (20 * log10(Double(loudness.params[13])), 20 * log10(Double(reserve)))
                }
                let topology = host.spec
                XCTAssertEqual(try gains().contour, 0, accuracy: 1e-3)
                for dB in [-40.0, -10, -40] {
                    try engine.setMasterVolumeLevel(level(dB: dB))
                    let now = try gains()
                    XCTAssertEqual(now.contour, dB, accuracy: 1e-2, "\(rate)")
                    if headroom, dB == -40 { XCTAssertLessThan(now.reserveDB, -3) }
                }
                try engine.setMasterVolumeLevel(0)
                XCTAssertNil(engine.seatLevel.retry, "silence is accepted")
                XCTAssertTrue(session.unifiedGraphReadback === host)
                XCTAssertTrue(host.spec.hasSameTopology(as: topology), "only posts at \(rate)")
            }
        }
    }

    // MARK: Settings and the volume controls

    /// Runs `work` while the main run loop turns; hosted pages only lay out in a test that is not itself async.
    private func waiting<T>(_ work: @escaping @MainActor () async throws -> T) throws -> T {
        let done = expectation(description: "async step")
        var result: Result<T, Error>?
        Task { @MainActor in
            do { result = .success(try await work()) } catch { result = .failure(error) }
            done.fulfill()
        }
        wait(for: [done], timeout: 20)
        return try XCTUnwrap(result).get()
    }

    /// macOS draws the menu picker and check box itself, so the harness sees no AppKit control (E30 G20); each still has a
    /// view with its laid-out frame. What they call is tested on the engine above.
    func testTheSettingsSectionFitsAndHasNoLock() throws {
        let made = try waiting { try await self.makeEngine() }
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            var shown: [String: Int] = [:]
            for system in ["built-in", "dac"] {
                try waiting { await self.setSystemOutput(system, made) }
                let page = HostedPage(
                    ScrollView { VolumeSafetySettings(engine: made.engine).padding(DesignSpacing.xl.pt) }.frame(width: size.width),
                    size: size)
                let frames = descendants(page.hosting)
                    .filter { "\(type(of: $0))".contains("FocusRing") }
                    .map { $0.convert($0.bounds, to: page.hosting) }
                shown[system] = frames.count
                for frame in frames {
                    XCTAssertGreaterThanOrEqual(frame.minX, 0)
                    XCTAssertLessThanOrEqual(frame.maxX, size.width)
                }
            }
            XCTAssertEqual(shown["built-in"], 2, "the limit and the per-system switch")
            XCTAssertEqual(shown["dac"], 2, "the same controls on macOS's own output")
        }
    }

    /// G20: the real controls, clicked.
    func testTheSettingsControlsWorkWhenClicked() throws {
        let made = try waiting { try await self.makeEngine(systemOutput: "dac") }, engine = made.engine
        let page = HostedPage(VolumeSafetySettings(engine: engine).frame(width: 600), size: CGSize(width: 700, height: 700))
        let before = engine.masterVolumeConfiguration.level
        page.click(page.drawnControls[1])
        XCTAssertTrue(engine.volumeSafety.remembersVolumePerSystem)
        page.window.undoManager?.undo()
        page.settle()
        XCTAssertFalse(engine.volumeSafety.remembersVolumePerSystem, "undo from the window")
        XCTAssertEqual(engine.masterVolumeConfiguration.level, before)
    }

    private func descendants(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants($0) } }

    func testTheMenuKeepsVolumeAndMuteOnMacOSsOutput() async throws {
        let (engine, _) = try await makeEngine(systemOutput: "dac")
        let actions = PlaybackMenuActions(engine: engine, startProcessing: {})
        let before = engine.masterVolumeConfiguration.level
        try await actions.perform(.volumeUp)
        XCTAssertGreaterThan(engine.masterVolumeConfiguration.level, before)
        try await actions.perform(.volumeDown)
        try await actions.perform(.volumeDown)
        XCTAssertLessThan(engine.masterVolumeConfiguration.level, before)
        XCTAssertTrue(actions.isEnabled(.toggleMute))
    }
}
