#ifndef N60_BASS_MANAGEMENT_H
#define N60_BASS_MANAGEMENT_H

#include "n60/nullability.h"
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>

#include "n60/crossover.h"
#include "n60/program_layout.h"

#ifdef __cplusplus
extern "C" {
#endif

#define N60_MAX_SUBWOOFER_OUTPUTS 4u
#define N60_SUBWOOFER_MAX_EQ_SECTIONS 8u
#define N60_SUBWOOFER_DELAY_CAPACITY_FRAMES 65536u
#define N60_SUBWOOFER_MAX_DELAY_FRAMES (N60_SUBWOOFER_DELAY_CAPACITY_FRAMES - 1u)

typedef struct {
    bool enabled;
    N60CrossoverSnapshot crossover;
    float redirectedBassToSub[N60_MAX_SUBWOOFER_OUTPUTS];
} N60BassManagedSourceSnapshot;

typedef struct {
    bool enabled;
    float gainLinear;
    bool polarityInverted;
    uint32_t delayFrames;
    uint32_t eqSectionCount;
    N60BiquadBandSnapshot eqSections[N60_SUBWOOFER_MAX_EQ_SECTIONS];
    /// Optional last-resort sample ceiling. This is not a mastering limiter;
    /// it is an emergency protection clamp for a physical sub output.
    bool protectionEnabled;
    float protectionCeilingLinear;
} N60SubwooferOutputSnapshot;

typedef struct {
    double sampleRate;
    N60ProgramChannelLayout programLayout;
    uint32_t subwooferCount;
    N60BassManagedSourceSnapshot sources[N60_MAX_PROGRAM_CHANNELS];

    /// Native LFE routing is intentionally independent of redirected bass.
    bool lfeLowPassEnabled;
    N60CrossoverSnapshot lfeLowPass;
    float lfeGainLinear;
    float lfeToSub[N60_MAX_SUBWOOFER_OUTPUTS];

    N60SubwooferOutputSnapshot subwoofers[N60_MAX_SUBWOOFER_OUTPUTS];
} N60MultichannelBassManagementSnapshot;

typedef struct {
    N60CrossoverPreciseState highPass[N60_MAX_CROSSOVER_SECTIONS];
    N60CrossoverPreciseState lowPass[N60_MAX_CROSSOVER_SECTIONS];
} N60BassManagedSourceRuntime;

typedef struct N60MultichannelBassManagementRuntime {
    N60BassManagedSourceRuntime sources[N60_MAX_PROGRAM_CHANNELS];
    N60CrossoverPreciseState lfeLowPass[N60_MAX_CROSSOVER_SECTIONS];
    N60BiquadState subEQ[N60_MAX_SUBWOOFER_OUTPUTS][N60_SUBWOOFER_MAX_EQ_SECTIONS];
    float * N60_NULLABLE subDelayBuffers[N60_MAX_SUBWOOFER_OUTPUTS];
    uint32_t subDelayWriteIndex;
    uint64_t protectionClampSamples[N60_MAX_SUBWOOFER_OUTPUTS];
    N60ProgramChannelLayout preparedLayout;
    uint32_t preparedSubwooferCount;
    bool prepared;
} N60MultichannelBassManagementRuntime;

N60SubwooferOutputSnapshot N60SubwooferOutputSnapshotMakeUnity(void);

N60MultichannelBassManagementSnapshot N60MultichannelBassManagementSnapshotMake(
    double sampleRate,
    N60ProgramChannelLayout programLayout,
    uint32_t subwooferCount
);

/// As `N60MultichannelBassManagementSnapshotMake`, written in place (E23 G114). Control plane; no allocation.
void N60MultichannelBassManagementSnapshotInit(
    N60MultichannelBassManagementSnapshot * N60_NONNULL snapshotOut,
    double sampleRate,
    N60ProgramChannelLayout programLayout,
    uint32_t subwooferCount
);

bool N60MultichannelBassManagementSetSourceCrossover(
    N60MultichannelBassManagementSnapshot * N60_NONNULL snapshot,
    uint32_t channelIndex,
    double frequencyHz,
    N60CrossoverTopology topology,
    bool enabled
);

bool N60MultichannelBassManagementSetRedirectedBassRoute(
    N60MultichannelBassManagementSnapshot * N60_NONNULL snapshot,
    uint32_t channelIndex,
    uint32_t subwooferIndex,
    float gainLinear
);

bool N60MultichannelBassManagementSetLFERoute(
    N60MultichannelBassManagementSnapshot * N60_NONNULL snapshot,
    uint32_t subwooferIndex,
    float gainLinear
);

bool N60MultichannelBassManagementSetLFEGain(
    N60MultichannelBassManagementSnapshot * N60_NONNULL snapshot,
    float gainLinear
);

bool N60MultichannelBassManagementSetLFELowPass(
    N60MultichannelBassManagementSnapshot * N60_NONNULL snapshot,
    double frequencyHz,
    N60CrossoverTopology topology,
    bool enabled
);

bool N60SubwooferOutputSetGain(
    N60MultichannelBassManagementSnapshot * N60_NONNULL snapshot,
    uint32_t subwooferIndex,
    float gainLinear
);

bool N60SubwooferOutputSetPolarityInverted(
    N60MultichannelBassManagementSnapshot * N60_NONNULL snapshot,
    uint32_t subwooferIndex,
    bool inverted
);

bool N60SubwooferOutputSetDelayFrames(
    N60MultichannelBassManagementSnapshot * N60_NONNULL snapshot,
    uint32_t subwooferIndex,
    uint32_t delayFrames
);

bool N60SubwooferOutputSetDelayMs(
    N60MultichannelBassManagementSnapshot * N60_NONNULL snapshot,
    uint32_t subwooferIndex,
    double delayMs
);

bool N60SubwooferOutputSetEQBand(
    N60MultichannelBassManagementSnapshot * N60_NONNULL snapshot,
    uint32_t subwooferIndex,
    uint32_t bandIndex,
    N60BiquadFilterType type,
    double frequencyHz,
    double gainDB,
    double q,
    bool enabled
);

bool N60SubwooferOutputSetProtection(
    N60MultichannelBassManagementSnapshot * N60_NONNULL snapshot,
    uint32_t subwooferIndex,
    float ceilingLinear,
    bool enabled
);

bool N60MultichannelBassManagementSnapshotIsValid(
    const N60MultichannelBassManagementSnapshot * N60_NULLABLE snapshot
);

N60MultichannelBassManagementRuntime * N60_NULLABLE N60MultichannelBassManagementRuntimeCreate(void);

void N60MultichannelBassManagementRuntimeDestroy(
    N60MultichannelBassManagementRuntime * N60_NULLABLE runtime
);

/// Control-plane preparation only. Clears all filter and delay history.
bool N60MultichannelBassManagementRuntimePrepare(
    N60MultichannelBassManagementRuntime * N60_NONNULL runtime,
    const N60MultichannelBassManagementSnapshot * N60_NONNULL snapshot
);

bool N60MultichannelBassManagementRuntimeIsPreparedForSnapshot(
    const N60MultichannelBassManagementRuntime * N60_NULLABLE runtime,
    const N60MultichannelBassManagementSnapshot * N60_NULLABLE snapshot
);

float N60BassManagementProcessCascade(
    float sample,
    const N60CrossoverPreciseCoefficients * N60_NONNULL coefficients,
    N60CrossoverPreciseState * N60_NONNULL states,
    uint32_t sectionCount
);

/// Realtime primitive. Produces bandwidth-managed speaker feeds in the original
/// semantic program order plus up to four distinct physical subwoofer feeds.
/// The native LFE program lane is consumed into the explicit LFE→Sub matrix and
/// is zeroed in speakerOutputs; it is never treated as a physical sub channel.
bool N60MultichannelBassManagementProcessFrame(
    N60MultichannelBassManagementRuntime * N60_NONNULL runtime,
    const N60MultichannelBassManagementSnapshot * N60_NONNULL snapshot,
    const float * N60_NONNULL programInput,
    float * N60_NONNULL speakerOutputs,
    float * N60_NONNULL subwooferOutputs
);

#ifdef __cplusplus
}
#endif

#endif
