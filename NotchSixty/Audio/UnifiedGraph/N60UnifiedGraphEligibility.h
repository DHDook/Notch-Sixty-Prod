#ifndef N60UnifiedGraphEligibility_h
#define N60UnifiedGraphEligibility_h

// E6 S8: decides, on the control thread, whether a kernel DSP snapshot can be rendered
// by libn60core without changing what the listener hears. Anything the core stages do
// not yet reproduce keeps the kernel path (the stereo callback falls back per snapshot).
// Pure function of the snapshot; no allocation; never called from the audio callback.

#include <stdbool.h>
#include <math.h>
#include <stdint.h>
#include <string.h>

#include "N60StereoConfigSnapshot.h"

#ifdef __cplusplus
extern "C" {
#endif

// Mirrors N60_GRAPH_MAX_DELAY_FRAMES in core/include/n60/graph.h without including it here.
#define N60_GRAPH_MAX_DELAY_FRAMES_C 4194304u

typedef enum {
    N60UnifiedGraphSupported = 0,
    N60UnifiedGraphUnsupportedBypassOrAudition = 1,
    N60UnifiedGraphUnsupportedMidSideOrMixedPhase = 2,
    N60UnifiedGraphUnsupportedEQSection = 3,
    N60UnifiedGraphUnsupportedSpatial = 4,
    N60UnifiedGraphUnsupportedCrossover = 5,
    N60UnifiedGraphUnsupportedDynamics = 6,
    N60UnifiedGraphUnsupportedProtection = 7,
    N60UnifiedGraphUnsupportedConvolution = 8,
    N60UnifiedGraphUnsupportedAmbientOrANC = 9,
    N60UnifiedGraphUnsupportedDelay = 10,
    N60UnifiedGraphUnsupportedGain = 11,
} N60UnifiedGraphUnsupportedReason;

// ---- verified parameter recovery ---------------------------------------------------------
// The kernel snapshot stores filter coefficients and smoothing poles, not the user's numbers.
// Each function below recovers the numbers, rebuilds the kernel's own snapshot from them with
// the kernel's own setter and accepts only a match (to float rounding), so a snapshot the core
// cannot reproduce keeps the kernel path instead of being approximated.

static inline bool N60UnifiedGraphClose(float a, float b) {
    return fabsf(a - b) <= 1.0e-6f * fmaxf(1.0f, fmaxf(fabsf(a), fabsf(b)));
}

// Time constant in ms of a one-pole coefficient exp(-1 / (rate * ms / 1000)). The float pole
// cannot pin the time down exactly at high rates, so a round value (0.01 ms grid) that yields
// the very same float pole wins over the raw inverse.
static inline bool N60UnifiedGraphMsFromPole(double rate, float pole, float * _Nonnull ms) {
    if (!(pole > 0.0f && pole < 1.0f)) return false;
    const double value = -1000.0 / (rate * log((double)pole));
    if (!isfinite(value)) return false;
    const double snapped = floor(value * 100.0 + 0.5) / 100.0;
    if (snapped >= 0.01 && (float)exp(-1.0 / (rate * snapped / 1000.0)) == pole) {
        *ms = (float)snapped;
    } else {
        *ms = (float)value;
    }
    return true;
}

static inline bool N60UnifiedGraphCoefficientsClose(N60BiquadCoefficients a, N60BiquadCoefficients b) {
    return N60UnifiedGraphClose(a.b0, b.b0) && N60UnifiedGraphClose(a.b1, b.b1)
        && N60UnifiedGraphClose(a.b2, b.b2) && N60UnifiedGraphClose(a.a1, b.a1)
        && N60UnifiedGraphClose(a.a2, b.a2);
}

// Sidechain high-pass back to Hz; 0 when it is the identity. The float coefficients cannot be
// inverted precisely at high rates, so the kernel's own design is searched on a 0.5 Hz grid and
// only an exact match is accepted.
static inline bool N60UnifiedGraphSidechainHz(double rate, N60BiquadCoefficients c, float * _Nonnull hz) {
    if (c.b0 == 1.0f && c.b1 == 0.0f && c.b2 == 0.0f && c.a1 == 0.0f && c.a2 == 0.0f) {
        *hz = 0.0f;
        return true;
    }
    for (int k = 1; k <= 600; ++k) {
        const double f = 0.5 * (double)k;
        if (f >= rate * 0.45) break;
        N60BiquadCoefficients t;
        if (!N60BiquadDesign(N60BiquadFilterTypeHighPass, rate, f, 0.0, 0.7071067811865476, &t)) continue;
        if (t.b0 == c.b0 && t.b1 == c.b1 && t.b2 == c.b2 && t.a1 == c.a1 && t.a2 == c.a2) {
            *hz = (float)f;
            return true;
        }
    }
    return false;
}

// Compressor, in core parameter order: threshold dB, ratio, knee dB, attack ms, release ms,
// makeup dB, topology, program-dependent release, sidechain Hz, linked.
static inline bool N60UnifiedGraphCompressorParams(
    const N60DSPGraphSnapshot * _Nonnull s, float out[_Nonnull 10]
) {
    const N60CompressorSnapshot *c = &s->dynamics.compressor;
    const double rate = s->sampleRate;
    float attack = 0.0f, release = 0.0f, hz = 0.0f;
    if (!N60UnifiedGraphMsFromPole(rate, c->attackCoefficient, &attack)
        || !N60UnifiedGraphMsFromPole(rate, c->releaseCoefficient, &release)
        || !N60UnifiedGraphSidechainHz(rate, c->sidechainHighPass, &hz)) return false;
    N60DynamicsSnapshot rebuilt = {0};
    if (!N60DynamicsSnapshotSetCompressorAdvanced(
            &rebuilt, rate, true, c->thresholdDB, c->ratio, c->kneeWidthDB, attack, release,
            c->makeupGainDB, c->topology, c->programDependentRelease, hz)) return false;
    const N60CompressorSnapshot *r = &rebuilt.compressor;
    if (!N60UnifiedGraphClose(r->attackCoefficient, c->attackCoefficient)
        || !N60UnifiedGraphClose(r->releaseCoefficient, c->releaseCoefficient)
        || !N60UnifiedGraphClose(r->releaseFastCoefficient, c->releaseFastCoefficient)
        || !N60UnifiedGraphClose(r->releaseSlowCoefficient, c->releaseSlowCoefficient)
        || !N60UnifiedGraphCoefficientsClose(r->sidechainHighPass, c->sidechainHighPass)) return false;
    out[0] = c->thresholdDB; out[1] = c->ratio; out[2] = c->kneeWidthDB;
    out[3] = attack; out[4] = release; out[5] = c->makeupGainDB;
    out[6] = (float)c->topology; out[7] = c->programDependentRelease ? 1.0f : 0.0f;
    out[8] = hz; out[9] = 1.0f;
    return true;
}

// Expander: threshold dB, ratio, range dB, attack ms, release ms, linked.
static inline bool N60UnifiedGraphExpanderParams(
    const N60DSPGraphSnapshot * _Nonnull s, float out[_Nonnull 6]
) {
    const N60ExpanderSnapshot *e = &s->dynamics.expander;
    const double rate = s->sampleRate;
    float attack = 0.0f, release = 0.0f;
    if (!N60UnifiedGraphMsFromPole(rate, e->attackCoefficient, &attack)
        || !N60UnifiedGraphMsFromPole(rate, e->releaseCoefficient, &release)) return false;
    N60DynamicsSnapshot rebuilt = {0};
    if (!N60DynamicsSnapshotSetExpander(&rebuilt, rate, true, e->thresholdDB, e->ratio, e->rangeDB,
                                        attack, release)) return false;
    if (!N60UnifiedGraphClose(rebuilt.expander.attackCoefficient, e->attackCoefficient)
        || !N60UnifiedGraphClose(rebuilt.expander.releaseCoefficient, e->releaseCoefficient)) return false;
    out[0] = e->thresholdDB; out[1] = e->ratio; out[2] = e->rangeDB;
    out[3] = attack; out[4] = release; out[5] = 1.0f;
    return true;
}

// Pause gate: threshold dBFS, hysteresis dB, hold ms, fade-out ms, fade-in ms. The kernel gates
// after its output gain but before its master gain; the core folds the master gain into the
// output gain, so the threshold moves with it (the gate sees the same level relative to it).
static inline bool N60UnifiedGraphPauseGateParams(
    const N60DSPGraphSnapshot * _Nonnull s, float out[_Nonnull 5]
) {
    const N60PauseGateSnapshot *g = &s->dynamics.pauseGate;
    const double rate = s->sampleRate;
    float fadeOut = 0.0f, fadeIn = 0.0f;
    if (!N60UnifiedGraphMsFromPole(rate, g->fadeOutCoefficient, &fadeOut)
        || !N60UnifiedGraphMsFromPole(rate, g->fadeInCoefficient, &fadeIn)) return false;
    const float holdMs = (float)((double)g->holdFrames * 1000.0 / rate);
    N60DynamicsSnapshot rebuilt = {0};
    if (!N60DynamicsSnapshotSetPauseGate(&rebuilt, rate, true, g->thresholdDBFS, holdMs, fadeOut,
                                         fadeIn, g->hysteresisDB)) return false;
    const N60PauseGateSnapshot *r = &rebuilt.pauseGate;
    if (r->holdFrames != g->holdFrames
        || !N60UnifiedGraphClose(r->fadeOutCoefficient, g->fadeOutCoefficient)
        || !N60UnifiedGraphClose(r->fadeInCoefficient, g->fadeInCoefficient)
        || !N60UnifiedGraphClose(r->detectorAttackCoefficient, g->detectorAttackCoefficient)
        || !N60UnifiedGraphClose(r->detectorReleaseCoefficient, g->detectorReleaseCoefficient)) return false;
    // E38 G165: rests on the stage's -120 dBFS floor at volume 0 (log10f gives -inf) and at very low volumes.
    const float threshold = fmaxf(g->thresholdDBFS + 20.0f * log10f(s->masterGainLinear), -120.0f);
    if (!(threshold <= -20.0f)) return false;
    out[0] = threshold; out[1] = g->hysteresisDB; out[2] = holdMs; out[3] = fadeOut; out[4] = fadeIn;
    return true;
}

// Ambient compensation: level dB, then (Hz, dB, Q) for the low shelf, peak and high shelf. A band
// the kernel leaves off is a 0 dB band here, which the core designs as an identity.
static inline bool N60UnifiedGraphAmbientParams(
    const N60DSPGraphSnapshot * _Nonnull s, float out[_Nonnull 10]
) {
    const N60AmbientCompensationSnapshot *a = &s->ambientCompensation;
    if (!(a->levelGainLinear >= 0.001f && a->levelGainLinear <= 2.0f)) return false;
    static const N60BiquadFilterType types[3] = {
        N60BiquadFilterTypeLowShelf, N60BiquadFilterTypePeaking, N60BiquadFilterTypeHighShelf
    };
    out[0] = 20.0f * log10f(a->levelGainLinear);
    for (uint32_t k = 0; k < 3; ++k) {
        const N60BiquadBandSnapshot *b = &a->bands[k];
        if (b->type != types[k]) return false;
        const bool on = b->enabled;
        if (!(b->frequencyHz > 0.0 && b->frequencyHz < s->sampleRate * 0.5 && b->q > 0.0)) return false;
        if (on && !(b->gainDB >= -24.0 && b->gainDB <= 24.0)) return false;
        out[1 + 3 * k] = (float)b->frequencyHz;
        out[2 + 3 * k] = on ? (float)b->gainDB : 0.0f;
        out[3 + 3 * k] = (float)b->q;
    }
    return true;
}

// Inter-channel delay as whole frames per lane, or false for the fractional (Thiran) case.
static inline bool N60UnifiedGraphIntegerDelay(
    const N60DSPGraphSnapshot * _Nonnull s, uint32_t frames[_Nonnull 2]
) {
    const N60InterChannelDelaySnapshot *d = &s->interChannelDelay;
    if (d->left.order != 0u || d->right.order != 0u) return false;
    if (d->left.integerFrames > N60_GRAPH_MAX_DELAY_FRAMES_C
        || d->right.integerFrames > N60_GRAPH_MAX_DELAY_FRAMES_C) return false;
    frames[0] = d->left.integerFrames;
    frames[1] = d->right.integerFrames;
    return true;
}

// Fractional inter-channel delay (Thiran all-pass, ABI v11 FRAC_DELAY): the total delay in frames of each
// lane, recovered from the signed delay and the rate and verified by redesigning the taps and comparing
// them with the snapshot's, so any other tap source keeps the kernel.
static inline bool N60UnifiedGraphFractionalDelay(
    const N60DSPGraphSnapshot * _Nonnull s, double total[_Nonnull 2]
) {
    const N60InterChannelDelaySnapshot *d = &s->interChannelDelay;
    if (!d->enabled || d->commonLatencyFrames != N60_FRACTIONAL_DELAY_COMMON_FRAMES) return false;
    N60InterChannelDelaySnapshot rebuilt;
    if (!N60InterChannelDelaySnapshotMake(s->sampleRate, d->signedDelayMs, &rebuilt)) return false;
    const N60FractionalDelayTap *want[2] = {&rebuilt.left, &rebuilt.right};
    const N60FractionalDelayTap *have[2] = {&d->left, &d->right};
    for (int lane = 0; lane < 2; ++lane) {
        if (want[lane]->integerFrames != have[lane]->integerFrames || want[lane]->order != have[lane]->order) return false;
        for (uint32_t k = 0; k <= want[lane]->order; ++k) {
            // The two designs may be compiled with different floating-point contraction: allow rounding noise.
            if (fabsf(want[lane]->denominator[k] - have[lane]->denominator[k]) > 1.0e-6f) return false;
        }
    }
    const double relative = fabs(d->signedDelayMs) * s->sampleRate / 1000.0;
    const double common = (double)N60_FRACTIONAL_DELAY_COMMON_FRAMES;
    if (!(common + relative < 8190.0)) return false;
    total[0] = d->signedDelayMs > 0.0 ? common : common + relative;
    total[1] = d->signedDelayMs > 0.0 ? common + relative : common;
    return true;
}

// Spectral denoiser, in core parameter order: tuning, quality, reduction, threshold dBFS,
// protected range on, protected low Hz, protected high Hz, profile command, profile revision.
// The kernel derives its smoothing, FFT size and latency from tuning and quality alone, and the
// core derives the same set from the same two numbers, so the rebuilt snapshot must match all of
// them exactly (an advanced-tuning override does not, and keeps the kernel). Profile commands are
// passed through: the core carries the profile and the last revision across rebuilds and hand-overs
// (ABI v9), so a command runs once per revision, as in the kernel.
static inline bool N60UnifiedGraphDenoiserParams(
    const N60DSPGraphSnapshot * _Nonnull s, float out[_Nonnull 9]
) {
    const N60SpectralDenoiserSnapshot *d = &s->dynamics.spectralDenoiser;
    if (d->profileRevision > 16777216u) return false;
    N60SpectralDenoiserSnapshot rebuilt = N60SpectralDenoiserSnapshotMakeBypassed(s->sampleRate);
    if (!N60SpectralDenoiserSnapshotConfigure(
            &rebuilt, s->sampleRate, true, d->tuning, d->quality, d->reductionAmount, d->thresholdDBFS,
            d->protectedRangeEnabled, d->protectedLowHz, d->protectedHighHz, d->profileRevision,
            d->profileCommand)) return false;
    if (rebuilt.fftSize != d->fftSize || rebuilt.hopSize != d->hopSize
        || rebuilt.latencyFrames != d->latencyFrames
        || rebuilt.minimumGain != d->minimumGain
        || rebuilt.decisionDirectedAlpha != d->decisionDirectedAlpha
        || rebuilt.suppressionAttack != d->suppressionAttack
        || rebuilt.suppressionRelease != d->suppressionRelease
        || rebuilt.spectralSmoothingRadius != d->spectralSmoothingRadius
        || rebuilt.dehissStrength != d->dehissStrength) return false;
    out[0] = (float)d->tuning; out[1] = (float)d->quality; out[2] = d->reductionAmount;
    out[3] = d->thresholdDBFS; out[4] = d->protectedRangeEnabled ? 1.0f : 0.0f;
    out[5] = d->protectedLowHz; out[6] = d->protectedHighHz;
    out[7] = (float)d->profileCommand; out[8] = (float)d->profileRevision;
    return true;
}

// E6 S12a: the pre-EQ clean-up filters (DC offset, infrasonic cascade, mains notch, hum detector) as the core CLEANUP
// stage's 26 parameters (graph.h "Cleanup"). Each enabled part is recovered from the kernel snapshot and verified by
// rebuilding it with the kernel's own setter. The core takes the fundamental as a float, so a double that is not within
// half a float step of its float (a continuously tracked 49.87 Hz is) keeps the kernel; the coefficients of the rebuilt
// notch must then match to 1e-5 relative. Returns false when any enabled part cannot be reproduced; *anyEnabled is
// whether the stage is needed at all (a snapshot with all four parts off leaves it out).
static inline bool N60UnifiedGraphCleanupParams(
    const N60DSPGraphSnapshot * _Nonnull s, float out[_Nonnull 26], bool * _Nonnull anyEnabled
) {
    // E23 G114: one 27 KB scratch per function (Debug gives every block its own slot otherwise).
    N60DynamicsSnapshot r;
    const N60DynamicsSnapshot *d = &s->dynamics;
    const double rate = s->sampleRate;
    for (int i = 0; i < 26; ++i) out[i] = 0.0f;
    out[2] = 20.0f; out[3] = 1.0f; out[5] = 50.0f; out[6] = 1.0f; out[7] = 20.0f; out[9] = 50.0f;
    for (int i = 10; i < 26; ++i) out[i] = 0.0f;
    *anyEnabled = d->dcOffsetFilter.enabled || d->infrasonicFilter.enabled
                  || d->mainsNotch.enabled || d->mainsHumDetector.enabled;
    if (!*anyEnabled) return true;
    if (!(rate >= 8000.0 && rate <= 768000.0)) return false;
    if (d->dcOffsetFilter.enabled) {
        N60DynamicsSnapshotInitBypassed(&r, rate);
        if (!N60DynamicsSnapshotSetDCOffsetFilter(&r, rate, true)
            || r.dcOffsetFilter.poleCoefficient != d->dcOffsetFilter.poleCoefficient) return false;
        out[0] = 1.0f;
    }
    if (d->infrasonicFilter.enabled) {
        const N60InfrasonicFilterSnapshot *f = &d->infrasonicFilter;
        if (!(f->cutoffHz >= 10.0 && f->cutoffHz <= 30.0 && f->cutoffHz < 0.45 * rate)
            || (int)f->slope < 0 || (int)f->slope > 2) return false;
        if ((double)(float)f->cutoffHz != f->cutoffHz) return false;
        N60DynamicsSnapshotInitBypassed(&r, rate);
        if (!N60DynamicsSnapshotSetInfrasonicFilter(&r, rate, true, f->cutoffHz, f->slope)
            || r.infrasonicFilter.sectionCount != f->sectionCount
            || memcmp(r.infrasonicFilter.highPass, f->highPass, sizeof(N60BiquadCoefficients) * f->sectionCount) != 0) return false;
        out[1] = 1.0f; out[2] = (float)f->cutoffHz; out[3] = (float)(int)f->slope;
    }
    if (d->mainsNotch.enabled) {
        const N60MainsNotchSnapshot *m = &d->mainsNotch;
        const float fund = (float)m->fundamentalHz;
        if (fabs((double)fund - m->fundamentalHz) > 4.0e-6 || m->harmonicCount < 1u
            || m->harmonicCount > N60_MAX_MAINS_HARMONICS) return false;
        N60DynamicsSnapshotInitBypassed(&r, rate);
        if (!N60DynamicsSnapshotSetMainsNotch(&r, rate, true, (double)fund, m->harmonicCount, m->q,
                                              m->depthsDB, m->harmonicCount)) return false;
        for (uint32_t i = 0; i < m->harmonicCount; ++i) {
            const double a[5] = {r.mainsNotch.filters[i].b0, r.mainsNotch.filters[i].b1, r.mainsNotch.filters[i].b2,
                                 r.mainsNotch.filters[i].a1, r.mainsNotch.filters[i].a2};
            const double b[5] = {m->filters[i].b0, m->filters[i].b1, m->filters[i].b2, m->filters[i].a1, m->filters[i].a2};
            for (int k = 0; k < 5; ++k) {
                if (fabs(a[k] - b[k]) > 1.0e-5 * fmax(1.0, fabs(b[k]))) return false;
            }
        }
        out[4] = 1.0f; out[5] = fund; out[6] = (float)m->harmonicCount; out[7] = m->q;
        for (uint32_t i = 0; i < m->harmonicCount; ++i) out[10 + i] = m->depthsDB[i];
    }
    if (d->mainsHumDetector.enabled) {
        const double c = d->mainsHumDetector.searchCenterHz;
        if (!(c >= 47.0 && c <= 63.0) || (double)(float)c != c) return false;
        N60DynamicsSnapshotInitBypassed(&r, rate);
        if (!N60DynamicsSnapshotSetMainsHumDetector(&r, rate, true, c)
            || r.mainsHumDetector.decimationFactor != d->mainsHumDetector.decimationFactor
            || r.mainsHumDetector.windowSamples != d->mainsHumDetector.windowSamples
            || memcmp(r.mainsHumDetector.oscillatorStepCos, d->mainsHumDetector.oscillatorStepCos,
                      sizeof r.mainsHumDetector.oscillatorStepCos) != 0
            || memcmp(r.mainsHumDetector.oscillatorStepSin, d->mainsHumDetector.oscillatorStepSin,
                      sizeof r.mainsHumDetector.oscillatorStepSin) != 0) return false;
        out[8] = 1.0f; out[9] = (float)c;
    }
    return true;
}

// E6 S12b: the stereo mode and widener as the core IMAGE stage's 8 parameters (graph.h "Image and de-ess"). The stage is
// needed when the mode is not stereo or the widener is on. A widener that is on is recovered from the snapshot and
// verified by rebuilding it with the kernel's own setter (same filter coefficients, bit for bit); the frequencies are
// doubles in the kernel, floats in the core, so a frequency that is not exactly a float keeps the kernel. Returns false
// when the part cannot be reproduced; *needed is whether the stage is wanted at all.
static inline bool N60UnifiedGraphImageParams(
    const N60DSPGraphSnapshot * _Nonnull s, float out[_Nonnull 8], bool * _Nonnull needed
) {
    // E23 G114: one 27 KB scratch per function (Debug gives every block its own slot otherwise).
    N60DynamicsSnapshot r;
    const N60DynamicsSnapshot *d = &s->dynamics;
    const double rate = s->sampleRate;
    out[0] = 0.0f; out[1] = 0.0f; out[2] = 1.0f; out[3] = 200.0f; out[4] = 4000.0f;
    out[5] = 0.0f; out[6] = 1.0f; out[7] = 1.0f;
    const int mode = (int)d->stereoMode.mode;
    *needed = mode != (int)N60StereoModeStereo || d->stereoWidener.enabled || s->imageStageHeld;
    if (!*needed) return true;
    if (mode < 0 || mode > 2 || !(rate >= 8000.0 && rate <= 768000.0)) return false;
    out[0] = (float)mode;
    if (d->stereoWidener.enabled) {
        const N60StereoWidenerSnapshot *w = &d->stereoWidener;
        if ((double)(float)w->lowMidFrequencyHz != w->lowMidFrequencyHz
            || (double)(float)w->midHighFrequencyHz != w->midHighFrequencyHz) return false;
        N60DynamicsSnapshotInitBypassed(&r, rate);
        if (!N60DynamicsSnapshotSetStereoWidener(&r, rate, true, w->monoLowBand, w->lowMidFrequencyHz,
                                                 w->midHighFrequencyHz, w->lowWidth, w->midWidth, w->highWidth)
            || r.stereoWidener.sectionCount != w->sectionCount
            || memcmp(r.stereoWidener.lowPass, w->lowPass, sizeof(N60BiquadCoefficients) * w->sectionCount) != 0
            || memcmp(r.stereoWidener.highPass, w->highPass, sizeof(N60BiquadCoefficients) * w->sectionCount) != 0) return false;
        out[1] = 1.0f; out[2] = w->monoLowBand ? 1.0f : 0.0f;
        out[3] = (float)w->lowMidFrequencyHz; out[4] = (float)w->midHighFrequencyHz;
        out[5] = w->lowWidth; out[6] = w->midWidth; out[7] = w->highWidth;
    }
    return true;
}

// E6 S12b: de-harsh and the de-esser as the core DEESS stage's 12 parameters. Same recover-then-verify rule. The kernel
// stores the attack and release as pole coefficients, so the milliseconds are recovered by inverting exp(-1/(rate*ms))
// and the rebuilt coefficients must equal the stored ones exactly.
static inline bool N60UnifiedGraphDeEssParams(
    const N60DSPGraphSnapshot * _Nonnull s, float out[_Nonnull 12], bool * _Nonnull needed
) {
    // E23 G114: one 27 KB scratch per function (Debug gives every block its own slot otherwise).
    N60DynamicsSnapshot r;
    const N60DynamicsSnapshot *d = &s->dynamics;
    const double rate = s->sampleRate;
    const float defaults[12] = {0.0f, 6000.0f, 0.0f, 0.0f, 6000.0f, -30.0f, 4.0f, -12.0f, 2.0f, 2.0f, 80.0f, 0.0f};
    for (int i = 0; i < 12; ++i) out[i] = defaults[i];
    *needed = d->deHarsh.enabled || d->deEsser.enabled;
    if (!*needed) return true;
    if (!(rate >= 8000.0 && rate <= 768000.0)) return false;
    if (d->deHarsh.enabled) {
        const N60DeHarshSnapshot *h = &d->deHarsh;
        if ((double)(float)h->frequencyHz != h->frequencyHz) return false;
        N60DynamicsSnapshotInitBypassed(&r, rate);
        if (!N60DynamicsSnapshotSetDeHarsh(&r, rate, true, h->amountDB, h->frequencyHz)
            || memcmp(&r.deHarsh.highShelf, &h->highShelf, sizeof(N60BiquadCoefficients)) != 0) return false;
        out[0] = 1.0f; out[1] = (float)h->frequencyHz; out[2] = h->amountDB;
    }
    if (d->deEsser.enabled) {
        const N60DeEsserSnapshot *e = &d->deEsser;
        if ((double)(float)e->frequencyHz != e->frequencyHz) return false;
        const double a = e->attackCoefficient, rl = e->releaseCoefficient;
        if (!(a > 0.0 && a < 1.0 && rl > 0.0 && rl < 1.0)) return false;
        const float attackMs = (float)(-1000.0 / (rate * log(a)));
        const float releaseMs = (float)(-1000.0 / (rate * log(rl)));
        N60DynamicsSnapshotInitBypassed(&r, rate);
        if (!N60DynamicsSnapshotSetDeEsserAdvanced(&r, rate, true, e->frequencyHz, e->thresholdDB, e->ratio,
                                                   e->rangeDB, e->detectionQ, attackMs, releaseMs, e->dynamicEQMode)
            || r.deEsser.attackCoefficient != e->attackCoefficient
            || r.deEsser.releaseCoefficient != e->releaseCoefficient
            || memcmp(&r.deEsser.sidechainHighPass, &e->sidechainHighPass, sizeof(N60BiquadCoefficients)) != 0
            || memcmp(&r.deEsser.sidechainLowPass, &e->sidechainLowPass, sizeof(N60BiquadCoefficients)) != 0) return false;
        out[3] = 1.0f; out[4] = (float)e->frequencyHz; out[5] = e->thresholdDB; out[6] = e->ratio;
        out[7] = e->rangeDB; out[8] = e->detectionQ; out[9] = attackMs; out[10] = releaseMs;
        out[11] = e->dynamicEQMode ? 1.0f : 0.0f;
    }
    return true;
}

// E6 S12c: the loudness match, contour and dialogue leveler as the core LOUDNESS stage's 32 parameters (graph.h
// "Loudness"). Same recover-then-verify rule: the times are recovered by inverting exp(-1/(rate*t)) (and the leveler's
// modulation poles by inverting exp(-2 pi f / rate)), first snapped to a millisecond-class grid and then raw, and the
// part is rebuilt with the kernel's own setter; the rebuilt coefficients must equal the stored ones exactly or the
// kernel keeps the chain. The master gain (system volume) is read from the snapshot. Returns false when a part cannot
// be reproduced; *needed is whether the stage is wanted at all.
static inline double N60UnifiedGraphSnapValue(double v, double grid) {
    return round(v / grid) * grid;
}

static inline bool N60UnifiedGraphLoudnessParams(
    const N60DSPGraphSnapshot * _Nonnull s, float out[_Nonnull 32], bool * _Nonnull needed
) {
    // E23 G114: one 27 KB scratch per function (Debug gives every block its own slot otherwise).
    N60DynamicsSnapshot r;
    const N60DynamicsSnapshot *d = &s->dynamics;
    const double rate = s->sampleRate;
    const float defaults[32] = {
        0.0f, 0.0f, -18.0f, 10.0f, 1.0f, 3.0f,
        0.0f, 1.0f, 0.0f, 0.0f, 80.0f, 12.0f, 3.0f, 1.0f,
        0.0f, 0.0f, 300.0f, 3400.0f, 8.0f, 2.0f, 9.0f, 150.0f, 80.0f, 600.0f, -50.0f, 2.0f, 6.0f, 10.0f, 600.0f,
        0.2f, 0.8f, 0.3f};
    for (int i = 0; i < 32; ++i) out[i] = defaults[i];
    *needed = d->loudnessMatch.enabled || d->loudnessContour.enabled || d->dialogueLeveler.enabled;
    if (!*needed) return true;
    if (!(rate >= 8000.0 && rate <= 768000.0)) return false;
    if (d->loudnessMatch.enabled) {
        const N60LoudnessMatchSnapshot *m = &d->loudnessMatch;
        const double a = m->attackCoefficient, rl = m->releaseCoefficient;
        if (!(a > 0.0 && a < 1.0 && rl > 0.0 && rl < 1.0)) return false;
        const double rawAttack = -1.0 / (rate * log(a)), rawRelease = -1.0 / (rate * log(rl));
        bool ok = false;
        for (int pass = 0; pass < 2 && !ok; ++pass) {
            const float attackS = (float)(pass == 0 ? N60UnifiedGraphSnapValue(rawAttack, 1.0e-3) : rawAttack);
            const float releaseS = (float)(pass == 0 ? N60UnifiedGraphSnapValue(rawRelease, 1.0e-3) : rawRelease);
            N60DynamicsSnapshotInitBypassed(&r, rate);
            if (!N60DynamicsSnapshotSetLoudnessMatch(&r, rate, true, m->dialogueGateEnabled, m->targetLUFS,
                                                     m->maxCorrectionDB, attackS, releaseS)) continue;
            if (r.loudnessMatch.attackCoefficient != m->attackCoefficient
                || r.loudnessMatch.releaseCoefficient != m->releaseCoefficient
                || r.loudnessMatch.measurementCoefficient != m->measurementCoefficient
                || memcmp(&r.loudnessMatch.kWeightHighPass, &m->kWeightHighPass, sizeof(N60BiquadCoefficients)) != 0
                || memcmp(&r.loudnessMatch.kWeightShelf, &m->kWeightShelf, sizeof(N60BiquadCoefficients)) != 0) continue;
            out[0] = 1.0f; out[1] = m->dialogueGateEnabled ? 1.0f : 0.0f; out[2] = m->targetLUFS;
            out[3] = m->maxCorrectionDB; out[4] = attackS; out[5] = releaseS;
            ok = true;
        }
        if (!ok) return false;
    }
    if (d->loudnessContour.enabled) {
        const N60LoudnessContourSnapshot *c = &d->loudnessContour;
        if (!(s->masterGainLinear >= 0.0f && s->masterGainLinear <= 1.0f)) return false;
        N60DynamicsSnapshotInitBypassed(&r, rate);
        bool built;
        if (c->perBandMode) {
            built = N60DynamicsSnapshotSetPerBandLoudness(&r, rate, true, c->strength, c->referencePhons,
                                                          c->maxBoostDB, c->maxCutDB, c->levelSource);
        } else {
            built = N60DynamicsSnapshotSetLoudnessContour(&r, rate, true, c->strength);
        }
        const N60LoudnessContourSnapshot *b = &r.loudnessContour;
        if (!built || b->perBandMode != c->perBandMode
            || b->fullContourMasterGainLinear != c->fullContourMasterGainLinear
            || b->flatContourMasterGainLinear != c->flatContourMasterGainLinear
            || b->responseCoefficient != c->responseCoefficient
            || memcmp(&b->lowShelf, &c->lowShelf, sizeof(N60BiquadCoefficients)) != 0
            || memcmp(&b->highShelf, &c->highShelf, sizeof(N60BiquadCoefficients)) != 0
            || memcmp(&b->lowBandLowPass, &c->lowBandLowPass, sizeof(N60BiquadCoefficients)) != 0
            || memcmp(&b->highBandHighPass, &c->highBandHighPass, sizeof(N60BiquadCoefficients)) != 0) return false;
        out[6] = 1.0f; out[7] = c->strength; out[8] = c->perBandMode ? 1.0f : 0.0f;
        if (c->perBandMode) {
            out[9] = (float)c->levelSource; out[10] = c->referencePhons; out[11] = c->maxBoostDB;
            out[12] = c->maxCutDB;
        }
    }
    // E30 S5: the System Volume contour follows the volume after the graph too; OUTPUT_GAIN keeps the graph's own.
    out[13] = s->masterGainLinear
        * (d->loudnessContour.enabled && d->loudnessContour.hasLaterVolume ? d->loudnessContour.laterVolumeGainLinear : 1.0f);
    if (d->dialogueLeveler.enabled) {
        const N60DialogueLevelerSnapshot *l = &d->dialogueLeveler;
        const double cd = l->detectorCoefficient, ca = l->attackCoefficient, cr = l->releaseCoefficient;
        const double ce = l->voiceEnvelopeCoefficient, cm = l->voiceMeasurementCoefficient;
        const double ph = l->modulationHighPassPole, pl = l->modulationLowPassPole;
        if (!(cd > 0.0 && cd < 1.0 && ca > 0.0 && ca < 1.0 && cr > 0.0 && cr < 1.0 && ce > 0.0 && ce < 1.0
              && cm > 0.0 && cm < 1.0 && ph > 0.0 && ph < 1.0 && pl > 0.0 && pl < 1.0)) return false;
        const double raw[7] = {
            -1000.0 / (rate * log(cd)), -1000.0 / (rate * log(ca)), -1000.0 / (rate * log(cr)),
            -1000.0 / (rate * log(ce)), -1000.0 / (rate * log(cm)),
            -rate * log(ph) / (2.0 * M_PI), -rate * log(pl) / (2.0 * M_PI)};
        bool ok = false;
        for (int pass = 0; pass < 2 && !ok; ++pass) {
            float v[7];
            for (int i = 0; i < 7; ++i) v[i] = (float)(pass == 0 ? N60UnifiedGraphSnapValue(raw[i], 1.0e-3) : raw[i]);
            const float modLow = v[5], modHigh = v[6];
            const float center = 0.5f * (modLow + modHigh), bandwidth = modHigh - modLow;
            N60DynamicsSnapshotInitBypassed(&r, rate);
            if (!N60DynamicsSnapshotSetDialogueLeveler(&r, rate, true, l->bandLowHz, l->bandHighHz, l->targetGapDB,
                    l->boostRatio, l->maxBoostDB, v[0], v[1], v[2], l->programGateThresholdDB, l->voiceGateEnabled,
                    center, bandwidth, v[3], v[4], l->confidenceFloorIndex, l->confidenceCeilingIndex,
                    l->minConfidence)) continue;
            const N60DialogueLevelerSnapshot *b = &r.dialogueLeveler;
            if (b->detectorCoefficient != l->detectorCoefficient || b->attackCoefficient != l->attackCoefficient
                || b->releaseCoefficient != l->releaseCoefficient
                || b->voiceEnvelopeCoefficient != l->voiceEnvelopeCoefficient
                || b->voiceMeasurementCoefficient != l->voiceMeasurementCoefficient
                || b->modulationHighPassPole != l->modulationHighPassPole
                || b->modulationLowPassPole != l->modulationLowPassPole
                || memcmp(&b->bandHighPass, &l->bandHighPass, sizeof(N60BiquadCoefficients)) != 0
                || memcmp(&b->bandLowPass, &l->bandLowPass, sizeof(N60BiquadCoefficients)) != 0) continue;
            if ((double)(float)l->bandLowHz != l->bandLowHz || (double)(float)l->bandHighHz != l->bandHighHz) continue;
            out[14] = 1.0f; out[15] = l->voiceGateEnabled ? 1.0f : 0.0f;
            out[16] = (float)l->bandLowHz; out[17] = (float)l->bandHighHz; out[18] = l->targetGapDB;
            out[19] = l->boostRatio; out[20] = l->maxBoostDB; out[21] = v[0]; out[22] = v[1]; out[23] = v[2];
            out[24] = l->programGateThresholdDB; out[25] = modLow; out[26] = modHigh; out[27] = v[3]; out[28] = v[4];
            out[29] = l->confidenceFloorIndex; out[30] = l->confidenceCeilingIndex; out[31] = l->minConfidence;
            ok = true;
        }
        if (!ok) return false;
    }
    return true;
}

// E6 S12d: the three-band multiband compressor as the core MULTIBAND stage's 29 parameters (graph.h "Multiband"). Same
// recover-then-verify rule: the attack and release times come from inverting exp(-1/(rate*t)) and each sidechain high-pass
// frequency from its stored biquad (a2 = (1 - alpha)/(1 + alpha), sin(w) = alpha*2Q), first snapped to a coarse grid and
// then raw; the compressor is rebuilt with the kernel's own setter and every stored coefficient must match exactly or the
// kernel keeps the chain. The kernel has no program-dependent release, so the three auto-release flags are 0 (E28 S7c).
static inline bool N60UnifiedGraphMultibandParams(
    const N60DSPGraphSnapshot * _Nonnull s, float out[_Nonnull 29], bool * _Nonnull needed
) {
    // E23 G114: one 27 KB scratch per function (Debug gives every block its own slot otherwise).
    N60DynamicsSnapshot r;
    const N60MultibandCompressorSnapshot *m = &s->dynamics.multibandCompressor;
    const double rate = s->sampleRate;
    for (int i = 0; i < 29; ++i) out[i] = 0.0f;
    out[1] = 120.0f; out[2] = 2500.0f;
    for (int b = 0; b < 3; ++b) {
        out[5 + b] = 0.0f; out[8 + b] = 1.0f; out[11 + b] = 10.0f; out[14 + b] = 100.0f;
    }
    *needed = m->enabled;
    if (!*needed) return true;
    if (!(rate >= 8000.0 && rate <= 768000.0)) return false;
    float attackRaw[3], releaseRaw[3], hpfRaw[3];
    for (int b = 0; b < 3; ++b) {
        const double a = m->attackCoefficient[b], rl = m->releaseCoefficient[b];
        if (!(a > 0.0 && a < 1.0 && rl > 0.0 && rl < 1.0)) return false;
        attackRaw[b] = (float)(-1000.0 / (rate * log(a)));
        releaseRaw[b] = (float)(-1000.0 / (rate * log(rl)));
        const N60BiquadCoefficients id = N60BiquadCoefficientsMakeIdentity();
        if (memcmp(&m->sidechainHighPass[b], &id, sizeof id) == 0) {
            hpfRaw[b] = 0.0f;
        } else {
            const double a2 = m->sidechainHighPass[b].a2;
            const double alpha = (1.0 - a2) / (1.0 + a2);
            const double sinw = alpha * 2.0 * 0.7071067811865476;
            if (!(sinw > 0.0 && sinw < 1.0)) return false;
            hpfRaw[b] = (float)(asin(sinw) * rate / (2.0 * M_PI));
        }
    }
    bool ok = false;
    for (int pass = 0; pass < 2 && !ok; ++pass) {
        float atk[3], rel[3], hpf[3];
        for (int b = 0; b < 3; ++b) {
            atk[b] = pass == 0 ? (float)N60UnifiedGraphSnapValue(attackRaw[b], 1.0e-2) : attackRaw[b];
            rel[b] = pass == 0 ? (float)N60UnifiedGraphSnapValue(releaseRaw[b], 1.0e-2) : releaseRaw[b];
            hpf[b] = hpfRaw[b] == 0.0f ? 0.0f : (pass == 0 ? (float)N60UnifiedGraphSnapValue(hpfRaw[b], 1.0e-1) : hpfRaw[b]);
        }
        N60DynamicsSnapshotInitBypassed(&r, rate);
        if (!N60DynamicsSnapshotSetMultibandCompressorAdvanced(&r, rate, true, m->lowMidFrequencyHz, m->midHighFrequencyHz,
                m->lowTopology, m->highTopology, m->thresholdDB[0], m->thresholdDB[1], m->thresholdDB[2],
                m->ratio[0], m->ratio[1], m->ratio[2], atk[0], atk[1], atk[2], rel[0], rel[1], rel[2],
                m->kneeWidthDB[0], m->kneeWidthDB[1], m->kneeWidthDB[2], hpf[0], hpf[1], hpf[2],
                m->makeupGainDB[0], m->makeupGainDB[1], m->makeupGainDB[2])) continue;
        const N60MultibandCompressorSnapshot *b = &r.multibandCompressor;
        if (b->lowSectionCount != m->lowSectionCount || b->highSectionCount != m->highSectionCount
            || memcmp(b->attackCoefficient, m->attackCoefficient, sizeof b->attackCoefficient) != 0
            || memcmp(b->releaseCoefficient, m->releaseCoefficient, sizeof b->releaseCoefficient) != 0
            || memcmp(b->sidechainHighPass, m->sidechainHighPass, sizeof b->sidechainHighPass) != 0
            || memcmp(b->lowPass, m->lowPass, sizeof b->lowPass) != 0
            || memcmp(b->highPass, m->highPass, sizeof b->highPass) != 0) continue;
        if ((double)(float)m->lowMidFrequencyHz != m->lowMidFrequencyHz
            || (double)(float)m->midHighFrequencyHz != m->midHighFrequencyHz) continue;
        out[0] = 1.0f; out[1] = (float)m->lowMidFrequencyHz; out[2] = (float)m->midHighFrequencyHz;
        out[3] = m->lowTopology == N60CrossoverTopologyLinkwitzRiley48 ? 1.0f : 0.0f;
        out[4] = m->highTopology == N60CrossoverTopologyLinkwitzRiley48 ? 1.0f : 0.0f;
        for (int i = 0; i < 3; ++i) {
            out[5 + i] = m->thresholdDB[i]; out[8 + i] = m->ratio[i]; out[11 + i] = atk[i]; out[14 + i] = rel[i];
            out[17 + i] = m->kneeWidthDB[i]; out[20 + i] = hpf[i]; out[23 + i] = m->makeupGainDB[i];
        }
        ok = true;
    }
    return ok;
}

// What the kernel's denoiser sees while it is switched off (ABI v9 park view): FFT size of the quality
// setting, profile revision and command. The kernel keeps its profile while off, applies a Reset command
// and drops the profile on a quality change, all of which the core reproduces from these three numbers. A
// Capture command while off stays with the kernel: it keeps recording while the denoiser is off, which a
// graph without the stage cannot. Returns false when the kernel must keep the snapshot.
static inline bool N60UnifiedGraphDenoiserParkView(
    const N60DSPGraphSnapshot * _Nonnull s, uint32_t out[_Nonnull 3]
) {
    const N60SpectralDenoiserSnapshot *d = &s->dynamics.spectralDenoiser;
    if (d->profileCommand == N60DenoiserProfileCommandCapture) return false;
    if (d->profileRevision > 16777216u) return false;
    if (d->fftSize != 1024u && d->fftSize != 2048u && d->fftSize != 4096u) return false;
    out[0] = d->fftSize; out[1] = d->profileRevision; out[2] = (uint32_t)d->profileCommand;
    return true;
}

// Dynamic EQ, in core parameter order: linked, then 15 numbers per enabled band (shape, Hz, Q,
// static dB, threshold dB, ratio, range dB, attack ms, release ms, direction, boost threshold dB,
// boost ratio, max boost dB, detector mode, RMS window ms). *count is the number of floats
// written (1 + 15 per band) or 0 when no band is enabled, in which case the stage is left out.
// Linked stereo maps to the core's linked group and dual mono to per-lane detectors, but only
// when the kernel's second (right-channel) band set equals the first, which is all the core can
// express. Mid/side is not representable and keeps the kernel.
#define N60_UNIFIED_DYN_EQ_MAX_PARAMS 961u /* 1 + 15 * N60_DYNAMIC_EQ_MAX_BANDS (64) */

static inline bool N60UnifiedGraphDynamicEQBandParams(
    double rate, const N60DynamicEQBandSnapshot * _Nonnull b, float out[_Nonnull 15]
) {
    float attack = 0.0f, release = 0.0f, rms = 0.0f;
    if (!N60UnifiedGraphMsFromPole(rate, b->attackCoefficient, &attack)
        || !N60UnifiedGraphMsFromPole(rate, b->releaseCoefficient, &release)
        || !N60UnifiedGraphMsFromPole(rate, b->rmsCoefficient, &rms)) return false;
    N60DynamicEQSnapshot rebuilt = N60DynamicEQSnapshotMakeBypassed(rate);
    if (!N60DynamicEQSnapshotSetBandForLane(
            &rebuilt, rate, N60DynamicEQLanePrimary, 0u, true, b->shape, b->frequencyHz, b->q,
            b->staticGainDB, b->thresholdDB, b->ratio, b->rangeDB, attack, release, b->direction,
            b->boostThresholdDB, b->boostRatio, b->maxBoostDB, b->detectorMode, rms)) return false;
    const N60DynamicEQBandSnapshot *r = &rebuilt.bands[0];
    if (!N60UnifiedGraphClose(r->attackCoefficient, b->attackCoefficient)
        || !N60UnifiedGraphClose(r->releaseCoefficient, b->releaseCoefficient)
        || !N60UnifiedGraphClose(r->rmsCoefficient, b->rmsCoefficient)) return false;
    const N60DynamicEQBiquadCoefficients pairs[3][2] = {
        {r->analysisBandPass, b->analysisBandPass}, {r->basisPrimary, b->basisPrimary},
        {r->basisSecondary, b->basisSecondary}
    };
    for (int k = 0; k < 3; ++k) {
        if (pairs[k][0].b0 != pairs[k][1].b0 || pairs[k][0].b1 != pairs[k][1].b1
            || pairs[k][0].b2 != pairs[k][1].b2 || pairs[k][0].a1 != pairs[k][1].a1
            || pairs[k][0].a2 != pairs[k][1].a2) return false;
    }
    out[0] = (float)b->shape; out[1] = (float)b->frequencyHz; out[2] = b->q;
    out[3] = b->staticGainDB; out[4] = b->thresholdDB; out[5] = b->ratio; out[6] = b->rangeDB;
    out[7] = attack; out[8] = release; out[9] = (float)b->direction;
    out[10] = b->boostThresholdDB; out[11] = b->boostRatio; out[12] = b->maxBoostDB;
    out[13] = (float)b->detectorMode; out[14] = rms;
    return true;
}

static inline bool N60UnifiedGraphDynamicEQParams(
    const N60DSPGraphSnapshot * _Nonnull s, float out[_Nonnull N60_UNIFIED_DYN_EQ_MAX_PARAMS],
    uint32_t * _Nonnull count
) {
    const N60DynamicEQSnapshot *q = &s->dynamics.dynamicEQ;
    const double rate = s->sampleRate;
    *count = 0u;
    if (q->domain == N60DynamicEQDomainMidSide) return false;
    if (q->bandCount > N60_DYNAMIC_EQ_MAX_BANDS || q->secondaryBandCount > N60_DYNAMIC_EQ_MAX_BANDS) return false;
    const float transition = (float)exp(-1.0 / (rate * 0.005));
    if (!N60UnifiedGraphClose(q->bypassTransitionCoefficient, transition)) return false;
    const bool dual = q->domain == N60DynamicEQDomainDualMono;
    uint32_t bands = 0u;
    for (uint32_t i = 0; i < q->bandCount; ++i) {
        if (!q->bands[i].enabled) continue;
        if (!N60UnifiedGraphDynamicEQBandParams(rate, &q->bands[i], out + 1u + 15u * bands)) return false;
        bands += 1u;
    }
    if (dual) {
        uint32_t second = 0u;
        for (uint32_t i = 0; i < q->secondaryBandCount; ++i) {
            if (!q->secondaryBands[i].enabled) continue;
            float other[15];
            if (second >= bands
                || !N60UnifiedGraphDynamicEQBandParams(rate, &q->secondaryBands[i], other)
                || memcmp(other, out + 1u + 15u * second, sizeof other) != 0) return false;
            second += 1u;
        }
        if (second != bands) return false;
    }
    if (bands == 0u) return true;
    out[0] = dual ? 0.0f : 1.0f;
    *count = 1u + 15u * bands;
    return true;
}

// A convolution state the core can hold: 1..maxTaps taps (32768 for firScheme 0, N60_FIR_MAX_TAPS; 262144 for
// firScheme 1, N60_FIR_MAX_TAPS_LONG), the kernel's 256-frame engine latency, and a declared latency within
// N60_GRAPH_MAX_DELAY_FRAMES. A disabled state is always acceptable.
static inline bool N60UnifiedGraphConvolutionState(const N60ConvolutionGraphState * _Nonnull c, uint32_t maxTaps) {
    if (!c->enabled) return true;
    return c->programGeneration != 0 && c->tapCount >= 1u && c->tapCount <= maxTaps
        && c->engineLatencyFrames == 256u && c->declaredLatencyFrames <= (1u << 22);
}

static inline N60UnifiedGraphUnsupportedReason N60UnifiedGraphSnapshotUnsupportedReason(
    const N60DSPGraphSnapshot * _Nonnull s, uint32_t maxFIRTaps
) {
    // E6 S12e: delta audition (processed minus the aligned input) runs on the graph as a CAPTURE and SUBTRACT pair
    // (ABI v30, G27; mask form ABI v31). Global bypass and the reference audition run on the graph as the D5 path (decision 16): program DSP removed; the lane calibration, the
    // bass management and the protection kept. Only those stages are checked then.
    const bool d5 = s->bypassed || s->auditionMode == N60AuditionModeReference;
    // E6 S8d group 4: the stereo crossover. The core rebuilds its coefficients from the user-level values, so the
    // topology, monitor mode, frequency and alignment must be ones it accepts.
    if (s->crossover.enabled) {
        const N60CrossoverSnapshot *x = &s->crossover;
        const double nyquist = s->sampleRate * 0.5;
        if (!(x->frequencyHz > 0.0 && x->frequencyHz < nyquist
              && ((int)x->topology == 0 || (int)x->topology == 1)
              && (int)x->monitorMode >= 0 && (int)x->monitorMode <= 2
              && isfinite(x->subGainLinear) && x->subGainLinear >= 0.0f
              && x->subPhaseAlignmentFrequencyHz > 0.0 && x->subPhaseAlignmentFrequencyHz < nyquist
              && x->subPhaseAlignmentQ > 0.0 && isfinite(x->subPhaseAlignmentQ))) {
            return N60UnifiedGraphUnsupportedCrossover;
        }
    }
    const N60DynamicsSnapshot *d = &s->dynamics;
    float scratch[10];
    if (!d5) {
    if (s->eqBandCount > N60_MAX_EQ_RENDER_SLOTS) return N60UnifiedGraphUnsupportedEQSection;
    uint32_t perLane[2] = {0u, 0u};
    for (uint32_t i = 0; i < s->eqBandCount; ++i) {
        const N60BiquadBandSnapshot *b = &s->eqBands[i];
        if (!b->enabled) continue;
        const int type = (int)b->type;
        // The core PEQ implements types 0..8 (constant-Q) and the prepared Linkwitz transform (9) as two slots,
        // +-24 dB (the kernel's own range), chained over several stages beyond 16 slots (E6 S12e, ABI v26).
        // E33 S26: and the matched variants 16..20, 23, 24 (graph ABI v47), whose Q must be in the core's live range.
        const bool matchedType = (type >= 16 && type <= 20) || type == 23 || type == 24;
        if (matchedType && !(b->q >= 0.01f && b->q <= 1000.0f)) return N60UnifiedGraphUnsupportedEQSection;
        if ((!matchedType && (type < 0 || type > 9)) || (type != 9 && !(b->gainDB >= -24.0 && b->gainDB <= 24.0))) {
            return N60UnifiedGraphUnsupportedEQSection;
        }
        if (type == 8 && !(b->q > 0.0f)) return N60UnifiedGraphUnsupportedEQSection;
        // The Linkwitz denominator must be strictly stable as a float, as the core demands, or the kernel keeps it.
        if (type == 9 && b->linkwitzDeviationValid) {
            // E23 S1b: the double deviation form; the core rebuilds a1 = d1 + 2 d0 - 2 and a2 = 1 - d0 - d1 in double.
            const double *v = b->linkwitzDeviation;
            const double a2 = 1.0 - v[3] - v[4];
            const double a1 = v[4] + 2.0 * v[3] - 2.0;
            if (!(isfinite(v[0]) && isfinite(v[1]) && isfinite(v[2]) && isfinite(v[3]) && isfinite(v[4])
                  && fabs(a2) < 1.0 && fabs(a1) < 1.0 + a2)) {
                return N60UnifiedGraphUnsupportedEQSection;
            }
        } else if (type == 9 && !(isfinite(b->coefficients.b0) && isfinite(b->coefficients.b1) && isfinite(b->coefficients.b2)
                           && isfinite(b->coefficients.a1) && isfinite(b->coefficients.a2)
                           && fabsf(b->coefficients.a2) < 1.0f && fabsf(b->coefficients.a1) < 1.0f + b->coefficients.a2)) {
            return N60UnifiedGraphUnsupportedEQSection;
        }
        const uint8_t mask = s->eqBandChannelMasks[i];
        const uint32_t slots = type == 9 ? 2u : 1u;
        if (mask & N60_EQ_CHANNEL_LEFT) perLane[0] += slots;
        if (mask & N60_EQ_CHANNEL_RIGHT) perLane[1] += slots;
    }
    if (perLane[0] > 512u || perLane[1] > 512u) return N60UnifiedGraphUnsupportedEQSection;
    if (s->speakerCrossfeed.enabled
            && !(s->speakerCrossfeed.amount >= 0.0f && s->speakerCrossfeed.amount <= 0.5f)) {
        return N60UnifiedGraphUnsupportedSpatial;
    }
    if (s->interChannelDelay.enabled) {
        uint32_t delayFrames[2];
        double fractional[2];
        if (!N60UnifiedGraphIntegerDelay(s, delayFrames) && !N60UnifiedGraphFractionalDelay(s, fractional)) {
            return N60UnifiedGraphUnsupportedDelay;
        }
    }
    {
        float cleanup[26];
        bool cleanupNeeded = false;
        if (!N60UnifiedGraphCleanupParams(s, cleanup, &cleanupNeeded)) return N60UnifiedGraphUnsupportedDynamics;
        float image[8];
        float deess[12];
        float loudness[32];
        float multiband[29];
        bool imageNeeded = false, deessNeeded = false, loudnessNeeded = false, multibandNeeded = false;
        if (!N60UnifiedGraphMultibandParams(s, multiband, &multibandNeeded)) return N60UnifiedGraphUnsupportedDynamics;
        if (!N60UnifiedGraphLoudnessParams(s, loudness, &loudnessNeeded)) return N60UnifiedGraphUnsupportedDynamics;
        if (!N60UnifiedGraphImageParams(s, image, &imageNeeded)) return N60UnifiedGraphUnsupportedDynamics;
        if (!N60UnifiedGraphDeEssParams(s, deess, &deessNeeded)) return N60UnifiedGraphUnsupportedDynamics;
    }
    if (d->spectralDenoiser.enabled && !N60UnifiedGraphDenoiserParams(s, scratch)) {
        return N60UnifiedGraphUnsupportedDynamics;
    }
    uint32_t parkView[3];
    if (!d->spectralDenoiser.enabled && !N60UnifiedGraphDenoiserParkView(s, parkView)) {
        return N60UnifiedGraphUnsupportedDynamics;
    }
    if (d->dynamicEQ.enabled && !s->eqBypassed) {
        // E6 S12f (G3, parity exception P3): the kernel runs the dynamic EQ after the mid/side decode; the core runs it
        // before the encode, so it sees the signal ahead of the static EQ.
        float dynParams[N60_UNIFIED_DYN_EQ_MAX_PARAMS];
        uint32_t dynCount = 0u;
        if (!N60UnifiedGraphDynamicEQParams(s, dynParams, &dynCount)) return N60UnifiedGraphUnsupportedDynamics;
    }
    if (d->compressor.enabled && !N60UnifiedGraphCompressorParams(s, scratch)) {
        return N60UnifiedGraphUnsupportedDynamics;
    }
    if (d->expander.enabled && !N60UnifiedGraphExpanderParams(s, scratch)) {
        return N60UnifiedGraphUnsupportedDynamics;
    }
    if (d->pauseGate.enabled && !N60UnifiedGraphPauseGateParams(s, scratch)) {
        return N60UnifiedGraphUnsupportedDynamics;
    }
    }
    // Ambient after the compressor and expander is the owner's order (24 Oct 2026): the core's, not the kernel's.
    // E6 S8d group 4: the soft clipper and gain rider. The core holds the ranges below (the UI ranges of
    // `SoftClipperConfiguration`, `GainRiderConfiguration` and `LimiterConfiguration`).
    {
        const N60ProtectionSnapshot *p = &s->protection;
        if (p->softClipperEnabled) {
            const float driveDB = 20.0f * log10f(p->clipperDriveLinear);
            const float thresholdDB = 20.0f * log10f(p->clipperThresholdLinear);
            if (!(driveDB >= -0.001f && driveDB <= 12.001f && thresholdDB >= -6.001f && thresholdDB <= 0.001f
                  && p->clipperKneeSmooth >= 0.0f && p->clipperKneeSmooth <= 1.0f
                  && (int)p->clipperCurve >= 0 && (int)p->clipperCurve <= 3
                  && p->clipperAsymmetryTrimDB >= -3.0f && p->clipperAsymmetryTrimDB <= 3.0f)) {
                return N60UnifiedGraphUnsupportedProtection;
            }
        }
        if (p->gainRiderEnabled
                && !(p->gainRiderTargetGRDB >= 0.5f && p->gainRiderTargetGRDB <= 6.0f
                     && p->gainRiderMaxReductionDB >= 3.0f && p->gainRiderMaxReductionDB <= 12.0f
                     && (int)p->gainRiderSpeed >= 0 && (int)p->gainRiderSpeed <= 2)) {
            return N60UnifiedGraphUnsupportedProtection;
        }
        // E6 S12f (ABI v27): oversampling alone (limiter and clipper off) is the core's half-band round trip too.
    }
    // E6 S8d: program FIR, room FIR and speaker IR. The snapshot carries no taps, so this only checks what the
    // core can hold and where the kernel runs the stage; the translator then recovers the taps by generation from
    // the control plane's retained program and verifies them against this record (see UnifiedGraphFIRProgram).
    if (!d5 && (s->convolution.enabled || s->roomCorrection.enabled || s->speakerIR.enabled)) {
        if (!N60UnifiedGraphConvolutionState(&s->convolution, maxFIRTaps)
                || !N60UnifiedGraphConvolutionState(&s->roomCorrection, maxFIRTaps)
                || !N60UnifiedGraphConvolutionState(&s->speakerIR, maxFIRTaps)) {
            return N60UnifiedGraphUnsupportedConvolution;
        }
        // E6 S12f (G3): the ordering guards are lifted; the graph's canonical order is the default. The program FIR with
        // a mid/side EQ is exact only for taps shared by both channels, which the translator checks (it holds the taps);
        // the others are parity exceptions P2 to P4 (docs/epics/E6.md): the expander runs ahead of the room and speaker
        // convolvers (P2), the dynamic EQ runs before the mid/side encode (P3), and the program FIR commutes with the pair
        // for shared taps only (P4).
    }
    if (s->activeQuietZone.enabled) return N60UnifiedGraphUnsupportedAmbientOrANC;
    if (!d5 && s->ambientCompensation.enabled && !N60UnifiedGraphAmbientParams(s, scratch)) {
        return N60UnifiedGraphUnsupportedAmbientOrANC;
    }
    const float gains[7] = {
        s->inputGainLinear, s->headroomGainLinear, s->outputGainLinear, s->masterGainLinear,
        s->balanceGainLeftLinear, s->balanceGainRightLinear, 1.0f
    };
    // E38 G165: 0 is a real master (volume 0, mute) and balance (full to one side) gain; the first three stay above 0.
    for (int i = 0; i < 6; ++i) {
        const bool aboveFloor = i < 3 ? gains[i] > 0.0f : gains[i] >= 0.0f;
        if (!(aboveFloor && gains[i] <= 10000.0f)) return N60UnifiedGraphUnsupportedGain;
    }
    return N60UnifiedGraphSupported;
}


typedef struct {
    bool enabled;
    int32_t type;
    double frequencyHz;
    double gainDB;
    double q;
    uint8_t channelMask;
    float b0, b1, b2, a1, a2;  // the prepared coefficients (the Linkwitz transform, when there is no deviation form)
    bool hasDeviation;         // E23 S1b: the double deviation form below is valid (Linkwitz transform only)
    double deviation[5];       // n0, n1, n2, d0, d1 (N60BiquadDesignLinkwitzTransformDeviation)
} N60UnifiedGraphBand;

// Reads EQ band `index` of the snapshot into a flat struct so Swift need not index the
// snapshot's fixed arrays. Returns false when `index` is out of range.
static inline bool N60UnifiedGraphReadBand(
    const N60DSPGraphSnapshot * _Nonnull s, uint32_t index, N60UnifiedGraphBand * _Nonnull out
) {
    if (index >= s->eqBandCount || index >= N60_MAX_EQ_RENDER_SLOTS) return false;
    const N60BiquadBandSnapshot *b = &s->eqBands[index];
    out->enabled = b->enabled;
    out->type = (int32_t)b->type;
    out->frequencyHz = b->frequencyHz;
    out->gainDB = b->gainDB;
    out->q = b->q;
    out->channelMask = s->eqBandChannelMasks[index];
    out->b0 = b->coefficients.b0; out->b1 = b->coefficients.b1; out->b2 = b->coefficients.b2;
    out->a1 = b->coefficients.a1; out->a2 = b->coefficients.a2;
    out->hasDeviation = b->linkwitzDeviationValid;
    for (int i = 0; i < 5; ++i) out->deviation[i] = b->linkwitzDeviation[i];
    return true;
}

#ifdef __cplusplus
}
#endif

#endif
