import XCTest
@testable import NotchSixty

/// E38 S41 (G166): what Quiet Zone and routed room treatment add after the volume and balance counts at its own level in the
/// headroom estimate, at the eight standard rates. The arithmetic itself is in `core/tests/test_headroom.cpp`.
final class HeadroomInjectionTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private static let quietZone = N60_STAGE_ANC_INJECT.rawValue
    private static let treatment = N60_STAGE_MIMO_ROUTED.rawValue

    private func db(_ linear: Double) -> Double { 20 * log10(linear) }

    private func analyse(_ spec: UnifiedGraphSpec, lanes: Int) -> [OutputHeadroom] {
        HeadroomModel(spec: spec, laneCount: lanes, strict: true, trimsDB: [:]).analyse()
    }

    // MARK: Quiet Zone

    /// Lanes at the given output gains; the last lane carries the anti-noise and lane 0 receives it.
    private func quietZoneSpec(rate: Double, gains: [Float], authorised: Bool, levelDB: Float = -12) throws -> UnifiedGraphSpec {
        let lanes = (gains + [1]).map { gain in
            var lane = UnifiedGraphLane()
            lane.outputGain = gain
            return lane
        }
        var c = UnifiedGraphConfiguration(sampleRate: rate, lanes: lanes)
        c.outputProtection = UnifiedGraphOutputProtection()
        var spec = try c.makeSpec()
        let at = spec.stages.firstIndex { [N60_STAGE_PROTECTION.rawValue, N60_STAGE_THERMAL_LIMIT.rawValue].contains($0.kind) } ?? spec.stages.endIndex
        spec.stages.insert(UnifiedGraphStageSpec(
            kind: Self.quietZone, stageId: 990, laneA: 0, params: [Float(gains.count), authorised ? 1 : 0, levelDB]), at: at)
        return spec
    }

    func testQuietZoneKeepsItsLevelAtEveryVolume() throws {
        let level = pow(10, -12.0 / 20)
        for rate in Self.rates {
            for volume: Float in [0, 0.0001, 0.01, 0.5, 1] {
                let result = analyse(try quietZoneSpec(rate: rate, gains: [volume, volume], authorised: true), lanes: 2)
                XCTAssertEqual(result[0].peakGainDB, db(Double(volume) + level), accuracy: 0.001, "volume \(volume) at \(rate)")
                XCTAssertEqual(result[0].programmeIsSilent, volume == 0)
                XCTAssertFalse(result[0].isSilent)
            }
        }
    }

    func testAFullBalanceLeavesOnlyTheQuietZoneSignal() throws {
        for rate in Self.rates {
            let away = analyse(try quietZoneSpec(rate: rate, gains: [0, 1], authorised: true), lanes: 2)
            XCTAssertEqual(away[0].peakGainDB, -12, accuracy: 0.001)
            XCTAssertEqual(away[1].peakGainDB, 0, accuracy: 0.001)
            let towards = analyse(try quietZoneSpec(rate: rate, gains: [1, 0], authorised: true), lanes: 2)
            XCTAssertEqual(towards[0].peakGainDB, db(1 + pow(10, -12.0 / 20)), accuracy: 0.001)
            XCTAssertTrue(towards[1].isSilent)
        }
    }

    func testNothingInjectedLeavesEveryResultUnchanged() throws {
        for rate in Self.rates {
            for gains: [Float] in [[0, 0], [0.0001, 0.0001], [0.7, 0.7], [1, 0], [0, 1]] {
                let off = try quietZoneSpec(rate: rate, gains: gains, authorised: false)
                var without = off
                without.stages.removeAll { $0.kind == Self.quietZone }
                XCTAssertEqual(analyse(off, lanes: 2), analyse(without, lanes: 2), "\(gains) at \(rate)")
            }
        }
    }

    func testApplyNeverSetsATrimFromTheQuietZoneSignalAlone() throws {
        for rate in Self.rates {
            for volume: Float in [0, 0.0001] {
                let results = analyse(try quietZoneSpec(rate: rate, gains: [volume, volume], authorised: true, levelDB: 0), lanes: 2)
                XCTAssertTrue(results[0].injectionOverCeiling && results[0].limiterPredicted, "0 dB passes the ceiling by itself")
                XCTAssertEqual(results[0].neededDB, 0, "no trim can lower it")
                XCTAssertEqual(HeadroomAssistant.applying(results, to: OutputProtectionSettings()).lane(0).trimDB, 0)
            }
        }
    }

    func testApplyNeverRaisesATrimUnderALoudQuietZoneSignal() throws {
        for rate in Self.rates {
            for volume: Float in [0, 0.0001, 1] {
                var settings = OutputProtectionSettings()
                var lane = settings.lane(0)
                lane.trimDB = -12
                settings.set(lane, at: 0)
                let spec = try quietZoneSpec(rate: rate, gains: [volume * Float(pow(10, -12.0 / 20)), volume], authorised: true, levelDB: -5)
                let results = HeadroomModel(spec: spec, laneCount: 2, strict: true, trimsDB: [0: -12]).analyse()
                XCTAssertTrue(results[0].needIsProgrammeOnly && !results[0].injectionOverCeiling, "it fits only because of the trim")
                XCTAssertEqual(HeadroomAssistant.applying(results, to: settings).lane(0).trimDB, -12, "volume \(volume) at \(rate)")
            }
        }
    }

    func testTheAdvisedTrimMakesRoomForTheQuietZoneSignal() throws {
        for rate in Self.rates {
            let result = analyse(try quietZoneSpec(rate: rate, gains: [1, 1], authorised: true), lanes: 2)[0]
            let room = pow(10, (result.ceilingDB - 0.5) / 20)
            XCTAssertEqual(pow(10, -result.neededDB / 20) + pow(10, -12.0 / 20), room, accuracy: 1e-4)
            XCTAssertFalse(result.injectionOverCeiling)
        }
    }

    func testTheEstimateMatchesTheRenderedSumWithQuietZone() throws {
        for rate in Self.rates {
            for volume: Float in [0, 0.0001, 0.01, 0.5] {
                let spec = try quietZoneSpec(rate: rate, gains: [volume, volume], authorised: true)
                let host = try UnifiedGraphHost(spec: spec)
                defer { host.release() }
                let peaks = try render(host, rate: rate, hz: 1_000, seconds: 0.2, amplitude: 0.1, lanes: 3)
                XCTAssertEqual(db(Double(peaks[0]) / 0.1), analyse(spec, lanes: 2)[0].peakGainDB, accuracy: 0.05, "volume \(volume) at \(rate)")
            }
        }
    }

    // MARK: Routed room treatment

    /// Two full-range speakers on outputs 2 and 3; the correction on each is half of the other speaker's signal.
    private func treatedSpec(rate: Double, gains: [Float], armed: Bool, tripped: Bool = false) throws -> UnifiedGraphSpec {
        let low = try MIMORoomTreatmentCoreDesigner.lowRate(forSampleRate: rate)
        var taps = [Float](repeating: 0, count: 2 * 2 * 16)
        taps[16] = 0.5
        taps[32] = 0.5
        let filters = MIMOTreatmentFilterSet(
            sampleRate: rate, lowRateHz: low.lowRateHz, decimation: low.decimation, sourceCount: 2, tapCount: 16,
            tauSeconds: 0.015, taps: taps, solved: [], gridLowHz: 0, gridBins: 0)
        let speakers = (0..<2).map { index in
            RoutedSpeaker(source: .program(index), ways: [RoutedWay(endpoint: PhysicalOutputEndpoint(deviceUID: "DEV", channelIndex: UInt32(index)))])
        }
        var c = UnifiedGraphConfiguration(sampleRate: rate, lanes: gains.map { gain in
            var lane = UnifiedGraphLane()
            lane.outputGain = gain
            return lane
        })
        c.outputProtection = UnifiedGraphOutputProtection()
        c = try SpeakerRoutingCompiler.compile(SpeakerRoutingConfiguration(speakers: speakers), onto: c)
        var stage = try UnifiedGraphMIMOStage(filters: filters, routed: .init(
            firstOutputLane: 2, outputCount: 2, inputPositions: [0, 1], injectionPositions: [[0], [1]]))
        stage.armed = armed
        stage.trip = tripped
        c.mimo = stage
        return try c.makeSpec()
    }

    func testAnArmedTreatmentPlaysOnTheSideTheBalanceSilenced() throws {
        for rate in Self.rates {
            for (gains, silent) in [([1, 0] as [Float], 3), ([0, 1], 2)] {
                let results = analyse(try treatedSpec(rate: rate, gains: gains, armed: true), lanes: 4)
                XCTAssertTrue(results[silent].isComplete, "\(results[silent].incomplete)")
                XCTAssertFalse(results[silent].isSilent)
                XCTAssertTrue(results[silent].programmeIsSilent)
                XCTAssertFalse(results[silent].acceptsTrim)
                XCTAssertEqual(results[silent].peakGainDB, db(0.5), accuracy: 0.01, "rate \(rate)")
                XCTAssertEqual(results[5 - silent].peakGainDB, 0, accuracy: 0.01, "the other side has nothing to add")
            }
        }
    }

    func testAnArmedTreatmentFollowsTheVolumeOfTheSpeakerItIsMadeFrom() throws {
        for rate in Self.rates {
            for volume: Float in [0.0001, 0.5, 1] {
                let results = analyse(try treatedSpec(rate: rate, gains: [volume, volume], armed: true), lanes: 4)
                XCTAssertEqual(results[2].peakGainDB, db(1.5 * Double(volume)), accuracy: 0.01, "volume \(volume) at \(rate)")
            }
            let uneven = analyse(try treatedSpec(rate: rate, gains: [1, 0.1], armed: true), lanes: 4)
            XCTAssertEqual(uneven[2].peakGainDB, db(1 + 0.05), accuracy: 0.01)
            XCTAssertEqual(uneven[3].peakGainDB, db(0.1 + 0.5), accuracy: 0.01)
            XCTAssertFalse(uneven[3].acceptsTrim, "its own trim would not lower the other speaker's part")
            XCTAssertTrue(analyse(try treatedSpec(rate: rate, gains: [0, 0], armed: true), lanes: 4).allSatisfy(\.isSilent))
        }
    }

    func testATreatmentThatIsNotPlayingLeavesASilencedSideSilent() throws {
        for rate in Self.rates {
            for tripped in [false, true] {
                let results = analyse(try treatedSpec(rate: rate, gains: [1, 0], armed: tripped, tripped: tripped), lanes: 4)
                XCTAssertTrue(results[3].isSilent)
                XCTAssertEqual(results[2].peakGainDB, db(1.5), accuracy: 0.01, "the design check's figure stays")
            }
        }
    }

    /// 3 s fade-in, so 3.5 s of audio; the other rates are covered by the stage's own core tests.
    func testTheEstimateMatchesTheRenderedCorrectionOnASilencedSide() throws {
        for rate in [48_000.0, 384_000] {
            var spec = try treatedSpec(rate: rate, gains: [1, 0], armed: true)
            let at = try XCTUnwrap(spec.stages.firstIndex { $0.kind == Self.treatment })
            spec.stages[at].params[7] = 0 // no heartbeat lease: nothing beats in an offline render
            let host = try UnifiedGraphHost(spec: spec)
            defer { host.release() }
            let peaks = try render(host, rate: rate, hz: 60, seconds: 3.6, amplitude: 0.1, lanes: 2)
            XCTAssertEqual(db(Double(peaks[3]) / 0.1), analyse(spec, lanes: 4)[3].peakGainDB, accuracy: 0.1, "rate \(rate)")
        }
    }

    /// Peak of every output over the last 50 ms of a tone on the first `lanes` inputs.
    private func render(_ host: UnifiedGraphHost, rate: Double, hz: Double, seconds: Double, amplitude: Double, lanes: Int) throws -> [Float] {
        let block = 512, blocks = Int(rate * seconds) / block, tail = Int((rate * 0.05 / Double(block)).rounded(.up))
        let silence = [Float](repeating: 0, count: block)
        var peaks = [Float](repeating: 0, count: Int(host.outputChannels))
        for index in 0..<blocks {
            let tone = (0..<block).map { Float(amplitude * sin(2 * .pi * hz * Double(index * block + $0) / rate)) }
            let input = (0..<Int(host.inputChannels)).map { $0 < lanes ? tone : silence }
            let output = try host.processOffline(input: input, frames: block)
            if index >= blocks - tail { for lane in output.indices { peaks[lane] = max(peaks[lane], output[lane].map(abs).max() ?? 0) } }
        }
        return peaks
    }
}
