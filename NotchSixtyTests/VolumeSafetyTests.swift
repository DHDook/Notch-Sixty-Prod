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
    private var suite = ""
    private var root: URL!

    override func setUpWithError() throws {
        suite = "VolumeSafetyTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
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

        func inspect(deviceID: AudioDeviceID) throws -> MasterVolumeDeviceSnapshot {
            if unreadable.contains(deviceID) { throw MasterVolumeDeviceError.operationFailed(operation: "test", status: -1) }
            guard let level = levels[deviceID] else { return MasterVolumeDeviceSnapshot(capabilities: .softwareOnly, level: nil, muted: nil) }
            return MasterVolumeDeviceSnapshot(
                capabilities: MasterVolumeDeviceCapabilities(volumeReadable: true, volumeWritable: true), level: level, muted: nil,
                levelDB: reportsDecibels ? -60 * (1 - level) : nil, loudestLevel: loudest[deviceID] ?? level)
        }
        func setVolume(_ level: Double, deviceID: AudioDeviceID) throws {
            writes.append(level)
            guard levels[deviceID] != nil else { return }
            levels[deviceID] = stored(level)
            loudest[deviceID] = nil
        }
        /// `loudest` is one channel and `levels` the mean of two, so the other is their difference.
        func lowerVolume(above limit: Double, to level: Double, deviceID: AudioDeviceID) throws {
            guard let mean = levels[deviceID], let loud = loudest[deviceID] else { return try setVolume(level, deviceID: deviceID) }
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
        XCTAssertNil(engine.volumeLockReason, "the device keeps its own volume without the app")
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

    // MARK: The crash gate

    func testSoftwareVolumeIsLockedWhereItIsOnTheMacOSDefaultOutputAndReleasedWhenThatChanges() async throws {
        let made = try await makeEngine(systemOutput: "dac")
        let engine = made.engine
        let held = engine.masterVolumeConfiguration.level
        XCTAssertEqual(held, UserDefaultsMasterVolumeStore.firstUseSoftwareLevel, "launch never moves it to 0 dB")
        XCTAssertNotNil(engine.volumeLockReason)
        for new in [0.0, held / 2, 1.0] {
            XCTAssertThrowsError(try engine.setMasterVolumeLevel(new)) { XCTAssertTrue($0 is VolumeSafetyError) }
        }
        engine.applySoftwareVolumeKey(level: 0.9)
        XCTAssertEqual(engine.masterVolumeConfiguration.level, held)
        try engine.setMasterMuted(true)
        XCTAssertEqual(engine.currentMasterSoftwareGain, 0, "mute stays available")
        try engine.setMasterMuted(false)

        XCTAssertThrowsError(try engine.setVolumeLimit(-40), "a limit would attenuate more")
        XCTAssertNil(engine.volumeSafety.limitDB)

        await setSystemOutput("built-in", made)
        XCTAssertNil(engine.volumeLockReason)
        XCTAssertEqual(engine.masterVolumeConfiguration.level, held, "unlocking changes nothing by itself")
        try engine.setMasterVolumeLevel(0.6)
        await setSystemOutput("dac", made)
        XCTAssertEqual(engine.masterVolumeConfiguration.level, 0.6, "nor does locking")
        XCTAssertNotNil(engine.volumeLockReason)
        await setSystemOutput(nil, made)
        XCTAssertNil(engine.volumeLockReason, "no default output: nothing plays to the DAC")
    }

    func testFullLevelIsOnlyTheConfirmedActionAndNeverPastALimit() async throws {
        let made = try await makeEngine()
        let engine = made.engine
        try engine.setVolumeLimit(-10)
        await setSystemOutput("dac", made)
        XCTAssertThrowsError(try engine.playAtFullLevel())
        try engine.setVolumeLimit(nil)
        try engine.playAtFullLevel()
        XCTAssertEqual(engine.masterVolumeConfiguration.level, 1)
        XCTAssertThrowsError(try engine.setMasterVolumeLevel(0.9), "still locked")
        await setSystemOutput("built-in", made)
        try engine.setMasterVolumeLevel(0.2)
        try engine.playAtFullLevel()
        XCTAssertEqual(engine.masterVolumeConfiguration.level, 0.2, "not a way around an unlocked slider")
    }

    func testTheGateCoversTheOutputBehindTheVirtualDriverAndBeforeTheFirstRead() async throws {
        let made = try await makeEngine(systemOutput: N60_VD_DEVICE_UID)
        XCTAssertNil(made.engine.volumeLockReason)
        made.engine.volumeSafety.previousOutput = PreviousOutput("dac")
        XCTAssertNotNil(made.engine.volumeLockReason, "macOS goes back to it when the virtual device leaves")

        let fresh = VolumeSafetyState()
        fresh.monitor = DefaultOutputMonitor(reader: Reader("dac"), observer: Observer())
        fresh.membersOfOutput = { _ in [] }
        fresh.refreshSystemOutputs()
        XCTAssertEqual(fresh.systemOutputUIDs, ["dac"], "read directly before the monitor's first value")
    }

    func testTheGateSeesThroughAMultiOutputDevice() async throws {
        let made = try await makeEngine(systemOutput: "multi-output")
        XCTAssertNotNil(made.engine.volumeLockReason)
        await setSystemOutput("built-in", made)
        XCTAssertNil(made.engine.volumeLockReason)

        // Behind the virtual driver, and as the selected output itself.
        made.engine.volumeSafety.previousOutput = PreviousOutput("multi-output")
        await setSystemOutput(N60_VD_DEVICE_UID, made)
        XCTAssertNotNil(made.engine.volumeLockReason)
        await setSystemOutput("built-in", made)
        made.engine.volumeSafety.membersOfOutput = { $0 == "other" ? ["built-in"] : [] }
        try made.engine.selectOutput(uid: "other")
        XCTAssertNotNil(made.engine.volumeLockReason)
        try made.engine.selectOutput(uid: "dac")
        XCTAssertNil(made.engine.volumeLockReason)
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
    func testAnOutputThatLeavesComesBackAtItsStoredLevelStillLocked() async throws {
        let made = try await makeEngine(systemOutput: N60_VD_DEVICE_UID)
        let engine = made.engine
        try engine.setMasterVolumeLevel(0.3)
        engine.volumeSafety.previousOutput = PreviousOutput("dac")
        XCTAssertNotNil(engine.volumeLockReason)
        let all = catalog.devices
        catalog.devices = all.filter { $0.uid != "dac" }
        engine.handleDeviceListChanged()
        XCTAssertNil(engine.selectedOutputDevice)
        try? engine.setMasterVolumeLevel(1)
        catalog.devices = all
        engine.handleDeviceListChanged()
        XCTAssertEqual(engine.masterVolumeConfiguration.level, 0.3)
        XCTAssertNotNil(engine.volumeLockReason)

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
        XCTAssertNil(engine.volumeLockReason)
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
        try engine.playAtFullLevel()
        XCTAssertTrue(QuitVolumeWarning.mayQuit())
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
        XCTAssertEqual(profiles.selectSystemProfile(second), .applied, "the switch stands under a lock")
        XCTAssertEqual(engine.masterVolumeConfiguration.level, before, "and the level is held")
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
        volume.levels = [41: 0.2]
        let (engine, _) = try await makeEngine()
        let controller = ProductController(audioEngine: engine)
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
            try await controller.startProcessing()
            XCTFail("the start is refused")
        } catch {}
        XCTAssertEqual(volume.levels[41], 0.2)
        XCTAssertNil(engine.volumeSafety.switchToUndo)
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
    func testTheSettingsSectionFitsAndShowsTheLock() throws {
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
            XCTAssertEqual(shown["dac"], 3, "and Play at Full Level")
        }
    }

    private func descendants(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants($0) } }

    func testTheMenuKeepsMuteButNotVolumeUnderALock() async throws {
        let (engine, _) = try await makeEngine(systemOutput: "dac")
        let actions = PlaybackMenuActions(engine: engine, startProcessing: {}, volumeLocked: { engine.volumeLockReason != nil })
        XCTAssertFalse(actions.isEnabled(.volumeUp))
        XCTAssertFalse(actions.isEnabled(.volumeDown))
        XCTAssertTrue(actions.isEnabled(.toggleMute))
    }
}
