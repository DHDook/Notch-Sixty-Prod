// E21 S12 part 8: ported from NotchSixty/Audio/Realtime/N60HeadphoneDSP.h (header-only C) to core C++; same C types and function names.
#include "n60/headphone_dsp.h"

#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>

extern "C" {

N60HeadphoneChannelCorrectionSnapshot N60HeadphoneChannelCorrectionMakeUnity(void) {
    N60HeadphoneChannelCorrectionSnapshot correction = {};
    correction.gainLinear = 1.0f;
    return correction;
}

N60HeadphoneCrossfeedSnapshot N60HeadphoneCrossfeedMakeBypassed(void) {
    N60HeadphoneCrossfeedSnapshot crossfeed = {};
    crossfeed.virtualSpeakerAngleDegrees = 30.0;
    crossfeed.headRadiusMeters = 0.0875;
    crossfeed.headShadowFrequencyHz = 700.0;
    return crossfeed;
}

N60HeadphoneDSPSnapshot N60HeadphoneDSPSnapshotMakeUnity(double sampleRate) {
    N60HeadphoneDSPSnapshot snapshot = {};
    if (!isfinite(sampleRate) || sampleRate <= 0.0) return snapshot;
    snapshot.sampleRate = sampleRate;
    snapshot.headroomGainLinear = 1.0f;
    snapshot.targetCurveKind = N60HeadphoneTargetCurveNeutral;
    snapshot.channels[0] = N60HeadphoneChannelCorrectionMakeUnity();
    snapshot.channels[1] = N60HeadphoneChannelCorrectionMakeUnity();
    snapshot.crossfeed = N60HeadphoneCrossfeedMakeBypassed();
    return snapshot;
}

bool N60HeadphoneDSPSetTargetCurveKind(
    N60HeadphoneDSPSnapshot * _Nonnull snapshot,
    N60HeadphoneTargetCurveKind targetCurveKind
) {
    if (snapshot == NULL
        || targetCurveKind < N60HeadphoneTargetCurveNeutral
        || targetCurveKind > N60HeadphoneTargetCurveCustom) {
        return false;
    }
    snapshot->targetCurveKind = targetCurveKind;
    return true;
}

bool N60HeadphoneDSPSetHeadroomAttenuationDB(
    N60HeadphoneDSPSnapshot * _Nonnull snapshot,
    double attenuationDB
) {
    if (snapshot == NULL
        || !isfinite(attenuationDB)
        || attenuationDB < 0.0
        || attenuationDB > 30.0) {
        return false;
    }
    snapshot->headroomGainLinear = (float)pow(10.0, -attenuationDB / 20.0);
    return isfinite(snapshot->headroomGainLinear) && snapshot->headroomGainLinear > 0.0f;
}

bool N60HeadphoneDSPSetChannelGain(
    N60HeadphoneDSPSnapshot * _Nonnull snapshot,
    uint32_t channelIndex,
    float gainLinear
) {
    if (snapshot == NULL
        || channelIndex >= N60_HEADPHONE_CHANNEL_COUNT
        || !isfinite(gainLinear)
        || gainLinear < 0.0f
        || gainLinear > 4.0f) {
        return false;
    }
    snapshot->channels[channelIndex].gainLinear = gainLinear;
    return true;
}

bool N60HeadphoneDSPSetChannelPolarityInverted(
    N60HeadphoneDSPSnapshot * _Nonnull snapshot,
    uint32_t channelIndex,
    bool inverted
) {
    if (snapshot == NULL || channelIndex >= N60_HEADPHONE_CHANNEL_COUNT) return false;
    snapshot->channels[channelIndex].polarityInverted = inverted;
    return true;
}

bool N60HeadphoneDSPSetChannelDelayFrames(
    N60HeadphoneDSPSnapshot * _Nonnull snapshot,
    uint32_t channelIndex,
    uint32_t delayFrames
) {
    if (snapshot == NULL
        || channelIndex >= N60_HEADPHONE_CHANNEL_COUNT
        || delayFrames > N60_HEADPHONE_MAX_DELAY_FRAMES) {
        return false;
    }
    snapshot->channels[channelIndex].delayFrames = delayFrames;
    return true;
}

bool N60HeadphoneDSPSetChannelDelayMs(
    N60HeadphoneDSPSnapshot * _Nonnull snapshot,
    uint32_t channelIndex,
    double delayMs
) {
    if (snapshot == NULL
        || channelIndex >= N60_HEADPHONE_CHANNEL_COUNT
        || !isfinite(snapshot->sampleRate)
        || snapshot->sampleRate <= 0.0
        || !isfinite(delayMs)
        || delayMs < 0.0) {
        return false;
    }
    const double frames = snapshot->sampleRate * delayMs * 0.001;
    if (!isfinite(frames) || frames > (double)N60_HEADPHONE_MAX_DELAY_FRAMES) return false;
    return N60HeadphoneDSPSetChannelDelayFrames(snapshot, channelIndex, (uint32_t)llround(frames));
}

bool N60HeadphoneDSPSetChannelEQBand(
    N60HeadphoneDSPSnapshot * _Nonnull snapshot,
    uint32_t channelIndex,
    uint32_t bandIndex,
    N60BiquadFilterType type,
    double frequencyHz,
    double gainDB,
    double q,
    bool enabled
) {
    if (snapshot == NULL
        || channelIndex >= N60_HEADPHONE_CHANNEL_COUNT
        || bandIndex >= N60_HEADPHONE_MAX_EQ_SECTIONS) {
        return false;
    }
    N60BiquadBandSnapshot band = {};
    if (!N60BiquadBandSnapshotMake(
            type,
            snapshot->sampleRate,
            frequencyHz,
            gainDB,
            q,
            enabled,
            &band)) {
        return false;
    }
    N60HeadphoneChannelCorrectionSnapshot *channel = &snapshot->channels[channelIndex];
    channel->eqSections[bandIndex] = band;
    if (channel->eqSectionCount <= bandIndex) channel->eqSectionCount = bandIndex + 1u;
    return true;
}

bool N60HeadphoneDSPSetCrossfeed(
    N60HeadphoneDSPSnapshot * _Nonnull snapshot,
    float amount,
    double virtualSpeakerAngleDegrees,
    double headRadiusMeters,
    double headShadowFrequencyHz,
    bool enabled
) {
    if (snapshot == NULL
        || !isfinite(snapshot->sampleRate)
        || snapshot->sampleRate <= 0.0
        || !isfinite(amount)
        || amount < 0.0f
        || amount > 1.0f
        || !isfinite(virtualSpeakerAngleDegrees)
        || virtualSpeakerAngleDegrees < 15.0
        || virtualSpeakerAngleDegrees > 90.0
        || !isfinite(headRadiusMeters)
        || headRadiusMeters < 0.06
        || headRadiusMeters > 0.12
        || !isfinite(headShadowFrequencyHz)
        || headShadowFrequencyHz < 200.0
        || headShadowFrequencyHz >= snapshot->sampleRate * 0.5) {
        return false;
    }

    const double radians = virtualSpeakerAngleDegrees * (3.14159265358979323846 / 180.0);
    const double delaySeconds = (headRadiusMeters / N60_HEADPHONE_SPEED_OF_SOUND_MPS) * sin(radians);
    const double delayFrames = snapshot->sampleRate * delaySeconds;
    if (!isfinite(delayFrames) || delayFrames > (double)N60_HEADPHONE_MAX_DELAY_FRAMES) return false;

    const double alpha = 1.0 - exp(-2.0 * 3.14159265358979323846 * headShadowFrequencyHz / snapshot->sampleRate);
    if (!isfinite(alpha) || alpha <= 0.0 || alpha > 1.0) return false;

    snapshot->crossfeed.enabled = enabled;
    snapshot->crossfeed.amount = amount;
    snapshot->crossfeed.virtualSpeakerAngleDegrees = virtualSpeakerAngleDegrees;
    snapshot->crossfeed.headRadiusMeters = headRadiusMeters;
    snapshot->crossfeed.headShadowFrequencyHz = headShadowFrequencyHz;
    snapshot->crossfeed.contralateralDelayFrames = (uint32_t)llround(delayFrames);
    snapshot->crossfeed.lowBandMix = 0.5f * amount;
    snapshot->crossfeed.lowPassAlpha = (float)alpha;
    return true;
}

bool N60HeadphoneDSPSnapshotIsValid(
    const N60HeadphoneDSPSnapshot * _Nullable snapshot
) {
    if (snapshot == NULL
        || !isfinite(snapshot->sampleRate)
        || snapshot->sampleRate <= 0.0
        || !isfinite(snapshot->headroomGainLinear)
        || snapshot->headroomGainLinear <= 0.0f
        || snapshot->headroomGainLinear > 1.0f
        || snapshot->targetCurveKind < N60HeadphoneTargetCurveNeutral
        || snapshot->targetCurveKind > N60HeadphoneTargetCurveCustom) {
        return false;
    }

    for (uint32_t channelIndex = 0; channelIndex < N60_HEADPHONE_CHANNEL_COUNT; ++channelIndex) {
        const N60HeadphoneChannelCorrectionSnapshot channel = snapshot->channels[channelIndex];
        if (!isfinite(channel.gainLinear)
            || channel.gainLinear < 0.0f
            || channel.gainLinear > 4.0f
            || channel.delayFrames > N60_HEADPHONE_MAX_DELAY_FRAMES
            || channel.eqSectionCount > N60_HEADPHONE_MAX_EQ_SECTIONS) {
            return false;
        }
        for (uint32_t section = 0; section < channel.eqSectionCount; ++section) {
            if (channel.eqSections[section].enabled
                && !N60BiquadCoefficientsAreFinite(channel.eqSections[section].coefficients)) {
                return false;
            }
        }
    }

    const N60HeadphoneCrossfeedSnapshot crossfeed = snapshot->crossfeed;
    if (!isfinite(crossfeed.amount)
        || crossfeed.amount < 0.0f
        || crossfeed.amount > 1.0f
        || !isfinite(crossfeed.virtualSpeakerAngleDegrees)
        || crossfeed.virtualSpeakerAngleDegrees < 15.0
        || crossfeed.virtualSpeakerAngleDegrees > 90.0
        || !isfinite(crossfeed.headRadiusMeters)
        || crossfeed.headRadiusMeters < 0.06
        || crossfeed.headRadiusMeters > 0.12
        || !isfinite(crossfeed.headShadowFrequencyHz)
        || crossfeed.headShadowFrequencyHz < 200.0
        || crossfeed.headShadowFrequencyHz >= snapshot->sampleRate * 0.5
        || crossfeed.contralateralDelayFrames > N60_HEADPHONE_MAX_DELAY_FRAMES
        || !isfinite(crossfeed.lowBandMix)
        || crossfeed.lowBandMix < 0.0f
        || crossfeed.lowBandMix > 0.5f
        || !isfinite(crossfeed.lowPassAlpha)
        || crossfeed.lowPassAlpha < 0.0f
        || crossfeed.lowPassAlpha > 1.0f) {
        return false;
    }
    return true;
}

N60HeadphoneDSPRuntime * _Nullable N60HeadphoneDSPRuntimeCreate(void) {
    return (N60HeadphoneDSPRuntime *)calloc(1u, sizeof(N60HeadphoneDSPRuntime));
}

void N60HeadphoneDSPRuntimeDestroy(N60HeadphoneDSPRuntime * _Nullable runtime) {
    free(runtime);
}

bool N60HeadphoneDSPRuntimePrepare(
    N60HeadphoneDSPRuntime * _Nonnull runtime,
    const N60HeadphoneDSPSnapshot * _Nonnull snapshot
) {
    if (runtime == NULL || snapshot == NULL || !N60HeadphoneDSPSnapshotIsValid(snapshot)) return false;
    memset(runtime, 0, sizeof(*runtime));
    runtime->prepared = true;
    runtime->preparedSampleRate = snapshot->sampleRate;
    return true;
}

}  // extern "C"
