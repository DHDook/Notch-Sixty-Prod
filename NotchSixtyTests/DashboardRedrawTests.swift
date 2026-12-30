import SwiftUI
import XCTest
@testable import NotchSixty

/// E23 (G127): a changed figure redraws the element showing it, not the Dashboard. Counted from the view bodies of the
/// hosted page, driving the same two inputs the running app does: the session totals and the telemetry.
@MainActor
final class DashboardRedrawTests: XCTestCase {
    /// Its own, so the test host's own Dashboard, which follows the hub's, is not counted.
    private let history = SessionEventHistory(store: nil)
    private var second = 0.0
    private var underruns: UInt64 = 64

    override func tearDown() async throws {
        ViewBodyProbe.counts = nil
    }

    private func observe(outputPeak: Float = 0, limiter: Float = 0) {
        second += 0.25
        var sample = SessionEventSample(now: Date().addingTimeInterval(second))
        sample.underrunFrames = underruns
        sample.outputPeakLinear = outputPeak
        sample.limiterReductionDB = limiter
        sample.sampleRate = 48_000
        history.observe(sample)
    }

    private func telemetry(load: Float, latency: Double = 10) -> DashboardTelemetry {
        var telemetry = DashboardTelemetry()
        telemetry.meanLoad = load
        telemetry.peakLoad = load * 2
        telemetry.latencyMilliseconds = latency
        telemetry.integratedLUFS = -18
        return telemetry
    }

    private func settle(_ page: HostedPage) async throws {
        for _ in 0..<6 {
            page.hosting.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    /// The bodies evaluated while `change` runs and SwiftUI applies it. The faceplate's readout rows are left out: any
    /// relayout of the page re-measures the faceplate's `ViewThatFits` alternatives, which evaluates them again. The same
    /// goes for the Input line inside the Playback row's `ViewThatFits` (`inputLine.body`, E23 G128).
    private func bodies(_ page: HostedPage, _ change: () -> Void) async throws -> [String: Int] {
        ViewBodyProbe.counts = [:]
        change()
        try await settle(page)
        let counts = (ViewBodyProbe.counts ?? [:]).filter { $0.key.hasPrefix("dashboard.") || $0.key == "faceplate.panel" }
        ViewBodyProbe.counts = nil
        return counts
    }

    func testAChangedFigureRedrawsOnlyWhatShowsIt() async throws {
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: []))
        let product = ProductController(audioEngine: engine)
        let live = DashboardLiveFigures()
        let page = HostedPage(ProductionStatusDashboardView(
            engine: engine, profiles: product.profiles, navigation: ProductionNavigation(), failsafeMessage: nil,
            resume: product.resume, inputPath: product.audioInputPath, live: live, history: history), size: CGSize(width: 1_280, height: 800))
        try await settle(page)
        observe()
        live.apply(telemetry(load: 0.05))
        try await settle(page)

        let silent = try await bodies(page) {
            for _ in 0..<20 {
                observe()
                live.apply(telemetry(load: 0.0501, latency: 10.01))   // jitter below what is shown
            }
        }
        XCTAssertEqual(silent, [:], "silence")

        let load = try await bodies(page) { live.apply(telemetry(load: 0.2)) }
        XCTAssertEqual(load, ["dashboard.health.load": 1])

        let dropout = try await bodies(page) {
            underruns += 100
            observe()
        }
        XCTAssertEqual(dropout, ["dashboard.health.dropouts": 1, "dashboard.attention": 1])

        // Music: load, headroom and the true peak all move on polls.
        var music: [String: Int] = [:]
        for poll in 1...4 {
            let counts = try await bodies(page) {
                observe(outputPeak: 0.1 * Float(poll))
                live.apply(telemetry(load: 0.2 + 0.05 * Float(poll)))
            }
            music.merge(counts, uniquingKeysWith: +)
        }
        XCTAssertNil(music["dashboard.root"])
        XCTAssertNil(music["faceplate.panel"])
        XCTAssertNil(music["dashboard.attention"])
        XCTAssertEqual(music["dashboard.health.load"], 4)
        XCTAssertEqual(music["dashboard.health.headroom"], 4)
        XCTAssertNil(music["dashboard.health.clipping"])
        XCTAssertNil(music["dashboard.health.dropouts"])
        XCTAssertNil(music["dashboard.health.latency"])
    }

    func testEachFigureCarriesWhatThePageShows() {
        let live = DashboardLiveFigures()
        live.follow(history)
        XCTAssertEqual(live.dropouts.value, "None")
        var sample = SessionEventSample(now: Date())
        sample.underrunFrames = 0
        history.observe(sample)
        sample.underrunFrames = 50
        sample.outputPeakLinear = 0.5
        history.observe(sample)
        XCTAssertEqual(live.dropouts.value, "1")
        XCTAssertEqual(live.events.count, 1)
        XCTAssertEqual(live.headroom.value, "6.0 dB")
        XCTAssertEqual(live.faceplateHeadroom, VUFaceplateText.headroom(history.health.remainingHeadroomDB))
        XCTAssertEqual(live.faceplatePeak, VUFaceplateText.truePeak(linearPeak: 0.5))
        live.apply(telemetry(load: 0.25), clockDriftAlarm: "drift", softwareVolumeWarning: nil)
        XCTAssertEqual(live.load.value, "25%")
        XCTAssertEqual(live.load.note, "peak 50%")
        XCTAssertEqual(live.clockDriftAlarm, "drift")
        history.noteStopped()
        XCTAssertEqual(live.dropouts.value, "None")
        XCTAssertEqual(live.headroom.value, "—")
    }
}
