import CoreAudio
import XCTest
@testable import NotchSixty

/// E38 I9 S31 (G132): a Playback System select reports what the call did (`SystemSwitchOutcome`), never what a newer
/// switch left in the shared state. Real-host cases run at 48 and 384 kHz (the design key carries the session rate).
@MainActor
final class EQDesignOffMainS31Tests: XCTestCase {
    private func output(_ rate: Double) -> AudioOutputDevice {
        AudioOutputDevice(
            deviceID: 9_731, uid: "e38-s31", name: "S31", nominalSampleRate: rate,
            availableSampleRateRanges: [AudioSampleRateRange(minimum: 8_000, maximum: 384_000)], outputChannelCount: 2)
    }

    private func engine(rate: Double) throws -> AudioIOEngine {
        let engine = AudioIOEngine(deviceCatalog: OfflineOutputCatalog(devices: [output(rate)]))
        _ = try engine.refreshOutputDevices()
        try engine.selectOutput(uid: "e38-s31")
        let made = try CoreAudioTransportSession(testingSelectedOutput: output(rate), sampleRate: rate)
        made.markIOStartedForTesting()
        addTeardownBlock { @MainActor in made.stop(fadeOut: false) }
        try engine.installTestingStereoSession(made)
        return engine
    }

    private func root() -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func linear(_ gain: Double) -> StereoEQConfiguration {
        var configuration = EQRenderHarness.peakConfiguration(gainDB: gain, frequency: 1_000)
        configuration.phaseMode = .linearPhase
        return configuration
    }

    func testASupersededSelectReportsSupersededAndTheWinnerApplied() async throws {
        for rate in [48_000.0, 384_000.0] {
            let engine = try engine(rate: rate)
            let product = ProductProfileController(engine: engine, storageURL: root().appendingPathComponent("p.json"))
            let first = try XCTUnwrap(product.selectedSystemProfileID)
            try await engine.applyEQConfigurationOffMain(linear(4))
            let other = product.saveCurrentSystemProfile(named: "Other")
            product.selectSystemProfile(first)
            engine.eqFIRCache.removeAll()
            var winner: SystemSwitchOutcome?
            engine.eqOffMain.designWillStart = {
                engine.eqOffMain.designWillStart = nil
                winner = product.selectSystemProfile(first)  // a newer switch lands while this one designs
            }
            let outcome = await product.selectSystemProfileOffMain(other)
            XCTAssertEqual(outcome, .superseded, "\(rate)")
            XCTAssertEqual(winner, .applied, "\(rate)")
            XCTAssertEqual(product.selectedSystemProfileID, first, "\(rate)")
        }
    }

    func testAnUnknownIDIsNotFoundAndASelectThatAppliesIsApplied() async throws {
        let engine = try engine(rate: 48_000)
        let product = ProductProfileController(engine: engine, storageURL: root().appendingPathComponent("p.json"))
        let missing = await product.selectSystemProfileOffMain(UUID())
        XCTAssertEqual(missing, .notFound)
        XCTAssertEqual(product.selectSystemProfile(UUID()), .notFound)
        let other = product.saveCurrentSystemProfile(named: "Other")
        let applied = await product.selectSystemProfileOffMain(other)
        XCTAssertEqual(applied, .applied)
        XCTAssertEqual(product.selectedSystemProfileID, other)
    }

    /// The real host passes the call's outcome through: a ControlService select that the toolbar path supersedes is
    /// `.superseded` (not a refusal) and the toolbar's choice is the one left selected, at the same output and rate.
    func testAControlServiceSelectSupersededByTheToolbarPathIsNotARefusal() async throws {
        for rate in [48_000.0, 384_000.0] {
            let engine = try engine(rate: rate)
            let product = ProductController(audioEngine: engine)
            let profiles = product.profiles
            let a = profiles.saveCurrentSystemProfile(named: "A \(Int(rate))")
            try await engine.applyEQConfigurationOffMain(linear(3))
            let b = profiles.saveCurrentSystemProfile(named: "B \(Int(rate))")
            engine.eqFIRCache.removeAll()
            let service = ControlService(host: ProductControlHost(product: product), isEnabled: { true })
            var toolbar: Task<SystemSwitchOutcome, Never>?
            engine.eqOffMain.designWillStart = {
                engine.eqOffMain.designWillStart = nil
                toolbar = Task { @MainActor in await profiles.selectSystemProfileOffMain(b) }
            }
            let result = await service.perform(.selectSystem(a))
            let toolbarOutcome = await toolbar?.value
            XCTAssertEqual(result, .superseded, "\(rate)")
            XCTAssertNil(result.refusalReason)
            XCTAssertEqual(toolbarOutcome, .applied, "\(rate)")
            XCTAssertEqual(profiles.selectedSystemProfileID, b, "\(rate)")
            XCTAssertEqual(engine.routeConfiguration.selectedOutputUID, "e38-s31")
        }
    }
}
