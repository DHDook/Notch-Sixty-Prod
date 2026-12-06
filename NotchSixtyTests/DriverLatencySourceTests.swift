import CoreAudio
import XCTest
@testable import NotchSixty

/// E31 S3 (closes E36 G13): the production latency source. The value the coordinator writes to the driver equals the
/// lip-sync total "to the speaker", in frames at the output rate, at the eight rates; with `e31.signal-path` off it writes
/// nothing, as before S3.
@MainActor
final class DriverLatencySourceTests: XCTestCase {
    private typealias U = DriverUnlocksTests

    private func coordinator(_ plug: U.LatencyPlug, source: @escaping () -> DriverLatencyInputs?) -> DriverInputCoordinator {
        let lease = DriverLeaseWriter(access: plug, scheduler: VirtualDeviceDriverTests.ManualScheduler(), sessionToken: 3)
        let driver = DriverStatusModel(discovery: DriverDiscovery(access: plug), lease: lease)
        return DriverInputCoordinator(
            driver: driver, output: U.FakeOutput(), store: U.FakeStore(), latency: DriverLatencyReporter(access: plug),
            latencySource: source)
    }

    private func totals(_ rate: Double, buffer: UInt32, graph: Int, satellite: Double? = nil) -> SignalPathTotals {
        let input = SignalPathInputBuffering.make(
            TransportCaptureBuffering(
                aggregateDeviceID: nil, ringPrimeFrames: VirtualDeviceCaptureSource.primeFrames(maxCallbackFrames: buffer),
                bridgeTargetFrames: buffer, inputRate: rate),
            aggregateReading: nil)
        let device = SignalPathTotals.alignedDeviceSeconds(
            single: 48 / rate, satellites: satellite.map { ["a": 48 / rate, "b": $0] } ?? [:])
        return SignalPathTotals(
            sampleRate: rate, graphFrames: graph, bufferSeconds: Double(buffer) / rate, deviceSeconds: device, input: input)
    }

    func testWrittenValueIsToTheSpeakerAtEveryRate() throws {
        for rate in SignalPathFixtures.rates {
            let plug = U.LatencyPlug()
            var current = totals(rate, buffer: 512, graph: 1_300)
            let c = coordinator(plug, source: LipSyncLatencySource.make(enabled: { true }, totals: { current }))
            c.switchTo(.virtualDriver)
            let expected = try XCTUnwrap(current.toSpeakerSeconds) * rate
            XCTAssertEqual(Double(try XCTUnwrap(plug.latencies.last)), expected, accuracy: 1, "engage at \(rate)")
            // 1,024 prime + 512 queue + 1,300 graph + 512 buffer + 48 device.
            XCTAssertEqual(plug.latencies.last, 3_396, "\(rate)")

            // The poll follows a buffer change and a satellite (the earliest device counts once).
            current = totals(rate, buffer: 1_024, graph: 1_300, satellite: 200 / rate)
            c.reconcile()
            let next = try XCTUnwrap(current.toSpeakerSeconds) * rate
            XCTAssertEqual(Double(try XCTUnwrap(plug.latencies.last)), next, accuracy: 1, "poll at \(rate)")
            XCTAssertEqual(plug.latencies.last, 2_048 + 1_024 + 1_300 + 1_024 + 48, "\(rate)")
            c.switchTo(.processTap)
        }
    }

    func testFlagOffWritesNothing() {
        let plug = U.LatencyPlug()
        let value = totals(48_000, buffer: 512, graph: 10)
        let c = coordinator(plug, source: LipSyncLatencySource.make(enabled: { false }, totals: { value }))
        c.switchTo(.virtualDriver)
        c.reconcile()
        XCTAssertTrue(plug.latencies.isEmpty)
    }

    func testUnknownRateWritesNothing() {
        let plug = U.LatencyPlug()
        let c = coordinator(plug, source: LipSyncLatencySource.make(enabled: { true }, totals: {
            SignalPathTotals(sampleRate: 0, graphFrames: 10, bufferSeconds: nil, deviceSeconds: nil)
        }))
        c.switchTo(.virtualDriver)
        XCTAssertTrue(plug.latencies.isEmpty)
    }
}
