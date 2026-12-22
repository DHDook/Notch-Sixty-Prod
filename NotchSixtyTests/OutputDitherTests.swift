import CoreAudio
import XCTest
@testable import NotchSixty

/// E17 S4 (`e17.dither`): the Swift side of auto-dither. The DITHER stage maths are covered at the eight rates by
/// `core/tests/test_dither.cpp`; these tests cover which lanes get it, that a format change republishes the graph without a
/// restart, that the flag-off spec is unchanged and that the export and headroom models never see the stage.
final class OutputDitherTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private let block = 512

    private func int16(first: Int = 0, channels: Int = 2) -> OutputStreamFormat {
        OutputStreamFormat(firstChannel: first, channelCount: channels, bitsPerChannel: 16, isSignedInteger: true, isFloat: false)
    }
    private func int24(first: Int = 0, channels: Int = 2) -> OutputStreamFormat {
        OutputStreamFormat(firstChannel: first, channelCount: channels, bitsPerChannel: 24, isSignedInteger: true, isFloat: false)
    }
    private func float32(first: Int = 0, channels: Int = 2) -> OutputStreamFormat {
        OutputStreamFormat(firstChannel: first, channelCount: channels, bitsPerChannel: 32, isSignedInteger: false, isFloat: true)
    }
    private func device() -> AudioOutputDevice {
        AudioOutputDevice(deviceID: 1, uid: "fake", name: "Fake", nominalSampleRate: 48_000, availableSampleRateRanges: [])
    }

    // MARK: policy

    func testSixteenBitIntegerSetsTheMaskAndOtherFormatsGiveNoStage() {
        XCTAssertEqual(OutputDitherPolicy.groups(formats: [int16()], laneCount: 2), [OutputDitherGroup(bits: 16, laneMask: 0b11)])
        XCTAssertEqual(OutputDitherPolicy.groups(formats: [int24()], laneCount: 2), [])
        XCTAssertEqual(OutputDitherPolicy.groups(formats: [float32()], laneCount: 2), [])
        XCTAssertEqual(OutputDitherPolicy.groups(formats: [], laneCount: 2), [])
    }

    func testOnlyLanesOnTheShortStreamAreMaskedAndDepthsGroup() {
        let formats = [int16(first: 0, channels: 2), float32(first: 2, channels: 2), int16(first: 4, channels: 1)]
        XCTAssertEqual(OutputDitherPolicy.groups(formats: formats, laneCount: 8), [OutputDitherGroup(bits: 16, laneMask: 0b01_0011)])
        // A lane count below the stream drops the channels the graph does not have.
        XCTAssertEqual(OutputDitherPolicy.groups(formats: [int16(channels: 8)], laneCount: 3), [OutputDitherGroup(bits: 16, laneMask: 0b111)])
        let mixed = [int16(first: 0, channels: 1), OutputStreamFormat(firstChannel: 1, channelCount: 1, bitsPerChannel: 8, isSignedInteger: true, isFloat: false)]
        XCTAssertEqual(OutputDitherPolicy.groups(formats: mixed, laneCount: 2).map(\.bits), [8, 16])
    }

    @MainActor func testStatusText() {
        XCTAssertEqual(OutputDitherPolicy.statusText(formats: [int16()], flagOn: true), "16-bit integer · dither on (TPDF)")
        XCTAssertEqual(OutputDitherPolicy.statusText(formats: [int24()], flagOn: true), "24-bit integer")
        XCTAssertEqual(OutputDitherPolicy.statusText(formats: [float32()], flagOn: true), "32-bit float")
        XCTAssertEqual(OutputDitherPolicy.statusText(formats: [int16()], flagOn: false), "16-bit integer")
        XCTAssertNil(OutputDitherPolicy.statusText(formats: [], flagOn: true))
        // The Outputs row shows nothing with the flag off.
        XCTAssertTrue(WirelessOutputNotes.notes(transport: nil, nominalRateHz: 48_000, latencyFrames: nil, flagOn: false,
                                                formats: [int16()], ditherFlagOn: false).isEmpty)
        XCTAssertEqual(WirelessOutputNotes.notes(transport: nil, nominalRateHz: 48_000, latencyFrames: nil, flagOn: false,
                                                 formats: [int16()], ditherFlagOn: true), ["16-bit integer · dither on (TPDF)"])
    }

    // MARK: host

    private func makeHost(rate: Double) throws -> UnifiedGraphHost {
        let configuration = UnifiedGraphConfiguration(sampleRate: rate, lanes: [UnifiedGraphLane(), UnifiedGraphLane()])
        return try UnifiedGraphHost(spec: try configuration.makeSpec())
    }

    /// Renders a quiet tone for about a second (past any crossfade) and returns the last block of lane 0 and lane 1.
    private func settle(_ host: UnifiedGraphHost, rate: Double) throws -> [[Float]] {
        var last: [[Float]] = [[], []]
        var position = 0
        while position < Int(rate) + 4 * block {
            var input = [[Float]](repeating: [Float](repeating: 0, count: block), count: 2)
            for lane in 0..<2 { for i in 0..<block { input[lane][i] = 0.1 * Float(sin(2 * Double.pi * 440 * Double(position + i) / rate)) } }
            last = try host.processOffline(input: input, frames: block)
            position += block
        }
        return last
    }

    private func onGrid(_ x: [Float], bits: Int) -> Bool {
        let q = Float(sign: .plus, exponent: 1 - bits, significand: 1)
        return x.allSatisfy { let s = $0 / q; return abs(s - s.rounded()) < 1e-3 }
    }

    func testAMaskedLaneLandsOnTheGridAtTheEightRatesAndTheOtherLaneIsUntouched() throws {
        for rate in Self.rates {
            let host = try makeHost(rate: rate)
            try host.setDither([OutputDitherGroup(bits: 16, laneMask: 0b01)])
            XCTAssertEqual(host.currentDitherGroups.count, 1)
            let out = try settle(host, rate: rate)
            XCTAssertTrue(onGrid(out[0], bits: 16), "lane 0 on the 16-bit grid at \(rate)")
            XCTAssertFalse(onGrid(out[1], bits: 16), "lane 1 untouched at \(rate)")
            host.release()
        }
    }

    func testAFormatChangeRebuildsTheSameHostWithoutARestartAndClearsOnFloat() throws {
        let host = try makeHost(rate: 48_000)
        var formats = [int16()]
        let follower = try XCTUnwrap(OutputDitherFollower.attach(
            to: host, device: device(), laneCount: 2, enabled: true, reader: { _ in formats }))
        XCTAssertEqual(host.currentDitherGroups, [OutputDitherGroup(bits: 16, laneMask: 0b11)])
        XCTAssertTrue(host.ditherFollower === follower)
        XCTAssertTrue(onGrid(try settle(host, rate: 48_000)[0], bits: 16))
        formats = [float32()]
        follower.refresh()
        XCTAssertEqual(host.currentDitherGroups, [])
        XCTAssertFalse(onGrid(try settle(host, rate: 48_000)[0], bits: 16))
        formats = [int16()]
        follower.refresh()
        XCTAssertEqual(host.currentDitherGroups.count, 1)
        host.release()
        XCTAssertNil(host.ditherFollower)
    }

    func testTwentyFourBitAndFloatDevicesPublishNoStageAndFlagOffLeavesTheSpecUnchanged() throws {
        let host = try makeHost(rate: 96_000)
        let before = host.spec
        XCTAssertNotNil(OutputDitherFollower.attach(to: host, device: device(), laneCount: 2, enabled: true, reader: { _ in [self.int24()] }))
        XCTAssertEqual(host.spec, before)
        let off = try makeHost(rate: 96_000)
        let offBefore = off.spec
        XCTAssertNil(OutputDitherFollower.attach(to: off, device: device(), laneCount: 2, enabled: false, reader: { _ in [self.int16()] }))
        XCTAssertEqual(off.spec, offBefore)
        XCTAssertEqual(off.currentDitherGroups, [])
        host.release()
        off.release()
    }

    func testTheExportAndHeadroomModelsNeverSeeTheStageButTheHostRendersIt() throws {
        let host = try makeHost(rate: 48_000)
        try host.setDither([OutputDitherGroup(bits: 16, laneMask: 0b11)])
        XCTAssertTrue(host.spec.stages.contains { $0.kind == N60_STAGE_DITHER.rawValue })
        XCTAssertFalse(host.currentSpec.stages.contains { $0.kind == N60_STAGE_DITHER.rawValue })
        // A later apply (a live edit) keeps the stage.
        try host.apply(host.currentSpec)
        XCTAssertTrue(host.spec.stages.contains { $0.kind == N60_STAGE_DITHER.rawValue })
        XCTAssertEqual(HeadroomStageKind.classify(N60_STAGE_DITHER.rawValue), .passive)
        host.release()
    }

    func testTheStageSitsBetweenTheFinalSanitiseAndTheFinalMeter() throws {
        let host = try makeHost(rate: 48_000)
        try host.setDither([OutputDitherGroup(bits: 16, laneMask: 0b11)])
        // The meter reads what the device receives: a dithered quiet tone shows a level on the 16-bit grid.
        _ = try settle(host, rate: 48_000)
        let meter = try XCTUnwrap(host.meter(stageId: N60_LSTAGE_FINAL_METER, lane: 0))
        XCTAssertGreaterThan(meter.peak, 0.09)
        host.release()
    }
}
