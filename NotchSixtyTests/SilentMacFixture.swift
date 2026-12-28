import XCTest
@testable import NotchSixty

/// E36 (G66, G67): processing off and the Mac kept silent, over any test engine with fake devices. The production product,
/// silent start and hold; the Mac's output and the holding tap are in memory.
@MainActor
struct SilentMac {
    let product: ProductController
    let output: DriverInputCoordinatorTests.FakeOutput
    let hold: MacOutputHold
    /// How often the holding tap was put up.
    let holds = Count()

    @MainActor final class Count { var value = 0 }

    /// `engine` must be running on `uid`, which is also what the Mac plays to.
    init(_ engine: AudioIOEngine, playingOn uid: String, root: URL, appsFollow: Duration = .zero) throws {
        try requireGraduated(.silenceWhenOff)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "SilentMac-\(UUID().uuidString)"))
        defaults.set(true, forKey: PreferenceKeys.Application.systemAudioHasRun)
        product = ProductController(
            audioEngine: engine, processingOffSilenceDefaults: defaults,
            storageDirectory: root.appendingPathComponent("silent-\(UUID().uuidString)"), audioInputPath: .tapOnly())
        output = DriverInputCoordinatorTests.FakeOutput()
        output.current = uid
        var timing = MacOutputHold.Timing()
        timing.firstCallback = .milliseconds(100)
        timing.moveConfirmed = .milliseconds(100)
        timing.running = .seconds(5)
        timing.appsFollow = appsFollow
        timing.alive = .milliseconds(50)
        timing.keptCheck = .milliseconds(20)
        hold = MacOutputHold(
            engine: engine, output: output, makeTap: { [holds] in holds.value += 1; return InertHoldingTap() }, driver: nil,
            followsMacOS: { false }, timing: timing)
        engine.transport.macOutputHold = hold
        engine.switchProcessingOff()
        XCTAssertTrue(engine.isRunningSilentWhileOff)
    }

    /// Waits for a change made behind the hold to finish.
    func settled(_ engine: AudioIOEngine) async {
        let end = Date().addingTimeInterval(10)
        while engine.transport.outputSwitchInProgress, Date() < end { try? await Task.sleep(for: .milliseconds(2)) }
        XCTAssertFalse(engine.transport.outputSwitchInProgress)
    }
}
