import AppKit
import SwiftUI
import XCTest
@testable import NotchSixty

/// E38 S42 and S44 (G167, G168, G169): the headroom figures cover the app's own Quiet Zone feed, every crossover output and both
/// outputs of a stereo session, and say why when they cannot. Compared with what the graph renders, at the eight standard rates.
@MainActor
final class HeadroomCoverageTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private let block = 512

    private func db(_ linear: Double) -> Double { 20 * log10(max(linear, 1e-10)) }
    private func linear(_ db: Double) -> Double { pow(10, db / 20) }
    private func ep(_ index: Int) -> PhysicalOutputEndpoint { PhysicalOutputEndpoint(deviceUID: "dev", channelIndex: UInt32(index)) }

    private func analyse(_ spec: UnifiedGraphSpec, lanes: Int, trims: [Int: Double] = [:]) -> [OutputHeadroom] {
        HeadroomModel(spec: spec, laneCount: lanes, strict: true, trimsDB: trims).analyse()
    }

    /// Peak of every output over the last 50 ms; `amplitudes` is one tone level per input lane (the rest are silent).
    /// `after` is the length of the render before, so the tone runs on without a jump: a jump has peaks between the samples.
    private func render(_ host: UnifiedGraphHost, rate: Double, hz: Double, seconds: Double = 0.2, after: Double = 0,
                        amplitudes: [Double]) throws -> [Double] {
        let first = Int(rate * after) / block * block
        let blocks = Int(rate * seconds) / block, tail = Int((rate * 0.05 / Double(block)).rounded(.up))
        var peaks = [Double](repeating: 0, count: Int(host.outputChannels))
        for index in 0..<blocks {
            let input = (0..<Int(host.inputChannels)).map { lane -> [Float] in
                let level = lane < amplitudes.count ? amplitudes[lane] : 0
                return (0..<block).map { Float(level * sin(2 * .pi * hz * Double(first + index * block + $0) / rate)) }
            }
            let output = try host.processOffline(input: input, frames: block)
            if index >= blocks - tail {
                for lane in output.indices { peaks[lane] = max(peaks[lane], Double(output[lane].map(abs).max() ?? 0)) }
            }
        }
        return peaks
    }

    // MARK: Quiet Zone feed (G167)

    /// The stereo Quiet Zone graph as the transport session builds it: programme 0 and 1, sources 2 and 3, error lane 4.
    private func fedSpec(rate: Double, volume: Float, authorised: Bool, innerRack: Bool, levelDB: Float = -12) throws -> UnifiedGraphSpec {
        var lane = UnifiedGraphLane()
        lane.outputGain = volume
        var c = UnifiedGraphConfiguration(sampleRate: rate, lanes: [lane, lane])
        c.outputProtection = UnifiedGraphOutputProtection()
        var anc = UnifiedGraphAncActuators(
            actuators: [.init(targetLane: 0, gainDB: levelDB), .init(targetLane: 1, gainDB: levelDB)],
            captureFrames: 4096, hostFed: true, stereoDirect: true)
        anc.authorised = authorised
        anc.feedHasInnerRack = innerRack
        c.ancActuators = anc
        return try c.makeSpec()
    }

    func testALiveQuietZoneFeedShowsAFigureThatMatchesTheRenderedSum() throws {
        for rate in Self.rates {
            for volume: Float in [0, 0.0001, 0.5, 1] {
                let spec = try fedSpec(rate: rate, volume: volume, authorised: true, innerRack: false)
                XCTAssertEqual(spec.stages.filter { $0.kind == N60_STAGE_EXTERNAL.rawValue }.count, 1, "the feed is hosted")
                let results = analyse(spec, lanes: 2)
                let host = try UnifiedGraphHost(spec: spec)
                defer { host.release() }
                // The feed writes the source lanes; with none installed they carry the test's own full-scale stand-in.
                let peaks = try render(host, rate: rate, hz: 1_000, amplitudes: [0.1, 0.1, 0.1, 0.1])
                for side in 0..<2 {
                    XCTAssertTrue(results[side].isComplete, "\(results[side].incomplete) at \(rate)")
                    XCTAssertEqual(results[side].peakGainDB, db(Double(volume) + linear(-12)), accuracy: 0.01, "volume \(volume) at \(rate)")
                    XCTAssertEqual(db(peaks[side] / 0.1), results[side].peakGainDB, accuracy: 0.05, "volume \(volume) at \(rate)")
                    XCTAssertEqual(results[side].acceptsTrim, volume != 0)
                }
            }
        }
    }

    func testARackInsideTheFeedKeepsTheEstimateIncomplete() throws {
        for rate in Self.rates {
            for authorised in [false, true] {
                for result in analyse(try fedSpec(rate: rate, volume: 1, authorised: authorised, innerRack: true), lanes: 2) {
                    XCTAssertEqual(result.incomplete, ["Audio Unit rack"])
                    XCTAssertFalse(result.acceptsTrim)
                    XCTAssertTrue(ProductionOutputProtectionSection.headroomText(result).contains("Apply skips it"))
                }
            }
        }
    }

    /// In a multichannel session the rack runs in the bridge, ahead of a graph that does not show it (review of this slice).
    func testARackAheadOfAMultichannelGraphKeepsEveryOutputIncomplete() throws {
        let rack = SignalPathRack(latencyFrames: 64, channelCount: 2)
        for rate in Self.rates {
            for quietZone in [false, true] {
                var c = UnifiedGraphConfiguration(sampleRate: rate, lanes: [UnifiedGraphLane(), UnifiedGraphLane()])
                c.bassManagement = UnifiedGraphBassManagement(
                    crossoverHz: 80, redirectDB: UnifiedGraphBassManagement.twoMainMeanRedirectDB, subwoofers: [UnifiedGraphSubwoofer()])
                c.outputProtection = UnifiedGraphOutputProtection()
                if quietZone {
                    c.ancActuators = UnifiedGraphAncActuators(
                        actuators: (0..<3).map { .init(targetLane: $0) }, captureFrames: 4096, hostFed: true, feedHasInnerRack: false)
                }
                let spec = try c.makeSpec()
                XCTAssertTrue(analyse(spec, lanes: 3).allSatisfy(\.isComplete), "without a rack at \(rate)")
                for result in analyse(SignalPathModel.effectiveSpec(published: spec, rack: rack), lanes: 3) {
                    XCTAssertEqual(result.incomplete, ["Audio Unit rack"], "lane \(result.lane), Quiet Zone \(quietZone) at \(rate)")
                    XCTAssertFalse(result.acceptsTrim)
                }
            }
            // A crossover output with an EQ of its own, after the route: the rack still comes first.
            var routed = try mixedSpec(rate: rate, trims: [:])
            let at = try XCTUnwrap(routed.stages.firstIndex { $0.kind == N60_STAGE_ROUTE.rawValue })
            routed.stages.insert(UnifiedGraphStageSpec(kind: N60_STAGE_PEQ.rawValue, stageId: 9_200, laneA: 2, params: [0, 100, 3, 1]), at: at + 1)
            for result in analyse(SignalPathModel.effectiveSpec(published: routed, rack: rack), lanes: 4) where result.lane >= 2 {
                XCTAssertEqual(result.incomplete, ["Audio Unit rack"], "lane \(result.lane) at \(rate)")
            }
        }
    }

    /// Whoever does not say the feed is alone gets the careful answer.
    func testAFeedCountsAsARackUnlessTheSessionSaysOtherwise() {
        XCTAssertTrue(UnifiedGraphAncActuators(actuators: [.init(targetLane: 0)], captureFrames: 4096).feedHasInnerRack)
        XCTAssertFalse(UnifiedGraphStageSpec(kind: N60_STAGE_EXTERNAL.rawValue, stageId: 730, laneA: 0).externalPassesProgramme)
    }

    /// An unauthorised feed injects nothing: the figure is the one without a feed.
    func testAnUnauthorisedFeedChangesNoFigure() throws {
        for rate in Self.rates {
            for result in analyse(try fedSpec(rate: rate, volume: 0.5, authorised: false, innerRack: false), lanes: 2) {
                XCTAssertTrue(result.isComplete)
                XCTAssertEqual(result.peakGainDB, db(0.5), accuracy: 0.001)
            }
        }
    }

    // MARK: Crossover outputs (G168)

    /// Output 2 plays both programmes at 0.5 (a shared bass way), output 3 the right one alone.
    private func wayConfiguration(rate: Double, trims: [Int: Double]) throws -> UnifiedGraphConfiguration {
        var settings = OutputProtectionSettings()
        for (lane, trim) in trims { settings.set(.init(trimDB: trim), at: lane) }
        var c = UnifiedGraphConfiguration(sampleRate: rate, lanes: [UnifiedGraphLane(), UnifiedGraphLane()])
        c.outputProtection = UnifiedGraphOutputProtection(settings)
        return try SpeakerRoutingCompiler.compile(SpeakerRoutingConfiguration(speakers: [
            RoutedSpeaker(source: .program(0), ways: [RoutedWay(endpoint: ep(0))]),
            RoutedSpeaker(source: .program(1), ways: [RoutedWay(endpoint: ep(1))]),
        ]), onto: c)
    }

    private func mixedSpec(rate: Double, trims: [Int: Double]) throws -> UnifiedGraphSpec {
        var spec = try wayConfiguration(rate: rate, trims: trims).makeSpec()
        let at = try XCTUnwrap(spec.stages.firstIndex { $0.kind == N60_STAGE_ROUTE.rawValue })
        spec.stages[at].params.replaceSubrange(0..<4, with: [0, 0.5, 1, 0.5])
        return spec
    }

    func testEachProgrammeCountsWithItsOwnTrimAndTheRenderAgrees() throws {
        for rate in Self.rates {
            for trims in [[:], [0: -6], [0: -12, 1: -3]] as [[Int: Double]] {
                let spec = try mixedSpec(rate: rate, trims: trims)
                // The settings' trims are passed too, as the export and Signal path do: they must not be taken out again.
                let results = analyse(spec, lanes: 4, trims: trims.merging([2: -9, 3: -9]) { a, _ in a })
                let left = linear(trims[0] ?? 0), right = linear(trims[1] ?? 0)
                XCTAssertEqual(results[2].peakGainDB, db(0.5 * left + 0.5 * right), accuracy: 0.01, "\(trims) at \(rate)")
                XCTAssertEqual(results[3].peakGainDB, db(right), accuracy: 0.01, "\(trims) at \(rate)")
                let host = try UnifiedGraphHost(spec: spec)
                defer { host.release() }
                let peaks = try render(host, rate: rate, hz: 1_000, amplitudes: [0.1, 0.1])
                for way in 2..<4 {
                    XCTAssertTrue(results[way].isComplete, "\(results[way].incomplete)")
                    XCTAssertEqual(db(peaks[way] / 0.1), results[way].peakGainDB, accuracy: 0.05, "way \(way) \(trims) at \(rate)")
                    XCTAssertEqual(results[way].currentTrimDB, 0, "a crossover output has no trim of its own")
                    XCTAssertFalse(results[way].hasOwnTrim)
                    XCTAssertFalse(results[way].acceptsTrim)
                }
            }
        }
    }

    func testApplyLeavesACrossoverOutputsSettingsAlone() throws {
        var settings = OutputProtectionSettings()
        settings.set(.init(trimDB: -4), at: 2)
        var spec = try mixedSpec(rate: 48_000, trims: [:])
        let at = try XCTUnwrap(spec.stages.firstIndex { $0.kind == N60_STAGE_ROUTE.rawValue })
        spec.stages[at].params[1] = 4 // needs room
        let result = analyse(spec, lanes: 4)[2]
        XCTAssertGreaterThan(result.neededDB, 0)
        XCTAssertEqual(HeadroomAssistant.applying([result], to: settings), settings)
    }

    /// The other side of a routed pair is silent and a room treatment plays there from a programme whose peak is above the
    /// 1,000 Hz the design check covers and below the treatment's upper limit (1,378 to 1,500 Hz).
    func testASilentSideCountsAFeedPeakAboveOneKilohertz() throws {
        for rate in Self.rates {
            var spec = try treatedSpec(rate: rate)
            let results = analyse(spec, lanes: 4)
            XCTAssertTrue(results[3].isComplete && results[3].programmeIsSilent && !results[3].isSilent, "\(results[3].incomplete)")
            XCTAssertEqual(results[3].applySkipReason, "a crossover output has no trim of its own")
            XCTAssertEqual(results[3].peakHz, 1_200, accuracy: 25, "rate \(rate)")
            XCTAssertEqual(results[3].peakGainDB, 12 + db(0.5), accuracy: 0.1, "rate \(rate)")
            guard rate == 48_000 || rate == 384_000 else { continue } // the 3 s fade-in; all rates: e38_headroom_reference
            let at = try XCTUnwrap(spec.stages.firstIndex { $0.kind == N60_STAGE_MIMO_ROUTED.rawValue })
            spec.stages[at].params[7] = 0 // no heartbeat lease: nothing beats in an offline render
            let host = try UnifiedGraphHost(spec: spec)
            defer { host.release() }
            let peak = try render(host, rate: rate, hz: 1_200, seconds: 3.4, amplitudes: [0.02, 0.02])[3]
            XCTAssertGreaterThan(peak, 0.001, "the correction plays on the silent side")
            XCTAssertLessThanOrEqual(db(peak / 0.02), results[3].peakGainDB, "never above the estimate at \(rate)")
        }
    }

    /// As `HeadroomInjectionTests.treatedSpec`, right side silenced, left with a +12 dB peak at 1,200 Hz.
    private func treatedSpec(rate: Double) throws -> UnifiedGraphSpec {
        let low = try MIMORoomTreatmentCoreDesigner.lowRate(forSampleRate: rate)
        var taps = [Float](repeating: 0, count: 2 * 2 * 16)
        taps[16] = 0.5
        taps[32] = 0.5
        let filters = MIMOTreatmentFilterSet(
            sampleRate: rate, lowRateHz: low.lowRateHz, decimation: low.decimation, sourceCount: 2, tapCount: 16,
            tauSeconds: 0.015, taps: taps, solved: [], gridLowHz: 0, gridBins: 0)
        var right = UnifiedGraphLane()
        right.outputGain = 0
        var c = UnifiedGraphConfiguration(sampleRate: rate, lanes: [UnifiedGraphLane(), right])
        c.outputProtection = UnifiedGraphOutputProtection()
        c = try SpeakerRoutingCompiler.compile(SpeakerRoutingConfiguration(speakers: (0..<2).map {
            RoutedSpeaker(source: .program($0), ways: [RoutedWay(endpoint: ep($0))])
        }), onto: c)
        var stage = try UnifiedGraphMIMOStage(filters: filters, routed: .init(
            firstOutputLane: 2, outputCount: 2, inputPositions: [0, 1], injectionPositions: [[0], [1]]))
        stage.armed = true
        c.mimo = stage
        var spec = try c.makeSpec()
        let at = try XCTUnwrap(spec.stages.firstIndex { $0.kind == N60_STAGE_OUTPUT_GAIN.rawValue })
        spec.stages.insert(UnifiedGraphStageSpec(
            kind: N60_STAGE_ROOM_FIR.rawValue, stageId: 9_100, laneA: 0, params: Self.peakTaps(rate: rate)), at: at)
        return spec
    }

    /// The impulse response of a +12 dB, Q 4 peak at 1,200 Hz (RBJ cookbook), long enough to have died away.
    private static func peakTaps(rate: Double) -> [Float] {
        let a = pow(10, 12.0 / 40), w = 2 * Double.pi * 1_200 / rate, alpha = sin(w) / 8
        let a0 = 1 + alpha / a, b = [(1 + alpha * a) / a0, -2 * cos(w) / a0, (1 - alpha * a) / a0]
        let c = [-2 * cos(w) / a0, (1 - alpha / a) / a0]
        var y1 = 0.0, y2 = 0.0
        return (0..<Int(rate * 0.02)).map { n in
            let y = (n < 3 ? b[n] : 0) - c[0] * y1 - c[1] * y2
            (y2, y1) = (y1, y)
            return Float(y)
        }
    }

    // MARK: Rows and reasons

    func testTheRowSaysWhyApplySkipsAnOutput() {
        var result = OutputHeadroom(lane: 0, peakGainDB: 3, peakHz: 100, ceilingDB: -1, neededDB: 4.5, currentTrimDB: 0, incomplete: [])
        XCTAssertNil(result.applySkipReason)
        XCTAssertFalse(ProductionOutputProtectionSection.headroomText(result).contains("Apply skips"))
        result.includesOtherOutputs = true
        XCTAssertTrue(ProductionOutputProtectionSection.headroomText(result).contains("Apply skips it: part of this comes from other outputs"))
        result.programmeIsSilent = true
        XCTAssertTrue(ProductionOutputProtectionSection.headroomText(result).contains("Apply skips it: no programme reaches it now"))
        // The crossover card explains it once for all rows, so the rows do not repeat it.
        result.hasOwnTrim = false
        XCTAssertEqual(result.applySkipReason, "a crossover output has no trim of its own")
        XCTAssertFalse(ProductionOutputProtectionSection.headroomText(result).contains("Apply skips"))
        for state in [result, OutputHeadroom(lane: 0, peakGainDB: 0, peakHz: 0, ceilingDB: 0, neededDB: 0, currentTrimDB: 0, incomplete: ["x"])] {
            XCTAssertEqual(state.acceptsTrim, state.applySkipReason == nil)
        }
    }

    func testTheCrossoverCardHasOneFigurePerOutput() throws {
        let routing = SpeakerRoutingConfiguration(speakers: (0..<2).map {
            RoutedSpeaker(source: .program($0), ways: [RoutedWay(endpoint: ep($0))])
        })
        let results = analyse(try mixedSpec(rate: 48_000, trims: [:]), lanes: 4)
        let rows = RoutedWayLimiterRow.rows(
            for: routing, limiterReductions: [:], powerReductions: [:], headroom: [ep(0): results[2], ep(1): results[3]])
        XCTAssertEqual(rows.map(\.headroomText), [results[2], results[3]].map { ProductionOutputProtectionSection.headroomText($0) })
        XCTAssertTrue(rows.allSatisfy { $0.headroomText?.contains("peak gain") == true })
        XCTAssertTrue(RoutedWayLimiterRow.rows(for: routing, limiterReductions: [:], powerReductions: [:]).allSatisfy { $0.headroomText == nil })
        var settings = OutputProtectionSettings()
        XCTAssertNil(RoutedWayLimiterRow.programmeTrimText(labels: ["Left", "Right"], settings: settings))
        settings.set(.init(trimDB: -4), at: 1)
        let text = try XCTUnwrap(RoutedWayLimiterRow.programmeTrimText(labels: ["Left", "Right"], settings: settings))
        XCTAssertTrue(text.contains("Right -4.0 dB") && !text.contains("Left"), text)
    }

    /// The figure follows the graph: a volume move, or Quiet Zone starting, needs no visit to the settings.
    func testTheRowsFollowTheGraph() async throws {
        var spec = try fedSpec(rate: 48_000, volume: 1, authorised: false, innerRack: false)
        let loud = try fedSpec(rate: 48_000, volume: 1, authorised: true, innerRack: false)
        var published: [[OutputHeadroom]] = []
        let changed = expectation(description: "the new graph's figure")
        changed.assertForOverFulfill = false
        let task = Task { @MainActor in
            await HeadroomFollower.run(every: .milliseconds(5), read: {
                HeadroomFollower.Input(spec: spec, laneCount: 2, strict: true)
            }, publish: { results in
                published.append(results)
                if results.first.map({ abs($0.peakGainDB) < 0.01 }) == true { spec = loud }
                if results.first.map({ $0.peakGainDB > 1 }) == true { changed.fulfill() }
            })
        }
        await fulfillment(of: [changed], timeout: 20)
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        await task.value
        XCTAssertEqual(published.count, 2, "first graph, second graph; nothing is worked out again without a change")
        XCTAssertEqual(try XCTUnwrap(published.last?.first).peakGainDB, db(1 + linear(-12)), accuracy: 0.01)
    }

    /// S46 (G176): switching an option starts the follower anew. The rows on screen stay until the new figures are in; they are
    /// cleared only when nothing runs.
    func testTheRowsNeverBlankWhileSomethingRuns() async throws {
        let spec = try fedSpec(rate: 48_000, volume: 1, authorised: true, innerRack: false)
        for running in [true, false] {
            var published: [[OutputHeadroom]] = []
            let first = expectation(description: "something published")
            first.assertForOverFulfill = false
            let task = Task { @MainActor in
                await HeadroomFollower.run(every: .milliseconds(5), read: {
                    running ? HeadroomFollower.Input(spec: spec, laneCount: 2, strict: false) : nil
                }, publish: { published.append($0); first.fulfill() })
            }
            await fulfillment(of: [first], timeout: 20)
            try await Task.sleep(for: .milliseconds(50))
            task.cancel()
            await task.value
            XCTAssertEqual(published.map(\.count), [running ? 2 : 0])
        }
    }

    /// S46 (G179): a gain that still rises at the last point looked at has no frequency worth naming.
    func testAPeakAtTheTopOfTheBandIsWordedPlainly() throws {
        for rate in Self.rates {
            for (section, atTop) in [
                (UnifiedGraphPEQSection(type: 2, frequencyHz: 14_000, gainDB: 6, q: 0.7), true),
                (UnifiedGraphPEQSection(type: 0, frequencyHz: 20_000, gainDB: 6, q: 4), false),
            ] {
                var left = UnifiedGraphLane()
                left.eq = [section]
                var c = UnifiedGraphConfiguration(sampleRate: rate, lanes: [left, UnifiedGraphLane()])
                c.outputProtection = UnifiedGraphOutputProtection()
                let result = analyse(try c.makeSpec(), lanes: 2)[0]
                XCTAssertEqual(result.peakGainDB, 6, accuracy: 0.05, "rate \(rate)")
                XCTAssertEqual(result.peakIsAtBandTop, atTop, "\(result.peakHz) Hz at \(rate)")
                let text = ProductionOutputProtectionSection.headroomText(result)
                XCTAssertEqual(text.contains("at the top of the band"), atTop, text)
                XCTAssertEqual(text.contains(" Hz"), !atTop, text)
            }
        }
    }

    func testTheCrossoverCardFitsBothScreenSizes() throws {
        try requireGraduated(.activeCommissioning)
        try requireGraduated(.outputProtection)
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: []))
            try engine.replaceSpeakerRoutingConfiguration(SpeakerRoutingConfiguration(enabled: true, speakers: (0..<2).map {
                RoutedSpeaker(source: .program($0), ways: [RoutedWay(endpoint: ep($0))])
            }))
            XCTAssertTrue(engine.showsRoutedOutputHeadroom)
            // The Dynamics page shows this card in place of the stereo list once the routed session runs; the sidebar takes 280 pt.
            let width = size.width - 280
            let page = HostedPage(ProductionRoutedWayLimitersCard(engine: engine, apply: { _ in }), size: CGSize(width: width, height: size.height))
            page.settle()
            let line = HeadroomNaming.outputLine + " " + RoutedWayLimiterRow.headroomApplyText
            let text = try XCTUnwrap(page.selectableTexts.first { $0.text == line }, "\(page.selectableTexts.map(\.text))")
            for view in [text.view] + page.controls.map(\.view) {
                let frame = view.convert(view.bounds, to: page.hosting)
                XCTAssertGreaterThanOrEqual(frame.minX, -0.5, "\(size.width): \(frame)")
                XCTAssertLessThanOrEqual(frame.maxX, width + 0.5, "\(size.width): \(frame)")
            }
        }
    }

    /// S45 (G177): Clear takes out the trims the text names and nothing else.
    func testClearingTheTrimsKeepsEverythingElse() {
        var settings = OutputProtectionSettings()
        settings.independent = true
        settings.set(.init(enabled: false, ceilingDB: -3, trimDB: -4), at: 0)
        settings.set(.init(trimDB: -2), at: 1)
        settings.set(.init(trimDB: -5), at: 2)
        let cleared = RoutedWayLimiterRow.clearingProgrammeTrims(count: 2, settings: settings)
        XCTAssertNil(RoutedWayLimiterRow.programmeTrimText(labels: ["Left", "Right"], settings: cleared))
        XCTAssertEqual(cleared.lane(0), .init(enabled: false, ceilingDB: -3, trimDB: 0))
        XCTAssertEqual(cleared.lane(1).trimDB, 0)
        XCTAssertEqual(cleared.lane(2).trimDB, -5, "an output the text does not name keeps its trim")
        XCTAssertTrue(cleared.independent)
    }

    /// The buttons a hosted view shows, with their own actions and frames. SwiftUI draws them without AppKit controls, and a
    /// mouse event only lands when the window fits the display and the app is active, which a CI Mac does not promise. This
    /// style looks like the default one and hands out each button's real trigger, so no screen is involved.
    @MainActor private final class ShownButtons {
        struct Entry { var press: () -> Void; var frame = CGRect.null }
        var entries: [UUID: Entry] = [:]
    }

    private struct RecordingButtonStyle: PrimitiveButtonStyle {
        var shown: ShownButtons
        func makeBody(configuration: Configuration) -> some View { Recorded(shown: shown, configuration: configuration) }

        private struct Recorded: View {
            var shown: ShownButtons
            var configuration: PrimitiveButtonStyleConfiguration
            @State private var id = UUID()

            var body: some View {
                let _ = shown.entries[id, default: .init(press: {})].press = configuration.trigger
                Button(configuration)
                    .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }, action: { shown.entries[id]?.frame = $0 })
                    .onDisappear { shown.entries[id] = nil }
            }
        }
    }

    /// The line as the card shows it, on the engine's own settings: Clear, Undo, and a fit at both sizes (AGENTS.md section 13).
    func testTheTrimsCanBeClearedAndPutBack() throws {
        struct Host: View {
            var engine: AudioIOEngine
            var profiles: ProductProfileController
            var shown: ShownButtons
            var body: some View {
                VStack { // as in the card: the page keeps its width while the line shows nothing
                    RoutedProgrammeTrimsLine(
                        labels: ["Left", "Right"], settings: engine.dynamicsConfiguration.outputProtection ?? OutputProtectionSettings(),
                        apply: { next in
                            var c = engine.dynamicsConfiguration
                            c.outputProtection = next
                            try? engine.replaceDynamicsConfiguration(c)
                        }, profiles: profiles)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .buttonStyle(RecordingButtonStyle(shown: shown))
            }
        }
        let policy = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: [])).dynamicsConfiguration
        for width in [1_000.0, 1_640] {
            let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: []))
            defer { try? engine.replaceDynamicsConfiguration(policy) } // the settings also reach a shared policy
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("n60-trims-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let profiles = ProductProfileController(engine: engine, storageURL: root.appendingPathComponent("p.json"))
            var c = engine.dynamicsConfiguration, settings = OutputProtectionSettings()
            settings.set(.init(ceilingDB: -2, trimDB: -4), at: 0)
            settings.set(.init(trimDB: -3), at: 1)
            c.outputProtection = settings
            try engine.replaceDynamicsConfiguration(c)
            let shown = ShownButtons()
            let page = HostedPage(Host(engine: engine, profiles: profiles, shown: shown), size: CGSize(width: width, height: 200))
            /// Presses the one button the line shows, after checking that it is laid out inside the page, right of the text.
            func pressTheButton() throws {
                XCTAssertFalse(page.window.isVisible, "nothing here may need a window on screen")
                XCTAssertEqual(shown.entries.count, 1)
                let button = try XCTUnwrap(shown.entries.values.first), text = try XCTUnwrap(page.selectableTexts.first?.view)
                XCTAssertGreaterThan(button.frame.width, 20)
                XCTAssertGreaterThanOrEqual(button.frame.minX, text.convert(text.bounds, to: page.hosting).maxX)
                XCTAssertTrue(page.hosting.bounds.contains(button.frame), "\(button.frame)")
                button.press()
                page.settle()
            }
            XCTAssertTrue(page.selectableTexts.contains { $0.text.contains("Left -4.0 dB, Right -3.0 dB") }, "\(page.selectableTexts.map(\.text))")
            try pressTheButton()
            XCTAssertEqual(engine.dynamicsConfiguration.outputProtection?.lane(0), .init(ceilingDB: -2))
            XCTAssertEqual(engine.dynamicsConfiguration.outputProtection?.lane(1).trimDB, 0)
            XCTAssertEqual(page.selectableTexts.map(\.text), [RoutedWayLimiterRow.trimsClearedText])
            try pressTheButton()
            XCTAssertEqual(engine.dynamicsConfiguration.outputProtection, settings, "Undo")

            // After a Clear, another change ends the offer, even when the values later come back to the cleared ones.
            try pressTheButton()
            let after = try XCTUnwrap(engine.dynamicsConfiguration.outputProtection)
            XCTAssertEqual(page.selectableTexts.map(\.text), [RoutedWayLimiterRow.trimsClearedText])
            for next in [OutputProtectionSettings(), after] {
                c.outputProtection = next
                try engine.replaceDynamicsConfiguration(c)
                page.settle()
                XCTAssertEqual(page.selectableTexts.map(\.text), [], "no old Undo")
                XCTAssertTrue(shown.entries.isEmpty)
            }
            c.outputProtection = settings
            try engine.replaceDynamicsConfiguration(c)
            page.settle()

            // Another preset with the very same settings ends it too: nothing else on the page changes then.
            try pressTheButton()
            XCTAssertEqual(page.selectableTexts.map(\.text), [RoutedWayLimiterRow.trimsClearedText])
            let first = profiles.selectedContentPresetID
            _ = profiles.saveCurrentContentPreset(named: "Same settings")
            XCTAssertNotEqual(profiles.selectedContentPresetID, first)
            page.settle()
            XCTAssertEqual(engine.dynamicsConfiguration.outputProtection, after)
            XCTAssertEqual(page.selectableTexts.map(\.text), [], "the Undo belonged to the other preset")
            XCTAssertTrue(shown.entries.isEmpty)
            c.outputProtection = settings
            try engine.replaceDynamicsConfiguration(c)
            page.settle()
            for text in page.selectableTexts {
                XCTAssertLessThan(text.view.convert(text.view.bounds, to: page.hosting).maxX, width - 40, "the text leaves room for the button")
            }
        }
    }

    // MARK: Narrow boosts (G173)

    /// Every section type the Equalizer publishes, at a centre halfway between two grid points: the estimate is the rendered gain.
    func testNarrowBoostsReadWhatTheGraphRenders() throws {
        for rate in Self.rates {
            for near in [120.0, 1_000, 9_000] {
                let hz = 10 * exp2(((48 * log2(near / 10)).rounded(.down) + 0.5) / 48)
                for (type, q) in [(0, 20.0), (0, 8), (8, 12), (16, 20), (16, 10), (24, 14)] {
                    var left = UnifiedGraphLane()
                    left.eq = [UnifiedGraphPEQSection(type: type, frequencyHz: hz, gainDB: 12, q: q)]
                    let spec = try UnifiedGraphConfiguration(sampleRate: rate, lanes: [left, UnifiedGraphLane()]).makeSpec()
                    let result = analyse(spec, lanes: 2)[0]
                    XCTAssertTrue(result.isComplete)
                    let host = try UnifiedGraphHost(spec: spec)
                    defer { host.release() }
                    let peak = try render(host, rate: rate, hz: hz, seconds: near < 1_000 ? 1 : 0.2, amplitudes: [0.05])[0]
                    let what = "type \(type) Q \(q) at \(Int(hz)) Hz, rate \(rate)"
                    XCTAssertEqual(result.peakGainDB, 12, accuracy: 0.05, what)
                    XCTAssertGreaterThanOrEqual(result.peakGainDB, db(peak / 0.05) - 0.02, what)
                }
            }
        }
    }

    // MARK: Level match with Quiet Zone (G177)

    /// The feed adds nothing to the match and does not make it approximate; an Audio Unit rack inside it still does.
    func testTheLevelMatchReadsThroughTheQuietZoneFeed() async throws {
        for rate in Self.rates {
            var plain = try fedSpec(rate: rate, volume: 0.5, authorised: false, innerRack: false)
            let fed = try await AuditionSideAnalyser.analyse(spec: plain)
            XCTAssertFalse(fed.isApproximate, "rate \(rate)")
            plain.stages.removeAll { $0.kind == N60_STAGE_EXTERNAL.rawValue }
            let without = try await AuditionSideAnalyser.analyse(spec: plain)
            XCTAssertEqual(fed.powerRatio, without.powerRatio, accuracy: 1e-9)
            let racked = try await AuditionSideAnalyser.analyse(spec: try fedSpec(rate: rate, volume: 0.5, authorised: false, innerRack: true))
            XCTAssertTrue(racked.isApproximate, "rate \(rate)")
        }
    }

    // MARK: Export (G174)

    func testAnExportNamesTheRackAndTheFeedAndRendersTheSame() throws {
        for rate in Self.rates {
            let feed = try fedSpec(rate: rate, volume: 1, authorised: true, innerRack: false)
            let named = FilterExportPlan(spec: feed).exclusions
            XCTAssertTrue(named.contains { $0.name == "Quiet Zone feed" && $0.neverExported }, "\(named.map(\.name))")
            XCTAssertFalse(named.contains { $0.name == "Audio Unit rack" }, "no rack is loaded")
            let inside = FilterExportPlan(spec: try fedSpec(rate: rate, volume: 1, authorised: true, innerRack: true)).exclusions
            // S46 (G178): both are left out, so both are named, whether the running graph has the rack yet or not.
            let staged = FilterExportPlan(spec: SignalPathModel.effectiveSpec(
                published: feed, rack: SignalPathRack(latencyFrames: 64, channelCount: 2))).exclusions
            for list in [inside, staged] {
                for name in ["Quiet Zone feed", "Audio Unit rack"] {
                    XCTAssertEqual(list.filter { $0.name == name && $0.neverExported == (name == "Quiet Zone feed") }.count, 1, "\(list.map(\.name)) at \(rate)")
                }
            }

            // Multichannel: the rack runs ahead of the graph, which does not show it.
            var c = UnifiedGraphConfiguration(sampleRate: rate, lanes: [UnifiedGraphLane(), UnifiedGraphLane()])
            c.bassManagement = UnifiedGraphBassManagement(
                crossoverHz: 80, redirectDB: UnifiedGraphBassManagement.twoMainMeanRedirectDB, subwoofers: [UnifiedGraphSubwoofer()])
            let published = try c.makeSpec()
            let without = FilterExportPlan(spec: published)
            let with = FilterExportPlan(spec: SignalPathModel.effectiveSpec(
                published: published, rack: SignalPathRack(latencyFrames: 64, channelCount: 2)))
            XCTAssertFalse(without.exclusions.contains { $0.name == "Audio Unit rack" })
            XCTAssertEqual(with.exclusions.filter { $0.name == "Audio Unit rack" }.count, 1)
            XCTAssertEqual(with.renderSpec, without.renderSpec, "naming the rack changes no exported filter")
        }
    }

    // MARK: Measured headroom (G169)

    private func limited(rate: Double, independent: Bool, guardOn: Bool = true, rider: Bool = false, ceilingDB: Double = -1,
                         autoRelease: Bool = false) throws -> UnifiedGraphHost {
        try UnifiedGraphHost(spec: try limitedSpec(rate: rate, independent: independent, guardOn: guardOn, rider: rider, ceilingDB: ceilingDB,
                                                  autoRelease: autoRelease))
    }

    private func limitedSpec(rate: Double, independent: Bool, guardOn: Bool = true, rider: Bool = false, ceilingDB: Double = -1,
                             autoRelease: Bool = false) throws -> UnifiedGraphSpec {
        var c = UnifiedGraphConfiguration(sampleRate: rate, lanes: [UnifiedGraphLane(), UnifiedGraphLane()])
        c.protection = UnifiedGraphProtection(
            limiterEnabled: true, ceilingDB: ceilingDB, attackMilliseconds: 1, releaseMilliseconds: 50,
            lookAheadMilliseconds: 2, truePeakGuard: guardOn, oversampling: guardOn ? 2 : 1)
        c.protection?.autoRelease = autoRelease
        // As the translator does: the rider's block is always there, off with the neutral target and maximum.
        c.protection?.rider = UnifiedGraphGainRider(enabled: rider, targetDB: rider ? 1 : 2, maxDB: 6, speed: 0)
        c.outputProtection = UnifiedGraphOutputProtection(independent: independent)
        return try c.makeSpec()
    }

    private func overlay(_ host: UnifiedGraphHost) -> N60StereoBridgeDiagnostics {
        var diagnostics = N60StereoBridgeDiagnostics()
        host.overlayStereoReadbacks(&diagnostics, latencyFrames: 0, includeOutput: true)
        return diagnostics
    }

    func testAHotterRightOutputSetsTheFigureInBothModesAtEveryRate() throws {
        for rate in Self.rates {
            for independent in [false, true] {
                for (amplitudes, loudest) in [([0.1, 0.5], 1), ([0.5, 0.1], 0)] {
                    let host = try limited(rate: rate, independent: independent)
                    defer { host.release() }
                    host.beginLimiterObservation()
                    _ = try render(host, rate: rate, hz: 997, amplitudes: amplitudes)
                    let observed = try XCTUnwrap(host.updatedLimiterObservation())
                    XCTAssertTrue(observed.guardActive, "independent \(independent) at \(rate)")
                    XCTAssertEqual(db(Double(observed.inputTruePeakLinear)), db(0.5), accuracy: 0.1, "independent \(independent) at \(rate)")
                    XCTAssertEqual(observed.loudestOutput, loudest, "independent \(independent) at \(rate)")
                    var evidence = HeadroomAssistantEvidence()
                    evidence.ingest(observed, elapsedSeconds: 20)
                    XCTAssertEqual(try XCTUnwrap(evidence.maximumPreRiderTruePeakDBTP), db(0.5), accuracy: 0.1)
                    XCTAssertEqual(evidence.loudestOutput, loudest)
                    XCTAssertTrue(evidence.truePeakGuardObserved)
                }
            }
        }
    }

    /// The core's readings are reset by a read, and the meters read them all the time: none of that may lose a peak.
    func testNoOtherReaderTakesAPeakAwayFromTheObservation() throws {
        for independent in [false, true] {
            let host = try limited(rate: 48_000, independent: independent)
            defer { host.release() }
            _ = try render(host, rate: 48_000, hz: 997, amplitudes: [0.9, 0.9])
            _ = try render(host, rate: 48_000, hz: 997, amplitudes: [0.1, 0.1]) // clears the 2 ms look-ahead
            host.beginLimiterObservation()
            _ = try render(host, rate: 48_000, hz: 997, amplitudes: [0.1, 0.4])
            _ = host.dynamicsReadings()
            _ = host.outputProtectionReadings(lanes: 2)
            _ = try render(host, rate: 48_000, hz: 997, amplitudes: [0.05, 0.05])
            let observed = try XCTUnwrap(host.updatedLimiterObservation())
            XCTAssertEqual(db(Double(observed.inputTruePeakLinear)), db(0.4), accuracy: 0.1, "what played before it began does not count")
            XCTAssertEqual(observed.loudestOutput, 1)
            // S46: nor does the observation, or the per-output list, take one away from the meters.
            XCTAssertEqual(db(Double(overlay(host).inputTruePeakLinear)), db(0.9), accuracy: 0.1, "independent \(independent)")
            XCTAssertLessThan(overlay(host).inputTruePeakLinear, 0.1, "a second look shows only what is new")
            host.endLimiterObservation()
            XCTAssertNil(host.updatedLimiterObservation())
        }
    }

    func testTheGuardMustBeOnAtEveryOutput() throws {
        for independent in [false, true] {
            let host = try limited(rate: 48_000, independent: independent, guardOn: false)
            defer { host.release() }
            host.beginLimiterObservation()
            _ = try render(host, rate: 48_000, hz: 997, amplitudes: [0.1, 0.1])
            XCTAssertEqual(host.updatedLimiterObservation()?.guardActive, false)
        }
        XCTAssertFalse(LimiterPeakObservation().guardActive, "nothing read is not a pass")
        var one = LimiterPeakObservation()
        one.outputs[0] = .init(guardActive: true)
        one.outputs[1] = .init(guardActive: false)
        XCTAssertFalse(one.guardActive)
    }

    /// Reductions and hard clamps of either output reach the evidence.
    func testReductionsOfTheRightOutputAreCounted() throws {
        for rate in Self.rates {
            let host = try limited(rate: rate, independent: true)
            defer { host.release() }
            host.beginLimiterObservation()
            _ = try render(host, rate: rate, hz: 997, amplitudes: [0.1, 2])
            let observed = try XCTUnwrap(host.updatedLimiterObservation())
            XCTAssertEqual(Double(observed.gainReductionDB), 7, accuracy: 0.8, "2 into a -1 dB ceiling at \(rate)")
        }
    }

    /// A new graph takes the old one's last peaks with it, so the observation is marked and the assistant starts again.
    func testARebuildDuringAnObservationIsNoticed() throws {
        let host = try limited(rate: 48_000, independent: false)
        defer { host.release() }
        host.beginLimiterObservation()
        _ = try render(host, rate: 48_000, hz: 997, amplitudes: [0.1, 0.1])
        var live = host.currentSpec
        let limiter = try XCTUnwrap(live.stages.firstIndex { $0.kind == N60_STAGE_PROTECTION.rawValue })
        live.stages[limiter].params[1] = -2
        _ = try host.apply(live)
        XCTAssertEqual(host.updatedLimiterObservation()?.graphReplaced, false, "a value change keeps the graph")
        XCTAssertEqual(try host.apply(live.insertingExternalRackStage(latencyFrames: 0)), .published)
        XCTAssertEqual(host.updatedLimiterObservation()?.graphReplaced, true)
        host.beginLimiterObservation()
        XCTAssertEqual(host.updatedLimiterObservation()?.graphReplaced, false)
        XCTAssertFalse(HeadroomAssistantError.processingChanged.localizedDescription.contains("True Peak Guard"))
    }

    /// S46 (G175): the main Levels bar shows the reduction of whichever output works hardest, linked or independent.
    func testTheLevelsBarCountsEitherOutputInBothModes() throws {
        for rate in Self.rates {
            for independent in [false, true] {
                for amplitudes in [[0.1, 2.0], [2, 0.1]] {
                    let host = try limited(rate: rate, independent: independent)
                    defer { host.release() }
                    _ = try render(host, rate: rate, hz: 997, amplitudes: amplitudes)
                    let what = "independent \(independent), \(amplitudes) at \(rate)"
                    let shown = overlay(host)
                    XCTAssertEqual(Double(shown.limiterGainReductionDB), 7, accuracy: 0.8, what)
                    XCTAssertTrue(shown.truePeakGuardActive, what)
                    XCTAssertEqual(shown.limiterEffectiveReleaseMs, 0, "a fixed release has no effective time, \(what)")
                }
                let auto = try limited(rate: rate, independent: independent, autoRelease: true)
                defer { auto.release() }
                _ = try render(auto, rate: rate, hz: 997, amplitudes: [0.1, 2])
                XCTAssertGreaterThan(overlay(auto).limiterEffectiveReleaseMs, 0, "auto release, independent \(independent) at \(rate)")
            }
        }
    }

    /// S46 (G172): what Dynamics and Meters show for the sustained reduction and the rider. The rider is off in most sessions,
    /// and the sustained reduction has to read there too.
    func testTheSustainedReductionAndTheRiderReachTheMeters() throws {
        for rate in Self.rates {
            for independent in [false, true] {
                let what = "independent \(independent) at \(rate)"
                let plain = try limited(rate: rate, independent: independent)
                defer { plain.release() }
                _ = try render(plain, rate: rate, hz: 997, seconds: 1, amplitudes: [0.1, 2])
                var shown = overlay(plain)
                XCTAssertEqual(Double(shown.sustainedLimiterGainReductionDB), 7 * (1 - exp(-1)), accuracy: 0.3, what)
                XCTAssertEqual(shown.gainRiderAttenuationDB, 0, what)

                let ridden = try limited(rate: rate, independent: independent, rider: true)
                defer { ridden.release() }
                _ = try render(ridden, rate: rate, hz: 997, seconds: 2, amplitudes: [0.1, 2])
                shown = overlay(ridden)
                XCTAssertGreaterThan(shown.gainRiderAttenuationDB, 0.5, what)
                XCTAssertLessThanOrEqual(shown.gainRiderAttenuationDB, 6.001, what)
            }
        }
    }

    /// S46 (G172): with the rider on, the advice rests on the peak ahead of it, and what it took is shown.
    func testTheEvidenceCountsWhatTheGainRiderTook() throws {
        for rate in Self.rates {
            for independent in [false, true] {
                let what = "independent \(independent) at \(rate)"
                let host = try limited(rate: rate, independent: independent, rider: true)
                defer { host.release() }
                _ = try render(host, rate: rate, hz: 997, seconds: 2, amplitudes: [0.1, 2])
                host.beginLimiterObservation()
                _ = try render(host, rate: rate, hz: 997, seconds: 0.5, after: 2, amplitudes: [0.1, 2])
                let observed = try XCTUnwrap(host.updatedLimiterObservation())
                XCTAssertEqual(db(Double(observed.preRiderTruePeakLinear)), db(2), accuracy: 0.15, what)
                XCTAssertLessThan(db(Double(observed.inputTruePeakLinear)), db(2) - 0.5, what)
                XCTAssertEqual(observed.loudestOutput, 1, what)
                var evidence = HeadroomAssistantEvidence()
                evidence.ingest(observed, elapsedSeconds: 1)
                XCTAssertTrue(evidence.gainRiderTookPart, what)
                XCTAssertEqual(evidence.maximumSustainedLimiterGainReductionDB, 0, "still holds what played before it began")
                evidence.ingest(observed, elapsedSeconds: 20)
                XCTAssertGreaterThan(evidence.maximumSustainedLimiterGainReductionDB, 0.1, what)
                XCTAssertEqual(try XCTUnwrap(evidence.maximumPreRiderTruePeakDBTP), db(2), accuracy: 0.15, what)
                XCTAssertEqual(evidence.maximumGainRiderAttenuationDB, Double(observed.gainRiderAttenuationDB), accuracy: 1e-6)

                // Turned off, with the soft clipper off too, it lets go at its speed (3 s, E38 S47) and is still counted meanwhile.
                _ = try host.apply(try limitedSpec(rate: rate, independent: independent))
                XCTAssertTrue(host.waitForDeferredBuilds())
                _ = try render(host, rate: rate, hz: 997, seconds: 0.2, amplitudes: [0.1, 0.5])
                host.beginLimiterObservation()
                _ = try render(host, rate: rate, hz: 997, seconds: 0.1, amplitudes: [0.1, 0.5])
                let after = try XCTUnwrap(host.updatedLimiterObservation())
                XCTAssertEqual(
                    Double(after.gainRiderAttenuationDB), Double(observed.gainRiderAttenuationDB) * exp(-0.2 / 3), accuracy: 0.05, what)
                XCTAssertEqual(
                    db(Double(after.preRiderTruePeakLinear)) - db(Double(after.inputTruePeakLinear)),
                    Double(after.gainRiderAttenuationDB), accuracy: 0.1, what)
            }
        }
    }

    /// S46: with a low ceiling the advice comes from the sustained reduction, and the rider must not make it smaller.
    func testTheAdviceIsTheSameWithTheGainRiderAtALowCeiling() throws {
        for rate in Self.rates {
            for independent in [false, true] {
                var advice: [Double] = []
                for rider in [false, true] {
                    let host = try limited(rate: rate, independent: independent, rider: rider, ceilingDB: -10)
                    defer { host.release() }
                    host.beginLimiterObservation()
                    _ = try render(host, rate: rate, hz: 997, seconds: 6, amplitudes: [0.1, 0.85])
                    let observed = try XCTUnwrap(host.updatedLimiterObservation())
                    var evidence = HeadroomAssistantEvidence()
                    for second in 1...20 { evidence.ingest(observed, elapsedSeconds: Double(second)) }
                    if rider { XCTAssertGreaterThan(evidence.maximumGainRiderAttenuationDB, 2) }
                    let made = HeadroomAssistantRecommendation.make(evidence: evidence, currentHeadroomAttenuationDB: 0)
                    XCTAssertGreaterThan(made.sustainedLimiterDrivenAttenuationDB, made.peakDrivenAttenuationDB)
                    advice.append(made.additionalAttenuationDB)
                }
                XCTAssertEqual(advice[1], advice[0], accuracy: 0.3, "independent \(independent) at \(rate)")
                XCTAssertEqual(advice[0], db(0.85) + 10 - 0.5, accuracy: 0.3)
            }
        }
    }

    /// S46: on strong hits the rider may make the advice more cautious (G184), never less, and never past the peak itself.
    func testTheGainRiderNeverMakesTheAdviceSmallerOnStrongHits() throws {
        for rate in Self.rates {
            var advice: [Double] = []
            for rider in [false, true] {
                let host = try limited(rate: rate, independent: false, rider: rider, ceilingDB: -10)
                defer { host.release() }
                host.beginLimiterObservation()
                var evidence = HeadroomAssistantEvidence()
                for hit in 1...12 {
                    _ = try render(host, rate: rate, hz: 997, seconds: 0.125, amplitudes: [0.1, 0.85])
                    evidence.ingest(try XCTUnwrap(host.updatedLimiterObservation()), elapsedSeconds: Double(hit) + 5)
                    _ = try render(host, rate: rate, hz: 997, seconds: 0.375, amplitudes: [0.1, 0.1])
                }
                advice.append(HeadroomAssistantRecommendation.make(evidence: evidence, currentHeadroomAttenuationDB: 0).additionalAttenuationDB)
            }
            XCTAssertGreaterThan(advice[0], 0.5, "at \(rate)")
            XCTAssertGreaterThanOrEqual(advice[1], advice[0] - 0.1, "at \(rate)")
            XCTAssertLessThanOrEqual(advice[1], db(0.85) + 10 + 0.2, "at \(rate)")
        }
    }

    // MARK: Engine sessions (G176)

    private final class PassRack: AudioUnitLiveRackStageProcessing {
        let slotIndex = 0
        let component: AudioUnitComponentIdentity? = nil
        let latencyFrames = 0
        func process(
            inputInterleaved: UnsafePointer<Float>, outputInterleaved: UnsafeMutablePointer<Float>,
            frameCount: Int, channelCount: Int, sampleTime: Double
        ) -> AudioUnitLiveRackStageResult {
            outputInterleaved.update(from: inputInterleaved, count: frameCount * channelCount)
            return .success
        }
    }

    private var stereoSessions: [CoreAudioTransportSession] = []

    override func tearDown() async throws {
        stereoSessions.forEach { $0.stop(fadeOut: false) }
        stereoSessions.removeAll()
    }

    private func device(rate: Double, channels: UInt32) -> AudioOutputDevice {
        AudioOutputDevice(
            deviceID: 9_466, uid: "fixture", name: "Out", nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 44_100, maximum: 384_000)], outputChannelCount: channels)
    }

    private func stage(_ engine: AudioIOEngine, rate: Double, channels: Int) throws {
        try engine.stageAudioUnitRackForNextStart(try AudioUnitLiveRackRuntime(
            format: AudioUnitRackProcessingFormat(sampleRate: rate, channelCount: channels), totalLatencyFrames: 0,
            stages: [PassRack()], componentsBySlot: [nil]))
    }

    /// A running stereo engine with no hardware; its graph has not rendered yet.
    private func stereoEngine(rate: Double, rack: Bool = false, setUp: (AudioIOEngine) throws -> Void = { _ in }) throws -> AudioIOEngine {
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: [device(rate: rate, channels: 2)]))
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: "fixture")
        try setUp(engine)
        if rack { try stage(engine, rate: rate, channels: 2) }
        let session = try CoreAudioTransportSession(testingSelectedOutput: try XCTUnwrap(engine.selectedOutputDevice), sampleRate: rate)
        stereoSessions.append(session)
        session.markIOStartedForTesting()
        try session.publishDSPGraph(try engine.stereoTransportStartGraphStorage(sampleRate: rate))
        try engine.installTestingStereoSession(session)
        return engine
    }

    /// The running graph does not show a staged rack, so both snapshots the pages read put it in.
    func testTheEngineSnapshotsShowAStagedRack() throws {
        try requireGraduated(.outputProtection)
        func racks(_ spec: UnifiedGraphSpec?) throws -> Int {
            try XCTUnwrap(spec).stages.filter { $0.kind == N60_STAGE_EXTERNAL.rawValue && !$0.externalPassesProgramme }.count
        }
        for rate in Self.rates {
            for rack in [false, true] {
                let what = "rack \(rack) at \(rate)", expected = rack ? 1 : 0
                let stereo = try stereoEngine(rate: rate, rack: rack)
                XCTAssertEqual(try racks(stereo.headroomSpecSnapshot()?.spec), expected, "stereo headroom, \(what)")
                XCTAssertEqual(try racks(stereo.exportSpecSnapshot()?.spec), expected, "stereo export, \(what)")

                let wide = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: []))
                if rack { try stage(wide, rate: rate, channels: 6) }
                try wide.installTestingNChannelSession(try WideSessionFixture.make(device: device(rate: rate, channels: 7), rate: rate))
                defer { wide.removeTestingNChannelSession() }
                XCTAssertEqual(try racks(wide.headroomSpecSnapshot()?.spec), expected, "multichannel headroom, \(what)")
                XCTAssertEqual(try racks(wide.exportSpecSnapshot()?.spec), expected, "multichannel export, \(what)")
            }
        }
    }

    /// Started before the limiter has reported, an observation says so; it asks for True Peak Guard only when that is off.
    func testStartingBeforeTheLimiterReportsIsWordedForWhatItIs() throws {
        for guardOn in [true, false] {
            for independent in [false, true] {
                let host = try limited(rate: 48_000, independent: independent, guardOn: guardOn)
                defer { host.release() }
                XCTAssertEqual(host.limiterGuardIsPublished, guardOn, "independent \(independent)")
            }
            let engine = try stereoEngine(rate: 48_000) { engine in
                var dynamics = engine.dynamicsConfiguration
                dynamics.limiter.enabled = true
                dynamics.limiter.truePeakGuardEnabled = guardOn
                try engine.replaceDynamicsConfiguration(dynamics)
            }
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let assistant = HeadroomAssistantController(
                engine: engine, profiles: ProductProfileController(engine: engine, storageURL: root.appendingPathComponent("p.json")))
            XCTAssertThrowsError(try assistant.startObservation()) {
                XCTAssertEqual($0 as? HeadroomAssistantError, guardOn ? .limiterNotReportedYet : .authoritativeTruePeakUnavailable)
            }
            guard guardOn else { continue }
            let host = try XCTUnwrap(stereoSessions.last?.unifiedGraphHostForTesting)
            _ = try render(host, rate: 48_000, hz: 997, amplitudes: [0.1, 0.1])
            XCTAssertNoThrow(try assistant.startObservation())
            assistant.cancelObservation()
        }
    }

    /// Sessions it cannot measure are named; none of the messages sends the user to a switch that would not help.
    func testUnsupportedSessionsAreRefusedInPlainWords() {
        typealias Controller = HeadroomAssistantController
        XCTAssertNil(Controller.refusal(session: .stereo))
        XCTAssertNil(Controller.refusal(session: nil))
        XCTAssertEqual(Controller.refusal(session: .multichannel), .multichannelSession)
        XCTAssertEqual(Controller.refusal(session: .headphones), .headphoneSession)
        XCTAssertTrue(HeadroomAssistantError.limiterNotReportedYet.localizedDescription.contains("True Peak Guard is on"))
        for error in [HeadroomAssistantError.multichannelSession, .headphoneSession] {
            let text = error.localizedDescription
            XCTAssertTrue(text.contains("Measured headroom"), text)
            XCTAssertFalse(text.contains("True Peak Guard"), text)
        }
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: []))
        XCTAssertNil(engine.measuredHeadroomSession)
        XCTAssertFalse(engine.beginLimiterPeakObservation())
        XCTAssertNil(engine.limiterPeakObservation())
    }

    func testTheOutputNamesAndTheSignalPathColumn() throws {
        XCTAssertEqual(HeadroomNaming.outputName(0), "Left")
        XCTAssertEqual(HeadroomNaming.outputName(1), "Right")
        // The feed is named for what it is; a rack in it keeps the rack's name.
        for (rack, name) in [(false, "Quiet Zone feed"), (true, "Audio Unit rack")] {
            let spec = try fedSpec(rate: 48_000, volume: 1, authorised: false, innerRack: rack)
            let stage = try XCTUnwrap(spec.stages.first { $0.kind == N60_STAGE_EXTERNAL.rawValue })
            XCTAssertEqual(SignalPathNames.name(of: stage), name)
        }
    }
}
