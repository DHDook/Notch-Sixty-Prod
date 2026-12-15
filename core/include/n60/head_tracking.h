#ifndef N60HeadTracking_h
#define N60HeadTracking_h

#include <math.h>
#include "n60/c_atomic.h"
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>

#include "n60/binaural_profile.h"

#include "n60/c_inline.h"

#ifdef __cplusplus
extern "C" {
#endif

/* v2 (E21 S16 part 2, G126): N60HeadPoseSmooth, N60HeadPosePredict and their limits; v1: the pose, atomic and crossfade types. */
#define N60_HEAD_TRACKING_ABI_VERSION 2u
#define N60_HEAD_POSE_MAX_VELOCITY_DPS 720.0
#define N60_HEAD_POSE_PREDICT_MIN_DT_S 0.001
#define N60_HEAD_POSE_PREDICT_MAX_DT_S 0.5
#define N60_HEAD_POSE_COMPONENT_BITS 21u
#define N60_HEAD_POSE_COMPONENT_MASK ((uint64_t)((1u << N60_HEAD_POSE_COMPONENT_BITS) - 1u))
#define N60_HEAD_POSE_COMPONENT_SIGN (1u << (N60_HEAD_POSE_COMPONENT_BITS - 1u))
#define N60_HEAD_POSE_MILLIDEGREES_PER_DEGREE 1000.0

typedef struct {
    double yawDegrees;
    double pitchDegrees;
    double rollDegrees;
} N60HeadPose;

typedef struct {
    N60_ATOMIC(uint64_t) packedPose;
} N60HeadPoseAtomic;

typedef struct {
    uint32_t totalFrames;
    uint32_t frameCursor;
    bool active;
} N60SpatialCrossfade;

double N60HeadPoseWrap180(double value);

bool N60HeadPoseIsValid(N60HeadPose pose);

uint64_t N60HeadPoseEncodeSigned21(int32_t value);

N60_INLINE int32_t N60HeadPoseDecodeSigned21(uint64_t encoded) {
    uint32_t value = (uint32_t)(encoded & N60_HEAD_POSE_COMPONENT_MASK);
    if ((value & N60_HEAD_POSE_COMPONENT_SIGN) != 0u) {
        value |= (uint32_t)~((uint32_t)N60_HEAD_POSE_COMPONENT_MASK);
    }
    return (int32_t)value;
}

bool N60HeadPosePack(N60HeadPose pose, uint64_t * _Nonnull packedOut);

N60_INLINE N60HeadPose N60HeadPoseUnpack(uint64_t packed) {
    const int32_t yaw = N60HeadPoseDecodeSigned21(packed);
    const int32_t pitch = N60HeadPoseDecodeSigned21(packed >> 21u);
    const int32_t roll = N60HeadPoseDecodeSigned21(packed >> 42u);
    N60HeadPose pose;
    pose.yawDegrees = (double)yaw / N60_HEAD_POSE_MILLIDEGREES_PER_DEGREE;
    pose.pitchDegrees = (double)pitch / N60_HEAD_POSE_MILLIDEGREES_PER_DEGREE;
    pose.rollDegrees = (double)roll / N60_HEAD_POSE_MILLIDEGREES_PER_DEGREE;
    return pose;
}

void N60HeadPoseAtomicInitialize(
    N60HeadPoseAtomic * _Nonnull atomicPose,
    N60HeadPose initialPose
);

/// Control-plane capability check. Product integration must refuse live tracking
/// if the platform cannot provide a lock-free 64-bit atomic pose snapshot.
bool N60HeadPoseAtomicIsLockFree(
    const N60HeadPoseAtomic * _Nonnull atomicPose
);

bool N60HeadPoseAtomicPublish(
    N60HeadPoseAtomic * _Nonnull atomicPose,
    N60HeadPose pose
);

/// Realtime-safe coherent pose read: one atomic load, no retry loop, no locks.
N60_INLINE N60HeadPose N60HeadPoseAtomicLoad(
    const N60HeadPoseAtomic * _Nonnull atomicPose
) {
    if (atomicPose == NULL) { N60HeadPose zero = {0.0, 0.0, 0.0}; return zero; }
    const uint64_t packed = N60_ATOMIC_LOAD_ACQUIRE(&atomicPose->packedPose);
    return N60HeadPoseUnpack(packed);
}

/* One exponential-smoothing step: previous + alpha * (target - previous), yaw and roll along the shortest wrapped
 * arc (result wrapped to +-180), pitch clamped to +-90. */
N60HeadPose N60HeadPoseSmooth(N60HeadPose previous, N60HeadPose target, double alpha);

/* Linear lead: each axis moves by its velocity (change since previous over dt, wrapped for yaw and roll, bounded to
 * +-N60_HEAD_POSE_MAX_VELOCITY_DPS) times lead_seconds. Returns pose unchanged when lead_seconds <= 0 or dt is outside
 * (N60_HEAD_POSE_PREDICT_MIN_DT_S, N60_HEAD_POSE_PREDICT_MAX_DT_S). Control plane (never the audio callback). */
N60HeadPose N60HeadPosePredict(N60HeadPose pose, N60HeadPose previous, double dt_seconds, double lead_seconds);

double N60HeadPoseAngularDeltaDegrees(N60HeadPose lhs, N60HeadPose rhs);

typedef struct {
    double w;
    double x;
    double y;
    double z;
} N60HeadQuaternion;

N60HeadQuaternion N60HeadQuaternionForPose(N60HeadPose pose);

void N60HeadQuaternionRotateWorldToHead(
    N60HeadQuaternion q,
    double worldX,
    double worldY,
    double worldZ,
    double * _Nonnull headX,
    double * _Nonnull headY,
    double * _Nonnull headZ
);

/// Control-plane scene transform. Trigonometry and HRTF lookup remain outside
/// the realtime callback; the result is prepared into an inactive PR57 renderer.
bool N60BinauralProfileDescriptorApplyHeadPose(
    const N60BinauralProfileDescriptor * _Nonnull worldDescriptor,
    N60HeadPose pose,
    N60BinauralProfileDescriptor * _Nonnull headRelativeOut
);

bool N60SpatialCrossfadeStart(
    N60SpatialCrossfade * _Nonnull crossfade,
    uint32_t totalFrames
);

N60_INLINE float N60SpatialCrossfadeWeight(const N60SpatialCrossfade * _Nonnull crossfade) {
    if (crossfade == NULL || !crossfade->active || crossfade->totalFrames == 0u) return 1.0f;
    const float x = fminf(1.0f, (float)crossfade->frameCursor / (float)crossfade->totalFrames);
    return x * x * (3.0f - 2.0f * x);
}

/// Realtime-safe crossfade between two already-rendered generations. No kernel
/// preparation, lookup, trigonometry or allocation occurs here.
N60_INLINE void N60SpatialCrossfadeProcessStereo(
    N60SpatialCrossfade * _Nonnull crossfade,
    float oldLeft,
    float oldRight,
    float newLeft,
    float newRight,
    float * _Nonnull outputLeft,
    float * _Nonnull outputRight
) {
    if (outputLeft == NULL || outputRight == NULL) return;
    if (crossfade == NULL || !crossfade->active) {
        *outputLeft = newLeft;
        *outputRight = newRight;
        return;
    }
    const float weight = N60SpatialCrossfadeWeight(crossfade);
    *outputLeft = oldLeft + (newLeft - oldLeft) * weight;
    *outputRight = oldRight + (newRight - oldRight) * weight;
    crossfade->frameCursor += 1u;
    if (crossfade->frameCursor >= crossfade->totalFrames) {
        crossfade->frameCursor = crossfade->totalFrames;
        crossfade->active = false;
        *outputLeft = newLeft;
        *outputRight = newRight;
    }
}

#ifdef __cplusplus
}
#endif

#endif
