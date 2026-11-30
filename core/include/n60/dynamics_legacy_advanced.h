#ifndef N60_DYNAMICS_LEGACY_ADVANCED_H
#define N60_DYNAMICS_LEGACY_ADVANCED_H

/* E21 S12 part 6: core C++. Control plane only (builds a snapshot); no latency, rates 8 kHz to 384 kHz via the denoiser design, reset not applicable. */
#include "n60/dynamics_config.h"

#ifdef __cplusplus
extern "C" {
#endif

bool N60DynamicsSnapshotSetSpectralDenoiserLegacyAdvanced(
    N60DynamicsSnapshot *snapshot,
    double sampleRate,
    bool enabled,
    N60DenoiserTuning tuning,
    N60DenoiserQuality quality,
    float reductionAmount,
    float thresholdDBFS,
    bool protectedRangeEnabled,
    float protectedLowHz,
    float protectedHighHz,
    uint32_t profileRevision,
    N60DenoiserProfileCommand profileCommand,
    bool advancedTuningEnabled,
    float minimumGain,
    float legacyAttackMs,
    float legacyReleaseMs
);

#ifdef __cplusplus
}
#endif

#endif
