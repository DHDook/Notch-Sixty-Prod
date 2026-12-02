#ifndef N60HeadTracking_h
#define N60HeadTracking_h

#include <math.h>
#include "n60/c_atomic.h"
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>

#include "n60/binaural_profile.h"

#ifdef __cplusplus
extern "C" {
#endif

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

int32_t N60HeadPoseDecodeSigned21(uint64_t encoded);

bool N60HeadPosePack(N60HeadPose pose, uint64_t * _Nonnull packedOut);

N60HeadPose N60HeadPoseUnpack(uint64_t packed);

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
N60HeadPose N60HeadPoseAtomicLoad(
    const N60HeadPoseAtomic * _Nonnull atomicPose
);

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

float N60SpatialCrossfadeWeight(const N60SpatialCrossfade * _Nonnull crossfade);

/// Realtime-safe crossfade between two already-rendered generations. No kernel
/// preparation, lookup, trigonometry or allocation occurs here.
void N60SpatialCrossfadeProcessStereo(
    N60SpatialCrossfade * _Nonnull crossfade,
    float oldLeft,
    float oldRight,
    float newLeft,
    float newRight,
    float * _Nonnull outputLeft,
    float * _Nonnull outputRight
);

#ifdef __cplusplus
}
#endif

#endif
