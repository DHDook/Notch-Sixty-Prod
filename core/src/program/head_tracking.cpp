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

static double clampPitch(double v) { return v < -90.0 ? -90.0 : (v > 90.0 ? 90.0 : v); }

N60HeadPose N60HeadPoseSmooth(N60HeadPose previous, N60HeadPose target, double alpha) {
    N60HeadPose r;
    r.yawDegrees = N60HeadPoseWrap180(previous.yawDegrees
        + N60HeadPoseWrap180(target.yawDegrees - previous.yawDegrees) * alpha);
    r.pitchDegrees = clampPitch(previous.pitchDegrees + (target.pitchDegrees - previous.pitchDegrees) * alpha);
    r.rollDegrees = N60HeadPoseWrap180(previous.rollDegrees
        + N60HeadPoseWrap180(target.rollDegrees - previous.rollDegrees) * alpha);
    return r;
}

static double boundedVelocity(double delta, double dt) {
    const double v = delta / dt;
    return v < -N60_HEAD_POSE_MAX_VELOCITY_DPS ? -N60_HEAD_POSE_MAX_VELOCITY_DPS
         : (v > N60_HEAD_POSE_MAX_VELOCITY_DPS ? N60_HEAD_POSE_MAX_VELOCITY_DPS : v);
}

N60HeadPose N60HeadPosePredict(N60HeadPose pose, N60HeadPose previous, double dt, double lead) {
    if (!(lead > 0.0) || !(dt > N60_HEAD_POSE_PREDICT_MIN_DT_S) || !(dt < N60_HEAD_POSE_PREDICT_MAX_DT_S)) return pose;
    const double yv = boundedVelocity(N60HeadPoseWrap180(pose.yawDegrees - previous.yawDegrees), dt);
    const double pv = boundedVelocity(pose.pitchDegrees - previous.pitchDegrees, dt);
    const double rv = boundedVelocity(N60HeadPoseWrap180(pose.rollDegrees - previous.rollDegrees), dt);
    N60HeadPose r;
    r.yawDegrees = N60HeadPoseWrap180(pose.yawDegrees + yv * lead);
    r.pitchDegrees = clampPitch(pose.pitchDegrees + pv * lead);
    r.rollDegrees = N60HeadPoseWrap180(pose.rollDegrees + rv * lead);
    return r;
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

}  // extern "C"
