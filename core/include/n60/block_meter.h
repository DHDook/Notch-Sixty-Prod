#ifndef N60_BLOCK_METER_H
#define N60_BLOCK_METER_H

/* Per-block meter and safety-limiter kernels (E21 S14 part 5, G87: the backend sweep). The Core Audio bridges used to
 * hold this maths inline; it now lives here so a non-Apple backend shares it. Header-only inline kernels (see
 * c_inline.h): no call crosses a translation unit per sample, and a C bridge or a C++ test includes the same text.
 * Allocation: none. Synchronisation: none (plain values; the bridge publishes the results with its own atomics).
 * Latency: none. Rate: the release coefficient takes the device rate, so the time constant holds at every rate up to
 * 384 kHz. Channels: one lane per call. Reset: the bridge zeroes its accumulators per block.
 *
 * Block meter: for each sample, `n60_block_meter_add` tracks the peak magnitude, the sum of squares (double, so a
 * 384 kHz block does not lose the low bits) and the count of samples above full scale (1.0). `n60_block_meter_rms`
 * turns the sum into an RMS over the block's frame count.
 * Safety limiter: a per-channel gain that releases towards 1 with a one-pole coefficient and clamps instantly when
 * the next sample would exceed the ceiling (`n60_safety_limiter_step`); a non-finite input is replaced with 0. The
 * float gain stalls up to 0.011 dB below unity at 352.8 and 384 kHz (the release step falls under the float spacing);
 * moved unchanged from the bridge, inaudible, covered by the test. */
#include <math.h>
#include <stdbool.h>
#include <stdint.h>

#include "n60/c_inline.h"

#ifdef __cplusplus
extern "C" {
#endif

/* Adds one sample to a lane's block accumulators. NaN is not special-cased here: a caller that must skip NaN tests it
 * first (the speaker route meter does). */
N60_INLINE void n60_block_meter_add(float * peak, double * squareSum, uint64_t * overRange, float value) {
    const float magnitude = fabsf(value);
    if (magnitude > *peak) *peak = magnitude;
    *squareSum += (double)value * (double)value;
    if (magnitude > 1.0f) *overRange += 1u;
}

/* RMS over `frames` samples from a sum of squares; 0 when frames is 0. */
N60_INLINE float n60_block_meter_rms(double squareSum, uint32_t frames) {
    return frames == 0u ? 0.0f : (float)sqrt(squareSum / (double)frames);
}

/* Two device rates are the same rate when they differ by less than half a hertz (the bridges' direct-path test). */
N60_INLINE bool n60_rates_match(double a, double b) {
    return fabs(a - b) < 0.5;
}

/* One-pole release coefficient 1 - exp(-1 / (seconds * rate)); 0 for a non-positive time or rate. */
N60_INLINE float n60_release_alpha(double seconds, double sampleRate) {
    const double tau = seconds * sampleRate;
    return tau > 0.0 ? (float)(1.0 - exp(-1.0 / tau)) : 0.0f;
}

/* One sample of the safety limiter. *gain is the channel's running gain (start at 1). Returns the limited sample and
 * sets *engaged to true when the ceiling clamp fired. Non-finite input becomes 0. */
N60_INLINE float n60_safety_limiter_step(float * gain, float releaseAlpha, float ceiling, float value, bool * engaged) {
    if (!isfinite(value)) value = 0.0f;
    float g = *gain;
    g += (1.0f - g) * releaseAlpha;
    const float magnitude = fabsf(value);
    *engaged = false;
    if (magnitude * g > ceiling) {
        g = ceiling / magnitude;
        *engaged = true;
    }
    *gain = g;
    return value * g;
}

/* Linear crossfade between two renders (the AU rack slot swap): the gain of the new render for frame `frame` of a
 * block that starts `position` frames into a `transitionFrames`-long fade. It reaches exactly 1 on the last frame and
 * stays there; the old render's gain is 1 - alpha, so equal inputs pass unchanged. */
N60_INLINE float n60_linear_crossfade_alpha(uint32_t position, uint32_t frame, uint32_t transitionFrames) {
    const uint64_t absolute = (uint64_t)position + frame + 1u;
    return absolute >= transitionFrames ? 1.0f : (float)absolute / (float)transitionFrames;
}

/* E33 G118: the AU rack exchange's match trim. Multiplies an interleaved buffer by a gain that moves to `target` by at
 * most N60_TRIM_STEP per frame, so a change never steps. At unity and settled the buffer is left bit-exact. The
 * caller keeps `current` between buffers. */
#define N60_TRIM_STEP (1.0f / 2048.0f)
N60_INLINE void n60_trim_apply(float *interleaved, uint32_t frames, uint32_t channels, float *current, float target) {
    float gain = *current;
    if (gain == 1.0f && target == 1.0f) return;
    if (gain == target) {
        const uint64_t samples = (uint64_t)frames * channels;
        for (uint64_t i = 0u; i < samples; ++i) interleaved[i] *= target;
        return;
    }
    for (uint32_t frame = 0u; frame < frames; ++frame) {
        if (gain < target) gain = gain + N60_TRIM_STEP < target ? gain + N60_TRIM_STEP : target;
        else if (gain > target) gain = gain - N60_TRIM_STEP > target ? gain - N60_TRIM_STEP : target;
        for (uint32_t channel = 0u; channel < channels; ++channel)
            interleaved[(uint64_t)frame * channels + channel] *= gain;
    }
    *current = gain;
}

#ifdef __cplusplus
}
#endif
#endif
