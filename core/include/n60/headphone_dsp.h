#ifndef N60HeadphoneDSP_h
#define N60HeadphoneDSP_h

#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>

#include "n60/biquad.h"

#ifdef __cplusplus
extern "C" {
#endif

#define N60_HEADPHONE_CHANNEL_COUNT 2u
#define N60_HEADPHONE_MAX_EQ_SECTIONS 16u
#define N60_HEADPHONE_DELAY_CAPACITY_FRAMES 4096u
#define N60_HEADPHONE_MAX_DELAY_FRAMES (N60_HEADPHONE_DELAY_CAPACITY_FRAMES - 1u)
#define N60_HEADPHONE_SPEED_OF_SOUND_MPS 343.0

typedef enum {
    N60HeadphoneTargetCurveNeutral = 0,
    N60HeadphoneTargetCurveDiffuseField = 1,
    N60HeadphoneTargetCurveCustom = 2,
} N60HeadphoneTargetCurveKind;

typedef struct {
    float gainLinear;
    bool polarityInverted;
    uint32_t delayFrames;
    uint32_t eqSectionCount;
    N60BiquadBandSnapshot eqSections[N60_HEADPHONE_MAX_EQ_SECTIONS];
} N60HeadphoneChannelCorrectionSnapshot;

typedef struct {
    bool enabled;
    /// User strength 0...1. Internally maps to at most a 50% low-frequency
    /// contralateral blend so the low band approaches mono without swapping.
    float amount;
    double virtualSpeakerAngleDegrees;
    double headRadiusMeters;
    double headShadowFrequencyHz;
    uint32_t contralateralDelayFrames;
    float lowBandMix;
    float lowPassAlpha;
} N60HeadphoneCrossfeedSnapshot;

typedef struct {
    double sampleRate;
    float headroomGainLinear;
    N60HeadphoneTargetCurveKind targetCurveKind;
    N60HeadphoneChannelCorrectionSnapshot channels[N60_HEADPHONE_CHANNEL_COUNT];
    N60HeadphoneCrossfeedSnapshot crossfeed;
} N60HeadphoneDSPSnapshot;

typedef struct N60HeadphoneDSPRuntime {
    N60BiquadState eqStates[N60_HEADPHONE_CHANNEL_COUNT][N60_HEADPHONE_MAX_EQ_SECTIONS];
    float channelDelay[N60_HEADPHONE_CHANNEL_COUNT][N60_HEADPHONE_DELAY_CAPACITY_FRAMES];
    float crossfeedDelay[N60_HEADPHONE_CHANNEL_COUNT][N60_HEADPHONE_DELAY_CAPACITY_FRAMES];
    uint32_t channelDelayWriteIndex;
    uint32_t crossfeedDelayWriteIndex;
    float localLow[N60_HEADPHONE_CHANNEL_COUNT];
    float delayedLow[N60_HEADPHONE_CHANNEL_COUNT];
    bool prepared;
    double preparedSampleRate;
} N60HeadphoneDSPRuntime;

N60HeadphoneChannelCorrectionSnapshot N60HeadphoneChannelCorrectionMakeUnity(void);

N60HeadphoneCrossfeedSnapshot N60HeadphoneCrossfeedMakeBypassed(void);

N60HeadphoneDSPSnapshot N60HeadphoneDSPSnapshotMakeUnity(double sampleRate);

bool N60HeadphoneDSPSetTargetCurveKind(
    N60HeadphoneDSPSnapshot * _Nonnull snapshot,
    N60HeadphoneTargetCurveKind targetCurveKind
);

bool N60HeadphoneDSPSetHeadroomAttenuationDB(
    N60HeadphoneDSPSnapshot * _Nonnull snapshot,
    double attenuationDB
);

bool N60HeadphoneDSPSetChannelGain(
    N60HeadphoneDSPSnapshot * _Nonnull snapshot,
    uint32_t channelIndex,
    float gainLinear
);

bool N60HeadphoneDSPSetChannelPolarityInverted(
    N60HeadphoneDSPSnapshot * _Nonnull snapshot,
    uint32_t channelIndex,
    bool inverted
);

bool N60HeadphoneDSPSetChannelDelayFrames(
    N60HeadphoneDSPSnapshot * _Nonnull snapshot,
    uint32_t channelIndex,
    uint32_t delayFrames
);

bool N60HeadphoneDSPSetChannelDelayMs(
    N60HeadphoneDSPSnapshot * _Nonnull snapshot,
    uint32_t channelIndex,
    double delayMs
);

bool N60HeadphoneDSPSetChannelEQBand(
    N60HeadphoneDSPSnapshot * _Nonnull snapshot,
    uint32_t channelIndex,
    uint32_t bandIndex,
    N60BiquadFilterType type,
    double frequencyHz,
    double gainDB,
    double q,
    bool enabled
);

/// Control-plane design for frequency-dependent acoustic crossfeed.
///
/// This is intentionally not an HRTF/binaural renderer. It models the two cues
/// a simple speaker crossfeed needs: a low-frequency contralateral path and an
/// interaural time difference derived from virtual speaker angle/head radius.
/// PR57 owns full SOFA/HRTF/BRIR binaural rendering.
bool N60HeadphoneDSPSetCrossfeed(
    N60HeadphoneDSPSnapshot * _Nonnull snapshot,
    float amount,
    double virtualSpeakerAngleDegrees,
    double headRadiusMeters,
    double headShadowFrequencyHz,
    bool enabled
);

bool N60HeadphoneDSPSnapshotIsValid(
    const N60HeadphoneDSPSnapshot * _Nullable snapshot
);

N60HeadphoneDSPRuntime * _Nullable N60HeadphoneDSPRuntimeCreate(void);

void N60HeadphoneDSPRuntimeDestroy(N60HeadphoneDSPRuntime * _Nullable runtime);

/// Control-plane preparation only. Clears EQ, delay, and crossfeed history.
bool N60HeadphoneDSPRuntimePrepare(
    N60HeadphoneDSPRuntime * _Nonnull runtime,
    const N60HeadphoneDSPSnapshot * _Nonnull snapshot
);

bool N60HeadphoneDSPRuntimeIsPreparedForSnapshot(
    const N60HeadphoneDSPRuntime * _Nullable runtime,
    const N60HeadphoneDSPSnapshot * _Nullable snapshot
);

float N60HeadphoneSanitizeSample(float sample);

void N60HeadphoneCrossfeedProcess(
    N60HeadphoneDSPRuntime * _Nonnull runtime,
    const N60HeadphoneCrossfeedSnapshot * _Nonnull crossfeed,
    float inputLeft,
    float inputRight,
    float * _Nonnull outputLeft,
    float * _Nonnull outputRight
);

float N60HeadphoneApplyChannelCorrection(
    N60HeadphoneDSPRuntime * _Nonnull runtime,
    const N60HeadphoneChannelCorrectionSnapshot * _Nonnull channel,
    uint32_t channelIndex,
    float sample
);

/// Realtime-safe stereo headphone stage. Crossfeed is applied before device
/// correction so the hardware/profile correction remains the final linear
/// compensation layer. The app's existing protection/true-peak stage should
/// remain downstream when this processor is integrated into the live graph.
bool N60HeadphoneDSPProcessStereoFrame(
    N60HeadphoneDSPRuntime * _Nonnull runtime,
    const N60HeadphoneDSPSnapshot * _Nonnull snapshot,
    float inputLeft,
    float inputRight,
    float * _Nonnull outputLeft,
    float * _Nonnull outputRight
);

#ifdef __cplusplus
}
#endif

#endif
