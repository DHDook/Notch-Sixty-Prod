import CoreAudio
import Foundation

/// E39 S6b: the Room Correction page's left-then-right measurement through an output group. One take of the multichannel
/// measurement transport carries both passes: the left sweep is its primary program, the right sweep a lane program that
/// starts later on the same timeline, so left and right may sit on different devices and still share the leader's clock.
/// Control plane only (main actor or caller's thread); the realtime work is the inner transport's, whose bridge plays the
/// two preloaded programs and allocates nothing in the callback.
/// - Latency: none added. Sample rate: the plan's, any. Channels: two flattened group channels. Reset: one take each.
final class OutputGroupStereoMeasurementTransport: RoomCorrectionCalibrationTransporting {
    /// What the inner transport needs. Replaced in tests.
    struct Request {
        var routePlan: LiveNChannelOutputRoutePlan
        var outputs: [AudioOutputDevice]
        var input: AudioInputDevice
        var inputChannelIndex: Int
        var program: RoomCorrectionSweepProgram
        /// The left speaker's flattened channel, and what it plays: the sweep, then silence to the end of the right sweep.
        var leftChannel: UInt32
        var leftSamples: [Float]
        var right: MultichannelLaneProgram
    }
    typealias InnerFactory = (Request) throws -> any MultichannelCalibrationTransporting

    static var hardware: InnerFactory {
        { request in
            try MultichannelCalibrationTransport(
                routePlan: request.routePlan, availableOutputs: request.outputs, input: request.input,
                inputChannelIndex: request.inputChannelIndex, program: request.program,
                physicalOutputChannelIndex: request.leftChannel, outputSweepSamples: request.leftSamples,
                laneProgramsForOutputs: [request.right])
        }
    }

    private let inner: any MultichannelCalibrationTransporting
    private let plan: RoomCorrectionMeasurementPlan
    private let offsets: StereoCaptureOffsets

    init(
        routePlan: LiveNChannelOutputRoutePlan, outputs: [AudioOutputDevice], input: AudioInputDevice,
        inputChannelIndex: Int, plan: RoomCorrectionMeasurementPlan,
        offset: (UInt32) -> MeasurementOffsetCorrection, factory: InnerFactory = OutputGroupStereoMeasurementTransport.hardware
    ) throws {
        func channel(_ role: OutputProgramRole) throws -> UInt32 {
            guard let index = routePlan.programLayout.roles.firstIndex(of: role),
                  routePlan.programPhysicalChannels.indices.contains(index)
            else { throw OutputGroupMeasurementIssue.missingSpeaker(role) }
            return routePlan.programPhysicalChannels[index]
        }
        let left = try channel(.frontLeft), right = try channel(.frontRight)
        let program = plan.program
        var samples = program.sweepSamples
        // The capture is lead-in, output, tail: silence up to the right sweep's end makes it exactly the plan's timeline.
        samples.append(contentsOf: repeatElement(
            0, count: plan.rightPass.sweepEndFrameExclusive - program.leadInFrames - samples.count))
        self.plan = plan
        offsets = StereoCaptureOffsets(left: offset(left), right: offset(right), sampleRate: program.sampleRate)
        inner = try factory(Request(
            routePlan: routePlan, outputs: outputs, input: input, inputChannelIndex: inputChannelIndex, program: program,
            leftChannel: left, leftSamples: samples,
            right: .init(samples: program.sweepSamples, startFrame: plan.rightPass.sweepStartFrame, outputChannelIndex: right)))
    }

    var ioDeviceID: AudioObjectID? { inner.ioDeviceID }
    func start() throws { try inner.start() }
    func cancel() { inner.cancel() }

    func snapshot() -> N60RoomMeasurementBridgeSnapshot? {
        guard let state = inner.snapshot() else { return nil }
        return N60RoomMeasurementBridgeSnapshot(
            frameCursor: state.frameCursor, totalFrameCount: state.totalFrameCount,
            leftCapturedFrames: Self.captured(state.frameCursor, plan.leftPass),
            rightCapturedFrames: Self.captured(state.frameCursor, plan.rightPass),
            callbacks: state.callbacks, unsupportedBufferLayouts: state.unsupportedBufferLayouts, complete: state.complete)
    }

    func finishAndMaterialize() throws -> RoomCorrectionCalibrationCapture {
        let samples = try inner.finishAndMaterialize().samples
        guard samples.count >= plan.rightPass.captureEndFrameExclusive else {
            throw MultichannelCalibrationTransportError.incompleteCapture
        }
        return RoomCorrectionCalibrationCapture(
            left: Array(samples[plan.leftPass.captureStartFrame..<plan.leftPass.captureEndFrameExclusive]),
            right: Array(samples[plan.rightPass.captureStartFrame..<plan.rightPass.captureEndFrameExclusive]),
            pendingOffsets: offsets)
    }

    private static func captured(_ cursor: UInt32, _ pass: RoomCorrectionMeasurementPassPlan) -> UInt32 {
        UInt32(min(max(Int(cursor) - pass.captureStartFrame, 0), pass.captureFrameCount))
    }
}

/// The offsets the two passes of a group capture still carry (E39 S6b).
struct StereoCaptureOffsets: Equatable, Sendable {
    var left: MeasurementOffsetCorrection
    var right: MeasurementOffsetCorrection
    var sampleRate: Double

    var warning: String? { left.warning ?? right.warning }
}

extension RoomCorrectionCalibrationCapture {
    /// Both passes on the reference device's timeline. Transforms whole captures: call it on a worker thread.
    func offsetCorrected() throws -> RoomCorrectionCalibrationCapture {
        guard let pending = pendingOffsets else { return self }
        return RoomCorrectionCalibrationCapture(
            left: try pending.left.applying(to: left, sampleRate: pending.sampleRate),
            right: try pending.right.applying(to: right, sampleRate: pending.sampleRate))
    }
}
