#ifndef N60BinauralHeadphoneBridge_h
#define N60BinauralHeadphoneBridge_h

#include <CoreAudio/CoreAudio.h>
#include <math.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>

#include "N60ProgramTransport.h"
#include "N60AudioUnitLiveRackBridge.h"
#include "n60/block_meter.h"
#include "n60/head_tracked_binaural_runtime.h"
#include "n60/headphone_dsp.h"
#include "n60/loudness_capture.h"
#include "n60/protection.h"
#include "n60/graph.h"
#include "n60/host.h"
#include "../UnifiedGraph/N60GraphAudioUnitRack.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    bool enabled;
    float peakLeft;
    float peakRight;
    float rmsLeft;
    float rmsRight;
    uint64_t overRangeLeft;
    uint64_t overRangeRight;
} N60BinauralHeadphoneMeterSnapshot;

typedef struct {
    uint64_t captureCallbacks;
    uint64_t outputCallbacks;
    uint64_t renderedFrames;
    uint64_t renderFailures;
    uint64_t outputWriteFailures;
    uint64_t gatedOutputCallbacks;
    uint64_t gatedOutputFrames;
    bool outputGateOpen;
    uint64_t algorithmicLatencyFrames;
    N60ProgramTransportSnapshot transport;
    N60ProtectionTelemetry protection;
    N60HeadTrackedBinauralSnapshot headTracking;
    N60BinauralHeadphoneMeterSnapshot meter;
} N60BinauralHeadphoneBridgeSnapshot;

typedef struct N60BinauralHeadphoneBridge {
    N60ProgramTransport * _Nullable transport;
    N60HeadTrackedBinauralRuntime * _Nullable binauralRuntime;
    N60HeadphoneDSPRuntime * _Nullable headphoneRuntime;
    N60ProtectionRuntime * _Nullable protectionRuntime;
    // E23 K1c: the Audio Unit rack is the graph's EXTERNAL stage (after program EQ and dynamics, before the binaural
    // renderer). The adapter owns the processor copy and its scratch; the bridge only stores the block sample time.
    N60GraphAudioUnitRack * _Nullable graphRack;
    N60ProgramInputMap inputMap;
    N60BinauralProfileDescriptor binauralDescriptor;
    N60HeadphoneDSPSnapshot headphoneSnapshot;
    N60ProtectionSnapshot protectionSnapshot;
    float programGainLinear;

    // E6 S8b2d: optional libn60core graph (binaural matrix, headphone correction, protection)
    // that replaces the legacy per-frame binaural, headphone DSP and protection chain. Set only
    // by AttachGraph with IO stopped, so the callback only reads these. The graph is owned by
    // the caller (UnifiedGraphHost); the bridge owns only the planar scratch. Program gain is
    // applied while gathering, the master gain, fades and metering stay in this bridge.
    n60_graph * _Nullable unifiedGraph;
    float * _Nullable graphScratch;
    uint32_t graphMaxFrames;

    // E28 S6b: demand-gated capture of the program channels (Input) and the two ear signals (Output) for BS.1770-4
    // loudness. Created with the bridge; the output callback writes it only while the worker holds demand.
    N60LoudnessCapture * _Nullable loudnessCapture;

    uint32_t outputGateMinimumBufferedFrames;
    uint32_t startupFadeFrames;
    uint32_t startupFadeRemaining;
    // E6 S9c2: callback-owned shutdown ramp. The control plane requests a fade-out length once; the callback
    // latches it at the next block, ramps the output gain linearly to zero and raises the complete flag.
    uint32_t shutdownFadeTotal;
    uint32_t shutdownFadeRemaining;
    // E38 I6 fix: callback-owned processing-off hold, a reversible linear ramp to 0 (processing off, session kept
    // running) or back to 1, latched once per block from `processingOffHoldWanted`. Multiplies the per-frame gain.
    n60_host_ramp processingOffHoldRamp;
    bool processingOffHoldApplied;
    // E30 S5: callback-owned glide of the output gain (core ramp, 50 ms), so a volume change never steps. It jumps only
    // while the output is silent: before IO, at a reset, and when the output gate opens (the startup fade begins at 0).
    n60_host_ramp outputGainRamp;
    uint32_t outputGainRampFrames;

    _Atomic bool outputGateOpen;
    _Atomic uint32_t outputGainBits;
    _Atomic uint32_t shutdownFadeRequestFrames;
    _Atomic bool shutdownFadeComplete;
    _Atomic bool processingOffHoldWanted;
    _Atomic uint32_t processingOffHoldFadeFrames;
    _Atomic bool meteringDemand;
    _Atomic uint32_t meterPeakLeftBits;
    _Atomic uint32_t meterPeakRightBits;
    _Atomic uint32_t meterRMSLeftBits;
    _Atomic uint32_t meterRMSRightBits;
    _Atomic uint64_t meterOverRangeLeft;
    _Atomic uint64_t meterOverRangeRight;
    _Atomic uint64_t captureCallbacks;
    _Atomic uint64_t outputCallbacks;
    _Atomic uint64_t renderedFrames;
    _Atomic uint64_t renderFailures;
    _Atomic uint64_t outputWriteFailures;
    _Atomic uint64_t gatedOutputCallbacks;
    _Atomic uint64_t gatedOutputFrames;
} N60BinauralHeadphoneBridge;

static inline uint32_t N60BinauralHeadphoneFloatToBits(float value) {
    uint32_t bits = 0u;
    memcpy(&bits, &value, sizeof(bits));
    return bits;
}

static inline float N60BinauralHeadphoneBitsToFloat(uint32_t bits) {
    float value = 0.0f;
    memcpy(&value, &bits, sizeof(value));
    return value;
}

static inline void N60BinauralHeadphoneBridgeClearMeterPublication(
    N60BinauralHeadphoneBridge * _Nullable bridge
) {
    if (bridge == NULL) return;
    atomic_store_explicit(&bridge->meterPeakLeftBits, 0u, memory_order_relaxed);
    atomic_store_explicit(&bridge->meterPeakRightBits, 0u, memory_order_relaxed);
    atomic_store_explicit(&bridge->meterRMSLeftBits, 0u, memory_order_relaxed);
    atomic_store_explicit(&bridge->meterRMSRightBits, 0u, memory_order_relaxed);
    atomic_store_explicit(&bridge->meterOverRangeLeft, 0u, memory_order_relaxed);
    atomic_store_explicit(&bridge->meterOverRangeRight, 0u, memory_order_relaxed);
}

static inline float N60BinauralHeadphoneClampGain(float gain) {
    if (!isfinite(gain) || gain < 0.0f) return 0.0f;
    return gain > 1.0f ? 1.0f : gain;
}

static inline bool N60BinauralHeadphoneInputMapMatchesDescriptor(
    const N60ProgramInputMap * _Nullable inputMap,
    const N60BinauralProfileDescriptor * _Nullable descriptor
) {
    if (inputMap == NULL || descriptor == NULL || !inputMap->valid
        || !N60ProgramChannelLayoutIsValid(&descriptor->programLayout)
        || inputMap->canonicalLayout.channelCount != descriptor->programLayout.channelCount) {
        return false;
    }
    for (uint32_t channel = 0; channel < descriptor->programLayout.channelCount; ++channel) {
        if (inputMap->canonicalLayout.channels[channel]
            != descriptor->programLayout.channels[channel]) {
            return false;
        }
    }
    return true;
}

/// Control-plane creation only. The channel-major IR arrays contain exactly
/// `programLayout.channelCount * tapCount` samples per ear. All allocation,
/// FFT-kernel preparation and runtime reset happen here before callbacks start.
static inline N60BinauralHeadphoneBridge * _Nullable N60BinauralHeadphoneBridgeCreate(
    uint32_t transportCapacityFrames,
    N60ProgramInputMap inputMap,
    N60BinauralProfileDescriptor binauralDescriptor,
    const float * _Nonnull leftIRs,
    const float * _Nonnull rightIRs,
    N60HeadphoneDSPSnapshot headphoneSnapshot,
    N60ProtectionSnapshot protectionSnapshot,
    float programGainLinear,
    uint32_t outputGateMinimumBufferedFrames,
    uint32_t startupFadeFrames
) {
    if (transportCapacityFrames == 0u
        || outputGateMinimumBufferedFrames > transportCapacityFrames
        || leftIRs == NULL
        || rightIRs == NULL
        || !N60BinauralProfileDescriptorIsValid(
            &binauralDescriptor, N60_BINAURAL_MAX_TAPS
        )
        || !N60BinauralHeadphoneInputMapMatchesDescriptor(
            &inputMap, &binauralDescriptor
        )
        || !N60HeadphoneDSPSnapshotIsValid(&headphoneSnapshot)
        || !n60_rates_match(headphoneSnapshot.sampleRate, binauralDescriptor.sampleRate)
        || !N60ProtectionSnapshotIsValid(&protectionSnapshot)
        || !n60_rates_match(protectionSnapshot.sampleRate, binauralDescriptor.sampleRate)
        || !isfinite(programGainLinear) || programGainLinear < 0.0f || programGainLinear > 16.0f) {
        return NULL;
    }

    N60BinauralHeadphoneBridge * _Nullable bridge =
        (N60BinauralHeadphoneBridge *)calloc(1u, sizeof(N60BinauralHeadphoneBridge));
    if (bridge == NULL) return NULL;

    bridge->transport = N60ProgramTransportCreate(
        transportCapacityFrames, binauralDescriptor.programLayout
    );
    bridge->binauralRuntime = N60HeadTrackedBinauralRuntimeCreate(
        binauralDescriptor, leftIRs, rightIRs
    );
    bridge->headphoneRuntime = N60HeadphoneDSPRuntimeCreate();
    bridge->protectionRuntime = N60ProtectionRuntimeCreate();

    if (bridge->transport == NULL
        || bridge->binauralRuntime == NULL
        || bridge->headphoneRuntime == NULL
        || bridge->protectionRuntime == NULL
        || !N60HeadphoneDSPRuntimePrepare(
            bridge->headphoneRuntime, &headphoneSnapshot
        )) {
        N60ProgramTransportDestroy(bridge->transport);
        N60HeadTrackedBinauralRuntimeDestroy(bridge->binauralRuntime);
        N60HeadphoneDSPRuntimeDestroy(bridge->headphoneRuntime);
        N60ProtectionRuntimeDestroy(bridge->protectionRuntime);
        free(bridge);
        return NULL;
    }

    bridge->inputMap = inputMap;
    bridge->binauralDescriptor = binauralDescriptor;
    bridge->headphoneSnapshot = headphoneSnapshot;
    bridge->protectionSnapshot = protectionSnapshot;
    bridge->programGainLinear = programGainLinear;
    bridge->loudnessCapture = N60LoudnessCaptureCreate(
        binauralDescriptor.programLayout.channelCount, 2u, binauralDescriptor.sampleRate
    );
    bridge->outputGateMinimumBufferedFrames = outputGateMinimumBufferedFrames;
    bridge->startupFadeFrames = startupFadeFrames;
    bridge->startupFadeRemaining = 0u;
    atomic_store_explicit(
        &bridge->outputGateOpen,
        outputGateMinimumBufferedFrames == 0u,
        memory_order_relaxed
    );
    atomic_store_explicit(
        &bridge->outputGainBits,
        N60BinauralHeadphoneFloatToBits(1.0f),
        memory_order_relaxed
    );
    bridge->processingOffHoldRamp = (n60_host_ramp){ .currentGain = 1.0f, .startGain = 1.0f, .targetGain = 1.0f };
    bridge->outputGainRamp = bridge->processingOffHoldRamp;
    bridge->outputGainRampFrames = n60_host_gain_ramp_frames(binauralDescriptor.sampleRate);
    return bridge;
}

/// Control plane only, IO stopped. Routes the binaural, headphone and protection stages through
/// `graph` (ownership stays with the caller, who keeps it alive until after
/// N60BinauralHeadphoneBridgeDestroy). The graph must have one input lane per program channel
/// and at least two output lanes (the ears on lanes 0 and 1). `maxFrames` is its maxBlockFrames.
/// Pass a NULL graph to detach.
static inline bool N60BinauralHeadphoneBridgeAttachGraph(
    N60BinauralHeadphoneBridge * _Nonnull bridge,
    void * _Nullable graphHandle,
    uint32_t graphChannels,
    uint32_t maxFrames
) {
    n60_graph * _Nullable graph = (n60_graph *)graphHandle;
    if (bridge == NULL) return false;
    free(bridge->graphScratch);
    bridge->graphScratch = NULL;
    bridge->unifiedGraph = NULL;
    bridge->graphMaxFrames = 0u;
    if (graph == NULL) return true;
    const uint32_t programChannels = bridge->binauralDescriptor.programLayout.channelCount;
    if (graphChannels != programChannels
        || graphChannels < 2u
        || graphChannels > N60_GRAPH_MAX_CHANNELS
        || maxFrames == 0u) {
        return false;
    }
    // Planar input and output blocks side by side.
    float * const scratch = (float *)calloc((size_t)graphChannels * maxFrames * 2u, sizeof(float));
    if (scratch == NULL) return false;
    bridge->graphScratch = scratch;
    bridge->graphMaxFrames = maxFrames;
    bridge->unifiedGraph = graph;
    return true;
}

static inline void N60BinauralHeadphoneBridgeDestroy(
    N60BinauralHeadphoneBridge * _Nullable bridge
) {
    if (bridge == NULL) return;
    N60ProgramTransportDestroy(bridge->transport);
    N60HeadTrackedBinauralRuntimeDestroy(bridge->binauralRuntime);
    N60HeadphoneDSPRuntimeDestroy(bridge->headphoneRuntime);
    N60ProtectionRuntimeDestroy(bridge->protectionRuntime);
    // The adapter clears its graph callback first, so a graph that outlives the bridge never calls freed memory.
    N60GraphAudioUnitRackDestroy(bridge->graphRack);
    bridge->graphRack = NULL;
    free(bridge->graphScratch);
    N60LoudnessCaptureDestroy(bridge->loudnessCapture);
    bridge->loudnessCapture = NULL;
    bridge->graphScratch = NULL;
    bridge->unifiedGraph = NULL;
    bridge->transport = NULL;
    bridge->binauralRuntime = NULL;
    bridge->headphoneRuntime = NULL;
    bridge->protectionRuntime = NULL;
    free(bridge);
}

/// Control-plane reset only; producer and consumer callbacks must be stopped.
static inline bool N60BinauralHeadphoneBridgeReset(
    N60BinauralHeadphoneBridge * _Nonnull bridge
) {
    if (bridge == NULL
        || bridge->transport == NULL
        || bridge->binauralRuntime == NULL
        || bridge->headphoneRuntime == NULL
        || bridge->protectionRuntime == NULL
        || !N60HeadphoneDSPRuntimePrepare(
            bridge->headphoneRuntime, &bridge->headphoneSnapshot
        )) {
        return false;
    }
    N60ProgramTransportReset(bridge->transport);
    if (!N60HeadTrackedBinauralRuntimeReset(bridge->binauralRuntime)) return false;
    N60ProtectionRuntimeReset(bridge->protectionRuntime);
    bridge->startupFadeRemaining = 0u;
    bridge->shutdownFadeTotal = 0u;
    bridge->shutdownFadeRemaining = 0u;
    atomic_store_explicit(&bridge->shutdownFadeRequestFrames, 0u, memory_order_relaxed);
    atomic_store_explicit(&bridge->shutdownFadeComplete, false, memory_order_relaxed);
    n60_host_ramp_set(&bridge->outputGainRamp, N60BinauralHeadphoneBitsToFloat(atomic_load_explicit(&bridge->outputGainBits, memory_order_acquire)));
    // E38 I6 fix: the hold survives a reset at its wanted gain, with no ramp in progress.
    bridge->processingOffHoldApplied = atomic_load_explicit(&bridge->processingOffHoldWanted, memory_order_acquire);
    {
        const float held = bridge->processingOffHoldApplied ? 0.0f : 1.0f;
        bridge->processingOffHoldRamp = (n60_host_ramp){ .currentGain = held, .startGain = held, .targetGain = held };
    }
    atomic_store_explicit(
        &bridge->outputGateOpen,
        bridge->outputGateMinimumBufferedFrames == 0u,
        memory_order_release
    );
    atomic_store_explicit(&bridge->captureCallbacks, 0u, memory_order_relaxed);
    atomic_store_explicit(&bridge->outputCallbacks, 0u, memory_order_relaxed);
    atomic_store_explicit(&bridge->renderedFrames, 0u, memory_order_relaxed);
    atomic_store_explicit(&bridge->renderFailures, 0u, memory_order_relaxed);
    atomic_store_explicit(&bridge->outputWriteFailures, 0u, memory_order_relaxed);
    atomic_store_explicit(&bridge->gatedOutputCallbacks, 0u, memory_order_relaxed);
    atomic_store_explicit(&bridge->gatedOutputFrames, 0u, memory_order_relaxed);
    atomic_store_explicit(&bridge->meteringDemand, false, memory_order_release);
    N60BinauralHeadphoneBridgeClearMeterPublication(bridge);
    return true;
}

/// Control plane, IO stopped. Builds the rack adapter for `processor` (channels equal to the program's). The rack runs
/// only inside the graph, so it does nothing until N60BinauralHeadphoneBridgeBindRackToGraph.
static inline bool N60BinauralHeadphoneBridgeConfigureAudioUnitRack(
    N60BinauralHeadphoneBridge * _Nonnull bridge,
    N60AudioUnitLiveRackProcessor processor
) {
    if (bridge == NULL
        || bridge->transport == NULL
        || bridge->graphRack != NULL
        || !N60AudioUnitLiveRackProcessorIsValid(&processor)
        || processor.channelCount
            != bridge->binauralDescriptor.programLayout.channelCount) {
        return false;
    }
    bridge->graphRack = N60GraphAudioUnitRackCreate(&processor);
    return bridge->graphRack != NULL;
}

/// The rack's reported latency in frames (0 without a rack). The graph's EXTERNAL stage declares this, so it is
/// counted once, inside n60_graph_latency_frames.
static inline uint64_t N60BinauralHeadphoneBridgeRackLatencyFrames(
    const N60BinauralHeadphoneBridge * _Nullable bridge
) {
    return bridge != NULL ? N60GraphAudioUnitRackLatencyFrames(bridge->graphRack) : 0u;
}

/// Control plane, IO stopped. Registers the rack as `graph`'s EXTERNAL-stage callback over every program lane. The
/// graph must carry the EXTERNAL stage (UnifiedGraphSpec.insertingExternalRackStage) and outlive the bridge or be
/// unbound first. Binding the graph already bound is a no-op.
static inline bool N60BinauralHeadphoneBridgeBindRackToGraph(
    N60BinauralHeadphoneBridge * _Nonnull bridge,
    void * _Nonnull graphHandle
) {
    if (bridge == NULL || graphHandle == NULL || bridge->graphRack == NULL) return false;
    return N60GraphAudioUnitRackBind(bridge->graphRack, (n60_graph *)graphHandle);
}

/// Control plane. The callback glides to `gain` over N60_HOST_GAIN_RAMP_SECONDS (longer when it rises) from its next block (E30 S5). Allocation:
/// none. Synchronisation: one release store. A later value replaces the target; the glide continues from the gain reached.
static inline void N60BinauralHeadphoneBridgeSetOutputGain(
    N60BinauralHeadphoneBridge * _Nullable bridge,
    float gain
) {
    if (bridge == NULL) return;
    atomic_store_explicit(
        &bridge->outputGainBits,
        N60BinauralHeadphoneFloatToBits(N60BinauralHeadphoneClampGain(gain)),
        memory_order_release
    );
}

/// Control plane, ONLY before IO starts (the session initialiser): the first block renders at `gain`. It writes
/// callback-owned fields; `AudioDeviceStart` orders them before the first callback.
static inline void N60BinauralHeadphoneBridgeSetOutputGainImmediate(N60BinauralHeadphoneBridge * _Nonnull bridge, float gain) {
    N60BinauralHeadphoneBridgeSetOutputGain(bridge, gain);
    n60_host_ramp_set(&bridge->outputGainRamp, N60BinauralHeadphoneClampGain(gain));
}

/// Callback only, once per block after the shutdown fade latched: the glide heads for the wanted gain. During a shutdown
/// fade it may only go down, so the output never rises on its way to silence. `silent`: jump, the output starts from 0.
static inline void N60BinauralHeadphoneBridgeFollowOutputGain(N60BinauralHeadphoneBridge * _Nonnull bridge, bool silent) {
    const float wanted = N60BinauralHeadphoneBitsToFloat(atomic_load_explicit(&bridge->outputGainBits, memory_order_acquire));
    if (silent) {
        n60_host_ramp_set(&bridge->outputGainRamp, wanted);
        return;
    }
    const float reached = bridge->outputGainRamp.currentGain;
    n60_host_ramp_follow(
        &bridge->outputGainRamp, bridge->shutdownFadeTotal != 0u && wanted > reached ? reached : wanted,
        wanted > reached ? bridge->outputGainRampFrames * N60_HOST_GAIN_RISE_FACTOR : bridge->outputGainRampFrames);
}

static inline void N60BinauralHeadphoneBridgeSetMeteringDemand(
    N60BinauralHeadphoneBridge * _Nullable bridge, bool enabled
) {
    if (bridge == NULL) return;
    if (enabled) {
        N60BinauralHeadphoneBridgeClearMeterPublication(bridge);
        atomic_store_explicit(&bridge->meteringDemand, true, memory_order_release);
    } else {
        atomic_store_explicit(&bridge->meteringDemand, false, memory_order_release);
        N60BinauralHeadphoneBridgeClearMeterPublication(bridge);
    }
}

static inline N60BinauralHeadphoneMeterSnapshot N60BinauralHeadphoneBridgeGetMeterSnapshot(
    const N60BinauralHeadphoneBridge * _Nullable bridge
) {
    if (bridge == NULL) return (N60BinauralHeadphoneMeterSnapshot){0};
    return (N60BinauralHeadphoneMeterSnapshot){
        .enabled = atomic_load_explicit(&bridge->meteringDemand, memory_order_acquire),
        .peakLeft = N60BinauralHeadphoneBitsToFloat(atomic_load_explicit(&bridge->meterPeakLeftBits, memory_order_relaxed)),
        .peakRight = N60BinauralHeadphoneBitsToFloat(atomic_load_explicit(&bridge->meterPeakRightBits, memory_order_relaxed)),
        .rmsLeft = N60BinauralHeadphoneBitsToFloat(atomic_load_explicit(&bridge->meterRMSLeftBits, memory_order_relaxed)),
        .rmsRight = N60BinauralHeadphoneBitsToFloat(atomic_load_explicit(&bridge->meterRMSRightBits, memory_order_relaxed)),
        .overRangeLeft = atomic_load_explicit(&bridge->meterOverRangeLeft, memory_order_relaxed),
        .overRangeRight = atomic_load_explicit(&bridge->meterOverRangeRight, memory_order_relaxed),
    };
}

static inline bool N60BinauralHeadphoneBridgeCanPrepareTrackedGeneration(
    const N60BinauralHeadphoneBridge * _Nullable bridge
) {
    return bridge != NULL
        && bridge->binauralRuntime != NULL
        && N60HeadTrackedBinauralRuntimeCanPrepareGeneration(bridge->binauralRuntime);
}

static inline bool N60BinauralHeadphoneBridgePrepareTrackedGeneration(
    N60BinauralHeadphoneBridge * _Nonnull bridge,
    N60BinauralProfileDescriptor descriptor,
    const float * _Nonnull leftIRs,
    const float * _Nonnull rightIRs,
    N60HeadPose pose,
    uint32_t warmupFrames,
    uint32_t crossfadeFrames
) {
    if (bridge == NULL || bridge->binauralRuntime == NULL) return false;
    return N60HeadTrackedBinauralRuntimePrepareGeneration(
        bridge->binauralRuntime,
        descriptor,
        leftIRs,
        rightIRs,
        pose,
        warmupFrames,
        crossfadeFrames
    );
}

static inline uint64_t N60BinauralHeadphoneBridgeLatencyFrames(
    const N60BinauralHeadphoneBridge * _Nullable bridge
) {
    if (bridge == NULL || bridge->binauralRuntime == NULL) return 0u;
    const uint64_t correctionDelay = bridge->headphoneSnapshot.channels[0].delayFrames
        > bridge->headphoneSnapshot.channels[1].delayFrames
        ? bridge->headphoneSnapshot.channels[0].delayFrames
        : bridge->headphoneSnapshot.channels[1].delayFrames;
    if (bridge->unifiedGraph != NULL) {
        // The graph reports the rack (its EXTERNAL stage declares the rack's latency), binaural, headphone and
        // protection latency together, so nothing is added here.
        return (uint64_t)n60_graph_latency_frames(bridge->unifiedGraph);
    }
    return N60HeadTrackedBinauralRuntimeLatencyFrames(bridge->binauralRuntime)
        + correctionDelay
        + (uint64_t)N60ProtectionSnapshotLatencyFrames(&bridge->protectionSnapshot);
}

static inline N60BinauralHeadphoneBridgeSnapshot N60BinauralHeadphoneBridgeGetSnapshot(
    const N60BinauralHeadphoneBridge * _Nullable bridge
) {
    if (bridge == NULL) return (N60BinauralHeadphoneBridgeSnapshot){0};
    return (N60BinauralHeadphoneBridgeSnapshot){
        .captureCallbacks = atomic_load_explicit(&bridge->captureCallbacks, memory_order_relaxed),
        .outputCallbacks = atomic_load_explicit(&bridge->outputCallbacks, memory_order_relaxed),
        .renderedFrames = atomic_load_explicit(&bridge->renderedFrames, memory_order_relaxed),
        .renderFailures = atomic_load_explicit(&bridge->renderFailures, memory_order_relaxed),
        .outputWriteFailures = atomic_load_explicit(&bridge->outputWriteFailures, memory_order_relaxed),
        .gatedOutputCallbacks = atomic_load_explicit(
            &bridge->gatedOutputCallbacks, memory_order_relaxed
        ),
        .gatedOutputFrames = atomic_load_explicit(
            &bridge->gatedOutputFrames, memory_order_relaxed
        ),
        .outputGateOpen = atomic_load_explicit(&bridge->outputGateOpen, memory_order_acquire),
        .algorithmicLatencyFrames = N60BinauralHeadphoneBridgeLatencyFrames(bridge),
        .transport = N60ProgramTransportGetSnapshot(bridge->transport),
        .protection = N60ProtectionRuntimeTelemetry(bridge->protectionRuntime),
        .headTracking = N60HeadTrackedBinauralRuntimeGetSnapshot(bridge->binauralRuntime),
        .meter = N60BinauralHeadphoneBridgeGetMeterSnapshot(bridge),
    };
}

static inline void N60BinauralHeadphoneZeroOutput(
    AudioBufferList * _Nullable outputData
) {
    if (outputData == NULL) return;
    for (UInt32 bufferIndex = 0; bufferIndex < outputData->mNumberBuffers; ++bufferIndex) {
        AudioBuffer *buffer = &outputData->mBuffers[bufferIndex];
        if (buffer->mData != NULL && buffer->mDataByteSize > 0u) {
            memset(buffer->mData, 0, buffer->mDataByteSize);
        }
    }
}

static inline bool N60BinauralHeadphoneWriteStereoFrame(
    AudioBufferList * _Nonnull outputData,
    uint32_t frameIndex,
    float left,
    float right
) {
    if (outputData == NULL || !N60ProgramTransportZeroOutputFrame(outputData, frameIndex)) {
        return false;
    }
    return N60ProgramTransportWriteFlattenedSample(
        outputData, 0u, frameIndex, isfinite(left) ? left : 0.0f
    ) && N60ProgramTransportWriteFlattenedSample(
        outputData, 1u, frameIndex, isfinite(right) ? right : 0.0f
    );
}

static inline float N60BinauralHeadphoneNextOutputGain(
    N60BinauralHeadphoneBridge * _Nonnull bridge,
    float masterGain
) {
    if (bridge == NULL) return masterGain;
    // E38 I6 fix: the processing-off hold multiplies the master, startup and shutdown gains.
    masterGain *= n60_host_ramp_next(&bridge->processingOffHoldRamp);
    float shutdown = 1.0f;
    if (bridge->shutdownFadeTotal != 0u) {
        shutdown = (float)bridge->shutdownFadeRemaining / (float)bridge->shutdownFadeTotal;
        if (bridge->shutdownFadeRemaining > 0u) {
            bridge->shutdownFadeRemaining -= 1u;
            if (bridge->shutdownFadeRemaining == 0u) {
                atomic_store_explicit(&bridge->shutdownFadeComplete, true, memory_order_release);
            }
        }
    }
    if (bridge->startupFadeRemaining == 0u || bridge->startupFadeFrames == 0u) {
        return masterGain * shutdown;
    }
    const uint32_t completed = bridge->startupFadeFrames - bridge->startupFadeRemaining + 1u;
    const float fade = (float)completed / (float)bridge->startupFadeFrames;
    bridge->startupFadeRemaining -= 1u;
    return masterGain * fade * shutdown;
}

/// Callback only, once per block: latches a shutdown fade requested by the control plane.
static inline void N60BinauralHeadphoneBridgeLatchShutdownFade(N60BinauralHeadphoneBridge * _Nonnull bridge) {
    if (bridge->shutdownFadeTotal != 0u) return;
    const uint32_t request = atomic_load_explicit(&bridge->shutdownFadeRequestFrames, memory_order_acquire);
    if (request == 0u) return;
    bridge->shutdownFadeTotal = request;
    bridge->shutdownFadeRemaining = request;
}

/// Control plane. Asks the callback to ramp the output to silence over `frames` frames (E6 S9c2). Allocation:
/// none. Synchronisation: one release store; the callback latches it at the next block. Reset: Reset clears it.
static inline void N60BinauralHeadphoneBridgeRequestShutdownFade(N60BinauralHeadphoneBridge * _Nullable bridge, uint32_t frames) {
    if (bridge == NULL || frames == 0u) return;
    atomic_store_explicit(&bridge->shutdownFadeRequestFrames, frames, memory_order_release);
}

static inline bool N60BinauralHeadphoneBridgeShutdownFadeComplete(const N60BinauralHeadphoneBridge * _Nullable bridge) {
    return bridge != NULL && atomic_load_explicit(&bridge->shutdownFadeComplete, memory_order_acquire);
}

/// Callback only, once per block (E38 I6 fix): starts a hold ramp when the wanted state changed. A change during a
/// ramp starts from the gain reached, so the output never steps.
static inline void N60BinauralHeadphoneBridgeLatchProcessingOffHold(N60BinauralHeadphoneBridge * _Nonnull bridge) {
    const bool wanted = atomic_load_explicit(&bridge->processingOffHoldWanted, memory_order_acquire);
    if (wanted == bridge->processingOffHoldApplied) return;
    bridge->processingOffHoldApplied = wanted;
    n60_host_ramp * const ramp = &bridge->processingOffHoldRamp;
    const uint32_t frames = atomic_load_explicit(&bridge->processingOffHoldFadeFrames, memory_order_relaxed);
    ramp->startGain = ramp->currentGain;
    ramp->targetGain = wanted ? 0.0f : 1.0f;
    ramp->totalFrames = frames;
    ramp->remainingFrames = frames;
    if (frames == 0u) ramp->currentGain = ramp->targetGain;
}

/// Control plane (E38 I6 fix): processing off with the session kept running. `silenced` ramps the output to 0 over
/// `fadeFrames` (0: at the next block); false ramps back to 1. Allocation: none. Synchronisation: a relaxed store of
/// the length, then a release store of the wanted state; the callback latches both at its next block. Latency: one
/// block plus the fade. Any sample rate. Reset keeps the wanted state, with no ramp.
static inline void N60BinauralHeadphoneBridgeSetProcessingOffHold(
    N60BinauralHeadphoneBridge * _Nullable bridge, bool silenced, uint32_t fadeFrames
) {
    if (bridge == NULL) return;
    atomic_store_explicit(&bridge->processingOffHoldFadeFrames, fadeFrames, memory_order_relaxed);
    atomic_store_explicit(&bridge->processingOffHoldWanted, silenced, memory_order_release);
}

/// Control plane, ONLY before IO starts (the session initialiser): sets the hold at once, so a silent start renders no
/// block at full level. It writes callback-owned fields; `AudioDeviceStart` orders them before the first callback.
static inline void N60BinauralHeadphoneBridgeSetProcessingOffHoldImmediate(N60BinauralHeadphoneBridge * _Nonnull bridge, bool silenced) {
    atomic_store_explicit(&bridge->processingOffHoldFadeFrames, 0u, memory_order_relaxed);
    atomic_store_explicit(&bridge->processingOffHoldWanted, silenced, memory_order_release);
    bridge->processingOffHoldApplied = silenced;
    const float held = silenced ? 0.0f : 1.0f;
    bridge->processingOffHoldRamp = (n60_host_ramp){ .currentGain = held, .startGain = held, .targetGain = held };
}

static inline OSStatus N60BinauralHeadphoneCaptureIOProc(
    AudioDeviceID inDevice,
    const AudioTimeStamp * _Nonnull inNow,
    const AudioBufferList * _Nonnull inInputData,
    const AudioTimeStamp * _Nonnull inInputTime,
    AudioBufferList * _Nonnull outOutputData,
    const AudioTimeStamp * _Nonnull inOutputTime,
    void * _Nullable inClientData
) {
    (void)inDevice;
    (void)inNow;
    (void)inInputTime;
    (void)outOutputData;
    (void)inOutputTime;
    N60BinauralHeadphoneBridge *bridge = (N60BinauralHeadphoneBridge *)inClientData;
    if (bridge == NULL || bridge->transport == NULL || inInputData == NULL) return noErr;
    atomic_fetch_add_explicit(&bridge->captureCallbacks, 1u, memory_order_relaxed);
    (void)N60ProgramTransportCaptureBuffer(
        bridge->transport, &bridge->inputMap, inInputData
    );
    return noErr;
}

static inline OSStatus N60BinauralHeadphoneOutputIOProc(
    AudioDeviceID inDevice,
    const AudioTimeStamp * _Nonnull inNow,
    const AudioBufferList * _Nonnull inInputData,
    const AudioTimeStamp * _Nonnull inInputTime,
    AudioBufferList * _Nonnull outOutputData,
    const AudioTimeStamp * _Nonnull inOutputTime,
    void * _Nullable inClientData
) {
    (void)inDevice;
    (void)inNow;
    (void)inInputData;
    (void)inInputTime;

    N60BinauralHeadphoneBridge *bridge = (N60BinauralHeadphoneBridge *)inClientData;
    if (bridge == NULL
        || bridge->transport == NULL
        || bridge->binauralRuntime == NULL
        || bridge->headphoneRuntime == NULL
        || bridge->protectionRuntime == NULL
        || outOutputData == NULL) {
        return noErr;
    }
    atomic_fetch_add_explicit(&bridge->outputCallbacks, 1u, memory_order_relaxed);

    uint32_t frameCount = 0u;
    if (!N60ProgramTransportBufferFrameCount(outOutputData, 2u, &frameCount)) {
        N60BinauralHeadphoneZeroOutput(outOutputData);
        atomic_fetch_add_explicit(&bridge->outputWriteFailures, 1u, memory_order_relaxed);
        return noErr;
    }

    const N60ProgramTransportSnapshot before =
        N60ProgramTransportGetSnapshot(bridge->transport);
    if (!atomic_load_explicit(&bridge->outputGateOpen, memory_order_acquire)) {
        if (before.bufferedFrames >= bridge->outputGateMinimumBufferedFrames
            && before.bufferedFrames >= frameCount) {
            bridge->startupFadeRemaining = bridge->startupFadeFrames;
            N60BinauralHeadphoneBridgeFollowOutputGain(bridge, true);
            atomic_store_explicit(&bridge->outputGateOpen, true, memory_order_release);
        } else {
            N60BinauralHeadphoneZeroOutput(outOutputData);
            atomic_fetch_add_explicit(
                &bridge->gatedOutputCallbacks, 1u, memory_order_relaxed
            );
            atomic_fetch_add_explicit(
                &bridge->gatedOutputFrames, frameCount, memory_order_relaxed
            );
            return noErr;
        }
    }

    // Underrun: fade the available frames to zero rather than stepping into
    // dequeued silence, then re-arm the startup gate at the end.
    const uint32_t underrunAvailableFrames =
        before.bufferedFrames < frameCount ? (uint32_t)before.bufferedFrames : frameCount;
    const bool underrunFadeOut = underrunAvailableFrames < frameCount;
    const float underrunFadeStep = underrunFadeOut && underrunAvailableFrames > 0u
        ? 1.0f / (float)underrunAvailableFrames
        : 0.0f;
    float underrunFade = underrunFadeOut && underrunAvailableFrames == 0u ? 0.0f : 1.0f;

    N60BinauralHeadphoneBridgeLatchShutdownFade(bridge);
    N60BinauralHeadphoneBridgeFollowOutputGain(bridge, false);
    N60BinauralHeadphoneBridgeLatchProcessingOffHold(bridge);
    const bool meterDemand = atomic_load_explicit(
        &bridge->meteringDemand, memory_order_acquire
    );
    float meterPeakLeft = 0.0f;
    float meterPeakRight = 0.0f;
    double meterSquareLeft = 0.0;
    double meterSquareRight = 0.0;
    uint64_t meterOverLeft = 0u;
    uint64_t meterOverRight = 0u;
    N60ProtectionRuntimeBeginBuffer(bridge->protectionRuntime);
    N60HeadTrackedBinauralRuntimeBeginBuffer(bridge->binauralRuntime);

    const uint32_t programChannels =
        bridge->binauralDescriptor.programLayout.channelCount;
    // E28 S6b: loudness capture for this block (frames == 0 without demand).
    N60LoudnessCapture * const loudness = bridge->loudnessCapture;
    const N60LoudnessCaptureBlock loudnessBlock = N60LoudnessCaptureBeginBlock(loudness, frameCount);

    // E6 S8b2d graph path: gather the block's program input (with the program gain) into planar
    // scratch and render the whole block through libn60core; the per-frame loop below then only
    // applies the master gain, fades, metering and the write. The graph is attached before IO
    // starts, so this decision is stable per session.
    n60_graph * const graph = bridge->unifiedGraph;
    float * const graphPlanes = bridge->graphScratch;
    const bool graphActive = graph != NULL && graphPlanes != NULL
        && frameCount <= bridge->graphMaxFrames;
    if (graph != NULL && !graphActive) {
        // A block larger than the graph was sized for: silence, never a mixed render.
        N60BinauralHeadphoneZeroOutput(outOutputData);
        atomic_fetch_add_explicit(&bridge->renderFailures, 1u, memory_order_relaxed);
        N60ProgramTransportFrame discarded = {0};
        for (uint32_t frameIndex = 0; frameIndex < underrunAvailableFrames; ++frameIndex) {
            (void)N60ProgramTransportDequeueFrame(bridge->transport, &discarded);
        }
        return noErr;
    }
    bool graphRendered = false;
    const float *graphLeft = NULL;
    const float *graphRight = NULL;
    if (graphActive) {
        const size_t stride = bridge->graphMaxFrames;
        float * const planarIn = graphPlanes;
        float * const planarOut = graphPlanes + (size_t)programChannels * stride;
        for (uint32_t frameIndex = 0; frameIndex < frameCount; ++frameIndex) {
            N60ProgramTransportFrame gathered = {0};
            const float *source = gathered.channels;
            (void)N60ProgramTransportDequeueFrame(bridge->transport, &gathered);
            for (uint32_t channel = 0; channel < programChannels; ++channel) {
                gathered.channels[channel] *= bridge->programGainLinear;
            }
            for (uint32_t channel = 0; channel < programChannels; ++channel) {
                planarIn[channel * stride + frameIndex] = source[channel];
            }
            if (loudnessBlock.frames != 0u) N60LoudnessCaptureWriteInput(loudness, loudnessBlock, frameIndex, source);
        }
        const float *inPointers[N60_GRAPH_MAX_CHANNELS];
        float *outPointers[N60_GRAPH_MAX_CHANNELS];
        for (uint32_t channel = 0; channel < programChannels; ++channel) {
            inPointers[channel] = planarIn + channel * stride;
            outPointers[channel] = planarOut + channel * stride;
        }
        // E23 K1c: the rack runs inside the graph's EXTERNAL stage; it reads this block's host sample time.
        if (bridge->graphRack != NULL) {
            N60GraphAudioUnitRackSetBlockSampleTime(
                bridge->graphRack,
                inOutputTime != NULL && (inOutputTime->mFlags & kAudioTimeStampSampleTimeValid) != 0
                    ? inOutputTime->mSampleTime
                    : 0.0
            );
        }
        graphRendered = n60_graph_process(graph, inPointers, outPointers, frameCount)
            == N60_STATUS_OK;
        graphLeft = planarOut;
        graphRight = planarOut + stride;
        if (!graphRendered) {
            // Counted once per failed block; every frame of it is silence.
            atomic_fetch_add_explicit(&bridge->renderFailures, 1u, memory_order_relaxed);
        }
    }

    for (uint32_t frameIndex = 0; frameIndex < frameCount; ++frameIndex) {
        if (graphActive) {
            float left = graphRendered && isfinite(graphLeft[frameIndex]) ? graphLeft[frameIndex] : 0.0f;
            float right = graphRendered && isfinite(graphRight[frameIndex]) ? graphRight[frameIndex] : 0.0f;
            float gain = N60BinauralHeadphoneNextOutputGain(bridge, n60_host_ramp_next(&bridge->outputGainRamp));
            if (underrunFadeOut) {
                gain *= frameIndex < underrunAvailableFrames ? underrunFade : 0.0f;
                underrunFade -= underrunFadeStep;
                if (underrunFade < 0.0f) underrunFade = 0.0f;
            }
            left *= gain;
            right *= gain;
            if (loudnessBlock.frames != 0u) {
                const float ears[2] = { left, right };
                N60LoudnessCaptureWriteOutput(loudness, loudnessBlock, frameIndex, ears);
            }
            if (meterDemand) {
                n60_block_meter_add(&meterPeakLeft, &meterSquareLeft, &meterOverLeft, left);
                n60_block_meter_add(&meterPeakRight, &meterSquareRight, &meterOverRight, right);
            }
            if (!N60BinauralHeadphoneWriteStereoFrame(outOutputData, frameIndex, left, right)) {
                N60BinauralHeadphoneZeroOutput(outOutputData);
                atomic_fetch_add_explicit(&bridge->outputWriteFailures, 1u, memory_order_relaxed);
                return noErr;
            }
            atomic_fetch_add_explicit(&bridge->renderedFrames, 1u, memory_order_relaxed);
            continue;
        }
        N60ProgramTransportFrame program = {0};
        (void)N60ProgramTransportDequeueFrame(
            bridge->transport,
            &program
        );
        for (uint32_t channel = 0;
             channel < programChannels;
             ++channel) {
            program.channels[channel] *=
                bridge->programGainLinear;
        }

        if (loudnessBlock.frames != 0u) {
            N60LoudnessCaptureWriteInput(loudness, loudnessBlock, frameIndex, program.channels);
        }

        float left = 0.0f;
        float right = 0.0f;
        bool rendered = N60HeadTrackedBinauralRuntimeProcessFrame(
            bridge->binauralRuntime,
            program.channels,
            bridge->binauralDescriptor.programLayout.channelCount,
            &left,
            &right
        );
        if (rendered) {
            float correctedLeft = 0.0f;
            float correctedRight = 0.0f;
            rendered = N60HeadphoneDSPProcessStereoFrame(
                bridge->headphoneRuntime,
                &bridge->headphoneSnapshot,
                left,
                right,
                &correctedLeft,
                &correctedRight
            );
            left = correctedLeft;
            right = correctedRight;
        }
        if (!rendered) {
            left = 0.0f;
            right = 0.0f;
            atomic_fetch_add_explicit(
                &bridge->renderFailures, 1u, memory_order_relaxed
            );
        }

        N60ProtectionProcessStereoFrame(
            bridge->protectionRuntime, &bridge->protectionSnapshot, &left, &right
        );
        float gain = N60BinauralHeadphoneNextOutputGain(bridge, n60_host_ramp_next(&bridge->outputGainRamp));
        if (underrunFadeOut) {
            gain *= frameIndex < underrunAvailableFrames ? underrunFade : 0.0f;
            underrunFade -= underrunFadeStep;
            if (underrunFade < 0.0f) underrunFade = 0.0f;
        }
        left *= gain;
        right *= gain;
        if (loudnessBlock.frames != 0u) {
            const float ears[2] = { left, right };
            N60LoudnessCaptureWriteOutput(loudness, loudnessBlock, frameIndex, ears);
        }
        if (meterDemand) {
            n60_block_meter_add(&meterPeakLeft, &meterSquareLeft, &meterOverLeft, left);
            n60_block_meter_add(&meterPeakRight, &meterSquareRight, &meterOverRight, right);
        }

        if (!N60BinauralHeadphoneWriteStereoFrame(
                outOutputData, frameIndex, left, right)) {
            N60BinauralHeadphoneZeroOutput(outOutputData);
            atomic_fetch_add_explicit(
                &bridge->outputWriteFailures, 1u, memory_order_relaxed
            );
            return noErr;
        }
        atomic_fetch_add_explicit(&bridge->renderedFrames, 1u, memory_order_relaxed);
    }
    if (loudnessBlock.frames != 0u) N60LoudnessCaptureCommit(loudness, loudnessBlock);
    if (meterDemand && frameCount > 0u) {
        atomic_store_explicit(&bridge->meterPeakLeftBits, N60BinauralHeadphoneFloatToBits(meterPeakLeft), memory_order_relaxed);
        atomic_store_explicit(&bridge->meterPeakRightBits, N60BinauralHeadphoneFloatToBits(meterPeakRight), memory_order_relaxed);
        atomic_store_explicit(&bridge->meterRMSLeftBits, N60BinauralHeadphoneFloatToBits(n60_block_meter_rms(meterSquareLeft, frameCount)), memory_order_relaxed);
        atomic_store_explicit(&bridge->meterRMSRightBits, N60BinauralHeadphoneFloatToBits(n60_block_meter_rms(meterSquareRight, frameCount)), memory_order_relaxed);
        atomic_fetch_add_explicit(&bridge->meterOverRangeLeft, meterOverLeft, memory_order_relaxed);
        atomic_fetch_add_explicit(&bridge->meterOverRangeRight, meterOverRight, memory_order_relaxed);
    }
    if (underrunFadeOut) {
        atomic_store_explicit(&bridge->outputGateOpen, false, memory_order_release);
        bridge->startupFadeRemaining = bridge->startupFadeFrames;
    }
    return noErr;
}

#ifdef __cplusplus
}
#endif

#endif
