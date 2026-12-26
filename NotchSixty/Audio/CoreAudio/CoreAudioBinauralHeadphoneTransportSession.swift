import CoreAudio
import Foundation

enum BinauralHeadphoneTransportError: Error, Equatable, LocalizedError {
    case programChannelCountMismatch(tap: UInt32, expected: UInt32)
    case programLayoutMismatch
    case outputMustBeStereo(UInt32)
    case sampleRateMismatch(source: Double, output: Double)
    case bridgeAllocationFailed
    case protectionConfigurationFailed
    case ioProcUnavailable(role: String)
    case outputBufferExceedsBridgeCapacity(bufferFrames: UInt32, capacityFrames: UInt32)
    case captureBufferSizeMismatch(capture: UInt32, output: UInt32)
    case headTrackingGenerationFailed
    case longResponseNeedsUnifiedGraph

    var errorDescription: String? {
        switch self {
        case .programChannelCountMismatch(let tap, let expected):
            return "Virtual Speakers captured \(tap) program channels but the selected layout expects \(expected)."
        case .programLayoutMismatch:
            return "The Virtual Speakers program source does not expose the semantic channel roles required by the selected layout."
        case .outputMustBeStereo(let channels):
            return "Virtual Speakers requires a two-channel headphone output; the selected output exposes \(channels) channels."
        case .sampleRateMismatch(let source, let output):
            return "Virtual Speakers requires native-rate program and headphone endpoints; source is \(source) Hz and output is \(output) Hz."
        case .longResponseNeedsUnifiedGraph:
            return "This binaural response is longer than the legacy renderer supports and needs the unified graph, which is not available for the current setup."
        case .bridgeAllocationFailed:
            return "Unable to prepare the realtime binaural/headphone renderer."
        case .protectionConfigurationFailed:
            return "Unable to configure the downstream headphone true-peak limiter."
        case .ioProcUnavailable(let role):
            return "Core Audio did not return a usable Virtual Speakers \(role) callback."
        case .outputBufferExceedsBridgeCapacity(let frames, let capacity):
            return "Virtual Speakers startup requires \(frames) buffered frames but bridge capacity is \(capacity)."
        case .captureBufferSizeMismatch(let capture, let output):
            return "Virtual Speakers capture quantum is \(capture) frames; headphone output quantum is \(output) frames."
        case .headTrackingGenerationFailed:
            return "Unable to prepare the next head-tracked binaural renderer generation."
        }
    }
}

/// Full-duplex owner for semantic decoded PCM -> PR57 binaural -> PR56 headphone
/// correction -> dedicated protection -> physical stereo headphones.
///
/// The program source may differ from the headphone output. That distinction is
/// required for true 5.1/7.1.4 virtualization because channels already discarded
/// by an upstream stereo mix cannot be reconstructed at the headphone endpoint.
final class CoreAudioBinauralHeadphoneTransportSession {
    static let bridgeCapacityFrames: UInt32 = RateCapacity.fixedRingFrames

    let selectedOutput: AudioOutputDevice
    let programSource: AudioOutputDevice
    let programLayout: OutputProgramLayout
    private(set) var tapFormat = AudioStreamFormatDescription(AudioStreamBasicDescription())
    private(set) var outputFormat = AudioStreamFormatDescription(AudioStreamBasicDescription())
    private(set) var startupGateTargetFrames: UInt32 = 0
    private(set) var startupGateActivationFrames: UInt32 = 0

    var startupGateOpened: Bool {
        guard let bridge else { return false }
        return N60BinauralHeadphoneBridgeGetSnapshot(bridge).outputGateOpen
    }

    /// E31 S3 (G12): the capture side of this session, for the lip-sync total. Main actor only: the properties it reads
    /// are written by build, start and stop, which the engine runs on the main actor.
    var captureBuffering: TransportCaptureBuffering {
        TransportCaptureBuffering(
            aggregateDeviceID: driverAttachment == nil ? aggregateDeviceID : nil, ringPrimeFrames: driverAttachment?.primeFrames,
            bridgeTargetFrames: startupGateTargetFrames,
            inputRate: driverAttachment == nil ? tapFormat.sampleRate : outputFormat.sampleRate)
    }

    var algorithmicLatencyFrames: UInt64 {
        guard let bridge else { return 0 }
        return N60BinauralHeadphoneBridgeGetSnapshot(bridge).algorithmicLatencyFrames
    }

    private var bridge: UnsafeMutablePointer<N60BinauralHeadphoneBridge>?
    /// E38 I6 fix: true while processing is off and the session renders silence (`setOutputSilenced`).
    private(set) var outputSilenced = false
    /// E6 S8b2d: the libn60core graph rendering the program (binaural, headphone DSP and
    /// protection); the only renderer, so a setup the core refuses fails the start. Created
    /// before IO starts and released only after the bridge is destroyed (see `stop`).
    private var unifiedGraphHost: UnifiedGraphHost?
    /// E38 S27 part 3 (G162), part 4 (G163): set by the engine while it republishes a Mono, EQ or lookahead edit, so the
    /// rebuild crossfade uses the linear law. The host picks the law of every other republish.
    var linearFadeForEQRepublish = false
    /// Set with it for an EQ edit, which may add a delaying FIR in front of the virtual speakers: linear only if it did not.
    var linearFadeOnlyAtEqualDelay = false
    /// Serialises the head-tracking thread's read of `unifiedGraphHost` with `stop`.
    private let graphReferenceLock = NSLock()
    /// Head poses the graph refused (single-orientation stage, full mailbox); guarded by `graphReferenceLock`.
    private(set) var headPosePostFailures: UInt64 = 0
    /// E6 S9b: the graph before any program DSP, kept so a live edit re-lays the program DSP and gain without
    /// rebuilding the response set.
    private(set) var unifiedGraphBaseSpec: UnifiedGraphSpec?
    private var audioUnitRack: AudioUnitLiveRackSwitchboard?
    /// E23 K1c: the graph the Audio Unit rack's adapter is bound to (once per graph; control thread only).
    private var rackBoundGraph: UnsafeMutableRawPointer?
    private let captureSource = ProcessTapCaptureSource()
    /// E36 S3b: set when the driver path is chosen; then there is no tap, no aggregate and no capture IOProc.
    private var driverAttachment: DriverCaptureAttachment?
    private var tapID: AudioObjectID { captureSource.tapID }
    private var aggregateDeviceID: AudioDeviceID { captureSource.aggregateDeviceID }
    private var captureIOProcID: AudioDeviceIOProcID?
    private var outputIOProcID: AudioDeviceIOProcID?
    private var isCaptureStarted = false
    private var isOutputStarted = false
    private var stopped = false

    init(
        selectedOutput: AudioOutputDevice,
        programSource: AudioOutputDevice,
        programLayout: OutputProgramLayout,
        preparedProfile: PreparedBinauralProfile,
        headphoneSnapshot: N60HeadphoneDSPSnapshot,
        programGain: Float,
        outputGain: Float,
        audioUnitRack: AudioUnitLiveRackSwitchboard? = nil,
        unifiedGraphSpec: UnifiedGraphSpec? = nil,
        unifiedGraphBaseSpec baseSpec: UnifiedGraphSpec? = nil,
        outputSilenced: Bool = false
    ) throws {
        self.selectedOutput = selectedOutput
        self.programSource = programSource
        self.programLayout = programLayout
        self.audioUnitRack = audioUnitRack

        let driverRequest = DriverCaptureSelection.shared.current
        do {
            let processObject = try CoreAudioSemanticTransportSupport.currentProcessObjectID(
                operationPrefix: "Virtual Speakers"
            )
            let description = ProcessTapSpec(
                excludedProcess: processObject,
                deviceUID: programSource.uid,
                name: "Notch Sixty Virtual Speakers Program",
                keepsAllChannels: true
            ).makeDescription()

            // The driver layout the ring carries for this program; nil on the tap path.
            let driverLayout: VirtualDeviceLayout?
            if driverRequest != nil {
                // By layout, not channel count: 5.1.2 has eight channels but not the 7.1 order (G22).
                guard let layout = programLayout.driverLayout else {
                    throw DriverCaptureError.unsupportedLayout(programLayout.displayName)
                }
                driverLayout = layout
            } else {
                driverLayout = nil
            }
            let tapASBD: AudioStreamBasicDescription
            if driverLayout == nil {
                try CoreAudioSemanticTransportSupport.check(
                    captureSource.createTap(description),
                    operation: "create Virtual Speakers program tap"
                )
                tapASBD = try CoreAudioSemanticTransportSupport.readStreamFormat(
                    objectID: tapID,
                    selector: kAudioTapPropertyFormat,
                    scope: kAudioObjectPropertyScopeGlobal,
                    operation: "read Virtual Speakers tap format"
                )
            } else {
                tapASBD = AudioStreamBasicDescription()
            }
            let outputASBD = try CoreAudioSemanticTransportSupport.readStreamFormat(
                objectID: selectedOutput.deviceID,
                selector: kAudioDevicePropertyStreamFormat,
                scope: kAudioDevicePropertyScopeOutput,
                operation: "read headphone output format"
            )
            outputFormat = AudioStreamFormatDescription(outputASBD)
            tapFormat = driverLayout?.streamFormat(sampleRate: outputFormat.sampleRate) ?? AudioStreamFormatDescription(tapASBD)

            guard tapFormat.isSupportedFloat32TransportFormat else {
                throw CoreAudioTransportError.unsupportedFormat(
                    role: "Virtual Speakers program tap",
                    format: tapFormat
                )
            }
            guard outputFormat.isSupportedStereoTransportFormat else {
                throw BinauralHeadphoneTransportError.outputMustBeStereo(
                    outputFormat.channelCount
                )
            }
            let expectedChannels = UInt32(programLayout.roles.count)
            guard tapFormat.channelCount == expectedChannels else {
                throw BinauralHeadphoneTransportError.programChannelCountMismatch(
                    tap: tapFormat.channelCount,
                    expected: expectedChannels
                )
            }
            guard abs(tapFormat.sampleRate - outputFormat.sampleRate) < 0.5 else {
                throw BinauralHeadphoneTransportError.sampleRateMismatch(
                    source: tapFormat.sampleRate,
                    output: outputFormat.sampleRate
                )
            }
            guard abs(preparedProfile.descriptor.sampleRate - outputFormat.sampleRate) < 0.5,
                  preparedProfile.descriptor.programLayout.channelCount == expectedChannels else {
                throw BinauralHeadphoneTransportError.programLayoutMismatch
            }

            let descriptions = try driverLayout?.channelDescriptions ?? CoreAudioSemanticTransportSupport.resolveInputChannelDescriptions(
                deviceID: programSource.deviceID,
                channelCount: tapFormat.channelCount
            )
            var inputMap = N60ProgramInputMap()
            let mapped = descriptions.withUnsafeBufferPointer { buffer in
                N60ProgramInputMapCompile(
                    buffer.baseAddress!,
                    UInt32(buffer.count),
                    preparedProfile.descriptor.programLayout,
                    &inputMap
                )
            }
            guard mapped else {
                throw BinauralHeadphoneTransportError.programLayoutMismatch
            }

            let outputBufferFrames = try CoreAudioSemanticTransportSupport.readUInt32Property(
                objectID: selectedOutput.deviceID,
                selector: kAudioDevicePropertyBufferFrameSize,
                scope: kAudioObjectPropertyScopeGlobal,
                operation: "read Virtual Speakers headphone buffer size"
            )
            let gatePolicy = AudioStartupGatePolicy(
                outputBufferFrames: outputBufferFrames,
                sampleRate: outputFormat.sampleRate
            )
            guard gatePolicy.activationBufferedFrames <= Self.bridgeCapacityFrames else {
                throw BinauralHeadphoneTransportError.outputBufferExceedsBridgeCapacity(
                    bufferFrames: gatePolicy.activationBufferedFrames,
                    capacityFrames: Self.bridgeCapacityFrames
                )
            }
            startupGateTargetFrames = gatePolicy.steadyStateTargetFrames
            startupGateActivationFrames = gatePolicy.activationBufferedFrames

            var protection = N60ProtectionSnapshotMakeBypassed(outputFormat.sampleRate)
            guard N60ProtectionSnapshotSetOversamplingFactor(
                    &protection,
                    N60OversamplingFactor4x
                  ),
                  N60ProtectionSnapshotSetLimiterAdvanced(
                    &protection,
                    true,
                    -1.0,
                    0.5,
                    90.0,
                    2.0,
                    true
                  ),
                  N60ProtectionSnapshotIsValid(&protection) else {
                throw BinauralHeadphoneTransportError.protectionConfigurationFailed
            }

            let newBridge: UnsafeMutablePointer<N60BinauralHeadphoneBridge>? =
                preparedProfile.leftIRs.withUnsafeBufferPointer { left in
                    preparedProfile.rightIRs.withUnsafeBufferPointer { right in
                        N60BinauralHeadphoneBridgeCreate(
                            Self.bridgeCapacityFrames,
                            inputMap,
                            preparedProfile.descriptor,
                            left.baseAddress!,
                            right.baseAddress!,
                            headphoneSnapshot,
                            protection,
                            programGain,
                            gatePolicy.activationBufferedFrames,
                            gatePolicy.fadeInFrames
                        )
                    }
                }
            guard let newBridge else {
                throw BinauralHeadphoneTransportError.bridgeAllocationFailed
            }
            if let audioUnitRack {
                guard abs(audioUnitRack.format.sampleRate - outputFormat.sampleRate) < 0.5,
                      audioUnitRack.format.channelCount == Int(expectedChannels),
                      N60BinauralHeadphoneBridgeConfigureAudioUnitRack(
                        newBridge,
                        audioUnitRack.processor
                      ) else {
                    N60BinauralHeadphoneBridgeDestroy(newBridge)
                    throw CoreAudioTransportError.audioUnitRackConfigurationFailed
                }
            }
            // The graph is the only render path (E23 K1): a refusal fails the start by name.
            func rejection(_ reason: UnifiedGraphFallbackReason) -> Error {
                N60BinauralHeadphoneBridgeDestroy(newBridge)
                return LiveNChannelTransportError.unifiedGraphRejected(reason)
            }
            guard let spec = unifiedGraphSpec else { throw rejection(.specRejected) }
            // E23 K1c: the rack is the graph's EXTERNAL stage over every program lane; the adapter slices a block
            // larger than the rack's maximumFramesPerSlice itself.
            var startSpec = spec
            if let audioUnitRack {
                do {
                    startSpec = try Self.insertingRackStage(
                        into: spec, latencyFrames: audioUnitRack.latencyFrames, laneCount: programLayout.roles.count)
                } catch {
                    N60BinauralHeadphoneBridgeDestroy(newBridge)
                    throw error
                }
            }
            switch Self.makeUnifiedGraph(
                spec: startSpec,
                bridge: newBridge,
                sampleRate: outputFormat.sampleRate,
                laneCount: programLayout.roles.count,
                outputBufferFrames: outputBufferFrames
            ) {
            case .success(let host):
                unifiedGraphHost = host
                host.enableIdleRender()  // E23 S5b
                OutputDitherFollower.attach(to: host, device: selectedOutput, laneCount: Int(host.outputChannels))
                if audioUnitRack != nil { rackBoundGraph = host.rawGraph }
                unifiedGraphBaseSpec = baseSpec
                // The graph's INPUT_GAIN stage carries the program gain from here on, so it can follow
                // live edits; the bridge must not apply it a second time.
                newBridge.pointee.programGainLinear = 1
            case .failure(let reason):
                throw rejection(reason)
            }
            bridge = newBridge
            installLoudnessWorker(newBridge, sampleRate: outputFormat.sampleRate)
            N60BinauralHeadphoneBridgeSetOutputGainImmediate(newBridge, outputGain)
            // E38 I6 fix: a silent start (processing off) renders no block at full level; IO has not started yet.
            N60BinauralHeadphoneBridgeSetProcessingOffHoldImmediate(newBridge, outputSilenced)
            self.outputSilenced = outputSilenced

            if driverLayout == nil {
                let aggregateSpec = TapAggregateSpec(
                    name: "Notch Sixty Virtual Speakers Tap",
                    uidPrefix: "com.dhdook.NotchSixty.binaural",
                    tapUID: description.uuid.uuidString,
                    tapDriftCompensation: false
                )
                try CoreAudioSemanticTransportSupport.check(
                    captureSource.createAggregate(aggregateSpec),
                    operation: "create Virtual Speakers tap aggregate"
                )
                try CoreAudioSemanticTransportSupport.waitForDeviceAlive(
                    aggregateDeviceID,
                    operationPrefix: "Virtual Speakers"
                )
                try CoreAudioSemanticTransportSupport.writeFloat64Property(
                    objectID: aggregateDeviceID,
                    selector: kAudioDevicePropertyNominalSampleRate,
                    scope: kAudioObjectPropertyScopeGlobal,
                    value: outputFormat.sampleRate,
                    operation: "set Virtual Speakers aggregate sample rate"
                )
                try CoreAudioSemanticTransportSupport.writeUInt32Property(
                    objectID: aggregateDeviceID,
                    selector: kAudioDevicePropertyBufferFrameSize,
                    scope: kAudioObjectPropertyScopeGlobal,
                    value: outputBufferFrames,
                    operation: "set Virtual Speakers aggregate buffer size"
                )
                let captureBufferFrames = try CoreAudioSemanticTransportSupport.readUInt32Property(
                    objectID: aggregateDeviceID,
                    selector: kAudioDevicePropertyBufferFrameSize,
                    scope: kAudioObjectPropertyScopeGlobal,
                    operation: "read Virtual Speakers aggregate buffer size"
                )
                guard captureBufferFrames == outputBufferFrames else {
                    throw BinauralHeadphoneTransportError.captureBufferSizeMismatch(
                        capture: captureBufferFrames,
                        output: outputBufferFrames
                    )
                }
            }

            let clientData = UnsafeMutableRawPointer(newBridge)
            if let driverRequest, let driverLayout {
                let attachment = try DriverCaptureAttachment.open(
                    driverRequest, outputUID: selectedOutput.uid, outputDeviceID: selectedOutput.deviceID,
                    dacRate: outputFormat.sampleRate, maxCallbackFrames: outputBufferFrames,
                    channelCount: driverLayout.channelCount, clientData: clientData,
                    captureProc: N60BinauralHeadphoneCaptureIOProc, outputProc: N60BinauralHeadphoneOutputIOProc)
                // E36 S8b (G30): headphones play the front pair on channels 0 and 1, as the bridge writes them.
                attachment.setForwardRoutes(DriverCaptureAttachment.speakerForwardRoutes(
                    map: nil, outputChannels: outputFormat.channelCount))
                driverAttachment = attachment
                try CoreAudioSemanticTransportSupport.check(
                    AudioDeviceCreateIOProcID(
                        selectedOutput.deviceID, N60VirtualRingOutputIOProc, attachment.outputClientData, &outputIOProcID),
                    operation: "create virtual driver headphone IOProc"
                )
            } else {
                try CoreAudioSemanticTransportSupport.check(
                    AudioDeviceCreateIOProcID(
                        aggregateDeviceID,
                        N60BinauralHeadphoneCaptureIOProc,
                        clientData,
                        &captureIOProcID
                    ),
                    operation: "create Virtual Speakers capture IOProc"
                )
                try CoreAudioSemanticTransportSupport.check(
                    AudioDeviceCreateIOProcID(
                        selectedOutput.deviceID,
                        N60BinauralHeadphoneOutputIOProc,
                        clientData,
                        &outputIOProcID
                    ),
                    operation: "create Virtual Speakers headphone IOProc"
                )
            }
            guard captureIOProcID != nil || driverAttachment != nil else {
                throw BinauralHeadphoneTransportError.ioProcUnavailable(role: "capture")
            }
            guard outputIOProcID != nil else {
                throw BinauralHeadphoneTransportError.ioProcUnavailable(role: "output")
            }
            try startIO()
        } catch {
            stop(fadeOut: false)
            throw error
        }
    }

    deinit { stop(fadeOut: false) }

    /// E36 S8: processing off with the driver path and the Silence switch off. A gain forwards the ring to the DAC
    /// unprocessed at that gain; nil ends it. No effect on the process-tap path (no ring). Control plane.
    func setDriverForwardGain(_ gain: Double?) { driverAttachment?.setForwardGain(gain) }

    /// E38 I6 fix: processing off with the session kept running. Silenced, the bridge ramps every output lane to 0 over
    /// `CoreAudioTransportSession.processingOffFadeMilliseconds` and keeps rendering zeros, so the session's own
    /// `.mutedWhenTapped` tap keeps other apps off the output; false ramps back. Control thread; two atomic stores, the
    /// callback latches them at its next block. Any sample rate and channel count.
    func setOutputSilenced(_ silenced: Bool) {
        guard let bridge, !stopped else { return }
        outputSilenced = silenced
        let frames = max(outputFormat.sampleRate, 1) * CoreAudioTransportSession.processingOffFadeMilliseconds / 1_000
        N60BinauralHeadphoneBridgeSetProcessingOffHold(bridge, silenced, UInt32(min(max(frames.rounded(), 1), Double(UInt32.max))))
    }

    func setOutputGain(_ gain: Float) {
        N60BinauralHeadphoneBridgeSetOutputGain(bridge, gain)
    }

    func setDetailedMeteringDemand(_ enabled: Bool) {
        N60BinauralHeadphoneBridgeSetMeteringDemand(bridge, enabled)
    }

    /// E28 S6b: BS.1770-4 loudness. Input is the semantic program channels after the program gain; Output is the two
    /// ear signals (left and right at weight 1) after the render and master gain.
    private var wideLoudnessWorker: ProductionWideLoudnessWorker?

    private func installLoudnessWorker(_ bridge: UnsafeMutablePointer<N60BinauralHeadphoneBridge>, sampleRate: Double) {
        wideLoudnessWorker = ProductionWideLoudnessWorker(
            capture: bridge.pointee.loudnessCapture, sampleRate: sampleRate,
            inputPositions: LoudnessChannelPosition.positions(for: programLayout.roles),
            outputPositions: LoudnessChannelPosition.stereo,
            roles: programLayout.roles, isBinaural: true)
    }

    func setAnalysisDemand(_ demandMask: UInt32) {
        wideLoudnessWorker?.setDemand(demandMask)
    }

    func productionAnalysisSnapshot() -> ProductionAnalysisSnapshot {
        wideLoudnessWorker?.snapshot() ?? .empty
    }

    func resetSpectrumPeakHold() {
        wideLoudnessWorker?.resetSpectrumPeakHold()
    }

    func bridgeSnapshot() -> N60BinauralHeadphoneBridgeSnapshot? {
        guard let bridge else { return nil }
        return N60BinauralHeadphoneBridgeGetSnapshot(bridge)
    }

    func headTrackingSnapshot() -> N60HeadTrackedBinauralSnapshot? {
        guard let bridge else { return nil }
        return N60BinauralHeadphoneBridgeGetSnapshot(bridge).headTracking
    }

    /// Whether the callback renders binaural, headphone DSP and protection through libn60core.
    var unifiedGraphActive: Bool {
        graphReferenceLock.lock(); defer { graphReferenceLock.unlock() }
        return unifiedGraphHost != nil && bridge != nil
    }

    /// The live graph host for latency readbacks (nil while the legacy pipeline renders).
    var unifiedGraphReadback: UnifiedGraphHost? {
        graphReferenceLock.lock(); defer { graphReferenceLock.unlock() }
        return bridge != nil ? unifiedGraphHost : nil
    }

    /// E6 S9b: moves the running graph to `spec` (posted parameters, or a faded rebuild). The channel counts must
    /// match the running graph; a CPU-budget or core refusal throws and the running graph keeps rendering.
    /// E23 S6b (G96): with `deferred`, a heavy topology change (new responses) is validated here and built off the caller
    /// (`UnifiedGraphHost.applyOffCaller`, result `.building`); `deferred` then gets nil, or the error.
    @discardableResult
    func republishGraph(_ spec: UnifiedGraphSpec, deferred: (@Sendable (Error?) -> Void)? = nil) throws -> UnifiedGraphApplyResult {
        graphReferenceLock.lock()
        let host = bridge != nil ? unifiedGraphHost : nil
        graphReferenceLock.unlock()
        guard let host else { throw LiveNChannelTransportError.configurationChangeRequiresRestart }
        guard spec.inputChannels == host.inputChannels, spec.outputChannels == host.outputChannels,
              abs(spec.sampleRate - outputFormat.sampleRate) < 0.5 else {
            throw LiveNChannelTransportError.unifiedGraphRejected(.laneCountMismatch)
        }
        var spec = spec
        if let audioUnitRack {
            spec = try Self.insertingRackStage(
                into: spec, latencyFrames: audioUnitRack.latencyFrames, laneCount: programLayout.roles.count)
        }
        // The head pose is live state of the BINAURAL stage; a new response set must not snap the image back to 0.
        if let current = host.recordedSpec.stages.first(where: { $0.stageId == N60_LSTAGE_BINAURAL }),
           let index = spec.stages.firstIndex(where: { $0.stageId == N60_LSTAGE_BINAURAL }),
           current.params.count >= 3, spec.stages[index].params.count >= 3 {
            for offset in 0..<3 { spec.stages[index].params[offset] = current.params[offset] }
        }
        do {
            let result: UnifiedGraphApplyResult
            if let deferred {
                result = try host.applyOffCaller(
                    spec, linearFade: linearFadeForEQRepublish, onlyAtEqualDelay: linearFadeOnlyAtEqualDelay) { outcome in
                    if case .failure(let error) = outcome {
                        deferred(LiveNChannelTransportError.graphRepublishRefused(String(describing: error)))
                    } else {
                        deferred(nil)
                    }
                }
            } else {
                result = try host.apply(spec, linearFade: linearFadeForEQRepublish, onlyAtEqualDelay: linearFadeOnlyAtEqualDelay)
            }
            // The rack stays bound across posts and rebuilds of the same graph; bind again only if the graph changed.
            // UnifiedGraphHost builds its graph once, so today this branch does not run; keep it only while that holds.
            if audioUnitRack != nil, let raw = host.rawGraph, rackBoundGraph != raw {
                guard let bridge, N60BinauralHeadphoneBridgeBindRackToGraph(bridge, raw) else {
                    throw LiveNChannelTransportError.unifiedGraphRejected(.attachFailed)
                }
                rackBoundGraph = raw
            }
            return result
        } catch let error as LiveNChannelTransportError {
            throw error
        } catch {
            throw LiveNChannelTransportError.graphRepublishRefused(String(describing: error))
        }
    }

    /// E23 K1c: `spec` with the Audio Unit rack's EXTERNAL stage over lanes 0..<laneCount. Refuses by name when the spec
    /// already uses the graph's one EXTERNAL slot, and fails when the rack's latency is more than the stage can declare.
    static func insertingRackStage(
        into spec: UnifiedGraphSpec, latencyFrames: Int, laneCount: Int
    ) throws -> UnifiedGraphSpec {
        guard !spec.stages.contains(where: { $0.kind == N60_STAGE_EXTERNAL.rawValue }) else {
            throw LiveNChannelTransportError.unifiedGraphRejected(.externalStageInUse)
        }
        guard latencyFrames >= 0, latencyFrames <= Int(N60_GRAPH_MAX_DELAY_FRAMES) else {
            throw CoreAudioTransportError.audioUnitRackConfigurationFailed
        }
        return spec.insertingExternalRackStage(latencyFrames: UInt32(latencyFrames), laneCount: laneCount)
    }

    /// E6 S9c: records the graph-before-program-DSP that the last accepted republish was built from, so the next live
    /// edit re-lays the program DSP onto the current headphone profile and response set.
    func commitUnifiedGraphBaseSpec(_ base: UnifiedGraphSpec) {
        unifiedGraphBaseSpec = base
    }

    /// Builds the graph for a session and attaches it to `bridge`, or says why it cannot.
    static func makeUnifiedGraph(
        spec: UnifiedGraphSpec,
        bridge: UnsafeMutablePointer<N60BinauralHeadphoneBridge>,
        sampleRate: Double,
        laneCount: Int,
        outputBufferFrames: UInt32
    ) -> Result<UnifiedGraphHost, UnifiedGraphFallbackReason> {
        guard abs(spec.sampleRate - sampleRate) < 0.5 else { return .failure(.sampleRateMismatch) }
        guard Int(spec.inputChannels) == laneCount else { return .failure(.laneCountMismatch) }
        guard outputBufferFrames <= spec.maxBlockFrames else { return .failure(.blockSizeTooLarge) }
        guard let host = try? UnifiedGraphHost(spec: spec), let raw = host.rawGraph else {
            return .failure(.graphBuildFailed)
        }
        // E23 K1c: the rack's adapter is registered before the graph is attached (IO is stopped), so the first block
        // already finds its callback.
        let hasRack = bridge.pointee.graphRack != nil
        if hasRack, !N60BinauralHeadphoneBridgeBindRackToGraph(bridge, raw) {
            host.release()
            return .failure(.attachFailed)
        }
        guard N60BinauralHeadphoneBridgeAttachGraph(
            bridge, raw, spec.inputChannels, spec.maxBlockFrames
        ) else {
            // Clear the callback before the graph is retired, so the bridge never unbinds a freed graph.
            N60GraphAudioUnitRackUnbind(bridge.pointee.graphRack)
            host.release()
            return .failure(.attachFailed)
        }
        return .success(host)
    }

    /// Head tracking with the graph: the pose goes to the BINAURAL stage's live parameters; the
    /// stage glides between its precomputed yaw cells, so there is no generation to prepare.
    @discardableResult
    func postHeadPose(_ pose: N60HeadPose) -> Bool {
        graphReferenceLock.lock()
        let host = bridge != nil ? unifiedGraphHost : nil
        graphReferenceLock.unlock()
        guard let host else { return false }
        do {
            try host.setBinauralPose(
                yaw: Float(pose.yawDegrees), pitch: Float(pose.pitchDegrees), roll: Float(pose.rollDegrees))
            return true
        } catch {
            graphReferenceLock.lock()
            headPosePostFailures += 1
            graphReferenceLock.unlock()
            return false
        }
    }

    func prepareHeadTrackedGeneration(
        preparedProfile: PreparedBinauralProfile,
        pose: N60HeadPose,
        warmupFrames: UInt32,
        crossfadeFrames: UInt32
    ) throws -> Bool {
        graphReferenceLock.lock()
        let bridge = bridge
        graphReferenceLock.unlock()
        guard let bridge else {
            throw BinauralHeadphoneTransportError.bridgeAllocationFailed
        }
        guard N60BinauralHeadphoneBridgeCanPrepareTrackedGeneration(bridge) else {
            return false
        }
        let accepted = preparedProfile.leftIRs.withUnsafeBufferPointer { left in
            preparedProfile.rightIRs.withUnsafeBufferPointer { right in
                N60BinauralHeadphoneBridgePrepareTrackedGeneration(
                    bridge,
                    preparedProfile.descriptor,
                    left.baseAddress!,
                    right.baseAddress!,
                    pose,
                    warmupFrames,
                    crossfadeFrames
                )
            }
        }
        guard accepted else {
            throw BinauralHeadphoneTransportError.headTrackingGenerationFailed
        }
        return true
    }

    func counters() -> AudioTransportCounters {
        guard let bridge else { return AudioTransportCounters() }
        let snapshot = N60BinauralHeadphoneBridgeGetSnapshot(bridge)
        return AudioTransportCounters(
            captureCallbacks: snapshot.captureCallbacks,
            outputCallbacks: snapshot.outputCallbacks,
            capturedFrames: snapshot.transport.capturedFrames,
            deliveredFrames: snapshot.renderedFrames,
            underrunFrames: snapshot.transport.underrunFrames,
            overrunFrames: snapshot.transport.overrunFrames,
            unsupportedBufferLayouts: snapshot.transport.unsupportedBufferLayouts
                + snapshot.outputWriteFailures + snapshot.renderFailures,
            gatedOutputCallbacks: snapshot.gatedOutputCallbacks,
            gatedOutputFrames: snapshot.gatedOutputFrames,
            bufferedFrames: snapshot.transport.bufferedFrames
        )
    }

    /// E6 S9c2: ramps the output to silence in the callback (sample domain) and waits, bounded, for the ramp to end,
    /// so a session-kind change, sleep or quit never steps to zero. Control plane only; waits at most 100 ms.
    private func rampOutputToSilence() {
        guard let bridge, isOutputStarted, N60BinauralHeadphoneBridgeGetSnapshot(bridge).outputGateOpen else { return }
        let frames = UInt32(min(max((max(outputFormat.sampleRate, 1) * 0.020).rounded(), 1), Double(UInt32.max)))
        N60BinauralHeadphoneBridgeRequestShutdownFade(bridge, frames)
        var waited: UInt32 = 0
        while waited < 100_000, !N60BinauralHeadphoneBridgeShutdownFadeComplete(bridge) {
            usleep(250)
            waited &+= 250
        }
    }

    /// `whenSilent` (E39 S6f, G61) runs after the fade and before the IO stops and the tap goes.
    func stop(fadeOut: Bool, whenSilent: (() -> Void)? = nil) {
        guard !stopped else { return }
        stopped = true
        if fadeOut {
            rampOutputToSilence()
        }
        if fadeOut, let bridge {
            N60BinauralHeadphoneBridgeSetOutputGain(bridge, 0)
        }
        whenSilent?()
        if isOutputStarted, let outputIOProcID {
            AudioDeviceStop(selectedOutput.deviceID, outputIOProcID)
            isOutputStarted = false
        }
        if isCaptureStarted, let captureIOProcID,
           aggregateDeviceID != AudioDeviceID(kAudioObjectUnknown) {
            AudioDeviceStop(aggregateDeviceID, captureIOProcID)
            isCaptureStarted = false
        }
        // E20 S6: no callback renders now; the render workers leave the device workgroup and exit.
        graphReferenceLock.lock()
        let renderHost = unifiedGraphHost
        graphReferenceLock.unlock()
        renderHost?.endParallelRender()
        if let outputIOProcID {
            AudioDeviceDestroyIOProcID(selectedOutput.deviceID, outputIOProcID)
            self.outputIOProcID = nil
        }
        if let captureIOProcID, aggregateDeviceID != AudioDeviceID(kAudioObjectUnknown) {
            AudioDeviceDestroyIOProcID(aggregateDeviceID, captureIOProcID)
            self.captureIOProcID = nil
        }
        driverAttachment?.close()
        driverAttachment = nil
        captureSource.close()
        wideLoudnessWorker?.stop()
        wideLoudnessWorker = nil
        if let bridge {
            N60BinauralHeadphoneBridgeDestroy(bridge)
            self.bridge = nil
        }
        // The bridge (and so the callback) is gone; only now may the graph be retired.
        graphReferenceLock.lock()
        let retiring = unifiedGraphHost
        unifiedGraphHost = nil
        graphReferenceLock.unlock()
        retiring?.release()
        audioUnitRack = nil
        rackBoundGraph = nil
    }

    /// Tests: a session over a bridge and graph built by `makeUnifiedGraph`, with no tap, aggregate or IO procs, so the engine's
    /// own live-edit path can be driven. The session owns both; call `stop(fadeOut: false)` in teardown.
    init(
        testingSelectedOutput selectedOutput: AudioOutputDevice, programLayout: OutputProgramLayout,
        bridge: UnsafeMutablePointer<N60BinauralHeadphoneBridge>, graph: UnifiedGraphHost, baseSpec: UnifiedGraphSpec
    ) {
        self.selectedOutput = selectedOutput
        self.programSource = selectedOutput
        self.programLayout = programLayout
        self.bridge = bridge
        unifiedGraphHost = graph
        unifiedGraphBaseSpec = baseSpec
        outputFormat = AudioStreamFormatDescription(AudioStreamBasicDescription(
            mSampleRate: baseSpec.sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 8, mFramesPerPacket: 1,
            mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0))
        tapFormat = outputFormat
    }

    private func startIO() throws {
        let captureIOProcID = self.captureIOProcID
        guard !stopped,
              let outputIOProcID,
              driverAttachment != nil
                || (captureIOProcID != nil && aggregateDeviceID != AudioDeviceID(kAudioObjectUnknown)) else {
            throw BinauralHeadphoneTransportError.ioProcUnavailable(role: "startup")
        }
        // E20 S6: the render workers join the output device's IO workgroup before its first callback.
        unifiedGraphHost?.beginParallelRender(workgroup: AudioWorkgroupWorkerPool.deviceWorkgroup(selectedOutput.deviceID))
        do {
            try CoreAudioSemanticTransportSupport.check(
                AudioDeviceStart(selectedOutput.deviceID, outputIOProcID),
                operation: "start Virtual Speakers headphone output"
            )
        } catch {
            unifiedGraphHost?.endParallelRender()
            throw error
        }
        isOutputStarted = true
        do {
            if let captureIOProcID {
                try CoreAudioSemanticTransportSupport.check(
                    AudioDeviceStart(aggregateDeviceID, captureIOProcID),
                    operation: "start Virtual Speakers program capture"
                )
            }
            // Driver path: the ring is read inside the output callback.
            isCaptureStarted = true
        } catch {
            AudioDeviceStop(selectedOutput.deviceID, outputIOProcID)
            isOutputStarted = false
            unifiedGraphHost?.endParallelRender()
            throw error
        }
    }
}
