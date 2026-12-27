import XCTest
@testable import NotchSixty

/// E8 S14 (`e8.active-commissioning`): mute, solo, Identify and the safe first start.
@MainActor
final class SpeakerCommissioningTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    private func ep(_ i: UInt32, uid: String = "dev") -> PhysicalOutputEndpoint { PhysicalOutputEndpoint(deviceUID: uid, channelIndex: i) }
    private func spec(_ hz: Double) -> CrossoverCore.FilterSpec { .init(family: .linkwitzRiley, order: 4, cornerHz: hz) }

    private func twoWay() -> SpeakerRoutingConfiguration {
        SpeakerRoutingConfiguration(speakers: [RoutedSpeaker(name: "L", source: .program(0), ways: [
            RoutedWay(name: "Woofer", endpoint: ep(0), lowPass: spec(2_500), limiter: RoutingLimiter(), role: .woofer),
            RoutedWay(name: "Tweeter", endpoint: ep(1), highPass: spec(2_500), limiter: RoutingLimiter(), role: .tweeter),
        ])])
    }

    private func ids(_ routing: SpeakerRoutingConfiguration) -> (woofer: UUID, tweeter: UUID) {
        (routing.allWays[0].id, routing.allWays[1].id)
    }

    // MARK: State machine

    func testMuteAndSoloStateMachine() {
        let routing = twoWay()
        let (w, t) = ids(routing)
        var state = SpeakerCommissioningState()
        XCTAssertTrue(state.isDefault)
        XCTAssertFalse(state.isSilenced(w))
        state.muted = [w]
        XCTAssertTrue(state.isSilenced(w)); XCTAssertFalse(state.isSilenced(t))
        XCTAssertTrue(state.hasMuteOrSolo)
        state.soloed = [w]            // solo wins over nothing, mute still silences the muted way
        XCTAssertTrue(state.isSilenced(w)); XCTAssertTrue(state.isSilenced(t))
        state.muted = []
        XCTAssertFalse(state.isSilenced(w)); XCTAssertTrue(state.isSilenced(t))
        // Identify: only its way sounds, whatever else is set.
        state.identifying = t
        XCTAssertTrue(state.isSilenced(w)); XCTAssertFalse(state.isSilenced(t))
        // Hold: everything silent until Identify names a way.
        state = SpeakerCommissioningState(holdProgramme: true)
        XCTAssertTrue(state.isSilenced(w)); XCTAssertTrue(state.isSilenced(t))
        state.identifying = w
        XCTAssertFalse(state.isSilenced(w)); XCTAssertTrue(state.isSilenced(t))
    }

    func testSoloAndIdentifyDoNotSurviveAStopButMuteStays() {
        let (w, t) = ids(twoWay())
        let state = SpeakerCommissioningState(muted: [t], soloed: [w], identifying: w, holdProgramme: true)
        let cleared = state.clearingTransient()
        XCTAssertEqual(cleared.muted, [t])
        XCTAssertTrue(cleared.soloed.isEmpty)
        XCTAssertNil(cleared.identifying)
        // A way that left the profile is dropped.
        let pruned = state.pruned(to: [t])
        XCTAssertEqual(pruned.muted, [t]); XCTAssertTrue(pruned.soloed.isEmpty); XCTAssertNil(pruned.identifying)
    }

    // MARK: The overlay renders silence

    private func render(_ routing: SpeakerRoutingConfiguration, rate: Double) throws -> (woofer: [Float], tweeter: [Float]) {
        let base = UnifiedGraphConfiguration(sampleRate: rate, lanes: [UnifiedGraphLane(), UnifiedGraphLane()])
        let config = try SpeakerRoutingCompiler.compile(routing, onto: base)
        let host = try UnifiedGraphHost(spec: try config.makeSpec())
        defer { host.release() }
        let block = 512
        var seed: UInt32 = 12_345
        func noise() -> Float {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            return (Float(seed >> 8) / Float(1 << 24) - 0.5) * 0.2
        }
        var woofer: [Float] = [], tweeter: [Float] = []
        for _ in 0..<24 {
            var planar = [[Float]](repeating: [Float](repeating: 0, count: block), count: Int(host.inputChannels))
            planar[0] = (0..<block).map { _ in noise() }
            let out = try host.processOffline(input: planar, frames: block)
            let first = Int(host.outputChannels) - 2
            woofer += out[first]; tweeter += out[first + 1]
        }
        return (woofer, tweeter)
    }

    private func peak(_ x: [Float]) -> Float { x.reduce(0) { max($0, abs($1)) } }

    func testMuteIsExactSilenceAndNothingElseChangesAtEveryRate() throws {
        let routing = twoWay()
        let (w, _) = ids(routing)
        for rate in Self.rates {
            let plain = try render(routing, rate: rate)
            // Nothing silenced: the overlay (pass entries at gain 0) is bit-identical to the plain routing.
            let passthrough = try render(routing.applyingCommissioning(SpeakerCommissioningState()).routing, rate: rate)
            XCTAssertEqual(plain.woofer, passthrough.woofer, "\(rate) woofer")
            XCTAssertEqual(plain.tweeter, passthrough.tweeter, "\(rate) tweeter")
            XCTAssertGreaterThan(peak(plain.woofer), 1e-4, "\(rate)")
            // Mute the woofer: its lane is exactly zero, the tweeter lane is untouched.
            var state = SpeakerCommissioningState(); state.muted = [w]
            let muted = try render(routing.applyingCommissioning(state).routing, rate: rate)
            XCTAssertEqual(peak(muted.woofer), 0, "\(rate) woofer silent")
            XCTAssertEqual(muted.tweeter, plain.tweeter, "\(rate) tweeter unchanged")
        }
    }

    func testHeldFirstStartPublishesSilenceAndConfirmingReleasesIt() throws {
        let routing = twoWay()
        let held = try render(routing.applyingCommissioning(SpeakerCommissioningState(holdProgramme: true)).routing, rate: 48_000)
        XCTAssertEqual(peak(held.woofer), 0); XCTAssertEqual(peak(held.tweeter), 0)
        let released = try render(routing.applyingCommissioning(SpeakerCommissioningState()).routing, rate: 48_000)
        XCTAssertGreaterThan(peak(released.woofer), 1e-4); XCTAssertGreaterThan(peak(released.tweeter), 1e-4)
    }

    func testSoloAndIdentifyLeaveOnlyOneWayAndSilenceRawOutputs() throws {
        var routing = twoWay()
        routing.matrix = [RoutingMatrixEntry(source: .program(1), output: ep(5), gain: 1)]
        let (w, t) = ids(routing)
        var state = SpeakerCommissioningState(); state.soloed = [t]
        let overlay = routing.applyingCommissioning(state).routing
        XCTAssertEqual(overlay.matrix.first?.gain, 0, "raw output silenced by solo")
        let cancels = overlay.matrix.filter { $0.output == ep(0) }
        XCTAssertEqual(cancels.map(\.gain), [-1])
        XCTAssertEqual(overlay.matrix.filter { $0.output == ep(1) }.map(\.gain), [0])
        // Mute alone leaves a raw output alone.
        var mute = SpeakerCommissioningState(); mute.muted = [w]
        XCTAssertEqual(routing.applyingCommissioning(mute).routing.matrix.first?.gain, 1)
    }

    func testEntryCountIsStableSoSilencingIsALiveGainEdit() {
        let routing = twoWay()
        let (w, _) = ids(routing)
        var muted = SpeakerCommissioningState(); muted.muted = [w]
        let a = routing.applyingCommissioning(SpeakerCommissioningState()).routing
        let b = routing.applyingCommissioning(muted).routing
        XCTAssertEqual(a.matrix.map(\.output), b.matrix.map(\.output))
        XCTAssertEqual(a.matrix.map(\.source), b.matrix.map(\.source))
        XCTAssertEqual(a.outputEndpoints, routing.outputEndpoints)
    }

    func testDisabledRoutingAndFullOutputsAreHandled() {
        var off = twoWay(); off.enabled = false
        XCTAssertEqual(off.applyingCommissioning(SpeakerCommissioningState(holdProgramme: true)).routing, off)
        var full = twoWay()
        full.matrix = (0..<(Int(N60_ROUTE_MAX_ENTRIES) - 1)).map { _ in RoutingMatrixEntry(source: .program(1), output: ep(0), gain: 0) }
        let (w, _) = ids(full)
        var muted = SpeakerCommissioningState(); muted.muted = [w]
        XCTAssertEqual(full.applyingCommissioning(muted).unsilenceable, [w])
    }

    // MARK: Identify

    func testIdentifyStaysInsideThePassbandAtEveryRate() throws {
        let routing = twoWay()
        for rate in Self.rates {
            for way in routing.allWays {
                let settings = try SpeakerIdentify.settings(for: way, sampleRate: rate)
                let band = try XCTUnwrap(way.protectedPassband(sampleRate: rate))
                XCTAssertEqual(settings.kind, .bandLimitedPink)
                XCTAssertEqual(settings.levelDB, -40)
                XCTAssertGreaterThanOrEqual(settings.lowHz, band.lowerBound - 1e-9, "\(way.name) \(rate)")
                XCTAssertLessThanOrEqual(settings.highHz, band.upperBound + 1e-9, "\(way.name) \(rate)")
                XCTAssertNotNil(settings.stageParams(active: true, sampleRate: rate))
            }
            // The tweeter band starts well above its high-pass corner (the guard factor).
            let tweeter = try SpeakerIdentify.settings(for: routing.allWays[1], sampleRate: rate)
            XCTAssertGreaterThanOrEqual(tweeter.lowHz, 2_500 * RoutedWay.protectedGuardFactor - 1e-9)
        }
    }

    func testIdentifyRefusesAWayWithNoProtectingFilter() {
        var unprotected = twoWay().allWays[1]
        unprotected.highPass = nil
        XCTAssertThrowsError(try SpeakerIdentify.settings(for: unprotected, sampleRate: 48_000)) {
            XCTAssertEqual($0 as? SpeakerIdentifyError, .noProtectingFilter)
        }
        var noLimiter = twoWay().allWays[1]
        noLimiter.limiter = nil
        XCTAssertThrowsError(try SpeakerIdentify.settings(for: noLimiter, sampleRate: 48_000))
    }

    func testIdentifySelectionFollowsTheSpeakerSource() {
        let program = RoutedSpeaker(source: .program(1), ways: [])
        XCTAssertEqual(SpeakerIdentify.selection(for: program), .lane(1))
        let sub = RoutedSpeaker(source: .sub(0), ways: [])
        XCTAssertEqual(SpeakerIdentify.selection(for: sub), .allProgram(includeLFE: false))
    }

    // MARK: Confirmations

    func testUnconfirmedRoutingNeedsAChecksAndReassignmentClearsIt() {
        var routing = twoWay()
        var known = SpeakerCommissioningConfirmations()
        XCTAssertEqual(known.unconfirmedWays(in: routing, deviceUID: "dev").count, 2, "a new routing needs the check")
        known.confirm(routing.allWays.map(\.id), in: routing, deviceUID: "dev")
        XCTAssertTrue(known.unconfirmedWays(in: routing, deviceUID: "dev").isEmpty)
        XCTAssertEqual(known.unconfirmedWays(in: routing, deviceUID: "other").count, 2, "per device UID")
        // Swap the two output channels (the swapped-cable case): both ways need checking again.
        routing.speakers[0].ways[0].endpoint = ep(1)
        routing.speakers[0].ways[1].endpoint = ep(0)
        XCTAssertEqual(known.unconfirmedWays(in: routing, deviceUID: "dev").count, 2)
        known.reconcile(with: routing)
        XCTAssertNil(known.byDevice["dev"], "reassignment clears the stored answers")
        // A role change on one way only needs that way checked.
        var routing2 = twoWay()
        var known2 = SpeakerCommissioningConfirmations()
        known2.confirm(routing2.allWays.map(\.id), in: routing2, deviceUID: "dev")
        routing2.speakers[0].ways[1].role = .midrange
        XCTAssertEqual(known2.unconfirmedWays(in: routing2, deviceUID: "dev"), [routing2.allWays[1].id])
        routing2.enabled = false
        XCTAssertTrue(known2.unconfirmedWays(in: routing2, deviceUID: "dev").isEmpty)
    }

    func testConfirmationStoreRoundTrips() throws {
        let suite = try XCTUnwrap(UserDefaults(suiteName: testSuiteName("E8S14-\(UUID().uuidString)")))
        let store = SpeakerCommissioningConfirmationStore(defaults: suite, key: "k")
        XCTAssertEqual(store.load(), SpeakerCommissioningConfirmations())
        let routing = twoWay()
        var value = SpeakerCommissioningConfirmations()
        value.confirm(routing.allWays.map(\.id), in: routing, deviceUID: "dev")
        store.save(value)
        XCTAssertEqual(store.load(), value)
    }

    // MARK: Dashboard

    func testDashboardShowsUnconfirmedAndMutedNotices() {
        var inputs = DashboardInputs()
        XCTAssertFalse(DashboardModel.attention(inputs).contains { $0.kind == .routingUnconfirmed || $0.kind == .waysMutedOrSoloed })
        inputs.unconfirmedWays = 2
        inputs.mutedOrSoloedWays = 1
        let items = DashboardModel.attention(inputs)
        let unconfirmed = items.first { $0.kind == .routingUnconfirmed }
        XCTAssertEqual(unconfirmed?.destination, .init(.speakers))
        XCTAssertEqual(unconfirmed?.isWarning, true)
        XCTAssertEqual(items.first { $0.kind == .waysMutedOrSoloed }?.destination, .init(.speakers))
    }

    // MARK: Controller with a fake host

    @MainActor
    private final class FakeHost: SpeakerCommissioningHost {
        var commissioningState = SpeakerCommissioningState()
        var speakerRoutingConfiguration: SpeakerRoutingConfiguration?
        var commissioningRunning = true
        var confirmations = SpeakerCommissioningConfirmations()
        var played: [UUID] = []
        var stops = 0
        var playError: Error?
        var log: [String] = []

        func setCommissioningState(_ state: SpeakerCommissioningState) throws {
            log.append("state identifying=\(state.identifying != nil)")
            commissioningState = state
        }
        func playIdentify(way wayID: UUID) throws {
            log.append("play")
            if let playError { throw playError }
            played.append(wayID)
        }
        func stopIdentify() throws { log.append("stop"); stops += 1 }
        func unconfirmedCommissioningWays(deviceUID: String?) -> [UUID] {
            guard let routing = speakerRoutingConfiguration else { return [] }
            return confirmations.unconfirmedWays(in: routing, deviceUID: "dev")
        }
        func confirmCommissioningWays(_ ids: [UUID]) throws {
            guard let routing = speakerRoutingConfiguration else { return }
            confirmations.confirm(ids, in: routing, deviceUID: "dev")
            if unconfirmedCommissioningWays(deviceUID: nil).isEmpty { commissioningState.holdProgramme = false }
        }
    }

    func testControllerMuteSoloAndClear() {
        let host = FakeHost(); host.speakerRoutingConfiguration = twoWay()
        let (w, t) = ids(host.speakerRoutingConfiguration!)
        let controller = SpeakerCommissioningController(host: host)
        controller.toggleMute(w); controller.toggleSolo(t)
        XCTAssertTrue(controller.isMuted(w)); XCTAssertTrue(controller.isSoloed(t))
        XCTAssertEqual(controller.silencedWayCount, 1)
        controller.sessionStopped()
        XCTAssertTrue(controller.isMuted(w)); XCTAssertFalse(controller.isSoloed(t))
        controller.clearAll()
        XCTAssertTrue(host.commissioningState.isDefault)
    }

    func testIdentifySilencesOthersBeforeNoiseAndStopsNoiseBeforeRestoring() async throws {
        let host = FakeHost(); host.speakerRoutingConfiguration = twoWay()
        let (_, t) = ids(host.speakerRoutingConfiguration!)
        let controller = SpeakerCommissioningController(host: host)
        controller.identifyHold = .milliseconds(20)
        controller.identify(t)
        XCTAssertEqual(host.log, ["state identifying=true", "play"])
        XCTAssertTrue(controller.isIdentifying(t))
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(host.log, ["state identifying=true", "play", "stop", "state identifying=false"])
        XCTAssertFalse(controller.isIdentifying(t))
    }

    func testIdentifyRefusedPutsTheStateBack() {
        let host = FakeHost(); host.speakerRoutingConfiguration = twoWay()
        host.playError = SpeakerIdentifyError.noProtectingFilter
        let controller = SpeakerCommissioningController(host: host)
        controller.identify(ids(host.speakerRoutingConfiguration!).tweeter)
        XCTAssertNil(host.commissioningState.identifying)
        XCTAssertNotNil(controller.message)
        host.commissioningRunning = false
        controller.identify(ids(host.speakerRoutingConfiguration!).tweeter)
        XCTAssertEqual(controller.message, SpeakerIdentifyError.notRunning.localizedDescription)
    }

    func testGuidedCheckConfirmsEachWayThenReleasesTheHold() {
        let host = FakeHost(); host.speakerRoutingConfiguration = twoWay()
        host.commissioningState.holdProgramme = true
        let controller = SpeakerCommissioningController(host: host)
        controller.beginCheck()
        XCTAssertEqual(controller.checkWay, host.speakerRoutingConfiguration?.allWays[0].id)
        controller.confirmCheckWay()
        XCTAssertTrue(host.commissioningState.holdProgramme, "one way still unconfirmed")
        XCTAssertEqual(controller.checkWay, host.speakerRoutingConfiguration?.allWays[1].id)
        controller.confirmCheckWay()
        XCTAssertFalse(host.commissioningState.holdProgramme)
        XCTAssertNil(controller.checkWay)
        XCTAssertTrue(controller.unconfirmed.isEmpty)
    }

    func testWrongDriverKeepsTheHold() {
        let host = FakeHost(); host.speakerRoutingConfiguration = twoWay()
        host.commissioningState.holdProgramme = true
        let controller = SpeakerCommissioningController(host: host)
        controller.beginCheck()
        controller.reportWrongDriver()
        XCTAssertTrue(host.commissioningState.holdProgramme)
        XCTAssertEqual(controller.unconfirmed.count, 2)
        XCTAssertNotNil(controller.message)
    }
}
