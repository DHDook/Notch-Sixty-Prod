import XCTest
@testable import NotchSixty

/// E35 S3 follow-ups.
///   - G14: the small-buffer fallback. Above 192 kHz an output buffer under 32 frames folds instead of rendering (the
///     R18 bench's 16-frame rows there are reported, not judged); at 192 kHz and below every buffer renders.
///   - G16: the lip-sync total includes the surround render's latency, which runs on the capture side before the bridge
///     queue. It has its own "Surround render" line; the "Capture input buffer" line stays the buffers alone.
final class ProgramSurroundFollowupTests: XCTestCase {
    private static let rates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000]

    // MARK: G14

    func testSmallBufferFallbackOnlyAbove192kAndUnder32Frames() {
        for rate in Self.rates {
            for frames: UInt32 in [1, 15, 16, 31, 32, 33, 64, 512, 4_096] {
                let refusal = ProgramSurroundDecision.bufferRefusal(bufferFrames: frames, sampleRate: rate)
                if rate > 192_000.5 && frames < 32 {
                    let reason = try? XCTUnwrap(refusal, "\(rate) Hz, \(frames) frames")
                    XCTAssertEqual(reason, ProgramSurroundStatus.bufferTooSmallReason(bufferFrames: frames, sampleRate: rate))
                    XCTAssertTrue(reason?.contains("\(frames)") ?? false)
                    XCTAssertTrue(reason?.contains("\(Int(rate)) Hz") ?? false)
                } else {
                    XCTAssertNil(refusal, "\(rate) Hz, \(frames) frames")
                }
            }
        }
        XCTAssertEqual(ProgramSurroundDecision.minimumBufferFramesAbove192k, 32)
    }

    // MARK: G16

    func testRenderLatencyJoinsTheInputSideOnBothPaths() throws {
        for rate in Self.rates {
            let render: UInt32 = 128
            let target: UInt32 = 1_024
            let reading = AudioDeviceLatencyReader.Reading(latencySeconds: 0.0005, bufferSeconds: 512 / rate)
            let tap = try XCTUnwrap(SignalPathInputBuffering.make(
                TransportCaptureBuffering(aggregateDeviceID: 7, ringPrimeFrames: nil, bridgeTargetFrames: target,
                                          inputRate: rate, captureRenderFrames: render),
                aggregateReading: reading))
            XCTAssertEqual(tap.path, .processTap)
            XCTAssertEqual(tap.renderSeconds, Double(render) / rate, accuracy: 1e-15)
            XCTAssertEqual(tap.bufferSeconds, 0.0005 + 512 / rate + Double(target) / rate, accuracy: 1e-12)
            XCTAssertEqual(tap.seconds, tap.bufferSeconds + Double(render) / rate, accuracy: 1e-12)

            let driver = try XCTUnwrap(SignalPathInputBuffering.make(
                TransportCaptureBuffering(aggregateDeviceID: nil, ringPrimeFrames: 256, bridgeTargetFrames: target,
                                          inputRate: rate, captureRenderFrames: render),
                aggregateReading: nil))
            XCTAssertEqual(driver.path, .virtualDriver)
            XCTAssertEqual(driver.seconds, Double(256 + target + render) / rate, accuracy: 1e-12)

            // The total adds the render once; the input line shows the buffers alone and the render has its own line.
            let totals = SignalPathTotals(sampleRate: rate, graphFrames: 300, bufferSeconds: 0.002, deviceSeconds: 0.001,
                                          input: tap)
            XCTAssertEqual(totals.addedSeconds, tap.bufferSeconds + Double(render) / rate + 300 / rate + 0.002, accuracy: 1e-12)
            XCTAssertEqual(totals.inputText, SignalPathTotals.milliseconds(tap.bufferSeconds))
            XCTAssertEqual(totals.surroundRenderText, SignalPathTotals.milliseconds(Double(render) / rate))
            XCTAssertEqual(totals.toSpeakerSeconds ?? 0, totals.addedSeconds + 0.001, accuracy: 1e-12)
        }
    }

    func testNoRenderLineWithoutTheSurroundRender() throws {
        let plain = try XCTUnwrap(SignalPathInputBuffering.make(
            TransportCaptureBuffering(aggregateDeviceID: 7, ringPrimeFrames: nil, bridgeTargetFrames: 512, inputRate: 48_000),
            aggregateReading: AudioDeviceLatencyReader.Reading(latencySeconds: 0, bufferSeconds: 0.01)))
        XCTAssertEqual(plain.renderSeconds, 0)
        XCTAssertEqual(plain.seconds, plain.bufferSeconds)
        let totals = SignalPathTotals(sampleRate: 48_000, graphFrames: 0, bufferSeconds: nil, deviceSeconds: nil, input: plain)
        XCTAssertNil(totals.surroundRenderText)
        XCTAssertNil(SignalPathTotals(sampleRate: 48_000, graphFrames: 0, bufferSeconds: nil, deviceSeconds: nil)
            .surroundRenderText)
    }
}
