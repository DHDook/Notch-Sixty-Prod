import XCTest
@testable import NotchSixty

/// E8 S5: the legacy physical crossover migrates to a routing that renders the same audio, the protected-excitation guard
/// band holds, and the migration is pure, deterministic and idempotent.
@MainActor
final class SpeakerRoutingMigrationTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private static let frames = 6_144   // 12 blocks of 512
    private static let delayFrames = 24

    // MARK: Fixtures

    private func routes(_ buses: [SpeakerOutputBus]) -> MultiOutputRoutingConfiguration {
        MultiOutputRoutingConfiguration(
            enabled: true,
            routes: buses.enumerated().map { index, bus in
                SpeakerOutputRoute(
                    name: bus.displayName, bus: bus,
                    destination: PhysicalOutputEndpoint(deviceUID: "dev", channelIndex: UInt32(index)))
            })
    }

    private func buses(for mode: SpeakerCrossoverMode) -> [SpeakerOutputBus] {
        switch mode {
        case .mainsSub: return [.leftHigh, .rightHigh, .subMono]
        case .biAmp: return [.leftLow, .rightLow, .leftHigh, .rightHigh]
        case .triAmp: return [.leftLow, .rightLow, .leftMid, .rightMid, .leftHigh, .rightHigh]
        }
    }

    private func bass(_ mode: SpeakerCrossoverMode, _ topology: CrossoverTopology) -> BassManagementConfiguration {
        var b = BassManagementConfiguration()
        b.enabled = true
        b.physicalOutputMode = mode
        b.topology = topology
        b.upperTopology = topology
        b.frequencyHz = mode == .mainsSub ? 80 : 400
        b.upperFrequencyHz = mode == .triAmp ? 3_000 : nil
        return b
    }

    private func driver(
        _ bus: SpeakerOutputBus, index: Int, rate: Double, limiter: Double? = nil
    ) -> SpeakerDriverBusProcessingConfiguration {
        SpeakerDriverBusProcessingConfiguration(
            bus: bus, enabled: true,
            eqBands: [
                EQBand(type: .peaking, frequencyHz: 2_000, gainDB: 3, q: 1.0),
                EQBand(type: .highShelf, frequencyHz: 8_000, gainDB: -2, q: 0.707),
            ],
            trimDB: index % 2 == 0 ? -3 : 1.5,
            polarityInverted: index % 3 == 0,
            // Whole frames, nudged off the float rounding edge (23.999999 would split as 23 + 1.0).
            delayMilliseconds: (Double(Self.delayFrames) + 1.0e-9) / rate * 1_000,
            limiterEnabled: limiter != nil,
            limiterThresholdDBFS: limiter ?? -3)
    }

    private func drivers(
        for buses: [SpeakerOutputBus], rate: Double, limiter: Double?
    ) -> SpeakerDriverProcessingConfiguration {
        SpeakerDriverProcessingConfiguration(
            buses: buses.enumerated().filter { $0.element != .subMono }
                .map { driver($0.element, index: $0.offset, rate: rate, limiter: limiter) })
    }

    /// Deterministic stereo programme: a handful of tones per channel spanning every band.
    private func programme(scale: Float) -> (left: [Float], right: [Float]) {
        let toneHz: [Double] = [60, 300, 1_000, 5_000, 9_000]
        func tones(_ phase: Double, _ rate: Double) -> [Float] {
            (0..<Self.frames).map { n in
                var v = 0.0
                for (k, hz) in toneHz.enumerated() {
                    v += 0.08 * sin(2 * Double.pi * hz * Double(n) / rate + phase + Double(k))
                }
                return Float(v) * scale
            }
        }
        return (tones(0.3, 48_000), tones(1.1, 48_000))
    }

    private func render(
        _ routing: SpeakerRoutingConfiguration, rate: Double, left: [Float], right: [Float]
    ) throws -> [PhysicalOutputEndpoint: [Float]] {
        let base = UnifiedGraphConfiguration(sampleRate: rate, lanes: [UnifiedGraphLane(), UnifiedGraphLane()])
        let config = try SpeakerRoutingCompiler.compile(routing, onto: base)
        let host = try UnifiedGraphHost(spec: try config.makeSpec())
        defer { host.release() }
        var outputs = [[Float]](repeating: [], count: Int(host.outputChannels))
        var position = 0
        while position < left.count {
            let end = min(position + 512, left.count)
            var planar = [Array(left[position..<end]), Array(right[position..<end])]
            while planar.count < Int(host.inputChannels) { planar.append([Float](repeating: 0, count: end - position)) }
            let result = try host.processOffline(input: planar, frames: end - position)
            for channel in outputs.indices { outputs[channel] += result[channel][0..<(end - position)] }
            position = end
        }
        var map: [PhysicalOutputEndpoint: [Float]] = [:]
        for (index, endpoint) in routing.outputEndpoints.enumerated() { map[endpoint] = outputs[2 + index] }
        return map
    }

    private func oracle(
        input: [Float], bus: SpeakerOutputBus, bass: BassManagementConfiguration,
        driver: SpeakerDriverProcessingConfiguration, rate: Double
    ) throws -> [Float] {
        let splitter = try bass.makeSpeakerBusSplitterSnapshot(sampleRate: rate)
        let snapshot = try driver.makeRealtimeSnapshot(sampleRate: rate)
        var out = [Float](repeating: 0, count: input.count)
        let ok = input.withUnsafeBufferPointer { i in
            out.withUnsafeMutableBufferPointer { o in
                N60ProtectedSpeakerBusRenderProgram(
                    i.baseAddress!, UInt32(i.count), bus.realtimeCType, splitter, snapshot, o.baseAddress!)
            }
        }
        XCTAssertTrue(ok, "oracle render failed for \(bus)")
        return out
    }

    private func peak(_ a: [Float], _ b: [Float]) -> Double {
        zip(a, b).reduce(0.0) { max($0, Double(abs($1.0 - $1.1))) }
    }

    private func dbfs(_ x: Double) -> Double { 20 * log10(max(x, 1.0e-12)) }

    private func peakOf(_ a: [Float], from: Int = 0) -> Double {
        Double(a[from...].reduce(Float(0)) { max($0, abs($1)) })
    }

    // MARK: Legacy against migrated

    private func checkLegacyEquivalence(limiter: Double?, scale: Float, toleranceDBFS: Double, gainToleranceDB: Double) throws {
        for rate in Self.rates {
            for mode in SpeakerCrossoverMode.allCases {
                for topology in CrossoverTopology.allCases {
                    let busList = buses(for: mode)
                    let bassConfig = bass(mode, topology)
                    let driverConfig = drivers(for: busList, rate: rate, limiter: limiter)
                    let migrated = SpeakerRoutingMigration.migrate(
                        routing: routes(busList), bassManagement: bassConfig, driverProcessing: driverConfig)
                    XCTAssertNil(migrated.refusal, "\(mode) \(topology) \(rate)")
                    let routing = try XCTUnwrap(migrated.routing)
                    let (l, r) = programme(scale: scale)
                    let rendered = try render(routing, rate: rate, left: l, right: r)

                    // The oracle needs a limiter on the target; a 0 dBFS one is inert for these levels.
                    var oracleDrivers = driverConfig
                    for index in oracleDrivers.buses.indices where !oracleDrivers.buses[index].limiterEnabled {
                        oracleDrivers.buses[index].limiterEnabled = true
                        oracleDrivers.buses[index].limiterThresholdDBFS = 0
                    }
                    let route = routes(busList)
                    for (index, bus) in busList.enumerated() {
                        let endpoint = route.routes[index].destination
                        let got = try XCTUnwrap(rendered[endpoint], "\(bus)")
                        let label = "\(mode) \(topology) \(bus) @\(rate)"
                        switch (mode, bus) {
                        case (.mainsSub, .subMono):
                            // Sub = low-pass of (L + R) / 2, then the sub gain and polarity.
                            var biAmp = bassConfig
                            biAmp.physicalOutputMode = .biAmp
                            biAmp.subGainDB = 0
                            biAmp.subPolarityInverted = false
                            let mono = zip(l, r).map { 0.5 * ($0 + $1) }
                            var lowDriver = SpeakerDriverProcessingConfiguration(buses: [
                                SpeakerDriverBusProcessingConfiguration(
                                    bus: .leftLow, enabled: true, limiterEnabled: true, limiterThresholdDBFS: 0),
                            ])
                            _ = lowDriver.buses
                            lowDriver.buses[0].limiterThresholdDBFS = 0
                            let expected = try oracle(
                                input: mono, bus: .leftLow, bass: biAmp, driver: lowDriver, rate: rate)
                            let gain = Float(pow(10.0, (bassConfig.subGainDB) / 20.0))
                                * (bassConfig.subPolarityInverted ? -1 : 1)
                            XCTAssertLessThan(
                                dbfs(peak(got, expected.map { $0 * gain })), toleranceDBFS, label)
                        case (.mainsSub, _):
                            var biAmp = bassConfig
                            biAmp.physicalOutputMode = .biAmp
                            let isLeft = bus == .leftHigh
                            let expected = try oracle(
                                input: isLeft ? l : r, bus: isLeft ? .leftHigh : .rightHigh, bass: biAmp,
                                driver: oracleDrivers, rate: rate)
                            try compare(got, expected, label: label, limiter: limiter,
                                        toleranceDBFS: toleranceDBFS, gainToleranceDB: gainToleranceDB)
                        default:
                            let isLeft = [SpeakerOutputBus.leftLow, .leftMid, .leftHigh].contains(bus)
                            let expected = try oracle(
                                input: isLeft ? l : r, bus: bus, bass: bassConfig, driver: oracleDrivers, rate: rate)
                            try compare(got, expected, label: label, limiter: limiter,
                                        toleranceDBFS: toleranceDBFS, gainToleranceDB: gainToleranceDB)
                        }
                    }
                }
            }
        }
    }

    private func compare(
        _ got: [Float], _ expected: [Float], label: String, limiter: Double?,
        toleranceDBFS: Double, gainToleranceDB: Double
    ) throws {
        if limiter == nil {
            XCTAssertLessThan(dbfs(peak(got, expected)), toleranceDBFS, label)
        } else {
            // The limiter's gain reduction is judged on the settled second half.
            let half = got.count / 2
            let a = dbfs(peakOf(got, from: half)), b = dbfs(peakOf(expected, from: half))
            XCTAssertEqual(a, b, accuracy: gainToleranceDB, label)
        }
    }

    /// -90 dBFS: both paths are float32 biquad cascades in different arrangements; the residue peaks near -96 dBFS at 352.8 kHz.
    func testMigratedRenderMatchesLegacyWithoutLimiter() throws {
        try checkLegacyEquivalence(limiter: nil, scale: 1, toleranceDBFS: -90, gainToleranceDB: 0.5)
    }

    func testMigratedRenderMatchesLegacyLimiterGainReduction() throws {
        try checkLegacyEquivalence(limiter: -12, scale: 1.5, toleranceDBFS: -100, gainToleranceDB: 0.5)
    }

    // MARK: Guard band

    func testTriAmpWaysKeepTheProtectedGuardBand() throws {
        for rate in Self.rates {
            let busList = buses(for: .triAmp)
            let result = SpeakerRoutingMigration.migrate(
                routing: routes(busList), bassManagement: bass(.triAmp, .linkwitzRiley24),
                driverProcessing: drivers(for: busList, rate: rate, limiter: -6))
            let left = try XCTUnwrap(result.routing?.speakers.first)
            XCTAssertEqual(left.ways.count, 3)
            let low = left.ways[0], mid = left.ways[1], high = left.ways[2]
            let lowBand = try XCTUnwrap(low.protectedPassband(sampleRate: rate))
            XCTAssertLessThanOrEqual(lowBand.upperBound, 400 / 1.5 + 1.0e-9)
            let midBand = try XCTUnwrap(mid.protectedPassband(sampleRate: rate))
            XCTAssertGreaterThanOrEqual(midBand.lowerBound, 400 * 1.5 - 1.0e-9)
            XCTAssertLessThanOrEqual(midBand.upperBound, 3_000 / 1.5 + 1.0e-9)
            // The tweeter's upper high-pass lives in its EQ and still counts.
            XCTAssertEqual(try XCTUnwrap(high.effectiveHighPassHz), 3_000, accuracy: 1.0e-9)
            let highBand = try XCTUnwrap(high.protectedPassband(sampleRate: rate))
            XCTAssertGreaterThanOrEqual(highBand.lowerBound, 3_000 * 1.5 - 1.0e-9)
            XCTAssertEqual(left.adjacentWayPairs.count, 2)
        }
    }

    func testNarrowWayHasNoProtectedPassband() {
        var way = RoutedWay(endpoint: PhysicalOutputEndpoint(deviceUID: "d", channelIndex: 0))
        way.highPass = CrossoverCore.FilterSpec(family: .linkwitzRiley, order: 4, cornerHz: 1_000)
        way.lowPass = CrossoverCore.FilterSpec(family: .linkwitzRiley, order: 4, cornerHz: 2_000)
        XCTAssertNil(way.protectedPassband(sampleRate: 48_000))
    }

    // MARK: Protected excitation

    func testProtectedExcitationRendersOnlyTheWayAndRefusesUnsafeInput() throws {
        let rate = 48_000.0
        let busList = buses(for: .triAmp)
        let result = SpeakerRoutingMigration.migrate(
            routing: routes(busList), bassManagement: bass(.triAmp, .linkwitzRiley24),
            driverProcessing: drivers(for: busList, rate: rate, limiter: -6))
        let routing = try XCTUnwrap(result.routing)
        let mid = routing.speakers[0].ways[1]
        func tone(_ hz: Double, _ amplitude: Float) -> [Float] {
            (0..<24_000).map { amplitude * Float(sin(2 * Double.pi * hz * Double($0) / rate)) }
        }
        let compiler = SpeakerRoutingProtectedExcitationCompiler()
        let inBand = try compiler.compile(
            monoSamples: tone(1_000, 0.03), sampleRate: rate, routing: routing, wayID: mid.id)
        let outBand = try compiler.compile(
            monoSamples: tone(100, 0.03), sampleRate: rate, routing: routing, wayID: mid.id)
        XCTAssertFalse(inBand.canDeploy)
        XCTAssertTrue(inBand.measurementOnly)
        XCTAssertEqual(inBand.way, mid.withEndpoint(inBand.way.endpoint))
        XCTAssertGreaterThan(inBand.renderedPeakDBFS - outBand.renderedPeakDBFS, 20)

        XCTAssertThrowsError(try compiler.compile(
            monoSamples: tone(1_000, 0.5), sampleRate: rate, routing: routing, wayID: mid.id)) {
            guard case SpeakerRoutingProtectedExcitationError.excitationTooHot = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertThrowsError(try compiler.compile(
            monoSamples: tone(1_000, 0.03), sampleRate: rate, routing: routing, wayID: UUID())) {
            XCTAssertEqual($0 as? SpeakerRoutingProtectedExcitationError, .wayNotFound)
        }
        // A way without a limiter is never excited.
        var unprotected = routing
        unprotected.speakers[0].ways[1].limiter = nil
        XCTAssertThrowsError(try compiler.compile(
            monoSamples: tone(1_000, 0.03), sampleRate: rate, routing: unprotected, wayID: mid.id)) {
            XCTAssertEqual($0 as? SpeakerRoutingProtectedExcitationError, .wayNotProtected)
        }
        XCTAssertTrue(SpeakerMeasurementLabCapabilityPlanner.protectedWayReady(routing: routing, wayID: mid.id))
        XCTAssertFalse(SpeakerMeasurementLabCapabilityPlanner.protectedWayReady(routing: unprotected, wayID: mid.id))
        XCTAssertFalse(SpeakerMeasurementLabCapabilityPlanner.protectedWayReady(routing: nil, wayID: mid.id))
    }

    func testProtectedExcitationCompilesAtEveryRate() throws {
        for rate in Self.rates {
            let busList = buses(for: .biAmp)
            let result = SpeakerRoutingMigration.migrate(
                routing: routes(busList), bassManagement: bass(.biAmp, .linkwitzRiley48),
                driverProcessing: drivers(for: busList, rate: rate, limiter: -6))
            let routing = try XCTUnwrap(result.routing)
            let high = routing.speakers[0].ways[1]
            let samples = (0..<4_800).map { 0.03 * Float(sin(2 * Double.pi * 3_000 * Double($0) / rate)) }
            let excitation = try SpeakerRoutingProtectedExcitationCompiler().compile(
                monoSamples: samples, sampleRate: rate, routing: routing, wayID: high.id)
            XCTAssertGreaterThan(excitation.renderedSamples.count, samples.count)
        }
    }

    // MARK: Purity

    func testMigrationIsDeterministicAndIdempotent() throws {
        let busList = buses(for: .triAmp)
        var state = PlaybackSystemState()
        state.bassManagement = bass(.triAmp, .linkwitzRiley48)
        state.outputRouting = routes(busList)
        state.speakerDriverProcessing = drivers(for: busList, rate: 48_000, limiter: -6)
        let once = state.migratingSpeakerRouting(enabled: true)
        XCTAssertNotNil(once.speakerRouting)
        XCTAssertEqual(once, state.migratingSpeakerRouting(enabled: true))
        XCTAssertEqual(once, once.migratingSpeakerRouting(enabled: true))
        // Legacy fields stay as stored.
        var stripped = once
        stripped.speakerRouting = nil
        XCTAssertEqual(stripped, state)
        // The routing survives a round trip through its stored form.
        let data = try JSONEncoder().encode(once)
        XCTAssertEqual(try JSONDecoder().decode(PlaybackSystemState.self, from: data), once)
    }

    func testFlagOffOrStoredRoutingLeavesStateUnchanged() throws {
        let busList = buses(for: .biAmp)
        var state = PlaybackSystemState()
        state.bassManagement = bass(.biAmp, .linkwitzRiley24)
        state.outputRouting = routes(busList)
        XCTAssertEqual(state.migratingSpeakerRouting(enabled: false), state)

        var stored = state
        let custom = SpeakerRoutingConfiguration(enabled: true, speakers: [])
        stored.speakerRouting = custom
        XCTAssertEqual(stored.migratingSpeakerRouting(enabled: true).speakerRouting, custom)

        // No physical crossover, disabled routing or a disabled bass manager: nothing to migrate.
        var off = state
        off.bassManagement.enabled = false
        XCTAssertEqual(off.migratingSpeakerRouting(enabled: true), off)
        var noMode = state
        noMode.bassManagement.physicalOutputMode = nil
        XCTAssertEqual(noMode.migratingSpeakerRouting(enabled: true), noMode)
        var noRoutes = state
        noRoutes.outputRouting = nil
        XCTAssertEqual(noRoutes.migratingSpeakerRouting(enabled: true), noRoutes)
        XCTAssertEqual(
            SpeakerRoutingMigration.migrate(routing: nil, bassManagement: state.bassManagement, driverProcessing: nil),
            SpeakerRoutingMigration.Result(routing: nil, refusal: .notApplicable))
    }

    /// E8 A2a: stored tri-amp, bi-amp and mains + sub profiles load, migrate and save with the legacy fields untouched.
    func testStoredLegacyProfilesRoundTripByteIdentical() throws {
        for mode in SpeakerCrossoverMode.allCases {
            let busList = buses(for: mode)
            var state = PlaybackSystemState()
            state.bassManagement = bass(mode, .linkwitzRiley24)
            state.outputRouting = routes(busList)
            state.speakerDriverProcessing = distinctDrivers(busList, rate: 48_000, limiter: -6)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let stored = try encoder.encode(state)
            let loaded = try JSONDecoder().decode(PlaybackSystemState.self, from: stored)
            XCTAssertEqual(loaded, state)
            XCTAssertEqual(try encoder.encode(loaded), stored)
            let migrated = loaded.migratingSpeakerRouting(enabled: true)
            XCTAssertNotNil(migrated.speakerRouting, "\(mode)")
            XCTAssertEqual(migrated.bassManagement, state.bassManagement)
            XCTAssertEqual(migrated.outputRouting, state.outputRouting)
            XCTAssertEqual(migrated.speakerDriverProcessing, state.speakerDriverProcessing)
            XCTAssertNil(LegacyRoutingConversion.refusal(of: migrated))
        }
    }

    /// E8 A2a: "Turn off legacy routing" shows only for an unmigratable profile and writes only `outputRouting.enabled`.
    func testTurnOffLegacyRoutingWritesOnlyEnabled() throws {
        let busList = buses(for: .biAmp)
        var state = PlaybackSystemState()
        state.bassManagement = bass(.biAmp, .linkwitzRiley24)
        state.outputRouting = routes(busList)
        state.speakerDriverProcessing = distinctDrivers(busList, rate: 48_000, limiter: -6)
        XCTAssertNil(LegacyRoutingConversion.refusal(of: state), "migratable profile has nothing blocked")
        XCTAssertEqual(state.turningOffLegacyRouting().outputRouting?.enabled, false)

        state.speakerDriverProcessing = drivers(for: busList, rate: 48_000, limiter: -25)
        XCTAssertNotNil(LegacyRoutingConversion.refusal(of: state))
        let off = state.turningOffLegacyRouting()
        XCTAssertEqual(off.outputRouting?.enabled, false)
        XCTAssertNil(LegacyRoutingConversion.refusal(of: off))
        var expected = state
        expected.outputRouting?.enabled = false
        XCTAssertEqual(off, expected)
        XCTAssertEqual(PlaybackSystemState().turningOffLegacyRouting(), PlaybackSystemState())
    }

    func testUnrepresentableLegacyConfigurationIsRefusedNotApproximated() throws {
        let busList = buses(for: .biAmp)
        var driverConfig = drivers(for: busList, rate: 48_000, limiter: -25)
        let loose = SpeakerRoutingMigration.migrate(
            routing: routes(busList), bassManagement: bass(.biAmp, .linkwitzRiley24), driverProcessing: driverConfig)
        guard case .unsupported = loose.refusal else { return XCTFail("limiter below the routing floor") }
        XCTAssertNil(loose.routing)

        driverConfig = drivers(for: busList, rate: 48_000, limiter: -6)
        driverConfig.buses[0].eqBands.append(EQBand(type: .bandPass, frequencyHz: 1_000, gainDB: 0, q: 1))
        let shape = SpeakerRoutingMigration.migrate(
            routing: routes(busList), bassManagement: bass(.biAmp, .linkwitzRiley24), driverProcessing: driverConfig)
        guard case .unsupported = shape.refusal else { return XCTFail("unsupported EQ shape") }

        var state = PlaybackSystemState()
        state.bassManagement = bass(.biAmp, .linkwitzRiley24)
        state.outputRouting = routes(busList)
        state.speakerDriverProcessing = driverConfig
        XCTAssertEqual(state.migratingSpeakerRouting(enabled: true), state)
    }
}

private extension RoutedWay {
    func withEndpoint(_ endpoint: PhysicalOutputEndpoint) -> RoutedWay {
        var copy = self
        copy.endpoint = endpoint
        return copy
    }
}

extension PlaybackSystemState {
    /// The routing the old crossover maps to, stored beside it: what files written before E36 S12 hold.
    func migratingSpeakerRouting(enabled: Bool) -> PlaybackSystemState {
        guard enabled, speakerRouting == nil,
              let routing = SpeakerRoutingMigration.migrate(
                  routing: outputRouting, bassManagement: bassManagement, driverProcessing: speakerDriverProcessing).routing
        else { return self }
        var copy = self
        copy.speakerRouting = routing
        return copy
    }
}

// MARK: - E36 S12 part 2 (G77): an old system switches to the converted routing

extension SpeakerRoutingMigrationTests {
    /// The old routes on one DAC, or with every left output on one DAC, every right one on another and the sub on a third.
    private func oldRoutes(_ busList: [SpeakerOutputBus], severalDACs: Bool) -> MultiOutputRoutingConfiguration {
        var channels: [String: UInt32] = [:]
        return MultiOutputRoutingConfiguration(enabled: true, routes: busList.map { bus in
            let name = bus.rawValue.lowercased()
            let device = !severalDACs ? "dac" : name.hasPrefix("left") ? "dacA" : name.hasPrefix("right") ? "dacB" : "dacS"
            let channel = channels[device, default: 0]
            channels[device] = channel + 1
            return SpeakerOutputRoute(
                name: bus.displayName, bus: bus,
                destination: PhysicalOutputEndpoint(deviceUID: device, channelIndex: channel))
        })
    }

    /// Every driver different from every other, so a swapped or lost setting shows.
    private func distinctDrivers(
        _ busList: [SpeakerOutputBus], rate: Double, limiter: Double?, lowHz: Double = 2_000
    ) -> SpeakerDriverProcessingConfiguration {
        let trims = [-3, 1.5, -6, 0, -4.5, -1.5]
        return SpeakerDriverProcessingConfiguration(buses: busList.enumerated().filter { $0.element != .subMono }.map {
            var one = driver($0.element, index: $0.offset, rate: rate, limiter: limiter)
            one.trimDB = trims[$0.offset % trims.count]
            one.delayMilliseconds = (Double(5 + 7 * $0.offset) + 1.0e-9) / rate * 1_000
            let band = $0.element.rawValue.lowercased()
            one.eqBands[0].frequencyHz = band.hasSuffix("low") ? lowHz : band.hasSuffix("mid") ? 1_200 : 10_000
            one.eqBands[0].gainDB = 0.5 + Double($0.offset) / 5
            return one
        })
    }

    private func oldState(
        _ mode: SpeakerCrossoverMode, _ topology: CrossoverTopology, rate: Double, limiter: Double?, severalDACs: Bool, lowHz: Double = 2_000
    ) -> PlaybackSystemState {
        var state = PlaybackSystemState()
        state.bassManagement = bass(mode, topology)
        if mode == .mainsSub {
            state.bassManagement.subGainDB = -2
            state.bassManagement.subPolarityInverted = true
        }
        state.outputRouting = oldRoutes(buses(for: mode), severalDACs: severalDACs)
        state.speakerDriverProcessing = distinctDrivers(buses(for: mode), rate: rate, limiter: limiter, lowHz: lowHz)
        return state
    }

    private func converted(
        _ state: PlaybackSystemState, file: StaticString = #filePath, line: UInt = #line
    ) throws -> PlaybackSystemState {
        guard case .converted(let next) = LegacyRoutingConversion.convert(state) else {
            XCTFail("\(LegacyRoutingConversion.convert(state))", file: file, line: line)
            throw CancellationError()
        }
        return next
    }

    /// The two channels differ in tones and level, so a swap cannot pass.
    private func twoSidedProgramme(rate: Double, scale: Float) -> (left: [Float], right: [Float]) {
        func tones(_ hz: [Double], _ level: Double) -> [Float] {
            (0..<Self.frames).map { n in
                Float(hz.enumerated().reduce(0.0) {
                    $0 + level * sin(2 * Double.pi * $1.element * Double(n) / rate + Double($1.offset))
                }) * scale
            }
        }
        return (tones([60, 300, 1_000, 5_000, 9_000], 0.08), tones([45, 220, 750, 3_700, 7_300], 0.05))
    }

    /// What the converted system plays, as it starts with the driver-type rules enforced.
    private func renderConverted(
        _ routing: SpeakerRoutingConfiguration, rate: Double, left: [Float], right: [Float]
    ) throws -> [PhysicalOutputEndpoint: [Float]] {
        let base = UnifiedGraphConfiguration(sampleRate: rate, lanes: [UnifiedGraphLane(), UnifiedGraphLane()])
        let config = try SpeakerRoutingCompiler.compile(routing, onto: base, enforceDriverRoles: true)
        let host = try UnifiedGraphHost(spec: try config.makeSpec())
        defer { host.release() }
        var outputs = [[Float]](repeating: [], count: Int(host.outputChannels))
        var position = 0
        while position < left.count {
            let end = min(position + 512, left.count)
            var planar = [Array(left[position..<end]), Array(right[position..<end])]
            while planar.count < Int(host.inputChannels) { planar.append([Float](repeating: 0, count: end - position)) }
            let result = try host.processOffline(input: planar, frames: end - position)
            for channel in outputs.indices { outputs[channel] += result[channel][0..<(end - position)] }
            position = end
        }
        var map: [PhysicalOutputEndpoint: [Float]] = [:]
        for (index, endpoint) in routing.outputEndpoints.enumerated() { map[endpoint] = outputs[2 + index] }
        return map
    }

    /// What the old routing sent to `bus`.
    private func oldOutput(
        _ bus: SpeakerOutputBus, of state: PlaybackSystemState, rate: Double, left: [Float], right: [Float]
    ) throws -> [Float] {
        var oracleDrivers = try XCTUnwrap(state.speakerDriverProcessing)
        for index in oracleDrivers.buses.indices where !oracleDrivers.buses[index].limiterEnabled {
            oracleDrivers.buses[index].limiterEnabled = true
            oracleDrivers.buses[index].limiterThresholdDBFS = 0
        }
        var split = state.bassManagement
        if split.physicalOutputMode == .mainsSub { split.physicalOutputMode = .biAmp }
        if bus == .subMono {
            split.subGainDB = 0
            split.subPolarityInverted = false
            let low = SpeakerDriverProcessingConfiguration(buses: [
                SpeakerDriverBusProcessingConfiguration(
                    bus: .leftLow, enabled: true, limiterEnabled: true, limiterThresholdDBFS: 0),
            ])
            let gain = Float(pow(10.0, state.bassManagement.subGainDB / 20))
                * (state.bassManagement.subPolarityInverted ? -1 : 1)
            return try oracle(
                input: zip(left, right).map { 0.5 * ($0 + $1) }, bus: .leftLow, bass: split, driver: low, rate: rate
            ).map { $0 * gain }
        }
        let isLeft = bus.rawValue.lowercased().hasPrefix("left")
        return try oracle(input: isLeft ? left : right, bus: bus, bass: split, driver: oracleDrivers, rate: rate)
    }

    /// The worst difference over every old output, in dBFS, and the one latency (the converted limiters') serving them
    /// all: found on the first output unless given.
    private func worstDifference(
        _ rendered: [PhysicalOutputEndpoint: [Float]], old state: PlaybackSystemState, rate: Double,
        left: [Float], right: [Float], latency known: Int? = nil
    ) throws -> (dbfs: Double, latency: Int) {
        let routes = try XCTUnwrap(state.outputRouting).routes
        let expected = try routes.map { try oldOutput($0.bus, of: state, rate: rate, left: left, right: right) }
        let got = try routes.map { try XCTUnwrap(rendered[$0.destination], "\($0.bus) has no output") }
        func difference(_ index: Int, latency: Int) -> Double {
            var worst: Float = 0
            for n in 0..<(expected[index].count - 2_048) {
                worst = max(worst, abs(got[index][n + latency] - expected[index][n]))
            }
            return Double(worst)
        }
        let aligned: Int
        if let known {
            aligned = known
        } else {
            let first = try XCTUnwrap((0..<2_048).first { difference(0, latency: $0) < 1.0e-3 }, "no latency lines up")
            aligned = (first..<min(first + 8, 2_048)).min { difference(0, latency: $0) < difference(0, latency: $1) }!
        }
        return (dbfs(routes.indices.reduce(0) { max($0, difference($1, latency: aligned)) }), aligned)
    }

    func testAConvertedSystemPlaysWhatTheOldRoutingPlayedAtEveryRate() throws {
        for rate in Self.rates {
            for mode in SpeakerCrossoverMode.allCases {
                for topology in CrossoverTopology.allCases {
                    for several in [false, true] {
                        let state = oldState(mode, topology, rate: rate, limiter: nil, severalDACs: several)
                        let routing = try XCTUnwrap(try converted(state).speakerRouting)
                        XCTAssertEqual(Set(routing.outputEndpoints), Set(state.outputRouting!.routes.map(\.destination)))
                        let (l, r) = twoSidedProgramme(rate: rate, scale: 0.5)
                        let rendered = try renderConverted(routing, rate: rate, left: l, right: r)
                        XCTAssertLessThan(
                            try worstDifference(rendered, old: state, rate: rate, left: l, right: r).dbfs, -90,
                            "\(mode) \(topology) several \(several) @\(rate)")
                    }
                }
            }
        }
    }

    /// The comparison above must be able to fail: swapped sides, a lost polarity and a lost crossover all show.
    func testTheComparisonCatchesAWrongConversion() throws {
        let rate = 48_000.0
        let state = oldState(.biAmp, .linkwitzRiley24, rate: rate, limiter: nil, severalDACs: true)
        let good = try XCTUnwrap(try converted(state).speakerRouting)
        let (l, r) = twoSidedProgramme(rate: rate, scale: 0.5)
        func difference(_ routing: SpeakerRoutingConfiguration, latency: Int? = nil) throws -> (dbfs: Double, latency: Int) {
            try worstDifference(
                try renderConverted(routing, rate: rate, left: l, right: r), old: state, rate: rate, left: l, right: r,
                latency: latency)
        }
        let right = try difference(good)
        XCTAssertLessThan(right.dbfs, -90)
        var swapped = good
        swapped.speakers[0].source = .program(1)
        swapped.speakers[1].source = .program(0)
        var polarity = good
        polarity.speakers[1].ways[1].polarityInverted.toggle()
        var full = good
        full.speakers[1].ways[0].lowPass = nil
        for wrong in [swapped, polarity, full] {
            XCTAssertGreaterThan(try difference(wrong, latency: right.latency).dbfs, -60)
        }
    }

    /// A low-frequency driver EQ band, held to -60 dBFS only: the old path runs driver EQ in single precision, whose
    /// rounding noise at 150 Hz rises above -90 dBFS from 96 kHz up (the routing graph runs it in double).
    func testALowFrequencyDriverEQIsCarriedAtEveryRate() throws {
        for rate in Self.rates {
            for mode in [SpeakerCrossoverMode.biAmp, .triAmp] {
                let state = oldState(mode, .linkwitzRiley24, rate: rate, limiter: nil, severalDACs: false, lowHz: 150)
                let routing = try XCTUnwrap(try converted(state).speakerRouting)
                let (l, r) = twoSidedProgramme(rate: rate, scale: 0.5)
                let rendered = try renderConverted(routing, rate: rate, left: l, right: r)
                XCTAssertLessThan(
                    try worstDifference(rendered, old: state, rate: rate, left: l, right: r).dbfs,
                    rate <= 48_000 ? -90 : -60, "\(mode) @\(rate)")
            }
        }
    }

    func testAConvertedSystemKeepsEveryDriverLimiterAtEveryRate() throws {
        for rate in Self.rates {
            for mode in SpeakerCrossoverMode.allCases {
                let state = oldState(mode, .linkwitzRiley24, rate: rate, limiter: -12, severalDACs: false)
                let routing = try XCTUnwrap(try converted(state).speakerRouting)
                let (l, r) = twoSidedProgramme(rate: rate, scale: 2.5)
                let rendered = try renderConverted(routing, rate: rate, left: l, right: r)
                for route in state.outputRouting!.routes where route.bus != .subMono {
                    let way = try XCTUnwrap(routing.speakers.flatMap(\.ways).first { $0.endpoint == route.destination })
                    XCTAssertEqual(way.limiter?.ceilingDB, -12, "\(route.bus)")
                    let old = try oldOutput(route.bus, of: state, rate: rate, left: l, right: r)
                    let new = try XCTUnwrap(rendered[route.destination])
                    let was = dbfs(peakOf(old, from: old.count / 2)), now = dbfs(peakOf(new, from: new.count / 2))
                    XCTAssertEqual(now, was, accuracy: 0.5, "\(mode) \(route.bus) @\(rate)")
                }
            }
        }
    }

    /// The old routing never named a driver: the type is a guess, sweeps refuse it until the user names it, and the old
    /// corner is the lowest it may go.
    func testDriverTypesStayUnconfirmedAndNeverOutlawTheOldCrossover() throws {
        for mode in SpeakerCrossoverMode.allCases {
            let state = oldState(mode, .linkwitzRiley24, rate: 48_000, limiter: nil, severalDACs: false)
            let next = try converted(state)
            let routing = try XCTUnwrap(next.speakerRouting)
            XCTAssertTrue(routing.speakers.flatMap(\.ways).allSatisfy { !$0.isDriverTypeKnown }, "\(mode)")
            XCTAssertTrue(routing.driverRoleErrors.isEmpty, "\(mode)")
            XCTAssertEqual(next.outputRouting?.enabled, false)
            XCTAssertNil(next.speakerDriverProcessing)
            XCTAssertNil(next.bassManagement.physicalOutputMode)
            XCTAssertFalse(next.bassManagement.enabled)
            XCTAssertEqual(LegacyRoutingConversion.convert(next), .notApplicable, "a second pass changes nothing")
            let high = try XCTUnwrap(routing.speakers.first?.ways.last { $0.highPass != nil })
            switch mode {
            case .mainsSub:
                XCTAssertEqual(high.role, .fullRange)
                XCTAssertNil(high.lowestSafeHz)
            case .biAmp:
                XCTAssertEqual(high.role, .tweeter)
                XCTAssertNil(high.lowestSafeHz, "the old corner is not a limit the user chose")
                XCTAssertEqual(high.inheritedLowestSafeHz, 400)
                XCTAssertEqual(high.effectiveLowestSafeHz, 400)
                XCTAssertEqual(high.declaredLowestSafeHz, 1_500)
            case .triAmp:
                XCTAssertEqual(high.role, .tweeter)
                XCTAssertNil(high.lowestSafeHz, "3 kHz is above a tweeter's usual limit")
            }
        }
    }

    /// A converted 400 Hz tweeter: the old corner is allowed only while nobody has said what the driver is.
    private func convertedLowTweeter() throws -> (routing: SpeakerRoutingConfiguration, speaker: UUID, way: UUID) {
        var state = oldState(.biAmp, .linkwitzRiley24, rate: 48_000, limiter: nil, severalDACs: false)
        state.speakerDriverProcessing = nil
        let routing = try XCTUnwrap(try converted(state).speakerRouting)
        let speaker = routing.speakers[0]
        return (routing, speaker.id, try XCTUnwrap(speaker.ways.last).id)
    }

    private func editor(_ routing: SpeakerRoutingConfiguration, enforce: Bool) -> SpeakerRoutingEditorModel {
        SpeakerRoutingEditorModel(
            configuration: routing,
            context: SpeakerRoutingContext(programLanes: 2, subwoofers: 0, sampleRate: 48_000, enforceDriverRoles: enforce))
    }

    func testConfirmingAConvertedTweeterDoesNotAdoptTheOldCornerAsItsLimit() throws {
        let (routing, speaker, id) = try convertedLowTweeter()
        for enforce in [true, false] {
            let model = editor(routing, enforce: enforce)
            func way() -> RoutedWay { model.configuration.speakers[0].ways.last! }
            model.confirmRole(way: id, speaker: speaker)
            let refusal = try XCTUnwrap(model.roleRefusal, "enforced \(enforce)")
            XCTAssertTrue(refusal.contains("1500 Hz") && refusal.contains("lowest safe frequency"), refusal)
            model.setRole(.tweeter, way: id, speaker: speaker)
            XCTAssertNotNil(model.roleRefusal)
            XCTAssertEqual(model.configuration, routing, "it stays as it played")
            // The field shows the type's limit; committing it unchanged enters nothing.
            XCTAssertEqual(model.setLowestSafeHz(1_500, way: id, speaker: speaker), .applied)
            XCTAssertEqual(model.configuration, routing)

            // The driver's own figure, entered with its warning, then confirms.
            guard case .needsConfirmation = model.setLowestSafeHz(400, way: id, speaker: speaker) else {
                return XCTFail("a limit below a tweeter's asks first")
            }
            XCTAssertEqual(model.setLowestSafeHz(400, way: id, speaker: speaker, confirmed: true), .applied)
            XCTAssertNil(way().inheritedLowestSafeHz)
            model.confirmRole(way: id, speaker: speaker)
            XCTAssertNil(model.roleRefusal)
            XCTAssertTrue(way().isDriverTypeKnown)
            XCTAssertEqual(way().effectiveLowestSafeHz, 400)
        }
    }

    func testARaisedCrossoverOrAnotherTypeConfirmsAConvertedDriverWithoutTheOldCorner() throws {
        let (routing, speaker, id) = try convertedLowTweeter()
        let raised = editor(routing, enforce: true)
        var spec = try XCTUnwrap(routing.speakers[0].ways.last?.highPass)
        spec.cornerHz = 1_600
        raised.setFilter(spec, edge: .highPass, way: id, speaker: speaker)
        raised.confirmRole(way: id, speaker: speaker)
        XCTAssertNil(raised.roleRefusal)
        var way = try XCTUnwrap(raised.configuration.speakers[0].ways.last)
        XCTAssertTrue(way.isDriverTypeKnown)
        XCTAssertNil(way.inheritedLowestSafeHz)
        XCTAssertEqual(way.effectiveLowestSafeHz, 1_500)

        // A midrange may play from 200 Hz, so the 400 Hz corner suits it.
        let other = editor(routing, enforce: true)
        other.setRole(.midrange, way: id, speaker: speaker)
        XCTAssertNil(other.roleRefusal)
        way = try XCTUnwrap(other.configuration.speakers[0].ways.last)
        XCTAssertNil(way.inheritedLowestSafeHz)
        XCTAssertNil(way.lowestSafeHz)
        XCTAssertEqual(way.effectiveLowestSafeHz, 200)
    }

    func testANewTypeKeepsAStoredFigureOnlyWhenItIsNoLooser() throws {
        var way = try XCTUnwrap(try convertedLowTweeter().routing.speakers[0].ways.last)
        way.role = .midrange
        way.lowestSafeHz = 500
        var tweeter = way
        tweeter.confirmDriverType(as: .tweeter)
        XCTAssertNil(tweeter.lowestSafeHz)
        XCTAssertEqual(tweeter.effectiveLowestSafeHz, 1_500)
        var woofer = way
        woofer.confirmDriverType(as: .woofer)
        XCTAssertEqual(woofer.effectiveLowestSafeHz, 500)
    }

    /// E36 S14 (G88): the figure the user read off the data sheet stays with the driver, whatever type is named next.
    func testAFigureEnteredOnAConvertedDriverIsKeptAcrossTheTypePick() throws {
        let (routing, speaker, id) = try convertedLowTweeter()
        for (figure, role) in [(400.0, DriverRole.tweeter), (400, .midrange), (300, .woofer), (400, .fullRange)] {
            let model = editor(routing, enforce: true)
            XCTAssertEqual(model.setLowestSafeHz(figure, way: id, speaker: speaker, confirmed: true), .applied)
            model.setRole(role, way: id, speaker: speaker)
            XCTAssertNil(model.roleRefusal, "\(role)")
            let way = try XCTUnwrap(model.configuration.speakers[0].ways.last)
            XCTAssertEqual(way.effectiveLowestSafeHz, figure, "\(role)")
            XCTAssertNil(way.ownsLowestSafeHz, "a confirmed driver's next type starts afresh")
        }
        // A figure stricter than the new type's limit is kept too.
        let strict = editor(routing, enforce: false)
        _ = strict.setLowestSafeHz(3_000, way: id, speaker: speaker, confirmed: true)
        strict.confirmRole(way: id, speaker: speaker)
        XCTAssertEqual(strict.configuration.speakers[0].ways.last?.effectiveLowestSafeHz, 3_000)
    }

    /// E36 S14 (G88): a figure entered for a guessed midrange is no tweeter's figure.
    func testAFigureLooserThanAnotherTypesLimitIsDroppedWhenThatTypeIsNamed() throws {
        var way = try XCTUnwrap(try convertedLowTweeter().routing.speakers[0].ways.last)
        (way.role, way.lowestSafeHz, way.inheritedLowestSafeHz, way.ownsLowestSafeHz) = (.midrange, 250, nil, true)
        way.confirmDriverType(as: .tweeter)
        XCTAssertEqual(way.effectiveLowestSafeHz, DriverRole.tweeter.defaultLowestSafeHz)
    }

    /// E36 S14 (G88): a stored copy that has a figure and no type keeps the figure, even one below the inferred type's.
    func testAStoredFigureWithNoTypeAppliesUnderTheInferredType() throws {
        var state = oldState(.biAmp, .linkwitzRiley24, rate: 48_000, limiter: nil, severalDACs: false)
            .migratingSpeakerRouting(enabled: true)
        let last = try XCTUnwrap(state.speakerRouting?.speakers[0].ways.indices.last)
        state.speakerRouting?.speakers[0].ways[last].role = nil
        state.speakerRouting?.speakers[0].ways[last].roleInferred = nil
        state.speakerRouting?.speakers[0].ways[last].lowestSafeHz = 300
        let way = try XCTUnwrap(try converted(state).speakerRouting?.speakers[0].ways.last)
        XCTAssertEqual(way.role, .tweeter)
        XCTAssertEqual(way.effectiveLowestSafeHz, 300)
    }

    /// E36 S14 (G86): while the type is unconfirmed an edit may not add a boost below the type's limit; the stored EQ
    /// keeps playing, and cuts and other edits go through.
    func testANewBoostBelowAnUnconfirmedDriversNormalLimitIsRefused() throws {
        let (routing, speaker, id) = try convertedLowTweeter()
        let boost = RoutingEQSection(type: 0, frequencyHz: 900, gainDB: 4, q: 6)
        for enforce in [true, false] {
            let model = editor(routing, enforce: enforce)
            model.addEQ(boost, way: id, speaker: speaker)
            if enforce {
                XCTAssertNotNil(model.roleRefusal)
                XCTAssertEqual(model.configuration, routing)
            } else {
                XCTAssertNil(model.roleRefusal, "no driver-type rules, no refusal")
            }
        }
        var stored = routing
        stored.speakers[0].ways[stored.speakers[0].ways.count - 1].eq.append(boost)
        XCTAssertTrue(stored.boostErrors(sampleRate: 48_000).isEmpty, "a stored boost still starts")
        let model = editor(stored, enforce: true)
        let index = stored.speakers[0].ways.last!.eq.count - 1
        model.editWay(id, speaker: speaker) { $0.trimDB -= 1 }
        XCTAssertNil(model.roleRefusal)
        model.editWay(id, speaker: speaker) { $0.eq[index].gainDB = 2 }
        XCTAssertNil(model.roleRefusal, "a smaller boost is no new boost")
        model.editWay(id, speaker: speaker) { $0.eq[index].frequencyHz = 1_000 }
        XCTAssertNil(model.roleRefusal, "the same boost moved towards the limit is no new boost")
        model.editWay(id, speaker: speaker) { $0.eq[index].gainDB = 6 }
        XCTAssertNotNil(model.roleRefusal, "a larger one is")
        model.editWay(id, speaker: speaker) { $0.eq.append(RoutingEQSection(type: 0, frequencyHz: 1_100, gainDB: 3, q: 6)) }
        XCTAssertNotNil(model.roleRefusal, "a second boost under a larger one is")
        model.editWay(id, speaker: speaker) { $0.eq.append(RoutingEQSection(type: 0, frequencyHz: 1_100, gainDB: -3, q: 6)) }
        XCTAssertNil(model.roleRefusal, "a cut")
        // An imported FIR boosting between the old corner and the normal limit counts too.
        let bump = RoutingBoostGuard.grid(sampleRate: 48_000).map { (700...1_200).contains($0) ? Float(4) : 0 }
        let filtered = editor(routing, enforce: true)
        filtered.editWay(id, speaker: speaker) {
            $0.importedFIR = RoutingImportedFIR(name: "bump", sampleRate: 48_000, taps: [1], gridDB: bump)
        }
        XCTAssertNotNil(filtered.roleRefusal, "a boosting FIR")
        XCTAssertEqual(filtered.configuration, routing)
    }

    /// E36 S14 (G85): program EQ and a program FIR (what room correction and a speaker IR are) run in front of a
    /// converted routing: its outputs equal those of the converted routing fed the already processed program.
    func testProgramProcessingRunsInFrontOfAConvertedRouting() throws {
        for rate in Self.rates {
            let state = oldState(.biAmp, .linkwitzRiley24, rate: rate, limiter: -6, severalDACs: false)
            let routing = try XCTUnwrap(try converted(state).speakerRouting)
            var base = UnifiedGraphConfiguration(sampleRate: rate, lanes: [UnifiedGraphLane(), UnifiedGraphLane()])
            for lane in base.lanes.indices {
                base.lanes[lane].eq = [UnifiedGraphPEQSection(type: 0, frequencyHz: 1_000, gainDB: -4, q: 1)]
            }
            base.stereoStages.programFIR = UnifiedGraphFIRProgram(
                generation: 1, left: [0.5, 0.25, -0.1], right: nil, declaredLatencyFrames: 0)
            let (l, r) = twoSidedProgramme(rate: rate, scale: 0.3)
            func run(_ config: UnifiedGraphConfiguration, _ left: [Float], _ right: [Float]) throws -> [[Float]] {
                let host = try UnifiedGraphHost(spec: try config.makeSpec())
                defer { host.release() }
                var outputs = [[Float]](repeating: [], count: Int(host.outputChannels))
                var position = 0
                while position < left.count {
                    let end = min(position + 512, left.count)
                    var planar = [Array(left[position..<end]), Array(right[position..<end])]
                    while planar.count < Int(host.inputChannels) { planar.append([Float](repeating: 0, count: end - position)) }
                    let result = try host.processOffline(input: planar, frames: end - position)
                    for channel in outputs.indices { outputs[channel] += result[channel][0..<(end - position)] }
                    position = end
                }
                return outputs
            }
            let program = try run(base, l, r)
            XCTAssertGreaterThan(peak(program[0], l), 0.01, "the processing does something")
            let whole = try run(try SpeakerRoutingCompiler.compile(routing, onto: base, enforceDriverRoles: true), l, r)
            let split = try renderConverted(routing, rate: rate, left: program[0], right: program[1])
            for (index, endpoint) in routing.outputEndpoints.enumerated() {
                XCTAssertLessThan(dbfs(peak(whole[2 + index], try XCTUnwrap(split[endpoint]))), -100, "\(rate) \(index)")
            }
        }
    }

    func testAStoredCopyWithNoTypeKeepsTheInferredOne() throws {
        var state = oldState(.biAmp, .linkwitzRiley24, rate: 48_000, limiter: nil, severalDACs: false)
            .migratingSpeakerRouting(enabled: true)
        let last = try XCTUnwrap(state.speakerRouting?.speakers[0].ways.indices.last)
        state.speakerRouting?.speakers[0].ways[last].role = nil
        state.speakerRouting?.speakers[0].ways[last].roleInferred = nil
        let way = try XCTUnwrap(try converted(state).speakerRouting?.speakers[0].ways.last)
        XCTAssertEqual(way.role, .tweeter)
        XCTAssertEqual(way.roleInferred, true)
    }

    func testTheInheritedCornerSurvivesSavingAndOldFilesStillDecode() throws {
        let (routing, _, _) = try convertedLowTweeter()
        let data = try JSONEncoder().encode(routing)
        XCTAssertEqual(try JSONDecoder().decode(SpeakerRoutingConfiguration.self, from: data), routing)
        let way = try XCTUnwrap(routing.speakers[0].ways.last)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(way)) as? [String: Any])
        XCTAssertNotNil(json.removeValue(forKey: "inheritedLowestSafeHz"))
        let old = try JSONDecoder().decode(RoutedWay.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(old.inheritedLowestSafeHz)
        XCTAssertEqual(old.effectiveLowestSafeHz, 1_500)
    }

    /// One bus sent to two outputs is two identical ways.
    func testABusOnTwoOutputsConvertsToTwoIdenticalWays() throws {
        var state = oldState(.biAmp, .linkwitzRiley48, rate: 48_000, limiter: -6, severalDACs: false)
        let second = PhysicalOutputEndpoint(deviceUID: "other", channelIndex: 3)
        let high = try XCTUnwrap(state.outputRouting?.routes.first { $0.bus == .leftHigh })
        state.outputRouting?.routes.append(SpeakerOutputRoute(name: "Second", bus: .leftHigh, destination: second))
        let routing = try XCTUnwrap(try converted(state).speakerRouting)
        let (l, r) = twoSidedProgramme(rate: 48_000, scale: 0.5)
        let rendered = try renderConverted(routing, rate: 48_000, left: l, right: r)
        XCTAssertEqual(rendered[second], rendered[high.destination])
        XCTAssertGreaterThan(peakOf(try XCTUnwrap(rendered[second])), 0.01)
    }

    func testWhatCannotBeCarriedExactlyIsRefused() throws {
        let good = oldState(.biAmp, .linkwitzRiley24, rate: 48_000, limiter: -6, severalDACs: false)
        _ = try converted(good)
        var cases: [(String, PlaybackSystemState)] = []
        func add(_ label: String, _ change: (inout PlaybackSystemState) -> Void) {
            var state = good
            change(&state)
            cases.append((label, state))
        }
        add("limiter below the floor") { $0.speakerDriverProcessing?.buses[0].limiterThresholdDBFS = -25 }
        add("EQ shape") { $0.speakerDriverProcessing?.buses[0].eqBands.append(
            EQBand(type: .bandPass, frequencyHz: 1_000, gainDB: 0, q: 1)) }
        add("bass management off") { $0.bassManagement.enabled = false }
        add("no crossover mode") { $0.bassManagement.physicalOutputMode = nil }
        add("another stored setup") {
            $0.speakerRouting = SpeakerRoutingConfiguration(enabled: true, speakers: [
                RoutedSpeaker(name: "Other", source: .program(0), ways: [
                    RoutedWay(endpoint: PhysicalOutputEndpoint(deviceUID: "dac", channelIndex: 0))]),
            ])
        }
        add("a bus the mode has not") {
            $0.outputRouting?.routes.append(SpeakerOutputRoute(
                name: "", bus: .subMono, destination: PhysicalOutputEndpoint(deviceUID: "dac", channelIndex: 7)))
        }
        add("boost below the corner") {
            let index = $0.speakerDriverProcessing!.buses.firstIndex { $0.bus == .leftHigh }!
            $0.speakerDriverProcessing!.buses[index].eqBands = [EQBand(type: .peaking, frequencyHz: 100, gainDB: 9, q: 2)]
        }
        for (label, state) in cases {
            guard case .refused(let reason) = LegacyRoutingConversion.convert(state) else {
                XCTFail("\(label): \(LegacyRoutingConversion.convert(state))")
                continue
            }
            XCTAssertFalse(reason.isEmpty, label)
        }
    }

    /// The old path designs matched and constant-Q driver bands its own way; a routing's plain section would differ.
    func testADriverEQDesignTheRoutingCannotPlayIsRefused() throws {
        var constantQ = EQBand(type: .peaking, frequencyHz: 10_000, gainDB: -4, q: 2, constantQ: true)
        var matched = EQBand(type: .peaking, frequencyHz: 10_000, gainDB: -4, q: 2)
        matched.filterMethod = .matched
        let plain = EQBand(type: .peaking, frequencyHz: 10_000, gainDB: -4, q: 2)
        for (band, design) in [(constantQ, "constant-Q"), (matched, "matched filter")] {
            // The old path really does render it differently, at a rate where the two are apart.
            let old = try band.compiledSections(sampleRate: 48_000)[0].coefficients
            let standard = try plain.compiledSections(sampleRate: 48_000)[0].coefficients
            XCTAssertGreaterThan(abs(old.b0 - standard.b0) + abs(old.a1 - standard.a1) + abs(old.a2 - standard.a2), 1.0e-4)
            var state = oldState(.biAmp, .linkwitzRiley24, rate: 48_000, limiter: -6, severalDACs: false)
            let index = try XCTUnwrap(state.speakerDriverProcessing?.buses.firstIndex { $0.bus == .leftHigh })
            state.speakerDriverProcessing?.buses[index].eqBands = [band]
            guard case .refused(let reason) = LegacyRoutingConversion.convert(state) else {
                XCTFail(design)
                continue
            }
            XCTAssertTrue(reason.contains(design), reason)
        }
        // At 0 dB every design is flat, so nothing is lost.
        constantQ.gainDB = 0
        var state = oldState(.biAmp, .linkwitzRiley24, rate: 48_000, limiter: -6, severalDACs: false)
        state.speakerDriverProcessing?.buses[0].eqBands = [constantQ]
        _ = try converted(state)
    }
}
