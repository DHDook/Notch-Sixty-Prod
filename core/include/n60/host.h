/*
 * libn60core host entry (E21 S11). One call, n60_host_process, runs one output block of a built graph on plain
 * non-interleaved buffers: the block's chunking against the graph's maximum block, the sample-time hand-off to an
 * external stage's host, the master, transition and startup/underrun gain, output metering and fault accounting.
 * A platform backend (the macOS Core Audio bridge, the offline tool core/tools/n60_render, a future Linux or Windows
 * backend) only unpacks its own buffer type and timestamps into this shape. No Apple framework, no platform header.
 *
 * Realtime documentation (docs/REALTIME_RULES.md):
 *  - Allocation: none. n60_host is a plain struct the caller owns and initialises with n60_host_init; the lane
 *    pointer arrays live on the stack (at most N60_HOST_MAX_LANES entries).
 *  - Synchronisation: none beyond the graph's own. The host counters are relaxed atomic operations (single writer,
 *    the realtime thread; any thread may read). The ramp, fade, gain and meter structs belong to the caller and are
 *    touched only by the thread that calls n60_host_process.
 *  - Latency: the graph's (n60_graph_latency_frames); the host adds none.
 *  - Sample rate: rate-free except for the deadline budget, which uses the rate given to n60_host_init; valid at
 *    every rate to 384 kHz.
 *  - Channels: 1..N60_HOST_MAX_LANES graph lanes; the gain, metering and fault silence apply to the first
 *    `outputLanes` lanes (at most N60_HOST_METER_LANES metered).
 *  - Reset: n60_host_init zeroes the counters. Graph state is the graph's; the host never resets it.
 *  - Output-gain ramp (v2): a gain change glides linearly over N60_HOST_GAIN_RAMP_SECONDS from the gain reached, so the
 *    largest step per frame is |change| / frames at every rate. A settled ramp returns its target exactly, so a constant
 *    gain renders as it did without one. The caller resets it with n60_host_ramp_set.
 *  - Hooks (chunkBegin, chunkTap) run on the realtime thread and must obey the same rules.
 *  - Arithmetic: gain and meter sums are the float and double operations the stereo bridge ran before this entry
 *    existed, in the same order, so moving the bridge onto it is bit-identical.
 *  - Cross-platform output (E21 G37): the same graph and input give the same output for any block size on one machine
 *    and toolchain, and the offline n60_render path equals the realtime path there. Bit identity across platforms or
 *    toolchains is not a goal (libm and FP contraction differ); cross-platform tests compare within a tolerance.
 */
#ifndef N60_HOST_H
#define N60_HOST_H

#include <stddef.h>
#include <stdint.h>

#include "n60/graph.h"

#ifdef __cplusplus
extern "C" {
#endif

#define N60_HOST_ABI_VERSION 2u /* v2 (E30 S5): n60_host_gain.masterRamp and the output-gain ramp helpers */

#define N60_HOST_MAX_LANES 64u
#define N60_HOST_METER_LANES 8u

/* n60_host_timing.flags */
#define N60_HOST_TIME_SAMPLE_VALID 1u /* sampleTime is the device sample time of frame 0 */
#define N60_HOST_TIME_HOST_VALID 2u   /* hostTime is the device clock reading of frame 0 */

typedef struct n60_host_timing {
    double sampleTime;  /* device sample time of the block's first output frame; 0 when not valid */
    uint64_t hostTime;  /* device clock ticks of the block's first output frame; 0 when not valid */
    uint32_t flags;
    uint32_t reserved;
} n60_host_timing;

/* Linear gain ramp (the transition ramp of an output-gain change). Fields match the stereo bridge's old runtime
 * struct, so the bridge uses this type directly. */
typedef struct n60_host_ramp {
    float currentGain;
    float startGain;
    float targetGain;
    uint32_t totalFrames;
    uint32_t remainingFrames;
    uint64_t appliedCommandSequence;
} n60_host_ramp;

/* Startup fade-in: gain rises linearly from 0 to the master gain over totalFrames. */
typedef struct n60_host_fade {
    uint32_t totalFrames;
    uint32_t remainingFrames;
    uint64_t appliedCommandSequence;
} n60_host_fade;

#if defined(__clang__) && defined(__has_attribute) && !defined(__cplusplus)
#if __has_attribute(nonblocking)
#define N60_HOST_EFFECTS __attribute__((nonblocking))
#endif
#elif defined(__cplusplus) && defined(__clang__) && defined(__has_cpp_attribute)
#if __has_cpp_attribute(clang::nonblocking)
#define N60_HOST_EFFECTS noexcept [[clang::nonblocking]]
#endif
#endif
#ifndef N60_HOST_EFFECTS
#define N60_HOST_EFFECTS
#endif

/* One step of the ramp: returns the gain for the next frame. */
float n60_host_ramp_next(n60_host_ramp *ramp) N60_HOST_EFFECTS;

#define N60_HOST_GAIN_RAMP_SECONDS 0.050
/* A rising output gain takes this many times longer (E30 G23): the loudness contour before it takes its boost off on a
 * 50 ms pole, so a gain that rose as fast would play the bass louder than the level it is heading for. */
#define N60_HOST_GAIN_RISE_FACTOR 4u
/* Any thread. Frames of an output-gain ramp at `sampleRate`; at least 1. */
uint32_t n60_host_gain_ramp_frames(double sampleRate) N60_HOST_EFFECTS;
/* The owning thread. Jumps to `gain` with no ramp left (start, reset, or while the output is silent anyway). */
void n60_host_ramp_set(n60_host_ramp *ramp, float gain) N60_HOST_EFFECTS;
/* The owning thread, once per block. Heads for `target` over `frames` frames (0: at once) from the gain reached. Does
 * nothing while `target` is already the ramp's target, so a ramp in progress is not restarted. */
void n60_host_ramp_follow(n60_host_ramp *ramp, float target, uint32_t frames) N60_HOST_EFFECTS;
/* One step of the startup fade: returns masterGain scaled by the fade for the next frame. */
float n60_host_fade_gain(n60_host_fade *fade, float masterGain) N60_HOST_EFFECTS;

/* Per-block gain. Each frame is multiplied by (fade_gain(master) * ramp_next) * underrunFade, in that order.
 * A NULL ramp or fade is a unity step. underrunFadeOut != 0 steps underrunFade down by underrunFadeStep per frame
 * (not below 0), the matched-rate partial-block fade to silence. The caller keeps the struct across the chunks of
 * one block and writes the ramp and fade states back to its own runtime afterwards. */
typedef struct n60_host_gain {
    float master;
    n60_host_ramp *transition;
    n60_host_fade *startup;
    uint32_t underrunFadeOut;
    float underrunFadeStep;
    float underrunFade; /* starts at 1; carried across chunks */
    n60_host_ramp *masterRamp; /* v2: the master gain of each frame, in place of `master`; NULL = `master` throughout */
} n60_host_gain;

/* Output meter accumulated over the block (the caller zeroes it first). Peak of |x|, sum of x squared in double, and
 * the count of samples with |x| > 1, per lane, measured after the gain. */
typedef struct n60_host_meter {
    uint32_t lanes; /* 1..N60_HOST_METER_LANES, at most the block's outputLanes */
    float peak[N60_HOST_METER_LANES];
    double squareSum[N60_HOST_METER_LANES];
    uint64_t overRange[N60_HOST_METER_LANES];
} n60_host_meter;

/* One chunk (at most the host's maxFrames) of a block, as seen by the hooks. */
typedef struct n60_host_chunk {
    const float *const *in; /* graph input lanes, already offset to the chunk */
    float *const *out;      /* graph output lanes, already offset to the chunk; before the gain in chunkTap */
    uint32_t start;         /* first frame of the chunk within the block */
    uint32_t frames;
    n60_host_timing timing; /* of the chunk's first frame: the block's time plus start */
} n60_host_chunk;

typedef void (*n60_host_chunk_fn)(void *context, const n60_host_chunk *chunk);

typedef struct n60_host_block {
    uint32_t structSize;      /* sizeof(n60_host_block) */
    uint32_t frames;          /* any count; the host splits it into chunks of at most maxFrames */
    uint32_t lanes;           /* graph lanes: the length of `in` and `out` (the graph's channel count, in = out), 1..N60_HOST_MAX_LANES */
    const float *const *in;   /* graph input lanes, `frames` long */
    float *const *out;        /* graph output lanes, `frames` long; the gained output is left here */
    n60_host_timing timing;
    uint32_t outputLanes;     /* the first lanes that are gained, metered and silenced on a graph fault; 0 = none; at most `lanes` */
    uint32_t reserved;        /* must be 0 */
    n60_host_gain *gain;      /* NULL = no gain stage */
    n60_host_meter *meter;    /* NULL = no metering */
    n60_host_chunk_fn chunkBegin; /* before the graph runs on a chunk (an external stage's sample time); may be NULL */
    n60_host_chunk_fn chunkTap;   /* after the graph, before the gain (analysis capture); may be NULL */
    void *context;
} n60_host_block;

typedef struct n60_host_stats {
    uint64_t blocks;
    uint64_t frames;
    uint64_t graphFaults;      /* chunks the graph refused; each was replaced by silence */
    uint64_t deadlineBlocks;   /* blocks given to n60_host_account_deadline */
    uint64_t deadlineOverruns; /* blocks that took longer than their buffer period */
    float worstLoad;           /* largest elapsed / period seen */
} n60_host_stats;

/* Caller-owned state. Treat as opaque; init before use. */
typedef struct n60_host {
    uint32_t maxFrames;
    uint32_t worstLoadBits;
    double sampleRate;
    uint64_t counters[5]; /* blocks, frames, graphFaults, deadlineBlocks, deadlineOverruns */
} n60_host;

/* Control thread. maxFrames must not exceed the graph's maxBlockFrames. BAD_ARGUMENT on a null pointer, zero
 * maxFrames, or a rate that is not positive. */
n60_status n60_host_init(n60_host *host, double sampleRate, uint32_t maxFrames);

/* Realtime thread. Runs one block (see n60_host_block). BAD_ARGUMENT for a malformed block (nothing is written);
 * a graph that refuses a chunk does not fail the call: that chunk's output lanes are silenced, the hooks and the
 * gain still run, and the fault counter rises. */
n60_status n60_host_process(n60_host *host, n60_graph *graph, const n60_host_block *block) N60_HOST_EFFECTS;

/* Realtime thread. Records how long a block of `frames` frames took (elapsedNs) against its buffer period at the
 * host's rate. The backend measures the time; the core reads no clock. */
void n60_host_account_deadline(n60_host *host, uint32_t frames, uint64_t elapsedNs) N60_HOST_EFFECTS;

/* E23 K2 leftovers (E20 G9): the floating-point scope of a platform callback body. n60_host_fp_enter sets subnormal
 * flush-to-zero on the calling thread (AArch64 FPCR.FZ; x86 MXCSR FTZ and DAZ; no-op elsewhere) and returns the
 * caller's control word; n60_host_fp_leave(saved) puts it back. A backend brackets its whole callback with the pair,
 * so the C code it runs outside n60_graph_process (speaker bus, driver processing, resampling) sees the same flush
 * mode as the graph. The one implementation is core/src/platform/fpenv.hpp; backends never write the register.
 * Allocation: none. Synchronisation: none (per-thread register). Latency: two register moves. Rate and channel
 * assumptions: none. Reset: leave restores the saved word; nothing persists. No -ffast-math: NaN and Inf unchanged. */
uint64_t n60_host_fp_enter(void) N60_HOST_EFFECTS;
void n60_host_fp_leave(uint64_t saved) N60_HOST_EFFECTS;

/* Any thread. */
void n60_host_read_stats(const n60_host *host, n60_host_stats *out);

#ifdef __cplusplus
}
#endif

#endif /* N60_HOST_H */
