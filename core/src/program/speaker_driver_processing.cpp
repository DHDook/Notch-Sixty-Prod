// E21 S12 part 8: ported from NotchSixty/Audio/Realtime/N60SpeakerDriverProcessing.h (header-only C) to core C++; same C types and function names.
#include "n60/speaker_driver_processing.h"

#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

extern "C" {

N60SpeakerDriverProcessingSnapshot
N60SpeakerDriverProcessingSnapshotMakeBypassed(void) {
    N60SpeakerDriverProcessingSnapshot snapshot = {};
    snapshot.valid = true;
    snapshot.enabled = false;
    for (uint32_t bus = 0; bus < N60_SPEAKER_DRIVER_BUS_COUNT; ++bus) {
        snapshot.buses[bus].trimLinear = 1.0f;
        snapshot.buses[bus].limiterThresholdLinear = 1.0f;
        snapshot.buses[bus].limiterReleaseCoefficient = 0.999f;
        for (uint32_t index = 0; index < N60_SPEAKER_DRIVER_MAX_EQ_SECTIONS; ++index) {
            snapshot.buses[bus].eqSections[index] = N60BiquadCoefficientsMakeIdentity();
        }
    }
    return snapshot;
}

bool N60SpeakerDriverProcessingSnapshotSetBus(
    N60SpeakerDriverProcessingSnapshot *snapshot,
    uint32_t busIndex,
    bool enabled,
    const N60BiquadCoefficients *eqSections,
    uint32_t eqSectionCount,
    float trimLinear,
    bool polarityInverted,
    uint32_t integerDelayFrames,
    float fractionalDelay,
    bool limiterEnabled,
    float limiterThresholdLinear,
    float limiterReleaseCoefficient
) {
    if (snapshot == NULL || !snapshot->valid
        || busIndex >= N60_SPEAKER_DRIVER_BUS_COUNT
        || eqSectionCount > N60_SPEAKER_DRIVER_MAX_EQ_SECTIONS
        || (eqSectionCount > 0 && eqSections == NULL)
        || !isfinite(trimLinear) || trimLinear < 0.0f
        || integerDelayFrames >= N60_SPEAKER_DRIVER_MAX_DELAY_FRAMES
        || !isfinite(fractionalDelay) || fractionalDelay < 0.0f || fractionalDelay >= 1.0f
        || !isfinite(limiterThresholdLinear) || limiterThresholdLinear <= 0.0f
        || limiterThresholdLinear > 1.0f
        || !isfinite(limiterReleaseCoefficient)
        || limiterReleaseCoefficient < 0.0f || limiterReleaseCoefficient >= 1.0f) {
        return false;
    }

    N60SpeakerDriverBusSnapshot configured = {};
    configured.enabled = enabled;
    configured.eqSectionCount = eqSectionCount;
    configured.trimLinear = trimLinear;
    configured.polarityInverted = polarityInverted;
    configured.integerDelayFrames = integerDelayFrames;
    configured.fractionalDelay = fractionalDelay;
    configured.fractionalAllPassCoefficient = fractionalDelay > 1.0e-7f
        ? (1.0f - fractionalDelay) / (1.0f + fractionalDelay)
        : 0.0f;
    configured.limiterEnabled = limiterEnabled;
    configured.limiterThresholdLinear = limiterThresholdLinear;
    configured.limiterReleaseCoefficient = limiterReleaseCoefficient;
    for (uint32_t index = 0; index < N60_SPEAKER_DRIVER_MAX_EQ_SECTIONS; ++index) {
        configured.eqSections[index] = index < eqSectionCount
            ? eqSections[index]
            : N60BiquadCoefficientsMakeIdentity();
    }

    snapshot->buses[busIndex] = configured;
    if (enabled) snapshot->enabled = true;
    return true;
}

bool N60SpeakerDriverProcessingBusScalars(
    double delayMilliseconds,
    double trimDB,
    double limiterThresholdDBFS,
    double sampleRate,
    N60SpeakerDriverBusScalars *out
) {
    if (out == NULL) return false;
    const double exactDelay = delayMilliseconds * sampleRate / 1000.0;
    const double integerDelay = floor(exactDelay);
    if (!(integerDelay >= 0.0) || !(integerDelay < (double)N60_SPEAKER_DRIVER_MAX_DELAY_FRAMES)) return false;
    out->integerDelayFrames = (uint32_t)integerDelay;
    out->fractionalDelay = (float)(exactDelay - integerDelay);
    out->trimLinear = (float)pow(10.0, trimDB / 20.0);
    out->limiterThresholdLinear = (float)pow(10.0, limiterThresholdDBFS / 20.0);
    out->limiterReleaseCoefficient = (float)exp(-1.0 / (0.050 * sampleRate));
    return true;
}

bool N60SpeakerDriverProcessingRuntimeConfigure(
    N60SpeakerDriverProcessingRuntime *runtime,
    N60SpeakerDriverProcessingSnapshot snapshot
) {
    if (runtime == NULL || !snapshot.valid) return false;
    memset(runtime, 0, sizeof(*runtime));
    runtime->snapshot = snapshot;
    for (uint32_t bus = 0; bus < N60_SPEAKER_DRIVER_BUS_COUNT; ++bus) {
        runtime->buses[bus].limiterGain = 1.0f;
    }
    return true;
}

}  // extern "C"
