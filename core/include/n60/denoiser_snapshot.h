#ifndef N60_DENOISER_SNAPSHOT_H
#define N60_DENOISER_SNAPSHOT_H

/* Spectral denoiser configuration snapshot (E21 S12 part 5, G52). The control-plane half of N60SpectralDenoiser: the
 * snapshot type, its enums and its design and validation functions, ported unchanged to core C++. The runtime
 * (N60SpectralDenoiser.c, render kernel only) keeps the processing half and includes this header. Control plane only:
 * never called from an audio callback. Rates: 8 kHz to 384 kHz. */
#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define N60_DENOISER_MAX_FFT_SIZE 4096u
#define N60_DENOISER_MAX_BINS (N60_DENOISER_MAX_FFT_SIZE / 2u + 1u)

typedef enum {
    N60DenoiserQualityQuality = 0,
    N60DenoiserQualityHigh = 1,
    N60DenoiserQualityUltra = 2,
} N60DenoiserQuality;

typedef enum {
    N60DenoiserTuningNatural = 0,
    N60DenoiserTuningStandard = 1,
    N60DenoiserTuningAggressive = 2,
    N60DenoiserTuningDehiss = 3,
    N60DenoiserTuningCustom = 4,
} N60DenoiserTuning;

typedef enum {
    N60DenoiserProfileCommandNone = 0,
    N60DenoiserProfileCommandCapture = 1,
    N60DenoiserProfileCommandReset = 2,
} N60DenoiserProfileCommand;

typedef struct {
    double sampleRate;
    bool enabled;
    N60DenoiserTuning tuning;
    N60DenoiserQuality quality;
    float reductionAmount;
    float thresholdDBFS;
    bool protectedRangeEnabled;
    float protectedLowHz;
    float protectedHighHz;
    uint32_t profileRevision;
    N60DenoiserProfileCommand profileCommand;
    uint32_t fftSize;
    uint32_t hopSize;
    uint32_t latencyFrames;
    float minimumGain;
    float decisionDirectedAlpha;
    float suppressionAttack;
    float suppressionRelease;
    uint32_t spectralSmoothingRadius;
    float dehissStrength;
} N60SpectralDenoiserSnapshot;

N60SpectralDenoiserSnapshot N60SpectralDenoiserSnapshotMakeBypassed(double sampleRate);

bool N60SpectralDenoiserSnapshotConfigure(
    N60SpectralDenoiserSnapshot *snapshot,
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
    N60DenoiserProfileCommand profileCommand
);

bool N60SpectralDenoiserSnapshotIsValid(
    N60SpectralDenoiserSnapshot snapshot,
    double sampleRate
);

#ifdef __cplusplus
}
#endif

#endif
