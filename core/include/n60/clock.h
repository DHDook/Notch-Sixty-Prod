/*
 * Multi-device clock following (E37 S1, domain version N60_CLOCK_ABI_VERSION). Pure C interface, no platform header.
 *
 * Three parts, all in libn60core, none touching an Apple framework:
 *   1. n60_clock_dll: a second-order delay-locked loop per device. The backend feeds it (frames, host seconds) from each
 *      IOProc's timestamp; it publishes the device's measured rate against the host clock. Re-derived from the public
 *      description of a delay-locked loop (Adriaensen, "Using a DLL to filter time", LAC 2005): no GPL source.
 *   2. n60_clock_follower: the satellite's policy. It compares the master's and the satellite's measured rates, trims the
 *      ratio with a slow fill loop, slew-limits it, and runs the lock, loss-of-lock and shared-clock bypass states
 *      (bypass when the ratio stays within +-0.1 ppm for 60 s, leaves beyond +-0.5 ppm; owner Q2, 30 Nov 2026).
 *   3. n60_clock_resampler: a polyphase variable-ratio resampler fed through a single-producer single-consumer ring (the
 *      master writes at its rate, the satellite reads at its own). A precise kernel (Kaiser, 96 taps, 2048 phases: flat
 *      to 0.01 dB up to 0.9 x the lower Nyquist, at least 120 dB stopband, owner Q1). A low-frequency variant runs the
 *      same engine on a half-band-decimated lane for subwoofer-only satellites. Bypass is a bit-exact fixed-ratio copy
 *      (full-band lane only), entered and left through a short crossfade.
 *
 * Threads. A DLL is updated by the thread of the device it measures and read (n60_clock_dll_rate) from any thread. A
 * follower and the resampler's pull side belong to the satellite's thread; the resampler's push side belongs to the
 * master's thread. Create, destroy, reset and recentre of the pull side are control-plane calls (reset needs both sides idle).
 *
 * Realtime (AGENTS.md section 4). Allocation: only in the *_create functions (off the audio thread, nothrow, null on
 * failure); update, push, pull and every read are allocation-free, lock-free and make no system call. Sizes are fixed at
 * create for the largest rate and channel count. Latency: taps/2 input frames at full band; the low-frequency lane adds
 * about 36 lane frames per halving stage on each side (n60_clock_resampler_latency_frames reports the total in input
 * frames). Sample rates: any, 44.1 to 384 kHz and beyond; the kernel is normalised, so quality does not depend on the
 * rate. Channels: 1 to N60_CLOCK_MAX_CHANNELS. Reset: n60_clock_*_reset returns the object to its created state.
 * No threads, no wall clock, no randomness: every result is a deterministic function of the inputs.
 */
#ifndef N60_CLOCK_H
#define N60_CLOCK_H

#include <stddef.h>
#include <stdint.h>

#include "n60/rt_attributes.h"

#ifdef __cplusplus
extern "C" {
#endif

#define N60_CLOCK_ABI_VERSION 6u /* v2 (E37 S2): n60_clock_ring_sizing and the n60_satellite object. v3 (E37 S2b): program mode
                                  * (N60_CLOCK_FOLLOW_PROGRAM), satellite status fillFrames and hostTimeInvalidBlocks, ring cap 2^20.
                                  * v4 (E37 S4a): anchored satellite delay (N60_CLOCK_SATELLITE_ANCHORED, two appended config
                                  * fields) and the offset probe player (section 6).
                                  * v5 (E39 S6a): satellite stamp windows and the presentation-offset estimate (section 7)
                                  * v6 (E39 S8): the estimate with the leader's block in frames, and the offset judgement */

#define N60_CLOCK_MAX_CHANNELS 40u
#define N60_CLOCK_DEFAULT_TAPS 96u
#define N60_CLOCK_DEFAULT_PHASES 2048u
#define N60_CLOCK_MAX_TAPS 128u
#define N60_CLOCK_MAX_PHASES 4096u
#define N60_CLOCK_FADE_FRAMES 512u /* bypass crossfade and mute ramp, in output frames */
#define N60_CLOCK_MAX_RING_FRAMES (1u << 20) /* ring capacity limit in lane frames (v3; was 2^24) */

/* Follower and satellite `flags` (v3; the old `reserved` word, so a zero word is the v2 behaviour, bit-identical).
 * PROGRAM: the path carries live program audio (the capture-to-output bridges), so it never mutes for lock. While
 * UNLOCKED or LOCKING the follower applies the measured ratio when it is credible (else 0 ppm) plus a fill trim with the
 * gains of the legacy bridge controller; LOCKED hands over through the slew limit with no re-centre; an xrun still counts
 * as a lost lock but only re-primes the resampler behind its own short fade. Bypass never engages. */
#define N60_CLOCK_FOLLOW_PROGRAM 1u
/* v4, satellite config only. ANCHORED: the satellite's delay behind the master is fixed in host time instead of following
 * the phase of the two callbacks. Every prime (start, lock, re-lock, underrun) places the read head exactly
 * targetFill + anchorLeadFrames master frames behind the frame the master presents at the satellite block's host time
 * (from the master's last push and its measured rate), and the fill trim steers that host-time fill, not the ring fill
 * (which carries a sawtooth of up to a master block). So the path delay is the same after every restart and equals
 * n60_satellite_latency_frames, and a measured device offset (S4) stays valid. Needs valid host times on both sides;
 * without them it primes as v3 does. Not for program mode. */
#define N60_CLOCK_SATELLITE_ANCHORED 2u

uint32_t n60_clock_abi_version(void);

/* ---- 1. Per-device rate measurement ---------------------------------------------------------------------------- */

typedef struct n60_clock_dll n60_clock_dll;

/* bandwidthHz <= 0 selects 0.1 Hz (settles in about 20 s). Returns null for a non-positive rate. Control plane. */
n60_clock_dll *n60_clock_dll_create(double nominalRate, double bandwidthHz);
void n60_clock_dll_destroy(n60_clock_dll *dll);
/* Owner thread only. The next update starts a fresh measurement at the nominal rate. */
N60_RT_NONBLOCKING_C void n60_clock_dll_reset(n60_clock_dll *dll);
/* Realtime, owner thread. `frames` is the length of the block that begins at `hostSeconds` (seconds on any steady
 * clock; the first call sets the origin). Ignores non-finite times, zero frames and times that do not advance. */
N60_RT_NONBLOCKING_C void n60_clock_dll_update(n60_clock_dll *dll, uint32_t frames, double hostSeconds);
/* Any thread. Measured frames per second of the host clock; the nominal rate until two updates have been seen. */
N60_RT_NONBLOCKING_C double n60_clock_dll_rate(const n60_clock_dll *dll);
/* Any thread. Number of updates accepted since the last reset. */
N60_RT_NONBLOCKING_C uint64_t n60_clock_dll_updates(const n60_clock_dll *dll);

/* ---- 2. Follower policy ---------------------------------------------------------------------------------------- */

#define N60_CLOCK_STATE_UNLOCKED 0u /* measuring or lost lock: the satellite is muted */
#define N60_CLOCK_STATE_LOCKING 1u  /* the ratio is being checked for stability: still muted */
#define N60_CLOCK_STATE_LOCKED 2u   /* resampling at the tracked ratio */
#define N60_CLOCK_STATE_BYPASS 3u   /* shared clock: bit-exact copy */

typedef struct n60_clock_follower_config {
    uint32_t structSize;          /* sizeof */
    uint32_t flags;               /* N60_CLOCK_FOLLOW_* (v3; 0 before) */
    double masterRate;            /* nominal rates (Hz) */
    double satelliteRate;
    double fillTargetFrames;      /* the ring fill the trim centres on, in resampler input frames */
    double maxRatioPpm;           /* beyond this the ratio is not credible: unlocked (default 500) */
    double lockWindowSeconds;     /* the ratio must stay inside lockSpreadPpm for one window to lock (default 3) */
    double lockSpreadPpm;         /* default 3 */
    double bypassEnterPpm;        /* default 0.1 */
    double bypassLeavePpm;        /* default 0.5 */
    double bypassSettleSeconds;   /* default 60 */
    double trimPpmPerFill;        /* proportional fill trim, ppm per unit of normalised fill error (default 1) */
    double trimIntegralPpmPerSecond; /* default 0.02 */
    double trimLimitPpm;          /* default 50 */
    double slewPpmPerSecond;      /* limit on the change of the applied ratio while locked (default 20) */
    double fillLimit;             /* |normalised fill error| beyond this loses lock (default 0.75) */
} n60_clock_follower_config;

/* Fills the defaults for the two nominal rates and a fill target. */
void n60_clock_follower_config_default(n60_clock_follower_config *cfg, double masterRate, double satelliteRate,
                                       double fillTargetFrames);
/* v3: sets N60_CLOCK_FOLLOW_PROGRAM and the legacy bridge gains (trim 300 ppm per unit fill error, integral 90 ppm/s, trim
 * limit 1000 ppm, slew 120 ppm/s, credible ratio 1000 ppm) on a config filled by the _default function. */
void n60_clock_follower_config_program(n60_clock_follower_config *cfg);

typedef struct n60_clock_follower_status {
    uint32_t state;               /* N60_CLOCK_STATE_* */
    uint32_t bypass;              /* 1 in BYPASS */
    uint32_t mute;                /* 1 unless LOCKED or BYPASS */
    uint32_t reserved;
    double ratioPpm;              /* the applied correction: input frames per output frame = nominal x (1 + ppm x 1e-6) */
    double measuredPpm;           /* the DLL ratio before trim and slew, relative to the nominal ratio */
    double fillError;             /* (fill - target) / target */
    uint64_t lockCount;           /* times LOCKED was reached */
    uint64_t lossCount;           /* times lock was lost */
    uint64_t reserved2[4];        /* zero; later versions append fields here without changing the size */
} n60_clock_follower_status;

typedef struct n60_clock_follower n60_clock_follower;

/* Control plane. Null for an invalid configuration. */
n60_clock_follower *n60_clock_follower_create(const n60_clock_follower_config *cfg);
void n60_clock_follower_destroy(n60_clock_follower *f);
/* Back to UNLOCKED, the trim and the bypass timer cleared. */
N60_RT_NONBLOCKING_C void n60_clock_follower_reset(n60_clock_follower *f);
/* Realtime, satellite thread. Once per satellite callback. `masterRate` and `satelliteRate` are the DLL measurements
 * (n60_clock_dll_rate), `fillFrames` the ring fill, `xruns` the running total of overruns plus underruns (any increase
 * loses lock), `elapsedSeconds` the time since the previous call. Returns the new state. */
N60_RT_NONBLOCKING_C uint32_t n60_clock_follower_update(n60_clock_follower *f, double masterRate, double satelliteRate, double fillFrames,
                                   uint64_t xruns, double elapsedSeconds);
/* Same thread as update (a plain copy, not atomic); the control plane reads a copy the satellite thread publishes. */
N60_RT_NONBLOCKING_C void n60_clock_follower_status_get(const n60_clock_follower *f, n60_clock_follower_status *out);

/* ---- 3. Resampler ---------------------------------------------------------------------------------------------- */

typedef struct n60_clock_resampler_config {
    uint32_t structSize;          /* sizeof */
    uint32_t channels;            /* 1 to N60_CLOCK_MAX_CHANNELS */
    double inputRate;             /* the master's rate (what push delivers) */
    double outputRate;            /* the satellite's rate (what pull delivers) */
    uint32_t capacityFrames;      /* ring size in lane frames (rounded up to a power of two); at least 256 */
    uint32_t targetFillFrames;    /* pull starts when the ring holds this many lane frames; at least taps */
    uint32_t taps;                /* 0 = N60_CLOCK_DEFAULT_TAPS; even, 16 to N60_CLOCK_MAX_TAPS */
    uint32_t phases;              /* 0 = N60_CLOCK_DEFAULT_PHASES; 64 to N60_CLOCK_MAX_PHASES */
    uint32_t lowFrequencyHalvings;/* 0 = full band; 1 to 4 = decimate by 2^n for subwoofer-only satellites */
    uint32_t reserved;
} n60_clock_resampler_config;

typedef struct n60_clock_control {
    double ratioPpm;              /* from the follower */
    uint32_t bypass;              /* 1 = bit-exact copy (needs equal rates and a full-band lane; else ignored) */
    uint32_t mute;                /* 1 = fade to silence, keep consuming */
    double reserved[2];           /* zero; later versions read fields here */
} n60_clock_control;

typedef struct n60_clock_resampler_status {
    uint32_t fillFrames;          /* lane frames held between the read position and the write index */
    uint32_t primed;              /* 1 once output is running */
    uint32_t bypassActive;        /* 1 while the output is the bit-exact copy (crossfade finished) */
    uint32_t reserved;
    uint64_t pushedFrames;        /* lane frames accepted */
    uint64_t producedFrames;      /* output frames produced from real input */
    uint64_t overruns;            /* push calls that dropped frames because the ring was full, counted from the first pull
                                     after create, reset or a satellite relock (earlier drops are start-up fill, not
                                     overruns; E37 G30) */
    uint64_t droppedFrames;       /* lane frames those counted push calls dropped */
    uint64_t underruns;           /* pull calls that ran out of input after priming */
    uint64_t starvedFrames;
    uint64_t reserved2[4];        /* zero; later versions append fields here without changing the size */
} n60_clock_resampler_status;

typedef struct n60_clock_resampler n60_clock_resampler;

/* Control plane: allocates the ring, the coefficient table and the filter state. Null on invalid input or failure. */
n60_clock_resampler *n60_clock_resampler_create(const n60_clock_resampler_config *cfg);
void n60_clock_resampler_destroy(n60_clock_resampler *r);
/* Both sides idle. Clears the ring, the filters and the counters. */
void n60_clock_resampler_reset(n60_clock_resampler *r);
/* Fills the defaults: a ring of 8192 lane frames and a target of 1024 lane frames (21 ms and 2.7 ms at 384 kHz full band). The caller sizes both for
 * its buffer size: the ring must hold the target plus two buffers, and a low-frequency lane divides the rate, so the same
 * counts cover 2^halvings times as much time. */
void n60_clock_resampler_config_default(n60_clock_resampler_config *cfg, double inputRate, double outputRate,
                                        uint32_t channels);

/* Realtime, master thread. Interleaved input at inputRate. Returns the lane frames accepted (the rest are dropped and
 * counted). */
N60_RT_NONBLOCKING_C uint32_t n60_clock_resampler_push(n60_clock_resampler *r, const float *interleaved, uint32_t frames);
/* Realtime, satellite thread. Writes exactly `frames` interleaved output frames at outputRate; frames with no input
 * behind them are silent (counted, and the next call re-primes behind a fade-in). Returns the frames made from real
 * input. `ctl` may be null (ratio 0, no bypass, no mute). */
N60_RT_NONBLOCKING_C uint32_t n60_clock_resampler_pull(n60_clock_resampler *r, float *interleaved, uint32_t frames,
                                  const n60_clock_control *ctl);
/* Realtime, satellite thread. Drops back to priming: the next pull waits for targetFillFrames and fades in. Use after
 * the follower reports a lost lock. */
N60_RT_NONBLOCKING_C void n60_clock_resampler_recentre(n60_clock_resampler *r);
/* Any thread, request honoured at the next pull. Like recentre but without the fade-out: the output goes silent at once
 * and the next lock fades in. For a device that was stopped (nothing was playing, so there is nothing to fade). */
N60_RT_NONBLOCKING_C void n60_clock_resampler_restart(n60_clock_resampler *r);
/* Any thread (relaxed reads). */
N60_RT_NONBLOCKING_C void n60_clock_resampler_status_get(const n60_clock_resampler *r, n60_clock_resampler_status *out);
/* Total latency in input frames (kernel half-width, plus the half-band stages of the low-frequency lane). */
double n60_clock_resampler_latency_frames(const n60_clock_resampler *r);

/* ---- 4. Ring sizing (E37 S2, G5) ------------------------------------------------------------------------------- */

/* Sizes the resampler ring and its start fill from the two devices' buffer sizes and rates, in lane frames (the rate
 * divided by 2^halvings). The target holds the satellite's longest block (converted to input frames), the master's
 * block and the kernel's look-ahead, so a block of either thread never starves or overruns the other; the capacity holds
 * the target plus one more of each block and the reclaim lag. Returns 1 on success, 0 for a non-positive rate or buffer
 * or a capacity above N60_CLOCK_MAX_RING_FRAMES (2^20) frames (outputs untouched). */
uint32_t n60_clock_ring_sizing(double masterRate, double satelliteRate, uint32_t masterBufferFrames,
                               uint32_t satelliteBufferFrames, uint32_t lowFrequencyHalvings, uint32_t taps,
                               uint32_t *capacityFrames, uint32_t *targetFillFrames);

/* ---- 5. Satellite output (E37 S2) ------------------------------------------------------------------------------ */

/* One satellite device's whole path: the two DLLs, the follower and the resampler, driven from the two IOProcs.
 * The master thread calls n60_satellite_push once per master callback; the satellite thread calls n60_satellite_render
 * once per satellite callback. No lock, no allocation, no system call in either. Both rates may be anything from 44.1 to
 * 384 kHz and need not be equal (equal rates are the shared-clock case: the bit-exact bypass). */
typedef struct n60_satellite_config {
    uint32_t structSize;               /* sizeof */
    uint32_t channels;                 /* the satellite's channels, 1 to N60_CLOCK_MAX_CHANNELS */
    double masterRate;                 /* nominal rates (Hz) */
    double satelliteRate;
    uint32_t masterBufferFrames;       /* the callbacks' buffer sizes, for n60_clock_ring_sizing */
    uint32_t satelliteBufferFrames;
    uint32_t lowFrequencyHalvings;     /* 0 = full band; 1 to 4 for a subwoofer-only satellite */
    uint32_t flags;                    /* N60_CLOCK_FOLLOW_* (v3; 0 before): PROGRAM for the capture-to-output bridges;
                                        * N60_CLOCK_SATELLITE_ANCHORED (v4) */
    /* v4, read only with ANCHORED (a v3-sized struct is still accepted and reads them as 0). In master frames: */
    uint32_t anchorLeadFrames;         /* how far ahead of the master the satellite's callback may run (its safety offset
                                        * plus buffer, at the master rate): added to the anchored delay so the read head
                                        * never needs frames the master has not pushed yet */
    uint32_t anchorHistoryFrames;      /* how far ahead the master's callback may run (its safety offset plus buffer): extra
                                        * ring so the read head's frames are still held when the satellite runs late */
} n60_satellite_config;

typedef struct n60_satellite_status {
    uint32_t state;                    /* N60_CLOCK_STATE_* */
    uint32_t primed;
    double ratioPpm;                   /* applied correction */
    double measuredPpm;
    double fillError;
    double masterMeasuredRate;         /* DLL measurements (Hz) */
    double satelliteMeasuredRate;
    double latencyFrames;              /* what the path adds, in satellite output frames (n60_satellite_latency_frames) */
    uint64_t lockCount, lossCount;
    uint64_t overruns, underruns;
    uint64_t droppedFrames, starvedFrames;
    uint64_t relockCount;              /* n60_satellite_relock calls honoured */
    uint64_t hostTimeInvalidBlocks;    /* v3: push and render calls whose host time was 0 or not finite (the DLL ignored them) */
    uint64_t fillFrames;               /* v3: lane frames held in the ring at the last render */
    uint64_t reserved[2];              /* zero */
} n60_satellite_status;

typedef struct n60_satellite n60_satellite;

/* Control plane. Null on invalid input or failure. */
n60_satellite *n60_satellite_create(const n60_satellite_config *cfg);
void n60_satellite_destroy(n60_satellite *s);
/* Master thread, once per master callback: interleaved frames at masterRate, and the block's host time in seconds
 * (any steady clock, the same for every call). Returns the frames accepted. */
N60_RT_NONBLOCKING_C uint32_t n60_satellite_push(n60_satellite *s, const float *interleaved, uint32_t frames, double masterHostSeconds);
/* Satellite thread, once per satellite callback: writes exactly `frames` interleaved frames at satelliteRate (silence
 * while unlocked or muted, fades on every start, stop and re-lock). `hostSeconds` is the block's host time. Returns the
 * frames made from real input. */
N60_RT_NONBLOCKING_C uint32_t n60_satellite_render(n60_satellite *s, float *interleaved, uint32_t frames, double satelliteHostSeconds);
/* Any thread: asks the satellite thread to restart at its next callback: silent output, a fresh measurement, then a fade-in
 * when it locks (after the device was stopped, replugged, slept or changed rate; nothing was playing, so no fade-out). Never touches the master side.
 * Ring drops before the satellite's next render are start-up fill again and are not counted as overruns (E37 G30). */
void n60_satellite_relock(n60_satellite *s);
/* Any thread: the satellite thread mutes behind a fade while set (a user stop of that device). */
void n60_satellite_set_muted(n60_satellite *s, uint32_t muted);
/* Any thread (the satellite thread's last published copy, relaxed). */
void n60_satellite_status_get(const n60_satellite *s, n60_satellite_status *out);
/* Latency the path adds to the satellite's channels relative to the master's, in satellite output frames: the kernel
 * look-ahead and half-band delays plus the ring's start fill (plus anchorLeadFrames when ANCHORED). The device's own
 * latency, safety offset and buffer are not included; the Core Audio side adds them. Exact when ANCHORED (host-time
 * presentation of the same graph frame); the mean when not. */
double n60_satellite_latency_frames(const n60_satellite *s);

/* ---- 6. Offset probe (v4, E37 S4a) ----------------------------------------------------------------------------- */

/* A one-shot player the master callback runs over the flattened block after the graph renders it and before the block is
 * split between the master and the satellites, so a probe written on a satellite channel travels through that
 * satellite's ring, follower and resampler exactly as music does. It writes (replaces) its signal on up to two channels,
 * from the first frame of a block, once per cue; every other channel is untouched. Used by the offset measurement: the
 * same frame leaves on one master channel and one satellite channel, and a loopback recorder times the two arrivals.
 *
 * The signal is fixed: the core generates the offset chirp itself (n60_measure_offset_chirp_defaults: 2 to 18 kHz, 50 ms,
 * -30 dBFS peak, 5 ms fades) at the master rate. The probe bypasses the graph, its crossovers and its limiters, so no
 * caller can hand it anything louder or wider-band (Q13: a borrowed speaker channel gets milliwatts, never a full-band or
 * full-scale signal).
 *
 * Realtime. Allocation: create only. Render is allocation-free and lock-free; the control plane
 * reaches it through atomics (targets, a cue counter and a clear counter). A cue that arrives while a playback runs waits
 * for its end and the next block start. Latency: none (it adds nothing to the path). Rates: 40 to 768 kHz (the
 * chirp's 18 kHz top needs at least 40 kHz). Channels: target indices below the block's channel count; others are ignored. Reset: clear. */
#define N60_CLOCK_PROBE_NONE 0xFFFFFFFFu
#define N60_CLOCK_PROBE_MAX_FRAMES (1u << 18)

typedef struct n60_clock_probe n60_clock_probe;

typedef struct n60_clock_probe_status {
    uint64_t cues;                     /* cues posted */
    uint64_t played;                   /* playbacks finished */
    uint32_t playing;                  /* 1 while a playback runs */
    uint32_t reserved;
} n60_clock_probe_status;

/* Control plane. Generates the offset chirp at `masterRate`. Null for a rate outside 40 to 768 kHz or on failure. */
n60_clock_probe *n60_clock_probe_create(double masterRate);
/* Any thread. The probe's length in frames (the chirp at its rate). */
uint32_t n60_clock_probe_frames(const n60_clock_probe *p);
void n60_clock_probe_destroy(n60_clock_probe *p);
/* Any thread. The two flattened channels the next playback writes (N60_CLOCK_PROBE_NONE for none); read when a playback
 * starts, so a change never splits one. */
void n60_clock_probe_set_targets(n60_clock_probe *p, uint32_t channelA, uint32_t channelB);
/* Any thread. One more playback. */
void n60_clock_probe_cue(n60_clock_probe *p);
/* Any thread, honoured at the next render: stops a playback and drops every cue not yet started. */
void n60_clock_probe_clear(n60_clock_probe *p);
/* Realtime, master thread. Interleaved block of `channels` channels. */
void n60_clock_probe_render(n60_clock_probe *p, float *interleaved, uint32_t channels, uint32_t frames);
/* Any thread (relaxed). */
void n60_clock_probe_status_get(const n60_clock_probe *p, n60_clock_probe_status *out);


/* ---- 7. Start offset estimate (v5, E39 S6a) ---------------------------------------------------------------------- */

/* Each satellite can record a decimated window of (host time, graph frame) stamps on both sides: the leader's push (the
 * host time its block is presented at, and the graph frame that block starts at) and the member's render (its block's host
 * time, and the graph frame its read head presents at the block's first output frame). Graph frames are at the leader's
 * rate, counted from the satellite's first push. `n60_clock_offset_estimate` is off-thread and pure: it fits host time
 * against graph frame on each side by least squares and returns when the member presents a graph frame against the leader,
 * plus both sides' reported device latencies. Deterministic: fixed summation order, no threads, no allocation.
 *
 * Realtime. Allocation: the window is allocated at create (about 32 KiB per satellite); push and render only write into it.
 * Synchronisation: the master thread owns the leader array, the satellite thread the member array, each publishes its count
 * with release; arm and read are control plane, and a read is meant for a window that has filled (or after the arm's
 * second) and not while a re-arm happens. Latency: none. Rates: any. Reset: arm clears both sides. */
#define N60_CLOCK_STAMP_CAPACITY 1024u      /* stamps per side */
#define N60_CLOCK_OFFSET_MIN_STAMPS 16u     /* valid stamps per side below which the estimate is INSUFFICIENT */

#define N60_CLOCK_OFFSET_OK 0u
#define N60_CLOCK_OFFSET_INSUFFICIENT 1u   /* too few valid stamps on a side: no value */
#define N60_CLOCK_OFFSET_UNSTABLE 2u       /* stamps scatter more than one block from the fit, or the slope is not the rate's */
#define N60_CLOCK_OFFSET_BAD_ARGUMENT 3u

typedef struct n60_clock_stamp {
    double hostSeconds;                /* the block's host time (seconds, one steady clock for both sides) */
    double frame;                      /* the graph frame (leader-rate frames) the block starts at */
} n60_clock_stamp;

typedef struct n60_clock_offset_result {
    uint32_t structSize;               /* sizeof */
    uint32_t status;                   /* N60_CLOCK_OFFSET_*; the other fields are 0 unless OK */
    double offsetSeconds;              /* how much later the member presents a graph frame than the leader (negative: earlier),
                                        * reported latencies included */
    double residualRmsSeconds;         /* both sides' fit residuals combined */
    double leaderRate, memberRate;     /* frames per second the fits measured on each side */
    uint32_t leaderUsed, memberUsed;   /* stamps kept after dropping bad ones */
    uint32_t leaderDropped, memberDropped;
} n60_clock_offset_result;

/* Any thread, pure. `leaderLatencySeconds` and `memberLatencySeconds` are the devices' reported latency, safety offset and
 * stream latency; `nominalRate` is the leader's rate; `maxStepSeconds` is one leader block in seconds (a stamp farther than
 * that from the fit is dropped, and the fit repeated). A stamp with host time 0 or not finite is ignored. Returns the status. */
uint32_t n60_clock_offset_estimate(const n60_clock_stamp *leader, uint32_t leaderCount, const n60_clock_stamp *member,
                                   uint32_t memberCount, double nominalRate, double leaderLatencySeconds,
                                   double memberLatencySeconds, double maxStepSeconds, n60_clock_offset_result *out);

/* v6. The same with the scatter gate worked out here: one leader block of `leaderBlockFrames` at `nominalRate`. */
uint32_t n60_clock_offset_estimate_blocks(const n60_clock_stamp *leader, uint32_t leaderCount, const n60_clock_stamp *member,
                                          uint32_t memberCount, double nominalRate, double leaderLatencySeconds,
                                          double memberLatencySeconds, uint32_t leaderBlockFrames,
                                          n60_clock_offset_result *out);

/* v6 (E39 S8, G17). The judgement of an estimate at a group start. What the reported latencies explain (member minus
 * leader, plus the satellite path's own) is subtracted; the rest is compared with the baseline stored for the pair.
 * Off-thread, pure, no allocation. */
#define N60_CLOCK_OFFSET_WARN_SECONDS 0.0001 /* a move above this warns (Q11) */
#define N60_CLOCK_OFFSET_STOP_SECONDS 0.001  /* a move above this stops the group (Q11) */

#define N60_CLOCK_OFFSET_JUDGE_OK 0u
#define N60_CLOCK_OFFSET_JUDGE_WARN 1u
#define N60_CLOCK_OFFSET_JUDGE_STOP 2u
#define N60_CLOCK_OFFSET_JUDGE_NO_BASELINE 3u  /* nothing stored: `unexplainedSeconds` is the baseline to store */
#define N60_CLOCK_OFFSET_JUDGE_BAD_ARGUMENT 4u /* a value is not finite: nothing is judged */

typedef struct n60_clock_offset_judgement {
    uint32_t structSize; /* sizeof */
    uint32_t verdict;    /* N60_CLOCK_OFFSET_JUDGE_* */
    double unexplainedSeconds;
    double movedSeconds; /* distance from the baseline, 0 without one */
} n60_clock_offset_judgement;

/* `baselineSeconds` is read only when `hasBaseline` is not 0. Returns the verdict. */
uint32_t n60_clock_offset_judge(double estimateSeconds, double leaderLatencySeconds, double memberLatencySeconds,
                                double addedLatencySeconds, uint32_t hasBaseline, double baselineSeconds,
                                n60_clock_offset_judgement *out);
/* Any thread. Clears both windows and starts recording (armed != 0), or stops recording (0). Each side notices at its next
 * block. */
void n60_satellite_stamps_arm(n60_satellite *s, uint32_t armed);
/* Any thread. Copies the windows recorded so far (at most the capacities given) and sets the counts; either array may be
 * null with capacity 0. Returns 1 when both windows have reached N60_CLOCK_OFFSET_MIN_STAMPS. */
uint32_t n60_satellite_stamps_read(const n60_satellite *s, n60_clock_stamp *leader, uint32_t leaderCapacity,
                                   uint32_t *leaderCount, n60_clock_stamp *member, uint32_t memberCapacity,
                                   uint32_t *memberCount);

#ifdef __cplusplus
}
#endif

#endif
