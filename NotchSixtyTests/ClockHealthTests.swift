import CoreAudio
import SwiftUI
import XCTest
@testable import NotchSixty

/// E37 S5: the routing guidance fix for a split speaker, the live health lines (drift, lock or bypass, residual offset,
/// crossover phase error), the implausible-drift alarm and the stale marking of aggregate offsets (G27).
@MainActor
final class ClockHealthTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    private func ep(_ i: UInt32, _ uid: String = "devA") -> PhysicalOutputEndpoint {
        PhysicalOutputEndpoint(deviceUID: uid, channelIndex: i)
    }

    private func device(_ uid: String, channels: UInt32 = 8) -> AudioOutputDevice {
        AudioOutputDevice(
            deviceID: 1, uid: uid, name: "Name of \(uid)", nominalSampleRate: 48_000,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: channels)
    }

    private func splitModel(rate: Double = 48_000) -> SpeakerRoutingEditorModel {
        let m = SpeakerRoutingEditorModel(context: SpeakerRoutingContext(
            programLanes: 2, subwoofers: 0, sampleRate: rate, enforceDriverRoles: true))
        XCTAssertTrue(m.applyTemplate(
            .twoWay, mains: [.init(lane: 0, name: "Left", endpoints: [ep(0), ep(0, "devB")]),
                             .init(lane: 1, name: "Right", endpoints: [ep(1), ep(1, "devB")])],
            crossoverHz: [2_000]))
        return m
    }

    private func report(
        state: UInt32 = N60_CLOCK_STATE_LOCKED, uid: String = "devB", ppm: Double = 12.3, generation: UInt64 = 0,
        event: OffsetStaleEvent? = nil
    ) -> SatelliteReport {
        SatelliteReport(
            uid: uid, state: .running, addedLatencySeconds: 0.01, followerState: state, ratioPpm: ppm, underruns: 0, overruns: 0,
            lockCount: 1, staleGeneration: generation, staleEvent: event)
    }

    private func record(spread: Double = 0.5, at date: Date = Date(timeIntervalSince1970: 1_000)) -> DeviceOffsetRecord {
        DeviceOffsetRecord(
            masterUID: "devA", masterRate: 48_000, satelliteUID: "devB", satelliteRate: 48_000, residualSeconds: 0.001,
            spreadMasterFrames: spread, measuredAt: date)
    }

    // MARK: Routing guidance

    func testFixMovesTheSplitSpeakersOntoOneDeviceAtEveryRate() throws {
        for rate in Self.rates {
            let m = splitModel(rate: rate)
            XCTAssertEqual(m.pendingClockWarnings.count, 2)
            let fixes = m.splitFixes(devices: [device("devA"), device("devB")], masterUID: "devA")
            XCTAssertEqual(fixes.map(\.speakerName), ["Left", "Right"])
            XCTAssertTrue(fixes.allSatisfy { $0.targetUID == "devA" && $0.blocker == nil && $0.moves.count == 1 })
            // Both fixes land on distinct, free channels.
            let targets = fixes.flatMap(\.moves).map(\.endpoint)
            XCTAssertEqual(Set(targets).count, 2)
            XCTAssertTrue(targets.allSatisfy { $0.deviceUID == "devA" })
            XCTAssertTrue(m.configuration.outputEndpoints.allSatisfy { !targets.contains($0) })
            for fix in fixes { XCTAssertTrue(m.applySplitFix(fix)) }
            XCTAssertTrue(m.validation.isValid)
            XCTAssertTrue(m.pendingClockWarnings.isEmpty, "no speaker is split after the fix at \(rate)")
            XCTAssertEqual(Set(m.configuration.outputEndpoints.map(\.deviceUID)), ["devA"])
        }
    }

    func testFixPrefersTheDeviceWithMostWaysThenTheMaster() throws {
        let m = SpeakerRoutingEditorModel(context: SpeakerRoutingContext(
            programLanes: 2, subwoofers: 0, sampleRate: 48_000, enforceDriverRoles: true))
        XCTAssertTrue(m.applyTemplate(
            .threeWay, mains: [.init(lane: 0, name: "Left", endpoints: [ep(0, "devB"), ep(1, "devB"), ep(0)])],
            crossoverHz: [300, 3_000]))
        let fix = try XCTUnwrap(m.splitFixes(devices: [device("devA"), device("devB")], masterUID: "devA").first)
        XCTAssertEqual(fix.targetUID, "devB", "two of three ways are on devB")
        XCTAssertEqual(fix.moves.count, 1)
        XCTAssertEqual(fix.summary, "Move Left's other ways to Name of devB")
    }

    func testFixIsBlockedWhenTheTargetHasNoFreeOutput() throws {
        let m = splitModel()
        let fixes = m.splitFixes(devices: [device("devA", channels: 2), device("devB")], masterUID: "devA")
        XCTAssertTrue(fixes.allSatisfy { $0.blocker != nil && $0.targetUID == "devA" })
        let before = m.configuration
        XCTAssertFalse(m.applySplitFix(fixes[0]))
        XCTAssertEqual(m.configuration, before, "a blocked fix changes nothing")
    }

    func testStaleFixIsRefusedAfterTheRoutingChanged() throws {
        let m = splitModel()
        let fix = try XCTUnwrap(m.splitFixes(devices: [device("devA"), device("devB")], masterUID: "devA").first)
        XCTAssertTrue(m.applySplitFix(fix))
        XCTAssertFalse(m.applySplitFix(fix), "the target channel is taken now")
    }

    func testNoFixWithoutAWarningOrOnOneDevice() {
        let one = SpeakerRoutingEditorModel(context: SpeakerRoutingContext(
            programLanes: 2, subwoofers: 0, sampleRate: 48_000, enforceDriverRoles: true))
        XCTAssertTrue(one.applyTemplate(
            .twoWay, mains: [.init(lane: 0, name: "Left", endpoints: [ep(0), ep(1)])], crossoverHz: [2_000]))
        XCTAssertTrue(one.splitFixes(devices: [device("devA")], masterUID: "devA").isEmpty)
        let off = splitModel()
        off.context.enforceDriverRoles = false
        XCTAssertTrue(off.splitFixes(devices: [device("devA"), device("devB")], masterUID: "devA").isEmpty)
    }

    func testSubwooferHintNamesTheSatelliteOnlyWhenTheSubSitsOnTheMaster() throws {
        var config = SpeakerRoutingConfiguration(enabled: true)
        var sub = RoutedWay(name: "Sub", endpoint: ep(2))
        sub.role = .subwoofer
        var main = RoutedWay(name: "Main", endpoint: ep(0, "devB"))
        main.role = .fullRange
        config.speakers = [
            RoutedSpeaker(name: "Left", source: .program(0), ways: [main]),
            RoutedSpeaker(name: "Sub", source: .program(1), ways: [sub]),
        ]
        let devices = [device("devA"), device("devB")]
        let hint = try XCTUnwrap(RoutingGuidance.subwooferHint(configuration: config, devices: devices, masterUID: "devA"))
        XCTAssertEqual(hint.satelliteUID, "devB")
        XCTAssertTrue(hint.text.contains("Name of devB"))
        XCTAssertNil(RoutingGuidance.subwooferHint(configuration: config, devices: devices, masterUID: "devB"),
                     "the sub is already off the master")
    }

    // MARK: Health

    func testPhaseErrorIsThreeSixtyTimesFrequencyTimesOffset() {
        XCTAssertEqual(ClockHealth.phaseDegrees(hz: 2_000, offsetSeconds: 0.000_125), 90, accuracy: 1e-9)
        XCTAssertEqual(ClockHealth.phaseDegrees(hz: 100, offsetSeconds: -0.0005), 18, accuracy: 1e-9)
    }

    func testCrossoversListOnlyJoinsBetweenDevices() {
        var routing = splitModel().configuration
        routing.enabled = true
        let crossovers = ClockHealth.crossovers(routing: routing)
        XCTAssertEqual(crossovers.count, 2)
        XCTAssertTrue(crossovers.allSatisfy { abs($0.hz - 2_000) < 1 && Set([$0.lowerUID, $0.upperUID]) == ["devA", "devB"] })
        XCTAssertTrue(ClockHealth.crossovers(routing: nil).isEmpty)
        let fixed = splitModel()
        for fix in fixed.splitFixes(devices: [device("devA"), device("devB")], masterUID: "devA") { fixed.applySplitFix(fix) }
        var fixedConfig = fixed.configuration
        fixedConfig.enabled = true
        XCTAssertTrue(ClockHealth.crossovers(routing: fixedConfig).isEmpty)
    }

    func testPhaseLinesStateMeasuredUnmeasuredAndStale() {
        let crossovers = [DeviceCrossover(speaker: "Left", hz: 2_000, lowerUID: "devA", upperUID: "devB")]
        let none = ClockHealth.phaseLines(uid: "devB", crossovers: crossovers, record: nil, stale: nil)
        XCTAssertEqual(none.count, 1)
        XCTAssertTrue(none[0].contains("not measured"))
        let measured = ClockHealth.phaseLines(uid: "devB", crossovers: crossovers, record: record(spread: 0.5), stale: nil)
        // 0.5 frames at 48 kHz = 10.4 us; 360 x 2000 x 10.4 us = 7.5 degrees.
        XCTAssertTrue(measured[0].contains("7.5 degrees"), measured[0])
        XCTAssertTrue(measured[0].contains("0.010 ms"), measured[0])
        let stale = ClockHealth.phaseLines(
            uid: "devB", crossovers: crossovers, record: record(),
            stale: ClockOffsetStaleTracker.Stale(event: .wake, since: Date()))
        XCTAssertTrue(stale[0].contains("sleep and wake"))
        XCTAssertTrue(ClockHealth.phaseLines(uid: "other", crossovers: crossovers, record: nil, stale: nil).isEmpty)
    }

    func testDriftAlarmFiresAtTwoHundredPpmOnEitherReading() {
        XCTAssertNil(ClockHealth.driftAlarm(deviceName: "D", meterPPM: 199, ratioPPM: -40))
        XCTAssertNil(ClockHealth.driftAlarm(deviceName: "D", meterPPM: nil, ratioPPM: nil))
        let meter = ClockHealth.driftAlarm(deviceName: "D", meterPPM: -250, ratioPPM: 10)
        XCTAssertTrue(meter?.contains("-250 ppm") == true)
        XCTAssertTrue(meter?.contains("different sample rate") == true)
        XCTAssertNotNil(ClockHealth.driftAlarm(deviceName: "D", meterPPM: 3, ratioPPM: 200))
    }

    func testDriftLineJoinsCoreAudioReadingAndResamplingRatio() {
        let locked = report(state: N60_CLOCK_STATE_LOCKED, ppm: -4.2)
        XCTAssertEqual(
            ClockHealth.driftLine(meter: .measured(ppm: 12.3, band: .green), report: locked),
            "Drift: clock +12.3 ppm from the master (Core Audio); resampling at -4.2 ppm")
        XCTAssertEqual(
            ClockHealth.driftLine(meter: .measured(ppm: 0.4, band: .green), report: report(state: N60_CLOCK_STATE_BYPASS)),
            "Drift: clock +0.4 ppm from the master (Core Audio)")
        XCTAssertNil(ClockHealth.driftLine(meter: .settling, report: report(state: N60_CLOCK_STATE_BYPASS)))
    }

    // MARK: Doctor rows

    private func doctorRows(
        reports: [SatelliteReport], table: DeviceOffsetTable?, drift: [String: ClockDriftRow.State], now: Date = Date(),
        model: ClockDoctorModel = ClockDoctorModel(sources: NoSources())
    ) -> (ClockDoctorModel, [ClockDoctorRow]) {
        var routing = splitModel().configuration
        routing.enabled = true
        model.update(
            reports: reports, devices: [device("devA"), device("devB")], masterUID: "devA", recommended: "devA", now: now,
            offsets: table, showOffsets: true, drift: drift, crossovers: ClockHealth.crossovers(routing: routing))
        return (model, model.rows)
    }

    private struct NoSources: DeviceClockSourceReading {
        func clockSources(of deviceID: AudioDeviceID) -> DeviceClockSources? { nil }
    }

    func testRowCarriesDriftBypassPhaseAndAlarm() throws {
        var table = DeviceOffsetTable()
        table.records = [record()]
        let (_, rows) = doctorRows(
            reports: [report(state: N60_CLOCK_STATE_BYPASS)], table: table, drift: ["devB": .measured(ppm: 240, band: .red)])
        let row = try XCTUnwrap(rows.first { $0.uid == "devB" })
        XCTAssertEqual(row.status, "Locked to Name of devA: no resampling")
        XCTAssertEqual(row.driftLine, "Drift: clock +240.0 ppm from the master (Core Audio)")
        XCTAssertNotNil(row.alarm)
        XCTAssertEqual(row.phaseLines.count, 2)
        XCTAssertNil(rows.first { $0.isMaster }?.alarm)
    }

    func testNoAlarmForOrdinaryDrift() throws {
        let (_, rows) = doctorRows(
            reports: [report()], table: nil, drift: ["devB": .measured(ppm: 18, band: .green)])
        XCTAssertNil(try XCTUnwrap(rows.first { $0.uid == "devB" }).alarm)
    }

    /// G27: a restart event marks the Lab offset stale on the same events as the satellite offset, and a re-measure clears it.
    func testAggregateOffsetGoesStaleOnTheSameEventsAndClearsWhenMeasuredAgain() throws {
        let t0 = Date(timeIntervalSince1970: 10_000)
        var table = DeviceOffsetTable()
        table.records = [record(at: t0)]
        table.storeAggregate(AggregateOffsetRecord(
            referenceUID: "devA", deviceUID: "devB", sampleRate: 48_000, offsetSeconds: 0.0015, spreadFrames: 0.2, measuredAt: t0))
        var (model, rows) = doctorRows(reports: [report(generation: 0)], table: table, drift: [:], now: t0)
        XCTAssertEqual(try XCTUnwrap(rows.first { $0.uid == "devB" }).aggregateLine?.contains("not checked"), false)
        let later = t0.addingTimeInterval(60)
        (model, rows) = doctorRows(
            reports: [report(generation: 1, event: .rateChange)], table: table, drift: [:], now: later, model: model)
        let stale = try XCTUnwrap(rows.first { $0.uid == "devB" }).aggregateLine
        XCTAssertTrue(stale?.contains("Lab offset not checked since a rate change") == true, stale ?? "nil")
        table.storeAggregate(AggregateOffsetRecord(
            referenceUID: "devA", deviceUID: "devB", sampleRate: 48_000, offsetSeconds: 0.0015, spreadFrames: 0.2,
            measuredAt: later.addingTimeInterval(5)))
        (_, rows) = doctorRows(
            reports: [report(generation: 1, event: .rateChange)], table: table, drift: [:], now: later.addingTimeInterval(10),
            model: model)
        XCTAssertEqual(try XCTUnwrap(rows.first { $0.uid == "devB" }).aggregateLine?.contains("not checked"), false)
    }

    func testAggregateLineIsAbsentWithoutAnAggregateRecord() throws {
        let (_, rows) = doctorRows(reports: [report()], table: DeviceOffsetTable(), drift: [:])
        XCTAssertNil(try XCTUnwrap(rows.first { $0.uid == "devB" }).aggregateLine)
    }

    // MARK: Screen fit (AGENTS.md section 13)

    func testDoctorRowFitsBothScreenSizes() {
        var row = ClockDoctorRow(
            uid: "devB", name: "A rather long DAC name for the satellite device that goes on and on", isMaster: false,
            status: "Locked, resampling +12.3 ppm, locked for 40 s", notes: [String(repeating: "A long advice sentence. ", count: 12)],
            offsetLine: String(repeating: "Offset measured Dec 3, 2026. ", count: 6), canMeasureOffset: true)
        row.driftLine = String(repeating: "Drift: clock +12.3 ppm. ", count: 8)
        row.aggregateLine = String(repeating: "Lab offset measured. ", count: 8)
        row.phaseLines = [String(repeating: "Left crosses over at 2000 Hz between devices. ", count: 5)]
        row.alarm = String(repeating: "Runs 240 ppm from the master. ", count: 8)
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            let width = size.width - 280
            let page = HostedPage(
                ClockDoctorRowView(row: row).frame(width: width), size: CGSize(width: width, height: 1_500))
            page.settle(0.3)
            XCTAssertLessThanOrEqual(page.hosting.fittingSize.width, width + 0.5, "the row is wider than the page at \(size.width)")
            XCTAssertGreaterThan(page.hosting.fittingSize.height, 60)
        }
    }

    // MARK: G28: the alarm outside the card

    func testReportAlarmNeedsARunningLockedSatelliteAtTwoHundredPpm() {
        let devices = [device("devA"), device("devB")]
        XCTAssertTrue(ClockHealth.driftAlarm(reports: [report(ppm: 240)], devices: devices)?.hasPrefix("Name of devB runs +240 ppm") == true)
        XCTAssertNotNil(ClockHealth.driftAlarm(reports: [report(state: N60_CLOCK_STATE_BYPASS, ppm: -260)], devices: devices))
        XCTAssertNil(ClockHealth.driftAlarm(reports: [report(ppm: 18)], devices: devices), "ordinary drift")
        XCTAssertNil(ClockHealth.driftAlarm(reports: [report(state: N60_CLOCK_STATE_LOCKING, ppm: 240)], devices: devices),
                     "a ratio that is not locked yet is no reading")
        let waiting = SatelliteReport(
            uid: "devB", state: .waitingForDevice("gone"), addedLatencySeconds: 0, followerState: N60_CLOCK_STATE_LOCKED,
            ratioPpm: 240, underruns: 0, overruns: 0, lockCount: 1)
        XCTAssertNil(ClockHealth.driftAlarm(reports: [waiting], devices: devices))
    }

    func testTransportSummaryCountsLockedSatellitesAndCarriesTheAlarm() throws {
        let devices = [device("devA"), device("devB"), device("devC")]
        XCTAssertNil(ClockHealth.transportSummary(reports: [], devices: devices), "no satellite: no card")
        let calm = try XCTUnwrap(ClockHealth.transportSummary(
            reports: [report(ppm: 12.3), report(state: N60_CLOCK_STATE_LOCKING, uid: "devC", ppm: 0)], devices: devices))
        XCTAssertEqual(calm.value, "1 of 2 locked")
        XCTAssertEqual(calm.detail, "Largest correction +12.3 ppm (Name of devB)")
        let silent = try XCTUnwrap(ClockHealth.transportSummary(
            reports: [report(state: N60_CLOCK_STATE_LOCKING, ppm: 0)], devices: devices))
        XCTAssertEqual(silent.value, "0 of 1 locked")
        XCTAssertTrue(silent.detail.contains("silent until they lock"))
        let alarmed = try XCTUnwrap(ClockHealth.transportSummary(reports: [report(ppm: 240)], devices: devices))
        XCTAssertEqual(alarmed.detail, ClockHealth.driftAlarm(reports: [report(ppm: 240)], devices: devices))
    }

    func testAttentionItemTextDestinationAndOrder() {
        var i = DashboardInputs()
        XCTAssertFalse(DashboardModel.attention(i).contains { $0.kind == .implausibleClockDrift }, "no alarm: no item")
        let alarm = ClockHealth.driftAlarm(reports: [report(ppm: 240)], devices: [device("devA"), device("devB")])
        i.clockDriftAlarm = alarm
        i.overloadNotice = "Paused to stop dropouts: Denoiser."
        i.unconfirmedWays = 1
        let items = DashboardModel.attention(i)
        XCTAssertEqual(items.map(\.kind), [.processingOverload, .implausibleClockDrift, .routingUnconfirmed])
        let item = items[1]
        XCTAssertEqual(item.text, alarm)
        XCTAssertEqual(item.buttonTitle, "See Transport")
        XCTAssertEqual(item.destination, .init(.meters, metersPage: .transport))
        XCTAssertTrue(item.isWarning)
    }

    // MARK: G29: the full card, hosted

    /// G32: a satellite that never locks (no trusted resampler ratio) still raises the alarm from Core Audio's reading.
    func testNeverLockedSatelliteAlarmsFromTheClockReading() {
        let devices = [device("devA"), device("devB")]
        let unlocked = report(state: N60_CLOCK_STATE_LOCKING, ppm: 0)
        XCTAssertNil(ClockHealth.driftAlarm(reports: [unlocked], devices: devices), "no reading, no alarm")
        XCTAssertNil(ClockHealth.driftAlarm(reports: [unlocked], devices: devices, meterPPM: ["devB": 30]), "ordinary drift")
        let alarm = ClockHealth.driftAlarm(reports: [unlocked], devices: devices, meterPPM: ["devB": -320])
        XCTAssertTrue(alarm?.hasPrefix("Name of devB runs -320 ppm from the master") == true, alarm ?? "nil")
        XCTAssertEqual(
            ClockHealth.transportSummary(reports: [unlocked], devices: devices, meterPPM: ["devB": -320])?.detail, alarm)
    }

    /// E39 S8: several pages reading on a timer take one sample a second between them.
    func testPacedReadsDoNotAddSamplesWithinASecond() {
        final class Steady: DeviceClockSource {
            var reads = 0
            func reading(for device: ClockDriftDevice) -> DeviceClockReading {
                reads += 1
                return .rateScalar(1)
            }
        }
        let source = Steady()
        let watch = SatelliteDriftWatch()
        watch.source = source
        var time = 10.0
        watch.now = { time }
        let a = ClockDriftDevice(uid: "a", deviceID: 1, name: "A"), b = ClockDriftDevice(uid: "b", deviceID: 2, name: "B")
        for _ in 0..<5 { XCTAssertTrue(watch.pacedPoll(master: a, satellites: [b]).isEmpty) }
        XCTAssertEqual(source.reads, 2)
        for _ in 1..<SatelliteDriftWatch.settleReadings {
            time += 1
            _ = watch.pacedPoll(master: a, satellites: [b])
        }
        XCTAssertNotNil(watch.pacedPoll(master: a, satellites: [b])["b"])
        XCTAssertEqual(source.reads, 2 * SatelliteDriftWatch.settleReadings)
    }

    /// G32: the watch smooths and settles like the drift meter and drops a satellite it cannot read.
    func testSatelliteDriftWatchSettlesAndForgets() throws {
        let source = FakeClock()
        source.readings = ["devA": .rateScalar(1), "devB": .rateScalar(1 / (1 + 250e-6))]
        let watch = SatelliteDriftWatch()
        watch.source = source
        let a = ClockDriftDevice(uid: "devA", deviceID: 1, name: "A"), b = ClockDriftDevice(uid: "devB", deviceID: 2, name: "B")
        for _ in 1..<SatelliteDriftWatch.settleReadings { XCTAssertTrue(watch.poll(master: a, satellites: [b]).isEmpty) }
        XCTAssertEqual(try XCTUnwrap(watch.poll(master: a, satellites: [b])["devB"]), 250, accuracy: 0.01)
        source.readings["devB"] = .notRunning
        XCTAssertTrue(watch.poll(master: a, satellites: [b]).isEmpty)
        source.readings["devB"] = .rateScalar(1 / (1 + 250e-6))
        XCTAssertTrue(watch.poll(master: a, satellites: [b]).isEmpty, "history restarted")
    }

    private final class FakeClock: DeviceClockSource {
        var readings: [String: DeviceClockReading] = [:]
        func reading(for device: ClockDriftDevice) -> DeviceClockReading { readings[device.uid] ?? .unavailable }
    }

    /// The card itself, hosted with an engine routed over two DACs, a fake satellite report (locked, resampling at 240 ppm)
    /// and a drift meter on a fake clock source 240 ppm apart: its refresh builds the drift, phase and alarm lines, and it
    /// fits both screen sizes. Bare `Text` rows are not reachable from a hosted view (G107), so the lines are read from the
    /// model the hosted card filled in its own refresh.
    func testHostedCardShowsDriftPhaseAndAlarmLinesAtBothScreenSizes() throws {
        try requireGraduated(.clockSync)
        try requireGraduated(.clockSync)
        let flags = FeatureFlags()
        flags.setEnabled(true, for: .clockSync)
        defer { flags.resetOverrides() }
        let devices = [
            AudioOutputDevice(
                deviceID: 10, uid: "devA", name: "Main DAC", nominalSampleRate: 48_000,
                availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: 4),
            AudioOutputDevice(
                deviceID: 11, uid: "devB", name: "Tweeter DAC", nominalSampleRate: 48_000,
                availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: 4),
        ]
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: devices))
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: "devA")
        let routing = try XCTUnwrap(SpeakerRoutingTemplate.twoWay.build(
            mains: [.init(lane: 0, name: "Left", endpoints: [ep(0), ep(0, "devB")]),
                    .init(lane: 1, name: "Right", endpoints: [ep(1), ep(1, "devB")])],
            crossoverHz: [2_000]))
        try engine.replaceSpeakerRoutingConfiguration(routing)
        XCTAssertNotNil(engine.recommendedClockMasterUID(), "two devices: the card shows")
        let source = FakeClock()
        source.readings = ["devA": .rateScalar(1), "devB": .rateScalar(1 / (1 + 240e-6))]
        let reports = [report(ppm: 240)]
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            // The meter has settled (three readings), as after a few seconds of the card's one-second poll.
            let meter = ClockDriftMeter(source: source)
            let targets = ClockDriftTargets.resolve(
                outputDevices: engine.outputDevices, usedUIDs: ["devA", "devB"], referenceUID: "devA", selectedUID: "devA")
            meter.configure(devices: targets.devices, referenceUID: targets.referenceUID)
            for _ in 0..<ClockDriftMeter.settleReadings { meter.poll() }
            let model = ClockDoctorModel(sources: NoSources())
            let width = size.width - 280
            let page = HostedPage(
                ProductionClockDoctorCard(engine: engine, meter: meter, model: model, reportSource: { reports })
                    .frame(width: width),
                size: CGSize(width: width, height: 1_500))
            page.settle(0.5)
            XCTAssertEqual(model.rows.map(\.uid), ["devA", "devB"], "\(size.width): the master and the satellite")
            XCTAssertEqual(model.masterUID, "devA")
            let row = try XCTUnwrap(model.rows.first { $0.uid == "devB" })
            XCTAssertEqual(row.name, "Tweeter DAC")
            XCTAssertEqual(row.driftLine, "Drift: clock +240.0 ppm from the master (Core Audio); resampling at +240.0 ppm")
            XCTAssertEqual(row.phaseLines.count, 2, "Left and Right cross over between the devices")
            XCTAssertTrue(row.phaseLines.allSatisfy { $0.contains("crosses over at 2000 Hz between devices") }, "\(row.phaseLines)")
            XCTAssertTrue(row.alarm?.hasPrefix("Tweeter DAC runs +240 ppm from the master") == true, row.alarm ?? "nil")
            XCTAssertNil(model.rows.first { $0.isMaster }?.alarm)
            XCTAssertLessThanOrEqual(page.hosting.fittingSize.width, width + 0.5, "the card is wider than the page at \(size.width)")
            XCTAssertGreaterThan(page.hosting.fittingSize.height, 100, "\(size.width): the card is drawn")
        }
    }
}
