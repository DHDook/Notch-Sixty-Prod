import CoreAudio
import XCTest
@testable import NotchSixty

/// E17 S6 (`e17.dither`): per-device dither for a route over several physical devices (G20), and the device format picker's
/// choice policy. The DITHER stage maths are in `core/tests/test_dither.cpp`; the single-device policy is in `OutputDitherTests`.
final class OutputFormatS6Tests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private let block = 512

    private func format(bits: Int, float: Bool = false, first: Int = 0, channels: Int = 2, rate: Double = 0) -> OutputStreamFormat {
        OutputStreamFormat(firstChannel: first, channelCount: channels, bitsPerChannel: bits, isSignedInteger: !float, isFloat: float, sampleRate: rate)
    }
    private func fakeDevice(_ id: AudioDeviceID, _ uid: String, channels: UInt32) -> AudioOutputDevice {
        AudioOutputDevice(deviceID: id, uid: uid, name: uid, nominalSampleRate: 48_000, availableSampleRateRanges: [], outputChannelCount: channels)
    }

    // MARK: G20

    func testMembersFollowThePlanOrderWithRunningLaneOffsets() {
        let devices = [fakeDevice(2, "b", channels: 4), fakeDevice(1, "a", channels: 2), fakeDevice(3, "c", channels: 2)]
        let members = OutputDitherPolicy.members(orderedDeviceUIDs: ["a", "b", "c"], devices: devices)
        XCTAssertEqual(members, [
            OutputDitherMember(deviceID: 1, laneOffset: 0, channelCount: 2),
            OutputDitherMember(deviceID: 2, laneOffset: 2, channelCount: 4),
            OutputDitherMember(deviceID: 3, laneOffset: 6, channelCount: 2)])
        // A device that is not listed ends the list: its lanes and later ones are left alone, never dithered by mistake.
        XCTAssertEqual(OutputDitherPolicy.members(orderedDeviceUIDs: ["a", "missing", "c"], devices: devices).map(\.deviceID), [1])
    }

    func testEachDeviceDithersOnlyItsOwnLanes() {
        let a = OutputDitherMember(deviceID: 1, laneOffset: 0, channelCount: 2)
        let b = OutputDitherMember(deviceID: 2, laneOffset: 2, channelCount: 2)
        let c = OutputDitherMember(deviceID: 3, laneOffset: 4, channelCount: 2)
        let groups = OutputDitherPolicy.groups(devices: [
            (a, [format(bits: 16)]), (b, [format(bits: 32, float: true)]), (c, [format(bits: 16, first: 1, channels: 1)])], laneCount: 6)
        XCTAssertEqual(groups, [OutputDitherGroup(bits: 16, laneMask: 0b10_0011)])
        let mixed = OutputDitherPolicy.groups(devices: [(a, [format(bits: 8, channels: 1)]), (b, [format(bits: 16)])], laneCount: 4)
        XCTAssertEqual(mixed, [OutputDitherGroup(bits: 8, laneMask: 0b0001), OutputDitherGroup(bits: 16, laneMask: 0b1100)])
        // Device channels beyond the device's own count, and lanes beyond the graph, are dropped.
        XCTAssertEqual(OutputDitherPolicy.groups(devices: [(a, [format(bits: 16, channels: 8)])], laneCount: 6),
                       [OutputDitherGroup(bits: 16, laneMask: 0b11)])
        XCTAssertEqual(OutputDitherPolicy.groups(devices: [(c, [format(bits: 16)])], laneCount: 5), [OutputDitherGroup(bits: 16, laneMask: 0b01_0000)])
    }

    private func makeHost(rate: Double, lanes: Int) throws -> UnifiedGraphHost {
        let configuration = UnifiedGraphConfiguration(sampleRate: rate, lanes: [UnifiedGraphLane](repeating: UnifiedGraphLane(), count: lanes))
        return try UnifiedGraphHost(spec: try configuration.makeSpec())
    }

    private func settle(_ host: UnifiedGraphHost, rate: Double, lanes: Int) throws -> [[Float]] {
        var last: [[Float]] = []
        var position = 0
        while position < Int(rate) + 4 * block {
            var input = [[Float]](repeating: [Float](repeating: 0, count: block), count: lanes)
            for lane in 0..<lanes { for i in 0..<block { input[lane][i] = 0.1 * Float(sin(2 * Double.pi * 440 * Double(position + i) / rate)) } }
            last = try host.processOffline(input: input, frames: block)
            position += block
        }
        return last
    }

    private func onGrid(_ x: [Float], bits: Int) -> Bool {
        let q = Float(sign: .plus, exponent: 1 - bits, significand: 1)
        return x.allSatisfy { let s = $0 / q; return abs(s - s.rounded()) < 1e-3 }
    }

    /// A two-device aggregate: a 16-bit device on lanes 0-1 and a float device on lanes 2-3. Only lanes 0-1 land on the grid, at
    /// the eight rates; a format change on the second device republishes the same host without a restart.
    func testAMultiDeviceRouteDithersTheSixteenBitDevicesLanesAtTheEightRates() throws {
        let members = [OutputDitherMember(deviceID: 1, laneOffset: 0, channelCount: 2), OutputDitherMember(deviceID: 2, laneOffset: 2, channelCount: 2)]
        for rate in Self.rates {
            let host = try makeHost(rate: rate, lanes: 4)
            var second = format(bits: 32, float: true)
            let follower = try XCTUnwrap(OutputDitherFollower.attach(
                to: host, members: members, laneCount: 4, enabled: true,
                reader: { $0 == 1 ? [self.format(bits: 16)] : [second] }))
            XCTAssertEqual(host.currentDitherGroups, [OutputDitherGroup(bits: 16, laneMask: 0b0011)])
            let out = try settle(host, rate: rate, lanes: 4)
            XCTAssertTrue(onGrid(out[0], bits: 16) && onGrid(out[1], bits: 16), "lanes 0-1 dithered at \(rate)")
            XCTAssertFalse(onGrid(out[2], bits: 16) || onGrid(out[3], bits: 16), "lanes 2-3 untouched at \(rate)")
            second = format(bits: 16)
            follower.refresh()
            XCTAssertEqual(host.currentDitherGroups, [OutputDitherGroup(bits: 16, laneMask: 0b1111)])
            host.release()
        }
    }

    func testFlagOffAttachesNothingForARoutePlan() throws {
        let host = try makeHost(rate: 48_000, lanes: 2)
        let before = host.spec
        let plan = try XCTUnwrap(Self.twoDevicePlan())
        XCTAssertNil(OutputDitherFollower.attach(
            to: host, routePlan: plan, selectedOutput: fakeDevice(1, "a", channels: 2),
            devices: { [self.fakeDevice(1, "a", channels: 2), self.fakeDevice(2, "b", channels: 2)] }, enabled: false,
            reader: { _ in [self.format(bits: 16)] }))
        XCTAssertEqual(host.spec, before)
        host.release()
    }

    /// The production attach path for a multi-device plan reads each device's own formats at its own offset.
    func testTheRoutePlanAttachPathMapsEachDeviceToItsLanes() throws {
        let host = try makeHost(rate: 48_000, lanes: 4)
        let plan = try XCTUnwrap(Self.twoDevicePlan())
        XCTAssertTrue(plan.usesMultiplePhysicalDevices)
        let follower = OutputDitherFollower.attach(
            to: host, routePlan: plan, selectedOutput: fakeDevice(1, "a", channels: 2),
            devices: { [self.fakeDevice(1, "a", channels: 2), self.fakeDevice(2, "b", channels: 2)] }, enabled: true,
            reader: { $0 == 2 ? [self.format(bits: 16)] : [self.format(bits: 24)] })
        XCTAssertNotNil(follower)
        XCTAssertEqual(host.currentDitherGroups, [OutputDitherGroup(bits: 16, laneMask: 0b1100)])
        host.release()
    }

    private static func twoDevicePlan() -> LiveNChannelOutputRoutePlan? {
        let layout = OutputProgramLayout.stereo
        return LiveNChannelOutputRoutePlan(
            programLayout: layout, orderedDeviceUIDs: ["a", "b"], referenceDeviceUID: "a", physicalChannelCount: 4,
            programPhysicalChannels: [0, 1], subwooferPhysicalChannels: [], subwooferCount: 0, bassManagementEnabled: false,
            speakerCalibrations: [:], subwooferCalibrations: [])
    }

    // MARK: picker policy

    private func option(stream: UInt32 = 10, bits: Int, float: Bool = false, min: Double = 44_100, max: Double = 192_000) -> OutputFormatOption {
        OutputFormatOption(streamID: stream, bitsPerChannel: bits, isFloat: float, isSignedInteger: !float, channelsPerFrame: 2,
                           bytesPerFrame: bits / 4, formatFlags: 0, minimumRate: min, maximumRate: max)
    }

    func testChoicesAreTheFormatsAtTheCurrentRateOrderedAndEmptyWithoutAChoice() {
        let all = [option(bits: 32, float: true), option(bits: 24), option(bits: 16), option(bits: 16), option(bits: 24, min: 8_000, max: 48_000)]
        let offered = OutputFormatChoicePolicy.choices(available: all, nominalRate: 96_000)
        XCTAssertEqual(offered.map(\.label), ["16-bit integer", "24-bit integer", "32-bit float"])
        // At 192 kHz only the entries whose range reaches it count; the 24-bit one that stops at 48 kHz does not.
        XCTAssertEqual(OutputFormatChoicePolicy.choices(available: all, nominalRate: 192_000).count, 3)
        XCTAssertEqual(OutputFormatChoicePolicy.choices(available: [option(bits: 24, min: 8_000, max: 48_000), option(bits: 16)], nominalRate: 96_000), [])
        XCTAssertEqual(OutputFormatChoicePolicy.choices(available: [option(bits: 32, float: true)], nominalRate: 48_000), [])
        XCTAssertEqual(OutputFormatChoicePolicy.choices(available: [], nominalRate: 48_000), [])
    }

    func testTheSelectedOptionIsTheOneTheDeviceUses() {
        let offered = [option(bits: 16), option(bits: 24), option(bits: 32, float: true)]
        XCTAssertEqual(OutputFormatChoicePolicy.selected(in: offered, formats: [format(bits: 24)])?.bitsPerChannel, 24)
        XCTAssertEqual(OutputFormatChoicePolicy.selected(in: offered, formats: [format(bits: 32, float: true)])?.isFloat, true)
        XCTAssertNil(OutputFormatChoicePolicy.selected(in: offered, formats: []))
    }

    func testTheFormatLineShowsTheRateAndDitherStaysAutomatic() {
        XCTAssertEqual(format(bits: 24, rate: 96_000).detailLabel, "24-bit integer · 96 kHz")
        XCTAssertEqual(format(bits: 16, rate: 44_100).detailLabel, "16-bit integer · 44.1 kHz")
        XCTAssertEqual(OutputDitherPolicy.statusText(formats: [format(bits: 16, rate: 44_100)], flagOn: true),
                       "16-bit integer · 44.1 kHz · dither on (TPDF)")
        XCTAssertEqual(OutputDitherPolicy.statusText(formats: [format(bits: 32, float: true, rate: 48_000)], flagOn: true), "32-bit float · 48 kHz")
    }
}
