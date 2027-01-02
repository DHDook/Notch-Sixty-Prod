import AppKit
import XCTest
@testable import NotchSixty

/// E39 S3 (`e39.multi-dac`): the Output Routing page's Connections part. Each validation case blocks Apply with its
/// reason, an applied edit survives the store round trip Full setup reads, G9 per-way pickers, G4 old routing, and the
/// page fits 1,280 x 800 and 1,920 x 1,000.
@MainActor
final class OutputConnectionsTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    private func device(_ uid: String, channels: UInt32 = 4, rates: [Double]? = nil) -> AudioOutputDevice {
        AudioOutputDevice(
            deviceID: 0, uid: uid, name: "Device \(uid)", nominalSampleRate: 48_000,
            availableSampleRateRanges: (rates ?? Self.rates).map { AudioSampleRateRange(minimum: $0, maximum: $0) },
            outputChannelCount: channels, clockDomain: 0)
    }

    private func ep(_ uid: String, _ channel: UInt32) -> PhysicalOutputEndpoint {
        PhysicalOutputEndpoint(deviceUID: uid, channelIndex: channel)
    }

    private final class Store {
        var document: OutputSetupDocument?
        var writes = 0
        init(_ document: OutputSetupDocument?) { self.document = document }
    }

    private func makeModel(
        _ store: Store, devices: [AudioOutputDevice], legacy: LegacyRoutingNotice? = nil
    ) -> OutputRoutingPageModel {
        let model = OutputRoutingPageModel(
            load: { store.document }, store: { store.document = $0; store.writes += 1 }, legacy: { legacy })
        model.reload(devices: devices)
        return model
    }

    /// A and B (4 channels each); a 2-way Left on A 1-2 and a full-range Right on B 1.
    private func wiredModel(devices: [AudioOutputDevice]? = nil) -> (OutputRoutingPageModel, Store) {
        let devices = devices ?? [device("A"), device("B")]
        let document = OutputSetupDocument(
            group: OutputGroup(single: OutputGroupMember(deviceUID: "A", detectedChannelCount: 4, channelsInUse: 4)),
            arrangement: nil, routing: nil, groupSource: .selectedOutput)
        let store = Store(document)
        let model = makeModel(store, devices: devices)
        model.addDevice("B")
        model.addSpeaker(type: .twoWay, position: .left)
        model.addSpeaker(type: .fullRange, position: .right, endpoints: [ep("B", 0)])
        XCTAssertNil(model.errorText)
        return (model, store)
    }

    private func wayID(_ model: OutputRoutingPageModel, _ index: Int) -> UUID { model.wiringRows[index].id }

    // MARK: Validation blocks Apply with its reason

    func testDuplicateChannelBlocksApplyWithItsReason() {
        let (model, store) = wiredModel()
        let before = store.document
        model.setWayDevice(wayID(model, 2), deviceUID: "A")
        model.setWayChannel(wayID(model, 2), channelIndex: 0)
        let issue = model.connectionIssues.first { $0.kind == .duplicate }
        XCTAssertNotNil(issue)
        XCTAssertTrue(issue?.text.contains("channel 1 of Device A") == true, issue?.text ?? "")
        XCTAssertFalse(model.canApplyConnections)
        model.applyConnections()
        XCTAssertEqual(model.errorText, model.connectionIssues.first?.text)
        XCTAssertEqual(store.document, before)
    }

    func testChannelPastTheCountBlocksApply() {
        let (model, store) = wiredModel()
        let before = store.document
        model.setWayChannel(wayID(model, 0), channelIndex: 7)
        let issue = model.connectionIssues.first { $0.kind == .pastChannels }
        XCTAssertTrue(issue?.text.contains("past the 4 channels in use") == true, issue?.text ?? "")
        model.applyConnections()
        XCTAssertNotNil(model.errorText)
        XCTAssertEqual(store.document, before)
    }

    func testUnconnectedDeviceBlocksApply() {
        let (model, _) = wiredModel()
        model.setWayChannel(wayID(model, 0), channelIndex: 3)
        XCTAssertTrue(model.canApplyConnections)
        model.reload(devices: [device("A")])  // B unplugged
        let issue = model.connectionIssues.first { $0.kind == .unconnected }
        XCTAssertTrue(issue?.text.contains("Device B") == true || issue?.text.contains("B is not plugged in") == true, issue?.text ?? "")
        XCTAssertFalse(model.canApplyConnections)
    }

    func testNoCommonRateBlocksApply() {
        let (model, _) = wiredModel(devices: [device("A", rates: [44_100, 88_200]), device("B", rates: [48_000, 96_000])])
        model.setWayChannel(wayID(model, 0), channelIndex: 3)
        XCTAssertTrue(model.connectionIssues.contains { $0.kind == .noCommonRate })
        XCTAssertFalse(model.canApplyConnections)
        model.applyConnections()
        XCTAssertNotNil(model.errorText)
    }

    // MARK: Apply, round trip, matrix

    func testApplyStoresTheWiringAndFullSetupReadsTheSame() throws {
        let (model, store) = wiredModel()
        let id = wayID(model, 2)
        model.setWayDevice(id, deviceUID: "A")
        XCTAssertEqual(model.endpoint(ofWay: id), ep("A", 2), "the first free channel of the new device")
        XCTAssertTrue(model.hasUnappliedConnections)
        XCTAssertTrue(model.connectionIssues.isEmpty)
        let writes = store.writes
        model.applyConnections()
        XCTAssertNil(model.errorText)
        XCTAssertEqual(store.writes, writes + 1)
        XCTAssertFalse(model.hasUnappliedConnections)
        let stored = try XCTUnwrap(store.document)
        XCTAssertEqual(stored.routing?.speakers.flatMap(\.ways).map(\.endpoint), [ep("A", 0), ep("A", 1), ep("A", 2)])
        // Encode as the profile would and decode again: what Full setup reads.
        var state = PlaybackSystemState()
        state.associatedOutputUID = "A"
        let decoded = try JSONDecoder().decode(
            PlaybackSystemState.self, from: JSONEncoder().encode(stored.apply(to: state)))
        let reread = try XCTUnwrap(OutputSetupDocument(state: decoded))
        XCTAssertEqual(reread.routing?.speakers, stored.routing?.speakers)
        XCTAssertEqual(reread.group.deviceUIDs, ["A", "B"])
        XCTAssertEqual(OutputConnections.rows(routing: reread.routing, devices: []).map(\.endpoint), [ep("A", 0), ep("A", 1), ep("A", 2)])
    }

    func testMovingAWayMovesItsMatrixOutputAndSwapsAreSafe() throws {
        let (model, _) = wiredModel()
        var routing = try XCTUnwrap(model.document?.routing)
        routing.matrix = [RoutingMatrixEntry(source: .program(1), output: ep("B", 0), gain: 1)]
        let moved = OutputConnections.applying([routing.speakers[1].ways[0].id: ep("A", 3)], to: routing)
        XCTAssertEqual(moved.matrix.first?.output, ep("A", 3))
        let swap = OutputConnections.applying(
            [routing.speakers[0].ways[0].id: ep("A", 1), routing.speakers[0].ways[1].id: ep("A", 0)], to: routing)
        XCTAssertEqual(swap.speakers[0].ways.map(\.endpoint), [ep("A", 1), ep("A", 0)])
        XCTAssertTrue(OutputConnections.issues(group: model.group!, routing: swap, devices: [device("A"), device("B")]).isEmpty)
    }

    func testDiscardDropsEditsAndWiringListAndDiagramShowTheEdit() {
        let (model, _) = wiredModel()
        let id = wayID(model, 0)
        model.setWayChannel(id, channelIndex: 3)
        XCTAssertEqual(model.diagram.first { $0.uid == "A" }?.slots.last?.label, "Left · Left Low")
        model.discardConnections()
        XCTAssertFalse(model.hasUnappliedConnections)
        XCTAssertNil(model.diagram.first { $0.uid == "A" }?.slots.last?.label)
        XCTAssertEqual(model.wiringRows.count, 3)
        XCTAssertEqual(model.diagram.map(\.uid), ["A", "B"])
    }

    // MARK: G9

    func testPickedOutputsPlaceANewSpeakerAndTakenOrForeignOutputsAreRefused() {
        let (model, _) = wiredModel()
        XCTAssertEqual(model.defaultEndpoints(wayCount: 2), [ep("A", 2), ep("A", 3)])
        model.addSpeaker(type: .subwoofer, position: .sub, endpoints: [ep("B", 3)])
        XCTAssertNil(model.errorText)
        XCTAssertEqual(model.wiringRows.last?.endpoint, ep("B", 3))
        model.addSpeaker(type: .fullRange, position: .center, endpoints: [ep("A", 0)])
        XCTAssertEqual(model.errorText, OutputSpeakerBuildError.endpointTaken(ep("A", 0)).errorDescription)
        model.addSpeaker(type: .fullRange, position: .center, endpoints: [ep("Z", 0)])
        XCTAssertEqual(model.errorText, OutputSpeakerBuildError.endpointOutsideGroup(ep("Z", 0)).errorDescription)
        XCTAssertEqual(model.wiringRows.count, 4)
    }

    // MARK: G4

    private func legacyRouting(mode: Bool) -> (MultiOutputRoutingConfiguration, BassManagementConfiguration) {
        let routing = MultiOutputRoutingConfiguration(enabled: true, routes: [
            SpeakerOutputRoute(name: "", bus: .leftFullRange, destination: ep("A", 0)),
            SpeakerOutputRoute(name: "", bus: .rightFullRange, destination: ep("A", 1)),
            SpeakerOutputRoute(name: "", bus: .subMono, destination: ep("B", 0)),
        ])
        var bass = BassManagementConfiguration()
        if mode {
            bass.enabled = true
            bass.physicalOutputMode = .mainsSub
        }
        return (routing, bass)
    }

    func testLegacyRoutingWithoutACrossoverModeIsShownAndRebuilt() throws {
        let (routing, bass) = legacyRouting(mode: false)
        let notice = try XCTUnwrap(LegacyRoutingNotice.make(routing: routing, bassManagement: bass, driverProcessing: nil))
        XCTAssertEqual(notice.routes.count, 3)
        // With a crossover mode E8 imports it, so there is nothing to show.
        let (_, withMode) = legacyRouting(mode: true)
        XCTAssertNil(LegacyRoutingNotice.make(routing: routing, bassManagement: withMode, driverProcessing: nil))
        XCTAssertNil(LegacyRoutingNotice.make(routing: nil, bassManagement: bass, driverProcessing: nil))

        let document = OutputSetupDocument(
            group: OutputGroup(single: OutputGroupMember(deviceUID: "A", detectedChannelCount: 4, channelsInUse: 2)),
            arrangement: nil, routing: nil, groupSource: .selectedOutput)
        let store = Store(document)
        let model = makeModel(store, devices: [device("A"), device("B")], legacy: notice)
        XCTAssertEqual(model.legacyNotice, notice, "the old destinations are not in the group yet")
        XCTAssertEqual(model.group?.deviceUIDs, ["A"])
        model.rebuildFromLegacyRouting()
        XCTAssertNil(model.errorText)
        XCTAssertEqual(model.group?.deviceUIDs, ["A", "B"])
        XCTAssertEqual(model.speakerRows.map(\.name), ["Left", "Right", "Sub 1"])
        XCTAssertEqual(model.wiringRows.map(\.endpoint), [ep("A", 0), ep("A", 1), ep("B", 0)])
        XCTAssertNil(model.legacyNotice, "every old output is wired now")
        XCTAssertTrue(model.connectionIssues.isEmpty)
    }

    /// E36 S14 (G92): a lone old Low, Mid or High output is not taken for a full-range speaker until the user says so;
    /// the highs beside an old subwoofer output still are.
    func testARebuiltLoneBandIsUnconfirmedUntilNamedAndAMainsAndSubSplitIsNot() throws {
        for bus: SpeakerOutputBus in [.leftLow, .leftMid, .leftHigh] {
            for mainsSub in [false, true] {
                var (routing, bass) = legacyRouting(mode: mainsSub)
                bass.enabled = false
                routing.routes[0].bus = bus
                routing.routes[1].bus = .rightFullRange
                let notice = try XCTUnwrap(LegacyRoutingNotice.make(
                    routing: routing, bassManagement: bass, driverProcessing: nil, reason: "kept"))
                let rebuilt = try notice.rebuiltSpeakers()
                var configuration = SpeakerRoutingConfiguration(enabled: true, speakers: rebuilt.speakers)
                let left = try XCTUnwrap(configuration.speakers.firstIndex { $0.ways[0].endpoint == ep("A", 0) })
                let isMains = mainsSub && bus == .leftHigh
                let kinds = ActiveSpeakerFailsafe.separateDriverKinds(configuration)
                XCTAssertEqual(kinds["A"], isMains ? nil : .unconfirmed, "\(bus) \(mainsSub)")
                XCTAssertEqual(configuration.speakers[left].ways[0].rebuiltFromOutput, isMains ? nil : bus)
                XCTAssertEqual(rebuilt.notes.contains { $0.contains("Name its driver") }, !isMains, "\(rebuilt.notes)")

                configuration.speakers[left].ways[0].confirmDriverType(as: .fullRange)
                XCTAssertNil(ActiveSpeakerFailsafe.separateDriverKinds(configuration)["A"], "\(bus) \(mainsSub)")
            }
        }
    }

    // MARK: G11

    func testRebuildCarriesEachWaysDriverSettingsAndNamesWhatItCannot() throws {
        let (routing, bass) = legacyRouting(mode: false)
        var left = SpeakerDriverBusProcessingConfiguration(bus: .leftFullRange, trimDB: -3, polarityInverted: true, delayMilliseconds: 2)
        left.eqBands = [EQBand(type: .peaking, frequencyHz: 300, gainDB: -4, q: 2), EQBand(type: .notch, frequencyHz: 50, gainDB: 0, q: 5)]
        left.limiterEnabled = true
        left.limiterThresholdDBFS = -10 // below the full-range default of -6
        var sub = SpeakerDriverBusProcessingConfiguration(bus: .subMono, trimDB: -5)
        sub.limiterEnabled = true
        sub.limiterThresholdDBFS = -1 // above the subwoofer default of -3
        let notice = try XCTUnwrap(LegacyRoutingNotice.make(
            routing: routing, bassManagement: bass, driverProcessing: SpeakerDriverProcessingConfiguration(buses: [left, sub])))
        let store = Store(OutputSetupDocument(
            group: OutputGroup(single: OutputGroupMember(deviceUID: "A", detectedChannelCount: 4, channelsInUse: 2)),
            arrangement: nil, routing: nil, groupSource: .selectedOutput))
        let model = makeModel(store, devices: [device("A"), device("B")], legacy: notice)
        model.rebuildFromLegacyRouting()
        XCTAssertNil(model.errorText)
        let speakers = try XCTUnwrap(store.document?.routing).speakers
        XCTAssertEqual(speakers.count, 3)
        let way = speakers[0].ways[0]
        XCTAssertEqual(way.trimDB, -3)
        XCTAssertTrue(way.polarityInverted)
        XCTAssertEqual(way.delayMilliseconds, 2)
        XCTAssertTrue(way.eq.contains(RoutingEQSection(type: 0, frequencyHz: 300, gainDB: -4, q: 2)))
        XCTAssertEqual(way.limiter?.ceilingDB, -10)
        XCTAssertEqual(speakers[1].ways[0].trimDB, 0)
        XCTAssertEqual(speakers[2].ways[0].trimDB, -5)
        XCTAssertEqual(speakers[2].ways[0].limiter?.ceilingDB, -3, "the driver's protection is never loosened")
        XCTAssertEqual(model.rebuildNotes.count, way.eq.count == 2 ? 0 : 1, "\(model.rebuildNotes)")

        // A limiter lower than a way allows would be loosened: nothing is rebuilt, with the reason.
        left.limiterThresholdDBFS = -28
        let low = try XCTUnwrap(LegacyRoutingNotice.make(
            routing: routing, bassManagement: bass, driverProcessing: SpeakerDriverProcessingConfiguration(buses: [left])))
        XCTAssertThrowsError(try low.rebuiltSpeakers()) {
            XCTAssertTrue($0.localizedDescription.contains("limiter threshold"), $0.localizedDescription)
        }
    }

    func testALoneHighRouteIsRebuiltAsAGuessAndNeverMeasured() throws {
        var (routing, bass) = legacyRouting(mode: false)
        let index = try XCTUnwrap(routing.routes.firstIndex { $0.bus == .leftFullRange })
        for bus in [SpeakerOutputBus.leftHigh, .leftMid, .leftLow] {
            routing.routes[index].bus = bus
            let rebuilt = try XCTUnwrap(LegacyRoutingNotice.make(
                routing: routing, bassManagement: bass, driverProcessing: nil)).rebuiltSpeakers()
            XCTAssertEqual(rebuilt.speakers[0].ways[0].roleInferred, true, "\(bus)")
            XCTAssertNotEqual(rebuilt.speakers[1].ways[0].roleInferred, true, "a full-range route is what it says")
            XCTAssertEqual(rebuilt.notes.count, 1)
            XCTAssertThrowsError(try OutputGroupMeasurement.measuredWay(rebuilt.speakers[0]))
            XCTAssertNoThrow(try OutputGroupMeasurement.measuredWay(rebuilt.speakers[1]))
        }
    }

    func testRebuildNamesARouteThatHasNoWay() throws {
        var (routing, bass) = legacyRouting(mode: false)
        routing.routes.append(SpeakerOutputRoute(name: "Spare", bus: .leftFullRange, destination: ep("B", 1)))
        let notice = try XCTUnwrap(LegacyRoutingNotice.make(routing: routing, bassManagement: bass, driverProcessing: nil))
        let rebuilt = try notice.rebuiltSpeakers()
        XCTAssertEqual(rebuilt.speakers.count, 3)
        XCTAssertEqual(rebuilt.notes.count, 1)
        XCTAssertTrue(rebuilt.notes[0].contains("Spare"), rebuilt.notes[0])
    }

    // MARK: E36 S12 rebuild of an old crossover

    private func oldCrossover(
        _ mode: SpeakerCrossoverMode, _ topology: CrossoverTopology, lower: Double, upper: Double,
        driver: SpeakerDriverProcessingConfiguration? = nil
    ) throws -> LegacyRoutingNotice {
        let buses: [SpeakerOutputBus] = mode == .triAmp
            ? [.leftLow, .leftMid, .leftHigh] : [.leftLow, .leftHigh]
        let routing = MultiOutputRoutingConfiguration(enabled: true, routes: buses.enumerated().map {
            SpeakerOutputRoute(name: "", bus: $0.element, destination: ep("A", UInt32($0.offset)))
        })
        var bass = BassManagementConfiguration()
        bass.enabled = true
        bass.physicalOutputMode = mode
        bass.topology = topology
        bass.upperTopology = topology
        bass.frequencyHz = lower
        bass.upperFrequencyHz = mode == .triAmp ? upper : nil
        return try XCTUnwrap(LegacyRoutingNotice.make(
            routing: routing, bassManagement: bass, driverProcessing: driver, reason: "a test"))
    }

    private func corner(_ way: RoutedWay) -> Double? {
        way.highPass.map { max($0.cornerHz, way.eq.filter { $0.type == 4 }.map(\.frequencyHz).max() ?? 0) }
    }

    func testARebuildRaisesOnlyTheCornerADriverCannotTake() throws {
        let rebuilt = try oldCrossover(.triAmp, .linkwitzRiley24, lower: 150, upper: 5_000).rebuiltSpeakers()
        let ways = rebuilt.speakers[0].ways
        XCTAssertEqual(ways[0].lowPass?.cornerHz, 200)
        XCTAssertEqual(ways[1].highPass?.cornerHz, 200)
        XCTAssertEqual(ways[1].lowPass?.cornerHz, 5_000)
        XCTAssertEqual(corner(ways[2]), 5_000, "the tweeter keeps its corner")
        XCTAssertEqual(rebuilt.notes.count, 1, "\(rebuilt.notes)")
        XCTAssertTrue(rebuilt.notes[0].contains("150 Hz") && rebuilt.notes[0].contains("200 Hz"), rebuilt.notes[0])
    }

    func testARebuildNeverLowersOrSoftensAHighPass() throws {
        for mode in [SpeakerCrossoverMode.biAmp, .triAmp] {
            for topology in CrossoverTopology.allCases {
                for lower in [80.0, 150, 200, 400, 1_200, 2_500] {
                    for upper in [1_000.0, 3_000, 5_000, 9_000] where mode != .triAmp || upper > lower {
                        if mode == .biAmp && upper != 3_000 { continue }
                        let label = "\(mode) \(topology) \(lower)/\(upper)"
                        let ways = try oldCrossover(mode, topology, lower: lower, upper: upper)
                            .rebuiltSpeakers().speakers[0].ways
                        let order = topology == .linkwitzRiley24 ? 4 : 8
                        let old = mode == .triAmp ? [lower, upper] : [lower]
                        for (index, wanted) in old.enumerated() {
                            let way = ways[index + 1]
                            XCTAssertGreaterThanOrEqual(try XCTUnwrap(corner(way), label), wanted, label)
                            XCTAssertGreaterThanOrEqual(try XCTUnwrap(way.highPass, label).order, order, label)
                            // The way below hands over exactly where this one starts.
                            XCTAssertEqual(ways[index].lowPass?.cornerHz, corner(way), label)
                            XCTAssertEqual(ways[index].lowPass?.order, order, label)
                        }
                    }
                }
            }
        }
    }

    func testARebuildSaysWhenItCannotKeepAnEQDesign() throws {
        var high = SpeakerDriverBusProcessingConfiguration(bus: .leftHigh)
        high.eqBands = [EQBand(type: .peaking, frequencyHz: 9_000, gainDB: -4, q: 2, constantQ: true)]
        let rebuilt = try oldCrossover(
            .biAmp, .linkwitzRiley24, lower: 2_000, upper: 3_000,
            driver: SpeakerDriverProcessingConfiguration(buses: [high])).rebuiltSpeakers()
        XCTAssertTrue(rebuilt.notes.contains { $0.contains("constant-Q") && $0.contains("9000 Hz") }, "\(rebuilt.notes)")
    }

    func testTheBannerSaysWhatTheOldRoutingAndARebuildDo() throws {
        let (routing, bass) = legacyRouting(mode: false)
        func notice(_ stored: SpeakerRoutingConfiguration?) throws -> LegacyRoutingNotice {
            try XCTUnwrap(LegacyRoutingNotice.make(
                routing: routing, bassManagement: bass, driverProcessing: nil, reason: "a test", storedSetup: stored))
        }
        let plain = try notice(nil)
        let stored = try notice(SpeakerRoutingConfiguration(speakers: try plain.rebuiltSpeakers().speakers))
        // A stored setup may already wire these outputs, so a refused routing never claims they are unwired.
        XCTAssertFalse(stored.summary { $0 }.contains("not wired"), stored.summary { $0 })
        XCTAssertTrue(stored.summary { $0 }.contains("3 outputs"))
        XCTAssertTrue(stored.rebuildWarning.contains("driver types and safety limits"), stored.rebuildWarning)
        XCTAssertFalse(plain.rebuildWarning.contains("is also stored"), plain.rebuildWarning)
    }

    // MARK: Screen fit

    func testConnectionsFitBothScreenSizes() {
        let devices = (0..<4).map { device("Interface with a rather long device name \($0)", channels: 8) }
        let first = devices[0].uid
        let store = Store(OutputSetupDocument(
            group: OutputGroup(single: OutputGroupMember(deviceUID: first, detectedChannelCount: 8, channelsInUse: 8)),
            arrangement: nil, routing: nil, groupSource: .selectedOutput))
        let (routing, bass) = legacyRouting(mode: false)
        let notice = LegacyRoutingNotice.make(routing: routing, bassManagement: bass, driverProcessing: nil)
        let model = makeModel(store, devices: devices, legacy: notice)
        for device in devices.dropFirst() { model.addDevice(device.uid) }
        model.addSpeaker(type: .threeWay, position: .left, name: "A speaker with a long descriptive name")
        model.addSpeaker(type: .threeWay, position: .right)
        model.setWayChannel(model.wiringRows[0].id, channelIndex: 7)
        XCTAssertFalse(model.wiringRows.isEmpty)
        XCTAssertNotNil(model.legacyNotice)
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            let page = HostedPage(ProductionOutputRoutingPage(model: model, devices: devices), size: size)
            var frames: [CGRect] = []
            func walk(_ view: NSView) {
                let frame = view.convert(view.bounds, to: page.hosting)
                if frame.width > 0, frame.height > 0 { frames.append(frame) }
                view.subviews.forEach(walk)
            }
            walk(page.hosting)
            XCTAssertGreaterThan(frames.count, 40, "the page laid out its controls at \(size.width)")
            XCTAssertLessThanOrEqual(frames.map(\.maxX).max() ?? 0, size.width + 0.5, "a view passes the page width at \(size.width)")
            XCTAssertGreaterThanOrEqual(frames.map(\.minX).min() ?? 0, -0.5)
        }
    }
}
