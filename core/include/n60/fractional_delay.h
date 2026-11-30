#ifndef N60_FRACTIONAL_DELAY_H
#define N60_FRACTIONAL_DELAY_H
/* E21 S12 part 5 (G52): ported to core C++ from the C original, behaviour unchanged. Control plane only: design and validation
 * functions never run in an audio callback and never allocate. Latency: none. Rates: any finite rate (8 kHz to 384 kHz validated
 * where the design needs it). Channels: not applicable (the snapshots feed the stereo graph). Reset: plain values, nothing to reset. */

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

N60FractionalDelayTap N60FractionalDelayTapMakeInteger(uint32_t frames);

// Control-plane design of a causal Thiran all-pass approximation for totalFrames.
// Exact integer delays bypass the all-pass completely. For fractional delays, use
// the highest stable order available without changing the requested total delay.
bool N60FractionalDelayTapMake(double totalFrames, N60FractionalDelayTap *tap);

bool N60FractionalDelayTapIsValid(N60FractionalDelayTap tap);

N60InterChannelDelaySnapshot N60InterChannelDelaySnapshotMakeBypassed(void);

// Positive signedDelayMs delays R relative to L. Negative delays L relative to R.
// A common two-frame delay is added only when alignment is enabled so the
// fractional branch can use a third-order Thiran section. This common delay does
// not alter the requested inter-channel offset.
bool N60InterChannelDelaySnapshotMake(
    double sampleRate,
    double signedDelayMs,
    N60InterChannelDelaySnapshot *snapshot
);

bool N60InterChannelDelaySnapshotIsValid(
    N60InterChannelDelaySnapshot snapshot,
    double sampleRate
);

bool N60InterChannelDelaySnapshotsEqual(
    N60InterChannelDelaySnapshot lhs,
    N60InterChannelDelaySnapshot rhs
);

#ifdef __cplusplus
}
#endif

#endif