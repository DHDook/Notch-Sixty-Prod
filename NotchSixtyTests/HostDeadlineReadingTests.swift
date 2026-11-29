import XCTest
@testable import NotchSixty

/// E21 S12 part 2 (G35): the core host's deadline counters reach Swift diagnostics.
final class HostDeadlineReadingTests: XCTestCase {
    func testReadingCopiesHostStats() {
        var stats = n60_host_stats()
        stats.blocks = 10
        stats.graphFaults = 1
        stats.deadlineBlocks = 9
        stats.deadlineOverruns = 2
        stats.worstLoad = 0.75
        let reading = HostDeadlineReading(stats)
        XCTAssertEqual(reading.blocks, 10)
        XCTAssertEqual(reading.faults, 1)
        XCTAssertEqual(reading.deadlineBlocks, 9)
        XCTAssertEqual(reading.deadlineOverruns, 2)
        XCTAssertEqual(reading.worstLoad, 0.75)
        XCTAssertEqual(reading.summary, "2 overruns in 9 blocks, worst load 75 %")
    }

    func testEmptyReadingSaysNoData() {
        XCTAssertEqual(HostDeadlineReading().summary, "no deadline data")
    }

    /// A real core host fed one on-time and one late block reports them through the Swift reading.
    func testReadingFromLiveHostCounters() {
        var host = n60_host()
        XCTAssertEqual(n60_host_init(&host, 48_000, 48), N60_STATUS_OK)
        n60_host_account_deadline(&host, 48, 500_000)
        n60_host_account_deadline(&host, 48, 1_500_000)
        var stats = n60_host_stats()
        n60_host_read_stats(&host, &stats)
        let reading = HostDeadlineReading(stats)
        XCTAssertEqual(reading.deadlineBlocks, 2)
        XCTAssertEqual(reading.deadlineOverruns, 1)
        XCTAssertGreaterThan(reading.worstLoad, 1.0)
    }
}
