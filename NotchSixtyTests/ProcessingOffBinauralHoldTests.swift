import CoreAudio
import XCTest
@testable import NotchSixty

/// E38 I6 S9 part 2 (G35): the processing-off hold on the Virtual Speakers (binaural) bridge, through its real capture
/// and output IOProcs and its Reset, at the eight standard rates. Each case runs a held bridge beside an identical
/// unheld twin fed the same program, so the hold's gain is read as the ratio of the two outputs whatever the graph does.
@MainActor
final class ProcessingOffBinauralHoldTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]
    private static let block = 512
    private static let capacity: UInt32 = 65_536
    private static let labels: [AudioChannelLabel] = [kAudioChannelLabel_Left, kAudioChannelLabel_Right]

    private var hosts: [UnifiedGraphHost] = []
    private var bridges: [UnsafeMutablePointer<N60BinauralHeadphoneBridge>] = []

    override func tearDown() async throws {
        bridges.forEach { N60BinauralHeadphoneBridgeDestroy($0) }
        bridges.removeAll()
        hosts.forEach { $0.release() }
        hosts.removeAll()
    }

    // MARK: Fixture

    private func spec(rate: Double) throws -> UnifiedGraphSpec {
        let taps = 4
        var responses = [Float](repeating: 0, count: 2 * 2 * taps)
        for channel in 0..<2 { for ear in 0..<2 { responses[(channel * 2 + ear) * taps] = ear == channel ? 0.5 : 0.2 } }
        let base = try UnifiedGraphTranslator.layoutSpec(
            layoutIdentifier: UInt32(N60_LAYOUT_STEREO.rawValue), sampleRate: rate,
            binaural: UnifiedGraphTranslator.BinauralProfile(
                taps: UInt32(taps), orientations: 1, yawStartDeg: 0, yawStepDeg: 0, wrap: 0, equalEarChannel: -1,
                responses: responses),
            protection: false)
        switch UnifiedGraphTranslator.binauralApplyProgram(base: base, programDSP: nil, programGain: 1, outputProtection: nil) {
        case .success(let applied): return applied
        case .failure(let reason): throw XCTSkip("binaural base spec refused: \(reason)")
        }
    }

    /// The bridge the Virtual Speakers session builds, attached to a real graph.
    private func makeBridge(rate: Double) throws -> UnsafeMutablePointer<N60BinauralHeadphoneBridge> {
        let layout = N60ProgramChannelLayoutMakeStandard(N60ProgramLayoutStereo)
        var descriptor = N60BinauralProfileDescriptor()
        descriptor.sampleRate = rate
        descriptor.programLayout = layout
        descriptor.kind = N60BinauralProfileKindHRTF
        descriptor.lfeMode = N60BinauralLFEModeEqualEar
        descriptor.tapCount = 4
        withUnsafeMutableBytes(of: &descriptor.sources) { raw in
            let sources = raw.bindMemory(to: N60BinauralSourcePosition.self)
            withUnsafeBytes(of: layout.channels) { roles in
                let roleValues = roles.bindMemory(to: N60ProgramChannelRole.self)
                for index in 0..<Int(layout.channelCount) { sources[index] = N60BinauralDefaultPositionForRole(roleValues[index]) }
            }
        }
        let descriptions = Self.labels.map { AudioChannelDescription(mChannelLabel: $0, mChannelFlags: [], mCoordinates: (0, 0, 0)) }
        var inputMap = N60ProgramInputMap()
        XCTAssertTrue(descriptions.withUnsafeBufferPointer {
            N60ProgramInputMapCompile($0.baseAddress!, UInt32($0.count), layout, &inputMap)
        })
        let irs = [Float](repeating: 0, count: 2 * 4)
        let protection = N60ProtectionSnapshotMakeBypassed(rate)
        let created: UnsafeMutablePointer<N60BinauralHeadphoneBridge>? = irs.withUnsafeBufferPointer { ir in
            N60BinauralHeadphoneBridgeCreate(
                Self.capacity, inputMap, descriptor, ir.baseAddress!, ir.baseAddress!,
                N60HeadphoneDSPSnapshotMakeUnity(rate), protection, 1, 1, 1)
        }
        let bridge = try XCTUnwrap(created)
        bridges.append(bridge)
        let graphSpec = try spec(rate: rate)
        switch CoreAudioBinauralHeadphoneTransportSession.makeUnifiedGraph(
            spec: graphSpec, bridge: bridge, sampleRate: rate, laneCount: 2,
            outputBufferFrames: UInt32(graphSpec.maxBlockFrames)) {
        case .success(let host): hosts.append(host)
        case .failure(let reason): throw XCTSkip("graph refused: \(reason) at \(rate)")
        }
        return bridge
    }

    /// A held bridge and its unheld twin, both past start-up.
    private struct Pair {
        let held: UnsafeMutablePointer<N60BinauralHeadphoneBridge>
        let twin: UnsafeMutablePointer<N60BinauralHeadphoneBridge>
        var position = 0
    }

    private static func program(rate: Double, from start: Int, frames: Int) -> [[Float]] {
        [0, 1].map { channel in
            (start..<(start + frames)).map { Float(0.25 * sin(2 * .pi * (190 + 53 * Double(channel)) * Double($0) / rate)) }
        }
    }

    /// One capture plus one output callback per block; returns the left and right ears.
    private func render(_ bridge: UnsafeMutablePointer<N60BinauralHeadphoneBridge>, _ streams: [[Float]], sampleTime: Int) -> [[Float]] {
        let frames = streams[0].count
        var ears: [[Float]] = [[], []]
        var position = 0
        while position < frames {
            let count = min(Self.block, frames - position)
            var input = [Float](repeating: 0, count: count * 2)
            for frame in 0..<count { for stream in 0..<2 { input[frame * 2 + stream] = streams[stream][position + frame] } }
            var stamp = AudioTimeStamp()
            input.withUnsafeMutableBufferPointer { buffer in
                var list = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(buffer.count * 4),
                                          mData: UnsafeMutableRawPointer(buffer.baseAddress)))
                var unused = AudioBufferList()
                _ = N60BinauralHeadphoneCaptureIOProc(0, &stamp, &list, &stamp, &unused, &stamp, UnsafeMutableRawPointer(bridge))
            }
            var out = [Float](repeating: -9, count: count * 2)
            var outputStamp = AudioTimeStamp()
            outputStamp.mFlags = .sampleTimeValid
            outputStamp.mSampleTime = Double(sampleTime + position)
            out.withUnsafeMutableBufferPointer { buffer in
                var list = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(buffer.count * 4),
                                          mData: UnsafeMutableRawPointer(buffer.baseAddress)))
                var unused = AudioBufferList()
                _ = N60BinauralHeadphoneOutputIOProc(0, &stamp, &unused, &stamp, &list, &outputStamp, UnsafeMutableRawPointer(bridge))
            }
            for frame in 0..<count {
                ears[0].append(out[frame * 2])
                ears[1].append(out[frame * 2 + 1])
            }
            position += count
        }
        return ears
    }

    /// Renders `frames` of the same program through both bridges.
    private func step(_ pair: inout Pair, rate: Double, frames: Int) -> (held: [[Float]], twin: [[Float]]) {
        let streams = Self.program(rate: rate, from: pair.position, frames: frames)
        let held = render(pair.held, streams, sampleTime: pair.position)
        let twin = render(pair.twin, streams, sampleTime: pair.position)
        pair.position += frames
        return (held, twin)
    }

    private func makePair(rate: Double) throws -> Pair {
        var pair = Pair(held: try makeBridge(rate: rate), twin: try makeBridge(rate: rate))
        let warm = step(&pair, rate: rate, frames: Int(rate * 0.1))
        XCTAssertGreaterThan(Self.peak(warm.twin, from: warm.twin[0].count - Self.block), 0.01, "program reaches the ears at \(rate)")
        XCTAssertEqual(warm.held, warm.twin, "identical before the hold at \(rate)")
        return pair
    }

    private static func peak(_ ears: [[Float]], from start: Int = 0) -> Float {
        ears.map { $0[max(start, 0)...].map(abs).max() ?? 0 }.max() ?? 0
    }

    private static func fadeFrames(_ rate: Double) -> Int { Int((rate * CoreAudioTransportSession.processingOffFadeMilliseconds / 1_000).rounded()) }

    /// The hold's gain per frame where the twin is loud enough to read it; checks it moves only one way.
    private static func assertMonotonic(held: [[Float]], twin: [[Float]], falling: Bool, rate: Double, file: StaticString = #filePath, line: UInt = #line) {
        for ear in 0..<2 {
            var last: Float = falling ? 1 : 0
            for index in held[ear].indices where abs(twin[ear][index]) > 0.02 {
                let gain = held[ear][index] / twin[ear][index]
                XCTAssertGreaterThanOrEqual(gain, -1e-4, file: file, line: line)
                XCTAssertLessThanOrEqual(gain, 1 + 1e-4, file: file, line: line)
                if falling {
                    XCTAssertLessThanOrEqual(gain, last + 1e-3, "ear \(ear) frame \(index) at \(rate): the fade never steps up", file: file, line: line)
                } else {
                    XCTAssertGreaterThanOrEqual(gain, last - 1e-3, "ear \(ear) frame \(index) at \(rate): the fade-in never steps down", file: file, line: line)
                }
                last = gain
            }
        }
    }

    // MARK: Tests

    /// Off fades the ears to exact silence over the 50 ms hold ramp, through the IOProcs; on fades them back to the
    /// unheld twin. No step either way, the session keeps rendering throughout.
    func testTheHoldFadesTheEarsOutAndBackThroughTheIOProcsAtEveryRate() throws {
        for rate in Self.rates {
            var pair = try makePair(rate: rate)
            let fade = Self.fadeFrames(rate)
            N60BinauralHeadphoneBridgeSetProcessingOffHold(pair.held, true, UInt32(fade))
            let down = step(&pair, rate: rate, frames: fade + 2 * Self.block)
            XCTAssertGreaterThan(Self.peak([Array(down.held[0][0..<64]), Array(down.held[1][0..<64])]), 0.001,
                                 "a fade, not a cut, at \(rate)")
            Self.assertMonotonic(held: down.held, twin: down.twin, falling: true, rate: rate)
            XCTAssertEqual(Self.peak(down.held, from: fade + Self.block), 0, "exact silence after the ramp at \(rate)")
            let quiet = step(&pair, rate: rate, frames: Int(rate * 0.05))
            XCTAssertEqual(Self.peak(quiet.held), 0, "stays silent while held at \(rate)")
            XCTAssertGreaterThan(Self.peak(quiet.twin), 0.01)

            N60BinauralHeadphoneBridgeSetProcessingOffHold(pair.held, false, UInt32(fade))
            let up = step(&pair, rate: rate, frames: fade + 2 * Self.block)
            Self.assertMonotonic(held: up.held, twin: up.twin, falling: false, rate: rate)
            let tail = fade + Self.block
            XCTAssertEqual(Array(up.held[0][tail...]), Array(up.twin[0][tail...]), "back to unity at \(rate)")
            XCTAssertEqual(Array(up.held[1][tail...]), Array(up.twin[1][tail...]))
        }
    }

    /// E30 S5: a volume change glides over 50 ms through the real IOProcs. A constant program makes the output the gain, so
    /// the largest step per sample is read directly; start-up is at the gain set before IO, with no glide from full level.
    func testAVolumeChangeGlidesWithoutAStepAtEveryRate() throws {
        for rate in Self.rates {
            let bridge = try makeBridge(rate: rate)
            N60BinauralHeadphoneBridgeSetOutputGainImmediate(bridge, 0.25)
            let frames = Int(n60_host_gain_ramp_frames(rate))
            XCTAssertEqual(frames, Int((rate * 0.05).rounded()))
            let rise = frames * Int(N60_HOST_GAIN_RISE_FACTOR)  // E30 G23: up is slower than down
            var time = 0
            func play(_ count: Int) -> [Float] {
                defer { time += count }
                return render(bridge, [[Float]](repeating: [Float](repeating: 0.25, count: count), count: 2), sampleTime: time)[0]
            }
            let start = play(Int(rate * 0.1))
            let quiet = try XCTUnwrap(start.last)
            XCTAssertGreaterThan(quiet, 0.01)
            XCTAssertLessThanOrEqual(start.max() ?? 1, quiet + 1e-6, "never above its gain while starting at \(rate)")
            let full = quiet * 4

            func glide(to gain: Float, from: Float, frames count: Int) throws -> Float {
                let before = try XCTUnwrap(last)
                N60BinauralHeadphoneBridgeSetOutputGain(bridge, gain)
                let out = play(count)
                let steps = zip([before] + out, out).map { $1 - $0 }
                XCTAssertLessThanOrEqual(steps.map(abs).max() ?? 1, full * abs(gain - from) / Float(gain > from ? rise : frames) + 1e-6, "step at \(rate)")
                XCTAssertTrue(steps.allSatisfy { gain > from ? $0 >= -1e-6 : $0 <= 1e-6 }, "one way at \(rate)")
                last = out.last
                return try XCTUnwrap(last)
            }
            var last: Float? = quiet
            XCTAssertEqual(try glide(to: 1, from: 0.25, frames: rise + Self.block), full, accuracy: 1e-6)
            let partWay = try glide(to: 0, from: 1, frames: frames / 2)
            XCTAssertGreaterThan(partWay, full * 0.2)
            XCTAssertLessThan(partWay, full * 0.8)
            XCTAssertEqual(try glide(to: 1, from: 0, frames: rise + Self.block), full, accuracy: 1e-6)

            // Quit part-way up, with a louder volume asked for after it: only down, to silence.
            _ = try glide(to: 0.25, from: 1, frames: frames + Self.block)
            _ = try glide(to: 1, from: 0.25, frames: rise / 2)
            let fade = Int(rate * 0.02)
            N60BinauralHeadphoneBridgeRequestShutdownFade(bridge, UInt32(fade))
            let before = try XCTUnwrap(last)
            N60BinauralHeadphoneBridgeSetOutputGain(bridge, 0.9)
            let out = play(fade + Self.block)
            let steps = zip([before] + out, out).map { $1 - $0 }
            XCTAssertLessThanOrEqual(steps.max() ?? 1, 1e-6, "never up at \(rate)")
            XCTAssertLessThanOrEqual(-(steps.min() ?? -1), before / Float(fade) + 1e-6, "no step at \(rate)")
            XCTAssertEqual(out.last, 0)
        }
    }

    /// Reset (a session reconfigure while off) keeps the hold at its wanted gain with no ramp in progress: reset part-way
    /// down a ramp, the bridge comes back silent rather than finishing the fade from where it was; reset part-way up, it
    /// comes back at unity, identical to its reset twin. Release after a held reset fades in from silence.
    func testResetKeepsTheHoldAtItsWantedGainAtEveryRate() throws {
        for rate in Self.rates {
            var pair = try makePair(rate: rate)
            let long = UInt32(rate)  // a one-second ramp, so a reset lands part-way
            N60BinauralHeadphoneBridgeSetProcessingOffHold(pair.held, true, long)
            let partWay = step(&pair, rate: rate, frames: 2 * Self.block)
            XCTAssertGreaterThan(Self.peak(partWay.held, from: Self.block), 0.01, "still ramping at \(rate)")
            XCTAssertTrue(N60BinauralHeadphoneBridgeReset(pair.held))
            XCTAssertTrue(N60BinauralHeadphoneBridgeReset(pair.twin))
            let afterReset = step(&pair, rate: rate, frames: Int(rate * 0.1))
            XCTAssertEqual(Self.peak(afterReset.held), 0, "reset while held: silent at once at \(rate)")
            XCTAssertGreaterThan(Self.peak(afterReset.twin, from: afterReset.twin[0].count - Self.block), 0.01,
                                 "the twin plays again after its reset at \(rate)")

            let fade = Self.fadeFrames(rate)
            N60BinauralHeadphoneBridgeSetProcessingOffHold(pair.held, false, UInt32(fade))
            let up = step(&pair, rate: rate, frames: fade + 2 * Self.block)
            XCTAssertEqual(up.held[0][0], 0, accuracy: 1e-3, "release fades in from silence at \(rate)")
            Self.assertMonotonic(held: up.held, twin: up.twin, falling: false, rate: rate)
            XCTAssertEqual(Array(up.held[0][(fade + Self.block)...]), Array(up.twin[0][(fade + Self.block)...]))

            N60BinauralHeadphoneBridgeSetProcessingOffHold(pair.held, true, UInt32(fade))
            _ = step(&pair, rate: rate, frames: fade + 2 * Self.block)
            N60BinauralHeadphoneBridgeSetProcessingOffHold(pair.held, false, long)
            let rising = step(&pair, rate: rate, frames: 2 * Self.block)
            XCTAssertLessThan(Self.peak(rising.held), Self.peak(rising.twin), "part-way up at \(rate)")
            XCTAssertTrue(N60BinauralHeadphoneBridgeReset(pair.held))
            XCTAssertTrue(N60BinauralHeadphoneBridgeReset(pair.twin))
            let unity = step(&pair, rate: rate, frames: Int(rate * 0.1))
            XCTAssertEqual(unity.held, unity.twin, "reset while released: unity at once, no ramp, at \(rate)")
        }
    }
}
