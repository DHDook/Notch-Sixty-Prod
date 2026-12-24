#ifndef N60LiveNChannelBridge_h
#define N60LiveNChannelBridge_h

#include <CoreAudio/CoreAudio.h>
#include <math.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>

#include "n60/graph.h"
#include "n60/host.h"
#include "n60/stereo_copy.h"

#include "n60/adaptive_sample_rate.h"
#include "n60/block_meter.h"
#include "n60/clock.h"
#include "../CoreAudio/N60HostTime.h"
#include "N60AudioUnitLiveRackBridge.h"
#include "n60/live_nchannel_render_graph.h"
#include "n60/convolution.h"
#include "n60/loudness_capture.h"
#include "N60ProgramTransport.h"

// The core program FIR (n60/program_fir.h) does not see the app convolver; its sizes must stay equal.
_Static_assert(N60_PROGRAM_FIR_PARTITION_FRAMES == N60_CONVOLUTION_PARTITION_FRAMES, "program FIR partition size");
_Static_assert(N60_PROGRAM_FIR_FFT_SIZE == N60_CONVOLUTION_FFT_SIZE, "program FIR FFT size");

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    bool enabled;
    uint32_t programChannelCount;
    uint32_t physicalChannelCount;
    float programPeak[N60_MAX_PROGRAM_CHANNELS];
    float programRMS[N60_MAX_PROGRAM_CHANNELS];
    uint64_t programOverRangeSamples[N60_MAX_PROGRAM_CHANNELS];
    float physicalPeak[N60_LIVE_MAX_PHYSICAL_CHANNELS];
    float physicalRMS[N60_LIVE_MAX_PHYSICAL_CHANNELS];
    uint64_t physicalOverRangeSamples[N60_LIVE_MAX_PHYSICAL_CHANNELS];
} N60LiveNChannelMeterSnapshot;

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
    bool adaptiveSampleRateEnabled;
    N60AdaptiveSRCSnapshot adaptiveSampleRate;
    uint64_t adaptiveTransportLatencyFrames;
    /// E37 S2b: set (with adaptiveSampleRateEnabled) when the clock core runs the rate conversion; the legacy
    /// adaptiveSampleRate struct is then zero and adaptiveTransportLatencyFrames is n60_satellite_latency_frames.
    bool clockSyncEnabled;
    n60_satellite_status clock;
    double clockInputRate;
    double clockOutputRate;
    uint32_t clockTargetFrames;
    uint64_t safetyLimiterEngagedSamples;
    N60LiveNChannelMeterSnapshot meter;
    /// E21 S12 part 2 (G35): the core host's block, fault and deadline counters.
    n60_host_stats hostStats;
} N60LiveNChannelBridgeSnapshot;

/// Final per-physical-channel safety limiter for the semantic path, which has
/// no dynamics/protection stage of its own. Summed redirected bass, the +10 dB
/// LFE playback gain, calibration boosts and room treatment can all exceed
/// full scale; this guarantees no output sample exceeds -0.3 dBFS. Instant
/// attack (no look-ahead, no added latency), exponential release.
#define N60_LIVE_SAFETY_LIMITER_CEILING 0.966f
#define N60_LIVE_SAFETY_LIMITER_RELEASE_SECONDS 0.100

typedef struct N60LiveNChannelBridge {
    N60ProgramTransport * _Nullable transport;
    N60AdaptiveSRC * _Nullable adaptiveSRC;
    /// E37 S2b: the multi-DAC clock core in program mode, instead of adaptiveSRC (behind e37.clock-sync). The capture
    /// IOProc is its master, the output IOProc its satellite. Written by the control plane before IO starts.
    n60_satellite * _Nullable clockSync;
    double clockInputRate;
    double clockOutputRate;
    uint32_t clockTargetFrames;
    float * _Nullable adaptiveCaptureScratch;
    float * _Nullable adaptiveOutputScratch;
    N60AudioUnitLiveRackProcessor audioUnitRack;
    float * _Nullable audioUnitRackScratch;
    N60ProgramInputMap inputMap;
    N60LiveNChannelRenderGraph graph;

    // E6 S8b2b: optional libn60core graph that replaces the per-frame lane and bass-management
    // render for the whole session. Attached by the control plane while IO is stopped and never
    // changed afterwards, so the callback only reads these. The graph is owned by the caller
    // (UnifiedGraphHost); the bridge owns only the planar scratch. Channels 0..<program are the
    // program lanes, program..<graphChannels the sub lanes (fed silence).
    n60_graph * _Nullable unifiedGraph;
    float * _Nullable graphScratch;
    uint32_t graphChannels;
    uint32_t graphMaxFrames;
    // E21 S12 (G33): the core host (n60_host_process) runs the graph, the master, startup, shutdown and underrun gain.
    // Initialised by AttachGraph and Reset; the callback is its only writer. Adds no latency; rate-free except the
    // deadline budget; the deadline timing covers n60_host_process only (gather and map are outside it).
    n60_host host;

    // E28 S6b: demand-gated capture of the program channels (Input) and the same roles after the render (Output) for
    // BS.1770-4 loudness. Created with the bridge, written by the output callback only while the worker holds demand.
    N60LoudnessCapture * _Nullable loudnessCapture;
    // E9 S10: physical channels of the driven subwoofer feeds, appended after the program roles in the Output plane.
    uint32_t loudnessSubFeedCount;
    uint32_t loudnessSubFeedPhysical[N60_LOUDNESS_CAPTURE_MAX_SUB_FEEDS];

    uint32_t outputGateMinimumBufferedFrames;
    uint32_t startupFadeFrames;
    uint32_t startupFadeRemaining;
    // E6 S9c2: callback-owned shutdown ramp. The control plane requests a fade-out length once; the callback
    // latches it at the next block, ramps the output gain linearly to zero and raises the complete flag.
    uint32_t shutdownFadeTotal;
    uint32_t shutdownFadeRemaining;
    // E38 I6 fix: the shutdown fade starts from the processing-off hold gain, so a silent session stays silent.
    float shutdownFadeStartGain;
    // E38 I6 fix: callback-owned processing-off hold. A reversible linear ramp to 0 (processing off, session kept
    // running) or back to 1, latched once per block from `processingOffHoldWanted`; the host applies it as the block's
    // transition gain on every graph lane.
    n60_host_ramp processingOffHoldRamp;
    bool processingOffHoldApplied;
    // E30 S5: callback-owned glide of the output gain (core ramp, 50 ms), so a volume change never steps. It jumps only
    // while the output is silent: before IO, at a reset, and when the output gate opens (the startup fade begins at 0).
    n60_host_ramp outputGainRamp;
    uint32_t outputGainRampFrames;
    float safetyLimiterGain[N60_LIVE_MAX_PHYSICAL_CHANNELS];
    float safetyLimiterReleaseAlpha;

    _Atomic bool outputGateOpen;
    _Atomic uint64_t safetyLimiterEngagedSamples;
    _Atomic uint32_t outputGainBits;
    _Atomic uint32_t shutdownFadeRequestFrames;
    _Atomic bool shutdownFadeComplete;
    _Atomic bool processingOffHoldWanted;
    _Atomic uint32_t processingOffHoldFadeFrames;
    _Atomic bool meteringDemand;
    _Atomic uint32_t meterProgramPeakBits[N60_MAX_PROGRAM_CHANNELS];
    _Atomic uint32_t meterProgramRMSBits[N60_MAX_PROGRAM_CHANNELS];
    _Atomic uint64_t meterProgramOverRangeSamples[N60_MAX_PROGRAM_CHANNELS];
    _Atomic uint32_t meterPhysicalPeakBits[N60_LIVE_MAX_PHYSICAL_CHANNELS];
    _Atomic uint32_t meterPhysicalRMSBits[N60_LIVE_MAX_PHYSICAL_CHANNELS];
    _Atomic uint64_t meterPhysicalOverRangeSamples[N60_LIVE_MAX_PHYSICAL_CHANNELS];
    _Atomic uint64_t captureCallbacks;
    _Atomic uint64_t outputCallbacks;
    _Atomic uint64_t renderedFrames;
    _Atomic uint64_t renderFailures;
    _Atomic uint64_t outputWriteFailures;
    _Atomic uint64_t gatedOutputCallbacks;
    _Atomic uint64_t gatedOutputFrames;
    /* E26 S7b2c: optional per-callback host-time sink (the output buffer's host time), called on the audio thread before
       the graph runs. Set from the control thread with N60LiveNChannelBridgeSetHostTimeSink; the context is stored
       before the function so the audio thread never sees a function without its context. */
    _Atomic(void * _Nullable) hostTimeSinkContext;
    _Atomic(void * _Nullable) hostTimeSinkFunction;
} N60LiveNChannelBridge;

typedef void (*N60LiveNChannelHostTimeSinkFunction)(void * _Nullable context, uint64_t hostTime);

static inline uint32_t N60LiveNChannelFloatToBits(float value) {
    uint32_t bits = 0u;
    memcpy(&bits, &value, sizeof(bits));
    return bits;
}

static inline float N60LiveNChannelBitsToFloat(uint32_t bits) {
    float value = 0.0f;
    memcpy(&value, &bits, sizeof(value));
    return value;
}

static inline void N60LiveNChannelBridgeClearMeterPublication(
    N60LiveNChannelBridge * _Nullable bridge
) {
    if (bridge == NULL) return;
    for (uint32_t channel = 0; channel < N60_MAX_PROGRAM_CHANNELS; ++channel) {
        atomic_store_explicit(&bridge->meterProgramPeakBits[channel], 0u, memory_order_relaxed);
        atomic_store_explicit(&bridge->meterProgramRMSBits[channel], 0u, memory_order_relaxed);
        atomic_store_explicit(&bridge->meterProgramOverRangeSamples[channel], 0u, memory_order_relaxed);
    }
    for (uint32_t physical = 0; physical < N60_LIVE_MAX_PHYSICAL_CHANNELS; ++physical) {
        atomic_store_explicit(&bridge->meterPhysicalPeakBits[physical], 0u, memory_order_relaxed);
        atomic_store_explicit(&bridge->meterPhysicalRMSBits[physical], 0u, memory_order_relaxed);
        atomic_store_explicit(&bridge->meterPhysicalOverRangeSamples[physical], 0u, memory_order_relaxed);
    }
}

static inline float N60LiveNChannelClampOutputGain(float gain) {
    if (!isfinite(gain) || gain < 0.0f) return 0.0f;
    return gain > 1.0f ? 1.0f : gain;
}

static inline bool N60LiveNChannelInputMapMatchesGraph(
    const N60ProgramInputMap * _Nullable inputMap,
    const N60LiveNChannelRenderGraph * _Nullable graph
) {
    return inputMap != NULL
        && graph != NULL
        && inputMap->valid
        && N60LiveNChannelLayoutsEqual(&inputMap->canonicalLayout, &graph->programLayout);
}

/// Control-plane creation. The returned bridge is an opt-in live N-channel
/// callback engine; PR61 does not replace the shipping stereo bridge by default.
static inline N60LiveNChannelBridge * _Nullable N60LiveNChannelBridgeCreateFromGraph(
    uint32_t transportCapacityFrames,
    N60ProgramInputMap inputMap,
    const N60LiveNChannelRenderGraph * _Nonnull graph,
    uint32_t outputGateMinimumBufferedFrames,
    uint32_t startupFadeFrames
) {
    if (transportCapacityFrames == 0u
        || outputGateMinimumBufferedFrames > transportCapacityFrames
        || !N60LiveNChannelRenderGraphIsValid(graph)
        || !N60LiveNChannelInputMapMatchesGraph(&inputMap, graph)) {
        return NULL;
    }

    N60LiveNChannelBridge * _Nullable bridge =
        (N60LiveNChannelBridge *)calloc(1u, sizeof(N60LiveNChannelBridge));
    if (bridge == NULL) return NULL;

    bridge->transport = N60ProgramTransportCreate(
        transportCapacityFrames,
        graph->programLayout
    );
    if (bridge->transport == NULL) {
        free(bridge);
        return NULL;
    }

    bridge->inputMap = inputMap;
    bridge->graph = *graph;
    // Output loudness needs each program role mapped to physical channels. A routed session has lanes: it measures the
    // roles whose speaker lanes the plan names (E28 S9) and has no Output when none do and it has no sub lane.
    // E9 S10: driven subwoofer feeds (legacy kernel subs, or 5 to 8 graph subs) follow the program roles. A routed
    // session's sub-sourced lanes are its sub feeds (E9 S10b). A routed plan with only sub lanes still has an Output plane
    // (silent roles plus the feeds), and a lane shared by a program and a sub speaker counts as both (E9 S8, G31).
    bridge->loudnessSubFeedCount = 0u;
    for (uint32_t lane = 0; lane < graph->outputMap.routedLaneCount
         && bridge->loudnessSubFeedCount < N60_LOUDNESS_CAPTURE_MAX_SUB_FEEDS; ++lane) {
        if (graph->outputMap.routedLaneIsSub[lane] == 0u) continue;
        if (graph->outputMap.physicalChannelForRoutedLane[lane] == N60_LIVE_PHYSICAL_CHANNEL_UNMAPPED) continue;
        bridge->loudnessSubFeedPhysical[bridge->loudnessSubFeedCount++] = graph->outputMap.physicalChannelForRoutedLane[lane];
    }
    if (graph->outputMap.routedLaneCount == 0u) {
        const uint32_t legacySubs = graph->outputMap.bassManagementEnabled ? graph->outputMap.subwooferCount : 0u;
        for (uint32_t sub = 0; sub < legacySubs && sub < N60_MAX_SUBWOOFER_OUTPUTS
             && bridge->loudnessSubFeedCount < N60_LOUDNESS_CAPTURE_MAX_SUB_FEEDS; ++sub) {
            const uint32_t target = graph->outputMap.physicalChannelForSubwoofer[sub];
            if (target == N60_LIVE_PHYSICAL_CHANNEL_UNMAPPED) continue;
            bridge->loudnessSubFeedPhysical[bridge->loudnessSubFeedCount++] = target;
        }
        for (uint32_t sub = 0; sub < graph->outputMap.graphSubLaneCount && sub < N60_LIVE_MAX_GRAPH_SUBWOOFERS
             && bridge->loudnessSubFeedCount < N60_LOUDNESS_CAPTURE_MAX_SUB_FEEDS; ++sub) {
            const uint32_t target = graph->outputMap.physicalChannelForGraphSub[sub];
            if (target == N60_LIVE_PHYSICAL_CHANNEL_UNMAPPED) continue;
            bridge->loudnessSubFeedPhysical[bridge->loudnessSubFeedCount++] = target;
        }
    }
    bridge->loudnessCapture = N60LoudnessCaptureCreate(
        graph->programLayout.channelCount,
        (graph->outputMap.routedLaneCount == 0u
            || N60LiveNChannelOutputMapRoutedHasProgramLane(&graph->outputMap)
            || bridge->loudnessSubFeedCount > 0u)
            ? graph->programLayout.channelCount + bridge->loudnessSubFeedCount : 0u,
        graph->sampleRate
    );
    bridge->outputGateMinimumBufferedFrames = outputGateMinimumBufferedFrames;
    bridge->startupFadeFrames = startupFadeFrames;
    bridge->startupFadeRemaining = 0u;
    for (uint32_t physical = 0; physical < N60_LIVE_MAX_PHYSICAL_CHANNELS; ++physical) {
        bridge->safetyLimiterGain[physical] = 1.0f;
    }
    bridge->safetyLimiterReleaseAlpha = n60_release_alpha(
        N60_LIVE_SAFETY_LIMITER_RELEASE_SECONDS, graph->sampleRate
    );
    atomic_store_explicit(
        &bridge->outputGateOpen,
        outputGateMinimumBufferedFrames == 0u,
        memory_order_relaxed
    );
    atomic_store_explicit(
        &bridge->outputGainBits,
        N60LiveNChannelFloatToBits(1.0f),
        memory_order_relaxed
    );
    bridge->processingOffHoldRamp = (n60_host_ramp){ .currentGain = 1.0f, .startGain = 1.0f, .targetGain = 1.0f };
    bridge->outputGainRamp = bridge->processingOffHoldRamp;
    bridge->outputGainRampFrames = n60_host_gain_ramp_frames(graph->sampleRate);
    bridge->processingOffHoldApplied = false;
    bridge->shutdownFadeStartGain = 1.0f;
    return bridge;
}

/// By-value form kept for C harnesses and tests that already hold the graph (about 73 KB) on their stack. Production
/// callers use `N60LiveNChannelBridgeCreateFromGraph` with a heap-held graph (E23 G115).
static inline N60LiveNChannelBridge * _Nullable N60LiveNChannelBridgeCreate(
    uint32_t transportCapacityFrames,
    N60ProgramInputMap inputMap,
    N60LiveNChannelRenderGraph graph,
    uint32_t outputGateMinimumBufferedFrames,
    uint32_t startupFadeFrames
) {
    return N60LiveNChannelBridgeCreateFromGraph(
        transportCapacityFrames, inputMap, &graph, outputGateMinimumBufferedFrames, startupFadeFrames);
}

/// Control-plane only; callbacks must not be running.
///
/// Installs one sparse Speaker Optimizer FIR stage into the already-created
/// semantic bridge: records the FIR in the render graph state (declared latency and lane compensation). The FIR itself runs
/// in the unified graph. Failure leaves the prior graph state.
static inline bool N60LiveNChannelBridgeConfigureProgramFIR(
    N60LiveNChannelBridge * _Nonnull bridge,
    uint32_t activeChannelMask,
    const float * _Nonnull taps,
    uint32_t tapCount,
    uint32_t declaredLatencyFrames
) {
    if (bridge == NULL
        || taps == NULL
        || bridge->graph.programFIREnabled
        || bridge->graph.programLayout.channelCount == 0u) {
        return false;
    }

    const uint32_t activeCount =
        N60ProgramFIRPopCount(activeChannelMask);
    const uint32_t partitionCount =
        (tapCount + N60_CONVOLUTION_PARTITION_FRAMES - 1u)
        / N60_CONVOLUTION_PARTITION_FRAMES;
    N60ProgramFIRProgramInfo info = {
        .prepared = true,
        .channelCount = bridge->graph.programLayout.channelCount,
        .activeChannelMask = activeChannelMask,
        .activeChannelCount = activeCount,
        .tapCount = tapCount,
        .partitionCount = partitionCount,
        .engineLatencyFrames = N60_CONVOLUTION_PARTITION_FRAMES,
        .declaredLatencyFrames = declaredLatencyFrames,
        .kernelBytes =
            (uint64_t)activeCount
            * partitionCount
            * N60_CONVOLUTION_FFT_SIZE
            * sizeof(N60ProgramFIRComplex),
        .runtimeHistoryBytes =
            (uint64_t)activeCount
            * partitionCount
            * N60_CONVOLUTION_FFT_SIZE
            * sizeof(N60ProgramFIRComplex),
    };
    if (!N60ProgramFIRProgramInfoIsValid(info)) return false;

    // E23 K3: the unified graph renders the program FIR; the bridge keeps only the graph state (declared latency and
    // lane compensation) that the control plane reads. The setter commits only on success (E23 G114: no 73 KB stack copy).
    return N60LiveNChannelRenderGraphSetProgramFIRInfo(&bridge->graph, info, true);
}

/// Control plane only, IO stopped. Routes the session's lane and bass-management render through
/// `graph` (ownership stays with the caller, who must keep it alive until after
/// N60LiveNChannelBridgeDestroy). `graphChannels` is the program count plus the sub count the
/// graph was built with and `maxFrames` its maxBlockFrames. Pass a NULL graph to detach.
static inline bool N60LiveNChannelBridgeAttachGraph(
    N60LiveNChannelBridge * _Nonnull bridge,
    void * _Nullable graphHandle,
    uint32_t graphChannels,
    uint32_t maxFrames
) {
    n60_graph * _Nullable graph = (n60_graph *)graphHandle;
    if (bridge == NULL) return false;
    free(bridge->graphScratch);
    bridge->graphScratch = NULL;
    bridge->unifiedGraph = NULL;
    bridge->graphChannels = 0u;
    bridge->graphMaxFrames = 0u;
    memset(&bridge->host, 0, sizeof(bridge->host));
    if (graph == NULL) return true;
    const uint32_t programChannels = bridge->graph.programLayout.channelCount;
    if (graphChannels < programChannels
        || graphChannels > N60_GRAPH_MAX_CHANNELS
        || maxFrames == 0u
        || (bridge->graph.outputMap.routedLaneCount > 0u
            && graphChannels < programChannels + bridge->graph.outputMap.routedLaneCount)
        || graphChannels < programChannels + bridge->graph.outputMap.graphSubLaneCount) {
        return false;
    }
    // Planar input and output blocks side by side.
    float * const scratch = (float *)calloc((size_t)graphChannels * maxFrames * 2u, sizeof(float));
    if (scratch == NULL) return false;
    if (n60_host_init(&bridge->host, bridge->graph.sampleRate, maxFrames) != N60_STATUS_OK) {
        free(scratch);
        return false;
    }
    bridge->graphScratch = scratch;
    bridge->graphChannels = graphChannels;
    bridge->graphMaxFrames = maxFrames;
    bridge->unifiedGraph = graph;
    return true;
}

static inline void N60LiveNChannelBridgeDestroy(
    N60LiveNChannelBridge * _Nullable bridge
) {
    if (bridge == NULL) return;
    N60ProgramTransportDestroy(bridge->transport);
    N60AdaptiveSRCDestroy(bridge->adaptiveSRC);
    n60_satellite_destroy(bridge->clockSync);
    free(bridge->adaptiveCaptureScratch);
    free(bridge->adaptiveOutputScratch);
    free(bridge->audioUnitRackScratch);
    free(bridge->graphScratch);
    N60LoudnessCaptureDestroy(bridge->loudnessCapture);
    bridge->loudnessCapture = NULL;
    bridge->graphScratch = NULL;
    bridge->unifiedGraph = NULL;
    bridge->transport = NULL;
    free(bridge);
}

/// Control-plane reset. Producer/consumer callbacks must be stopped.
static inline bool N60LiveNChannelBridgeReset(
    N60LiveNChannelBridge * _Nonnull bridge
) {
    if (bridge == NULL
        || bridge->transport == NULL) {
        return false;
    }
    N60ProgramTransportReset(bridge->transport);
    if (bridge->adaptiveSRC != NULL) {
        N60AdaptiveSRCReset(bridge->adaptiveSRC);
    }
    // E37 S2b: IO stopped; the satellite thread restarts silent behind a fresh measurement at its next callback.
    if (bridge->clockSync != NULL) n60_satellite_relock(bridge->clockSync);
    if (bridge->unifiedGraph != NULL) {
        (void)n60_host_init(&bridge->host, bridge->graph.sampleRate, bridge->graphMaxFrames); // clears the host stats
    }
    bridge->startupFadeRemaining = 0u;
    bridge->shutdownFadeTotal = 0u;
    bridge->shutdownFadeRemaining = 0u;
    atomic_store_explicit(&bridge->shutdownFadeRequestFrames, 0u, memory_order_relaxed);
    atomic_store_explicit(&bridge->shutdownFadeComplete, false, memory_order_relaxed);
    n60_host_ramp_set(&bridge->outputGainRamp, N60LiveNChannelBitsToFloat(atomic_load_explicit(&bridge->outputGainBits, memory_order_acquire)));
    // E38 I6 fix: the hold survives a reset at its wanted gain, with no ramp in progress.
    bridge->processingOffHoldApplied = atomic_load_explicit(&bridge->processingOffHoldWanted, memory_order_acquire);
    {
        const float held = bridge->processingOffHoldApplied ? 0.0f : 1.0f;
        bridge->processingOffHoldRamp = (n60_host_ramp){ .currentGain = held, .startGain = held, .targetGain = held };
    }
    for (uint32_t physical = 0; physical < N60_LIVE_MAX_PHYSICAL_CHANNELS; ++physical) {
        bridge->safetyLimiterGain[physical] = 1.0f;
    }
    atomic_store_explicit(&bridge->safetyLimiterEngagedSamples, 0u, memory_order_relaxed);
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
    N60LiveNChannelBridgeClearMeterPublication(bridge);
    return true;
}

static inline bool N60LiveNChannelBridgeConfigureAdaptiveSampleRate(
    N60LiveNChannelBridge * _Nonnull bridge,
    double inputSampleRate,
    double outputSampleRate,
    uint32_t targetBufferedInputFrames
) {
    if (bridge == NULL
        || bridge->adaptiveSRC != NULL
        || !isfinite(inputSampleRate) || inputSampleRate <= 0.0
        || !isfinite(outputSampleRate) || outputSampleRate <= 0.0
        || bridge->graph.programLayout.channelCount == 0u
        || bridge->graph.programLayout.channelCount > N60_ADAPTIVE_SRC_MAX_CHANNELS) {
        return false;
    }
    if (n60_rates_match(inputSampleRate, outputSampleRate)) return true;

    const uint32_t channels = bridge->graph.programLayout.channelCount;
    N60AdaptiveSRCConfiguration configuration = N60AdaptiveSRCConfigurationMakeDefault(
        inputSampleRate,
        outputSampleRate,
        channels,
        N60ProgramTransportCapacityFrames(bridge->transport),
        targetBufferedInputFrames
    );
    N60AdaptiveSRC *adaptiveSRC = N60AdaptiveSRCCreate(configuration);
    if (adaptiveSRC == NULL) return false;

    const size_t sampleCount = (size_t)N60ProgramTransportCapacityFrames(bridge->transport) * channels;
    float *captureScratch = (float *)calloc(sampleCount, sizeof(float));
    float *outputScratch = (float *)calloc(sampleCount, sizeof(float));
    if (captureScratch == NULL || outputScratch == NULL) {
        free(captureScratch);
        free(outputScratch);
        N60AdaptiveSRCDestroy(adaptiveSRC);
        return false;
    }

    bridge->adaptiveSRC = adaptiveSRC;
    bridge->adaptiveCaptureScratch = captureScratch;
    bridge->adaptiveOutputScratch = outputScratch;
    return true;
}

/// E37 S2b (behind e37.clock-sync; the Swift session calls this or the legacy configure, never both). Control plane,
/// before callbacks start. Capture is the clock core's master, output its satellite, in program mode (never mutes for
/// lock; see n60/clock.h). Sized from the two devices' buffer frames by n60_clock_ring_sizing; false when that sizing is
/// refused (above the ring cap) or allocation fails. Equal rates (within 0.5 Hz) return true and keep the plain ring.
static inline bool N60LiveNChannelBridgeConfigureClockSync(
    N60LiveNChannelBridge * _Nonnull bridge,
    double inputSampleRate,
    double outputSampleRate,
    uint32_t inputBufferFrames,
    uint32_t outputBufferFrames
) {
    if (bridge == NULL
        || bridge->adaptiveSRC != NULL
        || bridge->clockSync != NULL
        || !isfinite(inputSampleRate) || inputSampleRate <= 0.0
        || !isfinite(outputSampleRate) || outputSampleRate <= 0.0
        || bridge->graph.programLayout.channelCount == 0u
        || bridge->graph.programLayout.channelCount > N60_CLOCK_MAX_CHANNELS) {
        return false;
    }
    if (n60_rates_match(inputSampleRate, outputSampleRate)) return true;

    const uint32_t channels = bridge->graph.programLayout.channelCount;
    uint32_t ringCapacity = 0u, target = 0u;
    if (!n60_clock_ring_sizing(inputSampleRate, outputSampleRate, inputBufferFrames, outputBufferFrames, 0u, 0u,
                               &ringCapacity, &target)) {
        return false;
    }
    n60_satellite_config configuration = {0};
    configuration.structSize = (uint32_t)sizeof(configuration);
    configuration.channels = channels;
    configuration.masterRate = inputSampleRate;
    configuration.satelliteRate = outputSampleRate;
    configuration.masterBufferFrames = inputBufferFrames;
    configuration.satelliteBufferFrames = outputBufferFrames;
    configuration.flags = N60_CLOCK_FOLLOW_PROGRAM;
    n60_satellite *satellite = n60_satellite_create(&configuration);
    if (satellite == NULL) return false;

    const size_t sampleCount = (size_t)N60ProgramTransportCapacityFrames(bridge->transport) * channels;
    float *captureScratch = (float *)calloc(sampleCount, sizeof(float));
    float *outputScratch = (float *)calloc(sampleCount, sizeof(float));
    if (captureScratch == NULL || outputScratch == NULL) {
        free(captureScratch);
        free(outputScratch);
        n60_satellite_destroy(satellite);
        return false;
    }
    bridge->clockSync = satellite;
    bridge->clockInputRate = inputSampleRate;
    bridge->clockOutputRate = outputSampleRate;
    bridge->clockTargetFrames = target;
    bridge->adaptiveCaptureScratch = captureScratch;
    bridge->adaptiveOutputScratch = outputScratch;
    return true;
}

static inline bool N60LiveNChannelBridgeAdaptiveSampleRateEnabled(
    const N60LiveNChannelBridge * _Nullable bridge
) {
    return bridge != NULL && (bridge->adaptiveSRC != NULL || bridge->clockSync != NULL);
}

static inline bool N60LiveNChannelBridgeConfigureAudioUnitRack(
    N60LiveNChannelBridge * _Nonnull bridge,
    N60AudioUnitLiveRackProcessor processor
) {
    if (bridge == NULL
        || bridge->transport == NULL
        || bridge->audioUnitRack.context != NULL
        || !N60AudioUnitLiveRackProcessorIsValid(&processor)
        || processor.channelCount
            != bridge->graph.programLayout.channelCount
        || processor.maximumFramesPerSlice
            > N60ProgramTransportCapacityFrames(bridge->transport)) {
        return false;
    }

    const size_t sampleCount =
        (size_t)N60ProgramTransportCapacityFrames(bridge->transport)
        * bridge->graph.programLayout.channelCount;
    float *scratch = (float *)calloc(
        sampleCount,
        sizeof(float)
    );
    if (scratch == NULL) return false;

    bridge->audioUnitRack = processor;
    bridge->audioUnitRackScratch = scratch;
    return true;
}

static inline void N60LiveNChannelBridgeSetHostTimeSink(
    N60LiveNChannelBridge * _Nullable bridge,
    N60LiveNChannelHostTimeSinkFunction _Nullable function,
    void * _Nullable context
) {
    if (bridge == NULL) return;
    /* Lifecycle contract: call only while the output IOProc is stopped (session init, before IO starts) and keep the
       context alive until the bridge is destroyed. The pair is not swapped atomically, so it must not change while the
       audio thread can run. */
    atomic_store_explicit(&bridge->hostTimeSinkFunction, NULL, memory_order_release);
    atomic_store_explicit(&bridge->hostTimeSinkContext, context, memory_order_release);
    atomic_store_explicit(&bridge->hostTimeSinkFunction, (void *)function, memory_order_release);
}

/// Control plane. The callback glides to `gain` over N60_HOST_GAIN_RAMP_SECONDS (longer when it rises) from its next block (E30 S5). Allocation:
/// none. Synchronisation: one release store. A later value replaces the target; the glide continues from the gain reached.
static inline void N60LiveNChannelBridgeSetOutputGain(
    N60LiveNChannelBridge * _Nullable bridge,
    float gain
) {
    if (bridge == NULL) return;
    atomic_store_explicit(
        &bridge->outputGainBits,
        N60LiveNChannelFloatToBits(N60LiveNChannelClampOutputGain(gain)),
        memory_order_release
    );
}

/// Control plane, ONLY before IO starts (the session initialiser): the first block renders at `gain`. It writes
/// callback-owned fields; `AudioDeviceStart` orders them before the first callback.
static inline void N60LiveNChannelBridgeSetOutputGainImmediate(N60LiveNChannelBridge * _Nonnull bridge, float gain) {
    N60LiveNChannelBridgeSetOutputGain(bridge, gain);
    n60_host_ramp_set(&bridge->outputGainRamp, N60LiveNChannelClampOutputGain(gain));
}

/// Callback only, once per block after the shutdown fade latched: the glide heads for the wanted gain. During a shutdown
/// fade it may only go down, so the output never rises on its way to silence. `silent`: jump, the output starts from 0.
static inline void N60LiveNChannelBridgeFollowOutputGain(N60LiveNChannelBridge * _Nonnull bridge, bool silent) {
    const float wanted = N60LiveNChannelBitsToFloat(atomic_load_explicit(&bridge->outputGainBits, memory_order_acquire));
    if (silent) {
        n60_host_ramp_set(&bridge->outputGainRamp, wanted);
        return;
    }
    const float reached = bridge->outputGainRamp.currentGain;
    n60_host_ramp_follow(
        &bridge->outputGainRamp, bridge->shutdownFadeTotal != 0u && wanted > reached ? reached : wanted,
        wanted > reached ? bridge->outputGainRampFrames * N60_HOST_GAIN_RISE_FACTOR : bridge->outputGainRampFrames);
}

static inline void N60LiveNChannelBridgeSetMeteringDemand(
    N60LiveNChannelBridge * _Nullable bridge,
    bool enabled
) {
    if (bridge == NULL) return;
    if (enabled) {
        N60LiveNChannelBridgeClearMeterPublication(bridge);
        atomic_store_explicit(&bridge->meteringDemand, true, memory_order_release);
    } else {
        atomic_store_explicit(&bridge->meteringDemand, false, memory_order_release);
        N60LiveNChannelBridgeClearMeterPublication(bridge);
    }
}

static inline N60LiveNChannelMeterSnapshot N60LiveNChannelBridgeGetMeterSnapshot(
    const N60LiveNChannelBridge * _Nullable bridge
) {
    N60LiveNChannelMeterSnapshot result = {0};
    if (bridge == NULL) return result;
    result.enabled = atomic_load_explicit(&bridge->meteringDemand, memory_order_acquire);
    result.programChannelCount = bridge->graph.programLayout.channelCount;
    result.physicalChannelCount = bridge->graph.outputMap.physicalChannelCount;
    for (uint32_t channel = 0; channel < result.programChannelCount; ++channel) {
        result.programPeak[channel] = N60LiveNChannelBitsToFloat(atomic_load_explicit(
            &bridge->meterProgramPeakBits[channel], memory_order_relaxed
        ));
        result.programRMS[channel] = N60LiveNChannelBitsToFloat(atomic_load_explicit(
            &bridge->meterProgramRMSBits[channel], memory_order_relaxed
        ));
        result.programOverRangeSamples[channel] = atomic_load_explicit(
            &bridge->meterProgramOverRangeSamples[channel], memory_order_relaxed
        );
    }
    // With a graph attached the lane meter is the graph's METER_OUT stage. n60_graph_read_meter is
    // control-thread-only, so this function (callable from any thread) never touches the graph:
    // Swift overlays those levels under UnifiedGraphHost's lock (see N60LiveNChannelMeterSetProgramLevels).
    for (uint32_t physical = 0; physical < result.physicalChannelCount; ++physical) {
        result.physicalPeak[physical] = N60LiveNChannelBitsToFloat(atomic_load_explicit(
            &bridge->meterPhysicalPeakBits[physical], memory_order_relaxed
        ));
        result.physicalRMS[physical] = N60LiveNChannelBitsToFloat(atomic_load_explicit(
            &bridge->meterPhysicalRMSBits[physical], memory_order_relaxed
        ));
        result.physicalOverRangeSamples[physical] = atomic_load_explicit(
            &bridge->meterPhysicalOverRangeSamples[physical], memory_order_relaxed
        );
    }
    return result;
}

/// Overlay one program lane's level read from the graph by the control plane.
static inline void N60LiveNChannelMeterSetProgramLevels(
    N60LiveNChannelMeterSnapshot * _Nonnull meter, uint32_t channel, float peak, float rms
) {
    if (channel >= meter->programChannelCount) return;
    meter->programPeak[channel] = peak;
    meter->programRMS[channel] = rms;
}

static inline float N60LiveNChannelMeterProgramPeak(
    const N60LiveNChannelMeterSnapshot * _Nullable meter, uint32_t channel
) {
    return meter != NULL && channel < meter->programChannelCount ? meter->programPeak[channel] : 0.0f;
}

static inline float N60LiveNChannelMeterProgramRMS(
    const N60LiveNChannelMeterSnapshot * _Nullable meter, uint32_t channel
) {
    return meter != NULL && channel < meter->programChannelCount ? meter->programRMS[channel] : 0.0f;
}

static inline uint64_t N60LiveNChannelMeterProgramOverRangeSamples(
    const N60LiveNChannelMeterSnapshot * _Nullable meter, uint32_t channel
) {
    return meter != NULL && channel < meter->programChannelCount
        ? meter->programOverRangeSamples[channel] : 0u;
}

static inline float N60LiveNChannelMeterPhysicalPeak(
    const N60LiveNChannelMeterSnapshot * _Nullable meter, uint32_t physical
) {
    return meter != NULL && physical < meter->physicalChannelCount ? meter->physicalPeak[physical] : 0.0f;
}

static inline float N60LiveNChannelMeterPhysicalRMS(
    const N60LiveNChannelMeterSnapshot * _Nullable meter, uint32_t physical
) {
    return meter != NULL && physical < meter->physicalChannelCount ? meter->physicalRMS[physical] : 0.0f;
}

static inline uint64_t N60LiveNChannelMeterPhysicalOverRangeSamples(
    const N60LiveNChannelMeterSnapshot * _Nullable meter, uint32_t physical
) {
    return meter != NULL && physical < meter->physicalChannelCount
        ? meter->physicalOverRangeSamples[physical] : 0u;
}

static inline N60LiveNChannelBridgeSnapshot N60LiveNChannelBridgeGetSnapshot(
    const N60LiveNChannelBridge * _Nullable bridge
) {
    if (bridge == NULL) return (N60LiveNChannelBridgeSnapshot){0};
    N60LiveNChannelBridgeSnapshot result = {
        .captureCallbacks = atomic_load_explicit(&bridge->captureCallbacks, memory_order_relaxed),
        .outputCallbacks = atomic_load_explicit(&bridge->outputCallbacks, memory_order_relaxed),
        .renderedFrames = atomic_load_explicit(&bridge->renderedFrames, memory_order_relaxed),
        .renderFailures = atomic_load_explicit(&bridge->renderFailures, memory_order_relaxed),
        .outputWriteFailures = atomic_load_explicit(&bridge->outputWriteFailures, memory_order_relaxed),
        .gatedOutputCallbacks = atomic_load_explicit(
            &bridge->gatedOutputCallbacks,
            memory_order_relaxed
        ),
        .gatedOutputFrames = atomic_load_explicit(
            &bridge->gatedOutputFrames,
            memory_order_relaxed
        ),
        .outputGateOpen = atomic_load_explicit(&bridge->outputGateOpen, memory_order_acquire),
        .algorithmicLatencyFrames =
            (bridge->unifiedGraph != NULL
                ? (uint64_t)n60_graph_latency_frames(bridge->unifiedGraph)
                : N60LiveNChannelRenderGraphLatencyFrames(&bridge->graph))
            + (N60AudioUnitLiveRackProcessorIsValid(&bridge->audioUnitRack)
                ? bridge->audioUnitRack.latencyFrames
                : 0u),
        .transport = N60ProgramTransportGetSnapshot(bridge->transport),
        .adaptiveSampleRateEnabled = bridge->adaptiveSRC != NULL || bridge->clockSync != NULL,
        .safetyLimiterEngagedSamples = atomic_load_explicit(
            &bridge->safetyLimiterEngagedSamples,
            memory_order_relaxed
        ),
        .meter = N60LiveNChannelBridgeGetMeterSnapshot(bridge),
    };
    n60_host_read_stats(&bridge->host, &result.hostStats);
    if (bridge->clockSync != NULL) {
        result.clockSyncEnabled = true;
        n60_satellite_status_get(bridge->clockSync, &result.clock);
        result.clockInputRate = bridge->clockInputRate;
        result.clockOutputRate = bridge->clockOutputRate;
        result.clockTargetFrames = bridge->clockTargetFrames;
        result.adaptiveTransportLatencyFrames = (uint64_t)ceil(n60_satellite_latency_frames(bridge->clockSync));
    }
    if (bridge->adaptiveSRC != NULL) {
        result.adaptiveSampleRate = N60AdaptiveSRCGetSnapshot(bridge->adaptiveSRC);
        result.adaptiveTransportLatencyFrames = (uint64_t)ceil(
            (double)result.adaptiveSampleRate.targetBufferedFrames
            * result.adaptiveSampleRate.outputSampleRate
            / result.adaptiveSampleRate.inputSampleRate
        );
    }
    return result;
}

static inline void N60LiveNChannelZeroOutput(AudioBufferList * _Nullable outputData) {
    if (outputData == NULL) return;
    for (UInt32 bufferIndex = 0; bufferIndex < outputData->mNumberBuffers; ++bufferIndex) {
        AudioBuffer *buffer = &outputData->mBuffers[bufferIndex];
        if (buffer->mData != NULL && buffer->mDataByteSize > 0u) {
            memset(buffer->mData, 0, buffer->mDataByteSize);
        }
    }
}

/// Realtime-safe. Applies `gain`, then the per-channel safety ceiling, in place.
/// Returns the number of samples the limiter had to reduce.
static inline uint32_t N60LiveNChannelApplySafetyLimiter(
    N60LiveNChannelBridge * _Nonnull bridge,
    N60LiveNChannelPhysicalFrame * _Nonnull frame,
    float gain
) {
    uint32_t engaged = 0u;
    const uint32_t count = frame->physicalChannelCount < N60_LIVE_MAX_PHYSICAL_CHANNELS
        ? frame->physicalChannelCount
        : N60_LIVE_MAX_PHYSICAL_CHANNELS;
    for (uint32_t physical = 0; physical < count; ++physical) {
        bool clamped = false;
        frame->values[physical] = n60_safety_limiter_step(
            &bridge->safetyLimiterGain[physical], bridge->safetyLimiterReleaseAlpha,
            N60_LIVE_SAFETY_LIMITER_CEILING, frame->values[physical] * gain, &clamped
        );
        if (clamped) engaged += 1u;
    }
    return engaged;
}

static inline bool N60LiveNChannelWritePhysicalFrame(
    const N60LiveNChannelPhysicalFrame * _Nonnull frame,
    AudioBufferList * _Nonnull outputData,
    uint32_t frameIndex,
    float gain
) {
    if (frame == NULL
        || outputData == NULL
        || frame->physicalChannelCount == 0u
        || frame->physicalChannelCount > N60_LIVE_MAX_PHYSICAL_CHANNELS
        || !isfinite(gain)) {
        return false;
    }
    if (!N60ProgramTransportZeroOutputFrame(outputData, frameIndex)) return false;
    for (uint32_t physical = 0; physical < frame->physicalChannelCount; ++physical) {
        const float value = frame->values[physical] * gain;
        if (!N60ProgramTransportWriteFlattenedSample(
                outputData,
                physical,
                frameIndex,
                isfinite(value) ? value : 0.0f)) {
            return false;
        }
    }
    return true;
}

/// Context of the host chunk hook: the output buffer's host time, forwarded to the optional sink (E26 S7b2c).
typedef struct {
    N60LiveNChannelBridge * _Nonnull bridge;
} N60LiveNChannelChunkContext;

static inline void N60LiveNChannelChunkBegin(void * _Nullable context, const n60_host_chunk * _Nonnull chunk) {
    N60LiveNChannelBridge * const bridge = ((N60LiveNChannelChunkContext *)context)->bridge;
    N60LiveNChannelHostTimeSinkFunction sink = (N60LiveNChannelHostTimeSinkFunction)atomic_load_explicit(
        &bridge->hostTimeSinkFunction, memory_order_acquire);
    if (sink != NULL && chunk->start == 0u) {
        const bool valid = (chunk->timing.flags & N60_HOST_TIME_HOST_VALID) != 0u;
        sink(atomic_load_explicit(&bridge->hostTimeSinkContext, memory_order_acquire), valid ? chunk->timing.hostTime : 0u);
    }
}

/// Callback only, once per block: latches a shutdown fade requested by the control plane.
static inline void N60LiveNChannelBridgeLatchShutdownFade(N60LiveNChannelBridge * _Nonnull bridge) {
    if (bridge->shutdownFadeTotal != 0u) return;
    const uint32_t request = atomic_load_explicit(&bridge->shutdownFadeRequestFrames, memory_order_acquire);
    if (request == 0u) return;
    bridge->shutdownFadeTotal = request;
    bridge->shutdownFadeRemaining = request;
    bridge->shutdownFadeStartGain = bridge->processingOffHoldRamp.currentGain;  // E38 I6 fix: never rises
}

/// Callback only, once per block (E38 I6 fix): starts a hold ramp when the wanted state changed. A change during a
/// ramp starts from the gain reached, so the output never steps.
static inline void N60LiveNChannelBridgeLatchProcessingOffHold(N60LiveNChannelBridge * _Nonnull bridge) {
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

/// Control plane (E38 I6 fix): processing off with the session kept running. `silenced` ramps every graph lane to 0
/// over `fadeFrames` (0: at the next block); false ramps back to 1. Allocation: none. Synchronisation: a relaxed store
/// of the length, then a release store of the wanted state; the callback latches both at its next block. Latency:
/// one block plus the fade. Any sample rate and channel count. Reset keeps the wanted state, with no ramp.
static inline void N60LiveNChannelBridgeSetProcessingOffHold(
    N60LiveNChannelBridge * _Nullable bridge, bool silenced, uint32_t fadeFrames
) {
    if (bridge == NULL) return;
    atomic_store_explicit(&bridge->processingOffHoldFadeFrames, fadeFrames, memory_order_relaxed);
    atomic_store_explicit(&bridge->processingOffHoldWanted, silenced, memory_order_release);
}

/// Control plane, ONLY before IO starts (the session initialiser): sets the hold at once, so a silent start renders no
/// block at full level. It writes callback-owned fields; `AudioDeviceStart` orders them before the first callback.
static inline void N60LiveNChannelBridgeSetProcessingOffHoldImmediate(N60LiveNChannelBridge * _Nonnull bridge, bool silenced) {
    atomic_store_explicit(&bridge->processingOffHoldFadeFrames, 0u, memory_order_relaxed);
    atomic_store_explicit(&bridge->processingOffHoldWanted, silenced, memory_order_release);
    bridge->processingOffHoldApplied = silenced;
    const float held = silenced ? 0.0f : 1.0f;
    bridge->processingOffHoldRamp = (n60_host_ramp){ .currentGain = held, .startGain = held, .targetGain = held };
}

/// Tests and the callback thread only (reads callback-owned state without atomics): the hold gain and whether it is held.
static inline bool N60LiveNChannelBridgeProcessingOffHoldGain(const N60LiveNChannelBridge * _Nullable bridge, float * _Nonnull gain) {
    if (bridge == NULL) return false;
    *gain = bridge->processingOffHoldRamp.currentGain;
    return bridge->processingOffHoldApplied;
}

/// Control plane. Asks the callback to ramp the output to silence over `frames` frames (E6 S9c2). Allocation:
/// none. Synchronisation: one release store; the callback latches it at the next block. Reset: Reset clears it.
static inline void N60LiveNChannelBridgeRequestShutdownFade(N60LiveNChannelBridge * _Nullable bridge, uint32_t frames) {
    if (bridge == NULL || frames == 0u) return;
    atomic_store_explicit(&bridge->shutdownFadeRequestFrames, frames, memory_order_release);
}

static inline bool N60LiveNChannelBridgeShutdownFadeComplete(const N60LiveNChannelBridge * _Nullable bridge) {
    return bridge != NULL && atomic_load_explicit(&bridge->shutdownFadeComplete, memory_order_acquire);
}

/// Realtime capture callback: Core Audio stream order -> canonical semantic ring.
static inline OSStatus N60LiveNChannelCaptureIOProc(
    AudioDeviceID inDevice,
    const AudioTimeStamp * _Nonnull inNow,
    const AudioBufferList * _Nonnull inInputData,
    const AudioTimeStamp * _Nonnull inInputTime,
    AudioBufferList * _Nonnull outOutputData,
    const AudioTimeStamp * _Nonnull inOutputTime,
    void * _Nullable inClientData
) {
    (void)inDevice;
    (void)outOutputData;
    (void)inOutputTime;

    N60LiveNChannelBridge *bridge = (N60LiveNChannelBridge *)inClientData;
    if (bridge == NULL || bridge->transport == NULL || inInputData == NULL) return noErr;
    atomic_fetch_add_explicit(&bridge->captureCallbacks, 1u, memory_order_relaxed);

    if (bridge->adaptiveSRC != NULL || bridge->clockSync != NULL) {
        uint32_t frameCount = 0u;
        if (!N60ProgramTransportBufferFrameCount(
                inInputData,
                bridge->inputMap.streamChannelCount,
                &frameCount)) {
            N60ProgramTransportRecordUnsupportedBufferLayout(bridge->transport);
            return noErr;
        }
        const uint32_t capacity = N60ProgramTransportCapacityFrames(bridge->transport);
        const uint32_t framesToStage = frameCount < capacity ? frameCount : capacity;
        const uint32_t channels = bridge->graph.programLayout.channelCount;
        uint32_t staged = 0u;
        for (; staged < framesToStage; ++staged) {
            N60ProgramTransportFrame canonical = {0};
            if (!N60ProgramInputMapReadFrame(
                    &bridge->inputMap,
                    inInputData,
                    staged,
                    &canonical)) {
                N60ProgramTransportRecordUnsupportedBufferLayout(bridge->transport);
                break;
            }
            memcpy(
                bridge->adaptiveCaptureScratch + (size_t)staged * channels,
                canonical.channels,
                (size_t)channels * sizeof(float)
            );
        }
        if (staged > 0u) {
            if (bridge->clockSync != NULL) {
                (void)n60_satellite_push(
                    bridge->clockSync,
                    bridge->adaptiveCaptureScratch,
                    staged,
                    N60HostSecondsFromStamps(inInputTime, inNow));
            } else {
                (void)N60AdaptiveSRCPushInterleaved(
                    bridge->adaptiveSRC,
                    bridge->adaptiveCaptureScratch,
                    staged
                );
            }
        }
        return noErr;
    }

    (void)N60ProgramTransportCaptureBuffer(
        bridge->transport,
        &bridge->inputMap,
        inInputData
    );
    return noErr;
}

/// Realtime output callback. This is the first complete live N-channel callback
/// path: semantic dequeue -> PR54 lanes -> PR55 bass management -> physical map.
/// Graph/runtime mutation is intentionally forbidden while callbacks run.
static inline OSStatus N60LiveNChannelOutputIOProc(
    AudioDeviceID inDevice,
    const AudioTimeStamp * _Nonnull inNow,
    const AudioBufferList * _Nonnull inInputData,
    const AudioTimeStamp * _Nonnull inInputTime,
    AudioBufferList * _Nonnull outOutputData,
    const AudioTimeStamp * _Nonnull inOutputTime,
    void * _Nullable inClientData
) {
    (void)inDevice;
    (void)inInputData;
    (void)inInputTime;

    N60LiveNChannelBridge *bridge = (N60LiveNChannelBridge *)inClientData;
    if (bridge == NULL
        || bridge->transport == NULL
        || outOutputData == NULL) {
        return noErr;
    }
    atomic_fetch_add_explicit(&bridge->outputCallbacks, 1u, memory_order_relaxed);

    uint32_t frameCount = 0u;
    if (!N60ProgramTransportBufferFrameCount(
            outOutputData,
            bridge->graph.outputMap.physicalChannelCount,
            &frameCount)) {
        N60LiveNChannelZeroOutput(outOutputData);
        atomic_fetch_add_explicit(&bridge->outputWriteFailures, 1u, memory_order_relaxed);
        return noErr;
    }

    const bool clockSync = bridge->clockSync != NULL;
    const bool adaptiveSampleRate = bridge->adaptiveSRC != NULL || clockSync;
    uint32_t clockMade = 0u;
    if (clockSync && frameCount <= N60ProgramTransportCapacityFrames(bridge->transport)) { // above capacity: stays silent
        // E37 S2b: the satellite renders every callback (it keeps consuming and measuring); the gate opens on the first
        // block made entirely from real input (a one-block minimum; the core already fades in on priming).
        clockMade = n60_satellite_render(
            bridge->clockSync,
            bridge->adaptiveOutputScratch,
            frameCount,
            N60HostSecondsFromStamps(inOutputTime, inNow));
    }
    if (!atomic_load_explicit(&bridge->outputGateOpen, memory_order_acquire)) {
        const uint32_t bufferedFrames = clockSync ? clockMade : adaptiveSampleRate
            ? N60AdaptiveSRCGetSnapshot(bridge->adaptiveSRC).bufferedFrames
            : N60ProgramTransportGetSnapshot(bridge->transport).bufferedFrames;
        const bool gateReady = clockSync
            ? clockMade >= frameCount
            : adaptiveSampleRate
            ? bufferedFrames >= bridge->outputGateMinimumBufferedFrames
            : (bufferedFrames >= bridge->outputGateMinimumBufferedFrames
                && bufferedFrames >= frameCount);
        if (gateReady) {
            atomic_store_explicit(&bridge->outputGateOpen, true, memory_order_release);
            bridge->startupFadeRemaining = bridge->startupFadeFrames;
            N60LiveNChannelBridgeFollowOutputGain(bridge, true);
        } else {
            N60LiveNChannelZeroOutput(outOutputData);
            atomic_fetch_add_explicit(&bridge->gatedOutputCallbacks, 1u, memory_order_relaxed);
            atomic_fetch_add_explicit(&bridge->gatedOutputFrames, frameCount, memory_order_relaxed);
            return noErr;
        }
    }

    if (adaptiveSampleRate) {
        const uint32_t pulled = clockSync
            ? clockMade
            : N60AdaptiveSRCPullInterleaved(
                bridge->adaptiveSRC,
                bridge->adaptiveOutputScratch,
                frameCount
            );
        if (pulled < frameCount) {
            N60LiveNChannelZeroOutput(outOutputData);
            // The clock core re-primes itself behind its own fade: a clock-sync underrun never calls relock (E37 S2b).
            if (!clockSync) N60AdaptiveSRCRelockConsumer(bridge->adaptiveSRC);
            atomic_store_explicit(&bridge->outputGateOpen, false, memory_order_release);
            bridge->startupFadeRemaining = bridge->startupFadeFrames;
            atomic_fetch_add_explicit(&bridge->gatedOutputCallbacks, 1u, memory_order_relaxed);
            atomic_fetch_add_explicit(&bridge->gatedOutputFrames, frameCount, memory_order_relaxed);
            return noErr;
        }
    }

    // Matched-rate underrun: fade the available frames to zero rather than
    // stepping into dequeued silence, then re-arm the startup gate below.
    uint32_t underrunAvailableFrames = frameCount;
    if (!adaptiveSampleRate) {
        const uint32_t buffered =
            N60ProgramTransportGetSnapshot(bridge->transport).bufferedFrames;
        if (buffered < frameCount) underrunAvailableFrames = buffered;
    }
    const bool underrunFadeOut = underrunAvailableFrames < frameCount;
    const float underrunFadeStep = underrunFadeOut && underrunAvailableFrames > 0u
        ? 1.0f / (float)underrunAvailableFrames
        : 0.0f;

    N60LiveNChannelBridgeLatchShutdownFade(bridge);
    N60LiveNChannelBridgeFollowOutputGain(bridge, false);
    N60LiveNChannelBridgeLatchProcessingOffHold(bridge);
    const bool meterDemand = atomic_load_explicit(
        &bridge->meteringDemand, memory_order_acquire
    );
    N60ProgramLaneMeterAccumulator programMeter = {0};
    float physicalPeak[N60_LIVE_MAX_PHYSICAL_CHANNELS] = {0};
    double physicalSquareSum[N60_LIVE_MAX_PHYSICAL_CHANNELS] = {0};
    uint64_t physicalOverRange[N60_LIVE_MAX_PHYSICAL_CHANNELS] = {0};
    uint32_t physicalMeterFrames = 0u;
    if (meterDemand) {
        N60ProgramLaneMeterAccumulatorReset(
            &programMeter, bridge->graph.programLayout.channelCount
        );
    }

    const uint32_t programChannels =
        bridge->graph.programLayout.channelCount;
    // E28 S6b: loudness capture for this block (frames == 0 without demand).
    N60LoudnessCapture * const loudness = bridge->loudnessCapture;
    const N60LoudnessCaptureBlock loudnessBlock = N60LoudnessCaptureBeginBlock(loudness, frameCount);
    const bool rackConfigured =
        N60AudioUnitLiveRackProcessorIsValid(&bridge->audioUnitRack);
    if (rackConfigured) {
        if (frameCount > bridge->audioUnitRack.maximumFramesPerSlice
            || bridge->audioUnitRackScratch == NULL) {
            N60LiveNChannelZeroOutput(outOutputData);
            atomic_fetch_add_explicit(
                &bridge->renderFailures, 1u, memory_order_relaxed
            );
            // Consume this quantum so a rejected callback costs silence, not
            // a permanent quantum of extra buffered latency.
            if (!adaptiveSampleRate) {
                N60ProgramTransportFrame discarded = {0};
                for (uint32_t frameIndex = 0; frameIndex < underrunAvailableFrames; ++frameIndex) {
                    (void)N60ProgramTransportDequeueFrame(bridge->transport, &discarded);
                }
            }
            return noErr;
        }

        for (uint32_t frameIndex = 0;
             frameIndex < frameCount;
             ++frameIndex) {
            float *destination =
                bridge->audioUnitRackScratch
                + (size_t)frameIndex * programChannels;
            if (adaptiveSampleRate) {
                memcpy(
                    destination,
                    bridge->adaptiveOutputScratch
                        + (size_t)frameIndex * programChannels,
                    (size_t)programChannels * sizeof(float)
                );
            } else {
                N60ProgramTransportFrame canonical = {0};
                (void)N60ProgramTransportDequeueFrame(
                    bridge->transport,
                    &canonical
                );
                memcpy(
                    destination,
                    canonical.channels,
                    (size_t)programChannels * sizeof(float)
                );
            }
        }

        const double sampleTime =
            inOutputTime != NULL
            && (inOutputTime->mFlags
                & kAudioTimeStampSampleTimeValid) != 0
                ? inOutputTime->mSampleTime
                : 0.0;
        if (!N60AudioUnitLiveRackProcess(
                &bridge->audioUnitRack,
                bridge->audioUnitRackScratch,
                bridge->audioUnitRackScratch,
                frameCount,
                programChannels,
                sampleTime)) {
            N60LiveNChannelZeroOutput(outOutputData);
            atomic_fetch_add_explicit(
                &bridge->renderFailures, 1u, memory_order_relaxed
            );
            return noErr;
        }
    }

    // E6 S8b2b graph path: gather the block's program input into planar scratch, render the
    // whole block through libn60core, then the per-frame loop below only maps, limits and
    // writes. The graph is attached before IO starts, so this decision is stable per session.
    n60_graph * const graph = bridge->unifiedGraph;
    float * const graphPlanes = bridge->graphScratch;
    const bool graphActive = graph != NULL && graphPlanes != NULL
        && frameCount <= bridge->graphMaxFrames;
    if (!graphActive) {
        // No graph, or a block larger than the graph was sized for: silence, never an unprocessed render (E23 K1b).
        N60LiveNChannelZeroOutput(outOutputData);
        atomic_fetch_add_explicit(&bridge->renderFailures, 1u, memory_order_relaxed);
        if (!adaptiveSampleRate && !rackConfigured) {
            N60ProgramTransportFrame discarded = {0};
            for (uint32_t frameIndex = 0; frameIndex < underrunAvailableFrames; ++frameIndex) {
                (void)N60ProgramTransportDequeueFrame(bridge->transport, &discarded);
            }
        }
        return noErr;
    }
    bool graphRendered = false;
    // renderFailures counts failed blocks, not frames: set once the block has been counted.
    bool blockFailureCounted = false;
    if (graphActive) {
        const uint32_t graphChannels = bridge->graphChannels;
        float * const planarIn = graphPlanes;
        float * const planarOut = graphPlanes + (size_t)graphChannels * bridge->graphMaxFrames;
        const size_t stride = bridge->graphMaxFrames;
        if (rackConfigured || adaptiveSampleRate) {
            // E20 S11 part 2 (G48): the source is a contiguous interleaved block, so the transpose to planes is one core pass.
            const float *block = rackConfigured ? bridge->audioUnitRackScratch : bridge->adaptiveOutputScratch;
            n60_deinterleave_channels(block, programChannels, frameCount, planarIn, stride);
            if (loudnessBlock.frames != 0u) {
                for (uint32_t frameIndex = 0; frameIndex < frameCount; ++frameIndex) {
                    N60LoudnessCaptureWriteInput(loudness, loudnessBlock, frameIndex, block + (size_t)frameIndex * programChannels);
                }
            }
        } else {
            for (uint32_t frameIndex = 0; frameIndex < frameCount; ++frameIndex) {
                N60ProgramTransportFrame gathered = {0};
                (void)N60ProgramTransportDequeueFrame(bridge->transport, &gathered);
                for (uint32_t channel = 0; channel < programChannels; ++channel) {
                    planarIn[channel * stride + frameIndex] = gathered.channels[channel];
                }
                if (loudnessBlock.frames != 0u) N60LoudnessCaptureWriteInput(loudness, loudnessBlock, frameIndex, gathered.channels);
            }
        }
        // Sub lanes ignore their input; keep it silent.
        for (uint32_t channel = programChannels; channel < graphChannels; ++channel) {
            memset(planarIn + channel * stride, 0, (size_t)frameCount * sizeof(float));
        }
        const float *inPointers[N60_GRAPH_MAX_CHANNELS];
        float *outPointers[N60_GRAPH_MAX_CHANNELS];
        for (uint32_t channel = 0; channel < graphChannels; ++channel) {
            inPointers[channel] = planarIn + channel * stride;
            outPointers[channel] = planarOut + channel * stride;
        }
        // E21 S12 (G33): the core host runs the block: host-time sink hook, graph (silence on a fault), then the master,
        // startup, shutdown and underrun gain on every graph lane. The physical map, safety limiter and write stay here.
        n60_host_fade startupFade = {
            .totalFrames = bridge->startupFadeFrames,
            .remainingFrames = bridge->startupFadeRemaining,
        };
        n60_host_ramp shutdownRamp = {
            .currentGain = bridge->shutdownFadeStartGain,
            .startGain = bridge->shutdownFadeStartGain,
            .targetGain = 0.0f,
            .totalFrames = bridge->shutdownFadeTotal,
            .remainingFrames = bridge->shutdownFadeRemaining,
        };
        if (bridge->shutdownFadeTotal != 0u) {
            shutdownRamp.currentGain = bridge->shutdownFadeStartGain
                * (float)bridge->shutdownFadeRemaining / (float)bridge->shutdownFadeTotal;
        }
        // E38 I6 fix: the processing-off hold is the transition until a shutdown fade (which starts from it) latches.
        n60_host_gain hostGain = {
            .master = 1.0f,
            .masterRamp = &bridge->outputGainRamp,
            .transition = bridge->shutdownFadeTotal != 0u ? &shutdownRamp : &bridge->processingOffHoldRamp,
            .startup = &startupFade,
            .underrunFadeOut = underrunFadeOut ? 1u : 0u,
            .underrunFadeStep = underrunFadeStep,
            .underrunFade = underrunFadeOut && underrunAvailableFrames == 0u ? 0.0f : 1.0f,
        };
        N60LiveNChannelChunkContext chunkContext = { bridge };
        n60_host_block hostBlock;
        memset(&hostBlock, 0, sizeof(hostBlock));
        hostBlock.structSize = sizeof(hostBlock);
        hostBlock.frames = frameCount;
        hostBlock.lanes = graphChannels;
        hostBlock.in = inPointers;
        hostBlock.out = outPointers;
        if (inOutputTime != NULL) {
            if ((inOutputTime->mFlags & kAudioTimeStampSampleTimeValid) != 0) {
                hostBlock.timing.sampleTime = inOutputTime->mSampleTime;
                hostBlock.timing.flags |= N60_HOST_TIME_SAMPLE_VALID;
            }
            if ((inOutputTime->mFlags & kAudioTimeStampHostTimeValid) != 0) {
                hostBlock.timing.hostTime = inOutputTime->mHostTime;
                hostBlock.timing.flags |= N60_HOST_TIME_HOST_VALID;
            }
        }
        hostBlock.outputLanes = graphChannels;
        hostBlock.gain = &hostGain;
        hostBlock.chunkBegin = N60LiveNChannelChunkBegin;
        hostBlock.context = &chunkContext;
        n60_host_stats statsBefore;
        n60_host_read_stats(&bridge->host, &statsBefore);
        const uint64_t deadlineStart = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        graphRendered = n60_host_process(&bridge->host, graph, &hostBlock) == N60_STATUS_OK;
        n60_host_account_deadline(&bridge->host, frameCount, clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - deadlineStart);
        n60_host_stats statsAfter;
        n60_host_read_stats(&bridge->host, &statsAfter);
        if (statsAfter.graphFaults != statsBefore.graphFaults) graphRendered = false;
        bridge->startupFadeRemaining = startupFade.remainingFrames;
        if (bridge->shutdownFadeTotal != 0u) {
            bridge->shutdownFadeRemaining = shutdownRamp.remainingFrames;
            if (shutdownRamp.remainingFrames == 0u) {
                atomic_store_explicit(&bridge->shutdownFadeComplete, true, memory_order_release);
            }
        }
        if (!graphRendered) {
            atomic_fetch_add_explicit(&bridge->renderFailures, 1u, memory_order_relaxed);
            blockFailureCounted = true;
        }
    }

    for (uint32_t frameIndex = 0; frameIndex < frameCount; ++frameIndex) {
        N60ProgramTransportFrame input = {0};
        if (graphActive) {
            // Already consumed by the pre-pass.
        } else if (rackConfigured) {
            memcpy(
                input.channels,
                bridge->audioUnitRackScratch
                    + (size_t)frameIndex * programChannels,
                (size_t)programChannels * sizeof(float)
            );
        } else if (adaptiveSampleRate) {
            memcpy(
                input.channels,
                bridge->adaptiveOutputScratch
                    + (size_t)frameIndex * programChannels,
                (size_t)programChannels * sizeof(float)
            );
        } else {
            (void)N60ProgramTransportDequeueFrame(
                bridge->transport,
                &input
            );
        }
        if (!graphActive && loudnessBlock.frames != 0u) {
            N60LoudnessCaptureWriteInput(loudness, loudnessBlock, frameIndex, input.channels);
        }

        N60LiveNChannelPhysicalFrame physical = {0};
        bool frameRendered;
        if (graphActive) {
            frameRendered = graphRendered;
            if (frameRendered) {
                const float * const planarOut = graphPlanes
                    + (size_t)bridge->graphChannels * bridge->graphMaxFrames;
                const size_t stride = bridge->graphMaxFrames;
                physical.physicalChannelCount = bridge->graph.outputMap.physicalChannelCount;
                const uint32_t routedLanes = bridge->graph.outputMap.routedLaneCount;
                if (routedLanes > 0u) {
                    // E8 S4: routed session. Output lane i (after the program and sub lanes) is one physical channel.
                    const uint32_t firstOutputLane = bridge->graphChannels - routedLanes;
                    for (uint32_t lane = 0; lane < routedLanes; ++lane) {
                        const uint32_t target = bridge->graph.outputMap.physicalChannelForRoutedLane[lane];
                        if (target >= physical.physicalChannelCount) { frameRendered = false; break; }
                        const float value = planarOut[(firstOutputLane + lane) * stride + frameIndex];
                        physical.values[target] = isfinite(value) ? value : 0.0f;
                    }
                }
                for (uint32_t program = 0; routedLanes == 0u && program < programChannels; ++program) {
                    const uint32_t target = bridge->graph.outputMap.physicalChannelForProgram[program];
                    if (target == N60_LIVE_PHYSICAL_CHANNEL_UNMAPPED) continue;
                    if (target >= physical.physicalChannelCount) { frameRendered = false; break; }
                    const float value = planarOut[program * stride + frameIndex];
                    physical.values[target] = isfinite(value) ? value : 0.0f;
                }
                for (uint32_t sub = 0;
                     frameRendered && routedLanes == 0u && programChannels + sub < bridge->graphChannels
                         && sub < bridge->graph.outputMap.subwooferCount;
                     ++sub) {
                    const uint32_t target = bridge->graph.outputMap.physicalChannelForSubwoofer[sub];
                    if (target == N60_LIVE_PHYSICAL_CHANNEL_UNMAPPED
                        || target >= physical.physicalChannelCount) {
                        frameRendered = false;
                        break;
                    }
                    const float value = planarOut[(programChannels + sub) * stride + frameIndex];
                    physical.values[target] = isfinite(value) ? value : 0.0f;
                }
                // E8 A3: 5 to 8 sub lanes follow the program lanes.
                for (uint32_t sub = 0;
                     frameRendered && routedLanes == 0u && sub < bridge->graph.outputMap.graphSubLaneCount;
                     ++sub) {
                    const uint32_t target = bridge->graph.outputMap.physicalChannelForGraphSub[sub];
                    if (programChannels + sub >= bridge->graphChannels
                        || target == N60_LIVE_PHYSICAL_CHANNEL_UNMAPPED
                        || target >= physical.physicalChannelCount) {
                        frameRendered = false;
                        break;
                    }
                    const float value = planarOut[(programChannels + sub) * stride + frameIndex];
                    physical.values[target] = isfinite(value) ? value : 0.0f;
                }
            }
        } else {
            frameRendered = false;
        }
        if (!frameRendered) {
            (void)N60ProgramTransportZeroOutputFrame(outOutputData, frameIndex);
            if (!blockFailureCounted) {
                atomic_fetch_add_explicit(&bridge->renderFailures, 1u, memory_order_relaxed);
                blockFailureCounted = true;
            }
            continue;
        }

        // The host already applied the gain to the graph lanes.
        const uint32_t limited = N60LiveNChannelApplySafetyLimiter(bridge, &physical, 1.0f);
        if (limited > 0u) {
            atomic_fetch_add_explicit(
                &bridge->safetyLimiterEngagedSamples, limited, memory_order_relaxed
            );
        }
        const float gain = 1.0f;
        if (loudnessBlock.frames != 0u && loudness->outputChannels != 0u) {
            // The program roles as heard: physical values (limiter and master gain applied) mapped back by role.
            float heard[N60_LOUDNESS_CAPTURE_MAX_OUTPUT_CHANNELS];
            for (uint32_t extra = programChannels; extra < loudness->outputChannels; ++extra) heard[extra] = 0.0f;
            for (uint32_t program = 0; program < programChannels; ++program) {
                const uint32_t target = bridge->graph.outputMap.physicalChannelForProgram[program];
                heard[program] = target < physical.physicalChannelCount ? physical.values[target] : 0.0f;
            }
            // E28 S9: a routed session maps no program role directly (heard[] starts at 0); a role is the sum of its
            // speaker's lanes, taken after the limiter and master gain.
            const uint32_t loudnessRoutedLanes = bridge->graph.outputMap.routedLaneCount;
            if (loudnessRoutedLanes > 0u) {
                for (uint32_t lane = 0; lane < loudnessRoutedLanes; ++lane) {
                    const uint32_t program = bridge->graph.outputMap.routedLaneProgramChannel[lane];
                    const uint32_t target = bridge->graph.outputMap.physicalChannelForRoutedLane[lane];
                    if (program < programChannels && target < physical.physicalChannelCount) {
                        heard[program] += physical.values[target];
                    }
                }
            }
            // E9 S10: the subwoofer feeds as heard (after the limiter and master gain), one channel each.
            for (uint32_t feed = 0; feed < bridge->loudnessSubFeedCount && programChannels + feed < loudness->outputChannels;
                 ++feed) {
                const uint32_t target = bridge->loudnessSubFeedPhysical[feed];
                heard[programChannels + feed] = target < physical.physicalChannelCount ? physical.values[target] : 0.0f;
            }
            N60LoudnessCaptureWriteOutput(loudness, loudnessBlock, frameIndex, heard);
        }
        if (meterDemand) {
            for (uint32_t physicalIndex = 0; physicalIndex < physical.physicalChannelCount; ++physicalIndex) {
                const float value = physical.values[physicalIndex] * gain;
                n60_block_meter_add(
                    &physicalPeak[physicalIndex], &physicalSquareSum[physicalIndex],
                    &physicalOverRange[physicalIndex], value
                );
            }
            physicalMeterFrames += 1u;
        }
        if (!N60LiveNChannelWritePhysicalFrame(&physical, outOutputData, frameIndex, gain)) {
            (void)N60ProgramTransportZeroOutputFrame(outOutputData, frameIndex);
            atomic_fetch_add_explicit(&bridge->outputWriteFailures, 1u, memory_order_relaxed);
            continue;
        }
        atomic_fetch_add_explicit(&bridge->renderedFrames, 1u, memory_order_relaxed);
    }

    if (meterDemand) {
        // With the graph attached the program lane meter is read from its METER_OUT stage.
        const N60ProgramLaneMeterReading reading = graphActive
            ? (N60ProgramLaneMeterReading){0}
            : N60ProgramLaneMeterAccumulatorReading(&programMeter);
        for (uint32_t channel = 0; channel < reading.channelCount; ++channel) {
            atomic_store_explicit(
                &bridge->meterProgramPeakBits[channel],
                N60LiveNChannelFloatToBits(reading.peak[channel]),
                memory_order_relaxed
            );
            atomic_store_explicit(
                &bridge->meterProgramRMSBits[channel],
                N60LiveNChannelFloatToBits(reading.rms[channel]),
                memory_order_relaxed
            );
            atomic_fetch_add_explicit(
                &bridge->meterProgramOverRangeSamples[channel],
                reading.overRangeSamples[channel],
                memory_order_relaxed
            );
        }
        if (physicalMeterFrames > 0u) {
            for (uint32_t physicalIndex = 0;
                 physicalIndex < bridge->graph.outputMap.physicalChannelCount;
                 ++physicalIndex) {
                const float rms = n60_block_meter_rms(
                    physicalSquareSum[physicalIndex], physicalMeterFrames
                );
                atomic_store_explicit(
                    &bridge->meterPhysicalPeakBits[physicalIndex],
                    N60LiveNChannelFloatToBits(physicalPeak[physicalIndex]),
                    memory_order_relaxed
                );
                atomic_store_explicit(
                    &bridge->meterPhysicalRMSBits[physicalIndex],
                    N60LiveNChannelFloatToBits(rms),
                    memory_order_relaxed
                );
                atomic_fetch_add_explicit(
                    &bridge->meterPhysicalOverRangeSamples[physicalIndex],
                    physicalOverRange[physicalIndex],
                    memory_order_relaxed
                );
            }
        }
    }
    if (loudnessBlock.frames != 0u) N60LoudnessCaptureCommit(loudness, loudnessBlock);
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
