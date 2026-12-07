#ifndef N60_PROGRAM_LANE_H
#define N60_PROGRAM_LANE_H

#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>

#include "n60/biquad.h"
#include "n60/program_layout.h"

#ifdef __cplusplus
extern "C" {
#endif

#define N60_PROGRAM_LANE_MAX_EQ_SECTIONS 16u
#define N60_PROGRAM_LANE_DELAY_CAPACITY_FRAMES 65536u
#define N60_PROGRAM_LANE_MAX_DELAY_FRAMES (N60_PROGRAM_LANE_DELAY_CAPACITY_FRAMES - 1u)

typedef struct {
    bool muted;
    bool polarityInverted;
    float gainLinear;
    uint32_t userDelayFrames;
    /// Latency already incurred by channel-specific processing immediately
    /// upstream of this lane stage (for example a future per-channel FIR).
    /// Finalization adds compensating delay to faster lanes.
    uint32_t upstreamProcessingLatencyFrames;
    uint32_t eqSectionCount;
    N60BiquadBandSnapshot eqSections[N60_PROGRAM_LANE_MAX_EQ_SECTIONS];
} N60ProgramLaneSnapshot;

typedef struct {
    double sampleRate;
    N60ProgramChannelLayout layout;
    uint32_t coherenceLatencyFrames;
    N60ProgramLaneSnapshot lanes[N60_MAX_PROGRAM_CHANNELS];
} N60ProgramLaneGraphSnapshot;

typedef struct {
    uint32_t channelMask;
} N60ProgramChannelGroup;

typedef struct {
    uint32_t channelCount;
    uint64_t frames;
    float peak[N60_MAX_PROGRAM_CHANNELS];
    double squareSum[N60_MAX_PROGRAM_CHANNELS];
    uint64_t overRangeSamples[N60_MAX_PROGRAM_CHANNELS];
} N60ProgramLaneMeterAccumulator;

typedef struct {
    uint32_t channelCount;
    float peak[N60_MAX_PROGRAM_CHANNELS];
    float rms[N60_MAX_PROGRAM_CHANNELS];
    uint64_t overRangeSamples[N60_MAX_PROGRAM_CHANNELS];
} N60ProgramLaneMeterReading;

typedef struct N60ProgramLaneRuntime {
    N60BiquadState eqStates[N60_MAX_PROGRAM_CHANNELS][N60_PROGRAM_LANE_MAX_EQ_SECTIONS];
    float * _Nullable delayBuffers[N60_MAX_PROGRAM_CHANNELS];
    uint32_t delayWriteIndex;
    N60ProgramChannelLayout preparedLayout;
    bool prepared;
} N60ProgramLaneRuntime;

bool N60ProgramChannelLayoutsEqual(
    const N60ProgramChannelLayout * _Nullable lhs,
    const N60ProgramChannelLayout * _Nullable rhs
);

N60ProgramLaneGraphSnapshot N60ProgramLaneGraphSnapshotMakeUnity(
    double sampleRate,
    N60ProgramChannelLayout layout
);

/// As `N60ProgramLaneGraphSnapshotMakeUnity`, written in place (E23 G114: no large value on the caller's stack).
/// Control plane; no allocation.
void N60ProgramLaneGraphSnapshotInitUnity(
    N60ProgramLaneGraphSnapshot * _Nonnull graphOut,
    double sampleRate,
    N60ProgramChannelLayout layout
);

bool N60ProgramLaneGraphSetGain(
    N60ProgramLaneGraphSnapshot * _Nonnull graph,
    uint32_t channelIndex,
    float gainLinear
);

bool N60ProgramLaneGraphSetMute(
    N60ProgramLaneGraphSnapshot * _Nonnull graph,
    uint32_t channelIndex,
    bool muted
);

bool N60ProgramLaneGraphSetPolarityInverted(
    N60ProgramLaneGraphSnapshot * _Nonnull graph,
    uint32_t channelIndex,
    bool inverted
);

bool N60ProgramLaneGraphSetDelayFrames(
    N60ProgramLaneGraphSnapshot * _Nonnull graph,
    uint32_t channelIndex,
    uint32_t delayFrames
);

bool N60ProgramLaneGraphSetDelayMs(
    N60ProgramLaneGraphSnapshot * _Nonnull graph,
    uint32_t channelIndex,
    double delayMs
);

bool N60ProgramLaneGraphSetUpstreamProcessingLatency(
    N60ProgramLaneGraphSnapshot * _Nonnull graph,
    uint32_t channelIndex,
    uint32_t latencyFrames
);

bool N60ProgramLaneGraphSetEQBand(
    N60ProgramLaneGraphSnapshot * _Nonnull graph,
    uint32_t channelIndex,
    uint32_t bandIndex,
    N60BiquadFilterType type,
    double frequencyHz,
    double gainDB,
    double q,
    bool enabled
);

bool N60ProgramLaneGraphFinalize(
    N60ProgramLaneGraphSnapshot * _Nonnull graph
);

bool N60ProgramLaneGraphIsValid(
    const N60ProgramLaneGraphSnapshot * _Nullable graph
);

uint32_t N60ProgramLaneGraphEffectiveDelayFrames(
    const N60ProgramLaneGraphSnapshot * _Nonnull graph,
    uint32_t channelIndex
);

bool N60ProgramChannelGroupMake(
    const N60ProgramChannelLayout * _Nonnull layout,
    const N60ProgramChannelRole * _Nonnull roles,
    uint32_t roleCount,
    N60ProgramChannelGroup * _Nonnull groupOut
);

bool N60ProgramChannelGroupContains(
    N60ProgramChannelGroup group,
    uint32_t channelIndex
);

bool N60ProgramLaneGraphSetGroupGain(
    N60ProgramLaneGraphSnapshot * _Nonnull graph,
    N60ProgramChannelGroup group,
    float gainLinear
);

bool N60ProgramLaneGraphSetGroupMute(
    N60ProgramLaneGraphSnapshot * _Nonnull graph,
    N60ProgramChannelGroup group,
    bool muted
);

N60ProgramLaneRuntime * _Nullable N60ProgramLaneRuntimeCreate(void);

void N60ProgramLaneRuntimeDestroy(
    N60ProgramLaneRuntime * _Nullable runtime
);

/// Control-plane reset/preparation. This clears delay and EQ history and must not
/// be called from the realtime callback.
bool N60ProgramLaneRuntimePrepare(
    N60ProgramLaneRuntime * _Nonnull runtime,
    const N60ProgramLaneGraphSnapshot * _Nonnull graph
);

bool N60ProgramLaneRuntimeIsPreparedForGraph(
    const N60ProgramLaneRuntime * _Nullable runtime,
    const N60ProgramLaneGraphSnapshot * _Nullable graph
);

void N60ProgramLaneMeterAccumulatorReset(
    N60ProgramLaneMeterAccumulator * _Nonnull meter,
    uint32_t channelCount
);

void N60ProgramLaneMeterAccumulatorAccumulate(
    N60ProgramLaneMeterAccumulator * _Nullable meter,
    const float * _Nonnull samples,
    uint32_t channelCount
);

N60ProgramLaneMeterReading N60ProgramLaneMeterAccumulatorReading(
    const N60ProgramLaneMeterAccumulator * _Nullable meter
);

/// Realtime primitive. `input` and `output` must each provide at least
/// graph->layout.channelCount samples. Graph construction/finalization and
/// runtime preparation happen off the callback.
bool N60ProgramLaneProcessFrame(
    N60ProgramLaneRuntime * _Nonnull runtime,
    const N60ProgramLaneGraphSnapshot * _Nonnull graph,
    const float * _Nonnull input,
    float * _Nonnull output,
    N60ProgramLaneMeterAccumulator * _Nullable meter
);

#ifdef __cplusplus
}
#endif

#endif