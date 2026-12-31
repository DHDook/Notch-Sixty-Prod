import AudioToolbox
import CoreAudio
import Darwin
import Foundation

enum LiveNChannelTransportError: Error, Equatable, LocalizedError {
    case incompatibleProgramChannelCount(tap: UInt32, profile: UInt32)
    case inputChannelLayoutUnavailable(channelCount: UInt32)
    case inputChannelLayoutMismatch
    case realtimeBridgeAllocationFailed
    case renderGraphInvalid
    case ioProcUnavailable(role: String)
    case outputBufferExceedsBridgeCapacity(bufferFrames: UInt32, capacityFrames: UInt32)
    case captureBufferSizeMismatch(capture: UInt32, output: UInt32)
    case aggregateDeviceNotReady
    case unsupportedActiveDSP(String)
    case globalBypassUnsupported
    case speakerOptimizerFIRConfigurationFailed
    case configurationChangeRequiresRestart
    /// E6 S9a: stereo-class DSP is active and the unified graph cannot reproduce the setup, so it never starts on a
    /// path that would drop that DSP.
    case unifiedGraphRejected(UnifiedGraphFallbackReason)
    /// E6 S9b: a live edit was refused by the running graph (for example the CPU budget for the fade); the
    /// running graph and the engine state are unchanged.
    case graphRepublishRefused(String)
    /// E8 S4: the routing matrix cannot run on this session, with the reason (legacy kernel, flag off, a sub source
    /// with bass management off, a routing the compiler rejects).
    case routingRefused(String)

    var errorDescription: String? {
        switch self {
        case .routingRefused(let reason):
            return "The routing matrix cannot start: \(reason)"
        case .incompatibleProgramChannelCount(let tap, let profile):
            return "The captured program has \(tap) channels, but the enabled Output Device Profile expects \(profile)."
        case .inputChannelLayoutUnavailable(let channelCount):
            return "Core Audio did not expose a resolvable semantic channel layout for the \(channelCount)-channel captured program. Multichannel order is never guessed."
        case .inputChannelLayoutMismatch:
            return "The captured Core Audio channel roles do not match the enabled Output Device Profile."
        case .realtimeBridgeAllocationFailed:
            return "Unable to allocate the preallocated live N-channel bridge."
        case .renderGraphInvalid:
            return "Unable to compile the live N-channel render graph."
        case .ioProcUnavailable(let role):
            return "Core Audio created the N-channel \(role) IOProc without returning a usable callback identifier."
        case .outputBufferExceedsBridgeCapacity(let bufferFrames, let capacityFrames):
            return "N-channel startup requires \(bufferFrames) buffered frames but bridge capacity is \(capacityFrames)."
        case .captureBufferSizeMismatch(let capture, let output):
            return "N-channel tap callback quantum is \(capture) frames; expected \(output) to match the physical output."
        case .aggregateDeviceNotReady:
            return "Core Audio created the private N-channel aggregate device but it did not become ready for IO."
        case .unsupportedActiveDSP(let feature):
            return "Live N-channel activation currently requires \(feature) to be bypassed or disabled. Stop processing and use the supported semantic transport subset."
        case .globalBypassUnsupported:
            return "Global DSP Bypass is not yet available for multichannel or Virtual Speakers playback. Turn Bypass off before starting processing."
        case .speakerOptimizerFIRConfigurationFailed:
            return "The persisted Speaker Optimizer FIR could not be bound to the live semantic program graph with its required latency/headroom contract."
        case .configurationChangeRequiresRestart:
            return "Stop N-channel processing before changing DSP or Output Device Profile configuration."
        case .graphRepublishRefused(let detail):
            return "The running graph refused the change and keeps rendering as before (\(detail))."
        case .unifiedGraphRejected(let reason):
            return "The DSP engine refused this setting: \(reason.displayText)."
        }
    }
}

/// Control-plane compiler for PR61's immutable live render graph. The first
/// production activation intentionally supports only processing that already has
/// a semantic N-channel implementation: global gain, PR54 lanes, and PR55 bass
/// management. Stereo-only stages fail closed in AudioIOEngine before this graph
/// is created rather than being silently omitted.
enum LiveNChannelRenderGraphCompiler {
    /// Playback-side LFE in-band gain (ITU-R BS.775 / Dolby / DTS convention):
    /// the LFE channel is carried 10 dB below the main channels and must be
    /// restored on playback.
    static let lfeInBandGainDB = 10.0
    /// Band limit applied to the native LFE program channel when bass
    /// management owns the subwoofer feed.
    static let lfeLowPassHz = 120.0

    /// Test-only by name: returns the graph (about 73 KB) by value, so the caller's frame holds a copy. Production
    /// calls `makeGraphStorage` (E23 G115).
    static func makeGraph(
        routePlan: LiveNChannelOutputRoutePlan,
        sampleRate: Double,
        gainConfiguration: DSPGainConfiguration,
        bassManagementConfiguration: BassManagementConfiguration
    ) throws -> N60LiveNChannelRenderGraph {
        try makeGraphStorage(
            routePlan: routePlan, sampleRate: sampleRate, gainConfiguration: gainConfiguration,
            bassManagementConfiguration: bassManagementConfiguration).value
    }

    /// The render graph in one heap block (E23 G115): the engine, the transport session init and the bridge create
    /// pass it by pointer, so no control-thread frame holds a 73 KB copy.
    static func makeGraphStorage(
        routePlan: LiveNChannelOutputRoutePlan,
        sampleRate: Double,
        gainConfiguration: DSPGainConfiguration,
        bassManagementConfiguration: BassManagementConfiguration
    ) throws -> HeapCStruct<N60LiveNChannelRenderGraph> {
        // E8 S4: a routed plan renders through the graph only; there is no other renderer. Its bass management
        // is the graph's, so the snapshot is never built for it.
        var bassManagementConfiguration = bassManagementConfiguration
        if routePlan.isRouted { bassManagementConfiguration.enabled = false }
        // E8 A3: 5 to 8 subs are graph-only. The fixed-map bass-management snapshot holds at most 4, so it is not built.
        if Int(routePlan.subwooferCount) > SubwooferLimit.fixedMapSlots { bassManagementConfiguration.enabled = false }
        let layout = routePlan.programLayout.realtimeLayout
        // E23 G114: the graph (about 73 KB) and its lane and bass snapshots are built in one heap block, in place.
        let box = HeapCStruct<N60LiveNChannelRenderGraph>()
        N60ProgramLaneGraphSnapshotInitUnity(&box.value.laneGraph, sampleRate, layout)

        let optimizerFIRHeadroomDB =
            routePlan.speakerOptimizerFIR?.requiredHeadroomDB ?? 0
        guard optimizerFIRHeadroomDB.isFinite,
              (0...SpeakerOptimizerFIRDeploymentConfiguration
                    .maximumHeadroomDB)
                .contains(optimizerFIRHeadroomDB) else {
            throw LiveNChannelTransportError.renderGraphInvalid
        }
        let combinedGainDB = gainConfiguration.inputPreampDB
            + gainConfiguration.headroomAttenuationDB
            + gainConfiguration.outputGainDB
            - optimizerFIRHeadroomDB
        let combinedGain = DSPGainConfiguration.linearGain(forDB: combinedGainDB)
        guard combinedGain.isFinite, combinedGain >= 0, combinedGain <= 16 else {
            throw LiveNChannelTransportError.renderGraphInvalid
        }
        let programRoles = routePlan.programLayout.roles
        for channel in 0..<layout.channelCount {
            let role = programRoles[Int(channel)]
            let calibration = routePlan.speakerCalibrations[role]
            // With bass management enabled, the LFE in-band gain is applied by
            // the LFE→sub matrix; without it, the LFE lane carries the gain to
            // its directly mapped output. Never both.
            let lfeInBandGainDB = role == .lowFrequencyEffects
                && !bassManagementConfiguration.enabled
                ? Self.lfeInBandGainDB
                : 0
            let calibratedGain = combinedGain * DSPGainConfiguration.linearGain(
                forDB: (calibration?.trimDB ?? 0) + lfeInBandGainDB
            )
            guard N60ProgramLaneGraphSetGain(&box.value.laneGraph, channel, calibratedGain),
                  N60ProgramLaneGraphSetPolarityInverted(
                    &box.value.laneGraph,
                    channel,
                    calibration?.polarityInverted ?? false
                  ),
                  N60ProgramLaneGraphSetDelayMs(
                    &box.value.laneGraph,
                    channel,
                    calibration?.delayMilliseconds ?? 0
                  ) else {
                throw LiveNChannelTransportError.renderGraphInvalid
            }
            if let calibration {
                for (bandIndex, band) in calibration.eqBands.enumerated() {
                    guard N60ProgramLaneGraphSetEQBand(
                        &box.value.laneGraph,
                        channel,
                        UInt32(bandIndex),
                        N60BiquadFilterTypePeaking,
                        band.frequencyHz,
                        band.gainDB,
                        band.q,
                        true
                    ) else {
                        throw LiveNChannelTransportError.renderGraphInvalid
                    }
                }
            }
            let calibrationBandCount = calibration?.eqBands.count ?? 0
            if let optimizerBands = routePlan.speakerOptimizerPEQ[role] {
                guard calibrationBandCount + optimizerBands.count
                        <= Int(N60_PROGRAM_LANE_MAX_EQ_SECTIONS) else {
                    throw LiveNChannelTransportError.renderGraphInvalid
                }
                for (offset, band) in optimizerBands.enumerated() {
                    try band.validate(sampleRate: sampleRate)
                    guard N60ProgramLaneGraphSetEQBand(
                        &box.value.laneGraph,
                        channel,
                        UInt32(calibrationBandCount + offset),
                        N60BiquadFilterTypePeaking,
                        band.frequencyHz,
                        band.gainDB,
                        band.q,
                        true
                    ) else {
                        throw LiveNChannelTransportError.renderGraphInvalid
                    }
                }
            }
        }
        guard N60ProgramLaneGraphFinalize(&box.value.laneGraph) else {
            throw LiveNChannelTransportError.renderGraphInvalid
        }

        let outputMap = try routePlan.makeRealtimeOutputMap()
        if bassManagementConfiguration.enabled {
            N60MultichannelBassManagementSnapshotInit(
                &box.value.bassManagement,
                sampleRate,
                layout,
                routePlan.subwooferCount
            )
            let routeGain = 1.0 / Float(max(routePlan.subwooferCount, 1))
            guard N60MultichannelBassManagementSetLFEGain(
                    &box.value.bassManagement,
                    DSPGainConfiguration.linearGain(forDB: Self.lfeInBandGainDB)
                  ),
                  N60MultichannelBassManagementSetLFELowPass(
                    &box.value.bassManagement,
                    Self.lfeLowPassHz,
                    bassManagementConfiguration.topology.cType,
                    true
                  ) else {
                throw LiveNChannelTransportError.renderGraphInvalid
            }
            for channel in 0..<layout.channelCount {
                if programRoles[Int(channel)] == .lowFrequencyEffects {
                    continue
                }
                guard N60MultichannelBassManagementSetSourceCrossover(
                    &box.value.bassManagement,
                    channel,
                    bassManagementConfiguration.frequencyHz,
                    bassManagementConfiguration.topology.cType,
                    true
                ) else {
                    throw LiveNChannelTransportError.renderGraphInvalid
                }
                for sub in 0..<routePlan.subwooferCount {
                    guard N60MultichannelBassManagementSetRedirectedBassRoute(
                        &box.value.bassManagement,
                        channel,
                        sub,
                        routeGain
                    ) else {
                        throw LiveNChannelTransportError.renderGraphInvalid
                    }
                }
            }
            for sub in 0..<routePlan.subwooferCount {
                let calibration = routePlan.subwooferCalibrations[Int(sub)]
                let calibratedGainDB = bassManagementConfiguration.subGainDB
                    + (calibration?.gainDB ?? 0)
                let calibratedPolarity = bassManagementConfiguration.subPolarityInverted
                    != (calibration?.polarityInverted ?? false)
                guard N60MultichannelBassManagementSetLFERoute(&box.value.bassManagement, sub, routeGain),
                      N60SubwooferOutputSetGain(
                        &box.value.bassManagement,
                        sub,
                        DSPGainConfiguration.linearGain(forDB: calibratedGainDB)
                      ),
                      N60SubwooferOutputSetPolarityInverted(
                        &box.value.bassManagement,
                        sub,
                        calibratedPolarity
                      ),
                      N60SubwooferOutputSetDelayMs(
                        &box.value.bassManagement,
                        sub,
                        calibration?.delayMilliseconds ?? 0
                      ) else {
                    throw LiveNChannelTransportError.renderGraphInvalid
                }
                if let calibration {
                    for (bandIndex, band) in calibration.eqBands.enumerated() {
                        guard N60SubwooferOutputSetUserEQBand(
                            &box.value.bassManagement,
                            sub,
                            UInt32(bandIndex),
                            N60BiquadFilterTypePeaking,
                            band.frequencyHz,
                            band.gainDB,
                            band.q,
                            true
                        ) else {
                            throw LiveNChannelTransportError.renderGraphInvalid
                        }
                    }
                }
            }
            guard N60MultichannelBassManagementSnapshotIsValid(&box.value.bassManagement) else {
                throw LiveNChannelTransportError.renderGraphInvalid
            }
        }

        let finished = withUnsafePointer(to: outputMap) { map in
            N60LiveNChannelRenderGraphFinishInPlace(
                box.pointer, sampleRate, layout, bassManagementConfiguration.enabled, map)
        }
        guard finished else {
            throw LiveNChannelTransportError.renderGraphInvalid
        }
        return box
    }
}

/// Opt-in PR63 Core Audio owner for PR61's semantic live bridge. It deliberately
/// lives beside, rather than inside, CoreAudioTransportSession so the mature
/// stereo session remains untouched and is still the fallback/default path.
final class CoreAudioNChannelTransportSession {
    static let bridgeCapacityFrames: UInt32 = RateCapacity.fixedRingFrames
    /// Largest Core Audio buffer the graph path renders in one block.
    static let graphMaxBlockFrames: UInt32 = RateCapacity.largestDeviceBufferFrames

    let selectedOutput: AudioOutputDevice
    /// Main actor only once the session runs; the render path reads the graph and output map built from it, never this value.
    /// E38 S51: a live trim edit replaces it, so every later graph build starts from the trims that play.
    private(set) var routePlan: LiveNChannelOutputRoutePlan
    private(set) var tapFormat = AudioStreamFormatDescription(AudioStreamBasicDescription())
    private(set) var outputFormat = AudioStreamFormatDescription(AudioStreamBasicDescription())
    private(set) var startupGateTargetFrames: UInt32 = 0
    /// E31 S7 part 2 (G21): see `TransportCaptureBuffering.rateConverting`.
    private(set) var startupGateRateConverting = false
    private(set) var startupGateActivationFrames: UInt32 = 0

    var startupGateOpened: Bool {
        guard let bridge else { return false }
        return N60LiveNChannelBridgeGetSnapshot(bridge).outputGateOpen
    }

    /// E31 S3 (G12): the capture side of this session, for the lip-sync total. Main actor only: the properties it reads
    /// are written by build, start and stop, which the engine runs on the main actor.
    var captureBuffering: TransportCaptureBuffering {
        TransportCaptureBuffering(
            aggregateDeviceID: driverAttachment == nil ? aggregateDeviceID : nil, ringPrimeFrames: driverAttachment?.primeFrames,
            bridgeTargetFrames: startupGateTargetFrames,
            inputRate: driverAttachment == nil ? tapFormat.sampleRate : outputFormat.sampleRate,
            rateConverting: startupGateRateConverting)
    }

    private var bridge: UnsafeMutablePointer<N60LiveNChannelBridge>?
    /// E38 I6 fix: true while processing is off and the session renders silence (`setOutputSilenced`).
    private(set) var outputSilenced = false
    /// E6 S8b2b: the libn60core graph rendering this session (the only renderer, so a setup the
    /// core refuses fails the start). Created before IO starts and released only after
    /// the bridge is destroyed (see `stop`), so the callback never sees it freed.
    /// E27 S3b: set by the engine while it republishes an EQ change (bypass, A/B, audition), so the
    /// rebuild crossfade uses the linear law. Every other republish keeps the equal-power law.
    var linearFadeForEQRepublish = false
    private var unifiedGraphHost: UnifiedGraphHost?
    private var audioUnitRack: AudioUnitLiveRackSwitchboard?
    private let captureSource = ProcessTapCaptureSource()
    /// E36 S3b: set when the driver path is chosen; then there is no tap, no aggregate and no capture IOProc.
    private var driverAttachment: DriverCaptureAttachment?
    private var tapID: AudioObjectID { captureSource.tapID }
    private var aggregateDeviceID: AudioDeviceID { captureSource.aggregateDeviceID }
    private var captureIOProcID: AudioDeviceIOProcID?
    private var outputIOProcID: AudioDeviceIOProcID?
    private var outputDeviceID = AudioDeviceID(kAudioObjectUnknown)
    /// E23 S7c (G80): the device the output IOProc runs on (the aggregate on an aggregate-output route).
    var ioProcDeviceID: AudioDeviceID { outputDeviceID }
    /// E37 S2: set when `e37.clock-sync` runs the graph on the master device alone and feeds the other devices through
    /// their own IOProcs. nil on every other route (the aggregate path is unchanged).
    private var satelliteTee: UnsafeMutablePointer<N60SatelliteTee>?
    private var satelliteController: SatelliteOutputController?
    /// E37 S4a: the engine re-checks the offset compensation when satellites come up or go. The controller is created
    /// and started inside `init`, before the engine can set this, so a later assignment is forwarded to it (S6: the first
    /// report was lost before; the controller calls it asynchronously on the main queue, after the assignment).
    var onSatellitesChanged: (() -> Void)? {
        didSet { satelliteController?.onSatellitesChanged = onSatellitesChanged }
    }
    private var isCaptureStarted = false
    private var isOutputStarted = false
    private var stopped = false
    /// E26 S7b2: the host-fed Quiet Zone's actuators and the last configuration published for this graph, under
    /// `ancLock`. nil unless the graph carries the ANC lane feed. `republishGraph` re-applies the actuators, so
    /// engine edits that rebuild the configuration keep the appended lanes, the authorisation and the user volume.
    private let ancLock = NSLock()
    private let ancPublishLock = NSLock()
    /// Graph-guard trips already acted on by `pollQuietZoneGuards` (under `ancLock`).
    private var ancSeenGuardTrips: UInt64 = 0
    private var hostedAnc: UnifiedGraphAncActuators?
    private var hostedConfiguration: UnifiedGraphConfiguration?
    /// E19 S6: the staged MIMO treatment stage the graph carries and the last configuration published (both under
    /// `ancLock`). `republishGraph` re-applies the stage, so engine edits that rebuild the configuration keep it and its
    /// live arm words; only `applyMIMOStage` changes them.
    private var mimoStage: UnifiedGraphMIMOStage?
    private var mimoReadbackHold: n60_mimo_readback?
    private var lastGraphConfiguration: UnifiedGraphConfiguration?
    /// E14 S4 (G7): the output buffer the graph renders at (fixed while the session runs) and why the UPMIX stage stepped
    /// aside at it (nil: it did not, or the configuration had none). Written in `init` before the session is shared, then
    /// only under `ancLock`; read under it.
    private var graphBufferFrames: UInt32 = 0
    private var upmixBufferRefusal: String?
    private var ancManualTrips: UInt64 = 0
    /// A revoke disarmed the feed but its graph publish failed, so the record still says authorised (under `ancLock`).
    /// The next authorisation must then arm the feed itself instead of returning early (G27).
    private var ancFeedNeedsArm = false
    /// Serialises whole `setQuietZoneInjectAuthorised` calls (G31), so interleaved authorise and revoke calls cannot
    /// leave the feed and the graph record disagreeing. Lock order: `ancAuthoriseLock`, `ancPublishLock`, `ancLock`.
    private let ancAuthoriseLock = NSLock()
#if DEBUG
    /// Test seam (G27): the next `republishGraph` throws this once. Compiled out of release builds (G32).
    var testingRepublishFailure: LiveNChannelTransportError? {
        didSet { if testingRepublishFailure == nil { testingRepublishFailureCount = 1 } }
    }
    /// How many `republishGraph` calls in a row throw `testingRepublishFailure` (E38 S3, G7: a retry that fails too).
    var testingRepublishFailureCount = 1
#endif

    init(
        selectedOutput: AudioOutputDevice,
        routePlan: LiveNChannelOutputRoutePlan,
        renderGraph graphBox: HeapCStruct<N60LiveNChannelRenderGraph>,
        outputGain: Float,
        audioUnitRack: AudioUnitLiveRackSwitchboard? = nil,
        unifiedGraphConfiguration: UnifiedGraphConfiguration,
        ancFeedSplitter: N60SpeakerBusSplitterSnapshot? = nil,
        satelliteDriver: SatelliteDeviceDriving? = nil,
        satelliteFlagEnabled: Bool? = nil,
        outputSilenced: Bool = false
    ) throws {
        self.selectedOutput = selectedOutput
        self.routePlan = routePlan
        self.audioUnitRack = audioUnitRack

        let driverRequest = DriverCaptureSelection.shared.current
        // E37 S2: the satellite path serves a multi-device route when the flag is on (the flag is read here, in Swift).
        let satelliteDriver = satelliteDriver ?? CoreAudioSatelliteDriver()
        let satelliteFlag = satelliteFlagEnabled ?? FeatureFlags.isEnabledProcessWide(.clockSync)
        // One device list for the refusal, the layout and the driver's rates, so they cannot disagree.
        let satelliteDevices = routePlan.usesMultiplePhysicalDevices ? satelliteDriver.outputDevices() : []
        let satelliteLayout = SatelliteOutputController.isEligible(
            routePlan: routePlan, selectedOutputUID: selectedOutput.uid, flagEnabled: satelliteFlag)
            ? SatelliteOutputController.layout(routePlan: routePlan, devices: satelliteDevices) : nil
        let usesAggregateOutput = routePlan.usesMultiplePhysicalDevices && satelliteLayout == nil
        do {
            if driverRequest != nil {
                try Self.requireDriverServes(
                    routePlan: routePlan, selectedOutput: selectedOutput, flagEnabled: satelliteFlag, devices: satelliteDevices)
            }
            let processObject = try Self.currentProcessObjectID()
            let description = ProcessTapSpec(
                excludedProcess: processObject,
                deviceUID: selectedOutput.uid,
                name: "Notch Sixty Semantic Program",
                keepsAllChannels: true
            ).makeDescription()

            // The driver layout the ring carries for this program; nil on the tap path.
            let driverLayout: VirtualDeviceLayout?
            if driverRequest != nil {
                guard let layout = VirtualDeviceLayout.layout(carrying: graphBox.value.programLayout) else {
                    throw DriverCaptureError.unsupportedChannelCount(Int(graphBox.value.programLayout.channelCount))
                }
                driverLayout = layout
            } else {
                driverLayout = nil
            }
            let tapASBD: AudioStreamBasicDescription
            if driverLayout == nil {
                try Self.check(
                    captureSource.createTap(description),
                    operation: "create semantic process tap"
                )
                tapASBD = try Self.readStreamFormat(
                    objectID: tapID,
                    selector: kAudioTapPropertyFormat,
                    scope: kAudioObjectPropertyScopeGlobal,
                    operation: "read semantic tap format"
                )
            } else {
                tapASBD = AudioStreamBasicDescription()
            }
            let outputASBD = try Self.readStreamFormat(
                objectID: selectedOutput.deviceID,
                selector: kAudioDevicePropertyStreamFormat,
                scope: kAudioDevicePropertyScopeOutput,
                operation: "read N-channel output stream format"
            )
            outputFormat = AudioStreamFormatDescription(outputASBD)
            tapFormat = driverLayout?.streamFormat(sampleRate: outputFormat.sampleRate) ?? AudioStreamFormatDescription(tapASBD)

            guard tapFormat.isSupportedFloat32TransportFormat else {
                throw CoreAudioTransportError.unsupportedFormat(role: "semantic tap", format: tapFormat)
            }
            guard outputFormat.isSupportedFloat32TransportFormat else {
                throw CoreAudioTransportError.unsupportedFormat(role: "N-channel output reference", format: outputFormat)
            }
            let expectedChannels = graphBox.value.programLayout.channelCount
            guard tapFormat.channelCount == expectedChannels else {
                throw LiveNChannelTransportError.incompatibleProgramChannelCount(
                    tap: tapFormat.channelCount,
                    profile: expectedChannels
                )
            }
            try RateCapacity.requireSupportedTapRate(tapFormat.sampleRate)
            let adaptiveSampleRateRequired = abs(tapFormat.sampleRate - outputFormat.sampleRate) >= 0.5
            if adaptiveSampleRateRequired, usesAggregateOutput {
                // The existing semantic multi-device output uses one HAL
                // Aggregate Device as its output clock domain. PR71 activates
                // adaptive SRC for the independent tap -> physical-output path;
                // multi-device aggregate-clock mismatch remains fail-closed.
                throw CoreAudioTransportError.sampleRateMismatch(
                    tap: tapFormat.sampleRate,
                    output: outputFormat.sampleRate
                )
            }

            let descriptions = try driverLayout?.channelDescriptions ?? Self.resolveInputChannelDescriptions(
                deviceID: selectedOutput.deviceID,
                channelCount: tapFormat.channelCount
            )
            var inputMap = N60ProgramInputMap()
            let mapped = descriptions.withUnsafeBufferPointer { buffer in
                N60ProgramInputMapCompile(
                    buffer.baseAddress!,
                    UInt32(buffer.count),
                    graphBox.value.programLayout,
                    &inputMap
                )
            }
            guard mapped else {
                throw LiveNChannelTransportError.inputChannelLayoutMismatch
            }

            let outputBufferFrames = try Self.readUInt32Property(
                objectID: selectedOutput.deviceID,
                selector: kAudioDevicePropertyBufferFrameSize,
                scope: kAudioObjectPropertyScopeGlobal,
                operation: "read N-channel physical output buffer size"
            )
            let gatePolicy = AudioStartupGatePolicy(
                outputBufferFrames: outputBufferFrames,
                sampleRate: outputFormat.sampleRate
            )
            var gateMinimumFrames = gatePolicy.activationBufferedFrames
            var adaptiveTargetInputFrames: UInt32?
            let clockSyncEnabled = FeatureFlags.isEnabledProcessWide(.clockSync)
            if adaptiveSampleRateRequired {
                let ratio = tapFormat.sampleRate / outputFormat.sampleRate
                let inputFramesPerOutputBuffer = UInt32(
                    min(
                        ceil(Double(outputBufferFrames) * ratio),
                        Double(UInt32.max)
                    )
                )
                let lookahead = UInt32(N60_ADAPTIVE_SRC_DEFAULT_TAPS / 2)
                // `legacyTarget` in core/tests/test_lipsync_input_delay.cpp mirrors this sizing (E31 G21); keep them in step.
                let target64 = max(
                    UInt64(256),
                    UInt64(inputFramesPerOutputBuffer) * 3 + UInt64(lookahead) * 2
                )
                let activation64 = target64
                    + UInt64(inputFramesPerOutputBuffer)
                    + UInt64(lookahead)
                guard target64 < UInt64(Self.bridgeCapacityFrames),
                      activation64 <= UInt64(Self.bridgeCapacityFrames) else {
                    throw LiveNChannelTransportError.outputBufferExceedsBridgeCapacity(
                        bufferFrames: UInt32(min(activation64, UInt64(UInt32.max))),
                        capacityFrames: Self.bridgeCapacityFrames
                    )
                }
                adaptiveTargetInputFrames = UInt32(target64)
                gateMinimumFrames = UInt32(activation64)
                startupGateTargetFrames = UInt32(target64)
                startupGateRateConverting = true  // both the clock core and the legacy SRC (G21)
                startupGateActivationFrames = gateMinimumFrames
                if clockSyncEnabled {
                    // E37 S2b: the clock core sizes its own ring and target from the two buffer sizes; the bridge gate
                    // opens on the first full block of real input, so the legacy minimum is not used.
                    var ringCapacity: UInt32 = 0
                    var clockTarget: UInt32 = 0
                    guard n60_clock_ring_sizing(
                        tapFormat.sampleRate, outputFormat.sampleRate, outputBufferFrames, outputBufferFrames, 0, 0,
                        &ringCapacity, &clockTarget) != 0 else {
                        throw LiveNChannelTransportError.outputBufferExceedsBridgeCapacity(
                            bufferFrames: outputBufferFrames, capacityFrames: UInt32(N60_CLOCK_MAX_RING_FRAMES))
                    }
                    startupGateTargetFrames = clockTarget
                    startupGateActivationFrames = outputBufferFrames
                }
            } else {
                guard gatePolicy.activationBufferedFrames <= Self.bridgeCapacityFrames else {
                    throw LiveNChannelTransportError.outputBufferExceedsBridgeCapacity(
                        bufferFrames: gatePolicy.activationBufferedFrames,
                        capacityFrames: Self.bridgeCapacityFrames
                    )
                }
                startupGateTargetFrames = gatePolicy.steadyStateTargetFrames
                startupGateRateConverting = false
                startupGateActivationFrames = gatePolicy.activationBufferedFrames
            }

            guard let newBridge = N60LiveNChannelBridgeCreateFromGraph(
                Self.bridgeCapacityFrames,
                inputMap,
                graphBox.pointer,
                gateMinimumFrames,
                gatePolicy.fadeInFrames
            ) else {
                throw LiveNChannelTransportError.realtimeBridgeAllocationFailed
            }
            if let optimizerFIR = routePlan.speakerOptimizerFIR {
                do {
                    try optimizerFIR.validateLiveSampleRate(
                        outputFormat.sampleRate
                    )
                    let preparation =
                        try optimizerFIR.makeRuntimePreparation(
                            programLayout: routePlan.programLayout
                        )
                    let taps = preparation.flattenedTaps
                    let configured = taps.withUnsafeBufferPointer {
                        tapBuffer in
                        guard let base = tapBuffer.baseAddress else {
                            return false
                        }
                        return N60LiveNChannelBridgeConfigureProgramFIR(
                            newBridge,
                            preparation.activeChannelMask,
                            base,
                            preparation.tapCount,
                            preparation.declaredGroupDelayFrames
                        )
                    }
                    guard configured else {
                        throw LiveNChannelTransportError
                            .speakerOptimizerFIRConfigurationFailed
                    }
                } catch {
                    N60LiveNChannelBridgeDestroy(newBridge)
                    if let error = error as? LiveNChannelTransportError {
                        throw error
                    }
                    throw LiveNChannelTransportError
                        .speakerOptimizerFIRConfigurationFailed
                }
            }
            if adaptiveTargetInputFrames != nil, clockSyncEnabled {
                // E37 S2b: the clock core replaces the legacy adaptive SRC; sized by n60_clock_ring_sizing.
                guard N60LiveNChannelBridgeConfigureClockSync(
                    newBridge,
                    tapFormat.sampleRate,
                    outputFormat.sampleRate,
                    outputBufferFrames,
                    outputBufferFrames
                ) else {
                    N60LiveNChannelBridgeDestroy(newBridge)
                    throw LiveNChannelTransportError.outputBufferExceedsBridgeCapacity(
                        bufferFrames: outputBufferFrames,
                        capacityFrames: Self.bridgeCapacityFrames
                    )
                }
            } else if let adaptiveTargetInputFrames {
                guard N60LiveNChannelBridgeConfigureAdaptiveSampleRate(
                    newBridge,
                    tapFormat.sampleRate,
                    outputFormat.sampleRate,
                    adaptiveTargetInputFrames
                ) else {
                    N60LiveNChannelBridgeDestroy(newBridge)
                    throw CoreAudioTransportError.adaptiveSampleRateConfigurationFailed(
                        tap: tapFormat.sampleRate,
                        output: outputFormat.sampleRate
                    )
                }
            }
            if let audioUnitRack {
                guard abs(audioUnitRack.format.sampleRate - outputFormat.sampleRate) < 0.5,
                      audioUnitRack.format.channelCount
                        == Int(graphBox.value.programLayout.channelCount),
                      outputBufferFrames
                        <= UInt32(audioUnitRack.format.maximumFramesPerSlice),
                      N60LiveNChannelBridgeConfigureAudioUnitRack(
                        newBridge,
                        audioUnitRack.processor
                      ) else {
                    N60LiveNChannelBridgeDestroy(newBridge)
                    throw CoreAudioTransportError.audioUnitRackConfigurationFailed
                }
            }
            // The graph is the only render path (E23 K1): a session the core cannot take fails the start by name.
            // E14 S4 (G7): below the upmix buffer floor the UPMIX stage steps aside and the page says why.
            let (configuration, upmixRefusal) = UnifiedGraphUpmix.applyingBufferFloor(
                unifiedGraphConfiguration, bufferFrames: outputBufferFrames, sampleRate: outputFormat.sampleRate)
            graphBufferFrames = outputBufferFrames
            upmixBufferRefusal = upmixRefusal
            switch Self.makeUnifiedGraph(
                configuration: configuration,
                bridge: newBridge,
                sampleRate: outputFormat.sampleRate,
                laneCount: Int(graphBox.value.programLayout.channelCount),
                outputBufferFrames: outputBufferFrames,
                ancFeedSplitter: ancFeedSplitter
            ) {
            case .success(let host):
                unifiedGraphHost = host
                host.enableIdleRender()  // E23 S5b
                OutputDitherFollower.attach(to: host, routePlan: routePlan, selectedOutput: selectedOutput)  // E17 S6 (G20)
                hostedAnc = configuration.ancActuators?.hostFed == true ? configuration.ancActuators : nil
                hostedConfiguration = hostedAnc == nil ? nil : configuration
                mimoStage = configuration.mimo
                lastGraphConfiguration = configuration
            case .failure(let reason):
                N60LiveNChannelBridgeDestroy(newBridge)
                throw LiveNChannelTransportError.unifiedGraphRejected(reason)
            }
            bridge = newBridge
            installLoudnessWorker(newBridge, sampleRate: outputFormat.sampleRate)
            registerHostTimeSink(newBridge, host: unifiedGraphHost)
            if hostedAnc != nil, let feed = unifiedGraphHost?.retainedResource as? ProfileAncFeed {
                N60AncLaneFeedSetProgrammeScale(feed.pointer, max(0, outputGain))
            }
            // With a host-fed Quiet Zone the user's volume sits in the graph (OUTPUT_GAIN), so the anti-noise ignores it;
            // the bridge gain stays at unity and only carries the start and stop fades.
            N60LiveNChannelBridgeSetOutputGainImmediate(newBridge, hostedAnc == nil ? outputGain : 1)
            // E38 I6 fix: a silent start (processing off) renders no block at full level; IO has not started yet.
            N60LiveNChannelBridgeSetProcessingOffHoldImmediate(newBridge, outputSilenced)
            self.outputSilenced = outputSilenced

            if driverLayout == nil {
                var aggregateSpec = TapAggregateSpec(
                    name: usesAggregateOutput
                        ? "Notch Sixty Semantic Multi-Output"
                        : "Notch Sixty Semantic Tap",
                    uidPrefix: "com.dhdook.NotchSixty.semantic",
                    tapUID: description.uuid.uuidString,
                    tapDriftCompensation: false
                )
                if usesAggregateOutput {
                    aggregateSpec.subDevices = routePlan.orderedDeviceUIDs.map { uid in
                        .init(uid: uid, driftCompensation: uid != routePlan.referenceDeviceUID)
                    }
                    aggregateSpec.mainSubDeviceUID = routePlan.referenceDeviceUID
                }
                try Self.check(
                    captureSource.createAggregate(aggregateSpec),
                    operation: usesAggregateOutput
                        ? "create semantic multi-output aggregate device"
                        : "create semantic tap aggregate device"
                )
                if usesAggregateOutput {
                    try Self.waitForDeviceAlive(aggregateDeviceID)
                }

                try Self.writeFloat64Property(
                    objectID: aggregateDeviceID,
                    selector: kAudioDevicePropertyNominalSampleRate,
                    scope: kAudioObjectPropertyScopeGlobal,
                    value: adaptiveSampleRateRequired ? tapFormat.sampleRate : outputFormat.sampleRate,
                    operation: "set semantic aggregate sample rate"
                )
                try Self.writeUInt32Property(
                    objectID: aggregateDeviceID,
                    selector: kAudioDevicePropertyBufferFrameSize,
                    scope: kAudioObjectPropertyScopeGlobal,
                    value: outputBufferFrames,
                    operation: "set semantic aggregate buffer size"
                )
                let captureBufferFrames = try Self.readUInt32Property(
                    objectID: aggregateDeviceID,
                    selector: kAudioDevicePropertyBufferFrameSize,
                    scope: kAudioObjectPropertyScopeGlobal,
                    operation: "read semantic aggregate buffer size"
                )
                guard captureBufferFrames == outputBufferFrames else {
                    throw LiveNChannelTransportError.captureBufferSizeMismatch(
                        capture: captureBufferFrames,
                        output: outputBufferFrames
                    )
                }
            }

            outputDeviceID = usesAggregateOutput
                ? aggregateDeviceID
                : selectedOutput.deviceID
            let clientData = UnsafeMutableRawPointer(newBridge)
            // E36 S12: one satellite path for both inputs; only who calls the master callback differs.
            if let satelliteLayout {
                try makeSatellitePath(
                    satelliteLayout, bridge: newBridge, sampleRate: outputFormat.sampleRate,
                    bufferFrames: outputBufferFrames, driver: satelliteDriver, events: AudioHardwareEventMonitor())
            }
            if let driverRequest, let driverLayout {
                let attachment = try attachDriver(
                    driverRequest, layout: driverLayout, inputMap: inputMap, renderGraph: graphBox.value, bridge: newBridge,
                    dacRate: outputFormat.sampleRate, bufferFrames: outputBufferFrames,
                    satelliteLayout: satelliteLayout, satelliteDevices: satelliteDevices)
                try Self.check(
                    AudioDeviceCreateIOProcID(outputDeviceID, N60VirtualRingOutputIOProc, attachment.outputClientData, &outputIOProcID),
                    operation: "create virtual driver semantic output IOProc"
                )
            } else {
                var outputProc: AudioDeviceIOProc = N60LiveNChannelOutputIOProc
                var outputClientData = clientData
                if let satelliteTee {
                    outputProc = N60SatelliteMasterIOProc
                    outputClientData = UnsafeMutableRawPointer(satelliteTee)
                }
                try Self.check(
                    AudioDeviceCreateIOProcID(
                        aggregateDeviceID,
                        N60LiveNChannelCaptureIOProc,
                        clientData,
                        &captureIOProcID
                    ),
                    operation: "create semantic capture IOProc"
                )
                try Self.check(
                    AudioDeviceCreateIOProcID(
                        outputDeviceID,
                        outputProc,
                        outputClientData,
                        &outputIOProcID
                    ),
                    operation: "create semantic output IOProc"
                )
            }
            guard captureIOProcID != nil || driverAttachment != nil else {
                throw LiveNChannelTransportError.ioProcUnavailable(role: "capture")
            }
            guard outputIOProcID != nil else {
                throw LiveNChannelTransportError.ioProcUnavailable(role: "output")
            }

            try startIO()
            satelliteController?.start()
        } catch {
            stop(fadeOut: false)
            throw error
        }
    }

    /// Test seam (E6 S9c2): a hardware-free session. It owns a real bridge and a real graph host built exactly as
    /// the production init builds them, but opens no tap, aggregate or IO procs, so the engine's live-edit and
    /// session-kind paths can be exercised without Core Audio. Never used by the app.
    init(
        testingSelectedOutput selectedOutput: AudioOutputDevice,
        routePlan: LiveNChannelOutputRoutePlan,
        renderGraph: N60LiveNChannelRenderGraph,
        inputMap: N60ProgramInputMap,
        sampleRate: Double,
        outputBufferFrames: UInt32 = 512,
        unifiedGraphConfiguration: UnifiedGraphConfiguration,
        ancFeedSplitter: N60SpeakerBusSplitterSnapshot? = nil,
        satelliteDriver: SatelliteDeviceDriving? = nil,
        driverRequest: DriverCaptureSelection.Request? = nil
    ) throws {
        self.selectedOutput = selectedOutput
        self.routePlan = routePlan
        let asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4 * renderGraph.programLayout.channelCount,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4 * renderGraph.programLayout.channelCount,
            mChannelsPerFrame: renderGraph.programLayout.channelCount,
            mBitsPerChannel: 32,
            mReserved: 0)
        tapFormat = AudioStreamFormatDescription(asbd)
        outputFormat = AudioStreamFormatDescription(asbd)
        guard let newBridge = N60LiveNChannelBridgeCreate(Self.bridgeCapacityFrames, inputMap, renderGraph, 0, 1) else {
            throw LiveNChannelTransportError.realtimeBridgeAllocationFailed
        }
        do {
            let (configuration, upmixRefusal) = UnifiedGraphUpmix.applyingBufferFloor(
                unifiedGraphConfiguration, bufferFrames: outputBufferFrames, sampleRate: sampleRate)
            graphBufferFrames = outputBufferFrames
            upmixBufferRefusal = upmixRefusal
            switch Self.makeUnifiedGraph(
                configuration: configuration, bridge: newBridge, sampleRate: sampleRate,
                laneCount: Int(renderGraph.programLayout.channelCount), outputBufferFrames: outputBufferFrames,
                ancFeedSplitter: ancFeedSplitter
            ) {
            case .success(let host):
                unifiedGraphHost = host
                host.enableIdleRender()  // E23 S5b
                OutputDitherFollower.attach(to: host, routePlan: routePlan, selectedOutput: selectedOutput)  // E17 S6 (G20)
                hostedAnc = configuration.ancActuators?.hostFed == true ? configuration.ancActuators : nil
                hostedConfiguration = hostedAnc == nil ? nil : configuration
                mimoStage = configuration.mimo
                lastGraphConfiguration = configuration
            case .failure(let reason):
                N60LiveNChannelBridgeDestroy(newBridge)
                throw LiveNChannelTransportError.unifiedGraphRejected(reason)
            }
        }
        bridge = newBridge
        installLoudnessWorker(newBridge, sampleRate: sampleRate)
        registerHostTimeSink(newBridge, host: unifiedGraphHost)
        if hostedAnc != nil { N60LiveNChannelBridgeSetOutputGainImmediate(newBridge, 1) }
        // E37 S6: with a fake driver, the satellite path is built exactly as the production init builds it (same
        // eligibility, layout, tee and controller); only the master IOProc is left to the test, which calls it directly.
        // E36 S12: with a driver request too, the ring is attached exactly as the production init attaches it, and the
        // test calls the DAC's `N60VirtualRingOutputIOProc` with `testingDriverOutputClientData`.
        do {
            let flag = FeatureFlags.isEnabledProcessWide(.clockSync)
            let satelliteDevices = satelliteDriver?.outputDevices() ?? []
            if driverRequest != nil, satelliteDriver != nil {
                try Self.requireDriverServes(
                    routePlan: routePlan, selectedOutput: selectedOutput, flagEnabled: flag, devices: satelliteDevices)
            }
            var satelliteLayout: SatelliteLayoutPair?
            if satelliteDriver != nil, SatelliteOutputController.isEligible(
                routePlan: routePlan, selectedOutputUID: selectedOutput.uid, flagEnabled: flag) {
                satelliteLayout = SatelliteOutputController.layout(routePlan: routePlan, devices: satelliteDevices)
            }
            if let satelliteLayout, let satelliteDriver {
                try makeSatellitePath(
                    satelliteLayout, bridge: newBridge, sampleRate: sampleRate, bufferFrames: outputBufferFrames,
                    driver: satelliteDriver, events: nil)
            }
            if let driverRequest {
                guard let layout = VirtualDeviceLayout.layout(carrying: renderGraph.programLayout) else {
                    throw DriverCaptureError.unsupportedChannelCount(Int(renderGraph.programLayout.channelCount))
                }
                _ = try attachDriver(
                    driverRequest, layout: layout, inputMap: inputMap, renderGraph: renderGraph, bridge: newBridge,
                    dacRate: sampleRate, bufferFrames: outputBufferFrames, satelliteLayout: satelliteLayout,
                    satelliteDevices: satelliteDevices)
            }
            satelliteController?.start()
        } catch {
            stop(fadeOut: false)
            throw error
        }
    }

    private typealias SatelliteLayoutPair = (master: SatelliteChannelLayout, satellites: [SatelliteChannelLayout])

    /// E36 S12: the driver path reads a ring on the selected DAC's clock and has no aggregate device, so a group the
    /// satellite path cannot serve is refused, saying why.
    private static func requireDriverServes(
        routePlan: LiveNChannelOutputRoutePlan, selectedOutput: AudioOutputDevice, flagEnabled: Bool,
        devices: [AudioOutputDevice]
    ) throws {
        guard routePlan.usesMultiplePhysicalDevices else { return }
        if let reason = SatelliteOutputController.driverRefusal(
            routePlan: routePlan, selectedOutputUID: selectedOutput.uid, flagEnabled: flagEnabled,
            devices: devices) {
            throw DriverCaptureError.unsupportedGroup(reason)
        }
    }

    /// E37 S2: the tee that replaces the master's output callback, and the controller that runs the other DACs.
    private func makeSatellitePath(
        _ layout: SatelliteLayoutPair, bridge: UnsafeMutablePointer<N60LiveNChannelBridge>, sampleRate: Double,
        bufferFrames: UInt32, driver: SatelliteDeviceDriving, events: AudioHardwareEvents?
    ) throws {
        guard let tee = N60SatelliteTeeCreate(
            bridge, routePlan.physicalChannelCount, layout.master.firstChannel, layout.master.channelCount,
            max(bufferFrames &* 2, 8192)) else {
            throw LiveNChannelTransportError.ioProcUnavailable(role: "satellite output")
        }
        satelliteTee = tee
        satelliteController = SatelliteOutputController(
            tee: tee, satellites: layout.satellites, masterRate: sampleRate, masterBufferFrames: bufferFrames,
            driver: driver, events: events, masterUID: layout.master.uid)
        guard satelliteController != nil else {
            throw LiveNChannelTransportError.ioProcUnavailable(role: "satellite output")
        }
    }

    /// E36 S3b/S12: the ring source for this session. For a DAC group the pump's output proc is the satellite master
    /// callback (its own client data, the tee), only the rates every DAC offers are given to the driver, and the
    /// processing-off forward keeps to the main DAC's channels (G76: the other DACs stay silent while forwarding).
    private func attachDriver(
        _ request: DriverCaptureSelection.Request, layout: VirtualDeviceLayout, inputMap: N60ProgramInputMap,
        renderGraph: N60LiveNChannelRenderGraph, bridge: UnsafeMutablePointer<N60LiveNChannelBridge>, dacRate: Double,
        bufferFrames: UInt32, satelliteLayout: SatelliteLayoutPair?, satelliteDevices: [AudioOutputDevice]
    ) throws -> DriverCaptureAttachment {
        var request = request
        var outputProc: AudioDeviceIOProc = N60LiveNChannelOutputIOProc
        var outputClientData: UnsafeMutableRawPointer?
        if let satelliteLayout, let satelliteTee {
            outputProc = N60SatelliteMasterIOProc
            outputClientData = UnsafeMutableRawPointer(satelliteTee)
            let members = satelliteDevices.filter { device in satelliteLayout.satellites.contains { $0.uid == device.uid } }
            let offered = request.dacRates
            request.dacRates = { deviceID, current in
                offered(deviceID, current).filter { rate in
                    rate == current || members.allSatisfy { $0.supports(sampleRate: rate) }
                }
            }
        }
        let attachment = try DriverCaptureAttachment.open(
            request, outputUID: selectedOutput.uid, outputDeviceID: selectedOutput.deviceID, dacRate: dacRate,
            maxCallbackFrames: bufferFrames, layout: layout, clientData: UnsafeMutableRawPointer(bridge),
            captureProc: N60LiveNChannelCaptureIOProc, outputProc: outputProc, outputClientData: outputClientData)
        // E36 S8b (G30): each ring role to the physical channel the graph maps it to (no ways, no subs).
        var routes = DriverCaptureAttachment.nChannelForwardRoutes(
            ringLayout: inputMap.streamLayout, programLayout: renderGraph.programLayout, map: renderGraph.outputMap)
        if let satelliteLayout {
            routes = DriverCaptureAttachment.forwardRoutes(
                routes, window: satelliteLayout.master.firstChannel, channelCount: satelliteLayout.master.channelCount)
        }
        attachment.setForwardRoutes(routes)
        driverAttachment = attachment
        return attachment
    }

    deinit {
        stop(fadeOut: false)
    }

    /// E26 S7b2c: the output buffer's host time reaches the ANC lane feed (telemetry stamps and speaker-drive anchors).
    /// The feed is owned by the graph host, which the session keeps for as long as the bridge runs.
    private func registerHostTimeSink(_ bridge: UnsafeMutablePointer<N60LiveNChannelBridge>, host: UnifiedGraphHost?) {
        guard let feed = host?.retainedResource as? ProfileAncFeed else { return }
        N60LiveNChannelBridgeSetHostTimeSink(bridge, N60AncLaneFeedHostTimeSink, UnsafeMutableRawPointer(feed.pointer))
    }

#if DEBUG
    /// Test seam (E26 S7b2c part 2): runs one capture block and one output block through the bridge's real IO procs, as
    /// the hardware callbacks would, and returns the interleaved output (`outputChannels` per frame). The programme is a
    /// constant on every captured channel. Never used by the app.
    func testingRunBlock(frames: Int, programme: Float, outputChannels: Int, hostTime: UInt64 = 0) -> [Float] {
        guard let bridge, frames > 0 else { return [] }
        let captureChannels = Int(outputFormat.channelCount)
        var input = [Float](repeating: programme, count: frames * captureChannels)
        var output = [Float](repeating: -9, count: frames * outputChannels)
        var inputTime = AudioTimeStamp()
        var outputTime = AudioTimeStamp()
        outputTime.mHostTime = hostTime
        outputTime.mFlags = hostTime == 0 ? [] : .hostTimeValid
        input.withUnsafeMutableBufferPointer { buffer in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: UInt32(captureChannels),
                    mDataByteSize: UInt32(buffer.count * MemoryLayout<Float>.size),
                    mData: UnsafeMutableRawPointer(buffer.baseAddress)))
            var unused = AudioBufferList()
            _ = N60LiveNChannelCaptureIOProc(
                0, &inputTime, &list, &inputTime, &unused, &inputTime, UnsafeMutableRawPointer(bridge))
        }
        output.withUnsafeMutableBufferPointer { buffer in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: UInt32(outputChannels),
                    mDataByteSize: UInt32(buffer.count * MemoryLayout<Float>.size),
                    mData: UnsafeMutableRawPointer(buffer.baseAddress)))
            var unused = AudioBufferList()
            _ = N60LiveNChannelOutputIOProc(
                0, &outputTime, &unused, &outputTime, &list, &outputTime, UnsafeMutableRawPointer(bridge))
        }
        return output
    }

    /// Test seam (E37 S6): the satellite tee the test drives with `N60SatelliteMasterIOProc` and the slot IOProcs.
    var testingSatelliteTee: UnsafeMutablePointer<N60SatelliteTee>? { satelliteTee }
    /// Test seam (E36 S12): what Core Audio would hand the DAC's `N60VirtualRingOutputIOProc`; nil without the driver.
    var testingDriverOutputClientData: UnsafeMutableRawPointer? { driverAttachment?.outputClientData }

    /// Test seam (G29): replaces the bridge's host-time sink while no block runs; nil restores the feed's own sink.
    func testingSwapHostTimeSink(_ function: N60LiveNChannelHostTimeSinkFunction?, context: UnsafeMutableRawPointer?) {
        guard let bridge else { return }
        if let function {
            N60LiveNChannelBridgeSetHostTimeSink(bridge, function, context)
        } else {
            registerHostTimeSink(bridge, host: unifiedGraphHost)
        }
    }
#endif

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
        N60LiveNChannelBridgeSetProcessingOffHold(bridge, silenced, UInt32(min(max(frames.rounded(), 1), Double(UInt32.max))))
    }

    func setOutputGain(_ gain: Float) {
        ancLock.lock()
        let hosted = hostedAnc != nil
        ancLock.unlock()
        guard hosted else {
            N60LiveNChannelBridgeSetOutputGain(bridge, gain)
            return
        }
        // E26 S7b2: the volume moves into the graph's OUTPUT_GAIN stages; the anti-noise is added after them. The feed's
        // taps and echo drive scale the programme by the same volume (block-constant; the graph ramps it).
        if let feed = ancFeed { N60AncLaneFeedSetProgrammeScale(feed.pointer, max(0, gain)) }
        _ = try? updateHostedAnc { $0.userOutputGain = max(0, gain) }
    }

    /// E38 S51: the speaker trims the next graph build uses. The caller republishes the graph, and puts the earlier
    /// ones back when that is refused.
    func setSpeakerCalibrations(_ calibrations: [OutputProgramRole: SemanticSpeakerCalibration]) {
        routePlan = routePlan.replacingSpeakerCalibrations(calibrations)
    }

    func setDetailedMeteringDemand(_ enabled: Bool) {
        N60LiveNChannelBridgeSetMeteringDemand(bridge, enabled)
    }

    /// E28 S6b: BS.1770-4 loudness of the semantic program channels. Input is every program role as dequeued (LFE is
    /// metered at weight 0); Output is the same roles after the render and limiter, then one channel per driven subwoofer feed (E9 S10); on a routed lane map each role is the sum of its speaker's lanes (E28 S9), nil when no lane carries a role.
    private var wideLoudnessWorker: ProductionWideLoudnessWorker?

    private func installLoudnessWorker(_ bridge: UnsafeMutablePointer<N60LiveNChannelBridge>, sampleRate: Double) {
        let positions = LoudnessChannelPosition.positions(for: routePlan.programLayout.roles)
        let capture = bridge.pointee.loudnessCapture
        let hasOutput = (capture?.pointee.outputChannels ?? 0) > 0
        wideLoudnessWorker = ProductionWideLoudnessWorker(
            capture: capture, sampleRate: sampleRate, inputPositions: positions,
            outputPositions: hasOutput ? positions + LoudnessChannelPosition.subwooferFeeds(
                outputChannels: Int(capture?.pointee.outputChannels ?? 0), programChannels: positions.count) : nil,
            roles: routePlan.programLayout.roles)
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

    /// Bridge counters and meters. With the graph attached, the program lane levels come from
    /// the host (under its lock, serialised with publish and release), never from the bridge.
    func hostDeadlineReading() -> HostDeadlineReading? {
        guard let bridge else { return nil }
        return HostDeadlineReading(N60LiveNChannelBridgeGetSnapshot(bridge).hostStats)
    }

    func bridgeSnapshot(for reader: DynamicsReadingShares.Reader = .snapshots) -> N60LiveNChannelBridgeSnapshot? {
        guard let bridge else { return nil }
        var snapshot = N60LiveNChannelBridgeGetSnapshot(bridge)
        unifiedGraphHost?.overlayProgramMeters(&snapshot.meter, for: reader)
        return snapshot
    }

    /// E6 S9b: moves the running graph to `configuration` (posted parameters, or a faded rebuild; `postOnly` posts or throws
    /// `UnifiedGraphError.requiresRebuild` wrapped as `graphRepublishRefused`, E19 S12c). The channel
    /// counts must match the running graph; a CPU-budget or core refusal throws and the running graph keeps
    /// rendering. E23 S6b (G96): with `deferred`, a heavy topology change is validated here and built off the caller
    /// (`UnifiedGraphHost.applyOffCaller`, result `.building`); `deferred` then gets nil once it swapped in or was
    /// superseded, or the error. Never with a hosted Quiet Zone or a MIMO stage: those publish synchronously.
    @discardableResult
    func republishGraph(
        _ configuration: UnifiedGraphConfiguration, postOnly: Bool = false,
        deferred: (@Sendable (Error?) -> Void)? = nil
    ) throws -> UnifiedGraphApplyResult {
#if DEBUG
        if let failure = testingRepublishFailure {
            testingRepublishFailureCount -= 1
            if testingRepublishFailureCount <= 0 {
                testingRepublishFailure = nil
            }
            throw failure
        }
#endif
        guard let host = unifiedGraphReadback else {
            throw LiveNChannelTransportError.configurationChangeRequiresRestart
        }
        var configuration = configuration
        ancLock.lock()
        if let anc = hostedAnc { configuration.ancActuators = anc }
        let synchronous = postOnly || deferred == nil || hostedAnc != nil || mimoStage != nil
        // E31 S7 part 2b: a live treatment stage publishes in step even inside a publish batch (arming follows the publish).
        let inStep = hostedAnc != nil || mimoStage != nil
        // E19 S10: a stored stage that no longer fits the routing (routed stage, unrouted graph or the reverse) is dropped, so a
        // routing edit never costs the republish.
        if let mimo = mimoStage {
            if (configuration.routing != nil) == (mimo.routed != nil) { configuration.mimo = mimo } else { mimoStage = nil }
        }
        ancLock.unlock()
        guard abs(configuration.sampleRate - outputFormat.sampleRate) < 0.5 else {
            throw LiveNChannelTransportError.unifiedGraphRejected(.sampleRateMismatch)
        }
        let floored = UnifiedGraphUpmix.applyingBufferFloor(
            configuration, bufferFrames: graphBufferFrames, sampleRate: outputFormat.sampleRate)
        configuration = floored.configuration
        let upmixRefusal = floored.refusal
        configuration.maxBlockFrames = Self.graphMaxBlockFrames
        let spec: UnifiedGraphSpec
        do { spec = try configuration.makeSpec() } catch let reason as UnifiedGraphFallbackReason {
            throw LiveNChannelTransportError.unifiedGraphRejected(reason)
        } catch { throw LiveNChannelTransportError.unifiedGraphRejected(.specRejected) }
        guard spec.inputChannels == host.inputChannels, spec.outputChannels == host.outputChannels else {
            throw LiveNChannelTransportError.unifiedGraphRejected(.laneCountMismatch)
        }
        do {
            // E19 S12c: post-only edits (the probe feed while a stage is armed) never rebuild; a rebuild request throws.
            let result: UnifiedGraphApplyResult
            if postOnly {
                result = try host.applyPostOnly(spec)
            } else if synchronous {
                result = try host.apply(spec, linearFade: linearFadeForEQRepublish, bypassingBatch: inStep)
            } else {
                result = try host.applyOffCaller(spec, linearFade: linearFadeForEQRepublish) { outcome in
                    if case .failure(let error) = outcome {
                        deferred?(LiveNChannelTransportError.graphRepublishRefused(String(describing: error)))
                    } else {
                        deferred?(nil)
                    }
                }
            }
            ancLock.lock()
            if hostedAnc != nil { hostedConfiguration = configuration }
            lastGraphConfiguration = configuration
            upmixBufferRefusal = upmixRefusal
            ancLock.unlock()
            return result
        } catch {
            throw LiveNChannelTransportError.graphRepublishRefused(String(describing: error))
        }
    }

    /// E14 S4 (G7): why the running graph has no UPMIX stage although the configuration asked for one (the buffer floor).
    var upmixRefusalReason: String? {
        ancLock.lock(); defer { ancLock.unlock() }
        return upmixBufferRefusal
    }

    /// E19 S12c: the configuration last published to the graph (with the stored MIMO stage and Quiet Zone actuators), the base
    /// of a post-only edit. Nil before the first publish.
    var currentGraphConfiguration: UnifiedGraphConfiguration? {
        ancLock.lock(); defer { ancLock.unlock() }
        return lastGraphConfiguration
    }

    /// E19 S6: posts a new MIMO stage (the live arm and trip words change as parameters; a changed design republishes).
    /// Control plane only. Throws when the graph is not running or the session carries no MIMO stage to update.
    @discardableResult
    func applyMIMOStage(_ stage: UnifiedGraphMIMOStage) throws -> UnifiedGraphApplyResult {
        ancLock.lock()
        let configuration = lastGraphConfiguration
        let previous = mimoStage
        mimoStage = stage
        ancLock.unlock()
        guard let configuration else {
            ancLock.lock(); mimoStage = previous; ancLock.unlock()
            throw LiveNChannelTransportError.configurationChangeRequiresRestart
        }
        do { return try republishGraph(configuration) } catch {
            ancLock.lock(); mimoStage = previous; ancLock.unlock()
            throw error
        }
    }

    /// E19 S6: the stage's telemetry (state, fault, worst bound ratios); nil without a graph or a MIMO stage. Read-and-reset.
    func mimoReadback() -> n60_mimo_readback? {
        ancLock.lock(); let attached = mimoStage != nil; ancLock.unlock()
        guard attached else { return nil }
        guard let read = unifiedGraphReadback?.mimoReadback(stageId: UnifiedGraphMIMOStage.stageId) else { return nil }
        // E19 S8 (G27): the 250 ms poll consumes the reset fields, so the screen reads this held copy instead: the worst
        // ratio and peak fields keep their maximum until the stage is off again.
        ancLock.lock()
        defer { ancLock.unlock() }
        var held = read
        if read.state != 0, let previous = mimoReadbackHold, previous.state != 0 {
            held.boundRatioMax = n60_mimo_readback.maxMerged(read.boundRatioMax, previous.boundRatioMax)
            held.deltaPeak = n60_mimo_readback.maxMerged(read.deltaPeak, previous.deltaPeak)
        }
        mimoReadbackHold = held
        return read
    }

    /// E19 S8 (G27): the last readback with max-held ratio and peak fields; reading it resets nothing.
    func peekMIMOReadback() -> n60_mimo_readback? {
        ancLock.lock(); defer { ancLock.unlock() }
        return mimoReadbackHold
    }

    /// The graph configuration last published (control plane): the headroom model and the chain digest read it.
    var publishedGraphConfiguration: UnifiedGraphConfiguration? {
        ancLock.lock(); defer { ancLock.unlock() }
        return lastGraphConfiguration
    }

    /// True when the running graph carries the MIMO stage (the arm gate "stage attached").
    var mimoStageAttached: Bool {
        ancLock.lock(); defer { ancLock.unlock() }
        return mimoStage != nil && unifiedGraphActive
    }

    /// Builds the graph for a session and attaches it to `bridge`, or says why it cannot.
    static func makeUnifiedGraph(
        configuration: UnifiedGraphConfiguration,
        bridge: UnsafeMutablePointer<N60LiveNChannelBridge>,
        sampleRate: Double,
        laneCount: Int,
        outputBufferFrames: UInt32,
        ancFeedSplitter: N60SpeakerBusSplitterSnapshot? = nil
    ) -> Result<UnifiedGraphHost, UnifiedGraphFallbackReason> {
        var configuration = configuration
        guard abs(configuration.sampleRate - sampleRate) < 0.5 else { return .failure(.sampleRateMismatch) }
        guard configuration.lanes.count == laneCount else { return .failure(.laneCountMismatch) }
        configuration.maxBlockFrames = graphMaxBlockFrames
        guard outputBufferFrames <= configuration.maxBlockFrames else { return .failure(.blockSizeTooLarge) }
        let spec: UnifiedGraphSpec
        do {
            spec = try configuration.makeSpec()
        } catch let reason as UnifiedGraphFallbackReason {
            return .failure(reason)
        } catch {
            return .failure(.specRejected)
        }
        guard let host = try? UnifiedGraphHost(spec: spec), let raw = host.rawGraph else {
            return .failure(.graphBuildFailed)
        }
        if configuration.ancActuators?.hostFed == true {
            // E26 S7b2: the anti-noise lanes are filled by the feed, registered as the graph's EXTERNAL processor
            // (control thread, IO stopped). The host keeps the feed alive until the graph is retired.
            guard let splitter = ancFeedSplitter,
                  let feed = ProfileAncFeed(sampleRate: sampleRate, splitter: splitter) else {
                host.release()
                return .failure(.specRejected)
            }
            guard feed.bind(to: host) else {
                host.release()
                return .failure(.graphBuildFailed)
            }
        }
        guard N60LiveNChannelBridgeAttachGraph(
            bridge, raw, UInt32(configuration.channelCount), configuration.maxBlockFrames
        ) else { return .failure(.attachFailed) }
        return .success(host)
    }

    func counters() -> AudioTransportCounters {
        guard let bridge else { return AudioTransportCounters() }
        let snapshot = N60LiveNChannelBridgeGetSnapshot(bridge)
        let adaptive = snapshot.adaptiveSampleRate
        var counters = AudioTransportCounters(
            captureCallbacks: snapshot.captureCallbacks,
            outputCallbacks: snapshot.outputCallbacks,
            capturedFrames: snapshot.adaptiveSampleRateEnabled
                ? adaptive.pushedInputFrames
                : snapshot.transport.capturedFrames,
            deliveredFrames: snapshot.renderedFrames,
            underrunFrames: snapshot.adaptiveSampleRateEnabled
                ? adaptive.starvedOutputFrames
                : snapshot.transport.underrunFrames,
            overrunFrames: snapshot.adaptiveSampleRateEnabled
                ? adaptive.droppedInputFrames
                : snapshot.transport.overrunFrames,
            unsupportedBufferLayouts: snapshot.transport.unsupportedBufferLayouts
                + snapshot.outputWriteFailures,
            gatedOutputCallbacks: snapshot.gatedOutputCallbacks,
            gatedOutputFrames: snapshot.gatedOutputFrames,
            bufferedFrames: snapshot.adaptiveSampleRateEnabled
                ? adaptive.bufferedFrames
                : snapshot.transport.bufferedFrames,
            adaptiveSampleRateEnabled: snapshot.adaptiveSampleRateEnabled,
            adaptiveInputSampleRate: adaptive.inputSampleRate,
            adaptiveOutputSampleRate: adaptive.outputSampleRate,
            adaptiveCorrectionPPM: adaptive.correctionPPM,
            adaptiveTargetBufferedFrames: adaptive.targetBufferedFrames,
            adaptiveDroppedInputFrames: adaptive.droppedInputFrames,
            adaptiveStarvedOutputFrames: adaptive.starvedOutputFrames,
            adaptiveLockLosses: adaptive.controllerSaturationEvents
        )
        if snapshot.clockSyncEnabled {
            counters.applyClock(
                snapshot.clock, inputRate: snapshot.clockInputRate, outputRate: snapshot.clockOutputRate,
                targetFrames: snapshot.clockTargetFrames)
        }
        return counters
    }

    /// E6 S9c2: ramps the output to silence in the callback (sample domain) and waits, bounded, for the ramp to end,
    /// so a session-kind change, sleep or quit never steps to zero. Control plane only; waits at most 100 ms.
    private func rampOutputToSilence() {
        guard let bridge, isOutputStarted, N60LiveNChannelBridgeGetSnapshot(bridge).outputGateOpen else { return }
        let frames = UInt32(min(max((max(outputFormat.sampleRate, 1) * 0.020).rounded(), 1), Double(UInt32.max)))
        N60LiveNChannelBridgeRequestShutdownFade(bridge, frames)
        var waited: UInt32 = 0
        while waited < 100_000, !N60LiveNChannelBridgeShutdownFadeComplete(bridge) {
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
            // The callback-owned ramp above has ended (or timed out); make silence permanent before teardown.
            N60LiveNChannelBridgeSetOutputGain(bridge, 0)
        }
        whenSilent?()
        satelliteController?.stop(drain: fadeOut)  // E37 S2: the satellites stop first; the master was already ramped to silence
        if isOutputStarted, let outputIOProcID {
            AudioDeviceStop(outputDeviceID, outputIOProcID)
            isOutputStarted = false
        }
        if isCaptureStarted, let captureIOProcID,
           aggregateDeviceID != AudioDeviceID(kAudioObjectUnknown) {
            AudioDeviceStop(aggregateDeviceID, captureIOProcID)
            isCaptureStarted = false
        }
        // E20 S6: no callback renders now; the render workers leave the device workgroup and exit.
        unifiedGraphHost?.endParallelRender()
        if let outputIOProcID {
            AudioDeviceDestroyIOProcID(outputDeviceID, outputIOProcID)
            self.outputIOProcID = nil
        }
        if let captureIOProcID, aggregateDeviceID != AudioDeviceID(kAudioObjectUnknown) {
            AudioDeviceDestroyIOProcID(aggregateDeviceID, captureIOProcID)
            self.captureIOProcID = nil
        }
        satelliteController = nil
        // The driver's pump holds the tee (E36 S12): it goes first.
        driverAttachment?.close()
        driverAttachment = nil
        if let satelliteTee {
            N60SatelliteTeeDestroy(satelliteTee)
            self.satelliteTee = nil
        }
        captureSource.close()
        // The worker reads the bridge's loudness ring; it must be quiet before the bridge goes.
        wideLoudnessWorker?.stop()
        wideLoudnessWorker = nil
        if let bridge {
            N60LiveNChannelBridgeDestroy(bridge)
            self.bridge = nil
        }
        // The bridge (and so the callback) is gone; only now may the graph be retired.
        unifiedGraphHost?.release()
        unifiedGraphHost = nil
        audioUnitRack = nil
    }

    /// E37 S2: one report per satellite device (empty when the route does not use the satellite path).
    func satelliteReports() -> [SatelliteReport] { satelliteController?.reports() ?? [] }
    /// E37 S4a: the satellite path's controller (offset probe, latencies); nil when the route does not use it.
    var satelliteOutput: SatelliteOutputController? { satelliteController }

    /// Whether the callback renders lanes, bass management and subs through libn60core.
    var unifiedGraphActive: Bool { unifiedGraphHost != nil && bridge != nil }

    /// The live graph host for metering and latency readbacks (nil before the graph attaches).
    var unifiedGraphReadback: UnifiedGraphHost? { unifiedGraphActive ? unifiedGraphHost : nil }

    private func startIO() throws {
        guard !stopped else { throw LiveNChannelTransportError.ioProcUnavailable(role: "stopped") }
        guard let outputIOProcID else {
            throw LiveNChannelTransportError.ioProcUnavailable(role: "output")
        }
        let captureIOProcID = self.captureIOProcID
        if driverAttachment == nil {
            guard captureIOProcID != nil, aggregateDeviceID != AudioDeviceID(kAudioObjectUnknown) else {
                throw LiveNChannelTransportError.ioProcUnavailable(role: "capture")
            }
        }

        // E20 S6: the render workers join the output device's IO workgroup before its first callback.
        unifiedGraphHost?.beginParallelRender(workgroup: AudioWorkgroupWorkerPool.deviceWorkgroup(outputDeviceID))
        do {
            try Self.check(
                AudioDeviceStart(outputDeviceID, outputIOProcID),
                operation: "start semantic physical output"
            )
        } catch {
            unifiedGraphHost?.endParallelRender()
            throw error
        }
        isOutputStarted = true
        do {
            if let captureIOProcID {
                try Self.check(
                    AudioDeviceStart(aggregateDeviceID, captureIOProcID),
                    operation: "start semantic tap capture"
                )
            }
            // Driver path: the ring is read inside the output callback.
            isCaptureStarted = true
        } catch {
            AudioDeviceStop(outputDeviceID, outputIOProcID)
            isOutputStarted = false
            unifiedGraphHost?.endParallelRender()
            throw error
        }
    }

    private static func resolveInputChannelDescriptions(
        deviceID: AudioDeviceID,
        channelCount: UInt32
    ) throws -> [AudioChannelDescription] {
        if let preferred = try readPreferredChannelLayout(deviceID: deviceID),
           let descriptions = try expandChannelLayout(
                preferred,
                expectedChannelCount: channelCount
           ) {
            return descriptions
        }

        // Stereo is the sole compatibility fallback. Apple defines the tap format
        // as matching the selected device stream; standard L/R is unambiguous here.
        if channelCount == 2 {
            var left = AudioChannelDescription()
            left.mChannelLabel = kAudioChannelLabel_Left
            var right = AudioChannelDescription()
            right.mChannelLabel = kAudioChannelLabel_Right
            return [left, right]
        }
        throw LiveNChannelTransportError.inputChannelLayoutUnavailable(channelCount: channelCount)
    }

    private static func readPreferredChannelLayout(
        deviceID: AudioDeviceID
    ) throws -> Data? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyPreferredChannelLayout,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &address) else { return nil }
        var size: UInt32 = 0
        let sizeStatus = AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size)
        guard sizeStatus == noErr, size >= UInt32(MemoryLayout<AudioChannelLayout>.size) else {
            return nil
        }
        var data = Data(count: Int(size))
        let status = data.withUnsafeMutableBytes { bytes in
            AudioObjectGetPropertyData(
                deviceID,
                &address,
                0,
                nil,
                &size,
                bytes.baseAddress!
            )
        }
        guard status == noErr else { return nil }
        return data
    }

    private static func expandChannelLayout(
        _ layoutData: Data,
        expectedChannelCount: UInt32
    ) throws -> [AudioChannelDescription]? {
        layoutData.withUnsafeBytes { raw -> [AudioChannelDescription]? in
            guard let base = raw.baseAddress,
                  raw.count >= MemoryLayout<AudioChannelLayout>.size else { return nil }
            let layout = base.assumingMemoryBound(to: AudioChannelLayout.self)
            if layout.pointee.mChannelLayoutTag == kAudioChannelLayoutTag_UseChannelDescriptions {
                return copyExplicitDescriptions(layout, count: expectedChannelCount)
            }

            let property: AudioFormatPropertyID
            var specifier = UInt32(0)
            if layout.pointee.mChannelLayoutTag == kAudioChannelLayoutTag_UseChannelBitmap {
                property = kAudioFormatProperty_ChannelLayoutForBitmap
                specifier = layout.pointee.mChannelBitmap.rawValue
            } else {
                property = kAudioFormatProperty_ChannelLayoutForTag
                specifier = layout.pointee.mChannelLayoutTag
            }

            var expandedSize: UInt32 = 0
            let infoStatus = withUnsafePointer(to: &specifier) { pointer in
                AudioFormatGetPropertyInfo(
                    property,
                    UInt32(MemoryLayout<UInt32>.size),
                    pointer,
                    &expandedSize
                )
            }
            guard infoStatus == noErr,
                  expandedSize >= UInt32(MemoryLayout<AudioChannelLayout>.size) else { return nil }
            let expanded = UnsafeMutableRawPointer.allocate(
                byteCount: Int(expandedSize),
                alignment: MemoryLayout<AudioChannelLayout>.alignment
            )
            defer { expanded.deallocate() }
            let propertyStatus = withUnsafePointer(to: &specifier) { pointer in
                AudioFormatGetProperty(
                    property,
                    UInt32(MemoryLayout<UInt32>.size),
                    pointer,
                    &expandedSize,
                    expanded
                )
            }
            guard propertyStatus == noErr else { return nil }
            return copyExplicitDescriptions(
                expanded.assumingMemoryBound(to: AudioChannelLayout.self),
                count: expectedChannelCount
            )
        }
    }

    private static func copyExplicitDescriptions(
        _ layout: UnsafePointer<AudioChannelLayout>,
        count: UInt32
    ) -> [AudioChannelDescription]? {
        var descriptions = [AudioChannelDescription](
            repeating: AudioChannelDescription(),
            count: Int(count)
        )
        let copied = descriptions.withUnsafeMutableBufferPointer { buffer in
            N60CoreAudioCopyExplicitChannelDescriptions(
                layout,
                count,
                buffer.baseAddress!
            )
        }
        return copied ? descriptions : nil
    }

    private static func waitForDeviceAlive(_ deviceID: AudioDeviceID) throws {
        for _ in 0..<300 {
            let alive = try readUInt32Property(
                objectID: deviceID,
                selector: kAudioDevicePropertyDeviceIsAlive,
                scope: kAudioObjectPropertyScopeGlobal,
                operation: "read semantic aggregate readiness"
            )
            if alive != 0 { return }
            usleep(10_000)
        }
        throw LiveNChannelTransportError.aggregateDeviceNotReady
    }

    private static func currentProcessObjectID() throws -> AudioObjectID {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var pid = getpid()
        var processObject = AudioObjectID(kAudioObjectUnknown)
        var dataSize = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafePointer(to: &pid) { pidPointer in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                UInt32(MemoryLayout<pid_t>.size),
                pidPointer,
                &dataSize,
                &processObject
            )
        }
        try check(status, operation: "translate PID to semantic process object")
        guard processObject != AudioObjectID(kAudioObjectUnknown) else {
            throw CoreAudioTransportError.processObjectUnavailable
        }
        return processObject
    }

    private static func readStreamFormat(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope,
        operation: String
    ) throws -> AudioStreamBasicDescription {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var format = AudioStreamBasicDescription()
        var dataSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(
            AudioObjectGetPropertyData(objectID, &address, 0, nil, &dataSize, &format),
            operation: operation
        )
        return format
    }

    private static func readUInt32Property(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope,
        operation: String
    ) throws -> UInt32 {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var dataSize = UInt32(MemoryLayout<UInt32>.size)
        try check(
            AudioObjectGetPropertyData(objectID, &address, 0, nil, &dataSize, &value),
            operation: operation
        )
        return value
    }

    private static func writeUInt32Property(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope,
        value: UInt32,
        operation: String
    ) throws {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var mutableValue = value
        try check(
            AudioObjectSetPropertyData(
                objectID,
                &address,
                0,
                nil,
                UInt32(MemoryLayout<UInt32>.size),
                &mutableValue
            ),
            operation: operation
        )
    }

    private static func writeFloat64Property(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope,
        value: Float64,
        operation: String
    ) throws {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var mutableValue = value
        try check(
            AudioObjectSetPropertyData(
                objectID,
                &address,
                0,
                nil,
                UInt32(MemoryLayout<Float64>.size),
                &mutableValue
            ),
            operation: operation
        )
    }

    private static func check(_ status: OSStatus, operation: String) throws {
        guard status == noErr else {
            throw CoreAudioTransportError.operationFailed(operation: operation, status: status)
        }
    }
}


// MARK: - E26 S7b2: Quiet Zone host for the profile session (class A: two mains plus one sub output)

/// Realtime contract (AGENTS.md section 4): everything here is control plane. The audio thread only runs the graph,
/// which calls `N60AncLaneFeedProcess` (allocation: none; synchronisation: wait-free mailboxes and atomics; latency:
/// none added; rates: any native rate; channels: five, programme L/R and the L/R/sub anti-noise sources; reset: the
/// feed is created disarmed with the graph and recreated, disarmed, by every session rebuild). Nothing arms it but
/// `setQuietZoneInjectAuthorised`, which the engine calls only for a live `LiveTreatmentArm`.
extension CoreAudioNChannelTransportSession: QuietZoneRuntimeHost {
    private var ancFeed: ProfileAncFeed? { unifiedGraphHost?.retainedResource as? ProfileAncFeed }

    /// True while this session's graph carries the Quiet Zone feed.
    var hostsQuietZone: Bool { ancFeed != nil }

    /// Applies `mutate` to the hosted actuators and republishes the graph (posted when only live values changed).
    @discardableResult
    private func updateHostedAnc(_ mutate: (inout UnifiedGraphAncActuators) -> Void) throws -> UnifiedGraphApplyResult {
        // Serialised end to end, so an older snapshot (say authorised) cannot reach the graph after a newer revoke.
        ancPublishLock.lock(); defer { ancPublishLock.unlock() }
        ancLock.lock()
        guard var anc = hostedAnc, var configuration = hostedConfiguration else {
            ancLock.unlock()
            throw LiveNChannelTransportError.configurationChangeRequiresRestart
        }
        let previous = anc
        mutate(&anc)
        hostedAnc = anc
        configuration.ancActuators = anc
        ancLock.unlock()
        do {
            return try republishGraph(configuration)
        } catch {
            // The graph still holds the old actuators, so the record must too (authorisation never gets ahead of it).
            ancLock.lock(); hostedAnc = previous; ancLock.unlock()
            throw error
        }
    }

    /// True when the next graph publish would let ANC_INJECT add anti-noise.
    var quietZoneInjectAuthorised: Bool {
        ancLock.lock(); defer { ancLock.unlock() }
        return hostedAnc?.authorised ?? false
    }

    /// Authorises or revokes ANC_INJECT (and ANC_CAPTURE) in the graph and arms or disarms the feed. This is the only
    /// path to authorisation and the engine calls it only while a `LiveTreatmentArm` is armed for this session. The
    /// authorisation is not a live parameter, so it is a faded graph publish. Revoking disarms the feed first (20 ms fade).
    func setQuietZoneInjectAuthorised(_ authorised: Bool) throws {
        ancAuthoriseLock.lock(); defer { ancAuthoriseLock.unlock() }
        guard let feed = ancFeed else { throw LiveNChannelTransportError.configurationChangeRequiresRestart }
        if authorised {
            // Already authorised and armed: a tonal update changes only the snapshot, never republishes the graph.
            ancLock.lock()
            let needsArm = ancFeedNeedsArm
            ancLock.unlock()
            if quietZoneInjectAuthorised, !needsArm { return }
            if !quietZoneInjectAuthorised { try updateHostedAnc { $0.authorised = true } }
            N60AncLaneFeedArm(feed.pointer)
            ancLock.lock(); ancFeedNeedsArm = false; ancLock.unlock()
        } else {
            N60AncLaneFeedDisarm(feed.pointer)
            N60AncLaneFeedReleaseLease(feed.pointer)
            do {
                try updateHostedAnc { $0.authorised = false }
            } catch {
                // The graph (and so the record) is still authorised; the feed is silent. Remember to arm it next time.
                ancLock.lock(); ancFeedNeedsArm = true; ancLock.unlock()
                throw error
            }
            ancLock.lock(); ancFeedNeedsArm = false; ancLock.unlock()
        }
    }

    /// Hands the tonal canceller's snapshot to the feed (single writer: the engine's control path).
    func setQuietZoneTonalSnapshot(_ snapshot: N60ActiveQuietZoneSnapshot) throws {
        guard let feed = ancFeed else { throw LiveNChannelTransportError.configurationChangeRequiresRestart }
        var copy = snapshot
        guard N60AncLaneFeedSetTonalSnapshot(feed.pointer, &copy) else {
            throw ActiveQuietZoneError.invalidConfiguration
        }
    }

    /// Feed counters for tests and diagnostics.
    func quietZoneFeedStatus() -> N60AncLaneFeedStatus? {
        guard let feed = ancFeed else { return nil }
        return N60AncLaneFeedGetStatus(feed.pointer)
    }

    @discardableResult
    func publishActiveQuietZoneGainRecord(_ record: N60ActiveQuietZoneGainRecord) -> UInt64 {
        ancFeed?.publishGainRecord(record) ?? 0
    }

    func popActiveQuietZoneTelemetry() -> N60ActiveQuietZoneTelemetryRecord? { ancFeed?.popTelemetry() }

    var activeQuietZoneMailboxStats: N60ActiveQuietZoneMailboxStats {
        ancFeed?.mailboxStats ?? N60ActiveQuietZoneMailboxStats()
    }

    /// Latches the 20 ms fade (any thread). The graph's own guards also trip on their own; `howlGuardTripCount`
    /// counts both, so `LiveTreatmentArm` disarms on either.
    func requestHowlTrip() {
        guard let feed = ancFeed else { return }
        N60AncLaneFeedDisarm(feed.pointer)
        ancLock.lock(); ancManualTrips &+= 1; ancLock.unlock()
    }

    /// Manual trips plus the graph guards' trips, the latter read by polling the newest snapshot (control thread, so
    /// a graph-guard trip is seen at the poll rate, not at once; the guard itself mutes within its own ramp).
    var howlGuardTripCount: UInt64 {
        let stageIds = (0..<UnifiedGraphAncActuators.hostFedActuatorCount).map {
            UnifiedGraphAncActuators.guardStageBase + UInt32($0)
        }
        let graphTrips = unifiedGraphHost?.guardTripCount(stageIds: stageIds) ?? 0
        ancLock.lock(); defer { ancLock.unlock() }
        return ancManualTrips &+ graphTrips
    }

    /// G20: a graph-guard trip newly seen since the last poll disarms the feed at once (20 ms fade), so the feed does not
    /// keep playing until the arm notices the count. Call from the lease keeper's poll (main actor).
    func pollQuietZoneGuards() {
        guard let feed = ancFeed else { return }
        let stageIds = (0..<UnifiedGraphAncActuators.hostFedActuatorCount).map {
            UnifiedGraphAncActuators.guardStageBase + UInt32($0)
        }
        let trips = unifiedGraphHost?.guardTripCount(stageIds: stageIds) ?? 0
        ancLock.lock()
        let fresh = trips > ancSeenGuardTrips
        ancSeenGuardTrips = trips
        ancLock.unlock()
        if fresh { N60AncLaneFeedDisarm(feed.pointer) }
    }

    /// Re-arms the graph guards (a live revision bump) so the anti-noise can fade back in.
    func rearmHowlGuard() {
        _ = try? updateHostedAnc { $0.rearmRevision = ($0.rearmRevision % 1_000_000) + 1 }
    }

    func renewActiveQuietZoneLease(seconds: Double) {
        ancFeed?.renewLease(seconds: seconds, sampleRate: outputFormat.sampleRate)
    }

    func releaseActiveQuietZoneLease() { ancFeed?.releaseLease() }

    func setFeedForwardLiveWeights(left: [Float], right: [Float]) -> Bool {
        ancFeed?.setFeedForwardWeights(left: left, right: right) ?? false
    }

    func armFeedForwardLive(gate: FeedForwardLiveArmGate.Inputs) -> UInt32? { ancFeed?.armFeedForward(gate: gate) }

    func setFeedForwardLiveEcho(_ payload: FeedForwardLiveEchoPayload?, timingFrames: UInt32) -> Bool {
        ancFeed?.setFeedForwardEcho(payload, timingFrames: timingFrames) ?? false
    }

    func disarmFeedForwardLive() { ancFeed?.disarmFeedForward() }

    @discardableResult
    func setFeedForwardLivePaused(_ paused: Bool) -> Bool { ancFeed?.setFeedForwardPaused(paused) ?? false }

    /// The feed has no separate reference-lost latch: losing the reference disarms the feed-forward filter.
    func markFeedForwardLiveReferenceLost() { disarmFeedForwardLive() }

    func feedForwardLiveStatus() -> N60FeedForwardLiveFeedStatus? { ancFeed?.feedForwardStatus() }

    func pushFeedForwardLiveReference(startIndex: UInt64, samples: [Float]) -> UInt64? {
        ancFeed?.pushFeedForwardReference(startIndex: startIndex, samples: samples)
    }

    var ambientReferenceSampleRate: Double { outputFormat.sampleRate }

    // MARK: Reference taps (E26 S7b2c, G26)

    func setAmbientReferenceDemand(_ enabled: Bool) { ancFeed?.setTapDemand(N60AncLaneFeedTapAmbient, enabled) }
    func ambientReferenceSnapshot() -> N60AmbientPlaybackReferenceSnapshot? { ancFeed?.ambientSnapshot() }
    func discardAmbientReferenceFrames() { ancFeed?.discardTap(N60AncLaneFeedTapAmbient) }

    func readAmbientReferenceFrames(maximumFrames: Int) -> [N60AmbientPlaybackReferenceFrame] {
        ancFeed?.readAmbientFrames(maximumFrames: maximumFrames) ?? []
    }

    func setActiveQuietZoneReferenceDemand(_ enabled: Bool) { ancFeed?.setTapDemand(N60AncLaneFeedTapQuietZone, enabled) }

    func activeQuietZoneReferenceSnapshot() -> N60ActiveQuietZoneReferenceSnapshot? { ancFeed?.quietZoneReferenceSnapshot() }

    func discardActiveQuietZoneReferenceFrames() { ancFeed?.discardTap(N60AncLaneFeedTapQuietZone) }

    func readActiveQuietZoneReferenceFrames(maximumFrames: Int) -> [N60ActiveQuietZoneReferenceFrame] {
        ancFeed?.readQuietZoneReferenceFrames(maximumFrames: maximumFrames) ?? []
    }

    var activeQuietZoneReferenceSampleRate: Double { outputFormat.sampleRate }

    func setSpeakerDriveDemand(_ enabled: Bool) { ancFeed?.setTapDemand(N60AncLaneFeedTapSpeakerDrive, enabled) }
    func speakerDriveSnapshot() -> N60SpeakerDriveSnapshot? { ancFeed?.speakerDriveSnapshot() }

    func readSpeakerDriveAnchors(maximum: Int) -> [N60SpeakerDriveAnchor] {
        ancFeed?.readSpeakerDriveAnchors(maximum: maximum) ?? []
    }

    func readSpeakerDriveFrames(maximumFrames: Int) -> [N60AmbientPlaybackReferenceFrame] {
        ancFeed?.readSpeakerDriveFrames(maximumFrames: maximumFrames) ?? []
    }
}
