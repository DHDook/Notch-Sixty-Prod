import CoreAudio
import XCTest
@testable import NotchSixty

/// E37 S3: the master rule, the clock doctor's text and rows, and the engine's master override.
final class ClockDoctorTests: XCTestCase {
    private func endpoint(_ uid: String, _ channel: UInt32 = 0) -> PhysicalOutputEndpoint {
        PhysicalOutputEndpoint(deviceUID: uid, channelIndex: channel)
    }

    private func report(
        state: UInt32, uid: String = "sat", running: Bool = true, ppm: Double = 12.3, invalid: UInt64 = 0
    ) -> SatelliteReport {
        SatelliteReport(
            uid: uid, state: running ? .running : .waitingForDevice("gone"), addedLatencySeconds: 0.01,
            followerState: state, ratioPpm: ppm, underruns: 0, overruns: 0, lockCount: 1, hostTimeInvalidBlocks: invalid)
    }

    private func device(_ id: AudioDeviceID, _ uid: String, _ name: String) -> AudioOutputDevice {
        AudioOutputDevice(
            deviceID: id, uid: uid, name: name, nominalSampleRate: 48_000,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)])
    }

    // MARK: Master rule

    func testMasterIsTheDeviceWithTheMostFullRangeOrHighFrequencyDrivers() {
        let profile = OutputDeviceProfileConfiguration(
            enabled: true, programLayout: .stereo,
            speakerAssignments: [
                SemanticSpeakerOutputAssignment(role: .frontLeft, destination: endpoint("mains", 0)),
                SemanticSpeakerOutputAssignment(role: .frontRight, destination: endpoint("mains", 1)),
            ],
            subwooferAssignments: [PhysicalSubwooferOutputAssignment(index: 0, destination: endpoint("sub"))])
        let scores = ClockMasterAdvisor.scores(routing: nil, profile: profile)
        XCTAssertEqual(scores["sub"], 0)
        XCTAssertEqual(ClockMasterAdvisor.recommendedMaster(scores: scores, selectedUID: "sub"), "mains")
        XCTAssertEqual(ClockMasterAdvisor.recommendedMaster(scores: scores, selectedUID: "mains"), "mains")
    }

    func testWaysAreWeightedByRoleAndTiesGoToTheSelectedDevice() {
        XCTAssertGreaterThan(
            ClockMasterAdvisor.weight(of: .tweeter, hasLowPass: false), ClockMasterAdvisor.weight(of: .midrange, hasLowPass: true))
        XCTAssertEqual(ClockMasterAdvisor.weight(of: .woofer, hasLowPass: true), 0)
        XCTAssertEqual(ClockMasterAdvisor.weight(of: .subwoofer, hasLowPass: true), 0)
        XCTAssertEqual(ClockMasterAdvisor.recommendedMaster(scores: ["b": 4, "a": 4], selectedUID: "b"), "b")
        XCTAssertEqual(ClockMasterAdvisor.recommendedMaster(scores: ["b": 4, "a": 4], selectedUID: nil), "a")
        XCTAssertNil(ClockMasterAdvisor.recommendedMaster(scores: ["a": 4], selectedUID: "a"))
    }

    // MARK: Text

    func testStatusNamesSharedClockLockWindowAndWaiting() {
        XCTAssertEqual(
            ClockDoctorText.status(report: report(state: N60_CLOCK_STATE_BYPASS), masterName: "Main DAC", lockedForSeconds: 5),
            "Locked to Main DAC: no resampling")
        XCTAssertTrue(
            ClockDoctorText.status(report: report(state: N60_CLOCK_STATE_UNLOCKED), masterName: "M", lockedForSeconds: nil)
                .contains("silent until locked"))
        XCTAssertTrue(
            ClockDoctorText.status(report: report(state: N60_CLOCK_STATE_LOCKING), masterName: "M", lockedForSeconds: nil)
                .contains("silent until locked"))
        let locked = ClockDoctorText.status(report: report(state: N60_CLOCK_STATE_LOCKED), masterName: "M", lockedForSeconds: 42)
        XCTAssertTrue(locked.contains("+12.3 ppm") && locked.contains("locked for 42 s"), locked)
        XCTAssertTrue(
            ClockDoctorText.status(report: report(state: 0, running: false), masterName: "M", lockedForSeconds: nil)
                .hasPrefix("Waiting for the device"))
    }

    func testHostTimeNoteShowsOnlyWhenBlocksWereInvalidAndWarnsWhileUnlocked() {
        XCTAssertNil(ClockDoctorText.hostTimeNote(report: report(state: N60_CLOCK_STATE_UNLOCKED, invalid: 0)))
        let unlocked = ClockDoctorText.hostTimeNote(report: report(state: N60_CLOCK_STATE_UNLOCKED, invalid: 7))
        XCTAssertTrue(unlocked?.contains("7 blocks") == true && unlocked?.contains("never locks") == true)
        let locked = ClockDoctorText.hostTimeNote(report: report(state: N60_CLOCK_STATE_LOCKED, invalid: 7))
        XCTAssertTrue(locked?.contains("7 blocks") == true && locked?.contains("never locks") == false)
    }

    // MARK: Clock sources

    func testAdviceIsReadOnlyAndFollowsWhatTheDeviceOffers() {
        let internalOnly = DeviceClockSources(current: "Internal", available: ["Internal"])
        XCTAssertTrue(ClockDoctorAdvice.advice(deviceName: "B", masterName: "A", sources: internalOnly).contains("resampling"))
        XCTAssertTrue(ClockDoctorAdvice.advice(deviceName: "B", masterName: "A", sources: nil).contains("cannot follow"))
        let capable = DeviceClockSources(current: "Internal", available: ["Internal", "Word Clock", "ADAT"])
        let steps = ClockDoctorAdvice.advice(deviceName: "B", masterName: "A", sources: capable)
        XCTAssertTrue(steps.contains("Word Clock") && steps.contains("does not change the setting"), steps)
        let following = DeviceClockSources(current: "Word Clock", available: ["Internal", "Word Clock"])
        XCTAssertTrue(ClockDoctorAdvice.advice(deviceName: "B", masterName: "A", sources: following).contains("follows an external clock"))
    }

    // MARK: Rows

    private struct FakeSources: DeviceClockSourceReading {
        var result: DeviceClockSources?
        func clockSources(of deviceID: AudioDeviceID) -> DeviceClockSources? { result }
    }

    func testRowsShowTheMasterTheLockTimeAndHideAdviceInBypass() {
        let model = ClockDoctorModel(sources: FakeSources(result: DeviceClockSources(current: "Internal", available: ["Internal", "ADAT"])))
        let devices = [device(1, "main", "Main DAC"), device(2, "sat", "Sub DAC")]
        let start = Date(timeIntervalSince1970: 1_000)
        func update(_ state: UInt32, at offset: Double) {
            model.update(
                reports: [report(state: state)], devices: devices, masterUID: "main", recommended: "main",
                now: start.addingTimeInterval(offset))
        }
        update(N60_CLOCK_STATE_LOCKED, at: 0)
        XCTAssertEqual(model.rows.map(\.name), ["Main DAC", "Sub DAC"])
        XCTAssertTrue(model.rows[0].isMaster)
        XCTAssertTrue(model.rows[1].notes.contains { $0.contains("ADAT") })
        update(N60_CLOCK_STATE_LOCKED, at: 30)
        XCTAssertTrue(model.rows[1].status.contains("locked for 30 s"), model.rows[1].status)
        update(N60_CLOCK_STATE_BYPASS, at: 40)
        XCTAssertEqual(model.rows[1].status, "Locked to Main DAC: no resampling")
        XCTAssertTrue(model.rows[1].notes.isEmpty)
        // Losing lock resets the lock time.
        update(N60_CLOCK_STATE_UNLOCKED, at: 50)
        update(N60_CLOCK_STATE_LOCKED, at: 60)
        XCTAssertTrue(model.rows[1].status.contains("locked for 0 s"), model.rows[1].status)
    }

    // MARK: Engine

    @MainActor
    func testEngineReportsNothingWithoutASatelliteSessionAndHasNoRecommendationForOneDevice() {
        let engine = AudioIOEngine()
        XCTAssertTrue(engine.clockDoctorReports().isEmpty)
        XCTAssertNil(engine.recommendedClockMasterUID())
    }
}
