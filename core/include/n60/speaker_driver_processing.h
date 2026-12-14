#ifndef N60SpeakerDriverProcessing_h
#define N60SpeakerDriverProcessing_h

#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

#include "n60/biquad.h"

#include "n60/c_inline.h"

#ifdef __cplusplus
extern "C" {
#endif

#define N60_SPEAKER_DRIVER_BUS_COUNT 9u
#define N60_SPEAKER_DRIVER_MAX_EQ_SECTIONS 8u
// 50 ms at the product's validated 384 kHz ceiling, plus one guard frame.
#define N60_SPEAKER_DRIVER_MAX_DELAY_FRAMES 19201u

typedef struct {
    bool enabled;
    uint32_t eqSectionCount;
    N60BiquadCoefficients eqSections[N60_SPEAKER_DRIVER_MAX_EQ_SECTIONS];
    float trimLinear;
    bool polarityInverted;
    uint32_t integerDelayFrames;
    float fractionalDelay;
    float fractionalAllPassCoefficient;
    bool limiterEnabled;
    float limiterThresholdLinear;
    float limiterReleaseCoefficient;
} N60SpeakerDriverBusSnapshot;

typedef struct {
    bool valid;
    bool enabled;
    N60SpeakerDriverBusSnapshot buses[N60_SPEAKER_DRIVER_BUS_COUNT];
} N60SpeakerDriverProcessingSnapshot;

typedef struct {
    N60BiquadState eqStates[N60_SPEAKER_DRIVER_MAX_EQ_SECTIONS];
    float delayLine[N60_SPEAKER_DRIVER_MAX_DELAY_FRAMES];
    uint32_t delayWriteIndex;
    float fractionalInputHistory;
    float fractionalOutputHistory;
    float limiterGain;
} N60SpeakerDriverBusRuntime;

typedef struct {
    N60SpeakerDriverProcessingSnapshot snapshot;
    N60SpeakerDriverBusRuntime buses[N60_SPEAKER_DRIVER_BUS_COUNT];
} N60SpeakerDriverProcessingRuntime;

N60SpeakerDriverProcessingSnapshot
N60SpeakerDriverProcessingSnapshotMakeBypassed(void);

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
);

/* E21 S15 part 3e (G109): the per-bus scalars the Swift snapshot builder used to compute. Off-thread, no allocation.
 * integerDelayFrames + fractionalDelay = delayMilliseconds x rate / 1000 (floor and remainder); trimLinear and
 * limiterThresholdLinear = 10^(dB / 20) as float; limiterReleaseCoefficient = exp(-1 / (0.050 x rate)) as float (the
 * 50 ms one-pole release the limiter applies as gain = c gain + (1 - c)). Returns false, leaving *out untouched, when
 * the integer delay is negative, not finite or not below N60_SPEAKER_DRIVER_MAX_DELAY_FRAMES. */
typedef struct {
    uint32_t integerDelayFrames;
    float fractionalDelay;
    float trimLinear;
    float limiterThresholdLinear;
    float limiterReleaseCoefficient;
} N60SpeakerDriverBusScalars;

bool N60SpeakerDriverProcessingBusScalars(
    double delayMilliseconds,
    double trimDB,
    double limiterThresholdDBFS,
    double sampleRate,
    N60SpeakerDriverBusScalars *out
);

bool N60SpeakerDriverProcessingRuntimeConfigure(
    N60SpeakerDriverProcessingRuntime *runtime,
    N60SpeakerDriverProcessingSnapshot snapshot
);

N60_INLINE float N60SpeakerDriverProcessEQ(
    const N60SpeakerDriverBusSnapshot *snapshot,
    N60SpeakerDriverBusRuntime *runtime,
    float input
) {
    float value = input;
    for (uint32_t index = 0; index < snapshot->eqSectionCount; ++index) {
        value = N60BiquadProcessSample(
            snapshot->eqSections[index], &runtime->eqStates[index], value
        );
    }
    return value;
}

N60_INLINE float N60SpeakerDriverProcessDelay(
    const N60SpeakerDriverBusSnapshot *snapshot,
    N60SpeakerDriverBusRuntime *runtime,
    float input
) {
    float delayed = input;
    const uint32_t delayFrames = snapshot->integerDelayFrames;
    if (delayFrames > 0) {
        uint32_t index = runtime->delayWriteIndex;
        delayed = runtime->delayLine[index];
        runtime->delayLine[index] = input;
        index += 1;
        if (index >= delayFrames) index = 0;
        runtime->delayWriteIndex = index;
    }

    if (snapshot->fractionalDelay > 1.0e-7f) {
        const float coefficient = snapshot->fractionalAllPassCoefficient;
        const float output = coefficient * delayed
            + runtime->fractionalInputHistory
            - coefficient * runtime->fractionalOutputHistory;
        runtime->fractionalInputHistory = delayed;
        runtime->fractionalOutputHistory = output;
        delayed = output;
    }
    return delayed;
}

N60_INLINE float N60SpeakerDriverProcessLimiter(
    const N60SpeakerDriverBusSnapshot *snapshot,
    N60SpeakerDriverBusRuntime *runtime,
    float input
) {
    if (!snapshot->limiterEnabled) return input;
    const float magnitude = fabsf(input);
    float gain = runtime->limiterGain;
    if (magnitude > snapshot->limiterThresholdLinear && magnitude > 0.0f) {
        const float required = snapshot->limiterThresholdLinear / magnitude;
        if (required < gain) gain = required;
    } else {
        const float release = snapshot->limiterReleaseCoefficient;
        gain = release * gain + (1.0f - release);
        if (gain > 1.0f) gain = 1.0f;
    }
    runtime->limiterGain = gain;
    return input * gain;
}

N60_INLINE void N60SpeakerDriverProcessingRuntimeProcessValues(
    N60SpeakerDriverProcessingRuntime *runtime,
    float values[N60_SPEAKER_DRIVER_BUS_COUNT]
) {
    if (runtime == NULL || values == NULL || !runtime->snapshot.enabled) return;
    for (uint32_t bus = 0; bus < N60_SPEAKER_DRIVER_BUS_COUNT; ++bus) {
        const N60SpeakerDriverBusSnapshot *snapshot = &runtime->snapshot.buses[bus];
        if (!snapshot->enabled) continue;
        N60SpeakerDriverBusRuntime *busRuntime = &runtime->buses[bus];
        float value = values[bus];
        value = N60SpeakerDriverProcessEQ(snapshot, busRuntime, value);
        value = N60SpeakerDriverProcessDelay(snapshot, busRuntime, value);
        value *= snapshot->trimLinear;
        if (snapshot->polarityInverted) value = -value;
        value = N60SpeakerDriverProcessLimiter(snapshot, busRuntime, value);
        values[bus] = isfinite(value) ? value : 0.0f;
    }
}

/* E20 S11: block form of N60SpeakerDriverProcessingRuntimeProcessValues. `values` is N60_SPEAKER_DRIVER_BUS_COUNT arrays of
 * `n` samples (structure of arrays), processed in place. Each bus runs its EQ sections over the whole block (section by
 * section), then delay, trim, polarity, limiter and the finite check per sample; every state sees the same samples in the
 * same order as in the per-frame form, so the result is bit-identical to `n` ProcessValues calls. Realtime: no allocation. */
N60_INLINE void N60SpeakerDriverProcessingRuntimeProcessBlock(
    N60SpeakerDriverProcessingRuntime *runtime,
    float *const values[N60_SPEAKER_DRIVER_BUS_COUNT],
    uint32_t n
) {
    if (runtime == NULL || values == NULL || !runtime->snapshot.enabled) return;
    for (uint32_t bus = 0; bus < N60_SPEAKER_DRIVER_BUS_COUNT; ++bus) {
        const N60SpeakerDriverBusSnapshot *snapshot = &runtime->snapshot.buses[bus];
        if (!snapshot->enabled) continue;
        N60SpeakerDriverBusRuntime *busRuntime = &runtime->buses[bus];
        float *v = values[bus];
        for (uint32_t index = 0; index < snapshot->eqSectionCount; ++index) {
            const N60BiquadCoefficients c = snapshot->eqSections[index];
            N60BiquadState *state = &busRuntime->eqStates[index];
            for (uint32_t i = 0; i < n; ++i) v[i] = N60BiquadProcessSample(c, state, v[i]);
        }
        for (uint32_t i = 0; i < n; ++i) {
            float value = N60SpeakerDriverProcessDelay(snapshot, busRuntime, v[i]);
            value *= snapshot->trimLinear;
            if (snapshot->polarityInverted) value = -value;
            value = N60SpeakerDriverProcessLimiter(snapshot, busRuntime, value);
            v[i] = isfinite(value) ? value : 0.0f;
        }
    }
}

#ifdef __cplusplus
}
#endif

#endif
