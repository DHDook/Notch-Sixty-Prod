import CoreAudio
import XCTest
@testable import NotchSixty

/// E37 S4b: the "Measure offset" sheet's model and refusals, the stale triggers, the automatic re-check rule, the card's
/// offset lines, the satellite controller's restart events, the stored-profile round trip and the sheet's screen fit.
@MainActor
final class ClockOffsetGuidanceTests: XCTestCase {
    private func report(
        uid: String = "sat", generation: UInt64 = 0, event: OffsetStaleEvent? = nil, state: UInt32 = N60_CLOCK_STATE_LOCKED,
        running: Bool = true
    ) -> SatelliteReport {
        SatelliteReport(
            uid: uid, state: running ? .running : .waitingForDevice("gone"), addedLatencySeconds: 0.01, followerState: state,
            ratioPpm: 1, underruns: 0, overruns: 0, lockCount: 1, staleGeneration: generation, staleEvent: event)
    }

    private func record(at date: Date = Date(timeIntervalSince1970: 1_000), residual: Double = 0.001) -> DeviceOffsetRecord {
        DeviceOffsetRecord(
            masterUID: "main", masterRate: 48_000, satelliteUID: "sat", satelliteRate: 48_000, residualSeconds: residual,
            spreadMasterFrames: 0.05, measuredAt: date)
    }

    private func setup(spare: Bool = true, input: String = "iface") -> DeviceOffsetLoopbackSetup {
        DeviceOffsetLoopbackSetup(
            inputDeviceUID: input, inputChannelA: 0, inputChannelB: 1,
            outputs: [.init(deviceUID: "main", channel: 6, isSpare: spare), .init(deviceUID: "sat", channel: 2, isSpare: spare)])
    }

    private func input(_ uid: String = "iface", channels: Int? = 2) -> AudioInputDevice {
        AudioInputDevice(
            deviceID: 7, uid: uid, name: "Interface", nominalSampleRate: 48_000,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], inputChannelCount: channels)
    }

    private func model(
        choices: [String: ClockOffsetCableChoices]? = nil, stored: DeviceOffsetLoopbackSetup? = nil,
        perform: @escaping (DeviceOffsetLoopbackSetup, Bool) async throws -> ClockOffsetOutcome = { _, _ in
            throw ClockOffsetMeasurementError.noProbe
        }
    ) -> ClockOffsetSheetModel {
        ClockOffsetSheetModel(
            masterUID: "main", masterName: "Main DAC", satelliteUID: "sat", satelliteName: "Sub DAC", masterRate: 48_000,
            inputs: [input(), input("mono", channels: 1)],
            choices: choices ?? [
                "main": ClockOffsetCableChoices(spare: [6, 7], borrowed: [0, 1]),
                "sat": ClockOffsetCableChoices(spare: [2], borrowed: [0, 1]),
            ],
            stored: stored, perform: perform)
    }

    // MARK: Stale triggers

    func testEachRestartEventMarksTheRecordStale() {
        for event in [OffsetStaleEvent.wake, .returned, .rateChange] {
            var tracker = ClockOffsetStaleTracker()
            tracker.observe([report(generation: 3)], now: Date(timeIntervalSince1970: 2_000))
            XCTAssertNil(tracker.staleness(uid: "sat", record: record()), "the first look is the baseline")
            tracker.observe([report(generation: 4, event: event)], now: Date(timeIntervalSince1970: 3_000))
            XCTAssertEqual(tracker.staleness(uid: "sat", record: record())?.event, event)
            // A measurement after the event clears it.
            XCTAssertNil(tracker.staleness(uid: "sat", record: record(at: Date(timeIntervalSince1970: 3_500))))
        }
    }

    func testNoEventLeavesTheRecordCurrent() {
        var tracker = ClockOffsetStaleTracker()
        tracker.observe([report(generation: 1)])
        tracker.observe([report(generation: 1)])
        XCTAssertNil(tracker.staleness(uid: "sat", record: record()))
    }

    func testCardLineNamesTheEventAndMeasuredOrEstimated() {
        var tracker = ClockOffsetStaleTracker()
        tracker.observe([report()], now: Date(timeIntervalSince1970: 2_000))
        tracker.observe([report(generation: 1, event: .wake)], now: Date(timeIntervalSince1970: 3_000))
        let stale = tracker.staleness(uid: "sat", record: record())
        let line = ClockOffsetText.line(record: record(), stale: stale, masterRate: 48_000)
        XCTAssertTrue(line.contains("Offset not checked since sleep and wake"), line)
        XCTAssertTrue(line.contains("1.000 ms") && line.contains("48.0 samples at 48.0 kHz"), line)
        XCTAssertTrue(ClockOffsetText.line(record: nil, stale: nil, masterRate: 48_000).contains("estimated"))
        XCTAssertFalse(ClockOffsetText.line(record: record(), stale: nil, masterRate: 48_000).contains("not checked"))
    }

    // MARK: Automatic re-check

    func testAutoRecheckNeedsASpareLoopbackAndALockedSatellite() {
        func ok(
            _ report: SatelliteReport, setup: DeviceOffsetLoopbackSetup?, stale: Bool = true, input: Bool = true, busy: Bool = false
        ) -> Bool {
            ClockOffsetRecheckPolicy.shouldRecheck(
                report: report, masterUID: "main", isStale: stale, setup: setup, inputPresent: input, busy: busy)
        }
        XCTAssertTrue(ok(report(), setup: setup()))
        XCTAssertTrue(ok(report(state: N60_CLOCK_STATE_BYPASS), setup: setup()))
        XCTAssertFalse(ok(report(), setup: setup(spare: false)), "a borrowed cable never re-checks by itself")
        XCTAssertFalse(ok(report(state: N60_CLOCK_STATE_LOCKING), setup: setup()), "not before LOCKED")
        XCTAssertFalse(ok(report(running: false), setup: setup()))
        XCTAssertFalse(ok(report(), setup: setup(), stale: false))
        XCTAssertFalse(ok(report(), setup: setup(), input: false))
        XCTAssertFalse(ok(report(), setup: setup(), busy: true))
        XCTAssertFalse(ok(report(), setup: nil))
    }

    func testDoctorModelOffersARecheckOnceAndOnlyWhenStale() {
        let doctor = ClockDoctorModel(sources: StubSources())
        let devices = [
            AudioOutputDevice(deviceID: 1, uid: "main", name: "Main DAC", nominalSampleRate: 48_000, availableSampleRateRanges: []),
            AudioOutputDevice(deviceID: 2, uid: "sat", name: "Sub DAC", nominalSampleRate: 48_000, availableSampleRateRanges: []),
        ]
        var table = DeviceOffsetTable()
        table.store(record())
        table.loopback = setup()
        func update(_ r: SatelliteReport, at seconds: Double) {
            doctor.update(
                reports: [r], devices: devices, masterUID: "main", recommended: nil, now: Date(timeIntervalSince1970: seconds),
                offsets: table, showOffsets: true, inputUIDs: ["iface"])
        }
        update(report(generation: 0), at: 2_000)
        XCTAssertEqual(doctor.recheckUIDs, [])
        XCTAssertEqual(doctor.rows.last?.offsetIsStale, false)
        update(report(generation: 1, event: .returned), at: 3_000)
        XCTAssertEqual(doctor.recheckUIDs, ["sat"])
        XCTAssertEqual(doctor.rows.last?.offsetIsStale, true)
        doctor.markRecheckAttempted(uid: "sat")
        update(report(generation: 1), at: 3_001)
        XCTAssertEqual(doctor.recheckUIDs, [], "a failed attempt is not retried until the next event")
        XCTAssertEqual(doctor.rows.last?.canMeasureOffset, true)
        // A borrowed loopback leaves the line and the Measure button but never re-checks itself.
        table.loopback = setup(spare: false)
        update(report(generation: 2, event: .wake), at: 4_000)
        XCTAssertEqual(doctor.recheckUIDs, [])
        XCTAssertTrue(doctor.rows.last?.offsetLine?.contains("not checked since sleep and wake") ?? false)
    }

    private struct StubSources: DeviceClockSourceReading {
        func clockSources(of deviceID: AudioDeviceID) -> DeviceClockSources? { nil }
    }

    // MARK: Sheet model

    func testSheetOffersOnlyTwoInputDevicesAndSparePlanFirst() {
        let m = model()
        XCTAssertEqual(m.inputs.map(\.uid), ["iface"])
        XCTAssertEqual(m.plan, .spare)
        XCTAssertEqual(m.masterChannel, 6)
        XCTAssertEqual(m.satelliteChannel, 2)
        XCTAssertNil(m.blocker)
        XCTAssertTrue(m.wiringText.contains("Main DAC out 7 → Interface in 1; Sub DAC out 3 → Interface in 2"), m.wiringText)
        XCTAssertTrue(m.wiringText.contains("never connect a speaker-amplifier output to an input"))
    }

    func testNoSpareOutputsFallsBackToBorrowAndNeedsConfirmation() {
        let m = model(choices: [
            "main": ClockOffsetCableChoices(spare: [], borrowed: [0, 1]), "sat": ClockOffsetCableChoices(spare: [], borrowed: [0])])
        XCTAssertEqual(m.plan, .borrow)
        XCTAssertEqual(m.masterChannel, 0)
        XCTAssertNotNil(m.blocker)
        XCTAssertFalse(m.canMeasure, "a borrowed channel needs the amplifier-off confirmation (Q13)")
        m.amplifierOffConfirmed = true
        XCTAssertTrue(m.canMeasure)
        m.plan = .spare
        m.normaliseChannels()
        XCTAssertTrue(m.blocker?.contains("no spare output") ?? false)
    }

    func testSameInputChannelAndNoInputAreRefused() {
        let m = model()
        m.inputChannelB = m.inputChannelA
        XCTAssertEqual(m.blocker, "Use two different input channels.")
        let none = ClockOffsetSheetModel(
            masterUID: "main", masterName: "M", satelliteUID: "sat", satelliteName: "S", masterRate: 48_000,
            inputs: [input(channels: 1)], choices: [:], stored: nil, perform: { _, _ in throw ClockOffsetMeasurementError.noProbe })
        XCTAssertEqual(none.blocker, "No input with two line inputs is connected.")
    }

    func testStoredLoopbackIsReusedOnlyWhenItStillFits() {
        let reused = model(stored: setup())
        XCTAssertEqual(reused.masterChannel, 6)
        XCTAssertEqual(reused.plan, .spare)
        let other = model(stored: setup(input: "gone"))
        XCTAssertEqual(other.inputUID, "iface")
    }

    func testMeasureReportsWhichDeviceIsDelayedAndRemindsAboutABorrowedAmplifier() async {
        var seen: [(DeviceOffsetLoopbackSetup, Bool)] = []
        let m = model { setup, confirmed in
            seen.append((setup, confirmed))
            return ClockOffsetOutcome(record: DeviceOffsetRecord(
                masterUID: "main", masterRate: 48_000, satelliteUID: "sat", satelliteRate: 48_000, residualSeconds: 0.001,
                spreadMasterFrames: 0.1, measuredAt: Date()), masterSeconds: 0.005, satelliteSeconds: 0.006234)
        }
        await m.measure()
        guard case .done(let text) = m.phase else { return XCTFail("\(m.phase)") }
        XCTAssertTrue(text.hasPrefix("Main DAC delayed 1.234 ms (59.2 samples at 48.0 kHz) to match Sub DAC."), text)
        XCTAssertFalse(text.contains("Reconnect"))
        XCTAssertEqual(seen.count, 1)
        XCTAssertEqual(seen[0].0.outputs.map(\.isSpare), [true, true])
        XCTAssertFalse(seen[0].1)

        m.reset()
        m.plan = .borrow
        m.normaliseChannels()
        m.amplifierOffConfirmed = true
        await m.measure()
        guard case .done(let borrowed) = m.phase else { return XCTFail("\(m.phase)") }
        XCTAssertTrue(borrowed.contains("Reconnect the amplifier"), borrowed)
        XCTAssertTrue(seen[1].1)
        XCTAssertEqual(seen[1].0.outputs.map(\.isSpare), [false, false])
    }

    func testSatelliteDelayedWhenTheMasterPathIsLonger() {
        let text = ClockOffsetText.result(
            masterName: "A", satelliteName: "B", masterSeconds: 0.01, satelliteSeconds: 0.008, masterRate: 48_000)
        XCTAssertTrue(text.hasPrefix("B delayed 2.000 ms"), text)
        XCTAssertTrue(
            ClockOffsetText.result(masterName: "A", satelliteName: "B", masterSeconds: 0.01, satelliteSeconds: 0.01, masterRate: 48_000)
                .contains("within a sample"))
    }

    func testRefusalsAreShownByName() async {
        let cases: [(Error, String)] = [
            (ClockOffsetMeasurementError.cableWrongInput(device: "Sub DAC"), "Swap the two loopback cables"),
            (ClockOffsetMeasurementError.cableNoSignal(device: "Sub DAC"), "Nothing arrived from Sub DAC"),
            (DeviceOffsetLoopbackSetup.CableRefusal.spareChannelInUse(deviceUID: "sat", channel: 0), "not a spare"),
            (DeviceOffsetLoopbackSetup.CableRefusal.borrowedChannelNeedsConfirmation(deviceUID: "sat", channel: 0), "amplifier off"),
        ]
        for (error, expected) in cases {
            let m = model { _, _ in throw error }
            await m.measure()
            guard case .failed(let text) = m.phase else { return XCTFail("\(m.phase)") }
            XCTAssertTrue(text.contains(expected), text)
        }
    }

    // MARK: Table and storage

    func testReversedRecordIsShownNegatedAndTheProfileRoundTripsTheTable() throws {
        var table = DeviceOffsetTable()
        table.store(record(residual: 0.002))
        table.loopback = setup()
        let seen = table.effectiveRecord(masterUID: "sat", masterRate: 48_000, satelliteUID: "main", satelliteRate: 48_000)
        XCTAssertEqual(seen?.residualSeconds, -0.002)
        XCTAssertNil(table.effectiveRecord(masterUID: "main", masterRate: 96_000, satelliteUID: "sat", satelliteRate: 96_000))
        var profile = OutputDeviceProfileConfiguration()
        profile.deviceOffsets = table
        let decoded = try JSONDecoder().decode(OutputDeviceProfileConfiguration.self, from: JSONEncoder().encode(profile))
        XCTAssertEqual(decoded.deviceOffsets, table)
    }

    // MARK: Satellite restart events

    func testSatelliteReportCarriesNoStaleEventByDefault() {
        let r = report()
        XCTAssertEqual(r.staleGeneration, 0)
        XCTAssertNil(r.staleEvent)
    }

    // MARK: Screen fit

    func testSheetFitsBothScreenSizes() {
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            let m = model()
            let page = HostedPage(ProductionClockOffsetSheet(model: m, onClose: {}).frame(width: 560), size: CGSize(width: 560, height: size.height))
            page.settle(0.5)
            for control in page.controls {
                let frame = page.hosting.convert(control.view.bounds, from: control.view)
                XCTAssertLessThanOrEqual(frame.maxX, 560.5, "a control extends past the sheet at \(size.width): \(frame)")
            }
            XCTAssertLessThanOrEqual(page.hosting.fittingSize.width, 560.5)
        }
    }
}
