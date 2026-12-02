// E21 S12 part 8: ported from NotchSixty/Audio/Realtime/N60HeadTracking.h (header-only C) to core C++; same C types and function names.
#include "n60/head_tracking.h"

#include <math.h>
#include "c_atomic_shim.hpp"
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>

extern "C" {

double N60HeadPoseWrap180(double value) {
    while (value > 180.0) value -= 360.0;
    while (value < -180.0) value += 360.0;
    return value;
}

bool N60HeadPoseIsValid(N60HeadPose pose) {
    return isfinite(pose.yawDegrees)
        && pose.yawDegrees >= -180.0
        && pose.yawDegrees <= 180.0
        && isfinite(pose.pitchDegrees)
        && pose.pitchDegrees >= -90.0
        && pose.pitchDegrees <= 90.0
        && isfinite(pose.rollDegrees)
        && pose.rollDegrees >= -180.0
        && pose.rollDegrees <= 180.0;
}

uint64_t N60HeadPoseEncodeSigned21(int32_t value) {
    return ((uint64_t)(uint32_t)value) & N60_HEAD_POSE_COMPONENT_MASK;
}

int32_t N60HeadPoseDecodeSigned21(uint64_t encoded) {
    uint32_t value = (uint32_t)(encoded & N60_HEAD_POSE_COMPONENT_MASK);
    if ((value & N60_HEAD_POSE_COMPONENT_SIGN) != 0u) {
        value |= (uint32_t)~((uint32_t)N60_HEAD_POSE_COMPONENT_MASK);
    }
    return (int32_t)value;
}

bool N60HeadPosePack(N60HeadPose pose, uint64_t * _Nonnull packedOut) {
    if (packedOut == NULL || !N60HeadPoseIsValid(pose)) return false;
    const int32_t yaw = (int32_t)llround(pose.yawDegrees * N60_HEAD_POSE_MILLIDEGREES_PER_DEGREE);
    const int32_t pitch = (int32_t)llround(pose.pitchDegrees * N60_HEAD_POSE_MILLIDEGREES_PER_DEGREE);
    const int32_t roll = (int32_t)llround(pose.rollDegrees * N60_HEAD_POSE_MILLIDEGREES_PER_DEGREE);
    *packedOut = N60HeadPoseEncodeSigned21(yaw)
        | (N60HeadPoseEncodeSigned21(pitch) << 21u)
        | (N60HeadPoseEncodeSigned21(roll) << 42u);
    return true;
}

N60HeadPose N60HeadPoseUnpack(uint64_t packed) {
    const int32_t yaw = N60HeadPoseDecodeSigned21(packed);
    const int32_t pitch = N60HeadPoseDecodeSigned21(packed >> 21u);
    const int32_t roll = N60HeadPoseDecodeSigned21(packed >> 42u);
    return (N60HeadPose){
        .yawDegrees = (double)yaw / N60_HEAD_POSE_MILLIDEGREES_PER_DEGREE,
        .pitchDegrees = (double)pitch / N60_HEAD_POSE_MILLIDEGREES_PER_DEGREE,
        .rollDegrees = (double)roll / N60_HEAD_POSE_MILLIDEGREES_PER_DEGREE,
    };
}

void N60HeadPoseAtomicInitialize(
    N60HeadPoseAtomic * _Nonnull atomicPose,
    N60HeadPose initialPose
) {
    if (atomicPose == NULL) return;
    uint64_t packed = 0u;
    if (!N60HeadPosePack(initialPose, &packed)) packed = 0u;
    n60a_init(&atomicPose->packedPose, packed);
}

bool N60HeadPoseAtomicIsLockFree(
    const N60HeadPoseAtomic * _Nonnull atomicPose
) {
    return atomicPose != NULL && n60a_is_lock_free(&atomicPose->packedPose);
}

bool N60HeadPoseAtomicPublish(
    N60HeadPoseAtomic * _Nonnull atomicPose,
    N60HeadPose pose
) {
    if (atomicPose == NULL) return false;
    uint64_t packed = 0u;
    if (!N60HeadPosePack(pose, &packed)) return false;
    n60a_store_explicit(&atomicPose->packedPose, packed, n60a::memory_order_release);
    return true;
}

N60HeadPose N60HeadPoseAtomicLoad(
    const N60HeadPoseAtomic * _Nonnull atomicPose
) {
    if (atomicPose == NULL) return (N60HeadPose){};
    const uint64_t packed = n60a_load_explicit(&atomicPose->packedPose, n60a::memory_order_acquire);
    return N60HeadPoseUnpack(packed);
}

double N60HeadPoseAngularDeltaDegrees(N60HeadPose lhs, N60HeadPose rhs) {
    const double yaw = fabs(N60HeadPoseWrap180(lhs.yawDegrees - rhs.yawDegrees));
    const double pitch = fabs(lhs.pitchDegrees - rhs.pitchDegrees);
    const double roll = fabs(N60HeadPoseWrap180(lhs.rollDegrees - rhs.rollDegrees));
    return fmax(yaw, fmax(pitch, roll));
}

N60HeadQuaternion N60HeadQuaternionForPose(N60HeadPose pose) {
    const double degreesToRadians = 3.14159265358979323846 / 180.0;
    const double halfYaw = pose.yawDegrees * degreesToRadians * 0.5;
    const double halfPitch = pose.pitchDegrees * degreesToRadians * 0.5;
    const double halfRoll = pose.rollDegrees * degreesToRadians * 0.5;
    const double cy = cos(halfYaw), sy = sin(halfYaw);
    const double cp = cos(halfPitch), sp = sin(halfPitch);
    const double cr = cos(halfRoll), sr = sin(halfRoll);
    return (N60HeadQuaternion){
        .w = cr * cp * cy + sr * sp * sy,
        .x = sr * cp * cy - cr * sp * sy,
        .y = cr * sp * cy + sr * cp * sy,
        .z = cr * cp * sy - sr * sp * cy,
    };
}

void N60HeadQuaternionRotateWorldToHead(
    N60HeadQuaternion q,
    double worldX,
    double worldY,
    double worldZ,
    double * _Nonnull headX,
    double * _Nonnull headY,
    double * _Nonnull headZ
) {
    // R(q)^T * world: inverse rotation of a unit quaternion.
    const double xx = q.x * q.x, yy = q.y * q.y, zz = q.z * q.z;
    const double xy = q.x * q.y, xz = q.x * q.z, yz = q.y * q.z;
    const double wx = q.w * q.x, wy = q.w * q.y, wz = q.w * q.z;
    *headX = (1.0 - 2.0 * (yy + zz)) * worldX
        + 2.0 * (xy + wz) * worldY
        + 2.0 * (xz - wy) * worldZ;
    *headY = 2.0 * (xy - wz) * worldX
        + (1.0 - 2.0 * (xx + zz)) * worldY
        + 2.0 * (yz + wx) * worldZ;
    *headZ = 2.0 * (xz + wy) * worldX
        + 2.0 * (yz - wx) * worldY
        + (1.0 - 2.0 * (xx + yy)) * worldZ;
}

bool N60BinauralProfileDescriptorApplyHeadPose(
    const N60BinauralProfileDescriptor * _Nonnull worldDescriptor,
    N60HeadPose pose,
    N60BinauralProfileDescriptor * _Nonnull headRelativeOut
) {
    if (worldDescriptor == NULL
        || headRelativeOut == NULL
        || !N60HeadPoseIsValid(pose)
        || !N60BinauralProfileDescriptorIsValid(worldDescriptor, UINT32_MAX)) {
        return false;
    }
    N60BinauralProfileDescriptor result = *worldDescriptor;
    const N60HeadQuaternion quaternion = N60HeadQuaternionForPose(pose);
    const double radiansToDegrees = 180.0 / 3.14159265358979323846;
    for (uint32_t channel = 0; channel < result.programLayout.channelCount; ++channel) {
        if (result.lfeMode == N60BinauralLFEModeEqualEar
            && result.programLayout.channels[channel] == N60ProgramChannelRoleLowFrequencyEffects) {
            continue;
        }
        double worldX = 0.0, worldY = 0.0, worldZ = 0.0;
        N60BinauralUnitVector(
            worldDescriptor->sources[channel].azimuthDegrees,
            worldDescriptor->sources[channel].elevationDegrees,
            &worldX,
            &worldY,
            &worldZ
        );
        double headX = 0.0, headY = 0.0, headZ = 0.0;
        N60HeadQuaternionRotateWorldToHead(
            quaternion, worldX, worldY, worldZ, &headX, &headY, &headZ
        );
        const double length = sqrt(headX * headX + headY * headY + headZ * headZ);
        if (!isfinite(length) || length <= 1.0e-12) return false;
        headX /= length;
        headY /= length;
        headZ /= length;
        result.sources[channel].azimuthDegrees = atan2(headY, headX) * radiansToDegrees;
        result.sources[channel].elevationDegrees = asin(fmax(-1.0, fmin(1.0, headZ))) * radiansToDegrees;
    }
    *headRelativeOut = result;
    return true;
}

bool N60SpatialCrossfadeStart(
    N60SpatialCrossfade * _Nonnull crossfade,
    uint32_t totalFrames
) {
    if (crossfade == NULL || totalFrames == 0u) return false;
    crossfade->totalFrames = totalFrames;
    crossfade->frameCursor = 0u;
    crossfade->active = true;
    return true;
}

float N60SpatialCrossfadeWeight(const N60SpatialCrossfade * _Nonnull crossfade) {
    if (crossfade == NULL || !crossfade->active || crossfade->totalFrames == 0u) return 1.0f;
    const float x = fminf(1.0f, (float)crossfade->frameCursor / (float)crossfade->totalFrames);
    return x * x * (3.0f - 2.0f * x);
}

void N60SpatialCrossfadeProcessStereo(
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

}  // extern "C"
