// E21 S12 part 8: ported from NotchSixty/Audio/Realtime/N60HeadTrackedBinauralRuntime.h (header-only C) to core C++; same C types and function names.
#include "n60/head_tracked_binaural_runtime.h"

#include "c_atomic_shim.hpp"
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

extern "C" {

void N60HeadTrackedBinauralBeginCommandWrite(
    N60HeadTrackedBinauralRuntime * _Nonnull runtime
) {
    n60a_fetch_add_explicit(&runtime->commandSequence, 1u, n60a::memory_order_acq_rel);
}

void N60HeadTrackedBinauralEndCommandWrite(
    N60HeadTrackedBinauralRuntime * _Nonnull runtime
) {
    n60a_fetch_add_explicit(&runtime->commandSequence, 1u, n60a::memory_order_release);
}

N60HeadTrackedBinauralRuntime * _Nullable N60HeadTrackedBinauralRuntimeCreate(
    N60BinauralProfileDescriptor initialDescriptor,
    const float * _Nonnull leftIRs,
    const float * _Nonnull rightIRs
) {
    if (leftIRs == NULL || rightIRs == NULL
        || !N60BinauralProfileDescriptorIsValid(
            &initialDescriptor, N60_BINAURAL_MAX_TAPS
        )) {
        return NULL;
    }

    N60HeadTrackedBinauralRuntime * _Nullable runtime =
        (N60HeadTrackedBinauralRuntime *)calloc(
            1u, sizeof(N60HeadTrackedBinauralRuntime)
        );
    if (runtime == NULL) return NULL;

    runtime->renderers[0] = N60BinauralRendererCreate();
    runtime->renderers[1] = N60BinauralRendererCreate();
    if (runtime->renderers[0] == NULL
        || runtime->renderers[1] == NULL
        || !N60BinauralRendererPrepareProfile(
            runtime->renderers[0], initialDescriptor, leftIRs, rightIRs
        )) {
        N60BinauralRendererDestroy(runtime->renderers[0]);
        N60BinauralRendererDestroy(runtime->renderers[1]);
        free(runtime);
        return NULL;
    }

    N60HeadPoseAtomicInitialize(
        &runtime->poseAtomic,
        (N60HeadPose){ .yawDegrees = 0.0, .pitchDegrees = 0.0, .rollDegrees = 0.0 }
    );
    n60a_init(&runtime->activeRendererIndex, 0u);
    n60a_init(&runtime->transitionBusy, false);
    n60a_init(&runtime->commandSequence, 0u);
    n60a_init(&runtime->pendingRendererIndex, 1u);
    n60a_init(&runtime->pendingWarmupFrames, 0u);
    n60a_init(&runtime->pendingCrossfadeFrames, 0u);
    n60a_init(&runtime->acceptedGenerations, 0u);
    n60a_init(&runtime->completedTransitions, 0u);
    n60a_init(&runtime->rejectedGenerations, 0u);
    return runtime;
}

void N60HeadTrackedBinauralRuntimeDestroy(
    N60HeadTrackedBinauralRuntime * _Nullable runtime
) {
    if (runtime == NULL) return;
    N60BinauralRendererDestroy(runtime->renderers[0]);
    N60BinauralRendererDestroy(runtime->renderers[1]);
    runtime->renderers[0] = NULL;
    runtime->renderers[1] = NULL;
    free(runtime);
}

bool N60HeadTrackedBinauralRuntimeReset(
    N60HeadTrackedBinauralRuntime * _Nonnull runtime
) {
    if (runtime == NULL || runtime->renderers[0] == NULL
        || runtime->renderers[1] == NULL) {
        return false;
    }
    N60BinauralRendererResetRuntime(runtime->renderers[0]);
    N60BinauralRendererResetRuntime(runtime->renderers[1]);
    runtime->transition = (N60HeadTrackedBinauralTransitionRuntime){};
    n60a_store_explicit(&runtime->activeRendererIndex, 0u, n60a::memory_order_release);
    n60a_store_explicit(&runtime->transitionBusy, false, n60a::memory_order_release);
    n60a_store_explicit(&runtime->commandSequence, 0u, n60a::memory_order_release);
    n60a_store_explicit(&runtime->acceptedGenerations, 0u, n60a::memory_order_relaxed);
    n60a_store_explicit(&runtime->completedTransitions, 0u, n60a::memory_order_relaxed);
    n60a_store_explicit(&runtime->rejectedGenerations, 0u, n60a::memory_order_relaxed);
    return N60HeadPoseAtomicPublish(
        &runtime->poseAtomic,
        (N60HeadPose){ .yawDegrees = 0.0, .pitchDegrees = 0.0, .rollDegrees = 0.0 }
    );
}

bool N60HeadTrackedBinauralRuntimePoseIsLockFree(
    const N60HeadTrackedBinauralRuntime * _Nullable runtime
) {
    return runtime != NULL && N60HeadPoseAtomicIsLockFree(&runtime->poseAtomic);
}

bool N60HeadTrackedBinauralRuntimeCanPrepareGeneration(
    const N60HeadTrackedBinauralRuntime * _Nullable runtime
) {
    return runtime != NULL
        && !n60a_load_explicit(&runtime->transitionBusy, n60a::memory_order_acquire);
}

bool N60HeadTrackedBinauralDescriptorMatchesActiveContract(
    const N60HeadTrackedBinauralRuntime * _Nonnull runtime,
    const N60BinauralProfileDescriptor * _Nonnull descriptor
) {
    if (runtime == NULL || descriptor == NULL) return false;
    const uint32_t active = n60a_load_explicit(
        &runtime->activeRendererIndex, n60a::memory_order_acquire
    );
    if (active > 1u || runtime->renderers[active] == NULL
        || !runtime->renderers[active]->prepared) {
        return false;
    }
    const N60BinauralProfileDescriptor current = runtime->renderers[active]->descriptor;
    if (descriptor->sampleRate != current.sampleRate
        || descriptor->tapCount != current.tapCount
        || descriptor->declaredLatencyFrames != current.declaredLatencyFrames
        || descriptor->kind != current.kind
        || descriptor->lfeMode != current.lfeMode
        || descriptor->programLayout.channelCount != current.programLayout.channelCount) {
        return false;
    }
    for (uint32_t channel = 0; channel < current.programLayout.channelCount; ++channel) {
        if (descriptor->programLayout.channels[channel]
            != current.programLayout.channels[channel]) {
            return false;
        }
    }
    return true;
}

bool N60HeadTrackedBinauralRuntimePrepareGeneration(
    N60HeadTrackedBinauralRuntime * _Nonnull runtime,
    N60BinauralProfileDescriptor descriptor,
    const float * _Nonnull leftIRs,
    const float * _Nonnull rightIRs,
    N60HeadPose pose,
    uint32_t warmupFrames,
    uint32_t crossfadeFrames
) {
    if (runtime == NULL || leftIRs == NULL || rightIRs == NULL
        || crossfadeFrames == 0u || !N60HeadPoseIsValid(pose)
        || !N60BinauralProfileDescriptorIsValid(
            &descriptor, N60_BINAURAL_MAX_TAPS
        )
        || !N60HeadTrackedBinauralDescriptorMatchesActiveContract(
            runtime, &descriptor
        )) {
        if (runtime != NULL) {
            n60a_fetch_add_explicit(
                &runtime->rejectedGenerations, 1u, n60a::memory_order_relaxed
            );
        }
        return false;
    }

    bool expected = false;
    if (!n60a_compare_exchange_strong_explicit(
            &runtime->transitionBusy,
            &expected,
            true,
            n60a::memory_order_acq_rel,
            n60a::memory_order_acquire)) {
        n60a_fetch_add_explicit(
            &runtime->rejectedGenerations, 1u, n60a::memory_order_relaxed
        );
        return false;
    }

    const uint32_t active = n60a_load_explicit(
        &runtime->activeRendererIndex, n60a::memory_order_acquire
    );
    const uint32_t inactive = active == 0u ? 1u : 0u;
    const bool prepared = runtime->renderers[inactive] != NULL
        && N60BinauralRendererPrepareProfile(
            runtime->renderers[inactive], descriptor, leftIRs, rightIRs
        )
        && N60HeadPoseAtomicPublish(&runtime->poseAtomic, pose);
    if (!prepared) {
        n60a_store_explicit(
            &runtime->transitionBusy, false, n60a::memory_order_release
        );
        n60a_fetch_add_explicit(
            &runtime->rejectedGenerations, 1u, n60a::memory_order_relaxed
        );
        return false;
    }

    N60HeadTrackedBinauralBeginCommandWrite(runtime);
    n60a_store_explicit(
        &runtime->pendingRendererIndex, inactive, n60a::memory_order_relaxed
    );
    n60a_store_explicit(
        &runtime->pendingWarmupFrames, warmupFrames, n60a::memory_order_relaxed
    );
    n60a_store_explicit(
        &runtime->pendingCrossfadeFrames, crossfadeFrames, n60a::memory_order_relaxed
    );
    N60HeadTrackedBinauralEndCommandWrite(runtime);
    n60a_fetch_add_explicit(
        &runtime->acceptedGenerations, 1u, n60a::memory_order_relaxed
    );
    return true;
}

void N60HeadTrackedBinauralRuntimeBeginBuffer(
    N60HeadTrackedBinauralRuntime * _Nonnull runtime
) {
    if (runtime == NULL || runtime->transition.active) return;
    const uint64_t before = n60a_load_explicit(
        &runtime->commandSequence, n60a::memory_order_acquire
    );
    if ((before & 1u) != 0u
        || before == runtime->transition.appliedCommandSequence) {
        return;
    }
    const uint32_t pending = n60a_load_explicit(
        &runtime->pendingRendererIndex, n60a::memory_order_relaxed
    );
    const uint32_t warmup = n60a_load_explicit(
        &runtime->pendingWarmupFrames, n60a::memory_order_relaxed
    );
    const uint32_t crossfade = n60a_load_explicit(
        &runtime->pendingCrossfadeFrames, n60a::memory_order_relaxed
    );
    const uint64_t after = n60a_load_explicit(
        &runtime->commandSequence, n60a::memory_order_acquire
    );
    if (before != after || (after & 1u) != 0u || pending > 1u
        || crossfade == 0u) {
        return;
    }

    const uint32_t active = n60a_load_explicit(
        &runtime->activeRendererIndex, n60a::memory_order_acquire
    );
    if (pending == active) {
        runtime->transition.appliedCommandSequence = after;
        n60a_store_explicit(
            &runtime->transitionBusy, false, n60a::memory_order_release
        );
        return;
    }

    runtime->transition.appliedCommandSequence = after;
    runtime->transition.active = true;
    runtime->transition.oldIndex = active;
    runtime->transition.newIndex = pending;
    runtime->transition.warmupFramesRemaining = warmup;
    (void)N60SpatialCrossfadeStart(
        &runtime->transition.crossfade, crossfade
    );
}

bool N60HeadTrackedBinauralRuntimeProcessFrame(
    N60HeadTrackedBinauralRuntime * _Nonnull runtime,
    const float * _Nonnull programInput,
    uint32_t channelCount,
    float * _Nonnull outputLeft,
    float * _Nonnull outputRight
) {
    if (runtime == NULL || programInput == NULL
        || outputLeft == NULL || outputRight == NULL) {
        return false;
    }

    if (!runtime->transition.active) {
        const uint32_t active = n60a_load_explicit(
            &runtime->activeRendererIndex, n60a::memory_order_relaxed
        );
        if (active > 1u || runtime->renderers[active] == NULL) return false;
        return N60BinauralRendererProcessFrame(
            runtime->renderers[active],
            programInput,
            channelCount,
            outputLeft,
            outputRight
        );
    }

    N60BinauralRenderer * _Nullable oldRenderer =
        runtime->renderers[runtime->transition.oldIndex];
    N60BinauralRenderer * _Nullable newRenderer =
        runtime->renderers[runtime->transition.newIndex];
    if (oldRenderer == NULL || newRenderer == NULL) return false;

    float oldLeft = 0.0f, oldRight = 0.0f;
    float newLeft = 0.0f, newRight = 0.0f;
    const bool oldOK = N60BinauralRendererProcessFrame(
        oldRenderer, programInput, channelCount, &oldLeft, &oldRight
    );
    const bool newOK = N60BinauralRendererProcessFrame(
        newRenderer, programInput, channelCount, &newLeft, &newRight
    );
    if (!oldOK || !newOK) return false;

    if (runtime->transition.warmupFramesRemaining > 0u) {
        runtime->transition.warmupFramesRemaining -= 1u;
        *outputLeft = oldLeft;
        *outputRight = oldRight;
        return true;
    }

    N60SpatialCrossfadeProcessStereo(
        &runtime->transition.crossfade,
        oldLeft,
        oldRight,
        newLeft,
        newRight,
        outputLeft,
        outputRight
    );
    if (!runtime->transition.crossfade.active) {
        n60a_store_explicit(
            &runtime->activeRendererIndex,
            runtime->transition.newIndex,
            n60a::memory_order_release
        );
        runtime->transition.active = false;
        n60a_fetch_add_explicit(
            &runtime->completedTransitions, 1u, n60a::memory_order_relaxed
        );
        n60a_store_explicit(
            &runtime->transitionBusy, false, n60a::memory_order_release
        );
    }
    return true;
}

uint64_t N60HeadTrackedBinauralRuntimeLatencyFrames(
    const N60HeadTrackedBinauralRuntime * _Nullable runtime
) {
    if (runtime == NULL) return 0u;
    const uint32_t active = n60a_load_explicit(
        &runtime->activeRendererIndex, n60a::memory_order_acquire
    );
    if (active > 1u || runtime->renderers[active] == NULL) return 0u;
    return N60BinauralRendererLatencyFrames(runtime->renderers[active]);
}

N60HeadTrackedBinauralSnapshot N60HeadTrackedBinauralRuntimeGetSnapshot(
    const N60HeadTrackedBinauralRuntime * _Nullable runtime
) {
    if (runtime == NULL) return (N60HeadTrackedBinauralSnapshot){};
    return (N60HeadTrackedBinauralSnapshot){
        .lockFreePosePublication = N60HeadTrackedBinauralRuntimePoseIsLockFree(runtime),
        .transitionBusy = n60a_load_explicit(
            &runtime->transitionBusy, n60a::memory_order_acquire
        ),
        .activeRendererIndex = n60a_load_explicit(
            &runtime->activeRendererIndex, n60a::memory_order_acquire
        ),
        .acceptedGenerations = n60a_load_explicit(
            &runtime->acceptedGenerations, n60a::memory_order_relaxed
        ),
        .completedTransitions = n60a_load_explicit(
            &runtime->completedTransitions, n60a::memory_order_relaxed
        ),
        .rejectedGenerations = n60a_load_explicit(
            &runtime->rejectedGenerations, n60a::memory_order_relaxed
        ),
        .currentPose = N60HeadPoseAtomicLoad(&runtime->poseAtomic),
    };
}

}  // extern "C"
