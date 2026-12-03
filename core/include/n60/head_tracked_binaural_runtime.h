#ifndef N60HeadTrackedBinauralRuntime_h
#define N60HeadTrackedBinauralRuntime_h

#include "n60/c_atomic.h"
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "n60/binaural_renderer.h"
#include "n60/head_tracking.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    bool lockFreePosePublication;
    bool transitionBusy;
    uint32_t activeRendererIndex;
    uint64_t acceptedGenerations;
    uint64_t completedTransitions;
    uint64_t rejectedGenerations;
    N60HeadPose currentPose;
} N60HeadTrackedBinauralSnapshot;

typedef struct {
    uint64_t appliedCommandSequence;
    bool active;
    uint32_t oldIndex;
    uint32_t newIndex;
    uint32_t warmupFramesRemaining;
    N60SpatialCrossfade crossfade;
} N60HeadTrackedBinauralTransitionRuntime;

typedef struct N60HeadTrackedBinauralRuntime {
    N60BinauralRenderer * _Nullable renderers[2];
    N60HeadPoseAtomic poseAtomic;

    N60_ATOMIC(uint32_t) activeRendererIndex;
    N60_ATOMIC(bool) transitionBusy;
    N60_ATOMIC(uint64_t) commandSequence;
    N60_ATOMIC(uint32_t) pendingRendererIndex;
    N60_ATOMIC(uint32_t) pendingWarmupFrames;
    N60_ATOMIC(uint32_t) pendingCrossfadeFrames;
    N60_ATOMIC(uint64_t) acceptedGenerations;
    N60_ATOMIC(uint64_t) completedTransitions;
    N60_ATOMIC(uint64_t) rejectedGenerations;

    N60HeadTrackedBinauralTransitionRuntime transition;
} N60HeadTrackedBinauralRuntime;

void N60HeadTrackedBinauralBeginCommandWrite(
    N60HeadTrackedBinauralRuntime * _Nonnull runtime
);

void N60HeadTrackedBinauralEndCommandWrite(
    N60HeadTrackedBinauralRuntime * _Nonnull runtime
);

/// Control-plane creation. Both renderer objects and all FFT/history memory are
/// allocated before callbacks start; only generation 0 is initially prepared.
N60HeadTrackedBinauralRuntime * _Nullable N60HeadTrackedBinauralRuntimeCreate(
    N60BinauralProfileDescriptor initialDescriptor,
    const float * _Nonnull leftIRs,
    const float * _Nonnull rightIRs
);

void N60HeadTrackedBinauralRuntimeDestroy(
    N60HeadTrackedBinauralRuntime * _Nullable runtime
);

/// Control-plane reset only; audio callbacks must be stopped.
bool N60HeadTrackedBinauralRuntimeReset(
    N60HeadTrackedBinauralRuntime * _Nonnull runtime
);

bool N60HeadTrackedBinauralRuntimePoseIsLockFree(
    const N60HeadTrackedBinauralRuntime * _Nullable runtime
);

bool N60HeadTrackedBinauralRuntimeCanPrepareGeneration(
    const N60HeadTrackedBinauralRuntime * _Nullable runtime
);

bool N60HeadTrackedBinauralDescriptorMatchesActiveContract(
    const N60HeadTrackedBinauralRuntime * _Nonnull runtime,
    const N60BinauralProfileDescriptor * _Nonnull descriptor
);

/// Control-plane generation preparation. Claims the inactive renderer with one
/// atomic busy flag, writes all kernels off realtime, publishes one coherent
/// PR59 pose snapshot, then sends a compact transition command to the callback.
bool N60HeadTrackedBinauralRuntimePrepareGeneration(
    N60HeadTrackedBinauralRuntime * _Nonnull runtime,
    N60BinauralProfileDescriptor descriptor,
    const float * _Nonnull leftIRs,
    const float * _Nonnull rightIRs,
    N60HeadPose pose,
    uint32_t warmupFrames,
    uint32_t crossfadeFrames
);

/// Realtime callback boundary. Latches at most one generation command per audio
/// buffer. No waiting/retry loop; an in-progress control-plane write is simply
/// observed on the following callback.
void N60HeadTrackedBinauralRuntimeBeginBuffer(
    N60HeadTrackedBinauralRuntime * _Nonnull runtime
);

/// Realtime-safe frame render. During a pending generation transition the new
/// renderer is first warmed with live program history, then PR59 smoothstep
/// crossfades two already-rendered stereo generations. No kernel prep/trig/search.
bool N60HeadTrackedBinauralRuntimeProcessFrame(
    N60HeadTrackedBinauralRuntime * _Nonnull runtime,
    const float * _Nonnull programInput,
    uint32_t channelCount,
    float * _Nonnull outputLeft,
    float * _Nonnull outputRight
);

uint64_t N60HeadTrackedBinauralRuntimeLatencyFrames(
    const N60HeadTrackedBinauralRuntime * _Nullable runtime
);

N60HeadTrackedBinauralSnapshot N60HeadTrackedBinauralRuntimeGetSnapshot(
    const N60HeadTrackedBinauralRuntime * _Nullable runtime
);

#ifdef __cplusplus
}
#endif

#endif
