import SwiftUI
import XCTest
@testable import NotchSixty

/// E39 S8: one health light per device of the output group, and the live drift and delay columns (G8, G18). The words are
/// built from fixed readings; the engine's own list is checked with the group harnesses.
@MainActor
final class E39GroupHealthTests: XCTestCase {
    private func report(
        _ uid: String, _ state: SatelliteReport.State = .running, follower: UInt32 = N60_CLOCK_STATE_LOCKED, ppm: Double = 3.2
    ) -> SatelliteReport {
        SatelliteReport(
            uid: uid, state: state, addedLatencySeconds: 0.01, followerState: follower, ratioPpm: ppm, underruns: 0,
            overruns: 0, lockCount: 1)
    }

    private func reading(
        _ lifecycle: AudioLifecycleState = .running, edit: (inout OutputGroupHealthReading) -> Void = { _ in }
    ) -> [OutputGroupDeviceHealth] {
        let group = OutputGroup(
            members: ["sat", "main"].map { OutputGroupMember(deviceUID: $0, detectedChannelCount: 2, channelsInUse: 2) },
            leaderUID: "main")
        var reading = OutputGroupHealthReading(
            group: group, lifecycle: lifecycle, names: ["main": "Main DAC", "sat": "Sub DAC"], present: ["main", "sat"],
            reports: [report("sat")])
        edit(&reading)
        return reading.devices
    }

    private func offset(_ state: OutputGroupOffsetStatus.State, moved: Double? = 0.0002) -> [String: OutputGroupOffsetStatus] {
        ["sat": OutputGroupOffsetStatus(uid: "sat", state: state, estimateSeconds: 0.012, movedSeconds: moved)]
    }

    func testARunningGroupListsTheLeaderFirstWithItsColumns() {
        let devices = reading { $0.offsets = self.offset(.ok, moved: 0) }
        XCTAssertEqual(devices.map(\.uid), ["main", "sat"])
        XCTAssertEqual(devices.map(\.state), [.running, .running])
        XCTAssertEqual(devices[0].driftText, "clock leader")
        XCTAssertEqual(devices[0].delayText, "reference")
        XCTAssertEqual(devices[1].driftText, "+3.2 ppm")
        XCTAssertEqual(devices[1].delayText, offset(.ok, moved: 0)["sat"]?.delayText)
        XCTAssertEqual(devices[1].accessibilityText, "Sub DAC: Running. Follows the leader's clock.")
    }

    func testEveryStateHasItsOwnWordsSoColorIsNeverTheOnlySignal() {
        func sat(_ edit: (inout OutputGroupHealthReading) -> Void) -> OutputGroupDeviceHealth { reading(edit: edit)[1] }
        XCTAssertEqual(sat { $0.present = ["main"] }.state, .waiting)
        XCTAssertEqual(sat { $0.reports = [self.report("sat", .waitingForDevice("it is gone"))] }.state, .waiting)
        XCTAssertEqual(sat { $0.reports = [self.report("sat", follower: N60_CLOCK_STATE_LOCKING)] }.state, .starting)
        XCTAssertEqual(sat { $0.reports = [self.report("sat", ppm: 450)] }.state, .drift)
        XCTAssertEqual(sat { $0.meterPPM = ["sat": -900] }.state, .drift)
        XCTAssertEqual(sat { $0.offsets = self.offset(.warn) }.state, .offsetWarning)
        XCTAssertEqual(sat { $0.offsets = self.offset(.unchecked("too few stamps"), moved: nil) }.state, .offsetWarning)
        XCTAssertEqual(sat { $0.offsets = self.offset(.stop) }.state, .offsetStop)
        let shared = sat { $0.reports = [self.report("sat", follower: N60_CLOCK_STATE_BYPASS, ppm: 0)] }
        XCTAssertEqual(shared.driftText, "shared clock")
        XCTAssertEqual(shared.state, .running)

        let states: [OutputGroupDeviceHealth.State] = [
            .stopped, .starting, .running, .waiting, .drift, .offsetWarning, .offsetStop,
        ]
        XCTAssertEqual(Set(states.map(\.title)).count, states.count)
    }

    func testAStoppedGroupKeepsTheOffsetStopAndADisconnectedDeviceWaits() {
        XCTAssertEqual(reading(.idle).map(\.state), [.stopped, .stopped])
        let stopped = reading(.idle) { $0.stoppedOffsets = self.offset(.stop, moved: 0.0025) }
        XCTAssertEqual(stopped.map(\.state), [.stopped, .offsetStop])
        XCTAssertTrue(stopped[1].detail.contains("Re-measure offset"))
        XCTAssertNotEqual(stopped[1].delayText, "not running")
        XCTAssertEqual(reading(.waitingForInputDevice).map(\.state), [.waiting, .waiting])
        XCTAssertEqual(reading(.starting).map(\.state), [.starting, .starting])
        XCTAssertEqual(reading(.waitingForInputDevice) { $0.present = ["main"] }[1].driftText, "waiting")
    }

    func testWithoutClockSyncNothingClaimsToBeMeasured() {
        let devices = reading {
            $0.reports = []
            $0.clockSync = false
        }
        XCTAssertEqual(devices[1].state, .running)
        XCTAssertEqual(devices[1].driftText, "not measured (clock sync off)")
        XCTAssertEqual(devices[1].delayText, "not checked (clock sync off)")
    }

    // MARK: Pages

    /// G8 and G18: the columns follow the engine without a reload.
    func testTheDevicesPartShowsLiveColumnsWithoutAReload() {
        let group = OutputGroup(
            members: ["main", "sat"].map { OutputGroupMember(deviceUID: $0, detectedChannelCount: 2, channelsInUse: 2) },
            leaderUID: "main")
        let document = OutputSetupDocument(group: group, arrangement: nil, routing: nil, groupSource: .selectedOutput)
        let model = OutputRoutingPageModel(load: { document }, store: { _ in })
        model.reload(devices: [])
        XCTAssertEqual(model.deviceRows.map(\.driftText), ["not running", "not running"])
        model.setHealth(reading())
        XCTAssertEqual(model.deviceRows.map(\.driftText), ["clock leader", "+3.2 ppm"])
        XCTAssertEqual(model.deviceRows.map(\.delayText), ["reference", "measuring"])
        model.setHealth([])
        XCTAssertEqual(model.deviceRows.map(\.driftText), ["not running", "not running"])
    }

    func testTheSignalPathPageReadsTheDeviceLights() async {
        let source = FakeSignalPathSource(SignalPathFixtures.snapshot(SignalPathFixtures.stereo(48_000)))
        let model = SignalPathPageModel(source: source)
        source.health = reading()
        await model.pollOnce()
        XCTAssertEqual(model.deviceHealth, source.health)
    }

    func testTheCardFitsBothScreenSizesWithLongNames() {
        var devices = reading { $0.offsets = self.offset(.warn) }
        for index in devices.indices { devices[index].name = "An interface with a rather long device name indeed" }
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            let page = HostedPage(OutputGroupHealthCard { devices }, size: size)
            var frames: [CGRect] = []
            func walk(_ view: NSView) {
                let frame = view.convert(view.bounds, to: page.hosting)
                if frame.width > 0, frame.height > 0 { frames.append(frame) }
                view.subviews.forEach(walk)
            }
            walk(page.hosting)
            XCTAssertLessThanOrEqual(frames.map(\.maxX).max() ?? 0, size.width + 0.5)
            XCTAssertGreaterThanOrEqual(frames.map(\.minX).min() ?? 0, -0.5)
            XCTAssertLessThanOrEqual(page.hosting.fittingSize.width, size.width)
        }
    }
}
