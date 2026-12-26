import XCTest
@testable import NotchSixty

/// E37 S4c: the measurement aggregate's device offset: the stored record, the measurement through the dual-input targeted
/// bridge at the eight rates (G19), cable refusals, the E8 S15 planner's correction of split-device Lab captures and the
/// "Measure for Lab" step of the offset sheet.
@MainActor
final class AggregateOffsetTests: XCTestCase {
    private nonisolated static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    private func aggregateRecord(offset: Double = 0.0015, rate: Double = 48_000) -> AggregateOffsetRecord {
        AggregateOffsetRecord(
            referenceUID: "dev", deviceUID: "sat", sampleRate: rate, offsetSeconds: offset, spreadFrames: 0.2,
            measuredAt: Date(timeIntervalSince1970: 2_000))
    }

    // MARK: The stored record

    func testRecordRoundTripsAndATableWithoutOneEncodesAsBefore() throws {
        var table = DeviceOffsetTable()
        let before = try JSONEncoder().encode(table)
        XCTAssertFalse(String(decoding: before, as: UTF8.self).contains("aggregateRecords"))
        table.storeAggregate(aggregateRecord())
        let decoded = try JSONDecoder().decode(DeviceOffsetTable.self, from: JSONEncoder().encode(table))
        XCTAssertEqual(decoded, table)
        XCTAssertEqual(try JSONDecoder().decode(DeviceOffsetTable.self, from: before), DeviceOffsetTable())
    }

    func testLookupIsPerClockDeviceAndPerRate() {
        var table = DeviceOffsetTable()
        table.storeAggregate(aggregateRecord(offset: 0.0015))
        XCTAssertEqual(table.aggregateOffsetSeconds(referenceUID: "dev", deviceUID: "sat", sampleRate: 48_000), 0.0015)
        XCTAssertNil(table.aggregateOffsetSeconds(referenceUID: "sat", deviceUID: "dev", sampleRate: 48_000),
                     "another clock device is another aggregate; never negated")
        XCTAssertEqual(table.aggregateOffsetSeconds(referenceUID: "dev", deviceUID: "dev", sampleRate: 96_000), 0)
        XCTAssertNil(table.aggregateOffsetSeconds(referenceUID: "dev", deviceUID: "sat", sampleRate: 96_000))
        XCTAssertNil(table.aggregateOffsetSeconds(referenceUID: "dev", deviceUID: "other", sampleRate: 48_000))
        // The other clock device is its own record; a new measurement of the same one replaces it.
        var reversed = aggregateRecord(offset: 0.002)
        (reversed.referenceUID, reversed.deviceUID) = ("sat", "dev")
        table.storeAggregate(reversed)
        table.storeAggregate(aggregateRecord(offset: 0.0016))
        XCTAssertEqual(table.aggregateRecords?.count, 2)
        XCTAssertEqual(table.aggregateOffsetSeconds(referenceUID: "dev", deviceUID: "sat", sampleRate: 48_000), 0.0016)
        XCTAssertEqual(table.aggregateOffsetSeconds(referenceUID: "sat", deviceUID: "dev", sampleRate: 48_000), 0.002)
    }

    // MARK: The measurement (G19: the aggregate case on the reference transport)

    private nonisolated func measure(
        rate: Double, offset: Double, cabling: ReferenceLoopbackTransport.Cabling = .straight,
        onTransport: @escaping @Sendable (ReferenceLoopbackTransport) -> Void = { _ in }
    ) async throws -> AggregateOffsetMeasurement {
        try await AggregateOffsetMeasurer.measure(
            sampleRate: rate, masterChannel: 6, satelliteChannel: 10, inputChannelA: 0, inputChannelB: 1,
            masterName: "Main DAC", satelliteName: "Sub DAC",
            makeTransport: { program, a, b, master, satellite in
                XCTAssertEqual(master, 6)
                XCTAssertEqual(satellite.outputChannelIndex, 10)
                XCTAssertEqual(satellite.startFrame, program.leadInFrames)
                let transport = try ReferenceLoopbackTransport(
                    program: program, inputChannelA: a, inputChannelB: b, masterChannel: master, satelliteProgram: satellite,
                    offsetSeconds: offset, cabling: cabling)
                onTransport(transport)
                return transport
            })
    }

    nonisolated func testSyntheticAggregateOffsetIsRecoveredWithinOneSampleAtEveryRate() async throws {
        for rate in Self.rates {
            for offset in [0.0015, -0.000437, 0.0000123] {
                let result = try await measure(rate: rate, offset: offset)
                XCTAssertEqual(result.offsetSeconds * rate, offset * rate, accuracy: 1, "offset \(offset) at \(rate)")
                XCTAssertEqual(result.repeats, ClockOffsetMeasurer.defaultRepeats)
                XCTAssertLessThan(result.spreadFrames, 1, "rate \(rate)")
            }
        }
    }

    nonisolated func testSwappedAndUnpluggedCablesAreRefusedByName() async {
        // Written while `measure` runs and read only after it has thrown.
        nonisolated(unsafe) var lastTransport: ReferenceLoopbackTransport?
        do {
            _ = try await measure(rate: 48_000, offset: 0.001, cabling: .swapped, onTransport: { lastTransport = $0 })
            XCTFail("swapped cables measured")
        } catch {
            XCTAssertEqual(error as? ClockOffsetMeasurementError, .cableWrongInput(device: "Main DAC"))
            XCTAssertEqual(lastTransport?.cancelled, true, "a refused pass cancels its transport")
        }
        do {
            _ = try await measure(rate: 96_000, offset: 0.001, cabling: .satelliteUnplugged)
            XCTFail("unplugged cable measured")
        } catch {
            XCTAssertEqual(error as? ClockOffsetMeasurementError, .cableNoSignal(device: "Sub DAC"))
        }
    }

    nonisolated func testTheSameChannelForBothCablesIsRefusedBeforeATransportIsMade() async {
        let made = Guarded(false)
        do {
            _ = try await AggregateOffsetMeasurer.measure(
                sampleRate: 48_000, masterChannel: 3, satelliteChannel: 3, inputChannelA: 0, inputChannelB: 1,
                masterName: "A", satelliteName: "B", makeTransport: { _, _, _, _, _ in
                    made.update { $0 = true }
                    throw ClockOffsetMeasurementError.noProbe
                })
            XCTFail("measured")
        } catch {
            XCTAssertFalse(made.value)
        }
    }

    // MARK: The planner (S4c test: split speaker matches the unsplit one)

    private func ep(_ device: String, _ i: UInt32) -> PhysicalOutputEndpoint {
        PhysicalOutputEndpoint(deviceUID: device, channelIndex: i)
    }

    private func speaker(rate: Double, split: Bool) -> RoutedSpeaker {
        let m = SpeakerRoutingEditorModel(context: SpeakerRoutingContext(programLanes: 2, subwoofers: 0, sampleRate: rate))
        XCTAssertTrue(m.applyTemplate(
            .twoWay,
            mains: [.init(lane: 0, name: "Left", endpoints: [ep("dev", 0), ep(split ? "sat" : "dev", split ? 0 : 1)]),
                    .init(lane: 1, name: "Right", endpoints: [ep("dev", 2), ep("dev", 3)])],
            crossoverHz: [2_000]))
        return m.configuration.speakers[0]
    }

    private func measured(
        _ way: RoutedWay, rate: Double, arrival: Double, reference: String?
    ) throws -> SpeakerRoutingAlignmentMeasurement {
        let top = min(20_000, 0.45 * rate)
        let grid = (0..<240).map { 100 * pow(top / 100, Double($0) / 239) }
        var mag: [Double] = [], phase: [Double] = []
        var previous = 0.0
        for hz in grid {
            var re = 1.0, im = 0.0
            for (spec, hp) in [(way.highPass, true), (way.lowPass, false)] {
                guard let spec else { continue }
                let r = try CrossoverCore.design(spec, highPass: hp, sampleRate: rate).response(atHz: hz)
                (re, im) = (re * r.re - im * r.im, re * r.im + im * r.re)
            }
            mag.append(20 * log10(max((re * re + im * im).squareRoot(), 1e-9)))
            var p = atan2(im, re)
            while p - previous > .pi { p -= 2 * .pi }
            while p - previous < -.pi { p += 2 * .pi }
            previous = p
            phase.append(p)
        }
        return SpeakerRoutingAlignmentMeasurement(
            wayID: way.id,
            response: CrossoverCore.AlignmentResponse(
                frequenciesHz: grid, magnitudeDB: mag, phaseRadians: phase, arrivalSeconds: arrival),
            sampleRate: rate, deviceUID: way.endpoint.deviceUID, aggregateReferenceUID: reference)
    }

    /// The low way on the aggregate's reference ("dev"), the high way 0.3 ms later acoustically; split, the high way plays
    /// from "sat", whose aggregate offset adds `aggregate` to its capture.
    private func plans(
        rate: Double, aggregate: Double, table: DeviceOffsetTable?
    ) throws -> (unsplit: SpeakerRoutingAlignmentPlan, split: SpeakerRoutingAlignmentPlan, highID: UUID) {
        let one = speaker(rate: rate, split: false), two = speaker(rate: rate, split: true)
        let oneWays = SpeakerRoutingAlignmentPlanner.orderedWays(one), twoWays = SpeakerRoutingAlignmentPlanner.orderedWays(two)
        var planner = SpeakerRoutingAlignmentPlanner()
        planner.aggregateOffsets = table
        let unsplit = try planner.plan(speaker: one, measurements: [
            oneWays[0].id: measured(oneWays[0], rate: rate, arrival: 0.002, reference: "dev"),
            oneWays[1].id: measured(oneWays[1], rate: rate, arrival: 0.0023, reference: "dev"),
        ])
        let split = try planner.plan(speaker: two, measurements: [
            twoWays[0].id: measured(twoWays[0], rate: rate, arrival: 0.002, reference: "dev"),
            twoWays[1].id: measured(twoWays[1], rate: rate, arrival: 0.0023 + aggregate, reference: "dev"),
        ])
        return (unsplit, split, twoWays[1].id)
    }

    func testASpeakerSplitOverTwoDevicesGetsTheUnsplitSuggestionAtEveryRate() throws {
        for rate in Self.rates {
            var table = DeviceOffsetTable()
            table.storeAggregate(aggregateRecord(offset: 0.0015, rate: rate))
            let p = try plans(rate: rate, aggregate: 0.0015, table: table)
            XCTAssertEqual(p.unsplit.changes.count, p.split.changes.count)
            for (u, s) in zip(p.unsplit.changes, p.split.changes) {
                XCTAssertEqual(u.after.delayMilliseconds, s.after.delayMilliseconds, accuracy: 0.02, "rate \(rate)")
                XCTAssertEqual(u.after.polarityInverted, s.after.polarityInverted, "rate \(rate)")
                XCTAssertEqual(u.after.trimDB, s.after.trimDB, accuracy: 0.05, "rate \(rate)")
            }
            XCTAssertEqual(p.split.aggregateShiftsSeconds, [p.highID: 0.0015], "rate \(rate)")
            XCTAssertTrue(p.unsplit.aggregateShiftsSeconds.isEmpty)
            XCTAssertFalse(p.split.warnings.contains { $0.contains("different devices") || $0.contains("offset is missing") },
                           "\(p.split.warnings)")
        }
    }

    func testASplitCaptureWithNoRecordIsNamedAndFlagOffIsUnchanged() throws {
        let missing = try plans(rate: 48_000, aggregate: 0.0015, table: DeviceOffsetTable())
        XCTAssertTrue(missing.split.warnings.contains { $0.contains("offset is missing") }, "\(missing.split.warnings)")
        XCTAssertTrue(missing.split.warnings.contains { $0.contains("different devices") }, "\(missing.split.warnings)")
        XCTAssertTrue(missing.split.aggregateShiftsSeconds.isEmpty)

        // Flag off: no table, no correction, the S15 warning only.
        let off = try plans(rate: 48_000, aggregate: 0.0015, table: nil)
        XCTAssertTrue(off.split.aggregateShiftsSeconds.isEmpty)
        XCTAssertFalse(off.split.warnings.contains { $0.contains("offset is missing") })
        XCTAssertTrue(off.split.warnings.contains { $0.contains("different devices") })
        let delays = off.split.changes.map(\.after.delayMilliseconds)
        XCTAssertEqual(abs(delays[0] - delays[1]), 1.8, accuracy: 0.02, "the uncorrected capture keeps the 1.5 ms")

        // A capture from before S4c carries no aggregate reference: named too, never guessed.
        var table = DeviceOffsetTable()
        table.storeAggregate(aggregateRecord())
        let two = speaker(rate: 48_000, split: true)
        let ways = SpeakerRoutingAlignmentPlanner.orderedWays(two)
        var planner = SpeakerRoutingAlignmentPlanner()
        planner.aggregateOffsets = table
        let old = try planner.plan(speaker: two, measurements: [
            ways[0].id: measured(ways[0], rate: 48_000, arrival: 0.002, reference: nil),
            ways[1].id: measured(ways[1], rate: 48_000, arrival: 0.0038, reference: nil),
        ])
        XCTAssertTrue(old.warnings.contains { $0.contains("offset is missing") }, "\(old.warnings)")
    }

    // MARK: The sheet's "Measure for Lab" step

    private func sheet(
        aggregate: ((DeviceOffsetLoopbackSetup, Bool) async throws -> AggregateOffsetRecord)?
    ) -> ClockOffsetSheetModel {
        ClockOffsetSheetModel(
            masterUID: "dev", masterName: "Main DAC", satelliteUID: "sat", satelliteName: "Sub DAC", masterRate: 48_000,
            inputs: [AudioInputDevice(
                deviceID: 7, uid: "iface", name: "Interface", nominalSampleRate: 48_000,
                availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], inputChannelCount: 2)],
            choices: [
                "dev": ClockOffsetCableChoices(spare: [6, 7], borrowed: [0, 1]),
                "sat": ClockOffsetCableChoices(spare: [2], borrowed: [0, 1]),
            ],
            stored: nil,
            perform: { _, _ in
                ClockOffsetOutcome(record: DeviceOffsetRecord(
                    masterUID: "dev", masterRate: 48_000, satelliteUID: "sat", satelliteRate: 48_000, residualSeconds: 0.001,
                    spreadMasterFrames: 0.1, measuredAt: Date()), masterSeconds: 0.005, satelliteSeconds: 0.006)
            },
            performAggregate: aggregate)
    }

    func testLabStepRunsAfterTheSatelliteOffsetAndNamesTheLaterDevice() async {
        var calls = 0
        let record = aggregateRecord(offset: 0.0015)
        let m = sheet { _, _ in
            calls += 1
            return record
        }
        XCTAssertTrue(m.hasAggregateStep)
        XCTAssertFalse(m.canMeasureAggregate, "the satellite offset comes first")
        await m.measureAggregate()
        XCTAssertEqual(calls, 0)
        await m.measure()
        XCTAssertTrue(m.canMeasureAggregate)
        await m.measureAggregate()
        XCTAssertEqual(calls, 1)
        guard case .done(let text) = m.aggregatePhase else { return XCTFail("\(m.aggregatePhase)") }
        XCTAssertTrue(text.hasPrefix(
            "Through the measurement path Sub DAC plays 1.500 ms (72.0 samples at 48.0 kHz) later than Main DAC."), text)
        XCTAssertTrue(text.contains("Playback stops"), text)
        m.reset()
        XCTAssertEqual(m.aggregatePhase, .setup)
    }

    func testLabStepRefusalIsShownAndNoStepWithoutAnAggregateMeasurer() async {
        let m = sheet { _, _ in throw ClockOffsetMeasurementError.cableWrongInput(device: "Sub DAC") }
        await m.measure()
        await m.measureAggregate()
        guard case .failed(let text) = m.aggregatePhase else { return XCTFail("\(m.aggregatePhase)") }
        XCTAssertTrue(text.contains("Sub DAC"), text)
        let none = sheet(aggregate: nil)
        await none.measure()
        XCTAssertFalse(none.hasAggregateStep)
        XCTAssertFalse(none.canMeasureAggregate)
    }

    func testSheetWithTheLabStepFitsBothScreenSizes() async {
        let record = aggregateRecord()
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            let m = sheet { _, _ in record }
            await m.measure()
            await m.measureAggregate()
            let page = HostedPage(
                ProductionClockOffsetSheet(model: m, onClose: {}).frame(width: 560), size: CGSize(width: 560, height: size.height))
            page.settle(0.5)
            for control in page.controls {
                let frame = page.hosting.convert(control.view.bounds, from: control.view)
                XCTAssertLessThanOrEqual(frame.maxX, 560.5, "a control extends past the sheet at \(size.width): \(frame)")
            }
            XCTAssertLessThanOrEqual(page.hosting.fittingSize.width, 560.5)
        }
    }
}
