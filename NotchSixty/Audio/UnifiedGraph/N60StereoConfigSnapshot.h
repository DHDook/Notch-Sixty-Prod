#ifndef N60StereoConfigSnapshot_h
#define N60StereoConfigSnapshot_h

// E23 K2: the stereo configuration snapshot (`N60DSPGraphSnapshot`) and its setters, moved unchanged from
// the deleted stereo render kernel. Swift builds a configuration with these; `UnifiedGraphTranslator` reads it. E21 S12 ports them to
// C++ in `core/` (E23 Q1). The render half of the kernel no longer exists: the unified graph is the only render path.

#include <stdbool.h>
#include <stdint.h>

#include "../Realtime/N60RealtimeAttributes.h"

#include "n60/biquad.h"
#include "n60/active_quiet_zone.h"
#include "../Realtime/N60Convolution.h"
#include "n60/crossover.h"
#include "N60DynamicsConfigSnapshot.h"
#include "../Realtime/N60FractionalDelay.h"
#include "../Realtime/N60MixedPhase.h"
#include "../Realtime/N60Spatial.h"
#include "../Realtime/N60Protection.h"

#ifdef __cplusplus
extern "C" {
#endif


#define N60_MAX_EQ_BANDS 64
#define N60_MAX_EQ_COMPILED_SECTIONS_PER_BAND 8
#define N60_MAX_EQ_USER_RENDER_SLOTS (N60_MAX_EQ_BANDS * 2 * N60_MAX_EQ_COMPILED_SECTIONS_PER_BAND)
#define N60_MAX_EQ_MIXED_PHASE_RENDER_SLOTS (2u * N60_MIXED_PHASE_MAX_SECTIONS_PER_LANE)
#define N60_MAX_EQ_RENDER_SLOTS (N60_MAX_EQ_USER_RENDER_SLOTS + N60_MAX_EQ_MIXED_PHASE_RENDER_SLOTS)
#define N60_EQ_CHANNEL_LEFT 0x1u
#define N60_EQ_CHANNEL_RIGHT 0x2u
#define N60_EQ_CHANNEL_STEREO (N60_EQ_CHANNEL_LEFT | N60_EQ_CHANNEL_RIGHT)
#define N60_MAX_AUDITION_DELAY_FRAMES 131072u


typedef enum {
    N60AuditionModeProcessed = 0,
    N60AuditionModeReference = 1,
    N60AuditionModeDelta = 2,
} N60AuditionMode;

#define N60_AMBIENT_COMPENSATION_BAND_COUNT 3u

typedef struct {
    bool enabled;
    float levelGainLinear;
    N60BiquadBandSnapshot bands[N60_AMBIENT_COMPENSATION_BAND_COUNT];
    uint32_t transitionFrames;
} N60AmbientCompensationSnapshot;

typedef struct {
    bool enabled;
    uint32_t programSlot;
    uint64_t programGeneration;
    uint32_t tapCount;
    uint32_t partitionCount;
    uint32_t engineLatencyFrames;
    uint32_t declaredLatencyFrames;
} N60ConvolutionGraphState;

typedef struct {
    double sampleRate;
    uint32_t channelCount;
    float inputGainLinear;
    float headroomGainLinear;
    float outputGainLinear;
    float masterGainLinear;
    float balanceGainLeftLinear;
    float balanceGainRightLinear;
    N60SymmetryBalanceSnapshot symmetryBalance;
    N60SpeakerCrossfeedSnapshot speakerCrossfeed;
    N60CrosstalkCancellationSnapshot crosstalkCancellation;
    bool meteringEnabled;
    bool bypassed;
    N60AuditionMode auditionMode;
    N60InterChannelDelaySnapshot interChannelDelay;
    uint32_t latencyFrames;
    uint64_t generation;
    uint32_t gainTransitionFrames;
    bool eqBypassed;
    bool eqMidSideMode;
    bool mixedPhaseEnabled;
    uint32_t mixedPhaseCorrectionSectionCount;
    uint32_t eqBandCount;
    uint32_t eqTransitionFrames;
    // Keep the pre-PR23 band array representation intact; channel scope is a
    // parallel array so the proven linked-stereo path remains structurally stable.
    N60BiquadBandSnapshot eqBands[N60_MAX_EQ_RENDER_SLOTS];
    uint8_t eqBandChannelMasks[N60_MAX_EQ_RENDER_SLOTS];
    uint32_t crossoverTransitionFrames;
    N60CrossoverSnapshot crossover;
    N60DynamicsSnapshot dynamics;
    N60ProtectionSnapshot protection;
    N60AmbientCompensationSnapshot ambientCompensation;
    N60ActiveQuietZoneSnapshot activeQuietZone;
    N60ConvolutionGraphState convolution;
    N60ConvolutionGraphState roomCorrection;
    N60ConvolutionGraphState speakerIR;
} N60DSPGraphSnapshot;

N60DSPGraphSnapshot N60DSPGraphSnapshotMakeUnity(double sampleRate);
bool N60DSPGraphSnapshotSetMeteringEnabled(
    N60DSPGraphSnapshot * _Nonnull snapshot,
    bool enabled
);
void N60DSPGraphSnapshotClearEQ(N60DSPGraphSnapshot * _Nonnull snapshot);
bool N60DSPGraphSnapshotSetSymmetryBalance(
    N60DSPGraphSnapshot * _Nonnull snapshot,
    double position,
    bool enabled
);
bool N60DSPGraphSnapshotSetSpeakerCrossfeed(
    N60DSPGraphSnapshot * _Nonnull snapshot,
    double amount,
    bool enabled
);
bool N60DSPGraphSnapshotSetCrosstalkCancellation(
    N60DSPGraphSnapshot * _Nonnull snapshot,
    double amount,
    double headShadowFrequencyHz,
    bool enabled
);
bool N60DSPGraphSnapshotSetInterChannelDelay(
    N60DSPGraphSnapshot * _Nonnull snapshot,
    double signedDelayMs
);
bool N60DSPGraphSnapshotSetEQBand(
    N60DSPGraphSnapshot * _Nonnull snapshot,
    uint32_t bandIndex,
    N60BiquadFilterType type,
    double frequencyHz,
    double gainDB,
    double q,
    bool enabled
);
bool N60DSPGraphSnapshotSetEQBandForChannels(
    N60DSPGraphSnapshot * _Nonnull snapshot,
    uint32_t bandIndex,
    uint8_t channelMask,
    N60BiquadFilterType type,
    double frequencyHz,
    double gainDB,
    double q,
    bool enabled
);
bool N60DSPGraphSnapshotSetEQPreparedBandForChannels(
    N60DSPGraphSnapshot * _Nonnull snapshot,
    uint32_t bandIndex,
    uint8_t channelMask,
    N60BiquadFilterType type,
    double frequencyHz,
    double gainDB,
    double q,
    N60BiquadCoefficients coefficients,
    bool enabled
);
bool N60DSPGraphSnapshotSetEQPreparedBand(
    N60DSPGraphSnapshot * _Nonnull snapshot,
    uint32_t bandIndex,
    N60BiquadFilterType type,
    double frequencyHz,
    double gainDB,
    double q,
    N60BiquadCoefficients coefficients,
    bool enabled
);
bool N60DSPGraphSnapshotSetActiveAcousticsAdaptation(
    N60DSPGraphSnapshot * _Nonnull snapshot,
    double levelDB,
    double lowSupportDB,
    double presenceSupportDB,
    double detailSupportDB,
    bool enabled
);
bool N60DSPGraphSnapshotSetAmbientCompensation(
    N60DSPGraphSnapshot * _Nonnull snapshot,
    double levelDB,
    double lowSupportDB,
    double presenceSupportDB,
    double detailSupportDB,
    bool enabled
);

bool N60DSPGraphSnapshotSetActiveQuietZone(
    N60DSPGraphSnapshot * _Nonnull snapshot,
    const N60ActiveQuietZoneToneSnapshot * _Nullable tones,
    uint32_t toneCount,
    uint32_t transitionFrames,
    bool enabled
);
/// Sets the arm generation after N60DSPGraphSnapshotSetActiveQuietZone (which resets it to 0).
bool N60DSPGraphSnapshotSetActiveQuietZoneArmGeneration(
    N60DSPGraphSnapshot * _Nonnull snapshot,
    uint64_t armGeneration
);
/// Sets the anti-noise output clamp (linear) after N60DSPGraphSnapshotSetActiveQuietZone,
/// which resets it to the compile-time limit.
bool N60DSPGraphSnapshotSetActiveQuietZonePeakCap(
    N60DSPGraphSnapshot * _Nonnull snapshot,
    float peakCapLinear
);
/// E4 S20: the earned cap at arm (linear, 0 = none). The anti-noise clamp is then also held to a
/// ceiling that starts here and rises at most 3 dB per 5 s toward the requested cap.
bool N60DSPGraphSnapshotSetActiveQuietZoneInitialCap(
    N60DSPGraphSnapshot * _Nonnull snapshot,
    float initialCapLinear
);

/// E4 S21: per-tone excursion caps (linear peak per channel, one per tone, 0 = none; count 0
/// clears). They only lower the anti-noise.
bool N60DSPGraphSnapshotSetActiveQuietZoneToneCaps(
    N60DSPGraphSnapshot * _Nonnull snapshot,
    const float * _Nullable toneCapsLinear,
    uint32_t count
);
bool N60DSPGraphSnapshotSetCrossover(
    N60DSPGraphSnapshot * _Nonnull snapshot,
    double frequencyHz,
    N60CrossoverTopology topology,
    N60CrossoverMonitorMode monitorMode,
    float subGainLinear,
    bool subPolarityInverted,
    bool enabled
);
bool N60DSPGraphSnapshotSetSubPhaseAlignment(
    N60DSPGraphSnapshot * _Nonnull snapshot,
    double frequencyHz,
    double q,
    bool enabled
);
bool N60DSPGraphSnapshotSetConvolutionProgram(
    N60DSPGraphSnapshot * _Nonnull snapshot,
    uint32_t programSlot,
    N60ConvolutionProgramInfo programInfo,
    bool enabled
);
bool N60DSPGraphSnapshotSetRoomCorrectionProgram(
    N60DSPGraphSnapshot * _Nonnull snapshot,
    uint32_t programSlot,
    N60ConvolutionProgramInfo programInfo,
    bool enabled
);
bool N60DSPGraphSnapshotSetSpeakerIRProgram(
    N60DSPGraphSnapshot * _Nonnull snapshot,
    uint32_t programSlot,
    N60ConvolutionProgramInfo programInfo,
    bool enabled
);

#ifdef __cplusplus
}
#endif

#endif
