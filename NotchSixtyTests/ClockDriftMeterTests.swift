import AppKit
import SwiftUI
import XCTest
@testable import NotchSixty

/// E8 `e8/drift-meter`: the measure-only drift meter, with a fake clock source (no Core Audio, no hardware).
@MainActor
final class ClockDriftMeterTests: XCTestCase {
    private final class FakeSource: DeviceClockSource {
        var readings: [String: DeviceClockReading] = [:]
        func reading(for device: ClockDriftDevice) -> DeviceClockReading { readings[device.uid] ?? .unavailable }
    }

    private let ref = ClockDriftDevice(uid: "ref", deviceID: 1, name: "Reference DAC")
    private let sat = ClockDriftDevice(uid: "sat", deviceID: 2, name: "Satellite DAC")

    /// A scalar for a device that runs `ppm` fast against a reference scalar of 1.
    private func scalar(ppm: Double) -> Double { 1 / (1 + ppm / 1e6) }

    private func meter(_ source: FakeSource) -> ClockDriftMeter {
        let m = ClockDriftMeter(source: source)
        m.configure(devices: [ref, sat], referenceUID: "ref")
        return m
    }

    private func satelliteState(_ m: ClockDriftMeter) -> ClockDriftRow.State? { m.rows.first { $0.uid == "sat" }?.state }

    func testFlagIsRegisteredDarkAndNotGraduated() {
        XCTAssertTrue(FeatureFlag.all.contains(.driftMeter))
        XCTAssertFalse(FeatureFlag.driftMeter.graduated)
        XCTAssertFalse(FeatureFlag.driftMeter.resolvedDefault)
    }

    func testSteadyClocksReadZeroPPMAndGreen() {
        let source = FakeSource()
        source.readings = ["ref": .rateScalar(1), "sat": .rateScalar(1)]
        let m = meter(source)
        for _ in 0..<5 { m.poll() }
        XCTAssertEqual(m.rows.first { $0.uid == "ref" }?.state, .reference)
        guard case .measured(let ppm, let band) = satelliteState(m) else { return XCTFail("expected a measured row") }
        XCTAssertEqual(ppm, 0, accuracy: 1e-9)
        XCTAssertEqual(band, .green)
    }

    func testDriftIsReportedWithSignAndBand() {
        for (ppm, band) in [(30.0, ClockDriftBand.green), (-80, .amber), (120, .amber), (350, .red), (-350, .red)] {
            let source = FakeSource()
            source.readings = ["ref": .rateScalar(1), "sat": .rateScalar(scalar(ppm: ppm))]
            let m = meter(source)
            for _ in 0..<ClockDriftMeter.settleReadings { m.poll() }
            guard case .measured(let measured, let got) = satelliteState(m) else { return XCTFail("expected a measured row at \(ppm)") }
            XCTAssertEqual(measured, ppm, accuracy: 0.01, "\(ppm)")
            XCTAssertEqual(got, band, "\(ppm)")
        }
    }

    func testReferenceScalarIsDividedOut() {
        // Both clocks are 40 ppm off the host in the same direction: no drift between them.
        let source = FakeSource()
        source.readings = ["ref": .rateScalar(scalar(ppm: 40)), "sat": .rateScalar(scalar(ppm: 40))]
        let m = meter(source)
        for _ in 0..<4 { m.poll() }
        guard case .measured(let ppm, _) = satelliteState(m) else { return XCTFail("expected a measured row") }
        XCTAssertEqual(ppm, 0, accuracy: 1e-6)
    }

    func testFirstReadingsSettleBeforeAValueShows() {
        let source = FakeSource()
        source.readings = ["ref": .rateScalar(1), "sat": .rateScalar(scalar(ppm: 20))]
        let m = meter(source)
        m.poll()
        XCTAssertEqual(satelliteState(m), .settling)
        m.poll()
        XCTAssertEqual(satelliteState(m), .settling)
        m.poll()
        if case .measured = satelliteState(m) {} else { XCTFail("shows a value after \(ClockDriftMeter.settleReadings) readings") }
    }

    func testSmoothingFollowsAStepGradually() {
        let source = FakeSource()
        source.readings = ["ref": .rateScalar(1), "sat": .rateScalar(1)]
        let m = meter(source)
        for _ in 0..<5 { m.poll() }
        source.readings["sat"] = .rateScalar(scalar(ppm: 100))
        m.poll()
        guard case .measured(let first, _) = satelliteState(m) else { return XCTFail("measured") }
        XCTAssertEqual(first, 100 * ClockDriftMeter.smoothing, accuracy: 0.01, "one reading moves a tenth of the way")
        for _ in 0..<60 { m.poll() }
        guard case .measured(let later, _) = satelliteState(m) else { return XCTFail("measured") }
        XCTAssertEqual(later, 100, accuracy: 0.5, "it converges")
    }

    func testOneNoisyReadingBarelyMovesTheAverage() {
        let source = FakeSource()
        source.readings = ["ref": .rateScalar(1), "sat": .rateScalar(scalar(ppm: 10))]
        let m = meter(source)
        for _ in 0..<30 { m.poll() }
        source.readings["sat"] = .rateScalar(scalar(ppm: 510))
        m.poll()
        guard case .measured(let ppm, let band) = satelliteState(m) else { return XCTFail("measured") }
        XCTAssertLessThan(ppm, 70)
        XCTAssertNotEqual(band, .red)
    }

    func testDeviceVanishingAndReturningRestartsTheAverage() {
        let source = FakeSource()
        source.readings = ["ref": .rateScalar(1), "sat": .rateScalar(scalar(ppm: 60))]
        let m = meter(source)
        for _ in 0..<5 { m.poll() }
        source.readings["sat"] = .unavailable
        m.poll()
        XCTAssertEqual(satelliteState(m), .unavailable)
        source.readings["sat"] = .notRunning
        m.poll()
        XCTAssertEqual(satelliteState(m), .notRunning)
        source.readings["sat"] = .rateScalar(scalar(ppm: 60))
        m.poll()
        XCTAssertEqual(satelliteState(m), .settling, "history is dropped while the device was gone")
    }

    func testDeviceRemovedFromTheListDisappearsFromTheRows() {
        let source = FakeSource()
        source.readings = ["ref": .rateScalar(1), "sat": .rateScalar(1)]
        let m = meter(source)
        m.poll()
        XCTAssertEqual(m.rows.count, 2)
        m.configure(devices: [ref], referenceUID: "ref")
        m.poll()
        XCTAssertTrue(m.rows.isEmpty, "one device has nothing to compare with")
    }

    func testReferenceWithoutAReadingSaysSo() {
        let source = FakeSource()
        source.readings = ["ref": .notRunning, "sat": .rateScalar(1)]
        let m = meter(source)
        m.poll()
        XCTAssertEqual(satelliteState(m), .noReference)
    }

    func testPollingLoopRunsAndStops() async throws {
        let source = FakeSource()
        source.readings = ["ref": .rateScalar(1), "sat": .rateScalar(1)]
        let m = meter(source)
        m.start(interval: .milliseconds(10))
        try await Task.sleep(for: .milliseconds(200))
        m.stop()
        guard case .measured = satelliteState(m) else { return XCTFail("the loop settled a reading") }
    }

    func testBandEdges() {
        XCTAssertEqual(ClockDriftBand.band(forPPM: 49.9), .green)
        XCTAssertEqual(ClockDriftBand.band(forPPM: -50), .amber)
        XCTAssertEqual(ClockDriftBand.band(forPPM: 199.9), .amber)
        XCTAssertEqual(ClockDriftBand.band(forPPM: 200), .red)
    }

    func testTargetsPutTheReferenceFirstAndSkipMissingDevices() {
        func dev(_ uid: String, _ id: UInt32) -> AudioOutputDevice {
            AudioOutputDevice(deviceID: id, uid: uid, name: uid, nominalSampleRate: 48_000,
                              availableSampleRateRanges: [AudioSampleRateRange(minimum: 48_000, maximum: 48_000)])
        }
        let out = ClockDriftTargets.resolve(
            outputDevices: [dev("a", 1), dev("b", 2), dev("c", 3)], usedUIDs: ["b", "gone", "c", "b"],
            referenceUID: "c", selectedUID: "a")
        XCTAssertEqual(out.devices.map(\.uid), ["c", "a", "b"])
        XCTAssertEqual(out.referenceUID, "c")
        let missing = ClockDriftTargets.resolve(outputDevices: [dev("a", 1), dev("b", 2)], usedUIDs: ["b"], referenceUID: "gone", selectedUID: "a")
        XCTAssertEqual(missing.referenceUID, "a")
    }

    func testRowTextNeverClaimsALock() {
        XCTAssertTrue(ClockDriftMeter.honestyNote.contains("raw clock offset"))
        XCTAssertTrue(ClockDriftMeter.honestyNote.contains("not what is left after drift compensation"))
        XCTAssertEqual(ClockDriftRowText.value(.measured(ppm: 12.34, band: .green)), "+12.3 ppm, Close")
    }

    func testCoreAudioSourceReturnsAnHonestAnswerForAnUnknownDevice() {
        let reading = CoreAudioDeviceClockSource().reading(for: ClockDriftDevice(uid: "none", deviceID: 0xFFFF_FFF0, name: "none"))
        XCTAssertNotEqual(reading, .rateScalar(1), "a device that does not exist is never reported as a steady clock")
    }

    func testCardIsEmptyWithTheFlagOff() throws {
        let flags = FeatureFlags()
        flags.setEnabled(false, for: .driftMeter)
        defer { flags.resetOverrides() }
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: []))
        let source = FakeSource()
        source.readings = ["a": .rateScalar(1), "b": .rateScalar(1)]
        let targets = [ClockDriftDevice(uid: "a", deviceID: 1, name: "a"), ClockDriftDevice(uid: "b", deviceID: 2, name: "b")]
        let page = HostedPage(ProductionClockDriftCard(engine: engine, source: source, targetsOverride: { (targets, "a") }),
                              size: CGSize(width: 900, height: 600))
        page.settle(0.4)
        XCTAssertLessThan(page.hosting.fittingSize.height, 5)
    }

    // MARK: Screen fit (AGENTS.md section 13)

    func testCardFitsBothScreenSizes() throws {
        let flags = FeatureFlags()
        flags.setEnabled(true, for: .driftMeter)
        defer { flags.resetOverrides() }
        func dev(_ uid: String, _ id: UInt32) -> AudioOutputDevice {
            AudioOutputDevice(deviceID: id, uid: uid, name: "A rather long DAC name for \(uid)", nominalSampleRate: 48_000,
                              availableSampleRateRanges: [AudioSampleRateRange(minimum: 48_000, maximum: 48_000)])
        }
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: [dev("a", 1), dev("b", 2)]))
        _ = try engine.refreshOutputDevices()
        let source = FakeSource()
        source.readings = ["a": .rateScalar(1), "b": .rateScalar(scalar(ppm: 80))]
        let targets = [ClockDriftDevice(uid: "a", deviceID: 1, name: "A rather long DAC name for a"),
                       ClockDriftDevice(uid: "b", deviceID: 2, name: "A rather long DAC name for b")]
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            let width = size.width - 280
            let page = HostedPage(
                ProductionClockDriftCard(engine: engine, source: source, targetsOverride: { (targets, "a") }).frame(width: width),
                size: CGSize(width: width, height: 1_000))
            page.settle(0.4)
            XCTAssertGreaterThan(page.hosting.fittingSize.height, 40, "the card shows its rows at \(size.width)")
            XCTAssertLessThanOrEqual(page.hosting.fittingSize.width, width + 0.5, "the card is wider than the page at \(size.width)")
        }
    }
}
