// E23 K2: the stereo configuration snapshot setters, moved unchanged from the deleted stereo render kernel (E23 Q1).
#include "N60StereoConfigSnapshot.h"

#include <limits.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

#define N60_SNAPSHOT_SLOT_COUNT 2
#define N60_SNAPSHOT_ACQUIRE_ATTEMPTS 3
#define N60_EQ_TRANSITION_SECONDS 0.005
#define N60_GAIN_TRANSITION_SECONDS 0.005
#define N60_CROSSOVER_TRANSITION_SECONDS 0.008
#define N60_EQ_MIN_TRANSITION_FRAMES 32
#define N60_EQ_MAX_TRANSITION_FRAMES 4096
#define N60_GAIN_MIN_TRANSITION_FRAMES 32
#define N60_GAIN_MAX_TRANSITION_FRAMES 4096
#define N60_CROSSOVER_MIN_TRANSITION_FRAMES 64
#define N60_CROSSOVER_MAX_TRANSITION_FRAMES 8192

static bool channel_mask_is_valid(uint8_t channelMask) {
    return channelMask != 0 && (channelMask & ~N60_EQ_CHANNEL_STEREO) == 0;
}


static uint32_t transition_frames(double sampleRate, double seconds, uint32_t minimumFrames, uint32_t maximumFrames) {
    double requested = sampleRate * seconds;
    if (requested < (double)minimumFrames) return minimumFrames;
    if (requested > (double)maximumFrames) return maximumFrames;
    return (uint32_t)llround(requested);
}

static uint32_t eq_transition_frames_for_sample_rate(double sampleRate) {
    return transition_frames(sampleRate, N60_EQ_TRANSITION_SECONDS, N60_EQ_MIN_TRANSITION_FRAMES, N60_EQ_MAX_TRANSITION_FRAMES);
}

static uint32_t gain_transition_frames_for_sample_rate(double sampleRate) {
    return transition_frames(sampleRate, N60_GAIN_TRANSITION_SECONDS, N60_GAIN_MIN_TRANSITION_FRAMES, N60_GAIN_MAX_TRANSITION_FRAMES);
}

static uint32_t crossover_transition_frames_for_sample_rate(double sampleRate) {
    return transition_frames(sampleRate, N60_CROSSOVER_TRANSITION_SECONDS, N60_CROSSOVER_MIN_TRANSITION_FRAMES, N60_CROSSOVER_MAX_TRANSITION_FRAMES);
}


static uint64_t convolution_state_latency(N60ConvolutionGraphState state) {
    return state.enabled
        ? (uint64_t)state.engineLatencyFrames + state.declaredLatencyFrames
        : 0;
}

static bool set_convolution_graph_state(
    N60DSPGraphSnapshot *snapshot,
    N60ConvolutionGraphState *stateDestination,
    uint32_t programSlot,
    N60ConvolutionProgramInfo programInfo,
    bool enabled
) {
    if (snapshot == NULL || stateDestination == NULL) return false;

    uint64_t previousLatency = convolution_state_latency(*stateDestination);
    uint64_t baseLatency = snapshot->latencyFrames >= previousLatency
        ? (uint64_t)snapshot->latencyFrames - previousLatency
        : 0;

    N60ConvolutionGraphState state = {0};
    state.enabled = enabled;
    state.programSlot = programSlot;
    state.programGeneration = programInfo.generation;
    state.tapCount = programInfo.tapCount;
    state.partitionCount = programInfo.partitionCount;
    state.engineLatencyFrames = programInfo.engineLatencyFrames;
    state.declaredLatencyFrames = programInfo.declaredLatencyFrames;

    if (enabled && (!programInfo.prepared
        || programSlot >= N60_CONVOLUTION_PROGRAM_SLOTS
        || programInfo.generation == 0
        || programInfo.tapCount == 0
        || programInfo.engineLatencyFrames != N60_CONVOLUTION_PARTITION_FRAMES)) {
        return false;
    }

    uint64_t newLatency = enabled
        ? (uint64_t)programInfo.engineLatencyFrames + programInfo.declaredLatencyFrames
        : 0;
    if (baseLatency + newLatency > UINT32_MAX) return false;
    *stateDestination = state;
    snapshot->latencyFrames = (uint32_t)(baseLatency + newLatency);
    return true;
}

N60DSPGraphSnapshot N60DSPGraphSnapshotMakeUnity(double sampleRate) {
    N60DSPGraphSnapshot snapshot = {0};
    snapshot.sampleRate = sampleRate;
    snapshot.channelCount = 2;
    snapshot.inputGainLinear = 1.0f;
    snapshot.headroomGainLinear = 1.0f;
    snapshot.outputGainLinear = 1.0f;
    snapshot.masterGainLinear = 1.0f;
    snapshot.balanceGainLeftLinear = 1.0f;
    snapshot.balanceGainRightLinear = 1.0f;
    snapshot.symmetryBalance.enabled = false;
    snapshot.symmetryBalance.position = 0.0;
    snapshot.symmetryBalance.leftGainLinear = 1.0f;
    snapshot.symmetryBalance.rightGainLinear = 1.0f;
    snapshot.speakerCrossfeed.enabled = false;
    snapshot.speakerCrossfeed.amount = 0.0f;
    (void)N60CrosstalkCancellationDesign(sampleRate, 0.5, 700.0, false, &snapshot.crosstalkCancellation);
    snapshot.meteringEnabled = false;
    snapshot.bypassed = false;
    snapshot.auditionMode = N60AuditionModeProcessed;
    snapshot.interChannelDelay = N60InterChannelDelaySnapshotMakeBypassed();
    snapshot.latencyFrames = 0;
    snapshot.generation = 0;
    snapshot.gainTransitionFrames = gain_transition_frames_for_sample_rate(sampleRate);
    snapshot.eqBypassed = false;
    snapshot.mixedPhaseEnabled = false;
    snapshot.mixedPhaseCorrectionSectionCount = 0;
    snapshot.eqBandCount = 0;
    snapshot.eqTransitionFrames = eq_transition_frames_for_sample_rate(sampleRate);
    snapshot.crossoverTransitionFrames = crossover_transition_frames_for_sample_rate(sampleRate);
    snapshot.crossover = N60CrossoverSnapshotMakeBypassed();
    snapshot.dynamics = N60DynamicsSnapshotMakeBypassed(sampleRate);
    snapshot.protection = N60ProtectionSnapshotMakeBypassed(sampleRate);
    snapshot.ambientCompensation.enabled = false;
    snapshot.ambientCompensation.levelGainLinear = 1.0f;
    snapshot.ambientCompensation.transitionFrames =
        gain_transition_frames_for_sample_rate(sampleRate);
    snapshot.activeQuietZone =
        N60ActiveQuietZoneSnapshotMakeBypassed();
    snapshot.convolution.enabled = false;
    snapshot.convolution.programSlot = N60_CONVOLUTION_NO_PROGRAM;
    snapshot.roomCorrection.enabled = false;
    snapshot.roomCorrection.programSlot = N60_CONVOLUTION_NO_PROGRAM;
    snapshot.speakerIR.enabled = false;
    snapshot.speakerIR.programSlot = N60_CONVOLUTION_NO_PROGRAM;
    return snapshot;
}

bool N60DSPGraphSnapshotSetMeteringEnabled(
    N60DSPGraphSnapshot *snapshot,
    bool enabled
) {
    if (snapshot == NULL) return false;
    snapshot->meteringEnabled = enabled;
    return true;
}

void N60DSPGraphSnapshotClearEQ(N60DSPGraphSnapshot *snapshot) {
    if (snapshot == NULL) return;
    memset(snapshot->eqBands, 0, sizeof(snapshot->eqBands));
    memset(snapshot->eqBandChannelMasks, 0, sizeof(snapshot->eqBandChannelMasks));
    snapshot->eqBandCount = 0;
}

bool N60DSPGraphSnapshotSetSymmetryBalance(
    N60DSPGraphSnapshot *snapshot,
    double position,
    bool enabled
) {
    if (snapshot == NULL) return false;
    N60SymmetryBalanceSnapshot symmetry = {0};
    if (!N60SymmetryBalanceDesign(position, enabled, &symmetry)) return false;
    snapshot->symmetryBalance = symmetry;
    return true;
}

bool N60DSPGraphSnapshotSetSpeakerCrossfeed(
    N60DSPGraphSnapshot *snapshot,
    double amount,
    bool enabled
) {
    if (snapshot == NULL) return false;
    N60SpeakerCrossfeedSnapshot crossfeed = {0};
    if (!N60SpeakerCrossfeedDesign(amount, enabled, &crossfeed)) return false;
    snapshot->speakerCrossfeed = crossfeed;
    return true;
}

bool N60DSPGraphSnapshotSetCrosstalkCancellation(
    N60DSPGraphSnapshot *snapshot,
    double amount,
    double headShadowFrequencyHz,
    bool enabled
) {
    if (snapshot == NULL) return false;
    N60CrosstalkCancellationSnapshot cancellation = {0};
    if (!N60CrosstalkCancellationDesign(
            snapshot->sampleRate, amount, headShadowFrequencyHz, enabled, &cancellation)) return false;
    snapshot->crosstalkCancellation = cancellation;
    return true;
}

bool N60DSPGraphSnapshotSetInterChannelDelay(
    N60DSPGraphSnapshot *snapshot,
    double signedDelayMs
) {
    if (snapshot == NULL) return false;
    N60InterChannelDelaySnapshot delay = {0};
    if (!N60InterChannelDelaySnapshotMake(snapshot->sampleRate, signedDelayMs, &delay)) return false;
    snapshot->interChannelDelay = delay;
    return true;
}

bool N60DSPGraphSnapshotSetEQPreparedBandForChannels(
    N60DSPGraphSnapshot *snapshot,
    uint32_t bandIndex,
    uint8_t channelMask,
    N60BiquadFilterType type,
    double frequencyHz,
    double gainDB,
    double q,
    N60BiquadCoefficients coefficients,
    bool enabled
) {
    if (snapshot == NULL || bandIndex >= N60_MAX_EQ_RENDER_SLOTS) return false;
    if (enabled && !channel_mask_is_valid(channelMask)) return false;
    if (enabled && (!isfinite(frequencyHz) || frequencyHz <= 0.0
        || frequencyHz >= snapshot->sampleRate * 0.5
        || !isfinite(gainDB)
        || !isfinite(q) || q <= 0.0
        || !N60BiquadCoefficientsAreFinite(coefficients))) {
        return false;
    }

    N60BiquadBandSnapshot band = {0};
    band.enabled = enabled;
    band.type = type;
    band.frequencyHz = frequencyHz;
    band.gainDB = gainDB;
    band.q = q;
    band.coefficients = enabled ? coefficients : N60BiquadCoefficientsMakeIdentity();
    snapshot->eqBands[bandIndex] = band;
    snapshot->eqBandChannelMasks[bandIndex] = enabled ? channelMask : 0;
    if (snapshot->eqBandCount <= bandIndex) snapshot->eqBandCount = bandIndex + 1;
    return true;
}

bool N60DSPGraphSnapshotSetEQPreparedBand(
    N60DSPGraphSnapshot *snapshot,
    uint32_t bandIndex,
    N60BiquadFilterType type,
    double frequencyHz,
    double gainDB,
    double q,
    N60BiquadCoefficients coefficients,
    bool enabled
) {
    return N60DSPGraphSnapshotSetEQPreparedBandForChannels(
        snapshot, bandIndex, N60_EQ_CHANNEL_STEREO, type,
        frequencyHz, gainDB, q, coefficients, enabled
    );
}

bool N60DSPGraphSnapshotSetEQBandForChannels(
    N60DSPGraphSnapshot *snapshot,
    uint32_t bandIndex,
    uint8_t channelMask,
    N60BiquadFilterType type,
    double frequencyHz,
    double gainDB,
    double q,
    bool enabled
) {
    if (snapshot == NULL || bandIndex >= N60_MAX_EQ_RENDER_SLOTS) return false;
    if (enabled && !channel_mask_is_valid(channelMask)) return false;
    N60BiquadBandSnapshot band = {0};
    if (!N60BiquadBandSnapshotMake(type, snapshot->sampleRate, frequencyHz, gainDB, q, enabled, &band)) return false;
    snapshot->eqBands[bandIndex] = band;
    snapshot->eqBandChannelMasks[bandIndex] = enabled ? channelMask : 0;
    if (snapshot->eqBandCount <= bandIndex) snapshot->eqBandCount = bandIndex + 1;
    return true;
}

bool N60DSPGraphSnapshotSetEQBand(N60DSPGraphSnapshot *snapshot, uint32_t bandIndex, N60BiquadFilterType type, double frequencyHz, double gainDB, double q, bool enabled) {
    return N60DSPGraphSnapshotSetEQBandForChannels(
        snapshot,
        bandIndex,
        N60_EQ_CHANNEL_STEREO,
        type,
        frequencyHz,
        gainDB,
        q,
        enabled
    );
}

bool N60DSPGraphSnapshotSetActiveAcousticsAdaptation(
    N60DSPGraphSnapshot *snapshot,
    double levelDB,
    double lowSupportDB,
    double presenceSupportDB,
    double detailSupportDB,
    bool enabled
) {
    if (snapshot == NULL
        || !isfinite(levelDB)
        || levelDB < -6.0 || levelDB > 6.0
        || !isfinite(lowSupportDB)
        || !isfinite(presenceSupportDB)
        || !isfinite(detailSupportDB)
        || lowSupportDB < -2.0 || lowSupportDB > 2.0
        || presenceSupportDB < -3.0 || presenceSupportDB > 2.0
        || detailSupportDB < -1.5 || detailSupportDB > 1.5) {
        return false;
    }

    const N60BiquadFilterType types[
        N60_AMBIENT_COMPENSATION_BAND_COUNT
    ] = {
        N60BiquadFilterTypeLowShelf,
        N60BiquadFilterTypePeaking,
        N60BiquadFilterTypeHighShelf,
    };
    const double frequencies[
        N60_AMBIENT_COMPENSATION_BAND_COUNT
    ] = {120.0, 2200.0, 6500.0};
    const double gains[
        N60_AMBIENT_COMPENSATION_BAND_COUNT
    ] = {lowSupportDB, presenceSupportDB, detailSupportDB};
    const double qs[
        N60_AMBIENT_COMPENSATION_BAND_COUNT
    ] = {0.707, 0.85, 0.707};

    N60AmbientCompensationSnapshot prepared = {0};
    prepared.enabled = enabled;
    prepared.levelGainLinear = enabled
        ? (float)pow(10.0, levelDB / 20.0)
        : 1.0f;
    prepared.transitionFrames =
        gain_transition_frames_for_sample_rate(snapshot->sampleRate);
    for (uint32_t index = 0;
         index < N60_AMBIENT_COMPENSATION_BAND_COUNT;
         ++index) {
        const bool bandEnabled =
            enabled && fabs(gains[index]) > 0.0001;
        if (!N60BiquadBandSnapshotMake(
                types[index],
                snapshot->sampleRate,
                frequencies[index],
                gains[index],
                qs[index],
                bandEnabled,
                &prepared.bands[index]
            )) {
            return false;
        }
    }
    snapshot->ambientCompensation = prepared;
    return true;
}

bool N60DSPGraphSnapshotSetAmbientCompensation(
    N60DSPGraphSnapshot *snapshot,
    double levelDB,
    double lowSupportDB,
    double presenceSupportDB,
    double detailSupportDB,
    bool enabled
) {
    if (!isfinite(levelDB)
        || levelDB < 0.0 || levelDB > 6.0
        || !isfinite(lowSupportDB)
        || !isfinite(presenceSupportDB)
        || !isfinite(detailSupportDB)
        || lowSupportDB < 0.0 || lowSupportDB > 2.0
        || presenceSupportDB < 0.0 || presenceSupportDB > 2.0
        || detailSupportDB < 0.0 || detailSupportDB > 1.5) {
        return false;
    }
    return N60DSPGraphSnapshotSetActiveAcousticsAdaptation(
        snapshot,
        levelDB,
        lowSupportDB,
        presenceSupportDB,
        detailSupportDB,
        enabled
    );
}

bool N60DSPGraphSnapshotSetActiveQuietZone(
    N60DSPGraphSnapshot *snapshot,
    const N60ActiveQuietZoneToneSnapshot *tones,
    uint32_t toneCount,
    uint32_t transitionFrames,
    bool enabled
) {
    if (snapshot == NULL) return false;
    N60ActiveQuietZoneSnapshot prepared =
        N60ActiveQuietZoneSnapshotMakeBypassed();
    if (!N60ActiveQuietZoneSnapshotSet(
            &prepared,
            tones,
            toneCount,
            transitionFrames,
            snapshot->sampleRate,
            enabled)) {
        return false;
    }
    for (uint32_t index = 0u;
         index < prepared.toneCount;
         ++index) {
        if (prepared.tones[index].frequencyHz
                >= snapshot->sampleRate * 0.5) {
            return false;
        }
    }
    snapshot->activeQuietZone = prepared;
    return true;
}

bool N60DSPGraphSnapshotSetActiveQuietZoneArmGeneration(N60DSPGraphSnapshot *snapshot, uint64_t armGeneration) {
    if (snapshot == NULL) return false;
    snapshot->activeQuietZone.armGeneration = armGeneration;
    return true;
}

bool N60DSPGraphSnapshotSetActiveQuietZonePeakCap(N60DSPGraphSnapshot *snapshot, float peakCapLinear) {
    if (snapshot == NULL) return false;
    return N60ActiveQuietZoneSnapshotSetPeakCap(&snapshot->activeQuietZone, peakCapLinear);
}

bool N60DSPGraphSnapshotSetActiveQuietZoneInitialCap(N60DSPGraphSnapshot *snapshot, float initialCapLinear) {
    if (snapshot == NULL || !isfinite(initialCapLinear) || initialCapLinear < 0.0f) return false;
    snapshot->activeQuietZone.initialCapLinear = initialCapLinear;
    return true;
}

bool N60DSPGraphSnapshotSetActiveQuietZoneToneCaps(N60DSPGraphSnapshot *snapshot, const float *toneCapsLinear, uint32_t count) {
    if (snapshot == NULL) return false;
    return N60ActiveQuietZoneSnapshotSetToneCaps(&snapshot->activeQuietZone, toneCapsLinear, count);
}

bool N60DSPGraphSnapshotSetCrossover(N60DSPGraphSnapshot *snapshot, double frequencyHz, N60CrossoverTopology topology, N60CrossoverMonitorMode monitorMode, float subGainLinear, bool subPolarityInverted, bool enabled) {
    if (snapshot == NULL) return false;
    N60CrossoverSnapshot crossover = {0};
    if (!N60CrossoverSnapshotMake(snapshot->sampleRate, frequencyHz, topology, monitorMode, subGainLinear, subPolarityInverted, enabled, &crossover)) return false;
    snapshot->crossover = crossover;
    return true;
}

bool N60DSPGraphSnapshotSetSubPhaseAlignment(
    N60DSPGraphSnapshot *snapshot,
    double frequencyHz,
    double q,
    bool enabled
) {
    if (snapshot == NULL) return false;
    return N60CrossoverSnapshotSetSubPhaseAlignment(
        snapshot->sampleRate, frequencyHz, q, enabled, &snapshot->crossover
    );
}

bool N60DSPGraphSnapshotSetConvolutionProgram(
    N60DSPGraphSnapshot *snapshot,
    uint32_t programSlot,
    N60ConvolutionProgramInfo programInfo,
    bool enabled
) {
    if (snapshot == NULL) return false;
    return set_convolution_graph_state(
        snapshot,
        &snapshot->convolution,
        programSlot,
        programInfo,
        enabled
    );
}

bool N60DSPGraphSnapshotSetRoomCorrectionProgram(
    N60DSPGraphSnapshot *snapshot,
    uint32_t programSlot,
    N60ConvolutionProgramInfo programInfo,
    bool enabled
) {
    if (snapshot == NULL) return false;
    return set_convolution_graph_state(
        snapshot,
        &snapshot->roomCorrection,
        programSlot,
        programInfo,
        enabled
    );
}

bool N60DSPGraphSnapshotSetSpeakerIRProgram(
    N60DSPGraphSnapshot *snapshot,
    uint32_t programSlot,
    N60ConvolutionProgramInfo programInfo,
    bool enabled
) {
    if (snapshot == NULL) return false;
    return set_convolution_graph_state(
        snapshot,
        &snapshot->speakerIR,
        programSlot,
        programInfo,
        enabled
    );
}

