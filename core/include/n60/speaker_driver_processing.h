#ifndef N60SpeakerDriverProcessing_h
#define N60SpeakerDriverProcessing_h

#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

#include "n60/biquad.h"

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

bool N60SpeakerDriverProcessingRuntimeConfigure(
    N60SpeakerDriverProcessingRuntime *runtime,
    N60SpeakerDriverProcessingSnapshot snapshot
);

float N60SpeakerDriverProcessEQ(
    const N60SpeakerDriverBusSnapshot *snapshot,
    N60SpeakerDriverBusRuntime *runtime,
    float input
);

float N60SpeakerDriverProcessDelay(
    const N60SpeakerDriverBusSnapshot *snapshot,
    N60SpeakerDriverBusRuntime *runtime,
    float input
);

float N60SpeakerDriverProcessLimiter(
    const N60SpeakerDriverBusSnapshot *snapshot,
    N60SpeakerDriverBusRuntime *runtime,
    float input
);

void N60SpeakerDriverProcessingRuntimeProcessValues(
    N60SpeakerDriverProcessingRuntime *runtime,
    float values[N60_SPEAKER_DRIVER_BUS_COUNT]
);

#ifdef __cplusplus
}
#endif

#endif
