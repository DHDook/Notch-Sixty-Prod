import XCTest
@testable import NotchSixty

/// E39 S6a: the output group start offset check. The fit is in libn60core (`core/tests/test_clock_group_offset.cpp`); these
/// tests pin the control logic: the estimate feeds the latency map, the first start stores a baseline, 0.1 ms warns, 1 ms
/// stops with "Re-measure offset", the old profile JSON still decodes, and the page shows the estimate.
@MainActor
final class OutputGroupOffsetTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    private func member(_ uid: String = "sat", rate: Double = 48_000, estimate: Double?, expected: Double = 0.010,
                        status: SatelliteOffsetEstimate.Status = .ok) -> OutputGroupOffsetPolicy.Member {
        OutputGroupOffsetPolicy.Member(
            uid: uid, name: "Satellite", rate: rate,
            estimate: estimate.map { SatelliteOffsetEstimate(uid: uid, status: status, offsetSeconds: $0, residualRmsSeconds: 1e-5) },
            latencySeconds: expected, leaderLatencySeconds: 0, addedLatencySeconds: 0)
    }

    private func table(baseline: Double, rate: Double = 48_000, measured: Bool = true) -> DeviceOffsetTable {
        var table = DeviceOffsetTable()
        table.storeStartBaseline(StartOffsetBaseline(
            leaderUID: "main", leaderRate: rate, memberUID: "sat", memberRate: rate, seconds: baseline, measured: measured,
            storedAt: Date(timeIntervalSince1970: 0)))
        return table
    }

    func testTheEstimateReplacesTheNominalLatencyOfTheEarlyDeviceOnly() {
        let master = DeviceLatencyCompensation.Device(uid: "main", rate: 48_000, halLatencySeconds: 0.004, addedLatencySeconds: 0)
        let nominal = DeviceLatencyCompensation.Device(uid: "sat", rate: 48_000, halLatencySeconds: 0.002, addedLatencySeconds: 0.020)
        var estimated = nominal
        estimated.estimatedOffsetSeconds = 0.0185
        let before = DeviceLatencyCompensation.entries(master: master, satellites: [nominal], table: nil)
        let after = DeviceLatencyCompensation.entries(master: master, satellites: [estimated], table: nil)
        XCTAssertEqual(before["main"], after["main"], "the leader's entry never moves")
        XCTAssertEqual(before["sat"]?.seconds ?? 0, 0.022, accuracy: 1e-12)
        XCTAssertEqual(after["sat"]?.seconds ?? 0, 0.004 + 0.0185, accuracy: 1e-12)
        XCTAssertEqual(DeviceLatencyCompensation.entries(master: master, satellites: [nominal], table: nil), before, "no estimate, same map")
    }

    func testTheStoredLoopbackResidualStillRidesOnTopOfTheEstimate() {
        let master = DeviceLatencyCompensation.Device(uid: "main", rate: 48_000, halLatencySeconds: 0.004, addedLatencySeconds: 0)
        var sat = DeviceLatencyCompensation.Device(uid: "sat", rate: 48_000, halLatencySeconds: 0.002, addedLatencySeconds: 0.020)
        sat.estimatedOffsetSeconds = 0.0185
        var offsets = DeviceOffsetTable()
        offsets.store(DeviceOffsetRecord(
            masterUID: "main", masterRate: 48_000, satelliteUID: "sat", satelliteRate: 48_000, residualSeconds: 0.0004,
            spreadMasterFrames: 0, measuredAt: Date()))
        let entry = DeviceLatencyCompensation.entries(master: master, satellites: [sat], table: offsets)["sat"]
        XCTAssertEqual(entry?.seconds ?? 0, 0.004 + 0.0185 + 0.0004, accuracy: 1e-12)
        XCTAssertEqual(entry?.measured, true)
    }

    func testFirstStartStoresAnUnmeasuredBaselineAndDoesNotWarn() {
        for rate in Self.rates {
            let result = OutputGroupOffsetPolicy.evaluate(
                leaderUID: "main", leaderRate: rate, members: [member(rate: rate, estimate: 0.0123, expected: 0.010)], table: nil)
            XCTAssertNil(result.warning, "\(rate)")
            XCTAssertNil(result.stopMessage, "\(rate)")
            XCTAssertEqual(result.statuses.first?.state, .baselineStored)
            XCTAssertEqual(result.newBaselines.count, 1)
            XCTAssertEqual(result.newBaselines.first?.seconds ?? 0, 0.0023, accuracy: 1e-12)
            XCTAssertEqual(result.newBaselines.first?.measured, false)
            XCTAssertEqual(result.newBaselines.first?.leaderRate, rate)
        }
    }

    func testTheWarnAndStopLimits() {
        let stored = table(baseline: 0.002)
        func run(moved: Double) -> OutputGroupOffsetPolicy.Evaluation {
            OutputGroupOffsetPolicy.evaluate(
                leaderUID: "main", leaderRate: 48_000, members: [member(estimate: 0.010 + 0.002 + moved)], table: stored)
        }
        XCTAssertEqual(run(moved: 0.00005).statuses.first?.state, .ok)
        XCTAssertNil(run(moved: 0.00005).warning)
        let warn = run(moved: 0.00015)
        XCTAssertEqual(warn.statuses.first?.state, .warn)
        XCTAssertNotNil(warn.warning)
        XCTAssertNil(warn.stopMessage)
        XCTAssertTrue(warn.newBaselines.isEmpty, "a warned member keeps its stored baseline")
        let stop = run(moved: -0.0015)
        XCTAssertEqual(stop.statuses.first?.state, .stop)
        XCTAssertTrue(stop.stopMessage?.contains("Re-measure offset") == true)
        XCTAssertTrue(stop.stopMessage?.contains("Satellite") == true, "names the member")
    }

    func testAnUnusableEstimateWarnsAndPlaysWithTheReportedExpectation() {
        for status in [SatelliteOffsetEstimate.Status.insufficient, .unstable] {
            let result = OutputGroupOffsetPolicy.evaluate(
                leaderUID: "main", leaderRate: 48_000, members: [member(estimate: 0, status: status)], table: table(baseline: 0))
            XCTAssertNil(result.stopMessage)
            XCTAssertNotNil(result.warning)
            XCTAssertTrue(result.newBaselines.isEmpty)
            if case .unchecked = result.statuses.first?.state {} else { XCTFail("\(status)") }
        }
    }

    func testABaselineIsPerPairAndRate() {
        let stored = table(baseline: 0.002, rate: 96_000)
        XCTAssertNil(stored.startBaseline(leaderUID: "main", leaderRate: 48_000, memberUID: "sat", memberRate: 48_000))
        XCTAssertNotNil(stored.startBaseline(leaderUID: "main", leaderRate: 96_000, memberUID: "sat", memberRate: 96_000))
        var again = stored
        again.storeStartBaseline(StartOffsetBaseline(
            leaderUID: "main", leaderRate: 96_000, memberUID: "sat", memberRate: 96_000, seconds: 0.005, measured: true, storedAt: Date()))
        XCTAssertEqual(again.startBaselines?.count, 1, "the same pair and rates are replaced")
    }

    func testAProfileStoredBeforeE39StillDecodesAndEncodesUnchanged() throws {
        let old = DeviceOffsetTable()
        XCTAssertNil(old.startBaselines)
        let data = try JSONEncoder().encode(old)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("startBaselines"))
        XCTAssertEqual(try JSONDecoder().decode(DeviceOffsetTable.self, from: data), old)
        var withBaseline = old
        withBaseline.storeStartBaseline(StartOffsetBaseline(
            leaderUID: "a", leaderRate: 48_000, memberUID: "b", memberRate: 48_000, seconds: 0.001, measured: false,
            storedAt: Date(timeIntervalSince1970: 5)))
        XCTAssertEqual(try JSONDecoder().decode(DeviceOffsetTable.self, from: JSONEncoder().encode(withBaseline)), withBaseline)
    }

    func testTheDelayCellShowsTheEstimate() {
        let status = OutputGroupOffsetStatus(uid: "sat", state: .ok, estimateSeconds: 0.0123, unexplainedSeconds: 0, movedSeconds: 0)
        XCTAssertEqual(status.delayText, "12.30 ms")
        XCTAssertEqual(OutputGroupOffsetStatus(uid: "sat", state: .measuring).delayText, "measuring")
        XCTAssertTrue(
            OutputGroupOffsetStatus(uid: "sat", state: .stop, estimateSeconds: 0.01, unexplainedSeconds: 0, movedSeconds: 0.002)
                .delayText.contains("re-measure"))
    }
}
