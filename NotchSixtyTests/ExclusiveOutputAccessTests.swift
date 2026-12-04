import CoreAudio
import XCTest
@testable import NotchSixty

/// E23 S8: another app takes the selected output in exclusive (hog) mode. The state machine, the policy, the message and
/// the engine's transitions with a fake device whose exclusive owner the test sets.
@MainActor
final class ExclusiveOutputAccessTests: XCTestCase {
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
        func exclusiveAccessOwner(of deviceID: AudioDeviceID) -> pid_t? { hogOwner }
        func stop() { removeSelectedOutputSampleRateMonitor() }

        func setOwner(_ pid: pid_t) {
            hogOwner = pid
            exclusiveWatch?.onChange()
        }
    }

    private let dac = AudioOutputDevice(
        deviceID: 41, uid: "usb-dac", name: "USB DAC", nominalSampleRate: 96_000,
        availableSampleRateRanges: [], outputChannelCount: 2)
    /// A pid that is not this process (launchd's is never ours).
    private let otherPID: pid_t = 1

    private func makeEngine(owner: pid_t?) -> (AudioIOEngine, FakeMonitor, Catalog) {
        let monitor = FakeMonitor()
        monitor.hogOwner = owner
        let catalog = Catalog([dac])
        let engine = AudioIOEngine(
            deviceCatalog: catalog,
            initialRouteConfiguration: AudioRouteConfiguration(selectedOutputUID: dac.uid),
            eventMonitor: monitor)
        return (engine, monitor, catalog)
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
        XCTAssertEqual(ExclusiveOutputAccess.otherHolderPID(hogOwner: 812, ownPID: 500), 812)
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
        XCTAssertFalse(ExclusiveOutputAccess.isExclusiveAccessRefusal(CoreAudioTransportError.aggregateDeviceNotReady))
    }

    func testMessageNamesHolderAndWarnsOnlyForACrossoverDevice() {
        let plain = ExclusiveOutputAccess.message(holderName: "Player", outputName: "USB DAC", protectedOutput: false)
        XCTAssertTrue(plain.hasPrefix("Player has taken exclusive control of USB DAC"))
        XCTAssertTrue(plain.contains("not processed by Notch Sixty"))
        XCTAssertTrue(plain.contains("resumes when it lets go"))
        XCTAssertFalse(plain.contains("tweeter"))
        let unknown = ExclusiveOutputAccess.message(holderName: nil, outputName: "USB DAC", protectedOutput: true)
        XCTAssertTrue(unknown.hasPrefix("Another app has taken"))
        XCTAssertTrue(unknown.contains("active crossover"))
        XCTAssertTrue(unknown.contains("tweeter"))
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
        monitor.setOwner(otherPID + 1)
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
        XCTAssertFalse(engine.holdIfExclusiveAccessRefused(CoreAudioTransportError.aggregateDeviceNotReady, output: dac))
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
}
