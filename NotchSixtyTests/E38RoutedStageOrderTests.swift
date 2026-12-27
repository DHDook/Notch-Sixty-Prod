import CoreAudio
import XCTest
@testable import NotchSixty

/// E38 S54 (G233): on a crossover output a speaker or subwoofer delay starts and is heard. ROUTE sums the source lanes into
/// the output lanes and clears them, so their delays run ahead of it, and every driver's limiter and power limit stay last.
@MainActor
final class E38RoutedStageOrderTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private let block = 512

    private func ep(_ i: UInt32) -> PhysicalOutputEndpoint { PhysicalOutputEndpoint(deviceUID: "dev", channelIndex: i) }

    /// Two mains and a sub, each with a limiter and a power limit. Lanes: program 0 and 1, sub 2, outputs 3, 4 and 5.
    private func spec(
        rate: Double, subDelayMs: Double = 0, left: (inout UnifiedGraphLane) -> Void = { _ in }
    ) throws -> UnifiedGraphSpec {
        var routing = SpeakerRoutingTemplate.mainsPlusSub.build(
            mains: [.init(lane: 0, name: "L", endpoints: [ep(0)]), .init(lane: 1, name: "R", endpoints: [ep(1)])],
            subs: [ep(2)])!
        for s in routing.speakers.indices {
            routing.speakers[s].ways[0].limiter = RoutingLimiter(ceilingDB: -3)
            routing.speakers[s].ways[0].powerLimit = RoutingPowerLimit(levelDB: -12, timeConstantMilliseconds: 500)
        }
        var lane = UnifiedGraphLane()
        left(&lane)
        var base = UnifiedGraphConfiguration(sampleRate: rate, lanes: [lane, UnifiedGraphLane()])
        base.bassManagement = UnifiedGraphBassManagement(subwoofers: [.init(delayMilliseconds: subDelayMs)])
        return try SpeakerRoutingCompiler.compile(routing, onto: base).makeSpec()
    }

    /// Where the peak of each output's response to an impulse on both program lanes falls.
    private func peaks(_ spec: UnifiedGraphSpec, frames: Int) throws -> [Int] {
        let host = try UnifiedGraphHost(spec: spec)
        XCTAssertTrue(host.waitForDeferredBuilds())
        var out = [[Float]](repeating: [], count: 3)
        var position = 0
        while position < frames {
            var input = [[Float]](repeating: [Float](repeating: 0, count: block), count: Int(host.inputChannels))
            if position == 0 { input[0][0] = 0.25; input[1][0] = 0.25 }
            let result = try host.processOffline(input: input, frames: block)
            for output in 0..<3 { out[output] += result[3 + output] }
            position += block
        }
        return out.map { lane in lane.indices.max { abs(lane[$0]) < abs(lane[$1]) } ?? 0 }
    }

    /// The delays run ahead of ROUTE as source stages; protection stays behind it, on output lanes only.
    private func assertOrder(_ spec: UnifiedGraphSpec, _ label: String) throws {
        let kinds = spec.stages.map(\.kind)
        let route = try XCTUnwrap(kinds.firstIndex(of: N60_STAGE_ROUTE.rawValue), label)
        for (index, stage) in spec.stages.enumerated() {
            switch stage.kind {
            case N60_STAGE_SOURCE_DELAY.rawValue, N60_STAGE_SOURCE_FRAC_DELAY.rawValue:
                XCTAssertLessThan(index, route, label)
                XCTAssertLessThan(stage.laneA, 3, label)
            case N60_STAGE_DELAY.rawValue, N60_STAGE_FRAC_DELAY.rawValue:
                XCTAssertGreaterThan(index, route, label)
                XCTAssertGreaterThanOrEqual(stage.laneA, 3, "\(label): a delay on a cleared lane is not heard")
            case N60_STAGE_PROTECTION.rawValue, N60_STAGE_THERMAL_LIMIT.rawValue, N60_STAGE_XOVER.rawValue:
                XCTAssertGreaterThan(index, route, label)
            default: break
            }
        }
        XCTAssertEqual(kinds.filter { $0 == N60_STAGE_THERMAL_LIMIT.rawValue }.count, 3, label)
        // The headroom model walks stages by position: a source delay must be walked ahead of ROUTE there too.
        for kind in kinds where kind == N60_STAGE_SOURCE_DELAY.rawValue || kind == N60_STAGE_SOURCE_FRAC_DELAY.rawValue {
            XCTAssertLessThan(
                UnifiedGraphProgramDSP.position(of: kind),
                UnifiedGraphProgramDSP.position(of: N60_STAGE_ROUTE.rawValue), label)
        }
    }

    func testSpeakerAndSubDelaysOnACrossoverOutputStartAndAreHeardAtEveryRate() throws {
        for rate in Self.rates {
            let label = "\(rate) Hz"
            let whole = UInt32((rate * 0.003).rounded())
            let sub = Int((rate * 0.002).rounded())
            let frames = Int(rate * 0.1) / block * block + block
            let plain = try spec(rate: rate)
            let delayed = try spec(rate: rate, subDelayMs: 2) { $0.delayFrames = whole }
            try assertOrder(delayed, label)
            let before = try peaks(plain, frames: frames)
            let after = try peaks(delayed, frames: frames)
            XCTAssertEqual(after[0] - before[0], Int(whole), "\(label): left")
            XCTAssertEqual(after[1], before[1], "\(label): right")
            XCTAssertEqual(after[2] - before[2], sub, "\(label): sub")

            let latency = try UnifiedGraphLatency.describe(delayed).laneFrames
            let flat = try UnifiedGraphLatency.describe(plain).laneFrames
            XCTAssertEqual(latency[3] - flat[3], Int(whole), "\(label): the output carries its source's delay")
            XCTAssertEqual(latency[4], flat[4], label)
            XCTAssertEqual(latency[5] - flat[5], sub, label)
            XCTAssertEqual(Array(latency.prefix(3)), [0, 0, 0], "\(label): the source lanes are cleared")
        }
    }

    /// The fractional and the calibration delay of a speaker take the same place.
    func testFractionalAndCalibrationDelaysOnACrossoverOutputAtEveryRate() throws {
        for rate in Self.rates {
            let label = "\(rate) Hz"
            let frames = Int(rate * 0.1) / block * block + block
            let before = try peaks(try spec(rate: rate), frames: frames)
            let fractional = try spec(rate: rate) { $0.fractionalDelayFrames = 40.5 }
            try assertOrder(fractional, label)
            XCTAssertEqual(Double(try peaks(fractional, frames: frames)[0] - before[0]), 40.5, accuracy: 0.6, label)

            let total = (rate * 0.004).rounded()
            let calibrated = try spec(rate: rate) { $0.calibrationDelayFrames = total }
            try assertOrder(calibrated, label)
            let after = try peaks(calibrated, frames: frames)
            XCTAssertEqual(Double(after[0] - before[0]), total, accuracy: 1, label)
            XCTAssertEqual(after[1], before[1], label)
        }
    }

    /// Through the engine: the inter-channel delay of the playback controls reaches the drivers of one side.
    func testTheInterChannelDelayIsHeardOnACrossoverOutputAtEveryRate() throws {
        for rate in Self.rates {
            let label = "\(rate) Hz"
            let flat = try woofers(rate: rate, delayMs: 0)
            let delayed = try woofers(rate: rate, delayMs: 5)
            let shifts = zip(delayed, flat).map { Double($0 - $1) }
            // Both sides take the fractional filter's own few frames; the difference between them is the setting.
            XCTAssertEqual(abs(shifts[1] - shifts[0]), rate * 0.005, accuracy: 1, "\(label): one side is 5 ms later")
            XCTAssertLessThanOrEqual(shifts.map(abs).min() ?? .infinity, 4, "\(label): the other stays")
        }
    }

    /// The peak positions of the two woofer outputs of a two-way pair on a real engine's routed session.
    private func woofers(rate: Double, delayMs: Double) throws -> [Int] {
        let rig = try OfflineSetupRig(rate: rate, seats: 1, outputChannels: 4)
        defer { rig.engine.removeTestingNChannelSession(); rig.tearDown() }
        let engine = rig.engine
        func output(_ channel: UInt32) -> PhysicalOutputEndpoint {
            PhysicalOutputEndpoint(deviceUID: OfflineSetupRig.outputUID, channelIndex: channel)
        }
        var routing = try XCTUnwrap(SpeakerRoutingTemplate.twoWay.build(
            mains: [.init(lane: 0, name: "Left", endpoints: [output(0), output(1)]),
                    .init(lane: 1, name: "Right", endpoints: [output(2), output(3)])], crossoverHz: [2_000]))
        for s in routing.speakers.indices {
            routing.speakers[s].ways[1].limiter = RoutingLimiter(ceilingDB: -9)
            routing.speakers[s].ways[1].powerLimit = RoutingPowerLimit(levelDB: -12, timeConstantMilliseconds: 1_500)
        }
        try rig.profiles.replaceSelectedSystemSpeakerRouting(routing)
        try engine.setInterChannelDelayMs(delayMs)
        let device = try XCTUnwrap(engine.selectedOutputDevice)
        let plan = try routing.makeLivePlan(
            programLayout: .stereo, availableDevices: engine.outputDevices, sampleRate: rate,
            selectedOutputUID: device.uid, bassManagementEnabled: false)
        let configuration = try engine.makeRoutedGraphConfiguration(
            routing: routing, routePlan: plan, sampleRate: rate, inputs: engine.currentLiveGraphInputs)
        let spec = try configuration.makeSpec()
        let host = try UnifiedGraphHost(spec: spec)
        XCTAssertTrue(host.waitForDeferredBuilds())
        let frames = Int(rate * 0.1)
        var out = [[Float]](repeating: [], count: 2)
        var position = 0
        while position < frames {
            var input = [[Float]](repeating: [Float](repeating: 0, count: block), count: Int(host.inputChannels))
            if position == 0 { input[0][0] = 0.25; input[1][0] = 0.25 }
            let result = try host.processOffline(input: input, frames: block)
            out[0] += result[result.count - 4]
            out[1] += result[result.count - 2]
            position += block
        }
        return out.map { lane in lane.indices.max { abs(lane[$0]) < abs(lane[$1]) } ?? 0 }
    }

    /// A group: a program lane's delay reaches every driver that lane feeds, on whichever member it is wired to, and no
    /// other. Lanes are numbered as a wide group's are (E39 G23): LFE counts, so the left surround is program lane 4.
    func testAProgramLaneDelayReachesItsDriversOnEveryMemberOfAGroupAtEveryRate() throws {
        func a(_ i: UInt32) -> PhysicalOutputEndpoint { PhysicalOutputEndpoint(deviceUID: "a", channelIndex: i) }
        func b(_ i: UInt32) -> PhysicalOutputEndpoint { PhysicalOutputEndpoint(deviceUID: "b", channelIndex: i) }
        // Two-way speakers with woofer and tweeter on different members: left front, centre and left surround.
        let routing = try XCTUnwrap(SpeakerRoutingTemplate.twoWay.build(
            mains: [.init(lane: 0, name: "L", endpoints: [a(0), b(0)]), .init(lane: 2, name: "C", endpoints: [a(1), b(1)]),
                    .init(lane: 4, name: "SL", endpoints: [b(2), a(2)])], crossoverHz: [2_000]))
        for rate in Self.rates {
            let label = "\(rate) Hz"
            let delay = UInt32((rate * 0.004).rounded())
            func peaks(delayedLane: Int?) throws -> [Int] {
                var lanes = [UnifiedGraphLane](repeating: UnifiedGraphLane(), count: 6)
                if let delayedLane { lanes[delayedLane].delayFrames = delay }
                let spec = try SpeakerRoutingCompiler.compile(
                    routing, onto: UnifiedGraphConfiguration(sampleRate: rate, lanes: lanes),
                    deviceLatencySeconds: ["b": 0.001]).makeSpec()
                let host = try UnifiedGraphHost(spec: spec)
                XCTAssertTrue(host.waitForDeferredBuilds())
                var out = [[Float]](repeating: [], count: 6)
                var position = 0
                while position < Int(rate * 0.05) {
                    var input = [[Float]](repeating: [Float](repeating: 0, count: block), count: Int(host.inputChannels))
                    if position == 0 { for lane in [0, 2, 4] { input[lane][0] = 0.25 } }
                    let result = try host.processOffline(input: input, frames: block)
                    for output in 0..<6 { out[output] += result[result.count - 6 + output] }
                    position += block
                }
                return out.map { lane in lane.indices.max { abs(lane[$0]) < abs(lane[$1]) } ?? 0 }
            }
            let before = try peaks(delayedLane: nil)
            for (speaker, lane) in [0, 2, 4].enumerated() {
                let shifts = zip(try peaks(delayedLane: lane), before).map { $0 - $1 }
                let wanted = (0..<6).map { $0 / 2 == speaker ? Int(delay) : 0 }
                XCTAssertEqual(shifts, wanted, "\(label): program lane \(lane)")
            }
        }
    }
}
