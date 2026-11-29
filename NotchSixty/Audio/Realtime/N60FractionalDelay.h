#ifndef N60FractionalDelay_h
#define N60FractionalDelay_h

#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

#ifdef __cplusplus
extern "C" {
#endif

#define N60_INTERCHANNEL_DELAY_MAX_MS 20.0
#define N60_FRACTIONAL_DELAY_CAPACITY 8192u
#define N60_FRACTIONAL_DELAY_MAX_ORDER 3u
#define N60_FRACTIONAL_DELAY_COMMON_FRAMES 2u

typedef struct {
    uint32_t integerFrames;
    uint32_t order;
    float denominator[N60_FRACTIONAL_DELAY_MAX_ORDER + 1u];
} N60FractionalDelayTap;

typedef struct {
    bool enabled;
    double signedDelayMs;
    uint32_t commonLatencyFrames;
    N60FractionalDelayTap left;
    N60FractionalDelayTap right;
} N60InterChannelDelaySnapshot;

static inline N60FractionalDelayTap N60FractionalDelayTapMakeInteger(uint32_t frames) {
    N60FractionalDelayTap tap = {0};
    tap.integerFrames = frames;
    tap.order = 0;
    tap.denominator[0] = 1.0f;
    return tap;
}

static inline double N60FractionalDelayBinomial(uint32_t n, uint32_t k) {
    static const double table[4][4] = {
        {1.0, 0.0, 0.0, 0.0},
        {1.0, 1.0, 0.0, 0.0},
        {1.0, 2.0, 1.0, 0.0},
        {1.0, 3.0, 3.0, 1.0},
    };
    return n <= 3u && k <= n ? table[n][k] : 0.0;
}

// Control-plane design of a causal Thiran all-pass approximation for totalFrames.
// Exact integer delays bypass the all-pass completely. For fractional delays, use
// the highest stable order available without changing the requested total delay.
static inline bool N60FractionalDelayTapMake(double totalFrames, N60FractionalDelayTap *tap) {
    if (tap == NULL || !isfinite(totalFrames) || totalFrames < 0.0
        || totalFrames >= (double)(N60_FRACTIONAL_DELAY_CAPACITY - 1u)) {
        return false;
    }

    double floorFramesDouble = floor(totalFrames);
    uint32_t floorFrames = (uint32_t)floorFramesDouble;
    double fraction = totalFrames - floorFramesDouble;
    if (fraction < 1.0e-6 || (1.0 - fraction) < 1.0e-6) {
        uint32_t rounded = (uint32_t)llround(totalFrames);
        *tap = N60FractionalDelayTapMakeInteger(rounded);
        return rounded < N60_FRACTIONAL_DELAY_CAPACITY;
    }

    uint32_t order = floorFrames >= 2u ? 3u : floorFrames + 1u;
    uint32_t integerFrames = floorFrames - (order - 1u);
    double desiredAllPassDelay = (double)(order - 1u) + fraction;

    N60FractionalDelayTap designed = {0};
    designed.integerFrames = integerFrames;
    designed.order = order;
    designed.denominator[0] = 1.0f;

    for (uint32_t k = 1; k <= order; ++k) {
        double product = 1.0;
        for (uint32_t n = 0; n <= order; ++n) {
            double numerator = desiredAllPassDelay - (double)order + (double)n;
            double denominator = desiredAllPassDelay - (double)order + (double)k + (double)n;
            if (!isfinite(denominator) || fabs(denominator) < 1.0e-12) return false;
            product *= numerator / denominator;
        }
        double coefficient = ((k & 1u) ? -1.0 : 1.0)
            * N60FractionalDelayBinomial(order, k)
            * product;
        if (!isfinite(coefficient) || fabs(coefficient) >= 1.0) return false;
        designed.denominator[k] = (float)coefficient;
    }

    *tap = designed;
    return true;
}

static inline bool N60FractionalDelayTapIsValid(N60FractionalDelayTap tap) {
    if (tap.integerFrames >= N60_FRACTIONAL_DELAY_CAPACITY || tap.order > N60_FRACTIONAL_DELAY_MAX_ORDER) return false;
    if (tap.order == 0u) return tap.denominator[0] == 1.0f || tap.denominator[0] == 0.0f;
    if (!isfinite(tap.denominator[0]) || fabsf(tap.denominator[0] - 1.0f) > 1.0e-6f) return false;
    for (uint32_t k = 1; k <= tap.order; ++k) {
        if (!isfinite(tap.denominator[k]) || fabsf(tap.denominator[k]) >= 1.0f) return false;
    }
    return true;
}

static inline N60InterChannelDelaySnapshot N60InterChannelDelaySnapshotMakeBypassed(void) {
    N60InterChannelDelaySnapshot snapshot = {0};
    snapshot.left = N60FractionalDelayTapMakeInteger(0u);
    snapshot.right = N60FractionalDelayTapMakeInteger(0u);
    return snapshot;
}

// Positive signedDelayMs delays R relative to L. Negative delays L relative to R.
// A common two-frame delay is added only when alignment is enabled so the
// fractional branch can use a third-order Thiran section. This common delay does
// not alter the requested inter-channel offset.
static inline bool N60InterChannelDelaySnapshotMake(
    double sampleRate,
    double signedDelayMs,
    N60InterChannelDelaySnapshot *snapshot
) {
    if (snapshot == NULL || !isfinite(sampleRate) || sampleRate <= 0.0
        || !isfinite(signedDelayMs)
        || signedDelayMs < -N60_INTERCHANNEL_DELAY_MAX_MS
        || signedDelayMs > N60_INTERCHANNEL_DELAY_MAX_MS) {
        return false;
    }

    if (fabs(signedDelayMs) < 1.0e-9) {
        *snapshot = N60InterChannelDelaySnapshotMakeBypassed();
        return true;
    }

    double relativeFrames = fabs(signedDelayMs) * sampleRate / 1000.0;
    double commonFrames = (double)N60_FRACTIONAL_DELAY_COMMON_FRAMES;
    N60FractionalDelayTap directTap = {0};
    N60FractionalDelayTap delayedTap = {0};
    if (!N60FractionalDelayTapMake(commonFrames, &directTap)
        || !N60FractionalDelayTapMake(commonFrames + relativeFrames, &delayedTap)) {
        return false;
    }

    N60InterChannelDelaySnapshot made = {0};
    made.enabled = true;
    made.signedDelayMs = signedDelayMs;
    made.commonLatencyFrames = N60_FRACTIONAL_DELAY_COMMON_FRAMES;
    if (signedDelayMs > 0.0) {
        made.left = directTap;
        made.right = delayedTap;
    } else {
        made.left = delayedTap;
        made.right = directTap;
    }
    *snapshot = made;
    return true;
}

static inline bool N60InterChannelDelaySnapshotIsValid(
    N60InterChannelDelaySnapshot snapshot,
    double sampleRate
) {
    if (!isfinite(sampleRate) || sampleRate <= 0.0
        || !isfinite(snapshot.signedDelayMs)
        || snapshot.signedDelayMs < -N60_INTERCHANNEL_DELAY_MAX_MS
        || snapshot.signedDelayMs > N60_INTERCHANNEL_DELAY_MAX_MS
        || !N60FractionalDelayTapIsValid(snapshot.left)
        || !N60FractionalDelayTapIsValid(snapshot.right)) {
        return false;
    }
    if (!snapshot.enabled) {
        return fabs(snapshot.signedDelayMs) < 1.0e-9 && snapshot.commonLatencyFrames == 0u;
    }
    return snapshot.commonLatencyFrames == N60_FRACTIONAL_DELAY_COMMON_FRAMES;
}

static inline bool N60InterChannelDelaySnapshotsEqual(
    N60InterChannelDelaySnapshot lhs,
    N60InterChannelDelaySnapshot rhs
) {
    return lhs.enabled == rhs.enabled && lhs.signedDelayMs == rhs.signedDelayMs;
}

#ifdef __cplusplus
}
#endif

#endif