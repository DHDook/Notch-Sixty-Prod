/* E33 G118: the level change of the plug-in rack, measured on the programme that is playing, for the matched-level
 * blind comparison. A tap sees the rack stage's input and output, K-weights both (BS.1770-4) and keeps the mean square
 * of N60_RACK_LEVEL_BLOCKS blocks of 100 ms. The reading gates both sides on the input's 400 ms windows (absolute -70
 * LUFS, then -10 LU below their mean), so both sides are judged on the same stretches of programme. The output is read
 * `latencyFrames` later than the input, so a rack with latency is compared on the same audio. Nothing is injected.
 *
 * Allocation: create and destroy only (control thread). Synchronisation: one control thread arms and reads, one render
 * thread feeds; a generation number (lock-free atomics) hands the block sums over, and the render thread stops writing
 * once it has published them. Latency: none added. Rates: any device rate up to 768 kHz. Channels: up to 32,
 * interleaved, each with a weight. Reset: every arm clears the filters and sums on the render thread. */
#ifndef N60_RACK_LEVEL_H
#define N60_RACK_LEVEL_H

#include <stdint.h>

#include "n60/rt_attributes.h"

#ifdef __cplusplus
extern "C" {
#endif

#define N60_RACK_LEVEL_MAX_CHANNELS 32u
#define N60_RACK_LEVEL_BLOCKS 40u       /* 4 s */
#define N60_RACK_LEVEL_MIN_WINDOWS 10u  /* gated 400 ms windows (100 ms apart) a match needs */
#define N60_RACK_LEVEL_MAX_DIFFERENCE_DB 24.0

enum {
    N60_RACK_LEVEL_IDLE = 0,        /* never armed */
    N60_RACK_LEVEL_MEASURING = 1,   /* armed; the render thread has not finished (or no audio is running) */
    N60_RACK_LEVEL_READY = 2,       /* the two powers are valid */
    N60_RACK_LEVEL_TOO_QUIET = 3,   /* silence, or too little programme above the gates */
    N60_RACK_LEVEL_NOT_FINITE = 4,  /* a NaN or infinite sample on either side */
    N60_RACK_LEVEL_IMPLAUSIBLE = 5, /* the output is silent, or more than the limit from the input */
    N60_RACK_LEVEL_INTERRUPTED = 6  /* the rack changed or failed during the measurement */
};

typedef struct n60_rack_level_tap n60_rack_level_tap;

/* `weights` holds one BS.1770 channel weight per channel (0 leaves a channel out, as for LFE); null means all 1.
 * Null on a bad argument or when memory runs out. */
n60_rack_level_tap *n60_rack_level_tap_create(double sampleRate, uint32_t channelCount, const double *weights,
                                              uint64_t latencyFrames);
void n60_rack_level_tap_destroy(n60_rack_level_tap *tap);

/* Control thread: starts a new measurement. */
void n60_rack_level_tap_arm(n60_rack_level_tap *tap);
/* Control thread: a status above; the powers (weighted K-weighted mean squares, 0 unless READY) may be null. */
int32_t n60_rack_level_tap_read(const n60_rack_level_tap *tap, double *inputPower, double *outputPower);

/* Render thread: the stage's input (before it runs, as it may process in place), its output, or a buffer that cannot
 * be compared. All three do nothing unless a measurement is running. A null tap is ignored. */
N60_RT_NONBLOCKING_C void n60_rack_level_tap_input(n60_rack_level_tap *tap, const float *interleaved,
                                                   uint32_t frames);
N60_RT_NONBLOCKING_C void n60_rack_level_tap_output(n60_rack_level_tap *tap, const float *interleaved,
                                                    uint32_t frames);
N60_RT_NONBLOCKING_C void n60_rack_level_tap_interrupt(n60_rack_level_tap *tap);

#ifdef __cplusplus
}
#endif

#endif
