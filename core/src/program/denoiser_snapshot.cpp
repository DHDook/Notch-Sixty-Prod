// Spectral denoiser configuration snapshot design and validation (E21 S12 part 5, G52); see n60/denoiser_snapshot.h.
#include "n60/denoiser_snapshot.h"

#include <cmath>
#include <cstddef>

// Unqualified C math names, as the C original used them (portable across libc++ and libstdc++).
using std::isfinite;
using std::fabs;
using std::floor;
using std::exp;
using std::sin;
using std::cos;
using std::pow;
using std::atan2;
using std::hypot;
using std::sqrt;
using std::fmin;
using std::fmax;

extern "C" {

static uint32_t fft_size_for_quality(N60DenoiserQuality quality) {
    switch (quality) {
    case N60DenoiserQualityQuality: return 1024u;
    case N60DenoiserQualityHigh: return 2048u;
    case N60DenoiserQualityUltra: return 4096u;
    default: return 0u;
    }
}

static bool quality_is_valid(N60DenoiserQuality quality) {
    return quality >= N60DenoiserQualityQuality && quality <= N60DenoiserQualityUltra;
}

static bool tuning_is_valid(N60DenoiserTuning tuning) {
    return tuning >= N60DenoiserTuningNatural && tuning <= N60DenoiserTuningCustom;
}

static bool command_is_valid(N60DenoiserProfileCommand command) {
    return command >= N60DenoiserProfileCommandNone && command <= N60DenoiserProfileCommandReset;
}

static void apply_tuning_defaults(N60SpectralDenoiserSnapshot *snapshot) {
    switch (snapshot->tuning) {
    case N60DenoiserTuningNatural:
        snapshot->minimumGain = 0.35f;
        snapshot->decisionDirectedAlpha = 0.97f;
        snapshot->suppressionAttack = 0.82f;
        snapshot->suppressionRelease = 0.45f;
        snapshot->spectralSmoothingRadius = 2;
        snapshot->dehissStrength = 0.0f;
        break;
    case N60DenoiserTuningAggressive:
        snapshot->minimumGain = 0.08f;
        snapshot->decisionDirectedAlpha = 0.94f;
        snapshot->suppressionAttack = 0.68f;
        snapshot->suppressionRelease = 0.30f;
        snapshot->spectralSmoothingRadius = 1;
        snapshot->dehissStrength = 0.0f;
        break;
    case N60DenoiserTuningDehiss:
        snapshot->minimumGain = 0.18f;
        snapshot->decisionDirectedAlpha = 0.96f;
        snapshot->suppressionAttack = 0.78f;
        snapshot->suppressionRelease = 0.35f;
        snapshot->spectralSmoothingRadius = 2;
        snapshot->dehissStrength = 1.0f;
        break;
    case N60DenoiserTuningCustom:
    case N60DenoiserTuningStandard:
    default:
        snapshot->minimumGain = 0.20f;
        snapshot->decisionDirectedAlpha = 0.96f;
        snapshot->suppressionAttack = 0.75f;
        snapshot->suppressionRelease = 0.35f;
        snapshot->spectralSmoothingRadius = 1;
        snapshot->dehissStrength = 0.0f;
        break;
    }
}

N60SpectralDenoiserSnapshot N60SpectralDenoiserSnapshotMakeBypassed(double sampleRate) {
    N60SpectralDenoiserSnapshot snapshot = {};
    snapshot.sampleRate = sampleRate;
    snapshot.enabled = false;
    snapshot.tuning = N60DenoiserTuningStandard;
    snapshot.quality = N60DenoiserQualityHigh;
    snapshot.reductionAmount = 0.5f;
    snapshot.thresholdDBFS = -60.0f;
    snapshot.protectedRangeEnabled = false;
    snapshot.protectedLowHz = 0.0f;
    snapshot.protectedHighHz = 150.0f;
    snapshot.profileRevision = 0;
    snapshot.profileCommand = N60DenoiserProfileCommandNone;
    snapshot.fftSize = fft_size_for_quality(snapshot.quality);
    snapshot.hopSize = snapshot.fftSize / 2u;
    snapshot.latencyFrames = snapshot.fftSize;
    apply_tuning_defaults(&snapshot);
    (void)sampleRate;
    return snapshot;
}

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
) {
    if (snapshot == NULL
        || !isfinite(sampleRate) || sampleRate < 8000.0 || sampleRate > 384000.0
        || !quality_is_valid(quality) || !tuning_is_valid(tuning) || !command_is_valid(profileCommand)
        || !isfinite(reductionAmount) || reductionAmount < 0.0f || reductionAmount > 1.0f
        || !isfinite(thresholdDBFS) || thresholdDBFS < -96.0f || thresholdDBFS > -30.0f
        || !isfinite(protectedLowHz) || !isfinite(protectedHighHz)
        || protectedLowHz < 0.0f || protectedHighHz < protectedLowHz
        || protectedHighHz > 20000.0f || protectedHighHz >= (float)(sampleRate * 0.5)) {
        return false;
    }

    N60SpectralDenoiserSnapshot configured = {};
    configured.sampleRate = sampleRate;
    configured.enabled = enabled;
    configured.tuning = tuning;
    configured.quality = quality;
    configured.reductionAmount = reductionAmount;
    configured.thresholdDBFS = thresholdDBFS;
    configured.protectedRangeEnabled = protectedRangeEnabled;
    configured.protectedLowHz = protectedLowHz;
    configured.protectedHighHz = protectedHighHz;
    configured.profileRevision = profileRevision;
    configured.profileCommand = profileCommand;
    configured.fftSize = fft_size_for_quality(quality);
    configured.hopSize = configured.fftSize / 2u;
    configured.latencyFrames = configured.fftSize;
    apply_tuning_defaults(&configured);
    *snapshot = configured;
    return true;
}

bool N60SpectralDenoiserSnapshotIsValid(N60SpectralDenoiserSnapshot snapshot, double sampleRate) {
    if (!isfinite(sampleRate) || sampleRate < 8000.0 || sampleRate > 384000.0
        || !isfinite(snapshot.sampleRate) || fabs(snapshot.sampleRate - sampleRate) > 0.5
        || !quality_is_valid(snapshot.quality) || !tuning_is_valid(snapshot.tuning)
        || !command_is_valid(snapshot.profileCommand)
        || !isfinite(snapshot.reductionAmount) || snapshot.reductionAmount < 0.0f || snapshot.reductionAmount > 1.0f
        || !isfinite(snapshot.thresholdDBFS) || snapshot.thresholdDBFS < -96.0f || snapshot.thresholdDBFS > -30.0f
        || !isfinite(snapshot.protectedLowHz) || !isfinite(snapshot.protectedHighHz)
        || snapshot.protectedLowHz < 0.0f || snapshot.protectedHighHz < snapshot.protectedLowHz
        || snapshot.protectedHighHz > 20000.0f || snapshot.protectedHighHz >= (float)(sampleRate * 0.5)
        || !isfinite(snapshot.minimumGain) || snapshot.minimumGain <= 0.0f || snapshot.minimumGain > 1.0f
        || !isfinite(snapshot.decisionDirectedAlpha) || snapshot.decisionDirectedAlpha < 0.0f || snapshot.decisionDirectedAlpha >= 1.0f
        || !isfinite(snapshot.suppressionAttack) || snapshot.suppressionAttack < 0.0f || snapshot.suppressionAttack >= 1.0f
        || !isfinite(snapshot.suppressionRelease) || snapshot.suppressionRelease < 0.0f || snapshot.suppressionRelease >= 1.0f
        || snapshot.spectralSmoothingRadius > 4u
        || !isfinite(snapshot.dehissStrength) || snapshot.dehissStrength < 0.0f || snapshot.dehissStrength > 2.0f) {
        return false;
    }
    uint32_t expected = fft_size_for_quality(snapshot.quality);
    return snapshot.fftSize == expected
        && snapshot.hopSize == expected / 2u
        && snapshot.latencyFrames == expected;
}

}
