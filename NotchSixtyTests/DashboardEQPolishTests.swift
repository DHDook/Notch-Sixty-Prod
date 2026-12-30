import AppKit
import SwiftUI
import XCTest
@testable import NotchSixty

/// E38 S56: the menu bar status colour, the Equalizer's mode pickers that never move, the Dashboard's health card and
/// feature cards, and the Playback card. Frames come from `LayoutFrameProbe`, since SwiftUI draws these itself.
@MainActor
final class DashboardEQPolishTests: XCTestCase {
    private var root: URL!
    /// The narrowest page: the 980 pt minimum window less the widest sidebar.
    private let minimumPageWidth: CGFloat = 690

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("s56-\(UUID().uuidString)")
        LayoutFrameProbe.frames = [:]
    }

    override func tearDown() async throws {
        LayoutFrameProbe.frames = nil
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: Menu bar status

    func testEveryLifecycleStateHasItsStatusTone() {
        for state in AudioLifecycleState.allCases {
            let status = ProcessingStatusPresentation(state, safeLaunch: false)
            let expected: ProcessingStatusPresentation.Tone
            switch state {
            case .running: expected = .on
            case .idle, .failed: expected = .off
            default: expected = .changing
            }
            XCTAssertEqual(status.tone, expected, "\(state)")
            XCTAssertFalse(status.label.isEmpty)
            let safe = ProcessingStatusPresentation(state, safeLaunch: true)
            XCTAssertEqual(safe.tone, .changing, "Safe Launch wins over \(state)")
            XCTAssertEqual(safe.label, "Safe Launch")
        }
        XCTAssertEqual(ProcessingStatusPresentation.Tone.on.color, Color.green)
        XCTAssertEqual(ProcessingStatusPresentation.Tone.off.color, Color.red)
        XCTAssertEqual(ProcessingStatusPresentation.Tone.changing.color, Color.orange)
        XCTAssertEqual(ProcessingStatusPresentation(.failed, safeLaunch: false).symbol, "exclamationmark.triangle.fill")
        XCTAssertEqual(ProcessingStatusPresentation(.idle, safeLaunch: false).label, "Stopped")
        XCTAssertEqual(ProcessingStatusPresentation(.running, safeLaunch: false).label, "Processing")
    }

    // MARK: Equalizer

    private let pickerNames = ["eq.channels", "eq.phase", "eq.compare", "eq.bypass"]

    private func equalizer(
        width: CGFloat, height: CGFloat, channels: EQChannelMode, phase: EQPhaseMode, narrowBand: Bool
    ) throws -> [String: CGRect] {
        let engine = AudioIOEngine()
        let profiles = ProductProfileController(engine: engine, storageURL: root.appendingPathComponent("\(UUID().uuidString).json"))
        if narrowBand { try engine.addEQBand(EQBand(frequencyHz: 30, gainDB: 6, q: 12)) }
        try engine.setEQChannelMode(channels)
        try engine.setEQPhaseMode(phase)
        LayoutFrameProbe.frames = [:]
        let page = HostedPage(
            ProductionEqualizerView(
                engine: engine, autoPreamp: EQAutoPreampController(engine: engine),
                comparison: profiles.eqComparison, audition: profiles.eqAudition),
            size: CGSize(width: width, height: height))
        page.settle()
        return LayoutFrameProbe.frames ?? [:]
    }

    private func assertPickersNeverMove(width: CGFloat, height: CGFloat) throws {
        try requireGraduated(.eqPageEnhancements)
        var reference: [String: CGRect]?
        var sawWarning = false
        for channels in EQChannelMode.allCases {
            for phase in EQPhaseMode.allCases {
                for narrow in [false, true] {
                    let frames = try equalizer(width: width, height: height, channels: channels, phase: phase, narrowBand: narrow)
                    let context = "\(channels) \(phase) narrow \(narrow) at \(width)"
                    for name in pickerNames + ["eq.details", "eq.graph"] { XCTAssertNotNil(frames[name], "\(name), \(context)") }
                    if let reference {
                        for name in pickerNames { XCTAssertEqual(frames[name], reference[name], "\(name) moved, \(context)") }
                        XCTAssertEqual(frames["eq.graph"]?.minY, reference["eq.graph"]?.minY, "graph moved, \(context)")
                        XCTAssertEqual(frames["eq.details"]?.height, reference["eq.details"]?.height, context)
                    } else {
                        reference = frames
                    }
                    for (name, frame) in frames where name.hasPrefix("eq.") && name != "eq.graph" {
                        XCTAssertLessThanOrEqual(frame.maxX, width + 0.5, "\(name) past the page, \(context)")
                    }
                    if phase == .linearPhase {
                        XCTAssertNotNil(frames["eq.length"], "Length stays, \(context)")
                        if frames["eq.warning"] != nil { sawWarning = true }
                    } else {
                        XCTAssertNil(frames["eq.length"], context)
                    }
                }
            }
        }
        XCTAssertTrue(sawWarning, "the narrow band shows the length warning")
    }

    func testEqualizerPickersNeverMoveAtTheMinimumWidth() throws {
        try assertPickersNeverMove(width: minimumPageWidth, height: 800)
    }

    func testEqualizerPickersNeverMoveAt1280() throws { try assertPickersNeverMove(width: 1_280, height: 800) }

    func testEqualizerPickersNeverMoveAt1920() throws { try assertPickersNeverMove(width: 1_920, height: 1_000) }

    // MARK: Dashboard

    private func dashboard(width: CGFloat, height: CGFloat) -> [String: CGRect] {
        let engine = AudioIOEngine()
        let profiles = ProductProfileController(engine: engine, storageURL: root.appendingPathComponent("\(UUID().uuidString).json"))
        LayoutFrameProbe.frames = [:]
        let page = HostedPage(
            ProductionStatusDashboardView(
                engine: engine, profiles: profiles, navigation: ProductionNavigation(), failsafeMessage: nil,
                resume: ResumeProcessingCoordinator(), inputPath: .tapOnly()),
            size: CGSize(width: width, height: height))
        page.settle()
        return LayoutFrameProbe.frames ?? [:]
    }

    /// Rows of frames, top to bottom, by their top edge.
    private func rows(_ frames: [CGRect]) -> [[CGRect]] {
        Dictionary(grouping: frames) { $0.minY.rounded() }.sorted { $0.key < $1.key }.map(\.value)
    }

    private func assertDashboard(width: CGFloat, height: CGFloat, health: [Int], cardsPerRow: Int) {
        let frames = dashboard(width: width, height: height)
        for (name, frame) in frames {
            XCTAssertLessThanOrEqual(frame.maxX, width + 0.5, "\(name) past the page at \(width)")
            XCTAssertGreaterThanOrEqual(frame.minX, -0.5, "\(name) before the page at \(width)")
        }
        let tiles = frames.filter { $0.key.hasPrefix("dashboard.health.") }.map(\.value)
        XCTAssertEqual(rows(tiles).map(\.count), health, "health columns at \(width)")
        for tile in tiles {
            XCTAssertEqual(tile.height, tiles[0].height, accuracy: 0.5, "health columns share a height at \(width)")
            XCTAssertEqual(tile.width, tiles[0].width, accuracy: 0.5, "health columns share a width at \(width)")
        }
        let cards = frames.filter { $0.key.hasPrefix("dashboard.card.") }.map(\.value)
        XCTAssertFalse(cards.isEmpty)
        let cardRows = rows(cards)
        XCTAssertEqual(cardRows.first?.count, min(cardsPerRow, cards.count), "cards per row at \(width)")
        for row in cardRows {
            for card in row { XCTAssertEqual(card.height, row[0].height, accuracy: 0.5, "a row of cards shares a height at \(width)") }
        }
    }

    func testDashboardColumnsAtBothReferenceSizesAndNarrow() {
        assertDashboard(width: 1_280, height: 800, health: [6], cardsPerRow: 3)
        assertDashboard(width: 1_920, height: 1_000, health: [6], cardsPerRow: 3)
        assertDashboard(width: 940, height: 780, health: [6], cardsPerRow: 3)
        assertDashboard(width: minimumPageWidth, height: 680, health: [3, 3], cardsPerRow: 2)
    }

    func testColumnCountsNeverLeaveOneAlone() {
        let health = ProductionStatusDashboardView.healthColumns
        for width in stride(from: CGFloat(400), through: 1_600, by: 1) {
            XCTAssertNotEqual(health.columns(width: width), 5)
            XCTAssertNotEqual(health.columns(width: width), 4)
            XCTAssertLessThanOrEqual(ProductionStatusDashboardView.cardColumns.columns(width: width), 3)
        }
    }

    // MARK: Playback

    private let playbackColumns = ["playback.input", "playback.output", "playback.rate", "playback.balance", "playback.mono"]

    func testPlaybackControlsShareOneLineWhenWide() throws {
        for size in [CGSize(width: 1_920, height: 1_000), CGSize(width: 1_280, height: 800)] {
            let frames = dashboard(width: size.width, height: size.height)
            let columns = try playbackColumns.map { try XCTUnwrap(frames[$0], $0) }
            for column in columns { XCTAssertEqual(column.minY, columns[0].minY, accuracy: 0.5, "one line at \(size.width)") }
            for (left, right) in zip(columns, columns.dropFirst()) {
                XCTAssertLessThanOrEqual(left.maxX, right.minX + 0.5, "in order, not overlapping, at \(size.width)")
            }
            let card = try XCTUnwrap(frames["playback.card"])
            XCTAssertLessThanOrEqual(columns[4].maxX, card.maxX + 0.5)
        }
    }

    func testBalanceAndMonoWrapTogetherWhenNarrow() throws {
        let frames = dashboard(width: minimumPageWidth, height: 800)
        let columns = try playbackColumns.map { try XCTUnwrap(frames[$0], $0) }
        let card = try XCTUnwrap(frames["playback.card"])
        for column in columns { XCTAssertLessThanOrEqual(column.maxX, card.maxX + 0.5, "nothing runs past the card") }
        XCTAssertEqual(columns[3].minY, columns[4].minY, accuracy: 0.5, "Balance and Mono stay together")
        if columns[3].minY != columns[0].minY {
            XCTAssertGreaterThan(columns[3].minY, columns[0].maxY - 0.5, "the second line is below the first")
        }
    }

    func testRescanIsForAnIdleEngineAndKeepsTheSelectedOutput() throws {
        for state in AudioLifecycleState.allCases {
            XCTAssertEqual(ProductionPlaybackControlsRow.canRescan(state), state == .idle, "\(state)")
        }
        let devices = ["a", "b"].enumerated().map { index, uid in
            AudioOutputDevice(
                deviceID: UInt32(index + 1), uid: uid, name: uid, nominalSampleRate: 48_000,
                availableSampleRateRanges: [AudioSampleRateRange(minimum: 48_000, maximum: 48_000)])
        }
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: devices))
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: "b")
        XCTAssertNil(ProductionPlaybackControlsRow.rescan(engine))
        XCTAssertEqual(engine.routeConfiguration.selectedOutputUID, "b")
    }
}
