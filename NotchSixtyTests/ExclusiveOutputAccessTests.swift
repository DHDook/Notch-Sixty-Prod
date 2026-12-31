import CoreAudio
import XCTest
@testable import NotchSixty

/// E23 S8: another app takes the selected output in exclusive (hog) mode. The state machine, the policy, the message and
/// the engine's transitions with a fake device whose exclusive owner the test sets.
@MainActor
final class ExclusiveOutputAccessTests: XCTestCase {
    override func tearDown() async throws {
        DriverPathForTests.release()
    }

    private final class Catalog: OutputDeviceCataloging {
        var devices: [AudioOutputDevice]
        init(_ devices: [AudioOutputDevice]) { self.devices = devices }
        func outputDevices() throws -> [AudioOutputDevice] { devices }
    }

    /// A fake device: the test sets the hog owner and fires the listener the engine installed.
    private final class FakeMonitor: AudioHardwareEvents {
        var onDeviceListChanged: (() -> Void)?
        var onSelectedOutputSampleRateChanged: (() -> Void)?
        var onWillSleep: (() -> Void)?
        var onDidWake: (() -> Void)?
        var hogOwner: pid_t? = -1
        var exclusiveWatch: (deviceID: AudioDeviceID, onChange: () -> Void)?
        var rateMonitorDevice: AudioDeviceID?
        func start() throws {}
        func monitorSampleRate(of deviceID: AudioDeviceID?) throws {
            removeSelectedOutputSampleRateMonitor()
            rateMonitorDevice = deviceID
        }
        func removeSelectedOutputSampleRateMonitor() {
            rateMonitorDevice = nil
            exclusiveWatch = nil
        }
        func monitorExclusiveAccess(of deviceID: AudioDeviceID, onChange: @escaping () -> Void) throws {
            exclusiveWatch = (deviceID, onChange)
        }
        /// Per-device owners (G74); a device not listed reads `hogOwner`.
        var ownersByDevice: [AudioDeviceID: pid_t] = [:]
        func exclusiveAccessOwner(of deviceID: AudioDeviceID) -> pid_t? { ownersByDevice[deviceID] ?? hogOwner }
        func stop() { removeSelectedOutputSampleRateMonitor() }

        func setOwner(_ pid: pid_t) {
            hogOwner = pid
            exclusiveWatch?.onChange()
        }
    }

    /// A fake device mute and volume (G73): the test sets what is writable and whether Core Audio refuses.
    private final class FakeVolume: MasterVolumeDeviceControlling {
        var onExternalChange: (() -> Void)?
        var capabilities = MasterVolumeDeviceCapabilities(
            volumeReadable: true, volumeWritable: true, muteReadable: true, muteWritable: true)
        var level: Double = 0.7
        var muted = false
        var refuseWrites = false
        /// Core Audio's controller skips a control that is not settable without throwing.
        var ignoreWrites = false
        var stopMonitoringCalls = 0
        func inspect(deviceID: AudioDeviceID) throws -> MasterVolumeDeviceSnapshot {
            MasterVolumeDeviceSnapshot(capabilities: capabilities, level: level, muted: muted)
        }
        func setVolume(_ level: Double, deviceID: AudioDeviceID) throws {
            if refuseWrites {
                throw MasterVolumeDeviceError.operationFailed(operation: "volume", status: kAudioDevicePermissionsError)
            }
            if !ignoreWrites { self.level = level }
        }
        func setMuted(_ muted: Bool, deviceID: AudioDeviceID) throws {
            if refuseWrites {
                throw MasterVolumeDeviceError.operationFailed(operation: "mute", status: kAudioDevicePermissionsError)
            }
            if !ignoreWrites { self.muted = muted }
        }
        var monitorCalls = 0
        func monitor(deviceID: AudioDeviceID?) throws { monitorCalls += 1 }
        func stopMonitoring() { stopMonitoringCalls += 1 }
    }

    private let dac = AudioOutputDevice(
        deviceID: 41, uid: "usb-dac", name: "USB DAC", nominalSampleRate: 96_000,
        availableSampleRateRanges: [], outputChannelCount: 2)
    /// A pid that is not this process (launchd's is never ours).
    private let otherPID: pid_t = 1

    private func makeEngine(owner: pid_t?) -> (AudioIOEngine, FakeMonitor, Catalog) {
        let (engine, monitor, catalog, _) = makeEngine(owner: owner, device: dac)
        return (engine, monitor, catalog)
    }

    private func makeEngine(
        owner: pid_t?, device: AudioOutputDevice, volume: FakeVolume = FakeVolume()
    ) -> (AudioIOEngine, FakeMonitor, Catalog, FakeVolume) {
        let monitor = FakeMonitor()
        monitor.hogOwner = owner
        let catalog = Catalog([device])
        let engine = AudioIOEngine(
            deviceCatalog: catalog,
            initialRouteConfiguration: AudioRouteConfiguration(selectedOutputUID: device.uid),
            eventMonitor: monitor,
            masterVolumeController: volume)
        return (engine, monitor, catalog, volume)
    }

    /// A four-channel DAC feeding a two-way crossover (E9 calls it a crossover device).
    private let crossoverDAC = AudioOutputDevice(
        deviceID: 42, uid: "xo-dac", name: "Crossover DAC", nominalSampleRate: 96_000,
        availableSampleRateRanges: [], outputChannelCount: 4)

    private func crossoverEngine(owner: pid_t?, volume: FakeVolume = FakeVolume()) throws
        -> (AudioIOEngine, FakeMonitor, FakeVolume) {
        let (engine, monitor, _, fake) = try crossoverEngineWithCatalog(owner: owner, volume: volume)
        return (engine, monitor, fake)
    }

    private func crossoverEngineWithCatalog(owner: pid_t?, volume: FakeVolume = FakeVolume()) throws
        -> (AudioIOEngine, FakeMonitor, Catalog, FakeVolume) {
        let (engine, monitor, catalog, fake) = makeEngine(owner: owner, device: crossoverDAC, volume: volume)
        _ = try engine.refreshOutputDevices()
        let uid = crossoverDAC.uid
        let ep = { (i: UInt32) in PhysicalOutputEndpoint(deviceUID: uid, channelIndex: i) }
        let routing = SpeakerRoutingTemplate.twoWay.build(
            mains: [.init(lane: 0, name: "Left", endpoints: [ep(0), ep(1)]),
                    .init(lane: 1, name: "Right", endpoints: [ep(2), ep(3)])],
            subs: [], crossoverHz: [2_000])!
        XCTAssertTrue(ActiveSpeakerFailsafe.crossoverDeviceUIDs(routing).contains(uid))
        try engine.replaceSpeakerRoutingConfiguration(routing)
        return (engine, monitor, catalog, fake)
    }

    // MARK: State machine

    func testHoldIsEnteredFromRunningReconfiguringRecoveringAndIdleOnly() {
        let expected: Set<AudioLifecycleState> = [.idle, .running, .reconfiguring, .recoveringOutput]
        for state in AudioLifecycleState.allCases {
            let allowed = AudioLifecycleStateMachine.canTransition(from: state, to: .outputHeldByAnotherApp)
            XCTAssertEqual(allowed, expected.contains(state), "\(state)")
        }
    }

    func testHoldLeavesOnlyToRecoveryStopOrFailure() {
        let expected: Set<AudioLifecycleState> = [.recoveringOutput, .stopping, .failed]
        for next in AudioLifecycleState.allCases {
            let allowed = AudioLifecycleStateMachine.canTransition(from: .outputHeldByAnotherApp, to: next)
            XCTAssertEqual(allowed, expected.contains(next), "\(next)")
        }
        // Held never jumps straight back to running: the rebuild always goes through recovery.
        var machine = AudioLifecycleStateMachine(initialState: .outputHeldByAnotherApp)
        XCTAssertThrowsError(try machine.transition(to: .running))
    }

    // MARK: Policy

    func testOtherHolderIgnoresFreeOwnAndUnreadable() {
        XCTAssertNil(ExclusiveOutputAccess.otherHolderPID(hogOwner: -1, ownPID: 500))
        XCTAssertNil(ExclusiveOutputAccess.otherHolderPID(hogOwner: 500, ownPID: 500))
        XCTAssertNil(ExclusiveOutputAccess.otherHolderPID(hogOwner: nil, ownPID: 500))
        XCTAssertNil(ExclusiveOutputAccess.otherHolderPID(hogOwner: 0, ownPID: 500))
        XCTAssertEqual(ExclusiveOutputAccess.otherHolderPID(hogOwner: 812, ownPID: 500, isAlive: { _ in true }), 812)
    }

    func testActionPerState() {
        let holds: Set<AudioLifecycleState> = [.running, .reconfiguring, .recoveringOutput]
        for state in AudioLifecycleState.allCases {
            let hold = ExclusiveOutputAccess.action(state: state, heldByOther: true)
            let release = ExclusiveOutputAccess.action(state: state, heldByOther: false)
            XCTAssertEqual(hold, holds.contains(state) ? .hold : ExclusiveOutputAccess.Action.none, "\(state)")
            XCTAssertEqual(
                release, state == .outputHeldByAnotherApp ? .resume : ExclusiveOutputAccess.Action.none, "\(state)")
        }
    }

    func testOnlyThePermissionsErrorCountsAsARefusal() {
        XCTAssertTrue(ExclusiveOutputAccess.isExclusiveAccessRefusal(
            CoreAudioTransportError.operationFailed(operation: "start output", status: kAudioDevicePermissionsError)))
        XCTAssertFalse(ExclusiveOutputAccess.isExclusiveAccessRefusal(
            CoreAudioTransportError.operationFailed(operation: "start output", status: kAudioHardwareUnspecifiedError)))
        XCTAssertFalse(ExclusiveOutputAccess.isExclusiveAccessRefusal(CoreAudioTransportError.processObjectUnavailable))
    }

    func testMessageNamesHolderAndWarnsOnlyForACrossoverDevice() {
        let plain = ExclusiveOutputAccess.message(holderName: "Player", outputName: "USB DAC", protection: nil)
        XCTAssertTrue(plain.hasPrefix("Player has taken exclusive control of USB DAC"))
        XCTAssertTrue(plain.contains("not processed by Notch Sixty"))
        XCTAssertTrue(plain.contains("resumes when it lets go"))
        XCTAssertFalse(plain.contains("tweeter"))
        let unknown = ExclusiveOutputAccess.message(holderName: nil, outputName: "USB DAC", protection: .muted)
        XCTAssertTrue(unknown.hasPrefix("Another app has taken"))
        XCTAssertTrue(unknown.contains("active crossover"))
        XCTAssertTrue(unknown.contains("tweeter"))
        XCTAssertTrue(unknown.contains("has muted USB DAC"))
        let lowered = ExclusiveOutputAccess.message(holderName: nil, outputName: "USB DAC", protection: .volumeLowered)
        XCTAssertTrue(lowered.contains("turned USB DAC down to zero"))
        let refused = ExclusiveOutputAccess.message(holderName: nil, outputName: "USB DAC", protection: .refused)
        XCTAssertTrue(refused.contains("could not mute USB DAC"))
        XCTAssertTrue(refused.contains("quit it now"))
    }

    // MARK: G73 (owner, option B): mute a crossover-fed device while held

    func testProtectMutesAndRestoreUnmutes() {
        let fake = FakeVolume()
        let (outcome, restore) = ExclusiveOutputAccess.protect(deviceID: 42, uid: "xo", controller: fake)
        XCTAssertEqual(outcome, .muted)
        XCTAssertTrue(fake.muted)
        XCTAssertEqual(fake.level, 0.7, "the mute control is preferred; the level is untouched")
        XCTAssertEqual(restore, .init(uid: "xo", unmute: true, volume: nil))
        XCTAssertTrue(ExclusiveOutputAccess.restore(restore!, deviceID: 42, controller: fake))
        XCTAssertFalse(fake.muted)
    }

    func testProtectLeavesAnAlreadyMutedDeviceAlone() {
        let fake = FakeVolume()
        fake.muted = true
        let (outcome, restore) = ExclusiveOutputAccess.protect(deviceID: 42, uid: "xo", controller: fake)
        XCTAssertEqual(outcome, .alreadyMuted)
        XCTAssertNil(restore, "the user's own mute stays after release")
    }

    func testProtectFallsBackToVolumeZeroAndRestoresTheLevel() {
        let fake = FakeVolume()
        fake.capabilities.muteWritable = false
        let (outcome, restore) = ExclusiveOutputAccess.protect(deviceID: 42, uid: "xo", controller: fake)
        XCTAssertEqual(outcome, .volumeLowered)
        XCTAssertEqual(fake.level, 0)
        XCTAssertTrue(ExclusiveOutputAccess.restore(restore!, deviceID: 42, controller: fake))
        XCTAssertEqual(fake.level, 0.7)
    }

    func testProtectReportsARefusalOrNoControl() {
        let refusing = FakeVolume()
        refusing.refuseWrites = true
        let refused = ExclusiveOutputAccess.protect(deviceID: 42, uid: "xo", controller: refusing)
        XCTAssertEqual(refused.0, .refused)
        XCTAssertNil(refused.1)
        let none = FakeVolume()
        none.capabilities = .softwareOnly
        XCTAssertEqual(ExclusiveOutputAccess.protect(deviceID: 42, uid: "xo", controller: none).0, .refused)
        XCTAssertFalse(none.muted)
        // A refused restore is reported, so the engine can tell the user.
        refusing.muted = true
        XCTAssertFalse(ExclusiveOutputAccess.restore(
            .init(uid: "xo", unmute: true, volume: nil), deviceID: 42, controller: refusing))
    }

    /// Reviewer round 3, finding 1: a write the controller skips silently is read back and reported as refused.
    func testProtectReadsBackAndReportsASilentlySkippedWrite() {
        let skipping = FakeVolume()
        skipping.ignoreWrites = true
        let (outcome, restore) = ExclusiveOutputAccess.protect(deviceID: 42, uid: "xo", controller: skipping)
        XCTAssertEqual(outcome, .refused)
        XCTAssertNil(restore)
        XCTAssertFalse(ExclusiveOutputAccess.message(holderName: nil, outputName: "DAC", protection: outcome)
            .contains("has muted"))
    }

    /// Finding 7: a change the user made while held wins over the restore.
    func testRestoreKeepsAChangeTheUserMadeWhileHeld() {
        let fake = FakeVolume()
        fake.muted = false
        XCTAssertTrue(ExclusiveOutputAccess.restore(
            .init(uid: "xo", unmute: true, volume: nil), deviceID: 42, controller: fake))
        XCTAssertFalse(fake.muted)
        fake.level = 0.3
        XCTAssertTrue(ExclusiveOutputAccess.restore(
            .init(uid: "xo", unmute: false, volume: 0.9), deviceID: 42, controller: fake))
        XCTAssertEqual(fake.level, 0.3, "the user turned it up while held; the saved level does not overwrite it")
    }

    func testAPendingRestoreKeepsTheOriginalState() {
        let pending = ExclusiveOutputAccess.ProtectionRestore(uid: "xo", unmute: false, volume: 0.6)
        XCTAssertEqual(pending.merged(with: .init(uid: "xo", unmute: true, volume: nil)),
                       .init(uid: "xo", unmute: true, volume: 0.6))
        XCTAssertEqual(pending.merged(with: nil), pending)
        XCTAssertEqual(pending.merged(with: .init(uid: "other", unmute: true, volume: nil)), pending)
    }

    func testCrossoverDeviceIsMutedWhileHeldAndUnmutedOnRelease() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let (engine, monitor, fake) = try crossoverEngine(owner: otherPID)
        try engine.start()
        XCTAssertEqual(engine.lifecycleState, .outputHeldByAnotherApp)
        XCTAssertTrue(fake.muted)
        XCTAssertGreaterThan(fake.stopMonitoringCalls, 0, "the engine's own mute is not mirrored into the user volume")
        XCTAssertTrue(engine.lastErrorDescription?.contains("has muted Crossover DAC") == true)
        monitor.setOwner(-1)
        XCTAssertEqual(engine.lifecycleState, .recoveringOutput)
        XCTAssertFalse(fake.muted)
        XCTAssertNil(engine.lastErrorDescription)
        engine.stop()
    }

    /// Reviewer round 4, finding 1: Stop while the other app still plays to the device leaves it muted (owner: restore
    /// on release), says so, and a later device-list change after the holder has gone unmutes it.
    func testStopWhileStillHeldKeepsTheDeviceMutedUntilTheHolderGoes() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let (engine, monitor, fake) = try crossoverEngine(owner: otherPID)
        try engine.start()
        XCTAssertTrue(fake.muted)
        engine.stop()
        XCTAssertEqual(engine.lifecycleState, .idle)
        XCTAssertTrue(fake.muted)
        XCTAssertTrue(engine.lastErrorDescription?.contains("still holds Crossover DAC") == true)
        monitor.onDeviceListChanged?()
        XCTAssertTrue(fake.muted, "still held")
        monitor.hogOwner = -1
        monitor.onDeviceListChanged?()
        XCTAssertFalse(fake.muted)
        XCTAssertTrue(engine.recovery.exclusiveHoldRestores.isEmpty)
    }

    func testStopAfterTheHolderLeftUnmutesTheDevice() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let (engine, monitor, fake) = try crossoverEngine(owner: otherPID)
        try engine.start()
        monitor.hogOwner = -1  // gone, listener not yet delivered
        engine.stop()
        XCTAssertFalse(fake.muted)
    }

    /// Finding 2: the app's volume and mute controls do not write a protected device while held.
    func testVolumeControlsDoNotUnmuteAHeldCrossoverDevice() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let (engine, _, fake) = try crossoverEngine(owner: otherPID)
        try engine.start()
        XCTAssertTrue(fake.muted)
        try engine.setMasterMuted(false)
        try engine.setMasterVolumeLevel(1)
        XCTAssertTrue(fake.muted)
        XCTAssertEqual(fake.level, 0.7)
        XCTAssertTrue(engine.lastErrorDescription?.contains("has muted Crossover DAC") == true)
        engine.stop()
    }

    /// Round 5, finding 1: a media-key press on a software-volume DAC does not clear the hold message.
    func testVolumeKeyWhileHeldKeepsTheRefusalMessage() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let software = FakeVolume()
        software.capabilities = .softwareOnly
        let (engine, _, _) = try crossoverEngine(owner: otherPID, volume: software)
        try engine.start()
        XCTAssertTrue(engine.lastErrorDescription?.contains("could not mute Crossover DAC") == true)
        engine.applySoftwareVolumeKey(level: 0.5)
        XCTAssertTrue(engine.lastErrorDescription?.contains("could not mute Crossover DAC") == true)
        engine.stop()
    }

    /// Round 5, finding 2: Quit retries a restore left pending by Stop while held, once the holder has gone.
    func testQuitRestoresAfterTheHolderLeftAndKeepsTheMuteWhileStillHeld() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let (engine, _, fake) = try crossoverEngine(owner: otherPID)
        try engine.start()
        engine.stop()
        engine.shutdownForTermination()
        XCTAssertTrue(fake.muted, "still held at Quit: stays muted (G84)")

        let (engine2, monitor2, fake2) = try crossoverEngine(owner: otherPID)
        try engine2.start()
        engine2.stop()
        monitor2.hogOwner = -1  // let go while idle: no listener, no device-list change
        engine2.shutdownForTermination()
        XCTAssertFalse(fake2.muted)
    }

    /// Finding 3: a hold on one device keeps another device's pending restore.
    func testAHoldKeepsAnotherDevicesPendingRestore() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let (engine, _, _) = try crossoverEngine(owner: otherPID)
        let other = ExclusiveOutputAccess.ProtectionRestore(uid: "unplugged-dac", unmute: true, volume: nil)
        engine.recovery.setExclusiveHoldRestore(other, for: other.uid)
        try engine.start()
        XCTAssertEqual(engine.recovery.exclusiveHoldRestores[other.uid], other)
        XCTAssertNotNil(engine.recovery.exclusiveHoldRestores["xo-dac"])
        engine.stop()
        XCTAssertEqual(engine.recovery.exclusiveHoldRestores[other.uid], other, "absent: waits for its replug")
    }

    func testRefusedMuteIsReportedInTheMessage() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let refusing = FakeVolume()
        refusing.refuseWrites = true
        let (engine, _, fake) = try crossoverEngine(owner: otherPID, volume: refusing)
        try engine.start()
        XCTAssertEqual(engine.lifecycleState, .outputHeldByAnotherApp)
        XCTAssertFalse(fake.muted)
        XCTAssertTrue(engine.lastErrorDescription?.contains("could not mute Crossover DAC") == true)
        engine.stop()
    }

    /// Finding 3: a refused unmute is reported on release, stays pending, and is retried (and reported again) after
    /// the rebuild, whose success would otherwise clear the message.
    func testRefusedUnmuteOnReleaseIsReportedAndRetriedAfterTheRebuild() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let (engine, monitor, fake) = try crossoverEngine(owner: otherPID)
        try engine.start()
        XCTAssertTrue(fake.muted)
        fake.refuseWrites = true
        monitor.setOwner(-1)
        XCTAssertEqual(engine.lifecycleState, .recoveringOutput)
        XCTAssertTrue(engine.lastErrorDescription?.contains("could not unmute Crossover DAC") == true)
        XCTAssertNotNil(engine.recovery.exclusiveHoldRestores["xo-dac"], "kept for a retry")
        XCTAssertEqual(engine.exclusiveRestoreMessageAfterRebuild(),
                       ExclusiveOutputAccess.restoreFailedMessage(outputName: "Crossover DAC"))
        fake.refuseWrites = false
        XCTAssertNil(engine.exclusiveRestoreMessageAfterRebuild())
        XCTAssertFalse(fake.muted)
        XCTAssertTrue(engine.recovery.exclusiveHoldRestores.isEmpty)
        engine.stop()
    }

    /// Finding 4: a new hold after a refused unmute keeps the engine's own earlier mute as the engine's.
    func testNewHoldAfterARefusedUnmuteStillRestoresLater() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let (engine, monitor, fake) = try crossoverEngine(owner: otherPID)
        try engine.start()
        fake.refuseWrites = true
        monitor.setOwner(-1)
        fake.refuseWrites = false
        // Recovery has no watch; the check before its next build attempt finds the new holder.
        monitor.hogOwner = otherPID
        XCTAssertTrue(engine.holdIfOutputHeldByAnotherApp(crossoverDAC))
        XCTAssertEqual(engine.lifecycleState, .outputHeldByAnotherApp)
        XCTAssertTrue(engine.lastErrorDescription?.contains("has muted Crossover DAC") == true)
        monitor.setOwner(-1)
        XCTAssertFalse(fake.muted, "the earlier engine mute is undone on release, not taken for the user's")
        engine.stop()
    }

    /// Finding 2: unplugged while held and muted, the device comes back muted; the restore waits for the replug.
    func testUnplugWhileHeldRestoresTheDeviceOnReplug() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let (engine, monitor, catalog, fake) = try crossoverEngineWithCatalog(owner: otherPID)
        try engine.start()
        XCTAssertTrue(fake.muted)
        let device = catalog.devices
        catalog.devices = []
        monitor.onDeviceListChanged?()
        XCTAssertEqual(engine.lifecycleState, .recoveringOutput)
        XCTAssertTrue(fake.muted)
        XCTAssertNotNil(engine.recovery.exclusiveHoldRestores["xo-dac"])
        engine.stop()
        catalog.devices = device
        monitor.onDeviceListChanged?()
        XCTAssertTrue(fake.muted, "replugged but taken again by the other app: stays muted")
        monitor.hogOwner = -1
        monitor.onDeviceListChanged?()
        XCTAssertFalse(fake.muted)
        XCTAssertTrue(engine.recovery.exclusiveHoldRestores.isEmpty)
    }

    /// Finding 5: a device-list change while held (our own teardown posts them) neither unmutes nor clears the message.
    func testDeviceListChangeWhileHeldKeepsTheMuteAndTheMessage() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let (engine, monitor, fake) = try crossoverEngine(owner: otherPID)
        try engine.start()
        let calls = fake.stopMonitoringCalls
        monitor.onDeviceListChanged?()
        XCTAssertEqual(engine.lifecycleState, .outputHeldByAnotherApp)
        XCTAssertTrue(fake.muted)
        XCTAssertEqual(fake.stopMonitoringCalls, calls)
        XCTAssertTrue(engine.lastErrorDescription?.contains("has muted Crossover DAC") == true)
        engine.handleMasterVolumeDeviceChange()
        XCTAssertTrue(engine.lastErrorDescription?.contains("has muted Crossover DAC") == true)
        engine.stop()
    }

    func testFailureAfterTheHolderLeftRestoresTheDevice() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let (engine, monitor, fake) = try crossoverEngine(owner: otherPID)
        try engine.start()
        XCTAssertTrue(fake.muted)
        monitor.hogOwner = -1
        engine.forceFailedState(CoreAudioTransportError.processObjectUnavailable)
        XCTAssertEqual(engine.lifecycleState, .failed)
        XCTAssertFalse(fake.muted)
        engine.stop()
    }

    func testRefusedUnmuteOnStopIsReported() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let (engine, monitor, fake) = try crossoverEngine(owner: otherPID)
        try engine.start()
        monitor.hogOwner = -1
        fake.refuseWrites = true
        engine.stop()
        XCTAssertEqual(engine.lifecycleState, .idle)
        XCTAssertTrue(engine.lastErrorDescription?.contains("could not unmute Crossover DAC") == true)
    }

    func testDeviceWithoutACrossoverIsNeverMuted() throws {
        let (engine, _, _, fake) = makeEngine(owner: otherPID, device: dac)
        try engine.start()
        XCTAssertEqual(engine.lifecycleState, .outputHeldByAnotherApp)
        XCTAssertFalse(fake.muted)
        XCTAssertEqual(fake.level, 0.7)
        XCTAssertFalse(engine.lastErrorDescription?.contains("tweeter") == true)
        engine.stop()
    }

    // MARK: Engine with a fake device

    func testStartWhileHeldWaitsInTheNamedStateWithAMessage() throws {
        let (engine, monitor, _) = makeEngine(owner: otherPID)
        try engine.start()
        XCTAssertEqual(engine.lifecycleState, .outputHeldByAnotherApp)
        XCTAssertTrue(engine.lastErrorDescription?.contains("exclusive control of USB DAC") == true)
        XCTAssertEqual(monitor.exclusiveWatch?.deviceID, dac.deviceID, "watches the device for its release")
        XCTAssertNil(monitor.rateMonitorDevice, "rate changes are ignored while held")
        XCTAssertFalse(engine.liveNChannelActive)
        engine.stop()
    }

    func testReleaseRebuildsThroughRecovery() throws {
        let (engine, monitor, _) = makeEngine(owner: otherPID)
        try engine.start()
        monitor.setOwner(-1)
        XCTAssertEqual(engine.lifecycleState, .recoveringOutput)
        XCTAssertNil(engine.lastErrorDescription)
        engine.stop()
        XCTAssertEqual(engine.lifecycleState, .idle)
    }

    func testOwnerChangeWithoutReleaseKeepsWaiting() throws {
        let (engine, monitor, _) = makeEngine(owner: otherPID)
        try engine.start()
        monitor.setOwner(getppid())  // a live process that is not this one
        XCTAssertEqual(engine.lifecycleState, .outputHeldByAnotherApp)
        XCTAssertNotNil(monitor.exclusiveWatch)
        engine.stop()
    }

    func testUnplugWhileHeldWaitsForTheSameDevice() throws {
        let (engine, monitor, catalog) = makeEngine(owner: otherPID)
        try engine.start()
        catalog.devices = []
        monitor.onDeviceListChanged?()
        XCTAssertEqual(engine.lifecycleState, .recoveringOutput)
        engine.stop()
    }

    func testStopWhileHeldGoesIdleAndRemovesTheWatch() throws {
        let (engine, monitor, _) = makeEngine(owner: otherPID)
        try engine.start()
        engine.stop()
        XCTAssertEqual(engine.lifecycleState, .idle)
        XCTAssertNil(monitor.exclusiveWatch)
    }

    func testIdleEngineIgnoresOwnerChanges() {
        let (engine, _, _) = makeEngine(owner: otherPID)
        engine.handleSelectedOutputExclusiveAccessChanged()
        XCTAssertEqual(engine.lifecycleState, .idle)
    }

    /// Reviewer case: a '!hog' refusal while the selected output reads free or unreadable is an ordinary build failure
    /// (counted backoff), never a hold nobody can end.
    func testRefusalHoldsOnlyWhenAnotherAppOwnsTheSelectedOutput() throws {
        let refusal = CoreAudioTransportError.operationFailed(operation: "start", status: kAudioDevicePermissionsError)
        for owner in [pid_t(-1), nil] {
            let (engine, _, _) = makeEngine(owner: owner)
            XCTAssertFalse(engine.holdIfExclusiveAccessRefused(refusal, output: dac), "\(String(describing: owner))")
            XCTAssertEqual(engine.lifecycleState, .idle)
        }
        let (engine, _, _) = makeEngine(owner: otherPID)
        XCTAssertFalse(engine.holdIfExclusiveAccessRefused(CoreAudioTransportError.processObjectUnavailable, output: dac))
        XCTAssertTrue(engine.holdIfExclusiveAccessRefused(refusal, output: dac))
        XCTAssertEqual(engine.lifecycleState, .outputHeldByAnotherApp)
        // Already held: a second refusal cannot re-enter, and says so.
        XCTAssertFalse(engine.holdIfExclusiveAccessRefused(refusal, output: dac))
        engine.stop()
    }

    func testOwnHogAndUnreadableOwnerAreNotAnotherApp() {
        XCTAssertNil(makeEngine(owner: getpid()).0.exclusiveHolder(of: dac))
        XCTAssertNil(makeEngine(owner: nil).0.exclusiveHolder(of: dac))
        XCTAssertEqual(makeEngine(owner: otherPID).0.exclusiveHolder(of: dac)?.pid, otherPID)
    }

    // MARK: S8 follow-ups (G74, G76, G77, G86-G92)

    private let refusal = CoreAudioTransportError.operationFailed(
        operation: "start output", status: kAudioDevicePermissionsError)
    /// Above the highest pid macOS hands out, so no process has it.
    private let exitedPID: pid_t = 999_999

    /// G76: an owner whose process has exited is not a holder.
    func testAnExitedOwnerIsNotAHolder() {
        XCTAssertNil(ExclusiveOutputAccess.otherHolderPID(hogOwner: 812, ownPID: 500, isAlive: { _ in false }))
        XCTAssertEqual(ExclusiveOutputAccess.otherHolderPID(hogOwner: 812, ownPID: 500, isAlive: { _ in true }), 812)
        XCTAssertTrue(ExclusiveOutputAccess.isProcessAlive(getpid()))
        XCTAssertTrue(ExclusiveOutputAccess.isProcessAlive(otherPID), "launchd exists even when signalling it is refused")
        XCTAssertFalse(ExclusiveOutputAccess.isProcessAlive(exitedPID))
        XCTAssertNil(makeEngine(owner: exitedPID).0.exclusiveHolder(of: dac))
    }

    /// G76: the liveness check ends a hold whose owner exited without Core Audio clearing it; a stale check does not.
    func testLivenessCheckEndsAHoldWhoseOwnerExited() throws {
        let (engine, monitor, _) = makeEngine(owner: otherPID)
        try engine.start()
        let generation = engine.recovery.exclusiveHoldWatchGeneration
        monitor.hogOwner = exitedPID  // no listener event
        engine.checkExclusiveHoldLiveness(generation: generation &- 1)
        XCTAssertEqual(engine.lifecycleState, .outputHeldByAnotherApp, "a check from an earlier hold is ignored")
        engine.checkExclusiveHoldLiveness(generation: generation)
        XCTAssertEqual(engine.lifecycleState, .recoveringOutput)
        XCTAssertNotEqual(engine.recovery.exclusiveHoldWatchGeneration, generation, "leaving the hold ends the checks")
        engine.stop()
    }

    func testLivenessCheckKeepsWaitingWhileTheOwnerLives() throws {
        let (engine, _, _) = makeEngine(owner: otherPID)
        try engine.start()
        engine.checkExclusiveHoldLiveness(generation: engine.recovery.exclusiveHoldWatchGeneration)
        XCTAssertEqual(engine.lifecycleState, .outputHeldByAnotherApp)
        engine.stop()
    }

    /// G76: a device that re-enumerates with a new AudioDeviceID while held is watched again and muted again.
    func testReEnumeratedDeviceIsWatchedAndProtectedAgain() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let (engine, monitor, catalog, fake) = try crossoverEngineWithCatalog(owner: otherPID)
        try engine.start()
        XCTAssertEqual(monitor.exclusiveWatch?.deviceID, crossoverDAC.deviceID)
        let renumbered = AudioOutputDevice(
            deviceID: 99, uid: crossoverDAC.uid, name: crossoverDAC.name, nominalSampleRate: 96_000,
            availableSampleRateRanges: [], outputChannelCount: 4)
        catalog.devices = [renumbered]
        fake.muted = false  // the USB reset brought it back unmuted
        monitor.onDeviceListChanged?()
        XCTAssertEqual(engine.lifecycleState, .outputHeldByAnotherApp)
        XCTAssertEqual(monitor.exclusiveWatch?.deviceID, 99)
        XCTAssertTrue(fake.muted)
        XCTAssertTrue(engine.lastErrorDescription?.contains("has muted Crossover DAC") == true)
        monitor.setOwner(-1)
        XCTAssertEqual(engine.lifecycleState, .recoveringOutput)
        XCTAssertFalse(fake.muted, "the original record still undoes the engine's mute")
        engine.stop()
    }

    /// G77, G92: a '!hog' refusal thrown by the build inside start() (the player took the device during the build)
    /// settles in idle from a start-up state and then waits in the named state.
    func testHogRefusalFromTheBuildDuringStartEntersTheHold() throws {
        let (engine, monitor, _) = makeEngine(owner: -1)
        engine.transport.buildTransportInterceptorForTesting = { [refusal, otherPID] _ in
            monitor.hogOwner = otherPID
            throw refusal
        }
        try engine.start()
        XCTAssertEqual(engine.lifecycleState, .outputHeldByAnotherApp)
        XCTAssertTrue(engine.lastErrorDescription?.contains("exclusive control of USB DAC") == true)
        XCTAssertEqual(monitor.exclusiveWatch?.deviceID, dac.deviceID)
        engine.stop()
    }

    /// G77: a '!hog' refusal from the build in the recovery attempt enters the hold; with the owner free it is an
    /// ordinary counted build failure.
    func testHogRefusalFromTheRecoveryBuild() throws {
        let (engine, monitor, _) = makeEngine(owner: otherPID)
        try engine.start()
        monitor.setOwner(-1)
        XCTAssertEqual(engine.lifecycleState, .recoveringOutput)
        engine.transport.buildTransportInterceptorForTesting = { [refusal] _ in throw refusal }
        engine.performRecoveryAttempt(generation: engine.recoveryGeneration)
        XCTAssertEqual(engine.lifecycleState, .recoveringOutput)
        XCTAssertEqual(engine.recoveryConsecutiveBuildFailures, 1)
        XCTAssertTrue(engine.lastErrorDescription?.contains("not ready yet") == true)

        engine.transport.buildTransportInterceptorForTesting = { [refusal, otherPID] _ in
            monitor.hogOwner = otherPID
            throw refusal
        }
        engine.performRecoveryAttempt(generation: engine.recoveryGeneration)
        XCTAssertEqual(engine.lifecycleState, .outputHeldByAnotherApp)
        XCTAssertTrue(engine.lastErrorDescription?.contains("exclusive control of USB DAC") == true)
        engine.stop()
    }

    /// G74: a refusal from another device of the build names that device's holder (still a counted failure).
    func testRefusalFromAnotherBuildDeviceNamesItsHolder() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let satellite = AudioOutputDevice(
            deviceID: 51, uid: "sat-dac", name: "Satellite DAC", nominalSampleRate: 96_000,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 96_000, maximum: 96_000)], outputChannelCount: 2)
        let (engine, monitor, catalog) = makeEngine(owner: -1)
        // A group needs a common rate, so both list theirs.
        let main = AudioOutputDevice(
            deviceID: dac.deviceID, uid: dac.uid, name: dac.name, nominalSampleRate: 96_000,
            availableSampleRateRanges: satellite.availableSampleRateRanges, outputChannelCount: 2)
        catalog.devices = [main, satellite]
        _ = try engine.refreshOutputDevices()
        let ep = { (uid: String, i: UInt32) in PhysicalOutputEndpoint(deviceUID: uid, channelIndex: i) }
        let routing = SpeakerRoutingTemplate.twoWay.build(
            mains: [.init(lane: 0, name: "Left", endpoints: [ep(dac.uid, 0), ep(dac.uid, 1)]),
                    .init(lane: 1, name: "Right", endpoints: [ep(satellite.uid, 0), ep(satellite.uid, 1)])],
            subs: [], crossoverHz: [2_000])!
        try engine.replaceSpeakerRoutingConfiguration(routing)
        monitor.ownersByDevice[satellite.deviceID] = otherPID
        XCTAssertNil(engine.exclusiveSourceRefusalMessage(CoreAudioTransportError.processObjectUnavailable, output: dac))
        engine.transport.buildTransportInterceptorForTesting = { [refusal] _ in throw refusal }
        XCTAssertThrowsError(try engine.start())
        XCTAssertEqual(engine.lifecycleState, .failed, "only the selected output's owner can end a hold")
        let message = try XCTUnwrap(engine.lastErrorDescription)
        XCTAssertTrue(message.contains("exclusive control of Satellite DAC"), message)
        XCTAssertTrue(message.contains("play to USB DAC"), message)
    }

    /// G86: an in-app mute or level change while held goes into the pending restore and is written on release.
    func testInAppMuteWhileHeldIsKeptOnRelease() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let (engine, monitor, fake) = try crossoverEngine(owner: otherPID)
        try engine.syncMasterVolumeMonitorToSelectedOutput()
        try engine.start()
        try engine.setMasterMuted(true)
        XCTAssertNotNil(engine.recovery.exclusiveHoldRestores["xo-dac"]?.userMuted)
        monitor.setOwner(-1)
        XCTAssertTrue(fake.muted, "the user muted in the app during the hold")
        XCTAssertTrue(engine.recovery.exclusiveHoldRestores.isEmpty)
        engine.stop()
    }

    func testInAppLevelWhileHeldIsWrittenOnRelease() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let (engine, monitor, fake) = try crossoverEngine(owner: otherPID)
        try engine.syncMasterVolumeMonitorToSelectedOutput()
        try engine.start()
        try engine.setMasterVolumeLevel(0.4)
        XCTAssertEqual(fake.level, 0.7, "not written while held")
        XCTAssertTrue(fake.muted)
        monitor.setOwner(-1)
        XCTAssertFalse(fake.muted)
        XCTAssertEqual(fake.level, 0.4, accuracy: 1e-9)
        XCTAssertEqual(engine.masterVolumeConfiguration.level, 0.4, accuracy: 1e-9)
        engine.stop()
    }

    /// G87: every exit from the hold restarts the volume monitor, also on the way to a recovery that may back off.
    func testReleaseRestartsTheVolumeMonitor() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let (engine, monitor, fake) = try crossoverEngine(owner: otherPID)
        try engine.start()
        let calls = fake.monitorCalls
        monitor.setOwner(-1)
        XCTAssertEqual(engine.lifecycleState, .recoveringOutput)
        XCTAssertGreaterThan(fake.monitorCalls, calls)
        engine.stop()
    }

    /// G88, G91: Stop while still held keeps the watch and the monitor off (the engine's mute is not mirrored, and an
    /// in-app change waits); the release while idle restores at once and the monitor follows the device again.
    func testReleaseAfterStopWhileHeldRestoresAtOnce() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let (engine, monitor, fake) = try crossoverEngine(owner: otherPID)
        try engine.syncMasterVolumeMonitorToSelectedOutput()
        try engine.start()
        let calls = fake.monitorCalls
        engine.stop()
        XCTAssertEqual(engine.lifecycleState, .idle)
        XCTAssertTrue(fake.muted)
        XCTAssertEqual(fake.monitorCalls, calls, "not restarted while the device carries the engine's mute")
        XCTAssertFalse(engine.masterVolumeConfiguration.muted, "the engine's mute is not mirrored")
        XCTAssertNotNil(monitor.exclusiveWatch, "still watched while idle")
        try engine.setMasterVolumeLevel(0.5)
        XCTAssertEqual(fake.level, 0.7, "an in-app change waits for the release")
        monitor.setOwner(-1)
        XCTAssertFalse(fake.muted)
        XCTAssertEqual(fake.level, 0.5, accuracy: 1e-9)
        XCTAssertTrue(engine.recovery.exclusiveHoldRestores.isEmpty)
        XCTAssertNil(monitor.exclusiveWatch)
        XCTAssertGreaterThan(fake.monitorCalls, calls)
        XCTAssertNil(engine.lastErrorDescription)
        XCTAssertEqual(engine.lifecycleState, .idle)
    }

    /// G76: a check scheduled by an earlier hold does nothing after the engine left and re-entered the hold.
    func testLivenessCheckFromAnEarlierHoldIsIgnoredAfterReEntry() throws {
        let (engine, monitor, _) = makeEngine(owner: otherPID)
        try engine.start()
        let first = engine.recovery.exclusiveHoldWatchGeneration
        engine.stop()
        try engine.start()
        XCTAssertEqual(engine.lifecycleState, .outputHeldByAnotherApp)
        XCTAssertNotEqual(engine.recovery.exclusiveHoldWatchGeneration, first)
        monitor.hogOwner = exitedPID
        engine.checkExclusiveHoldLiveness(generation: first)
        XCTAssertEqual(engine.lifecycleState, .outputHeldByAnotherApp)
        engine.stop()
    }

    /// G76, G88: stopped while held, the liveness check restores the device once the holder has exited unseen.
    func testIdleLivenessCheckRestoresAfterTheHolderExits() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let (engine, monitor, fake) = try crossoverEngine(owner: otherPID)
        try engine.start()
        engine.stop()
        XCTAssertTrue(fake.muted)
        let generation = engine.recovery.exclusiveHoldWatchGeneration
        engine.checkExclusiveHoldLiveness(generation: generation)
        XCTAssertTrue(fake.muted, "the holder still lives")
        monitor.hogOwner = exitedPID  // no listener event
        engine.checkExclusiveHoldLiveness(generation: generation)
        XCTAssertFalse(fake.muted)
        XCTAssertNil(monitor.exclusiveWatch)
        XCTAssertNil(engine.lastErrorDescription)
    }

    /// Idle: the selected output's restore ends the watch and the message even while an unplugged device's record
    /// waits for its replug.
    func testIdleReleaseClearsTheMessageWhileAnAbsentDeviceStillWaits() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let (engine, monitor, fake) = try crossoverEngine(owner: otherPID)
        try engine.start()
        engine.stop()
        engine.recovery.setExclusiveHoldRestore(.init(uid: "gone-dac", unmute: true, volume: nil), for: "gone-dac")
        monitor.setOwner(-1)
        XCTAssertFalse(fake.muted)
        XCTAssertNil(monitor.exclusiveWatch)
        XCTAssertNil(engine.lastErrorDescription)
        XCTAssertNotNil(engine.recovery.exclusiveHoldRestores["gone-dac"])
    }

    /// Idle: after Stop while held and a switch to another output, the old device's release still ends the watch.
    func testReleaseOfTheOldOutputAfterASwitchEndsTheWatch() throws {
        DriverPathForTests.engage()  // E36 S13: separate drivers play only on the driver path.
        let (engine, monitor, catalog, fake) = try crossoverEngineWithCatalog(owner: otherPID)
        try engine.start()
        engine.stop()
        catalog.devices = [crossoverDAC, dac]
        _ = try engine.refreshOutputDevices()
        monitor.ownersByDevice[dac.deviceID] = -1
        try engine.selectOutput(uid: dac.uid)
        XCTAssertNotNil(monitor.exclusiveWatch)
        monitor.setOwner(-1)
        XCTAssertFalse(fake.muted)
        XCTAssertTrue(engine.recovery.exclusiveHoldRestores.isEmpty)
        XCTAssertNil(monitor.exclusiveWatch)
        XCTAssertNil(engine.lastErrorDescription)
    }

    /// G89: setters keep the hold message while held.
    func testSettersKeepTheHoldMessage() throws {
        let (engine, _, _) = makeEngine(owner: otherPID)
        try engine.start()
        let message = engine.lastErrorDescription
        XCTAssertNotNil(message)
        engine.setEQEditChannel(.left)
        XCTAssertEqual(engine.lastErrorDescription, message)
        try engine.setMasterVolumeLevel(0.3)
        XCTAssertEqual(engine.lastErrorDescription, message)
        engine.stop()
        engine.setEQEditChannel(.right)
        XCTAssertNil(engine.lastErrorDescription, "idle, a setter clears it as before")
    }

    /// G90: a routing change while held that makes the held DAC a crossover device mutes it and updates the message.
    func testRoutingChangeWhileHeldMutesANewCrossoverDevice() throws {
        let (engine, monitor, _, fake) = makeEngine(owner: otherPID, device: crossoverDAC)
        try engine.start()
        XCTAssertEqual(engine.lifecycleState, .outputHeldByAnotherApp)
        XCTAssertFalse(fake.muted)
        XCTAssertFalse(engine.lastErrorDescription?.contains("tweeter") == true)
        let uid = crossoverDAC.uid
        let ep = { (i: UInt32) in PhysicalOutputEndpoint(deviceUID: uid, channelIndex: i) }
        let routing = SpeakerRoutingTemplate.twoWay.build(
            mains: [.init(lane: 0, name: "Left", endpoints: [ep(0), ep(1)]),
                    .init(lane: 1, name: "Right", endpoints: [ep(2), ep(3)])],
            subs: [], crossoverHz: [2_000])!
        try engine.replaceSpeakerRoutingConfiguration(routing)
        XCTAssertEqual(engine.lifecycleState, .outputHeldByAnotherApp)
        XCTAssertTrue(fake.muted)
        XCTAssertTrue(engine.lastErrorDescription?.contains("has muted Crossover DAC") == true)
        monitor.setOwner(-1)
        XCTAssertFalse(fake.muted)
        engine.stop()
    }

    /// G92: a refused start settles in idle from every start-up state, through `stopping` only where allowed.
    func testStartRefusalSettlesIdleFromStartUpStates() throws {
        let (engine, _, _) = makeEngine(owner: -1)
        try engine.setLifecycle(.requestingPermission)
        XCTAssertFalse(AudioLifecycleStateMachine.canTransition(from: .requestingPermission, to: .stopping))
        engine.settleIdleAfterStartRefusal()
        XCTAssertEqual(engine.lifecycleState, .idle)
        try engine.setLifecycle(.requestingPermission)
        try engine.setLifecycle(.creatingTap)
        engine.settleIdleAfterStartRefusal()
        XCTAssertEqual(engine.lifecycleState, .idle)
    }
}
