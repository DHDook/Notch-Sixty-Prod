import AppKit
import SwiftUI
import XCTest
@testable import NotchSixty

/// Collects the reference transports the guided measurement makes (called from the capture task).
private final class TransportLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [ReferenceRoomTransport] = []
    func append(_ transport: ReferenceRoomTransport) { lock.lock(); items.append(transport); lock.unlock() }
    var all: [ReferenceRoomTransport] { lock.lock(); defer { lock.unlock() }; return items }
}

/// E38 S12 (I5, design note 5; G28): the suggested crossover through production wiring. The guided Bass step, the
/// Speakers page and the routing editor show the line from the S11 core; Use moves the crossover and the Bass step
/// redesigns from the same captures; the seat captures that feed it are full band with bass management on; flag off
/// changes nothing; the rows fit at both screen sizes.
@MainActor
final class CrossoverSuggestionShipTests: XCTestCase {
    static let allRates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    /// Drives the guided flow to the Bass step with bass management on (2.1, subwoofer on its own output) and measures
    /// `seats` seats. Returns the transports the measurement used.
    private func driveToBassStep(_ rig: OfflineSetupRig, seats: Int) async throws -> [ReferenceRoomTransport] {
        let log = TransportLog()
        rig.transports.configure = { log.append($0) }
        let model = rig.model
        model.begin()
        model.chooseOutput(uid: OfflineSetupRig.outputUID)
        model.chooseChannelCount(3)
        model.next()
        model.chooseBass(.dspToSubOutputs)
        model.next()
        model.selectMicrophone(uid: OfflineSetupRig.inputUID)
        model.acceptSweepLevel(measuredSPLdBC: 75)
        model.next()
        model.next()
        if !rig.engine.bassManagementConfiguration.enabled {
            try rig.profiles.setSelectedSystemBassManagementEnabled(true)
        }
        XCTAssertTrue(rig.engine.bassManagementConfiguration.enabled, "bass management is on while measuring")
        model.prepareMeasure()
        for _ in 1..<seats { model.addSeat() }
        await model.measureAll()
        model.next()
        await model.computeAlignment()
        model.applyAlignment()
        model.next()
        return log.all
    }

    /// The level of `samples` at `hz` (one DFT bin by Goertzel), in dB.
    private func levelDB(_ samples: [Float], hz: Double, rate: Double) -> Double {
        let w = 2 * Double.pi * hz / rate
        let coefficient = 2 * cos(w)
        var s1 = 0.0, s2 = 0.0
        for x in samples {
            let s0 = Double(x) + coefficient * s1 - s2
            s2 = s1
            s1 = s0
        }
        let power = s1 * s1 + s2 * s2 - coefficient * s1 * s2
        return 10 * log10(max(power, 1e-30))
    }

    // MARK: End to end, eight rates

    /// G28 and the Bass step: the seat captures behind the suggestion reach the speakers full band with bass management
    /// on, the line appears, Use moves the crossover and the design is redone from the same captures, and the Speakers
    /// page shows the same suggestion from the same captures.
    func testGuidedCapturesGiveTheSuggestionAndUseRedesignsBassAtEveryRate() async throws {
        for rate in Self.allRates {
            let label = "\(rate) Hz"
            let rig = try OfflineSetupRig(rate: rate, seats: 1)
            defer { rig.tearDown() }
            let transports = try await driveToBassStep(rig, seats: 1)
            let model = rig.model
            let crossoverHz = rig.engine.bassManagementConfiguration.frequencyHz

            // G28: every speaker feed is the measurement sweep itself, bit for bit, with no mains high-pass and no sub
            // low-pass in the sweep path.
            XCTAssertEqual(Set(transports.map(\.outputChannel)), [0, 1, 2], "\(label): both mains and the sub were measured")
            XCTAssertEqual(Set(transports.map(\.playedSweep)).count, 1, "\(label): mains and sub play the same sweep")
            for transport in transports {
                let feed = transport.lastFeed
                let sweep = transport.playedSweep
                XCTAssertGreaterThanOrEqual(feed.count, transport.leadInFrames + sweep.count, label)
                XCTAssertTrue(feed[..<transport.leadInFrames].allSatisfy { $0 == 0 }, "\(label): silent lead-in")
                XCTAssertEqual(Array(feed[transport.leadInFrames..<(transport.leadInFrames + sweep.count)]), sweep,
                               "\(label): output \(transport.outputChannel) plays the sweep unfiltered")
                XCTAssertTrue(feed[(transport.leadInFrames + sweep.count)...].allSatisfy { $0 == 0 }, "\(label): silent tail")
                // Full band: well below the crossover is as loud as well above it (a log sweep rises toward the bass).
                let low = levelDB(sweep, hz: 0.6 * crossoverHz, rate: rate)
                let high = levelDB(sweep, hz: 1_000, rate: rate)
                XCTAssertGreaterThan(low, high - 3, "\(label): no high-pass below \(crossoverHz) Hz on output \(transport.outputChannel)")
                XCTAssertGreaterThan(high, low - 20, "\(label): no low-pass above \(crossoverHz) Hz on output \(transport.outputChannel)")
            }

            // The Bass step: the line from those captures.
            model.crossoverSuggestEnabled = true
            model.computeBass()
            XCTAssertNotNil(model.bass, "\(label): \(model.message ?? "")")
            await model.crossoverSuggestionTask?.value
            var line = try XCTUnwrap(model.crossoverSuggestion, "\(label): the line appears")
            XCTAssertTrue(line.text.hasPrefix("Suggested: "), "\(label): \(line.text)")
            let suggested = try XCTUnwrap(line.suggestedHz, "\(label): \(line.text)")
            XCTAssertTrue(SystemSetupTopologyPreset.crossoverRangeHz.contains(suggested), "\(label): \(suggested) Hz")
            if line.isCurrent {
                // Move away from the suggestion so Use has something to do.
                var away = rig.engine.bassManagementConfiguration
                away.frequencyHz = suggested >= 100 ? suggested - 30 : suggested + 30
                try rig.profiles.replaceSelectedSystemBassManagement(away)
                model.computeBass()
                await model.crossoverSuggestionTask?.value
                line = try XCTUnwrap(model.crossoverSuggestion, label)
            }
            XCTAssertTrue(line.canUse, "\(label): \(line.text)")
            XCTAssertTrue(line.text.contains("now "), "\(label): the current crossover's score is shown: \(line.text)")
            let target = try XCTUnwrap(line.suggestedHz, label)

            let measured = rig.calibration.measurements.count
            await model.useCrossoverSuggestion()
            XCTAssertNil(model.message, label)
            XCTAssertEqual(rig.engine.bassManagementConfiguration.frequencyHz, target, "\(label): Use sets the crossover")
            XCTAssertEqual(rig.profiles.selectedSystemProfile?.state.bassManagement.frequencyHz, target, label)
            XCTAssertEqual(model.topologyPreset.crossoverHz, target, label)
            XCTAssertEqual(rig.calibration.measurements.count, measured, "\(label): no new measurement")
            XCTAssertNotNil(model.bass, "\(label): the bass design is redone")
            let after = try XCTUnwrap(model.crossoverSuggestion, label)
            XCTAssertTrue(after.isCurrent, "\(label): the suggestion is now the crossover in use: \(after.text)")
            XCTAssertFalse(after.canUse, label)
            await model.applyBass()
            XCTAssertTrue(model.choices.bassApplied, "\(label): \(model.message ?? "")")

            // The Speakers page reads the same captures and offers the same suggestion.
            let page = SpeakersArrangementEditorModel(engine: rig.engine, profiles: rig.profiles)
            page.crossoverSuggestEnabled = true
            XCTAssertEqual(page.speakerChoices.bass, .dspToSubOutputs, label)
            page.attach(calibration: rig.calibration)
            await page.crossoverSuggestionTask?.value
            let pageLine = try XCTUnwrap(page.speakersCrossoverSuggestion, "\(label): the Speakers page line appears")
            XCTAssertEqual(pageLine.suggestedHz, target, label)
            XCTAssertTrue(pageLine.isCurrent, label)
        }
    }

    /// E39 S6g: with output groups available, Use counts as in use, so the later steps stay open.
    func testUseLeavesTheLaterStepsOpenWithOutputGroups() async throws {
        try requireGraduated(.multiDAC)
        let flags = FeatureFlags()
        flags.setEnabled(true, for: .multiDAC)
        defer { flags.resetOverrides() }
        let rig = try OfflineSetupRig(rate: 48_000, seats: 1)
        defer { rig.tearDown() }
        _ = try await driveToBassStep(rig, seats: 1)
        let model = rig.model
        var away = rig.engine.bassManagementConfiguration
        away.frequencyHz = 140
        try rig.profiles.replaceSelectedSystemBassManagement(away)
        model.crossoverSuggestEnabled = true
        model.computeBass()
        await model.crossoverSuggestionTask?.value
        XCTAssertTrue(model.crossoverSuggestion?.canUse == true, model.crossoverSuggestion?.text ?? "no line")
        await model.useCrossoverSuggestion()
        XCTAssertEqual(rig.engine.bassManagementConfiguration.frequencyHz, model.topologyPreset.crossoverHz)
        XCTAssertEqual(model.choices.crossoverSlope, model.topologyPreset.slope)
        model.open(.topology)
        model.open(.measure)
        XCTAssertEqual(model.step, .measure, model.message ?? "")
        model.cancel()
    }

    /// The Speakers page's Use writes the crossover through the arrangement path, and several seats still suggest.
    func testSpeakersPageUseMovesTheCrossover() async throws {
        let rig = try OfflineSetupRig(rate: 48_000)
        defer { rig.tearDown() }
        _ = try await driveToBassStep(rig, seats: 3)
        var away = rig.engine.bassManagementConfiguration
        away.frequencyHz = 150
        try rig.profiles.replaceSelectedSystemBassManagement(away)
        let page = SpeakersArrangementEditorModel(engine: rig.engine, profiles: rig.profiles)
        page.crossoverSuggestEnabled = true
        page.attach(calibration: rig.calibration)
        await page.crossoverSuggestionTask?.value
        let line = try XCTUnwrap(page.speakersCrossoverSuggestion)
        let hz = try XCTUnwrap(line.suggestedHz, line.text)
        XCTAssertNotEqual(hz, 150, "the scan stops below 150 Hz for this room")
        XCTAssertTrue(line.canUse, line.text)
        page.useSpeakersCrossoverSuggestion()
        XCTAssertEqual(page.topologyPreset.crossoverHz, hz)
        XCTAssertEqual(rig.engine.bassManagementConfiguration.frequencyHz, hz, page.message ?? "")
        await page.crossoverSuggestionTask?.value
        XCTAssertEqual(page.speakersCrossoverSuggestion?.isCurrent, true)
    }

    // MARK: Hidden and flag off

    func testNoCapturesHideTheLine() async throws {
        let bass = BassManagementConfiguration()
        XCTAssertNil(CrossoverSuggestionPlanner.bassLine(
            sources: [.speaker(.frontLeft), .speaker(.frontRight), .subwoofer(0)], seats: [], measurements: [],
            sampleRate: 48_000, bass: bass))
        let rig = try OfflineSetupRig(rate: 48_000)
        defer { rig.tearDown() }
        let page = SpeakersArrangementEditorModel(engine: rig.engine, profiles: rig.profiles)
        page.crossoverSuggestEnabled = true
        page.attach(calibration: rig.calibration)
        await page.crossoverSuggestionTask?.value
        XCTAssertNil(page.speakersCrossoverSuggestion, "no captures, no line")
        XCTAssertNil(CrossoverSuggestionPlanner.wayLines(twoWaySpeaker(rate: 48_000, captures: false).speaker),
                     "a way without a capture hides the routing lines")
    }

    func testFlagOffLeavesTheBassStepAndPagesUnchanged() async throws {
        let rig = try OfflineSetupRig(rate: 48_000, seats: 1)
        defer { rig.tearDown() }
        _ = try await driveToBassStep(rig, seats: 1)
        let model = rig.model
        model.crossoverSuggestEnabled = false
        model.computeBass()
        XCTAssertNil(model.crossoverSuggestion)
        XCTAssertNil(model.crossoverSuggestionTask)
        let off = try XCTUnwrap(model.bass)
        let before = rig.engine.bassManagementConfiguration
        await model.useCrossoverSuggestion()
        XCTAssertEqual(rig.engine.bassManagementConfiguration, before, "Use does nothing with the flag off")

        // With the flag on the default LR24 split passes (2, 4), which is the optimiser's bit-identical default.
        model.crossoverSuggestEnabled = true
        model.computeBass()
        let on = try XCTUnwrap(model.bass)
        XCTAssertEqual(on.rows.map(\.gainDB), off.rows.map(\.gainDB))
        XCTAssertEqual(on.rows.map(\.delayMilliseconds), off.rows.map(\.delayMilliseconds))
        XCTAssertEqual(on.rows.map(\.polarityInverted), off.rows.map(\.polarityInverted))
        model.crossoverSuggestionTask?.cancel()

        let page = SpeakersArrangementEditorModel(engine: rig.engine, profiles: rig.profiles)
        page.crossoverSuggestEnabled = false
        page.attach(calibration: rig.calibration)
        XCTAssertNil(page.crossoverSuggestionTask)
        XCTAssertNil(page.speakersCrossoverSuggestion)
    }

    func testFamilyAndOrderFollowTheSlope() {
        XCTAssertEqual(CrossoverSuggestionPlanner.familyAndOrder(of: .linkwitzRiley24).family, N60_XOVER_FAMILY_LINKWITZ_RILEY)
        XCTAssertEqual(CrossoverSuggestionPlanner.familyAndOrder(of: .linkwitzRiley24).order, 4)
        XCTAssertEqual(CrossoverSuggestionPlanner.familyAndOrder(of: .linkwitzRiley48).order, 8)
    }

    func testTheFlagIsGraduated() {
        XCTAssertTrue(FeatureFlag.all.contains(.crossoverSuggest))
        XCTAssertTrue(FeatureFlag.crossoverSuggest.graduated)
        XCTAssertEqual(FeatureFlag.crossoverSuggest.id, "e38.crossover-suggest")
    }

    // MARK: Routed two-way (notes 3, 4)

    /// A driver as Butterworth edges, as the S11 core tests build it.
    private func capture(highPass: Double, lowPass: Double?, levelDB: Double) -> CrossoverCore.ResponseCapture {
        var frequencies: [Double] = []
        var levels: [Double] = []
        var f = 20.0
        while f <= 20_000 {
            var power = 1 / (1 + pow(highPass / f, 4))
            if let lowPass { power /= 1 + pow(f / lowPass, 4) }
            frequencies.append(f)
            levels.append(levelDB + 10 * log10(power))
            f *= pow(2, 1.0 / 24)
        }
        return CrossoverCore.ResponseCapture(frequenciesHz: frequencies, levelsDB: levels)
    }

    private func twoWaySpeaker(rate: Double, captures: Bool) -> (model: SpeakerRoutingEditorModel, speaker: RoutedSpeaker) {
        let m = SpeakerRoutingEditorModel(context: SpeakerRoutingContext(programLanes: 2, subwoofers: 0, sampleRate: rate))
        let ep = { (i: UInt32) in PhysicalOutputEndpoint(deviceUID: "dev", channelIndex: i) }
        XCTAssertTrue(m.applyTemplate(
            .twoWay,
            mains: [.init(lane: 0, name: "Left", endpoints: [ep(0), ep(1)]),
                    .init(lane: 1, name: "Right", endpoints: [ep(2), ep(3)])],
            crossoverHz: [2_400]))
        let speaker = m.configuration.speakers[0]
        let ways = CrossoverSuggestionPlanner.orderedWays(speaker)
        m.editWay(ways[0].id, speaker: speaker.id) {
            $0.role = .woofer
            if captures { $0.linearisation = RoutedWayLinearisation(nearField: self.capture(highPass: 40, lowPass: 6_000, levelDB: 88)) }
        }
        m.editWay(ways[1].id, speaker: speaker.id) {
            $0.role = .tweeter
            $0.lowestSafeHz = 1_600
            if captures { $0.linearisation = RoutedWayLinearisation(nearField: self.capture(highPass: 900, lowPass: nil, levelDB: 92)) }
        }
        return (m, m.configuration.speakers[0])
    }

    /// E36 S12: a converted tweeter's old 400 Hz corner keeps it playing, but is never a suggestion's lower bound.
    func testASuggestionGoesByTheTypesLimitNotAnInheritedCorner() throws {
        var (_, speaker) = twoWaySpeaker(rate: 48_000, captures: true)
        let index = try XCTUnwrap(speaker.ways.firstIndex { $0.role == .tweeter })
        speaker.ways[index].lowestSafeHz = nil
        speaker.ways[index].roleInferred = true
        speaker.ways[index].inheritedLowestSafeHz = 400
        let suggested = try XCTUnwrap(CrossoverSuggestionPlanner.wayLines(speaker)?.first?.line.suggestedHz)
        XCTAssertGreaterThanOrEqual(suggested, 1_500)
    }

    func testRoutedTwoWaySuggestsAtOrAboveTheLowestSafeFrequencyAndUseMovesBothEdges() throws {
        for rate in Self.allRates {
            let label = "\(rate) Hz"
            let (model, speaker) = twoWaySpeaker(rate: rate, captures: true)
            let lines = try XCTUnwrap(CrossoverSuggestionPlanner.wayLines(speaker), label)
            XCTAssertEqual(lines.count, 1, label)
            let line = lines[0]
            let hz = try XCTUnwrap(line.line.suggestedHz, "\(label): \(line.line.text)")
            XCTAssertGreaterThanOrEqual(hz, 1_600, "\(label): never below the tweeter's lowest safe frequency")
            XCTAssertTrue(line.line.text.contains("no distortion data"), "\(label): \(line.line.text)")
            XCTAssertTrue(line.title.contains(" to "), "\(label): \(line.title)")

            model.useSuggestedCrossover(line, speaker: speaker)
            let edited = model.configuration.speakers[0]
            let ways = CrossoverSuggestionPlanner.orderedWays(edited)
            XCTAssertEqual(ways[0].lowPass?.cornerHz, hz, "\(label): the woofer's low-pass moves")
            XCTAssertEqual(ways[1].highPass?.cornerHz, hz, "\(label): the tweeter's high-pass moves")
            XCTAssertEqual(ways[0].lowPass?.family, speaker.ways.first { $0.id == ways[0].id }?.lowPass?.family, label)
            XCTAssertEqual(ways[0].lowPass?.order, speaker.ways.first { $0.id == ways[0].id }?.lowPass?.order, label)
            let again = try XCTUnwrap(CrossoverSuggestionPlanner.wayLines(edited)?.first, label)
            XCTAssertTrue(again.line.isCurrent, "\(label): \(again.line.text)")

            // A bypassed linearisation still feeds the suggestion.
            model.setLinearisationBypassed(true, way: ways[1].id)
            let bypassedSpeaker = model.configuration.speakers[0]
            XCTAssertNil(CrossoverSuggestionPlanner.wayLines(bypassedSpeaker), label)
            XCTAssertNotNil(CrossoverSuggestionPlanner.wayLines(bypassedSpeaker, bypassed: model.bypassedLinearisations), label)
        }
    }

    // MARK: Screen fit (AGENTS.md section 13)

    /// Hosted SwiftUI buttons are drawn without an `NSButton` on this OS, so the check is the laid-out frames and the
    /// fitting width; the model tests cover what the rows show.
    @discardableResult
    private func assertFits<V: View>(_ view: V, _ name: String) -> HostedPage? {
        var last: HostedPage?
        for size in [CGSize(width: 1_280, height: 800), CGSize(width: 1_920, height: 1_000)] {
            for width in [size.width, 640] {
                let page = HostedPage(view.frame(width: width), size: CGSize(width: width, height: size.height))
                var views = 0
                func walk(_ v: NSView) {
                    let frame = v.convert(v.bounds, to: page.hosting)
                    if !(v is NSScroller), frame.width > 0 {
                        views += 1
                        XCTAssertGreaterThanOrEqual(frame.minX, -0.5, "\(name): \(type(of: v)) left of the page at \(width)")
                        XCTAssertLessThanOrEqual(frame.maxX, width + 0.5, "\(name): \(type(of: v)) past the page at \(width)")
                    }
                    v.subviews.forEach(walk)
                }
                walk(page.hosting)
                XCTAssertGreaterThanOrEqual(views, 1, "\(name) laid out at \(width)")
                XCTAssertLessThanOrEqual(page.hosting.fittingSize.width, width + 0.5, "\(name) wider than \(width)")
                last = page
            }
        }
        return last
    }

    func testTheRowsFitAtBothSizes() async throws {
        let long = CrossoverSuggestionLine(
            suggestedHz: 95, text: "Suggested: 95 Hz (2.1 dB; now 3.4 dB; no distortion data).", isCurrent: false)
        XCTAssertTrue(long.canUse)
        assertFits(CrossoverSuggestionLineView(line: long) {}, "line")

        let rig = try OfflineSetupRig(rate: 48_000, seats: 1)
        defer { rig.tearDown() }
        _ = try await driveToBassStep(rig, seats: 1)
        rig.model.crossoverSuggestEnabled = true
        var away = rig.engine.bassManagementConfiguration
        away.frequencyHz = 150
        try rig.profiles.replaceSelectedSystemBassManagement(away)
        rig.model.computeBass()
        await rig.model.crossoverSuggestionTask?.value
        XCTAssertEqual(rig.model.crossoverSuggestion?.canUse, true)
        assertFits(SystemSetupBassStep(model: rig.model), "Bass step")

        let page = SpeakersArrangementEditorModel(engine: rig.engine, profiles: rig.profiles)
        page.crossoverSuggestEnabled = true
        page.attach(calibration: rig.calibration)
        await page.crossoverSuggestionTask?.value
        XCTAssertEqual(page.speakersCrossoverSuggestion?.canUse, true)
        assertFits(SystemSetupSpeakersStep(model: page), "Speakers step")

        let (routing, speaker) = twoWaySpeaker(rate: 48_000, captures: true)
        assertFits(RoutingCrossoverSuggestionRows(model: routing, speaker: speaker, enabled: true), "routing rows")
    }
}
