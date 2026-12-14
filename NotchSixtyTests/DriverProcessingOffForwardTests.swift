import CoreAudio
import XCTest
@testable import NotchSixty

// E36 S8, S8b: the driver path's processing-off forward, on the real DAC callback (`N60VirtualRingOutputIOProc`) with a
// plain-memory ring and recording session procs, at the eight standard rates. Forwarding passes the ring to the output
// unprocessed at the app's gain on the session's forward routes (G30), while the session's bridge keeps running underneath
// (G31: its FIFO stays current; G32: its meters and graph run); ending it slews to zero and then hands the output back. What a real DAC plays is bench B-list item "E36 S8" in docs/epics/E36.md.
@MainActor
final class DriverProcessingOffForwardTests: XCTestCase {
    private static let rates = VirtualDeviceCaptureTests.rates
    private static let group = "ABCDE12345.group.n60vd"
    private static let frames = 512

    enum Recorder {
        nonisolated(unsafe) static var captureCalls = 0
        nonisolated(unsafe) static var outputCalls = 0
        /// Frames the bridge was handed and frames it consumed: equal means its FIFO never holds stale audio (G31).
        nonisolated(unsafe) static var capturedFrames = 0
        nonisolated(unsafe) static var renderedFrames = 0
        static func reset() { captureCalls = 0; outputCalls = 0; capturedFrames = 0; renderedFrames = 0 }
    }

    private static let captureProc: AudioDeviceIOProc = { _, _, input, _, _, _, _ in
        Recorder.captureCalls += 1
        let buffer = input.pointee.mBuffers
        Recorder.capturedFrames += Int(buffer.mDataByteSize) / (Int(buffer.mNumberChannels) * MemoryLayout<Float>.size)
        return noErr
    }
    /// Writes a marker the forward must overwrite, as a bridge under the processing-off hold writes its own output.
    private static let outputProc: AudioDeviceIOProc = { _, _, _, _, output, _, _ in
        Recorder.outputCalls += 1
        let buffer = output.pointee.mBuffers
        let frames = Int(buffer.mDataByteSize) / (Int(buffer.mNumberChannels) * MemoryLayout<Float>.size)
        Recorder.renderedFrames += frames
        if let data = buffer.mData?.assumingMemoryBound(to: Float.self) {
            for i in 0..<(frames * Int(buffer.mNumberChannels)) { data[i] = 7 }
        }
        return noErr
    }

    private final class Quiet: LeaseScheduler {
        final class Timer: LeaseTimer { func cancel() {} }
        func schedule(everyMs interval: UInt32, _ handler: @escaping @Sendable () -> Void) -> any LeaseTimer { Timer() }
    }

    /// Opens an attachment at `rate` and primes the ring; returns it with the ring and a block writer.
    private func open(rate: Double, layout: VirtualDeviceLayout) throws
        -> (attachment: DriverCaptureAttachment, ring: VirtualDeviceCaptureTests.MemoryRing, token: UnsafeMutablePointer<Int>) {
        let channels = layout.channelCount
        let ring = VirtualDeviceCaptureTests.MemoryRing(channels: UInt32(channels), rate: rate)
        let request = DriverCaptureSelection.Request(
            plugIn: 77, appGroupID: Self.group, access: VirtualDeviceCaptureTests.FakePlugIn(),
            mapper: VirtualDeviceCaptureTests.FakeMapper(ring: ring), scheduler: Quiet(), dacRates: { _, _ in Self.rates })
        let token = UnsafeMutablePointer<Int>.allocate(capacity: 1)
        let attachment = try DriverCaptureAttachment.open(
            request, outputUID: "dac", outputDeviceID: 5, dacRate: rate, maxCallbackFrames: UInt32(Self.frames),
            channelCount: channels, clientData: token, captureProc: Self.captureProc, outputProc: Self.outputProc)
        return (attachment, ring, token)
    }

    private func writeRing(_ ring: VirtualDeviceCaptureTests.MemoryRing, channels: Int, frames: Int) {
        var block = [Float](repeating: 0, count: frames * channels)
        for frame in 0..<frames { for c in 0..<channels { block[frame * channels + c] = Float(c + 1) / 16 } }
        _ = block.withUnsafeBufferPointer { n60_vd_ring_write(ring.storage, $0.baseAddress, UInt32(frames), 1) }
    }

    /// One DAC callback with `outChannels` interleaved output channels; returns the output.
    private func callback(_ attachment: DriverCaptureAttachment, ring: VirtualDeviceCaptureTests.MemoryRing, ringChannels: Int,
                          outChannels: Int) -> [Float] {
        writeRing(ring, channels: ringChannels, frames: Self.frames)
        var out = [Float](repeating: 9, count: Self.frames * outChannels)
        var time = AudioTimeStamp()
        out.withUnsafeMutableBytes { raw in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: UInt32(outChannels), mDataByteSize: UInt32(raw.count), mData: raw.baseAddress))
            var input = list
            XCTAssertEqual(N60VirtualRingOutputIOProc(5, &time, &input, &time, &list, &time, attachment.outputClientData), noErr)
        }
        return out
    }

    func testForwardPassesTheFrontPairAtTheAppGainThenHandsBackToTheBridgeAtEveryRate() throws {
        for rate in Self.rates {
            for layout in [VirtualDeviceLayout.stereo, .surround51, .surround714] {
                Recorder.reset()
                let channels = layout.channelCount
                let (attachment, ring, token) = try open(rate: rate, layout: layout)
                defer { attachment.close(); token.deallocate() }
                writeRing(ring, channels: channels, frames: 4096)
                let context = "\(layout) at \(rate)"

                // Not forwarding: the bridge runs, as before.
                _ = callback(attachment, ring: ring, ringChannels: channels, outChannels: 2)
                XCTAssertEqual(Recorder.outputCalls, 1, context)
                Recorder.reset()

                // 20 ms is at most 7,680 frames at 384 kHz: 16 callbacks of 512 settle every rate.
                attachment.setForwardGain(0.5)
                var last: [Float] = []
                for _ in 0..<18 { last = callback(attachment, ring: ring, ringChannels: channels, outChannels: 2) }
                XCTAssertEqual(Recorder.outputCalls, 18, "the bridge keeps running under the forward (G32): \(context)")
                XCTAssertEqual(Recorder.captureCalls, 18, context)
                XCTAssertEqual(Recorder.capturedFrames, Recorder.renderedFrames,
                               "every block fed to the bridge is consumed: no stale FIFO (G31): \(context)")
                XCTAssertFalse(last.contains(7), "the forward overwrites the bridge's output: \(context)")
                XCTAssertEqual(last[last.count - 2], 0.5 * 1 / 16, accuracy: 1e-6, "left at the app's gain: \(context)")
                XCTAssertEqual(last[last.count - 1], 0.5 * 2 / 16, accuracy: 1e-6, "right at the app's gain: \(context)")
                XCTAssertEqual(attachment.source.forwardGainApplied, 0.5, accuracy: 1e-6, context)

                // A volume change slews: the next callback does not jump to the new gain at its first frame.
                attachment.setForwardGain(0.1)
                let slewing = callback(attachment, ring: ring, ringChannels: channels, outChannels: 2)
                XCTAssertEqual(slewing[0], 0.5 / 16, accuracy: 0.002, "no step at the first frame: \(context)")

                // Muted: forwards exact silence.
                attachment.setForwardGain(0)
                for _ in 0..<18 { last = callback(attachment, ring: ring, ringChannels: channels, outChannels: 2) }
                XCTAssertTrue(last.allSatisfy { $0 == 0 }, "muted forwards silence: \(context)")

                // Back to forwarding, then Start: ends after the slew to zero, then the bridge runs again.
                attachment.setForwardGain(0.5)
                for _ in 0..<18 { _ = callback(attachment, ring: ring, ringChannels: channels, outChannels: 2) }
                attachment.setForwardGain(nil)
                for _ in 0..<18 { last = callback(attachment, ring: ring, ringChannels: channels, outChannels: 2) }
                XCTAssertTrue(last.allSatisfy { $0 == 7 }, "the bridge's output plays again after Start: \(context)")
                XCTAssertEqual(Recorder.capturedFrames, Recorder.renderedFrames, "still no stale FIFO: \(context)")
                XCTAssertEqual(attachment.source.forwardGainApplied, 0, context)
            }
        }
    }

    func testForwardFillsOnlyTheFrontPairOfAMultichannelDACAndHandlesNonInterleavedOutputs() throws {
        let rate = 48_000.0
        let (attachment, ring, token) = try open(rate: rate, layout: .stereo)
        defer { attachment.close(); token.deallocate() }
        writeRing(ring, channels: 2, frames: 4096)
        attachment.setForwardGain(1)
        var six = [Float]()
        for _ in 0..<4 { six = callback(attachment, ring: ring, ringChannels: 2, outChannels: 6) }
        let tail = Array(six.suffix(6))
        XCTAssertEqual(tail[0], 1.0 / 16, accuracy: 1e-6)
        XCTAssertEqual(tail[1], 2.0 / 16, accuracy: 1e-6)
        XCTAssertEqual(Array(tail[2...]), [0, 0, 0, 0], "the other lanes are silent")

        // Two non-interleaved one-channel buffers: left and right.
        writeRing(ring, channels: 2, frames: Self.frames)
        var left = [Float](repeating: 9, count: Self.frames)
        var right = [Float](repeating: 9, count: Self.frames)
        var time = AudioTimeStamp()
        left.withUnsafeMutableBytes { l in
            right.withUnsafeMutableBytes { r in
                let buffers = UnsafeMutableRawPointer.allocate(
                    byteCount: MemoryLayout<AudioBufferList>.size + MemoryLayout<AudioBuffer>.size, alignment: 16)
                defer { buffers.deallocate() }
                let list = buffers.bindMemory(to: AudioBufferList.self, capacity: 1)
                list.pointee.mNumberBuffers = 2
                withUnsafeMutablePointer(to: &list.pointee.mBuffers) { first in
                    let pair = UnsafeMutableBufferPointer(start: first, count: 2)
                    pair[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(l.count), mData: l.baseAddress)
                    pair[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(r.count), mData: r.baseAddress)
                }
                XCTAssertEqual(
                    N60VirtualRingOutputIOProc(5, &time, list, &time, list, &time, attachment.outputClientData), noErr)
            }
        }
        XCTAssertEqual(left.last!, 1.0 / 16, accuracy: 1e-6)
        XCTAssertEqual(right.last!, 2.0 / 16, accuracy: 1e-6)
    }

    /// G30: the forward follows the session's routes: a pair offset on a six-channel DAC, and an active map that has no
    /// full-range bus forwards silence (protection).
    func testForwardFollowsTheSessionsOutputMapAtEveryRate() throws {
        var pairMap = N60SameDeviceOutputMap()
        var pair = [N60SpeakerOutputRouteDescriptor(bus: N60SpeakerOutputBusLeftFullRange, physicalChannelIndex: 2),
                    N60SpeakerOutputRouteDescriptor(bus: N60SpeakerOutputBusRightFullRange, physicalChannelIndex: 3)]
        XCTAssertTrue(N60SameDeviceOutputMapCompile(6, &pair, 2, &pairMap))
        var activeMap = N60SameDeviceOutputMap()
        var active = [N60SpeakerOutputRouteDescriptor(bus: N60SpeakerOutputBusLeftLow, physicalChannelIndex: 0),
                      N60SpeakerOutputRouteDescriptor(bus: N60SpeakerOutputBusRightLow, physicalChannelIndex: 1),
                      N60SpeakerOutputRouteDescriptor(bus: N60SpeakerOutputBusLeftHigh, physicalChannelIndex: 2),
                      N60SpeakerOutputRouteDescriptor(bus: N60SpeakerOutputBusRightHigh, physicalChannelIndex: 3)]
        XCTAssertTrue(N60SameDeviceOutputMapCompile(6, &active, 4, &activeMap))
        for rate in Self.rates {
            let (attachment, ring, token) = try open(rate: rate, layout: .stereo)
            defer { attachment.close(); token.deallocate() }
            writeRing(ring, channels: 2, frames: 4096)
            attachment.setForwardRoutes(DriverCaptureAttachment.speakerForwardRoutes(map: pairMap, outputChannels: 6))
            attachment.setForwardGain(1)
            var six = [Float]()
            for _ in 0..<18 { six = callback(attachment, ring: ring, ringChannels: 2, outChannels: 6) }
            let tail = Array(six.suffix(6))
            XCTAssertEqual(tail[2], 1.0 / 16, accuracy: 1e-6, "left on DAC 3 at \(rate)")
            XCTAssertEqual(tail[3], 2.0 / 16, accuracy: 1e-6, "right on DAC 4 at \(rate)")
            XCTAssertEqual([tail[0], tail[1], tail[4], tail[5]], [0, 0, 0, 0], "the other channels are silent at \(rate)")

            let routes = DriverCaptureAttachment.speakerForwardRoutes(map: activeMap, outputChannels: 6)
            XCTAssertTrue(routes.isEmpty, "an active crossover has no full-range destination")
            attachment.setForwardRoutes(routes)
            six = callback(attachment, ring: ring, ringChannels: 2, outChannels: 6)
            XCTAssertTrue(six.allSatisfy { $0 == 0 }, "unprocessed full range never reaches an active speaker's drivers at \(rate)")
        }
    }

    func testWithNoForwardTheSessionIsUntouched() throws {
        Recorder.reset()
        let (attachment, ring, token) = try open(rate: 96_000, layout: .stereo)
        defer { attachment.close(); token.deallocate() }
        writeRing(ring, channels: 2, frames: 4096)
        for _ in 0..<4 { _ = callback(attachment, ring: ring, ringChannels: 2, outChannels: 2) }
        XCTAssertEqual(Recorder.outputCalls, 4)
        XCTAssertEqual(Recorder.captureCalls, 4)
        attachment.setForwardGain(nil)
        XCTAssertEqual(attachment.source.forwardGainApplied, 0)
    }
}
