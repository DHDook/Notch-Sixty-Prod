/*
 * libn60core: versioned C interface to the unified N-channel graph (E6 S2, E21).
 *
 * Plain C types only, opaque handles, explicit struct sizes and an ABI version,
 * so the macOS Swift shell, a Linux test host and any future shell call the same
 * entry points. No Apple type appears here or anywhere in the core.
 *
 * Threading: every call except n60_graph_process, n60_graph_prepare and
 * n60_graph_prepared_free (any thread, E23 S6) belongs to the control thread
 * (one control thread at a time). n60_graph_process is the only call made from
 * the realtime thread. It never allocates, locks, throws or logs. Buffers are
 * planar (non-interleaved) 32-bit float, one pointer per channel, processed a
 * whole block at a time.
 *
 * E6 S3 model. The graph handle is a host that owns immutable topology
 * snapshots (one arena allocation each, built off the realtime thread). A new
 * topology is published with n60_graph_publish and adopted by the next process
 * call with a single atomic pointer exchange; the superseded snapshot comes back
 * through a retire queue and is freed by n60_graph_collect on the control thread.
 * Parameters travel through a lock-free mailbox (n60_graph_post_params) and are
 * coalesced, latest wins, at the start of a block. A graph with no stages passes
 * audio through unchanged.
 *
 * Lane stages work in place on the output lanes: lane c carries input channel c
 * (output lanes with no input carry silence), so stage lane indexes are output
 * channel indexes.
 */
#ifndef N60_GRAPH_H
#define N60_GRAPH_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Bumped on any incompatible change to a struct or function below. */
#define N60_GRAPH_ABI_VERSION 76u

typedef struct n60_graph n60_graph; /* opaque */

typedef enum n60_status {
    N60_STATUS_OK = 0,
    N60_STATUS_ABI_MISMATCH = 1, /* desc.abiVersion or desc.structSize is not what this library supports */
    N60_STATUS_BAD_ARGUMENT = 2, /* null pointer, zero or out-of-range size, frames > maxBlockFrames */
    N60_STATUS_OUT_OF_MEMORY = 3,
    N60_STATUS_UNSUPPORTED = 4,  /* valid request this build cannot honour (for example a parameter that needs a topology change) */
    N60_STATUS_QUEUE_FULL = 5    /* mailbox or retire queue full; nothing was applied, retry after the realtime thread ran or after collect */
} n60_status;

/* Limits accepted by n60_graph_build. */
#define N60_GRAPH_MAX_CHANNELS 64u
#define N60_GRAPH_MAX_BLOCK_FRAMES (1u << 20)
#define N60_GRAPH_MIN_SAMPLE_RATE 8000.0
#define N60_GRAPH_MAX_SAMPLE_RATE 768000.0

/* Stage kinds. A graph accepts stages only in non-decreasing order of the position listed
 * here (the kernel's lane order); several stages of one kind may follow each other. The
 * numeric values are identifiers, not the order: the ABI v3 kinds 9..13 slot in between. */
typedef enum n60_stage_kind {
    N60_STAGE_SANITISE = 1,   /* position 1. NaN and Inf become 0; counted. No params. */
    N60_STAGE_METER_IN = 2,   /* position 2. Peak and RMS per lane, audio untouched. paramCount 0 or 2 (ABI v44, E33 S10):
                                  * [0] detect (0/1, live), [1] generation (integer 0..16777216, live). See "Input overs". */
    N60_STAGE_GAIN = 3,       /* position 3. Input gain x headroom. params[0] = linear gain, ramped over 5 ms. ABI v19 (E25 S2): -10000..10000;
                                  * a negative value inverts polarity (a ramp through zero when it flips). */
    N60_STAGE_DENOISER = 11,  /* position 4. Spectral denoiser, linked across its lanes. See "Denoiser" below. */
    N60_STAGE_MS_ENCODE = 4,  /* position 5. Group stage on lanes (laneA, laneB): M = (A+B)/2, S = (A-B)/2. No params. */
    N60_STAGE_PEQ = 5,        /* position 6. Up to 16 sections, double precision. params = 4 per section: type, Hz, dB, Q. */
    N60_STAGE_DYN_EQ = 10,    /* position 7. Dynamic EQ bands. See "Dynamic EQ" below. */
    N60_STAGE_MS_DECODE = 6,  /* position 8. Inverse of the matching encode on the same lanes: A = M+S, B = M-S. */
    N60_STAGE_FIR = 9,        /* position 9. Program FIR. params = taps. See "Program FIR" below. */
    N60_STAGE_COMPRESSOR = 12,/* position 10. See "Compressor" below. */
    N60_STAGE_EXPANDER = 13,  /* position 11. See "Expander" below. */
    N60_STAGE_METER_OUT = 7,  /* position 12. Post-EQ meter, like METER_IN. */
    /* ABI v4 system stages (E6 S5), in processing order. See "System stages" below. */
    N60_STAGE_BASS_MGMT = 17,     /* position 13. Multichannel bass management and crossover. */
    N60_STAGE_ROOM_FIR = 14,      /* position 14. Room-correction convolver (Program FIR rules). */
    N60_STAGE_SPEAKER_IR = 15,    /* position 15. Speaker IR convolver (Program FIR rules). */
    N60_STAGE_AMBIENT = 18,       /* position 16. Ambient compensation: ramped level plus low-shelf, peaking and high-shelf bands. */
    N60_STAGE_CORE_DYNAMICS = 16, /* position 17. Post-EQ core dynamics (Compressor rules). */
    /* 20 (listening symmetry, position 18) was retired in ABI v55 (E23 S9, G104); a description naming it is refused. */
    N60_STAGE_CROSSFEED = 21,     /* position 19. Pair stage: speaker crossfeed. */
    N60_STAGE_CROSSTALK = 22,     /* position 20. Pair stage: crosstalk cancellation. */
    N60_STAGE_OUTPUT_GAIN = 19,   /* position 21. Output gain and balance (GAIN rules, one lane per stage for balance). */
    N60_STAGE_HEADPHONE = 23,     /* position 22. Pair stage: headphone crossfeed and channel correction. */
    N60_STAGE_PAUSE_GATE = 24,    /* position 23. Linked silence gate. */
    N60_STAGE_DELAY = 8,          /* position 24. Integer delay. params[0] = frames (0..capacityFrames); changes crossfade over 5 ms.
                                   * (Position 13 before ABI v4: ICD and master gain now precede protection.) */
    N60_STAGE_ANC_GUARD = 25,     /* position 25. ANC howl guard on the anti-noise lane. */
    N60_STAGE_ANC_INJECT = 26,    /* position 26. ANC injection point; silent unless authorised in the snapshot. */
    N60_STAGE_PROTECTION = 27,    /* position 27. Limiter and true-peak guard; the last audio-modifying stage. */
    N60_STAGE_MUTE = 28,          /* position 28. Ramped mute. */
    N60_STAGE_ANC_CAPTURE = 29,   /* position 29. ANC reference capture point. */
    N60_STAGE_FINAL_SANITISE = 30,/* position 30. Sanitise rules. */
    N60_STAGE_FINAL_METER = 31,   /* position 31. Meter rules; read with n60_graph_read_meter. */
    /* ABI v6 matrix stage (E6 S7). See "Binaural" below. */
    N60_STAGE_BINAURAL = 32,      /* position 17.5: after CORE_DYNAMICS, before CROSSFEED. N source lanes in, two lanes out. */
    /* ABI v11 (E6 S8d group 3). */
    N60_STAGE_FRAC_DELAY = 33,    /* position 24, with DELAY. Fractional delay: Thiran all-pass. See "Fractional delay" below. */
    /* ABI v12 (E6 S8d group 4). */
    N60_STAGE_STEREO_CROSSOVER = 34,/* position 13, with BASS_MGMT. Pair stage: stereo crossover. See "Stereo crossover" below. */
    /* ABI v13 (E6 S8e). */
    N60_STAGE_EXTERNAL = 35,        /* position 12.5: after METER_OUT, before BASS_MGMT. Host-supplied processor. See "External processor" below. */
    /* ABI v14 (E11 S7). */
    N60_STAGE_GENERATOR = 36,       /* position 3.5: after GAIN, before DENOISER. Test-signal source. See "Generator" below. */
    /* ABI v15 (E10 S3). */
    N60_STAGE_ROOM_FIR_TWO_BAND = 37,/* position 14, with ROOM_FIR. Full-rate FIR plus a decimated low band. See "Two-band room FIR" below. */
    /* ABI v17 (E8 S2). */
    N60_STAGE_ROUTE = 38,           /* position 23.5: after PAUSE_GATE, before DELAY. Sparse routing matrix. See "Speaker routing" below. */
    N60_STAGE_XOVER = 39,           /* position 23.6: after ROUTE, before DELAY. Per-way crossover, trim and polarity. See "Speaker routing" below. */
    /* ABI v18 (E8 S7). */
    N60_STAGE_DRIVER_FIR = 40,      /* position 23.7: after XOVER, before DELAY. Per-way FIR (linear-phase crossover). Program FIR rules. */
    N60_STAGE_DRIVER_FIR_TWO_BAND = 41, /* position 23.7. As N60_STAGE_ROOM_FIR_TWO_BAND, at the driver position. */
    /* ABI v21 (E27 S2c). Analyser taps: see "Analyser taps" below. */
    N60_STAGE_ANALYSER_TAP_EQ = 42,  /* position 9.5: after FIR, before the compressor. Audio untouched. */
    N60_STAGE_ANALYSER_TAP_DYN = 43, /* position 11.5: after the expander, before METER_OUT. Audio untouched. */
    /* ABI v22 (E6 S12a). Cleanup: see "Cleanup" below. */
    N60_STAGE_CLEANUP = 44,          /* position 3.7: after GAIN and the generator, before DENOISER. Pair stage. */
    /* ABI v23 (E6 S12b). Image and de-ess: see "Image and de-ess" below. */
    N60_STAGE_IMAGE = 45,            /* position 9.6: after ANALYSER_TAP_EQ, before DEESS and the compressor. Pair stage: stereo mode, then widener. */
    N60_STAGE_DEESS = 46,            /* position 9.8: after IMAGE and LOUDNESS, before the compressor. Pair stage: de-harsh, then de-esser. */
    /* ABI v24 (E6 S12c). Loudness: see "Loudness" below. */
    N60_STAGE_LOUDNESS = 47,         /* position 9.7: after IMAGE, before DEESS. Pair stage: loudness match, contour, dialogue leveler. */
    /* ABI v25 (E6 S12d). Multiband compressor: see "Multiband" below. */
    N60_STAGE_MULTIBAND = 48,        /* position 9.9: after DEESS, before the compressor. Pair stage: three-band compressor. */
    /* ABI v28 (E6 S12g2). Lane delay ahead of bass management: the N-channel path delays a program lane before the
     * crossover, so the bass sum carries the delay. Same parameters, state, crossfade and latency as N60_STAGE_DELAY. */
    N60_STAGE_LANE_DELAY = 49,       /* position 12.6: after EXTERNAL, before BASS_MGMT. Integer delay (DELAY rules). */
    /* 50 and 51 (the whole-chain delta audition capture and subtract, ABI v30) were retired in ABI v55 (E23 S9, G17); a
     * description naming either is refused. */
    /* ABI v33 (E19 S4). MIMO room treatment: see "MIMO treatment" below. */
    N60_STAGE_MIMO = 52,             /* position 13.5: after BASS_MGMT and STEREO_CROSSOVER, before ROOM_FIR. Lane mask of 1..8 source lanes. */
    /* ABI v40 (E19 S10). MIMO treatment on a routed graph: position 23.55, after ROUTE, before XOVER. See "MIMO treatment, routed". */
    N60_STAGE_MIMO_ROUTED = 53,
    /* ABI v49 (E8 S13). Long-term power limit: a slow RMS limiter per lane, the thermal guard of one driver. See "Thermal limit" below. */
    N60_STAGE_THERMAL_LIMIT = 54,    /* position 26.5: after ANC_INJECT, before PROTECTION. laneA or laneMask (each lane keeps its own state). */
    /* ABI v51 (E19 S12c-sub). Probe feed: see "Probe feed" below. No fixed position: it takes the rank of the MIMO stage it precedes. */
    N60_STAGE_PROBE_FEED = 55,
    /* ABI v52 (E17 S4). Output dither: see "Output dither" below. */
    N60_STAGE_DITHER = 56,           /* position 30.5: after FINAL_SANITISE, before FINAL_METER. laneMask only. */
    /* ABI v60 (E14 S2). Stereo upmix: see "Upmix" below. */
    N60_STAGE_UPMIX = 57,            /* position 2.5: after METER_IN, before GAIN and the generator. laneMask only. */
    /* 58 (DYN_RESTORE, the dynamics restore's gain engine, ABI v62 to v64) was retired in ABI v65 (E38 S20); a description
     * naming it is refused. */
    /* ABI v64 (E38 S18). The HPR engine of the dynamics restore: see "Dynamics restore, HPR engine" below. */
    N60_STAGE_DYN_RESTORE_HPR = 59,  /* position 11.2: after the EXPANDER, before ANALYSER_TAP_DYN and METER_OUT. laneMask only. */
    /* ABI v73 (E38 S54). Source-lane delays of a routed graph: a ROUTE stage sums its source lanes into the output lanes and
     * clears them, so a program or sub lane's delay has to run ahead of it. Same parameters, state, crossfade and latency as
     * N60_STAGE_DELAY and N60_STAGE_FRAC_DELAY. An output lane carries the worst latency of the source lanes ROUTE sums into it
     * (n60_graph_describe_latency). */
    N60_STAGE_SOURCE_DELAY = 60,      /* position 23.4: after PAUSE_GATE, before ROUTE. Integer delay (DELAY rules). */
    N60_STAGE_SOURCE_FRAC_DELAY = 61  /* position 23.4, with SOURCE_DELAY. Fractional delay (FRAC_DELAY rules). */
} n60_stage_kind;

/* Dynamics restore (E38; docs/epics/E38.md design notes I7 and I7b). Since ABI v65 one engine, the HPR engine below; the
 * gain engine (kind 58) is retired. N60_RESTORE_BANDS is the band count of n60_restore_readback. */
#define N60_RESTORE_BANDS 3u

/* Dynamics restore, HPR engine (ABI v64, E38 S18; docs/epics/E38.md design note I7b). N60_STAGE_DYN_RESTORE_HPR restores what
 * limiting took out of a master by separating it first: a cascade of two median-filter separations (core/src/restore_hpr;
 * Fitzgerald, DAFx 2010; Driedger, Mueller and Disch, ISMIR 2014) splits each lane into harmonic h, percussive p and
 * residual r, and the output is
 *     y = x_d + (g_C - 1) h_d + ISTFT_B( M_P (g_P(k) - 1) R ),
 * x_d the input delayed by the latency, g_C the Contrast gain and g_P(k) the Attacks gain of bin k. With Attacks 0 and
 * Contrast 0 the output is x_d bit for bit (a pure delay). Music only: the Attacks gain depends on the settings and never on the
 * signal, and Contrast on the 400 ms momentary loudness of h against its gated integrated loudness. Lanes: laneMask only
 * (laneA = laneB = 0, capacityFrames 0), 1..64 lanes with lanes x rate <= N60_RESTORE_HPR_MAX_LANE_RATE (8 lanes at 384 kHz,
 * 64 lanes at 48 kHz; BAD_ARGUMENT above). paramCount N60_RESTORE_HPR_PARAM_COUNT (11):
 *  [0] attacks -1..1 (above 0 Punch lifts the percussive part, below 0 Soften turns it down, by attacks x w(k) x Range dB),
 *  [1] contrast 0..1, [2] range dB 3..12 (the largest change of either control), [3] reference window s 5..30, [4] link % 0..100
 *  (the separator's linked masks), [5]..[7] band amounts % 0..150 (low, mid, high; w(k) is their log-frequency interpolation
 *  with one-octave raised-cosine transitions at the corners), [8], [9] corners Hz (40..7000, ascending by half an octave,
 *  below 0.45 x rate), [10] excluded lane + 1 (0 none; topology: the lane, usually the LFE, is not separated: it is delayed by the
 *  latency and multiplied by the mains' Contrast gain, with no Attacks gain). Live: [0]..[9]; [10] is UNSUPPORTED live.
 * Contrast: L_h is the K-weighted (ITU-R BS.1770-4) 400 ms momentary loudness of h over the mains lanes, updated every 100 ms;
 *  L_ref the gated integrated loudness over the last [3] s (-70 LUFS absolute gate, -10 LU relative gate). With x = L_h - L_ref
 *  (LU) the target is R(x) = contrast k x (1 - exp(-x^2 / (2 s^2))) for x > 0 (a smooth S: flat at 0, no knee) and
 *  g_C dB = Range tanh(R / Range); it eases to 0 while L_ref is below -70 LUFS, and is smoothed in dB (200 ms rise, 400 ms
 *  fall). Safety ceiling: y' = r + c d with r = x_d, d = y - x_d, c in [0, 1] one value for the group, T = max(-1 dBFS, |r|),
 *  5 ms look-ahead and 50 ms release, so no sample exceeds max(-1 dBFS, |x_d|).
 * Latency: N60_STAGE latency = separator latency (N1 + N1/4 + N2 + 2 N2/4: 5504 at 48 kHz) + the ceiling's look-ahead (5 ms),
 *  119.7 ms at 48 kHz; reported by n60_stage_latency. Realtime: no allocation (the separator, the rings and the ceiling queue are in
 *  the snapshot arena, sized at build), no locks; the work is spread over the hops (stage A one hop apart per stage-B hop), the
 *  output does not depend on the block size. A same-rate rebuild with the same id, mask and excluded lane carries the running
 *  state (a bounded copy of the arena, charged to the callback budget). Sample rate: 8 kHz to 768 kHz (tested 44.1 to 384 kHz).
 *  Reset: a new snapshot starts from silence. Read with n60_graph_read_restore (the readback's appended fields). */
#define N60_RESTORE_HPR_PARAM_COUNT 11u
#define N60_RESTORE_HPR_MAX_LANE_RATE 3072000.0 /* lanes x sample rate: 8 x 384 kHz */

typedef struct n60_restore_hpr_settings {
    uint32_t structSize;
    float attacks;                /* -1..1: Soften below 0, Punch above */
    float contrast;               /* 0..1 */
    float rangeDb;                /* 3..12 */
    float referenceWindowS;       /* 5..30 */
    float linkPercent;            /* 0..100 */
    float bandAmountPercent[3];   /* 0..150, low first */
    float cornerHz[2];            /* 40..7000, ascending */
    uint32_t excludedLanePlusOne; /* 0 none, else 1 + the output lane that is not separated */
} n60_restore_hpr_settings;

/* Pure. The defaults: attacks 0.25, contrast 0.25, range 6 dB, reference window 10 s, link 100%, band amounts 100%,
 * corners 120 Hz and 3.5 kHz, no excluded lane. */
void n60_restore_hpr_default_settings(n60_restore_hpr_settings *out);
/* Pure. Writes the N60_RESTORE_HPR_PARAM_COUNT-value parameter block of `settings` for a graph at `sampleRate`. OK; BAD_ARGUMENT for a
 * null pointer, a value out of range, corners out of order or a small capacity; ABI_MISMATCH for a small structSize. */
n60_status n60_restore_hpr_build_params(const n60_restore_hpr_settings *settings, double sampleRate, float *params, uint32_t capacity,
                                        uint32_t *outCount);
/* Pure. The HPR stage's latency in frames at `sampleRate` (what n60_stage_latency reports for it; 0 outside 8 to 768 kHz), so the
 * host can charge it against the crossover's latency budget before it publishes. */
uint32_t n60_restore_hpr_latency_frames(double sampleRate);
/* Pure. The lowest frequency (Hz) at which the low band's Attacks amount can be resolved at `sampleRate`: the larger of `cornerHz` and
 * 4/3 of a stage-B bin (250 Hz at 48 kHz; docs/epics/E38.md Q30, G66). The page shows it beside the low crossover. */
double n60_restore_hpr_effective_low_corner_hz(double sampleRate, double cornerHz);
/* Pure. 1 when `lanes` (1..64) at `sampleRate` is within N60_RESTORE_HPR_MAX_LANE_RATE, else 0 (n60_graph_build refuses it). */
uint32_t n60_restore_hpr_lanes_fit(uint32_t lanes, double sampleRate);
/* Pure (ABI v65, E38 S20, G80). 1 when the effective low corner at `sampleRate` is more than half a hertz above `cornerHz`
 * (n60_restore_hpr_effective_low_corner_hz), so the page says the low band acts below the effective corner; else 0. */
uint32_t n60_restore_hpr_low_corner_raised(double sampleRate, double cornerHz);
/* Pure (ABI v65, E38 S20, G80; Q31). The whole frames a crossover phase mode may add: floor(budgetSeconds x sampleRate) less
 * `sharedFrames` (the HPR stage's latency when it shares the Music-only budget, 0 otherwise), never below 0. 0 for a
 * non-finite or non-positive rate or budget. */
uint32_t n60_restore_hpr_crossover_budget_frames(double budgetSeconds, double sampleRate, uint32_t sharedFrames);

/* Upmix (ABI v60, E14 S2; docs/epics/E14.md). N60_STAGE_UPMIX turns the stereo programme on the front pair into the lanes
 * of a wider layout with the correlation-mask engine of n60/upmix.h: a centre from the front image, ambience to the
 * surrounds, wides and heights through seeded decorrelators; the LFE lane is never written. Lanes: laneMask only (laneA =
 * laneB = 0, capacityFrames 0), the layout's lanes. paramCount 2 + popcount(laneMask):
 *   [0] strength 0..1 (live; the engine ramps it with a 50 ms time constant, taking effect at the next hop),
 *   [1] decorrelator seed, an integer 0..16777215 (same seed, same output),
 *   [2 + k] the n60_channel_role of the k-th mask lane (ascending lane order), an integer 0..32; exactly one FRONT_LEFT and
 *   one FRONT_RIGHT, no role twice (UNUSED excepted). Lanes with UNUSED, LFE or a custom role output silence while upmixing.
 * Latency: n60_upmix_latency_frames(rate) on every mask lane (one STFT frame: 1024 at 44.1 / 48 kHz to 8192 at 352.8 /
 * 384 kHz, about 21 to 23 ms), whatever the state, and reported through n60_graph_latency_frames.
 * Multichannel pass-through: a sample above -90 dBFS (|x| > 10^(-90/20)) on any mask lane other than the front pair starts
 * a crossfade, one latency long, to the input of every mask lane delayed by the latency. Detection is per sample, so the
 * fade starts at that input sample whatever the callback size and is complete when the sample leaves the delay ring: from
 * then on the output is the delayed input bit for bit, and no multichannel content is blended with the upmix (E14 G9).
 * After 2 s with no such sample, a crossfade of the same length returns to the upmix. The front pair fades linearly (its
 * upmix is its own input); the other lanes take a constant-power curve (cos / sin of pi/2 times the fade position), since
 * the upmix and the real content there are uncorrelated. The engine keeps running while passing through, so the return
 * is seamless. Read the state with n60_graph_read_upmix.
 * Realtime: no allocation (the engine, its plans, rings and decorrelators, the delay rings and the scratch are stage
 * state in the snapshot arena), no locks; the frame's work runs in the callback that completes each hop. Not sheddable; never
 * carried across a rebuild: a new or changed stage warms silently for one frame first. Any rate from 8 to 768 kHz. */
#define N60_UPMIX_PASS_THRESHOLD 3.16227766e-5f /* -90 dBFS */
#define N60_UPMIX_RETURN_SECONDS 2.0

#define N60_UPMIX_STATE_UPMIXING 0u     /* the upmix is heard */
#define N60_UPMIX_STATE_TO_PASS 1u      /* crossfading to pass-through */
#define N60_UPMIX_STATE_PASSING 2u      /* every mask lane is its input delayed by the latency */
#define N60_UPMIX_STATE_TO_UPMIX 3u     /* crossfading back to the upmix */

typedef struct n60_upmix_readback {
    uint32_t structSize;        /* sizeof(n60_upmix_readback) */
    uint32_t state;             /* N60_UPMIX_STATE_* */
    float strength;             /* strength the engine used in its last frame (ramp and warm-up included), 0..1 */
    float passMix;              /* 0 = upmix, 1 = pass-through */
    uint32_t latencyFrames;     /* the stage's latency */
    uint32_t laneCount;         /* mask lanes */
    uint64_t passEngagements;   /* times pass-through was engaged since the stage was built (a republish starts a new count, warm included) */
} n60_upmix_readback;

/* Thermal limit (ABI v49, E8 S13). A slow RMS limiter for one lane: the guard against a driver's voice coil heating up
 * over seconds, as opposed to PROTECTION's peak limiter. params: [0] level dBFS (-60..0, live): the RMS the lane may
 * sustain, [1] time constant ms (100..30000, live): the one-pole mean-square window. paramCount 2. Feed-forward: the gain is
 * min(1, level / rms) with rms read from the lane's own input mean square, so below the level the stage is exactly
 * transparent (gain 1.0) and a sustained tone or noise above it settles at the level. The window is the thermal mass, so a
 * burst shorter than the time constant passes. State (the mean square and the smoothed level as doubles, plus two readout words, 24 bytes per lane) starts at the level squared, so a new
 * snapshot never opens a window of unlimited level. ABI v50 (E8 S16 G16): a rebuild at the same sample rate carries a lane's state (same stage id and lane count), so an unrelated edit never gives a hot driver a fresh thermal window, and n60_graph_read_dynamics reads the stage (kind THERMAL_LIMIT; grNowDb and grMaxDb are the gain reduction in dB, the other fields 0). No latency, no
 * allocation; any sample rate; lanes 0..7 (a lane mask names up to 8); each lane of a mask has its own state. A non-finite input sample counts as the level and is passed unchanged. The mean square ripples at twice the signal frequency, so a very low tone (20 Hz) with the shortest time constant gets a gain ripple of a few tenths of a dB; use seconds for a woofer. A lane with no stage is unlimited. */

/* ABI v55 (E23 S9): stage kinds 20 (SYMMETRY) and 50, 51 (DELTA_CAPTURE, DELTA_SUBTRACT) are retired; n60_graph_prepare,
 * n60_graph_build and n60_graph_validate refuse them with BAD_ARGUMENT. No other stage or struct changes. */

/* ABI v65 (E38 S20, Q33): stage kind 58 (DYN_RESTORE, the dynamics restore's gain engine) is retired and refused like the kinds
 * above, with n60_restore_settings, n60_restore_default_settings and n60_restore_build_params; N60_STAGE_DYN_RESTORE_HPR is the
 * dynamics restore. No other stage or struct changes. */

/* Image and de-ess (ABI v23, E6 S12b). The stereo kernel's stereo mode, widener, de-harsh and de-esser, same arithmetic.
 * Both are pair stages (laneA, laneB distinct, laneMask 0, capacityFrames 0); an off part is parked and costs nothing.
 * IMAGE paramCount 8: [0] mode (0 stereo, 1 wide mono, 2 true mono), [1] widener on (0/1), [2] mono low band (0/1),
 * [3] low/mid Hz (80..500), [4] mid/high Hz (1500..8000), [5] low width (0..1), [6] mid width (1..2), [7] high width (1..2).
 * Frequencies must also be below 0.45 x the sample rate. Mode and width changes glide over 5 ms.
 * DEESS paramCount 12: [0] de-harsh on (0/1), [1] Hz (1500..10000), [2] amount dB (-6..0), [3] de-esser on (0/1),
 * [4] Hz (2000..10000), [5] threshold dB (-60..0), [6] ratio (1..20), [7] range dB (-24..0), [8] detection Q (0.5..8),
 * [9] attack ms (0.1..100), [10] release ms (10..1000), [11] dynamic-EQ mode (0/1; 0 = wideband).
 * The de-esser gain reduction is read with n60_graph_read_dynamics on DEESS (either lane of the pair; grMaxDb reset by the read).
 * Parameter edits through n60_graph_post_params are live; the filters are redesigned at the next block start.
 * Built from a fresh snapshot a stage starts parked and neutral, so state is not carried across a rebuild. */

/* Analyser taps (ABI v21, E27 S2c). Two read-only capture points for the Equalizer page's spectrum overlay: the program
 * after the EQ (PEQ, dynamic EQ, FIR) and after the user dynamics (compressor, expander). Neither includes room
 * correction, speaker IR, ambient, gains or crossovers. Same shape as ANC_CAPTURE: laneMask selects the lanes,
 * capacityFrames (1..N60_GRAPH_MAX_DELAY_FRAMES) is the per-lane ring, paramCount 1. params[0] is the demand: 0 records
 * nothing (the stage is then a branch and a return), 1 copies each block into the ring. Unlike ANC_CAPTURE, params[0]
 * is a live parameter, so the control thread switches the demand with n60_graph_post_params and no rebuild. The audio is
 * never modified and the stage adds no latency. The ring is read with n60_graph_read_capture: it writes only while the
 * demand is 1, so a reader that turns the demand on records `written` first and uses only samples from that index on. A
 * new snapshot starts with an empty ring (written 0). Allocation: the rings are part of the snapshot, built off the audio
 * thread. Synchronisation: the ANC_CAPTURE seqlock (single writer on the audio thread, no lock). */

/* Cleanup (ABI v22, E6 S12a). The stereo kernel's pre-EQ block as one pair stage: DC offset filter, infrasonic high-pass
 * cascade, mains hum detector tap and mains notch bank, in that order, with the kernel's arithmetic. Lanes: a pair
 * (laneA, laneB, laneMask 0), or from ABI v29 one lane (laneA == laneB), which an N-channel layout uses for its centre. paramCount 26, every parameter live (posted with n60_graph_post_params, applied at block
 * start; a changed filter redesigns its coefficients on the realtime thread: at most 8 biquads, 16 notches, 25 oscillator
 * steps, no allocation):
 *  [0] DC offset filter on (0/1; 0.5 Hz corner)  [1] infrasonic high-pass on (0/1)  [2] infrasonic cutoff Hz (10..30,
 *  below 0.45 fs)  [3] slope: 0 = 24, 1 = 48, 2 = 96 dB/octave (2, 4, 8 Butterworth biquads)  [4] mains notch on (0/1)
 *  [5] mains fundamental Hz (40..70)  [6] harmonic count (integer 1..16)  [7] notch Q (5..60)  [8] hum detector on (0/1)
 *  [9] detector search centre Hz (47..63; searches +-3 Hz in 0.25 Hz bins)  [10..25] notch depth dB per harmonic (-40..0;
 *  entries past the count are ignored but must be in range; a harmonic at or above 0.45 fs, or a depth of 0, is skipped).
 * Each part's on/off change is a 5 ms one-pole mix; a part that is off and settled is parked (zero state, no cost). A
 * notch retune (fundamental, Q, count or a depth) crossfades the old and the new bank over max(32, decimation x 10)
 * frames. The detector is read with n60_graph_read_mains. The stage has no latency. Running state is not carried across
 * a rebuild. Stereo only. */

/* Multiband (ABI v25, E6 S12d). The stereo kernel's three-band compressor, same arithmetic. Pair stage (laneA, laneB
 * distinct, laneMask 0, capacityFrames 0); off is parked and costs nothing. 29 parameters, in order:
 *   0 on (0/1), 1 low/mid Hz (40..250), 2 mid/high Hz (1000..8000), 3 low slope (0 LR4, 1 LR8), 4 high slope (0/1),
 *   then six groups of three (low, mid, high): 5 threshold dB (-60..0), 8 ratio (1..20), 11 attack ms (1..200),
 *   14 release ms (10..1000), 17 knee dB (0..20), 20 sidechain HPF Hz (0..300, 0 off), 23 make-up dB (-12..12),
 *   26 auto release (0/1; program-dependent release, 0 = kernel parity).
 * Every parameter is live except the two slopes (topology; changing them needs a rebuild: UNSUPPORTED).
 * ABI v37 (E28 S7c): paramCount 43 adds, per band (low, mid, high): 29 bypass (0/1; the band's target gain is 0 dB, so it
 *  passes at unity once the smoother settles), 32 solo (0/1; a band with solo off has its output gain ramped to 0 over
 *  5 ms while any band is soloed, soloed bands sum), 35 listen (0 off, 1 sidechain, 2 delta; the stage outputs, on both
 *  lanes, the delayed band after its sidechain filter, or the delayed band times (1 - gain without make-up); 5 ms
 *  crossfade; Swift allows one listener in the whole graph), 38 detector (0 peak, 1 RMS), then 41 RMS window ms (5..200)
 *  and 42 lookahead frames (0..8192, topology: UNSUPPORTED live). One lookahead serves the stage: the detectors read the
 *  undelayed bands and the audio path the delayed ones, so the bands stay aligned; the frames are the stage latency.
 *  Memory: 6 rings of the lookahead length (4 bytes each) in the stage-shared block. paramCount 29 is bit-identical to
 *  v25; a 43-value block with defaults (all 0, window 50 ms) is bit-identical too. Lookahead is in frames (Swift converts
 *  from ms, up to 16384), both lanes, and reset (enabling from parked) clears the rings. Running state is carried across a
 *  rebuild (E6 S12h), the rings only when the lookahead is unchanged; a stage with a lookahead never parks.
 * E28 G42 (no ABI number): paramCount 44 adds 43 band split (0/1, topology: UNSUPPORTED live). 0 is the residual mid band
 *  (dry - low - high), bit-identical to the 43-value block. 1 is a band-pass tree: low = LP1(LP2 x), mid = HP1(LP2 x),
 *  high = AP1(HP2 x) with AP1 the low crossover's all-pass, so the bands sum flat (AP1.AP2) and each holds only its own
 *  range. No added latency (IIR); with no lookahead the stage fades against the dry signal over 5 ms on enable and disable.
 * ABI v42 (E33 S5b): paramCount 73 adds 2 to 5 bands. Legacy indices 0..43 are unchanged (bands 0..2 of the twelve kinds at
 *  5 + 3 x kind + band). New: 44 band count (2..5), 45 and 46 corners 2 and 3 in Hz, 47 and 48 their slopes (0/1), then
 *  bands 3 and 4 at 49 + 2 x kind + (band - 3) for the same twelve kinds (thr, ratio, atk, rel, knee, sc, mk, auto, byp,
 *  solo, listen, det). Corners must rise in order (checked at build; a live edit is range-checked only). With N bands the
 *  corners are 0..N-2; the corner pair at 1 and 2 serve bands 0..2 as before, so a count of 3 is the 44-value block.
 *  The band-pass tree extends to N: band c+1 = AP_0..AP_(c-1)(HP_c(y_(c+1))), y_c = LP_c(y_(c+1)), y_(N-1) = x, so the
 *  bands sum flat (the product of the corner all-passes). A count of 3 with split 0 keeps the residual mid. The count,
 *  slopes and lookahead are topology (UNSUPPORTED live); a count change is a rebuild with nothing carried (a new snapshot starts parked; enabling from parked clears every band slot). Limits are the
 *  wideband compressor's (threshold -96..0, ratio 1..100, attack 0.05..1000 ms, release 1..5000, knee 0..24, sidechain HPF
 *  0..300, make-up -24..24, corners 40..16000 and below 0.45 fs). Blocks of 29, 43 and 44 values stay bit-identical.
 * Latency 0 unless the lookahead is set. Telemetry: n60_graph_read_multiband (grMaxDb[5], grNowDb[5], bandCount). */

/* Loudness (ABI v24, E6 S12c). The stereo kernel's loudness match, loudness contour (simple and per-band) and dialogue
 * leveler, same arithmetic and order. One pair stage (laneA, laneB distinct, laneMask 0, capacityFrames 0); an off part is
 * parked. paramCount 32, all live:
 *  match: [0] on (0/1)  [1] dialogue gate (0/1)  [2] target LUFS (-24..-10)  [3] max correction dB (3..20)
 *   [4] attack s (0.3..5)  [5] release s (1..10)
 *  contour: [6] on (0/1)  [7] strength (0..1)  [8] per-band (0/1)  [9] level source (0 system volume, 1 integrated LUFS, 2 calibrated: v67)
 *   [10] reference phons (60..95)  [11] max boost dB (6..20)  [12] max cut dB (0..6)  [13] master gain, linear 0..1
 *   (the system volume; the simple contour fades in as it falls from -6 to -30 dB)
 *  leveler: [14] on (0/1)  [15] voice gate (0/1)  [16] band low Hz (100..8000)  [17] band high Hz (above low, below 0.45 fs)
 *   [18] target gap dB (3..20)  [19] boost ratio (1..6)  [20] max boost dB (0..15)  [21] detector ms (50..500)
 *   [22] attack ms (10..1000)  [23] release ms (50..3000)  [24] programme gate dBFS (-70..-30)  [25] modulation low Hz
 *   (0.5..10)  [26] modulation high Hz (3..14, above low, below 0.45 fs)  [27] envelope ms (5..30)  [28] measurement ms
 *   (300..1500)  [29] confidence floor (0..1)  [30] confidence ceiling (above floor, <= 1)  [31] minimum confidence (0..1).
 * Telemetry is read with n60_graph_read_loudness. The stage has no latency. Running state is not carried across a
 * rebuild. Stereo only.
 * ABI v45 (E33 S13): paramCount 33 adds [32] centre lane + 1 (0 none; an integer; topology; a lane that is neither laneA nor
 * laneB). With a centre lane the leveler detects on the centre and lifts the centre only while the centre carries signal
 * (its smoothed power reaches the programme gate [24]; it lets go 6 dB below the gate), and behaves as the pair leveler
 * otherwise. The two paths crossfade over 50 ms, so the switch never clicks. Match and contour stay on the pair. n60_loudness_readback.reserved is 1 while the leveler follows the centre. 0 and the
 * 32-value block are bit-identical to ABI v44.
 * ABI v67 (E30 S4): paramCount 34 adds [33] seat level (0..140 dB SPL, live): the level at the listening seat of a -20 LUFS
 * programme with the master gain [13] at 1, from a calibration (measure.h "Seat level"). Level source 2 uses it: the
 * per-band contour estimates [33] + [13] in dB, where source 0 assumes [10] + [13] in dB + 6, so [33] = [10] + 6 gives the
 * same shelves. Source 2 needs the 34-value block (BAD_ARGUMENT otherwise), runs no loudness measurement, and like the
 * others moves the shelves on the 50 ms gain pole, so a change of source or of [33] never clicks. The simple contour
 * ignores [9] and [33]. The 32- and 33-value blocks are bit-identical to ABI v66. */

/* Generator (ABI v14). A source that replaces program audio on its lanes, ahead of every correction stage and
 * therefore ahead of PROTECTION, so it reaches the speakers through the same path as music. Lanes: laneMask,
 * or laneA (one lane or N60_LANE_ALL). Each selected lane has its own uncorrelated stream. paramCount 11:
 *  [0] type: N60_GENERATOR_*  [1] level dBFS RMS (live, -120..0)  [2] ceiling dBFS RMS (-60..-6; the level is
 *  clamped to it)  [3] sine Hz (1..0.45 fs)  [4] low edge Hz, [5] high edge Hz (band-limited pink: 10..0.45 fs,
 *  high >= 1.05 low; each edge is the -3 dB point of a 4th-order slope)  [6] period in frames (periodic pink:
 *  power of two, 256..1048576)  [7] seed (integer 0..16777216)  [8] mute other lanes while playing (0/1)
 *  [9] active (live, 0/1)  [10] auto-stop seconds (0.001..600).
 * Starting, stopping and level changes ramp over 100 ms (program audio crossfades to the source). A rising edge of
 * [9] from silence restarts the stream from its seed. After the auto-stop time the source fades out and stays
 * silent until [9] goes 0 then 1. Output is clamped to +-1. Sine level is RMS (peak = RMS x sqrt 2). */
#define N60_GENERATOR_WHITE 0u
#define N60_GENERATOR_PINK 1u
#define N60_GENERATOR_BAND_PINK 2u
#define N60_GENERATOR_SINE 3u
#define N60_GENERATOR_PERIODIC_PINK 4u
/* ABI v16 (E10 S8): N60_GENERATOR_SWEEP plays one synchronised exponential sine sweep (Novak, Lotton and Simon 2015,
 * identical sample for sample to n60_measure_ess_generate with synchronised = 1, level 0 dBFS peak and a 50 ms half-Hann
 * fade) from [4] start Hz to [5] end Hz over [6] frames (0.5 s to 60 s and at most 16777216 frames; the synchronised sweep rounds the duration, so
 * the played length is n60_measure_ess_describe's frame_count), then silence until the auto-stop or [9] going 0. The
 * level is RMS-referenced as for the sine (peak = RMS x sqrt 2), so the sweep peak is 3 dB above the stated level.
 * Every selected lane plays the same sweep. A rising edge of [9] from silence restarts it from its first sample. */
#define N60_GENERATOR_SWEEP 5u
/* ABI v48 (E19 S12c): a sweep generator may have paramCount 13, adding two live words: [11] solo (integer 0..mask lane
 * count; 0 = every mask lane, k = only the k-th mask lane in ascending order plays, the others play silence) and [12]
 * cue (integer 0..16777216). With 13 values a rising edge of [9] replaces program audio on the mask lanes (the mix ramps
 * to 1 as before) but plays exact silence; every change of [12] starts the sweep from its first sample on the current solo
 * selection and restarts the auto-stop timer. A cue written while a selected lane is still playing a sweep is held to
 * its end, so a sweep is never cut; it starts at the first sample of a block. A rebuilt stage never replays the cue
 * it was built with. Only the sweep type takes 13 values. The 11-value block is bit-identical to ABI v47. */
/* ABI v56 (E38 S1): two table types that keep every bit of their power inside a band, for measuring at high rates.
 * N60_GENERATOR_PERIODIC_BAND_PINK is the periodic pink of type 4 (period [6], power of two 256..1048576) with the band
 * edges of type 2 ([4] low, [5] high: 10..0.45 fs, high >= 1.05 low, each the -3 dB point of a 4th-order zero-phase
 * slope on the bin magnitudes). N60_GENERATOR_BAND_WHITE is a flat spectrum with the same low edge and an 8th-order
 * high edge (-3 dB at [5], about 48 dB down one octave above it; E38 G2), played from a seeded
 * table of the pink types' length (at least 2 s), so it repeats and is bit-identical for a seed. Types 0 to 5 are
 * unchanged. The moving-microphone average (n60_measure_movavg_*, n60/measure.h) divides by the exact bin magnitudes
 * of the type 6 table. */
#define N60_GENERATOR_PERIODIC_BAND_PINK 6u
#define N60_GENERATOR_BAND_WHITE 7u

/* Output dither (ABI v52, E17 S4). N60_STAGE_DITHER sits at position 30.5, after FINAL_SANITISE and before FINAL_METER,
 * so the meter reads what the device receives. Lanes: laneMask only (laneA = laneB = 0, capacityFrames 0); a lane outside
 * the mask is untouched. paramCount 1: [0] bits, an integer 8..24, the word length of the device's integer stream. For each
 * mask lane y = x + (u1 - u2) q with q = 2^-(bits-1) and u1, u2 independent uniform [0, 1) (TPDF, +-1 LSB); y is rounded to
 * the q grid and clamped to [-1, 1 - q], so a HAL float-to-integer conversion is exact whether it rounds or truncates. An
 * all-zero block on a lane outputs zero. One seeded xoshiro128+ per lane (seed from stageId and lane), so output is
 * deterministic for a given build and input; a rebuild reseeds, restarting the same sequence. Up to 64 lanes. Not live-settable.
 * Latency 0, no allocation, no locks. Works at every rate. */

/* Probe feed (ABI v51, E19 S12c-sub). N60_STAGE_PROBE_FEED injects the cued sweep of ABI v48 at the input of the MIMO
 * treatment stage, after bass management and routing, so the probe measures the stage-input-to-seat plant the design
 * models. It runs the sweep generator implementation, with no fixed rank: it must be the stage directly before an
 * N60_STAGE_MIMO or N60_STAGE_MIMO_ROUTED stage whose laneMask is identical (laneA = laneB = 0, capacityFrames 0), and it takes
 * that stage's rank. Any other placement, and a second feed in one graph, is N60_STATUS_BAD_ARGUMENT. Latency 0.
 * paramCount = 13 + W, W = popcount(laneMask). [0..12] are the 13-value sweep block of ABI v48 with the same meaning and
 * limits; [0] must be N60_GENERATOR_SWEEP and [8] mute others must be 1, so every lane outside the mask is silent while the
 * feed is active. [1] level, [9] active, [11] solo and [12] cue are live. [13 + i] is the group (integer 0..8, topology) of
 * mask lane i in ascending lane order; group 0 is a lane that stays silent while active. The groups in use are exactly
 * 1..G. Solo k (1..G) plays the sweep on every lane of group k and exact silence on every other mask lane; solo 0 plays on
 * every grouped lane. Cue, hold to end, auto-stop and "a rebuild never replays its cue" are the v48 rules.
 * Unrouted (next stage N60_STAGE_MIMO): group of mask lane i is i + 1 (G = S, source k is group k). Routed (next stage
 * N60_STAGE_MIMO_ROUTED): the lanes of group s + 1 are exactly the injection lanes inj0..inj3 of source s (mask positions);
 * every other lane (tweeters, out-of-band ways) is group 0. The core checks both against the next stage's parameters.
 * Realtime: as the generator (no allocation, state in the snapshot arena, any rate 44.1 to 384 kHz). */

/* Speaker routing (ABI v17, E8 S2). Two stages turn a program (or bass-managed) lane set into per-driver output
 * lanes. A graph with routing has outputChannels = program lanes + sub lanes + way lanes (at most
 * N60_GRAPH_MAX_CHANNELS). The prediction of every filter below is the offline library n60/xover.h: the stage
 * realises the same prototype with the same function, so predicted and rendered coefficients are bit-identical.
 *
 * ROUTE (position 23.5). laneMask = the destination lanes (at least one). paramCount = 16 x D, D = popcount of the
 * mask; destination k (ascending lane order) owns params [16k .. 16k+15] = 8 entries of (source lane, gain):
 *  [16k + 2e] source lane: an integer 0..outputChannels-1, or -1 for an unused entry (topology)
 *  [16k + 2e + 1] linear gain, -100..100 (live; an unused entry must hold 0 and cannot be edited live).
 * Destination lane = sum over its used entries, in entry order, of gain x source lane, computed from the lane
 * contents on entry to the stage (so swaps and splits are exact; a destination may also be a source). A source
 * lane that is not a destination is cleared after the sum; lanes that are neither are untouched. A gain edit ramps
 * linearly over the 5 ms ramp window. The entry set, the destination set and each source lane are topology
 * (UNSUPPORTED live; publish a new snapshot, which fades). Latency 0 of its own: since ABI v73 n60_graph_describe_latency
 * reports each destination lane at the worst latency of its sources, and a source-only lane at 0.
 *
 * XOVER (position 23.6). Lanes: laneMask, or laneA (one lane or N60_LANE_ALL); every selected lane runs the same
 * parameters with its own filter state. Chain per lane: high-pass, low-pass, Linkwitz transform, EQ sections,
 * then trim and polarity. paramCount = 14 + 4 n:
 *  [0] high-pass family: N60_GRAPH_FILTER_BUTTERWORTH, _BESSEL, _LINKWITZ_RILEY (0..2) or N60_GRAPH_FILTER_OFF (3)  (topology)
 *  [1] high-pass order (Butterworth and Bessel 1..8; Linkwitz-Riley 2, 4, 6, 8; 0 when off) (topology)
 *  [2] high-pass corner Hz (live, 1..0.49 fs; ignored when off)
 *  [3] low-pass family, [4] low-pass order, [5] low-pass corner Hz (live), as above
 *  [6] trim dB (live, -60..24)  [7] polarity (live; 0 normal, 1 inverted; a flip passes through zero)
 *  [8] Linkwitz transform enable (0/1; topology)
 *  [9] f0 Hz, [10] Q0, [11] fp Hz, [12] Qp (live when enabled: Hz in 1..0.49 fs, Q in 0.1..20; otherwise ignored)
 *  [13] EQ section count n (0..N60_PEQ_MAX_SECTIONS, topology), then 4 per section (type, Hz, dB, Q) with the PEQ
 *  meaning and ranges; Hz, dB and Q are live, the type is not.
 * A live Hz, Q or dB edit starts a coefficient crossfade over the ramp window (the incoming cascade continues from
 * the live one's state, as in PEQ); an edit that arrives during a crossfade is applied when it ends. The Linkwitz
 * transform is heard late instead (E33 G126, as a prepared PEQ pair): its new biquad starts from zero state, runs unheard
 * for six time constants of its slowest pole (at most 1 s), then crossfades over the ramp window. Linkwitz edits posted
 * meanwhile wait and the newest values are applied next; corner, EQ, trim and polarity edits do not wait for it. Trim and
 * polarity ramp linearly. A family, order, enable or count change is a rebuild (the snapshot fade). The corner
 * edit runs n60_xover_realise (tan and divides, no loops of unbounded length) on the realtime thread; the Bessel
 * root solve is done once, at build. Latency 0.
 *
 *
 * DRIVER_FIR and DRIVER_FIR_TWO_BAND (ABI v18, E8 S7; position 23.7: after XOVER, before DELAY). Exactly FIR and
 * ROOM_FIR_TWO_BAND (parameters, lane rules, declared group delay in capacityFrames, latency, state carry-over and
 * the realtime documentation of those stages), run at the driver position so a way's linear-phase crossover or
 * driver linearisation follows the ROUTE sum and the way's XOVER (IIR EQ, trim, polarity) and precedes the way's delay
 * and protection. One stage per way lane: the taps differ per way. n60_xover_fir_synthesize (n60/xover.h) designs the
 * taps and reports the stage parameters. Latency: 256 + capacityFrames (single band) or the two-band figure.
 *
 * Realtime documentation (docs/REALTIME_RULES.md) for runRoute and runXover:
 *  - allocation: none. All state, scratch included, lives in the snapshot arena built on the control thread.
 *  - synchronisation: none. The realtime thread owns the state once the snapshot is published; live parameters are
 *    plain floats the mailbox wrote at block start.
 *  - latency: 0 frames.
 *  - sample rate: any rate in [N60_GRAPH_MIN_SAMPLE_RATE, N60_GRAPH_MAX_SAMPLE_RATE]; a corner must be at most
 *    0.49 fs (rejected at build, BAD_ARGUMENT for a live edit); ramps are 5 ms. Filters run in double precision.
 *  - channels: ROUTE reads and writes any lanes; XOVER runs on its lane set, one state per lane. Both are
 *    block-size independent (a block is processed in chunks of at most 256 frames with state carried across).
 *  - reset: a new snapshot starts with zero filter state and unity ramps at the stated parameters; there is no
 *    in-place reset. State is not carried across a rebuild (the rebuild fade hides the discontinuity). */
#define N60_GRAPH_FILTER_BUTTERWORTH 0u
#define N60_GRAPH_FILTER_BESSEL 1u
#define N60_GRAPH_FILTER_LINKWITZ_RILEY 2u
#define N60_GRAPH_FILTER_OFF 3u
#define N60_ROUTE_MAX_ENTRIES 8u
#define N60_ROUTE_PARAMS_PER_DEST 16u
#define N60_XOVER_FIXED_PARAMS 14u

/* BASS_MGMT filter spec (ABI v17, E8 S2). When the extension word w is present (see BASS_MGMT below), an optional
 * four-value trailer after the last sub block replaces the default Linkwitz-Riley 4 split: [t] mains high-pass
 * family, [t+1] its order, [t+2] sub low-pass family, [t+3] its order (families N60_GRAPH_FILTER_BUTTERWORTH,
 * _BESSEL, _LINKWITZ_RILEY; orders as for XOVER, no OFF). Both corners are the live crossover Hz [0]. Absent
 * trailer: exactly the v16 LR4 arithmetic, bit-identical. Family and order are topology (UNSUPPORTED live). */

/* BASS_MGMT phase modes (ABI v61, E38 S8, E38 design note I4 2). After the filter-spec trailer (which it needs) an
 * optional phase-mode trailer: [t] mode (N60_BASS_PHASE_*), [t+1] L frames (the FIRs' centre, 0..
 * N60_BASS_PHASE_MAX_LATENCY_FRAMES), [t+2] Nh main taps, [t+3] Nb bass taps (each 1..N60_FIR_MAX_TAPS_LONG), then Nh
 * finite taps and Nb finite taps. Mode NONE needs L = Nh = Nb = 0 and no taps, and is bit-identical to no trailer.
 *  - LINEAR: the IIR split is not run. Each main lane is convolved with the Nh taps (a linear-phase high-pass) and the
 *    bass sum of the main lanes with the Nb taps (the matching low-pass); n60_xover_fir_synthesize makes both.
 *  - COMPENSATED: the IIR split as in mode NONE, then each main lane and the bass sum are convolved with the shared
 *    all-pass correction C (n60_xover_phase_comp_synthesize; Nh and Nb taps, normally the same filter).
 * The FIRs run in the long FIR engine (exactly 256 frames of latency, any tap count) before the redirect and the LFE are
 * added. The LFE input (before its low-pass) and every lane below outputChannels that the stage does not filter or
 * replace are delayed in the stage by 256 + L frames, so every lane leaves aligned and the LFE's tone is unchanged. The
 * stage adds 256 + L frames of latency to every output lane (n60_graph_latency_frames, n60_graph_describe_latency). Mode,
 * L, counts and taps are topology; in modes LINEAR and COMPENSATED the crossover [0] is too (a live post is UNSUPPORTED:
 * a crossover change is a new snapshot with the rebuild fade). The redirect, LFE and per-sub parameters stay live.
 * Realtime: no allocation (the FIR state and the delay rings are in the snapshot arena), no locks; after
 * n60_graph_invalidate_history the FIR lanes reset within the reset budget (silence until done) and the rings in O(1). */
#define N60_BASS_PHASE_NONE 0u
#define N60_BASS_PHASE_LINEAR 1u
#define N60_BASS_PHASE_COMPENSATED 2u
#define N60_BASS_PHASE_MAX_LATENCY_FRAMES 131071u

/* External processor (ABI v13). The graph calls back into the host for work the core cannot do itself and must
 * not know about (the macOS app's Audio Unit rack). The stage sits between the playback half and the system half
 * of the chain, as the rack does in the stereo kernel. desc: laneA / laneMask select the lanes it covers
 * (laneCount must equal the processor's channel count, else the stage passes audio through), capacityFrames =
 * the processor's declared latency in frames (0..N60_GRAPH_MAX_DELAY_FRAMES, added to the path latency), paramCount 1,
 * params[0] = active (0 bypass, 1 process; live, a 0/1 switch applied at the next block). At most one EXTERNAL
 * stage per graph. The callback itself is not part of a snapshot: n60_graph_set_external_processor registers it
 * for the whole graph (control thread, IO stopped or the previous callback cleared first).
 * The callback runs on the realtime thread inside n60_graph_process, so it must obey the realtime rules itself.
 * It processes `frames` frames of `channels` planar lanes in place (in and out are the same pointers) and returns
 * non-zero on success. On failure the stage outputs silence for the block and counts a fault.
 * Rebuild fade: the callback is called once per block, by the live snapshot only. While a rebuild runs, the
 * incoming snapshot's EXTERNAL stage adds the processor's effect (output minus input) from the live snapshot's
 * call instead of calling the host a second time; when the live snapshot has no active EXTERNAL stage the
 * incoming one passes audio through until it becomes live. */
typedef int (*n60_external_process_fn)(void *context, const float *const *in, float *const *out, uint32_t channels,
                                       uint32_t frames);
/* ABI v76. Optional companion of an external processor: may this silent block be skipped? Non-zero only when process,
 * called with exact-zero input, would output exact zeros on every lane it writes, nothing it drives has to advance with
 * the frames, and nobody is reading what it records. Asked on the realtime thread (so it must obey the realtime rules,
 * and must not change state) on every block of exact-zero input while the idle policy is on, idle blocks included: the
 * first block that answers 0 renders in full and calls process. Without a query the processor always blocks idle. */
typedef int (*n60_external_quiescent_fn)(void *context);

/* Stereo crossover (ABI v12). Pair stage (laneA, laneB). params: [0] frequency Hz (>0, below Nyquist),
 * [1] topology 0 LR24 or 1 LR48, [2] monitor mode 0 recombined, 1 mains only, 2 sub only, [3] sub gain (linear,
 * >= 0), [4] sub polarity inverted (0/1), [5] sub phase alignment on (0/1), [6] alignment Hz, [7] alignment Q.
 * paramCount 8, all fixed at build time. ABI v19 (E25 S2): paramCount 12 adds a filter-spec trailer [8] mains high-pass
 * family, [9] its order, [10] sub low-pass family, [11] its order (families N60_GRAPH_FILTER_BUTTERWORTH, _BESSEL,
 * _LINKWITZ_RILEY; orders 1..8, Linkwitz-Riley 2, 4, 6, 8) and [1] (0 or 1) is then unused. Absent trailer: exactly the v18
 * LR24 / LR48 arithmetic, bit-identical. The trailer is topology (UNSUPPORTED live). Mains are a high-pass per lane, the sub is (A + B) * 0.5 through the
 * low-pass (then the all-pass), gain and polarity. Double-precision sections with a float result between them.
 * Latency 0. Reset clears the section states. */

/* Fractional delay (ABI v11). params: [0] whole frames, the integer part of the requested delay
 * (0..8190), [1] fraction (0..1). The core designs the same causal Thiran all-pass (highest stable
 * order up to 3, exact integer delays bypass the all-pass) the stereo kernel uses, in double, and
 * runs it in float. paramCount 2, no capacityFrames, one independent delay line per lane. Both
 * params are topology: a change is a new snapshot (the host fades the rebuild). Latency is [0]. State (an 8192-frame ring, about 21 ms at 384 kHz, and the all-pass history, float like the kernel) is zeroed at snapshot build and never rebuilt in place.
 *
 * Lane selection for the ABI v3 stages (DENOISER, DYN_EQ, FIR, COMPRESSOR, EXPANDER):
 * laneMask != 0 selects exactly the lanes whose bit is set (bit c = output lane c; laneA
 * must then be 0); otherwise laneA picks one lane or N60_LANE_ALL. Stages that link lanes
 * (see each kind) treat the selected lanes as one group, so one stage with N60_LANE_ALL
 * or a mask is the way to build a linked N-channel dynamics group. Every other stage
 * kind requires laneMask == 0.
 *
 * Compressor. params: [0] threshold dB (-96..0), [1] ratio (1..100), [2] knee dB (0..24),
 *  [3] attack ms (0.05..1000), [4] release ms (1..5000), [5] makeup dB (-24..24),
 *  [6] topology (0 feed-forward, 1 feedback), [7] program-dependent release (0/1),
 *  [8] sidechain high-pass Hz (0 = off, up to 300), [9] linked (0/1; 1 = one detector
 *  and one gain for the whole lane group). paramCount 10. Live: [0]..[8]. Peak detector,
 *  dB-domain gain smoothing, soft knee, as in the stereo kernel path.
 *  ABI v34 (E28 S7a): paramCount 15 adds [10] mix % (0..100; 100 = fully processed), [11] link % (0..100; each
 *  lane's detector is link * the loudest lane of its group + (1 - link) * its own level), [12] detector (0 peak,
 *  1 RMS), [13] RMS window ms (5..200, one-pole mean square), [14] lookahead frames (0..8192; topology): the audio
 *  is delayed by that many frames while the detector reads the undelayed signal, and the frames join the stage's
 *  latency; mix 0 is the delayed dry. Each lane keeps its own gain. Live: [0]..[8], [10]..[13]; mix and link ramp
 *  over 5 ms. Link only matters when linked = 1 (an unlinked lane is its own group). Make-up applies to the processed
 *  path only, so mix 0 is the unity-gain delayed dry. Memory: lanes x lookahead x 4 bytes of snapshot arena (at most
 *  8192 frames). A changed [12] keeps the mean square running, so there is no reset transient. Sample rate and lane
 *  count are unchanged. paramCount 10 is bit-identical to ABI v32: peak, shared gain, mix 100, no delay.
 *  ABI v35 (E28 S7b): paramCount 16 adds [15] listen (0 off, 1 sidechain, 2 delta; live). Sidechain listen outputs the
 *  detector input (after the sidechain filter, before any gain, so no make-up) on every lane of the stage; delta
 *  listen outputs the delayed dry minus the delayed dry times the gain without make-up. Both pass through a second
 *  ring of the lookahead length so latency never changes, and crossfade in and out over 5 ms. Memory: twice the ring.
 *  Delta ignores mix. With the feedback detector the sidechain is the fed-back signal (it carries the stage's gain).
 *  Listen 0 is bit-identical to the 15-value block.
 *  ABI v45 (E33 S13): paramCount 17 adds [16] detector-excluded lane + 1 (0 none; an integer, 0..64; topology, so not live).
 *  Needs linked = 1 and the lane in the group, and the group needs a second lane. The excluded lane (the LFE) does not enter
 *  the group's loudest level; it is detected as that loudest level, so it takes the group's gain and the balance between it
 *  and the other lanes does not shift. Its own level never moves the group. 0 and the 10, 15 and 16-value blocks are
 *  bit-identical to ABI v44.
 *  ABI v66 (E38 S32): paramCount 20 adds [17] mode (0 downward, 1 upward; live), [18] max boost dB (0..24; live) and
 *  [19] floor dBFS (-96..-30; live). Upward compression (the law is core/src/dyn_law.hpp; Giannoulis, Massberg and Reiss,
 *  JAES 60(6), 2012; Zoelzer, DAFX, 2nd ed., 2011, ch. 4): with s = 1 - 1/ratio and o = level - threshold, the lift is
 *  u(o) = -s*o for o <= -knee/2, s*(o - knee/2)^2 / (2*knee) inside the knee, 0 above; boost = max(0, min(maxBoost, u) -
 *  max(0, floor - level)); gain = boost + make-up. Above the threshold nothing changes; below it the level rises toward
 *  the threshold at the ratio, capped at max boost, and below the floor the lift falls 1 dB per dB, so silence, fades
 *  and the noise floor are not raised. The gain follower is unchanged (a falling target uses Attack, a rising one
 *  Release); program-dependent release uses depth = clamp((gain - make-up) / 12, 0, 1). Upward always detects
 *  feed-forward ([6] is ignored). Detector, link, side-chain high-pass, lookahead, excluded lane, mix, listen work as in
 *  downward mode (delta plays the lift inverted). A mode edit is a live post and glides at the follower speed. The
 *  Limiter is untouched. A loud onset after quiet keeps up to max boost of lift until Attack pulls it back (about five
 *  time constants); lookahead removes it. Mode 0 and the 10, 15, 16 and 17-value blocks are bit-identical to ABI v65.
 *  Realtime: two atomics more per lane, no allocation, no added latency, any rate, 1 to 64 lanes; reset sets the
 *  lift to 0. In upward mode n60_dynamics_readback reports boostNowDb and boostMaxDb and grNowDb and grMaxDb read 0.
 *
 * Expander / gate. params: [0] threshold dB (-120..0), [1] ratio (1..20), [2] range dB
 *  (-96..0), [3] attack ms, [4] release ms (as above), [5] linked (0/1). paramCount 6.
 *  Live: [0]..[4]. ABI v35 (E28 S7b): paramCount 13 adds [6] hold ms (0..500; the gain stays open that long after the
 *  detector falls below the knee), [7] knee dB (0..24; quadratic, centred on the threshold, C1 at both edges, 0 is the
 *  hard law), [8] detector (0 peak, 1 RMS), [9] RMS window ms (5..200), [10] sidechain high-pass Hz (0..300; the
 *  compressor's 4th-order design, 0 off), [11] link % (0..100, as the compressor), [12] listen (0 off, 1 sidechain,
 *  2 delta; no ring, so no latency; 5 ms crossfade). Each lane keeps its own gain. Live: [0]..[4], [6]..[12]. paramCount 6
 *  is bit-identical to ABI v34. Memory: one shared filter record plus one state record per lane.
 *  ABI v41 (E33 S5a): paramCount 14 adds [13] lookahead frames (0..8192, an integer; fixed at build, so not live). The
 *  detector reads the undelayed signal and the audio is delayed by that many frames through a ring (the compressor's
 *  pattern); the sidechain listen output is delayed alike, so listening never changes latency. The delay joins
 *  n60_graph_latency_frames. Memory: two rings of that length per lane. The ring is lane state, so a rebuild with the same
 *  lookahead carries it with the rest of the lane state. [13] = 0 and the 13-value block are bit-identical to ABI v40.
 *  ABI v43 (E32 S5): paramCount 15 adds [14] timing swap (0/1, live). 1 makes Attack the opening speed and Release the closing
 *  speed (the gate convention); 0 keeps Attack as closing and Release as opening. The 6, 13 and 14-value blocks are
 *  bit-identical to ABI v42.
 *  ABI v45 (E33 S13): paramCount 16 adds [15] detector-excluded lane + 1 (0 none; topology), as the compressor's [16]: the
 *  lane takes the linked group's gain without entering its detector. 0 and the shorter blocks are bit-identical to ABI v44.
 *
 * Dynamic EQ. params: [0] linked (0/1), then per band 15 values: shape (0 peak, 1 low
 *  shelf, 2 high shelf, 3 notch, 4 band pass, 5 tilt), Hz (20..20000, below Nyquist),
 *  Q (0.4..8), static dB (-18..6), threshold dB (-60..0), ratio (1..10), range dB
 *  (-24..0), attack ms (1..100), release ms (10..1000), direction (0 cut, 1 boost,
 *  2 both; a notch must be 0), boost threshold dB (-60..0), boost ratio (1..10), max
 *  boost dB (0..12), detector (0 peak, 1 RMS), RMS window ms (5..200). One to 64 bands
 *  in series. Live: everything except [0], shape and direction. The kernel's Mid/Side
 *  domain is not a mode here: put the stage between M/S encode and decode.
 *
 * Denoiser. params: [0] tuning (0 natural, 1 standard, 2 aggressive, 3 dehiss, 4 custom
 *  = standard), [1] quality (0/1/2 = FFT 1024/2048/4096), [2] reduction (0..1),
 *  [3] threshold dBFS (-96..-30), [4] protected range on (0/1), [5] protected low Hz,
 *  [6] protected high Hz (below Nyquist), [7] profile command (0 none, 1 capture,
 *  2 reset), [8] profile revision (integer 0..16777216; a command runs when this
 *  changes). paramCount 9. Live: [2]..[8]. Since ABI v9 the noise profile (captured or learned), its counters and
 *  the last profile revision survive a rebuild of the same quality, and are kept while the stage is absent (the
 *  kernel keeps them while the denoiser is off; see parkFftSize). A quality change starts a fresh profile. Sqrt-Hann STFT at 50% overlap, linked
 *  Wiener gain over all selected lanes. Latency fftSize frames.
 *
 * Program FIR. params = the taps (1..32768 floats), identical on every selected lane.
 *  Uniformly partitioned convolution, 256-frame partitions: latency 256 frames plus
 *  capacityFrames, which for this kind is the filter's own declared group delay (it is
 *  reported, never applied). Taps are not live: publish a new snapshot. Since ABI v10 a rebuild that leaves a FIR
 *  stage unchanged (same stage id, taps and lanes) copies its running state into the new snapshot, so the convolver
 *  does not restart; a new or changed FIR warms silently for its full tap length (+256 frames) before the crossfade.
 *  Only partitions written since the stage last started (or since n60_graph_invalidate_history) are accumulated. */
/* Two-band room FIR (ABI v15, E10 S3). N60_STAGE_ROOM_FIR_TWO_BAND is ROOM_FIR with an optional low band: a short
 *  full-rate FIR in parallel with a long FIR run at fs/D, so a long room filter costs a fraction of its full-rate length
 *  at 352.8 and 384 kHz. params: [0] D (1, 2, 4, 8, 16 or 32; the designer picks D so that fs/D is 11.025 or 12 kHz),
 *  [1] N full-rate taps (1..32768), [2] M low-band taps (1..32768), then the N full-rate taps, then the M low-band
 *  taps (the low taps are sampled at fs/D). ABI v16: paramCount 4+N+M adds a header word [3] E (0..N60_GRAPH_MAX_DELAY_FRAMES), a
 *  pure delay in full-rate frames given to the full-rate path only (the taps then start at [4]), so a design delay need not be
 *  stored as leading zeros; the declared group delay still counts it. paramCount 3+N+M, identical taps on every selected lane (laneMask or
 *  laneA/N60_LANE_ALL, as FIR). capacityFrames is the filter's declared group delay in full-rate frames (reported,
 *  never applied), as for FIR. Taps are not live: publish a new snapshot.
 *  Signal path: out = fullFIR(x) delayed by E + interp(lowFIR(decim(x))). decim and interp are a cascade of log2(D)
 *  linear-phase half-band stages (73 taps, Kaiser, about 110 dB stop band, pass band to 0.4 of the low rate's Nyquist),
 *  unity gain at DC. The sum is exact within the stated error for a low band confined to 0.4 of fs/D / 2: the designer
 *  makes the low taps (target - full-rate band - resampler response) and the stage adds nothing else.
 *  Latency: both paths are aligned to one latency of 4*18*(D-1) + 256*D frames (256 for D = 1) plus capacityFrames,
 *  reported exactly (the full-rate path takes the difference as a pure delay of 328*(D-1) frames). A unit impulse in
 *  the full-rate taps at index 0 comes out at exactly that frame.
 *  Realtime documentation (AGENTS.md section 4): no allocation, no locks (all state is in the snapshot arena, zeroed
 *  at build); sample rates: any rate the host supports (tested 11.025 to 384 kHz), any block length 1..maxBlockFrames with block-size independent results;
 *  one independent state per lane; n60_graph_invalidate_history clears every ring, FIR history and the delay (bounded,
 *  about 4 bytes x (E + 2048 + 5 x 1024) per lane); an unchanged stage (same id, params and lanes) carries its running
 *  state across a rebuild, a new or changed one warms silently for max(N + 256, latency + M*D) frames. */
/* System stages (ABI v4). Lane rules: BASS_MGMT, PAUSE_GATE and ANC_CAPTURE take laneMask; AMBIENT, MUTE and
 * PROTECTION take laneMask or laneA/N60_LANE_ALL; CROSSFEED, CROSSTALK and HEADPHONE are pair
 * stages on (laneA, laneB); ANC_GUARD and ANC_INJECT address one lane with laneA. ROOM_FIR, SPEAKER_IR,
 * CORE_DYNAMICS, OUTPUT_GAIN, FINAL_SANITISE and FINAL_METER follow the FIR, COMPRESSOR, GAIN, SANITISE and
 * METER_OUT rules. A "live" parameter may be posted; the rest need a new snapshot (UNSUPPORTED).
 *
 * BASS_MGMT (mask = main lanes). params: [0] crossover Hz (live), [1] redirect dB (live, -24..12),
 *  [2] sub 0 lane, [3] LFE lane (-1 none; may equal a sub lane), [4] LFE low-pass Hz (live, 20..500),
 *  [5] LFE gain dB (live, -24..24), [6] sub 0 gain dB (live, -60..24), [7] sub 0 polarity (0 normal, 1 invert; live),
 *  [8] sub 0 EQ section count n0 (0..8), then 4 per section (type, Hz, dB, Q; Hz, dB and Q are live, type is not).
 *  Mains get a Linkwitz-Riley 4 high-pass, their low-pass is summed (x redirect) with the LFE low-pass into ONE bass
 *  sum. ABI v7 (E6 S7b): that sum drives 1 to 8 sub lanes. After sub 0's sections an optional extension follows:
 *  [9+4*n0] extension word w (0..15): m = w mod 8 extra subs (0..7), and w >= 8 selects host-weighted mode. Then
 *  for each extra sub: lane, gain dB (live), polarity (live), section count n (0..8), then 4 per section. paramCount
 *  is 9+4*n0 for one sub (identical to ABI v6), otherwise the sum of the blocks. Each sub is bass sum * norm * its
 *  gain * its polarity, then its sections in order. Default mode: norm = 1/N (N = sub count), matching the shipping
 *  engine's 1/N redirect, so N coherent subs sum to the level of one; norm is exactly 1 for one sub, which keeps the
 *  v6 list bit-identical. Host-weighted mode (w >= 8, for room optimisation): norm = 1 and the per-sub gains are
 *  used as given. The mode is part of the topology: changing it, the sub count, lanes or section counts needs a new
 *  snapshot (rebuild fade; a live post to w is UNSUPPORTED). Sub lanes are replaced, must be distinct and outside
 *  the mask; the LFE lane is cleared unless it is a sub lane. A live edit ramps over the ramp window (gain,
 *  polarity: a flip passes through zero) or crossfades the section's coefficients (Hz, dB, Q). Per-sub delay is a
 *  DELAY stage on the sub lane (rank 24, after this stage).
 *  ABI v17: after the last sub block an optional 4-value filter-spec trailer (see "BASS_MGMT filter spec" above)
 *  sets the split family and order; it needs the extension word w (use 0 for a plain one-sub list), and
 *  paramCount is then longer by 4.
 *  ABI v61: an optional phase-mode trailer after the filter-spec trailer (see "BASS_MGMT phase modes" above).
 *  No added latency without it (or in mode NONE); 256 + L frames on every output lane in the other modes.
 * AMBIENT. params: [0] level dB (live, -60..24), then low-shelf, peaking and high-shelf bands (Hz, dB, Q). paramCount 10.
 *  ABI v32 (E4 S30a): an optional trailer [10] n (0..17, topology; the Swift host sends 0 or 17), then 3 per section
 *  (Hz 20..0.45 fs, dB -8..0, Q 0.3..20), peaking, cuts only: paramCount 11 + 3 n. The three bands and every
 *  section are now live (a post of Hz, dB or Q crossfades that section's coefficients over the ramp window, state
 *  continued, never reset); the level ramps as before. A section at 0 dB with no state is skipped. A trailer of n = 0
 *  or no trailer is bit-identical to the ABI v31 stage; no added latency.
 * CROSSFEED. params: [0] amount 0..0.5 (live).
 * CROSSTALK (ABI v58, E35 S2: replaces the one-knob shadow canceller of ABI v4). A two-in two-out FIR on (laneA, laneB).
 *  params: [0] T taps per filter (integer 1..32768), [1] m modelling delay in frames (integer 0..T-1), [2] strength 0..1
 *  (live, ramped over the ramp window), [3] declared headroom dB (0..60: the design's headroom_db, read by the host's
 *  headroom model only), then 4 T taps (finite): A from input A, A from input B, B from input A, B from input B (the order
 *  of n60_xtc_design_model in n60/xtc.h, A = left). paramCount 4 + 4 T. Output y = d + s (c - d): c is the 2x2
 *  convolution, d is the input delayed by 256 + m frames, s the strength; s = 0 is a bit-exact delay of 256 + m and
 *  s = 1 the canceller alone. Latency 256 + m frames (one 256-frame partition, uniformly partitioned overlap-save).
 *  Taps, m and headroom are topology (UNSUPPORTED as a post): new filters are a new snapshot, warmed silently for T + 256
 *  frames and crossfaded in; the stage's state is never carried across a rebuild. n60_graph_invalidate_history drops its
 *  history. Shed (ABI v54) delays by 256 + m.
 * HEADPHONE (pair A, B). params: [0] headroom dB (-30..0), [1] crossfeed amount 0..1 (live), [2] angle 15..90 deg,
 *  [3] radius 0.06..0.12 m, [4] crossfeed low-pass Hz (200..2000), [5] gain A dB, [6] gain B dB (live, -24..24),
 *  [7] polarity A, [8] polarity B (0/1), [9] sections nA, [10] sections nB (0..16), then 4 per section (A, then B).
 *  Live (E13 S3): [0] headroom, [1], [2] angle and [3] radius (crossfaded delay), [4] low-pass, [5], [6], and every section
 *  value (type, Hz, dB, Q), each crossfaded over the ramp; [7]..[10] stay build-time. Pad each ear to 16 sections (unity)
 *  so a band add or remove is a value edit. Each change crossfades over the ramp (32..4096 frames, about 5 ms); an edit
 *  that arrives mid-crossfade is deferred until it ends. No added latency.
 * PAUSE_GATE (linked). params: [0] threshold dBFS (-120..-20), [1] hysteresis dB (0..24), [2] hold ms (0..5000),
 *  [3] fade-out ms (0.05..1000), [4] fade-in ms (0.05..5000). paramCount 5. Starts open.
 * PROTECTION (linked over its lanes). params: [0] limiter on (0/1), [1] ceiling dB (live, -20..0), [2] attack ms
 *  (live, 0.1..50), [3] release ms (live, 5..500), [4] look-ahead ms (0..20), [5] true-peak guard (0/1),
 *  [6] oversampling 1/2/4. paramCount 7 (limiter only) or 18 (ABI v12, with the soft clipper and gain rider):
 *  [7] clipper on (0/1), [8] drive dB (0..12), [9] threshold dB (-6..0), [10] knee 0..1, [11] curve 0..3
 *  (quadratic, cubic, sine, asymmetric tube), [12] auto compensation (0/1), [13] asymmetry trim dB (-3..3),
 *  [14] gain rider on (0/1), [15] target reduction dB (0.5..6), [16] max reduction dB (3..12), [17] speed 0/1/2
 *  (3, 10, 30 s). With the limiter and guard both on the factor is 4. Latency is the half-band delay (32 at 2x,
 *  48 at 4x) plus ceil(look-ahead high samples / factor) frames. With the limiter and clipper off the stage is a bypass
 *  at factor 1; at factor [6] above 1 it is an oversampling round trip (ABI v27, as the kernel's oversampling-only
 *  protection); the clipper runs at factor [6]. ABI v43 (E32 S5): paramCount 8 (7 plus [7]) and 19 (18 plus [18]) add a
 *  sound-fixes word W (0..3, an integer; the last value): bit 0 caps the limiter's effective attack at its look-ahead
 *  (zero look-ahead is an instant attack, so a long attack can no longer leave limiting to the safety clamp); bit 1 picks the
 *  true-peak factor by rate when the limiter and guard are both on (the smallest of 1, 2, 4 with rate x factor >= 176.4 kHz:
 *  4x at 44.1 and 48 kHz, 2x at 88.2 and 96 kHz, 1x from 176.4 kHz) instead of the fixed 4, and the latency follows. W = 0
 *  and the 7 and 18-value blocks are bit-identical to ABI v42. n60_dynamics_readback.reserved carries the number of
 *  safety-clamp events since the previous read (a limited sample that still exceeded the ceiling), reset by the read.
 *  ABI v46 (E33 S14): the word is 0..7; bit 2 (value 4) is auto release: the fixed Release [3] is ignored and the release rate
 *  blends a 30 ms and a 400 ms time constant by a sustain follower (1 when the look-ahead window peak has been over the ceiling,
 *  150 ms rise, 1 s fall; 0 after a single peak), so a single peak recovers fast and sustained limiting slowly. Bit 2 clear is
 *  bit-identical to v45. n60_dynamics_readback.effectiveReleaseMs reports the current effective time. The sustain state is
 *  not carried across a rebuild (it restarts at 0). The
 *  clipper acts per oversampled sample before the
 *  limiter; the rider (active only with the limiter on) scales each frame by the sustained limiter reduction
 *  before oversampling. Its state is carried across a rebuild.
 *  Switched off ([14] = 0 in a block that still carries it) the rider lets go over its own speed [17], also when the limiter
 *  is switched off, at every factor (since ABI v70 at factor 1 too: the stage becomes a bypass once the rider has let go); a
 *  rebuild to a block without the v12 values, or to a graph without the stage, drops what it held. The graph does not idle until less than 1e-6 dB is held (from 6 dB about 16 times the speed).
 * MUTE. params: [0] muted (0/1, live); 10 ms ramp.
 * ANC_GUARD (laneA = anti-noise lane, modified in place; the error and reference lanes are read-only).
 *  params: [0] error lane (-1 none), [1] reference lane (-1 none), [2] growth dB per 20 ms (0.5..40),
 *  [3] growth blocks (1..10), [4] reference allowance dB (0..20), [5] error rise dB (0.5..40), [6] error rise
 *  blocks (1..10), [7] output ceiling (0..1], [8] activity floor dB (-160..0), [9] mute ramp s (0.001..0.1),
 *  [10] has baseline (0/1), [11] rearm revision (live; a change re-arms), [12..27] baseline dB per band
 *  (-200..0). paramCount 28. Status through n60_graph_read_guard.
 * ANC_INJECT (laneA = target speaker lane). params: [0] source lane, [1] authorised (0/1, NOT live, default 0),
 *  [2] gain dB (live, -96..0), [3] re-arm revision (optional, live, integer 0..16777216; a change after a
 *  rebuild lets injection resume, see n60_rebuild_status). paramCount 3 or 4. Adds the source lane into the target only when authorised, and always clears the
 *  source lane. Authorisation exists only as this snapshot value; the core never sets it.
 * ANC_CAPTURE (mask). capacityFrames = ring length per lane (1..4194304). params: [0] authorised (0/1, NOT live,
 *  default 0): nothing is written when 0. Read with n60_graph_read_capture. */
/* Binaural (ABI v6, matrix stage). laneMask = the N source lanes (virtual speakers, in layout order);
 * laneA / laneB = the left / right ear output lanes (distinct, any lane, may be source lanes). The stage
 * reads every source lane, writes the two ear signals into laneA and laneB, and clears every other source
 * lane, so the host reads the ears from those two output channels. The graph's channel counts stay fixed
 * for the handle: a binaural graph is built with outputChannels >= the source count and the host listens to
 * the two ear lanes. Each source is convolved with its own pair of ear impulse responses (uniformly
 * partitioned, 128-frame partitions, 256-point FFT), so the stage matches the shipping N60BinauralRenderer.
 * params: [0] head yaw deg (live, -720..720), [1] head pitch deg (live, -180..180), [2] head roll deg
 *  (live, -180..180), [3] taps per impulse response (1..8192), [4] orientation sets O (1..64),
 *  [5] yaw of set 0 in deg (-360..360), [6] yaw step between sets in deg ((0,360], or 0..360 when O = 1),
 *  [7] wrap (0/1; 1 = the O sets cover a full circle and the last neighbours the first),
 *  [8] equal-ear source index (-1 none, else 0..N-1: that source's two responses are averaged and used for
 *  both ears, as the kernel does for the LFE), [9] declared extra latency of the responses in frames
 *  (0..N60_GRAPH_MAX_DELAY_FRAMES; reported, never applied), then 10 + (set, source, ear, tap) floats:
 *  paramCount = 10 + O * N * 2 * taps, set-major, then source, then ear (0 left, 1 right), then tap.
 * ABI v38 (E13 S4): long responses. [10] = tail taps T (0 = none, else 1..one second at the graph rate) and
 *  [11] = 0 (reserved), and paramCount = 12 + O * N * 2 * taps + N * 2 * T: after the early responses come the
 *  late tails, one pair per source (no orientation index: the tail is shared by every orientation; with
 *  [8] the equal-ear source's two tails are averaged). The tail is response samples taps..taps+T-1 of the
 *  full BRIR (the host splits it about 20 ms after the common onset, so taps <= 8192 holds at any rate). It
 *  runs in a non-uniform partitioned convolver (conv/nufir.hpp: 256 -> 1024 -> 4096 frames), below
 *  N60_GRAPH_BINAURAL_TAIL_MAX_RATE through half-band decimation (73-tap Kaiser, N60_STAGE_ROOM_FIR_TWO_BAND's
 *  filter) by 2, 4 or 8, and is aligned so that tail tap i lands exactly at tap i of the early path: the
 *  total stage latency stays 128 + [9]. A stage needs taps >= tail path delay - 128 (the host's 20 ms split
 *  always satisfies it); the tail path adds no latency of its own. Cost per source per ear: one non-uniform
 *  convolver at the internal rate. Not live, like every other parameter except the head pose.
 * ABI v39 (E13 S5): delay-separated responses and elevation sets. [11] = E, the number of elevation sets (0 = none:
 *  the layout above, unchanged; else 1..N60_GRAPH_BINAURAL_MAX_ELEVATIONS). With E >= 1 the O sets are elevation-major
 *  (set = elevation * (O / E) + yaw index; O must divide by E), and paramCount = 12 + O * N * 2 * taps + N * 2 * T +
 *  2 + O * N * 2: after the tails come the head pitch of elevation set 0 in degrees ([-180, 180]), the pitch step
 *  between elevation sets ((0, 180], or 0..180 when E = 1) and one delay per (set, source, ear), in frames, set-major,
 *  then source, then ear. The responses are then onset-aligned (n60_binaural_delay_separate makes them): the stage
 *  delays each source for each ear by the set's delay with a fractional-delay line (16-tap Kaiser-windowed sinc, so the
 *  stage latency becomes 128 + [9] + N60_GRAPH_BINAURAL_FD_LATENCY) and blends the aligned spectra bilinearly over the
 *  yaw and the head pitch (live parameters [0] and [1], each slew-smoothed about 10 ms). A blend therefore moves the
 *  interaural time difference continuously instead of mixing two copies at different delays (comb filtering). The delay
 *  follows the head position one block (128 frames) late, ramped across the block. A delay is 0 .. N60_GRAPH_BINAURAL_
 *  MAX_DELAY_SECONDS at the graph rate. The tail path is unchanged (undelayed, shared). Cost: one more forward
 *  transform per source (the two ears hear different delays), and up to four set accumulations per ear while the head
 *  moves in both angles (eight while the position changes). With E = 0 the stage is bit-identical to v38.
 * Cost: the whole partition runs at the 128th frame of each block (spiky for small host buffers); it scales with
 * sources x partitions x 129 bins x 2 ears, doubled for a two-set blend and again while the head moves. Hosts
 * budget taps and source counts accordingly (rebuild CPU-budget refusal covers publishes). Responses must be finite.
 * Head tracking: the host posts yaw (and pitch and roll) through the mailbox like any live parameter.
 * Set k is the response set for head yaw = [5] + k * [6]. The live yaw is slew-smoothed (about 10 ms) into a
 * fractional set position and the two neighbouring sets are blended in the frequency domain, per 128-frame
 * block; while the position is moving the output fades linearly across the block from the previous
 * position's blend to the new one, so there is no step at block boundaries. Pitch selects the elevation sets when E >= 1 (ABI v39, below); roll is accepted and stored for the host but does not
 * change the rendering. Latency 128 frames plus [9]. Not live: taps, sets, responses and every other
 * parameter (publish a new snapshot; the rebuild fade makes that click-free). */
#define N60_GRAPH_BINAURAL_PARTITION_FRAMES 128u
#define N60_GRAPH_BINAURAL_MAX_TAPS 8192u
#define N60_GRAPH_BINAURAL_MAX_SETS 192u  /* ABI v39: 24 yaw cells x 8 elevations (was 64) */
#define N60_GRAPH_BINAURAL_TAIL_MAX_RATE 96000.0 /* the tail convolver's internal rate never exceeds this */
#define N60_GRAPH_BINAURAL_MAX_ELEVATIONS 8u   /* ABI v39 */
#define N60_GRAPH_BINAURAL_MAX_DELAY_SECONDS 0.03 /* ABI v39: the largest per-ear source delay */
#define N60_GRAPH_BINAURAL_FD_LATENCY 8u       /* ABI v39: frames the fractional-delay line adds when E >= 1 */
#define N60_ANC_GUARD_BANDS 16u
#define N60_FIR_PARTITION_FRAMES 256u
#define N60_FIR_MAX_TAPS (128u * N60_FIR_PARTITION_FRAMES)
#define N60_FIR_MAX_TAPS_LONG 262144u /* ABI v20: firScheme 1 */
#define N60_FIR_SCHEME_UNIFORM 0u
#define N60_FIR_SCHEME_NONUNIFORM 1u
#define N60_DYN_EQ_MAX_BANDS 64u
#define N60_DYN_EQ_BAND_PARAMS 15u

/* PEQ section types (params[4*s]): 0 peaking, 1 low shelf, 2 high shelf, 3 low pass,
 * 4 high pass, 5 notch, 6 all pass, 7 band pass. Gain is -24..+24 dB.
 * ABI v75 (E33 G119): types 11..14 are the first-order designs of types 1..4 (11 low shelf, 12 high shelf, 13 low pass,
 * 14 high pass; N60BiquadDesignFirstOrderShelf and N60BiquadDesignFirstOrderLowHighPass), for the 6 dB section of an
 * odd-order slope. Same four parameters and limits; Q is checked but not used, and a pass ignores the gain. One slot,
 * designed in double at the live rate, live like types 0..7.
 * ABI v27 (E6 S12f): PROTECTION with the limiter and clipper off runs the oversampling round trip (see PROTECTION).
 * ABI v26 (E6 S12e): 8 constant-Q peaking (Q is the classic electrical Q, so the cookbook Q is Q / A). Types 9 and 10 are
 * the two halves of one prepared biquad (the stereo kernel's Linkwitz transform): a type 9 section is the numerator
 * (b0, b1, b2 in the Hz, dB and Q slots) and the section after it, type 10, is the denominator (a1, a2, unused). The
 * cascade is the biquad. The denominator must be strictly stable (|a2| < 1, |a1| < 1 + a2) or the snapshot is refused.
 * E23 S1b: a type 10 fourth slot of 1 selects deviation form for low corners at high rates, where float coefficients
 * quantise the poles near z = 1. With y = 1 - 1/z the numerator is n0 + n1 y + n2 y^2 and the denominator is
 * d0 + d1 y + (1 - d0 - d1) y^2; the type 9 slots are (n0, n1, n2) and the type 10 slots (d0, d1, 1), and the core forms
 * b0 = n0 + n1 + n2, b1 = -n1 - 2 n2, b2 = n2, a1 = d1 + 2 d0 - 2, a2 = 1 - d0 - d1 in double. A zero fourth slot is the
 * original form; this adds no ABI version (a previously ignored slot). The form of a pair must not change in a live edit.
 * Live edits (n60_graph_post_params, E33 G124): the value slots of types 9 and 10 are coefficients, checked only to be
 * finite (slot 3 of type 10 stays 0 or 1), and a change of type to or from 9 or 10 is N60_STATUS_UNSUPPORTED. The halves
 * of a pair change together; post both in one batch, with a stage's
 * records next to each other. An unstable denominator is accepted by the call but never played:
 * the old design stays.
 * A live change of a pair is heard late (E33 G125): the new biquad first runs unheard on the programme for six time
 * constants of its slowest pole (at most 1 s; about 0.14 s for a 10 Hz pole at Q 0.707), then the two pair outputs
 * crossfade over the ramp window. Edits posted meanwhile wait, and the newest values are applied next. This keeps a large
 * retune from overshooting either response; the settled output is that of a freshly built graph.
 * Types 8 to 10 add no latency, reset like the other types and, for 9 and 10, ignore the sample rate: the prepared
 * coefficients belong to the rate they were designed at, so the caller re-prepares them on a rate change. A caller needing more than N60_PEQ_MAX_SECTIONS sections chains several PEQ stages. */
#define N60_PEQ_MAX_SECTIONS 16u
/* ABI v47 (E33 S26, G51): matched filters. Types 16..24 are the matched design of types 0..8 (16 peaking, 17 low shelf,
 * 18 high shelf, 19 low pass, 20 high pass, 23 band pass, 24 constant-Q peaking; 21, 22 are unused because a notch and an
 * all-pass have no gain to match). Same parameters and limits as the base type. The poles are the analogue poles mapped
 * by z = e^(sT) and the numerator matches the analogue magnitude at DC, at Hz and at Nyquist, so a boost near the top of
 * the band keeps its shape (docs/MATCHED_EQ_FILTERS.md). Where the matched design is not defined the stage uses the
 * cookbook design of the base type. Types 0..8 are bit-identical to ABI v46. Allocation-free; design on any thread. */
#define N60_PEQ_SECTION_MATCHED_BASE 16u
#define N60_PEQ_SECTION_FIRST_ORDER_BASE 10u
#define N60_GRAPH_MAX_STAGES 256u
#define N60_GRAPH_MAX_DELAY_FRAMES (1u << 22)
#define N60_LANE_ALL 0xFFFFFFFFu /* stage runs on every output lane, each with its own state */

typedef struct n60_stage_desc {
    uint32_t structSize;      /* sizeof(n60_stage_desc) */
    uint32_t kind;            /* n60_stage_kind */
    uint32_t stageId;         /* unique within the graph; addresses the stage in post_params */
    uint32_t laneA;           /* output lane, or N60_LANE_ALL (not for M/S stages) */
    uint32_t laneB;           /* second lane of an M/S pair, otherwise 0 */
    uint32_t capacityFrames;  /* DELAY: largest delay this stage can ever be set to; FIR: declared filter latency; otherwise 0 */
    const float *params;      /* initial parameter values (copied) */
    uint32_t paramCount;
    uint32_t flags;           /* ABI v54 (was `reserved`, same size): N60_STAGE_FLAG_*; other bits must be 0 */
    uint64_t laneMask;        /* ABI v3: lane set for the stages listed above; 0 = use laneA */
} n60_stage_desc;

/* ABI v54 (E23 S7a): the stage is built shed (see "Overload shed" below). BAD_ARGUMENT on a kind that is not sheddable. */
#define N60_STAGE_FLAG_SHED 0x1u

typedef struct n60_graph_desc {
    uint32_t structSize;      /* sizeof(n60_graph_desc) as seen by the caller */
    uint32_t abiVersion;      /* N60_GRAPH_ABI_VERSION as seen by the caller */
    double sampleRate;        /* Hz, native device rate; no resampling inside the graph */
    uint32_t maxBlockFrames;  /* process accepts any block from 1 to this */
    uint32_t inputChannels;
    uint32_t outputChannels;
    const n60_stage_desc *stages; /* NULL when stageCount is 0 */
    uint32_t stageCount;
    uint32_t reserved;            /* must be 0 */
    /* ABI v9: what the legacy kernel's denoiser sees while it is switched off, so a graph without a DENOISER
     * stage keeps the profile the kernel would keep. parkFftSize 0 = not tracked (1024, 2048 or 4096 otherwise,
     * the FFT size of the quality setting), parkRevision / parkCommand = the profile revision and command (0 none,
     * 1 capture, 2 reset). Ignored when the description has a DENOISER stage. A change publishes a new snapshot. */
    uint32_t parkFftSize;
    uint32_t parkRevision;
    uint32_t parkCommand;
    uint32_t reserved2;           /* must be 0 */
    /* ABI v20 (E9 S1). FIR engine for FIR, ROOM_FIR, SPEAKER_IR and DRIVER_FIR stages. 0 = N60_FIR_SCHEME_UNIFORM, the
     * uniformly partitioned convolver above (at most N60_FIR_MAX_TAPS = 32768 taps, unchanged output). 1 =
     * N60_FIR_SCHEME_NONUNIFORM, a non-uniform partitioned convolver (256 x 4, 1024 x 4, 4096 x up to 63) taking up to
     * N60_FIR_MAX_TAPS_LONG = 262144 taps at the same latency of 256 frames plus the declared latency. A tap set that is a
     * single 1.0 runs as a delay (bit exact). The two-band stages keep their caps. Running state is carried across a
     * rebuild only for filters of at most N60_FIR_MAX_TAPS taps; a longer one warms silently for its full length. Both
     * schemes need the same scheme in the old and new snapshot to carry. */
    uint32_t firScheme;
    uint32_t reserved3;           /* must be 0 */
} n60_graph_desc;

/* Counters since build. Safe to read from the control thread at any time. */
typedef struct n60_graph_stats {
    uint32_t liveEpoch;          /* epoch of the snapshot the realtime thread is rendering */
    uint32_t publishedEpoch;     /* epoch of the newest published snapshot */
    uint64_t paramsApplied;      /* mailbox records applied */
    uint64_t paramsDropped;      /* stale (older epoch) or no-longer-valid records */
    uint64_t sanitisedSamples;   /* non-finite samples replaced by the sanitise stages */
    uint64_t snapshotsRetired;   /* snapshots handed back by the realtime thread */
} n60_graph_stats;

/* ABI v9. The learned or captured noise profile of a DENOISER stage, as a plain value. The same layout the
 * kernel's denoiser exports, so the two engines hand a profile to each other at a switch. fftSize 0 = no
 * state (a fresh profile). flags: 1 profile ready, 2 captured, 4 capture active, 8 adaptive block fresh. */
#define N60_DENOISER_STATE_MAX_BINS 2049u
typedef struct n60_denoiser_state {
    uint32_t fftSize;
    uint32_t flags;
    uint32_t adaptiveFrames;
    uint32_t adaptiveTarget;
    uint32_t adaptiveBlocks;
    uint32_t lastRevision;
    uint32_t captureCollected;
    uint32_t captureTarget;
    float noise[N60_DENOISER_STATE_MAX_BINS];
    float adaptiveMin[N60_DENOISER_STATE_MAX_BINS];
    float captureSum[N60_DENOISER_STATE_MAX_BINS];
} n60_denoiser_state;

/* ABI version of the loaded library; compare with N60_GRAPH_ABI_VERSION. */
uint32_t n60_graph_abi_version(void);

/* ABI v47 (E33 S26): the PEQ stage's own section design, for the control plane (the drawn curve, the linear-phase and
 * mixed-phase designs), so every consumer reads the coefficients the stage runs. Types 0..8 and the matched types 16..24
 * (see N60_PEQ_SECTION_MATCHED_BASE). Writes b0, b1, b2, a1, a2 (a0 = 1). Returns 1, or 0 for an argument the stage
 * refuses. Pure, allocation-free, deterministic. */
int32_t n60_eq_design_section(uint32_t type, double sampleRate, double hz, double gainDb, double q, double *coefficients5);
/* ABI v74 (E33 G100): the double coefficients of one prepared EQ section, for designs that must not inherit the float
 * rounding of `prepared5` (narrow low bands at high rates). `deviation5` (the Linkwitz transform's n0, n1, n2, d0, d1,
 * else NULL) wins; otherwise the double design of (type, hz, gain, q) when it is the prepared filter, else `prepared5`
 * widened. Returns 1, or 0 for null or non-finite input. Pure, allocation-free, deterministic. */
int32_t n60_eq_section_precise(uint32_t type, double sampleRate, double hz, double gainDb, double q, const float *prepared5,
                               const double *deviation5, double *out5);
/* |H(e^jw)| of one prepared section at `hz`. */
double n60_eq_section_magnitude(const double *coefficients5, double sampleRate, double hz);

/* E33 S27 (G52): the EQ's linear-phase FIR, designed in the core (no graph ABI bump: functions only, no layout change).
 * `sections` is sectionCount x 5 floats (b0, b1, b2, a1, a2 with a0 = 1: the coefficients the stage would run, from
 * n60_eq_design_section or the cookbook), their product being the zero-phase magnitude. The result is one single-band
 * FIR of 2 L + 1 taps (L = groupDelayFrames, 1 .. (N60_EQ_LINEAR_PHASE_MAX_TAPS - 1) / 2), delayed by exactly L frames,
 * Blackman-windowed; it fits the long FIR scheme (N60_FIR_MAX_TAPS_LONG), so a design above N60_FIR_MAX_TAPS needs
 * firScheme 1. The longest EQ length, 340 ms, is 261,121 taps at 384 kHz. report (optional) gets the tap count and the
 * largest difference in dB between the FIR and the drawn curve over 20 Hz to min(20 kHz, 0.45 fs). Returns 1, or 0 for an
 * argument it refuses or a capacity too small. Control plane: allocates, throws nothing, single-threaded, deterministic
 * (the same input gives the same taps). Never call it from the render thread. */
#define N60_EQ_LINEAR_PHASE_MAX_TAPS 262144u
typedef struct n60_eq_linear_phase_report {
    uint32_t structSize;
    uint32_t tapCount;
    uint32_t groupDelayFrames;
    uint32_t reserved;
    double maxErrorDb;
} n60_eq_linear_phase_report;
int32_t n60_eq_linear_phase_design(double sampleRate, uint32_t groupDelayFrames, const double *sections, uint32_t sectionCount,
                                   float *taps, uint64_t tapCapacity, n60_eq_linear_phase_report *report);

/* E21 S15 part 3b (G95): the Equalizer page's drawn response and headroom maths (no graph ABI bump: functions and two
 * new structs, no existing layout change). `sections` is sectionCount x 5 doubles (b0, b1, b2, a1, a2 with a0 = 1),
 * the cascade the page draws; it may be NULL when sectionCount is 0. Each returns 1, or 0 for a NULL pointer, a rate
 * that is not finite and positive, or (predict) a short structSize. Control plane only (main or worker thread): no
 * allocation, no locks, deterministic (fixed evaluation order). Sources: the response of a rational H(z) on the unit
 * circle; group delay tau(w) = Re[sum k c_k e^-jwk / sum c_k e^-jwk] for the numerator minus the denominator
 * (Oppenheim and Schafer, "Discrete-Time Signal Processing"). */
#define N60_EQ_RESPONSE_CLAMP_DB 48.0
/* Magnitude in dB at each frequency: the sum over sections of 10 log10(|N|^2 / |D|^2), where a section with |N|^2 or
 * |D|^2 at or below 1e-20 (or not finite) adds 0; clamped to +/-N60_EQ_RESPONSE_CLAMP_DB. A frequency outside
 * (0, fs / 2) or an invalid rate reads 0 dB (this one returns 1 with an invalid rate). */
int32_t n60_eq_response_magnitude_db(const double *sections, uint32_t sectionCount, double sampleRate,
                                     const double *frequencies, uint32_t count, double *outDb);
/* Phase in radians: per section arg(N) - arg(D), unwrapped along `frequencies` (ascending) from the first point, then
 * summed over sections. */
int32_t n60_eq_response_phase(const double *sections, uint32_t sectionCount, double sampleRate,
                              const double *frequencies, uint32_t count, double *outRadians);
/* Group delay in samples (0 contribution where a polynomial's |value|^2 is at or below 1e-24). */
int32_t n60_eq_response_group_delay(const double *sections, uint32_t sectionCount, double sampleRate,
                                    const double *frequencies, uint32_t count, double *outSamples);
/* The cascade's response to a unit impulse, `length` samples (double, transposed direct form II); cumulative != 0
 * writes the running sum instead (the step response). */
int32_t n60_eq_response_impulse(const double *sections, uint32_t sectionCount, uint32_t length, int32_t cumulative,
                                double *out);
/* Linear gain at DC: the product of (b0 + b1 + b2) / (1 + a1 + a2), skipping a section whose denominator is within
 * 1e-30 of zero. */
double n60_eq_response_dc_gain(const double *sections, uint32_t sectionCount);
/* The complex response H(e^jw) of the cascade at each frequency. */
int32_t n60_eq_response_complex(const double *sections, uint32_t sectionCount, double sampleRate,
                                const double *frequencies, uint32_t count, double *outRe, double *outIm);
/* A linear-phase FIR's residual phase: arg H(w) + w (N - 1) / 2, unwrapped along `frequencies` from the first point
 * (the constant delay removed). Evaluated by rotating a unit phasor per tap. */
int32_t n60_eq_fir_residual_phase(const float *taps, uint32_t tapCount, double sampleRate, const double *frequencies,
                                  uint32_t count, double *outRadians);
/* Sum of the taps (the FIR's DC gain); 0 for NULL. */
double n60_eq_fir_dc_gain(const float *taps, uint32_t tapCount);
/* The FIR's impulse response over `length` samples (the taps, zero-padded or cut), or with cumulative != 0 its running
 * sum (the step response). */
int32_t n60_eq_fir_response(const float *taps, uint32_t tapCount, uint32_t length, int32_t cumulative, double *out);

/* Headroom prediction (E27 S3a rule): the largest steady-state sine gain of the EQ over a 1/48-octave grid from 20 Hz
 * to 0.49 fs plus every band centre in that range, in that order (the first maximum wins).
 *  LINKED: |H| of lane 0. INDEPENDENT: the larger of |H| of lanes 0 and 1.
 *  MID_SIDE (lanes 0 = mid, 1 = side; M = (L + R) / 2, S = (L - R) / 2): each output is
 *    (H_M + H_S) / 2 a + (H_M - H_S) / 2 b for unit sines a, b of any phase, so the worst case is
 *    (|H_M + H_S| + |H_M - H_S|) / 2.
 *  Each group lane multiplies the session gain: total = max(gain, gain |H_group|) over groups.
 * A sine prediction, not an inter-sample-peak bound. result gets 20 log10 of the peak and its frequency, or 0 dB and
 * 0 Hz when no grid point exists or the peak is not finite and positive. */
#define N60_EQ_HEADROOM_LINKED 0u
#define N60_EQ_HEADROOM_INDEPENDENT 1u
#define N60_EQ_HEADROOM_MID_SIDE 2u
#define N60_EQ_HEADROOM_POINTS_PER_OCTAVE 48.0
#define N60_EQ_HEADROOM_LOWEST_HZ 20.0
typedef struct n60_eq_headroom_lane {
    const double *sections; /* sectionCount x 5 */
    uint32_t sectionCount;
    uint32_t reserved;
} n60_eq_headroom_lane;
typedef struct n60_eq_headroom_problem {
    uint32_t structSize;  /* sizeof(n60_eq_headroom_problem) */
    uint32_t channelMode; /* N60_EQ_HEADROOM_* */
    double sampleRate;
    n60_eq_headroom_lane lanes[2]; /* lane 1 unused when LINKED */
    const n60_eq_headroom_lane *groups;
    uint32_t groupCount;
    uint32_t bandCentreCount;
    const double *bandCentres;
} n60_eq_headroom_problem;
typedef struct n60_eq_headroom_result {
    uint32_t structSize; /* sizeof(n60_eq_headroom_result) */
    uint32_t reserved;
    double peakGainDb;
    double frequencyHz;
} n60_eq_headroom_result;
int32_t n60_eq_headroom_predict(const n60_eq_headroom_problem *problem, n60_eq_headroom_result *result);
/* The prediction grid: writes min(capacity, total) frequencies to `out` (may be NULL to size) and returns the total;
 * 0 for an invalid rate or a rate whose 0.49 fs is at or below 20 Hz. */
uint32_t n60_eq_headroom_grid(double sampleRate, const double *bandCentres, uint32_t centreCount, double *out,
                              uint32_t capacity);

/* E21 S15 part 3c (G102): the A/B comparison's pink-noise loudness match and the analysis views' display helpers, moved
 * from the shell's EQComparison.swift and EQFilterAnalysis.swift. Functions only (no graph ABI bump, no struct change);
 * control plane, no allocation, deterministic.
 *
 * Loudness match: the K-weighted (ITU-R BS.1770-4, the shelf and RLB high-pass as the loudness meter designs them) power
 * of pink noise through the EQ. The grid is log-spaced at N60_EQ_LOUDNESS_MATCH_POINTS_PER_OCTAVE from 20 Hz to the
 * lower of 20 kHz and 0.49 fs (ceil(log2(upper / 20) x 24) + 1 points, each min(upper, 20 x 2^(i / 24))); the pink 1/f
 * weight is flat in log frequency, so each point adds K(f) times the mean of |H_lane(f)|^2 over the lanes. A lane with
 * no sections is flat (a bypassed EQ). Only ratios mean anything. Returns 0 for a rate that is not finite and positive,
 * an upper edge at or below 20 Hz, no lanes, or a NULL pointer. */
#define N60_EQ_LOUDNESS_MATCH_POINTS_PER_OCTAVE 24.0
#define N60_EQ_LOUDNESS_MATCH_LOWEST_HZ 20.0
#define N60_EQ_LOUDNESS_MATCH_HIGHEST_HZ 20000.0
double n60_eq_loudness_match_power(const n60_eq_headroom_lane *lanes, uint32_t laneCount, double sampleRate);
/* 10 log10(powerA / powerB), positive when A is louder; 0 when either power is not finite and positive. */
double n60_eq_loudness_match_difference_db(double powerA, double powerB);
/* The K-weighting power response |H_shelf H_hp|^2 at `hz` for `sampleRate` (0 for an invalid rate). */
double n60_eq_kweighting_power(double sampleRate, double hz);
/* `count` log-spaced frequencies from `lower` to `upper` inclusive: lower x exp(ln(upper / lower) i / (count - 1)).
 * Writes `lower` alone and returns 1 when count < 2 or the range is not positive and increasing; returns 0 (writes
 * nothing) for a NULL `out` or count 0; otherwise returns count. */
uint32_t n60_eq_display_log_grid(double lower, double upper, uint32_t count, double *out);
/* Decimates `length` samples to min(max(points, 2), length) display points (fewer when length < 2): point p covers
 * [p L / P, max(lo + 1, (p + 1) L / P)) and keeps the first sample of largest magnitude in it. `outFirstIndex` (may be
 * NULL) gets each point's first sample index. Returns the number of points written, 0 for a NULL pointer or length 0.
 * `outValues` and `outFirstIndex` need room for min(max(points, 2), length) entries. */
uint32_t n60_eq_display_peak_decimate(const double *samples, uint64_t length, uint32_t points, double *outValues,
                                      uint64_t *outFirstIndex);

/* E21 S15 part 3g (G107): one core response for the routing editor, the boost guard, the crossover alignment and the
 * headphone pages (no graph ABI bump: functions and three new structs, no existing layout change). Replaces the five
 * Swift biquad response copies. Control plane only (main or worker thread), never the audio callback. Sources: the RBJ
 * Audio EQ Cookbook designs the stage runs (n60_eq_design_section), the response of a rational H(z) on the unit circle,
 * and the Linkwitz transform (Linkwitz 1980) evaluated in the analog domain at the bilinear pre-warped frequency
 * W = 2 fs tan(pi f / fs), which equals the digital response of the pre-warped bilinear design exactly and stays
 * accurate at 384 kHz. Deterministic (fixed evaluation order); nothing allocates except n60_eq_fit_peq (see there). */
typedef struct n60_eq_band_spec {
    uint32_t type;      /* N60BiquadFilterType (0..8, or a matched type 16..24) */
    uint32_t flags;     /* N60_EQ_BAND_SKIP: the band contributes nothing (a disabled band) */
    double frequencyHz;
    double gainDb;
    double q;
} n60_eq_band_spec;
#define N60_EQ_BAND_SKIP 1u
/* Options for n60_eq_bands_response. */
#define N60_EQ_BANDS_FLOAT 1u  /* round each design to float, the coefficients a float biquad stage runs */
#define N60_EQ_BANDS_STRICT 2u /* fail (return 0) when a band's design is refused, a frequency is outside (0, fs / 2),
                                  or a band's |N|^2 or |D|^2 is at or below 1e-24 or not finite at a frequency; without
                                  it a refused band is unity and the magnitude is floored at 1e-12 (-240 dB) */
/* The cascade of `bands` at each frequency: outRe and outIm the complex product (either may be NULL), outDb the sum of
 * each band's 10 log10(|N|^2 / |D|^2) (may be NULL). Returns 1, or 0 for a NULL bands with bandCount > 0, NULL
 * frequencies with count > 0, a rate that is not finite and positive, or a STRICT failure. */
int32_t n60_eq_bands_response(const n60_eq_band_spec *bands, uint32_t bandCount, double sampleRate, uint32_t options,
                              const double *frequencies, uint32_t count, double *outRe, double *outIm, double *outDb);
/* The Linkwitz transform (s^2 + (w0/q0) s + w0^2) / (s^2 + (wp/qp) s + wp^2) at s = jW, all three pre-warped; outDb is
 * 20 log10 of the magnitude floored at 1e-12. A frequency outside (0, fs / 2) reads 1 + 0j (0 dB). Returns 1, or 0 when
 * f0, fp, q0 or qp is not finite and positive, f0 or fp is at or above fs / 2, or a needed pointer is NULL. */
int32_t n60_eq_linkwitz_response(double sampleRate, double f0Hz, double q0, double fpHz, double qp,
                                 const double *frequencies, uint32_t count, double *outRe, double *outIm, double *outDb);
/* An FIR's complex response with `delayFrames` taken out (H(f) e^{+j w delay}), by direct evaluation in double with a
 * rotating phasor: about tapCount operations a point. A frequency at or below 0 (or not finite) reads 1 + 0j. Returns 1,
 * or 0 for NULL pointers, tapCount 0, a delay that is not finite or a rate that is not finite and positive. */
int32_t n60_eq_fir_delayed_response(const float *taps, uint32_t tapCount, double sampleRate, double delayFrames,
                                    const double *frequencies, uint32_t count, double *outRe, double *outIm);
/* The index of the first tap of largest magnitude (an imported FIR's declared delay); 0 for NULL or tapCount 0. */
uint32_t n60_eq_fir_peak_index(const float *taps, uint32_t tapCount);

/* One loudspeaker way for n60_eq_ways_response: crossover filters, driver EQ, Linkwitz transform, imported FIR and trim. */
typedef struct n60_eq_way_spec {
    uint32_t structSize;            /* sizeof(n60_eq_way_spec); the array stride is the caller's sizeof, so this struct is frozen */
    uint32_t flags;                 /* N60_EQ_WAY_* */
    const double *filterSections;   /* filterSectionCount x 5 (b0, b1, b2, a1, a2; a0 = 1): high- and low-pass */
    uint32_t filterSectionCount;
    uint32_t bandCount;
    const n60_eq_band_spec *bands;  /* driver EQ in double; a band the design refuses counts as unity */
    double linkwitz[4];             /* f0 Hz, q0, fp Hz, qp; read with N60_EQ_WAY_LINKWITZ, unity when invalid */
    const double *firRe;            /* the imported FIR's response at each frequency, or NULL for none */
    const double *firIm;
    double gainDb;                  /* trim */
} n60_eq_way_spec;
#define N60_EQ_WAY_FILTERS_ZERO_PHASE 1u /* a linear-phase way: the filters' magnitude with zero phase */
#define N60_EQ_WAY_INVERT 2u             /* polarity inverted */
#define N60_EQ_WAY_LINKWITZ 4u           /* the way has a Linkwitz transform */
/* The complex sum of `ways` at each frequency (wayCount 1 gives one way's response). Each way is filters (as magnitude
 * when ZERO_PHASE) x bands x Linkwitz x FIR x 10^(gainDb / 20) x (-1 when INVERT). Returns 1, or 0 for a NULL pointer,
 * a short structSize, filterSectionCount above 64, or a rate that is not finite and positive. */
int32_t n60_eq_ways_response(const n60_eq_way_spec *ways, uint32_t wayCount, double sampleRate,
                             const double *frequencies, uint32_t count, double *outRe, double *outIm);
/* 20 log10(max(|re + j im|, floorMagnitude)) for each point. Returns 1, or 0 for a NULL pointer or a floor that is
 * not finite and positive. */
int32_t n60_eq_complex_db(const double *re, const double *im, uint32_t count, double floorMagnitude, double *outDb);
/* The index of the first largest a[i] + b[i] (b may be NULL) over the points with lowHz <= grid[i] and grid[i] <= highHz
 * (grid[i] < highHz when highInclusive is 0); *outPeak (may be NULL) gets that value. Non-finite sums are skipped. -1 when no point is in range or count is above
 * INT32_MAX. */
int32_t n60_eq_grid_peak(const double *grid, const double *a, const double *b, uint32_t count, double lowHz,
                         double highHz, int32_t highInclusive, double *outPeak);
/* Level-matches `curve` to `reference` by one offset: the mean of reference - curve over the points with
 * lowHz <= grid[i] <= highHz and reference[i] > referenceFloor. outShifted = curve + offset; *outMaxDeviation the largest
 * |reference - shifted| over those points. With no such point outShifted = curve and the deviation is 0. Returns 1, or 0
 * for a NULL pointer. */
int32_t n60_eq_level_fit_curve(const double *curve, const double *reference, const double *grid, uint32_t count,
                               double lowHz, double highHz, double referenceFloor, double *outShifted,
                               double *outMaxDeviation);

/* E21 S15 part 3g (G107): the greedy parametric-EQ fit of the headphone pages (HeadphoneAutoFitter and the research
 * library's HeadphoneModelCorrectionDesigner). desired = target (+ the mean target-to-response offset over 250 Hz to
 * 2.5 kHz with ALIGN_TARGET) - response; RMSE weights 1 at or below fitUpperHz and 0 above. Each round tries a peaking
 * band at each of the 12 weighted points of largest |residual| (ties by index) with Q 0.5, 1 and 2 and the residual as
 * gain, and with SHELVES a 105 Hz low shelf (Q 0.7, the mean residual at or below 150 Hz) and, when fitUpperHz > 8 kHz,
 * a 10 kHz high shelf (the mean weighted residual at or above 8 kHz); candidates at or above candidateTopHz are skipped.
 * Gains clamp to [minGainDb, limit], limit = maxBoostHighDb for a high shelf or above highBoostAboveHz, else maxBoostDb.
 * The candidate of lowest RMSE wins when it beats the current RMSE by more than improvementDb; rounds stop at maxBands
 * or when none does. Then refinementSweeps coordinate sweeps over the bands: frequency x and / 2^(1/12), Q one step up
 * and down the ladder 0.5, 0.7, 1, 1.4, 2, 2.8, 4 (from the nearest rung), gain +/- 0.25 dB (repeated up to 16 times
 * while it helps); a move is kept when the RMSE drops by more than 1e-9 and the band stays in [20 Hz, candidateTopHz).
 * Bands are evaluated in double (float with FLOAT); a band the design refuses at any point is not a candidate.
 * Off-thread design maths: allocates scratch (nothrow), never throws, single-threaded, deterministic. */
#define N60_EQ_FIT_MAX_BANDS 16u
#define N60_EQ_FIT_MAX_POINTS 8192u
#define N60_EQ_FIT_MAX_SWEEPS 64u /* refinementSweeps above this is refused */
#define N60_EQ_FIT_ALIGN_TARGET 1u
#define N60_EQ_FIT_SHELVES 2u
#define N60_EQ_FIT_FLOAT 4u
typedef struct n60_eq_fit_options {
    uint32_t structSize;       /* sizeof(n60_eq_fit_options) */
    uint32_t flags;            /* N60_EQ_FIT_* */
    uint32_t maxBands;         /* 1..N60_EQ_FIT_MAX_BANDS */
    uint32_t refinementSweeps; /* 0 for greedy only */
    double fitUpperHz;
    double candidateTopHz;
    double improvementDb;
    double minGainDb;
    double maxBoostDb;
    double maxBoostHighDb;
    double highBoostAboveHz;
} n60_eq_fit_options;
typedef struct n60_eq_fit_result {
    uint32_t structSize;  /* sizeof(n60_eq_fit_result) */
    uint32_t bandCount;
    n60_eq_band_spec bands[N60_EQ_FIT_MAX_BANDS]; /* in the order they were chosen */
    double rmseBeforeDb;
    double rmseAfterDb;
    double worstRegressionDb; /* the largest |residual| - |desired| over the weighted points (0 with none) */
} n60_eq_fit_result;
/* Returns 1, or 0 for a NULL pointer, count 0 or above N60_EQ_FIT_MAX_POINTS, a short structSize, maxBands outside
 * 1..16, refinementSweeps above N60_EQ_FIT_MAX_SWEEPS, a rate that is not finite and positive, a non-finite frequency,
 * response or target, a NaN option (the Hz limits may be +inf) or non-finite gain limits, or a failed scratch
 * allocation. Candidates are evaluated strictly, so a grid point at or above fs / 2 leaves 0 bands (the result is
 * still 1); callers keep their grids below 0.45 fs. */
int32_t n60_eq_fit_peq(const double *frequencies, const double *response, const double *target, uint32_t count,
                       double sampleRate, const n60_eq_fit_options *options, n60_eq_fit_result *result);

/* Control thread. Validates desc and allocates everything the graph will ever need.
 * On success *outGraph owns it; on failure *outGraph is NULL (when outGraph itself
 * is valid). The rate and channel counts are fixed for the life of the handle. */
n60_status n60_graph_build(const n60_graph_desc *desc, n60_graph **outGraph);

/* Realtime thread only (the thread that calls n60_graph_process; bounded copies, no allocation). Copies the
 * denoiser profile of the live graph into *out: the DENOISER stage's, or the one kept while the stage is absent.
 * Returns 1 when there is one, 0 when not (then *out is untouched). */
int n60_graph_denoiser_export(n60_graph *graph, n60_denoiser_state *out);

/* The realtime effect of n60_graph_process and n60_graph_invalidate_history (see n60_graph_process). */
#if defined(__cplusplus) && defined(__clang__) && defined(__has_cpp_attribute)
#if __has_cpp_attribute(clang::nonblocking)
#define N60_GRAPH_PROCESS_EFFECTS noexcept [[clang::nonblocking]]
#endif
#endif
/* E20 S10 part 7: a C caller (the bridge) sees the same effect as __attribute__((nonblocking)), so its own callbacks
 * can be checked with -Wfunction-effects. */
#if !defined(__cplusplus) && defined(__clang__) && defined(__has_attribute)
#if __has_attribute(nonblocking)
#define N60_GRAPH_PROCESS_EFFECTS __attribute__((nonblocking))
#endif
#endif
#ifndef N60_GRAPH_PROCESS_EFFECTS
#define N60_GRAPH_PROCESS_EFFECTS
#endif

/* ABI v10 (E6 S8d). Realtime thread only. Drops the input history of every FIR / ROOM_FIR / SPEAKER_IR stage of the
 * live graph (and the incoming and waiting snapshots of a rebuild) in O(1): the stages restart from silence the next time they run, so a
 * graph that was not rendering does not replay stale audio when it takes over. Nothing is cleared or allocated here. */
void n60_graph_invalidate_history(n60_graph *graph) N60_GRAPH_PROCESS_EFFECTS;

/* ABI v10. Realtime thread only. Input frames the FIR stages of the live, incoming and waiting snapshots need to be fully warm (longest taps plus
 * one 256-frame partition; 0 when there is none). A host that renders the graph silently before it takes over should
 * warm it at least this long. */
uint32_t n60_graph_history_frames(n60_graph *graph);

/* Realtime thread only. `in` must come from a denoiser export (the counters and arrays are trusted, not
 * range-checked). Makes `in` the graph's profile (stage or parked, and the incoming snapshot of a
 * rebuild). fftSize 0 clears it. A state of another FFT size than the stage's is dropped. */
void n60_graph_denoiser_import(n60_graph *graph, const n60_denoiser_state *in);

/* Control thread. Builds a new topology snapshot (stages, order, parameters) and
 * publishes it for the realtime thread. desc must repeat the handle's sampleRate,
 * maxBlockFrames and channel counts (those need a new graph). On any failure the
 * live graph is untouched. Returns N60_STATUS_QUEUE_FULL if too many retired
 * snapshots await n60_graph_collect. A snapshot published twice before the
 * realtime thread runs supersedes the first, which is freed without ever rendering.
 * The new snapshot has fresh state (filters, delays, meters, gain at its target). Since
 * ABI v5 it is not swapped in cold: the realtime thread renders it next to the live one
 * (silent warm-up long enough to fill its latency), then crossfades live -> new with an
 * equal-power law (or the linear law, which keeps correlated signals at constant gain, when
 * n60_rebuild_options.reserved asks for it) over the fade length (default 20 ms; see n60_rebuild_options). Both
 * graphs run during the rebuild, and the next publish waits until it finishes. Live ANC
 * injection is muted in both instances for the whole rebuild and stays muted until the
 * host posts a new re-arm revision. Parameter records posted before a publish
 * are dropped at adoption: repeat them in the new descriptor. */
n60_status n60_graph_publish(n60_graph *graph, const n60_graph_desc *desc);

/* E23 S6 (G11; append-only, no ABI bump). The two halves of n60_graph_publish, so the expensive half (validation, stage
 * design, FIR partitioning and arena layout) can run on any thread while the graph keeps rendering.
 *
 * n60_graph_prepare: any thread, needs no graph and touches no graph state, so several may run at once. Validates `desc`
 * exactly as n60_graph_publish does (ABI and struct size, stage checks) and builds the snapshot. On N60_STATUS_OK
 * *outPrepared owns the snapshot; on any error it is set to NULL.
 *
 * n60_graph_publish_prepared: control thread (the same thread rules as n60_graph_publish). Queues the prepared snapshot
 * exactly as n60_graph_publish would have queued the same description now: it is stamped with the graph's next epoch,
 * rebuild fade length and fade law (n60_rebuild_options at this call, not at prepare). Rendering is bit-identical to
 * n60_graph_publish(desc). On N60_STATUS_OK the graph takes ownership and `prepared` must not be used again. On any error
 * (N60_STATUS_BAD_ARGUMENT for a different rate, block size or channel count than the graph's; N60_STATUS_QUEUE_FULL as
 * n60_graph_publish) nothing changes and the caller still owns `prepared`: retry or free it.
 *
 * n60_graph_prepared_free: any thread; frees a prepared snapshot that was never published. NULL is a no-op. */
typedef struct n60_graph_prepared n60_graph_prepared; /* opaque */
n60_status n60_graph_prepare(const n60_graph_desc *desc, n60_graph_prepared **outPrepared);
n60_status n60_graph_publish_prepared(n60_graph *graph, n60_graph_prepared *prepared);
void n60_graph_prepared_free(n60_graph_prepared *prepared);

/* E23 S6b (G96; append-only, no ABI bump). Any thread, no graph needed, allocates nothing. Runs the checks
 * n60_graph_prepare runs before it builds (ABI and struct size, rate, block size, channel counts, every stage check, the
 * arena size limit) and returns the status prepare would return for them, without designing or allocating any stage.
 * A host calls it before it commits an edit whose build it then runs on another thread, so a refused description fails
 * on the caller. N60_STATUS_OK does not promise that the build succeeds: allocation failure (OUT_OF_MEMORY) is found only while
 * building. */
n60_status n60_graph_validate(const n60_graph_desc *desc);

/* ABI v5 rebuild policy. fadeMs: crossfade length for later publishes, 0..500, default 20; 0 swaps
 * instantly (not click-free, and without the silent warm-up, so a new or changed FIR is heard partially built).
 * cpuBudgetPercent: 0 = off (default); otherwise a rebuild is refused,
 * and the live graph kept, when the measured cost of rendering both graphs during the warm-up exceeds
 * this percent of real time. */
typedef struct n60_rebuild_options {
    uint32_t structSize; /* sizeof(n60_rebuild_options) */
    float fadeMs;
    float cpuBudgetPercent;
    uint32_t reserved;   /* fade law of the later publishes. 0 = equal-power (default). 1 (E27 S3b) = linear, for old and
                            new graphs that carry the same signal (EQ bypass, A/B, audition). 2 (E38 S27 part 4) =
                            linear when the live and the new graph delay every lane by the same number of frames,
                            otherwise equal-power; the graph compares them when it takes the snapshot. Other values are
                            refused. The law describes the step from the description published before. When that one
                            was never heard (superseded, refused or cancelled) the weakest law since the live graph
                            applies: equal-power if any step asked for it, then the delay comparison if any did. */
} n60_rebuild_options;

n60_status n60_graph_set_rebuild_options(n60_graph *graph, const n60_rebuild_options *options);

/* Rebuild progress. state: 0 idle, 1 warming, 2 fading. lastResult: 0 none, 1 completed, 2 refused for
 * CPU budget, 3 cancelled because the new graph produced non-finite output; in cases 2 and 3 the live
 * graph kept running. ancStagesHeld: ANC injection stages muted by the last rebuild (they stay muted
 * until a new re-arm revision, ANC_INJECT params[3], is posted after the rebuild is idle; revisions
 * posted during a rebuild are ignored; a 3-parameter ANC_INJECT has no revision and so stays muted after
 * any rebuild). Known limits: records posted against a snapshot that is then refused or cancelled are
 * dropped and counted; a mid-fade cancel returns to the old graph at once (not crossfaded); the incoming
 * graph's latency is not compensated during the fade; the CPU budget reads steady_clock once per warm-up
 * block (the one clock read on the callback path, a documented exception). The caller sets structSize
 * before the call. */
typedef struct n60_rebuild_status {
    uint32_t structSize; /* sizeof(n60_rebuild_status) */
    uint32_t state;
    uint32_t lastResult;
    uint32_t ancStagesHeld;
    uint64_t completed;
    uint64_t refused;
    uint64_t cancelled;
    float lastWarmupCpuPercent; /* measured at the end of the last budgeted warm-up, else 0 */
    uint32_t reserved;
} n60_rebuild_status;

n60_status n60_graph_get_rebuild_status(const n60_graph *graph, n60_rebuild_status *outStatus);

/* Control thread. Frees snapshots the realtime thread has retired. Returns how many. */
uint32_t n60_graph_collect(n60_graph *graph);

/* Realtime thread. in[c] / out[c] each point at `frames` floats; in has
 * inputChannels entries and out has outputChannels entries. In-place use (in[c]
 * == out[c]) is allowed. frames == 0 is a no-op. Channel c is copied to lane c;
 * output channels with no input are written with silence; then the stages run in
 * place on the output buffers. Buffers of different channels must not overlap.
 * Callers must not pass NULL pointers.
 * E20 S2: C++ callers with clang function effects see it as noexcept and nonblocking (verified in the core build).
 * The call runs with subnormal flush-to-zero set and restores the caller's floating-point mode on return. */
n60_status n60_graph_process(n60_graph *graph, const float *const *in, float *const *out, uint32_t frames) N60_GRAPH_PROCESS_EFFECTS;

/* One parameter target for a stage (latest wins, coalesced at block start).
 * Live parameters: see each stage kind (GAIN params[0] linear 0..10000, DELAY params[0] frames rounded
 * 0..capacityFrames, PEQ every section parameter, ...). Edits are ramped or crossfaded inside the stage
 * (5 ms) and never reset state. Anything that needs a new topology returns N60_STATUS_UNSUPPORTED;
 * publish a new snapshot instead.
 * A batch is validated whole and applied all or nothing. Unknown stage ids or
 * indexes are N60_STATUS_BAD_ARGUMENT. Records are tagged with the newest
 * published epoch; the realtime thread drops records older than the snapshot it
 * renders, so a publish never inherits an earlier snapshot's pending edits. */
typedef struct n60_param_record {
    uint32_t stageId;
    uint32_t paramIndex;
    float value;
    uint32_t reserved; /* must be 0 */
} n60_param_record;

n60_status n60_graph_post_params(n60_graph *graph, const n60_param_record *records, uint32_t count);

/* Control thread. Reads a meter stage of the newest published snapshot: peak is the
 * largest absolute sample since the previous read (and is reset by this call), rms
 * is the RMS of the most recent block. Both are 0 until the realtime thread has
 * rendered that snapshot. ABI v72 (E38 G192, G196): peaks and counts carry on while one snapshot replaces another (same stage
 * id, kind and lane). From the publish on, a read returns what the replaced snapshot gathered as well; during the warm-up that
 * is all, during the fade a peak is the larger of the two and a count is not added up twice. So, with the limits below, each
 * peak, over-range sample and hard-limit event is returned once, whether the replacement completes, is refused or is
 * cancelled. The same holds for n60_graph_read_over_range and for the true peaks, deepest reductions and hard-limit events of
 * PROTECTION stages in n60_graph_read_dynamics. When the two snapshots differ in latency, a peak that both play is heard twice
 * and may be read twice; counts are not. Known limits of the counts: when the two also sound different, a few may be missed or
 * added in the change-over; and after two changes of the latency in quick succession, with clipping bursts a few to about
 * 30 ms apart, the counts can be up to one burst too low. rms and the values
 * "at the end of the last block" are the newest snapshot's alone. */
n60_status n60_graph_read_meter(n60_graph *graph, uint32_t stageId, uint32_t lane, float *peak, float *rms);

/* ===== ABI v8 (E6 S8c): dynamics, true-peak and over-range readbacks ===========================
 * Same pattern as n60_graph_read_meter: control thread only, reads the newest published snapshot,
 * non-blocking (relaxed atomics written by the realtime thread), and peaks, reductions and counts
 * are reset by the read. All values are 0 until the realtime thread has rendered that snapshot. */
typedef struct n60_dynamics_readback {
    uint32_t structSize;      /* sizeof(n60_dynamics_readback) as seen by the caller */
    uint32_t kind;            /* the stage's canonical kind: COMPRESSOR (also CORE_DYNAMICS), EXPANDER or PROTECTION */
    float grMaxDb;            /* deepest gain reduction (>= 0 dB) since the previous read; reset by the read */
    float grNowDb;            /* reduction at the end of the most recently rendered block (not reset) */
    float inTruePeak;         /* PROTECTION: largest |x| at the oversampled input of the limiter (factor 1 = sample peak), linear, since the previous read */
    float outTruePeak;        /* PROTECTION: the same after the limiter (factor 1 = sample peak) */
    uint32_t guardActive;     /* PROTECTION: 1 when the limiter runs with oversampling or the true-peak guard is on (E32 G10: with the sound fixes the guard runs at 1x from 176.4 kHz, and still reads 1) */
    uint32_t reserved;        /* PROTECTION (ABI v43): safety-clamp events since the previous read, reset by the read; 0 for the other kinds */
    float effectiveReleaseMs; /* PROTECTION (ABI v46): the limiter's effective release time (ms) at the end of the last block while auto release is on; 0 otherwise and for the other kinds (not reset by the read) */
    float boostNowDb;         /* COMPRESSOR in upward mode (ABI v66, E38 S32): the lift (>= 0 dB, make-up not included) at the end of the last block; 0 otherwise (not reset) */
    float boostMaxDb;         /* the largest lift (>= 0 dB) since the previous read; reset by the read; 0 outside upward mode */
    /* ABI v68 (E38 S46): PROTECTION; the rider values are 0 without the v12 parameters, and all five are 0 for the other kinds. */
    float riderNowDb;         /* attenuation (>= 0 dB) the gain rider applies ahead of the limiter at the end of the last block (not reset) */
    float riderMaxDb;         /* its largest value since the previous read; reset by the read */
    float sustainedNowDb;     /* the limiter's sustained reduction (>= 0 dB, 1 s follower) at the end of the last block (not reset) */
    float inTruePeakPreRider; /* PROTECTION: inTruePeak with the rider's attenuation taken out again (each block's peak raised by the most the rider took in that block), linear; equals inTruePeak while the rider is idle; reset by the read */
    float sustainedPreRiderDb; /* what sustainedNowDb would be without the rider: the limiter's gain followed on the same programme with the rider's attenuation taken out (never below sustainedNowDb; E38 G184); equals sustainedNowDb while the rider is idle (not reset) */
} n60_dynamics_readback;
/* A caller whose structSize is the v65 size (offsetof(n60_dynamics_readback, boostNowDb)) or the v66 size (offsetof(n60_dynamics_readback,
 * riderNowDb)) is still accepted and reads as before; the later fields are then not written. */

/* Reads a COMPRESSOR, CORE_DYNAMICS, EXPANDER or PROTECTION stage for one output lane. A linked group
 * reports its shared gain reduction on every lane it covers; the protection limiter is linked across its
 * lanes, so grMaxDb and grNowDb are the same for all of them while the true peaks are per lane. Gain
 * reduction is max(0, -gain dB) with the stage's make-up gain included, as in the stereo kernel.
 * BAD_ARGUMENT for another kind of stage or a lane the stage does not cover; ABI_MISMATCH on structSize. */
n60_status n60_graph_read_dynamics(n60_graph *graph, uint32_t stageId, uint32_t lane, n60_dynamics_readback *out);

/* ABI v22 (E6 S12a): the mains hum detector of a CLEANUP stage. Control thread, newest published snapshot, relaxed reads.
 * frequencyHz is the last completed window's refined peak (0 until the first window completes, or while the detector is
 * off), confidence is prominence x tone-energy fraction in 0..1 (0 below -78 dBFS). BAD_ARGUMENT for another kind of
 * stage; ABI_MISMATCH on structSize. */
typedef struct n60_mains_readback {
    uint32_t structSize;      /* sizeof(n60_mains_readback) as seen by the caller */
    float frequencyHz;
    float confidence;
    uint32_t windows;         /* ABI v71 (was reserved, 0): one-second windows finished since the detector was switched on, so a caller can tell a new result from one it has seen (wraps; carried over a rebuild) */
} n60_mains_readback;
n60_status n60_graph_read_mains(n60_graph *graph, uint32_t stageId, n60_mains_readback *out);

/* ABI v71 (E38 G191): follows a mains hum that drifts, from the readings of n60_graph_read_mains. Control thread; plain state
 * owned by the caller, no graph needed, no allocation, no clock (it counts finished windows), any rate. Zero the struct and set
 * structSize to start, or to start again.
 *
 * Mains drifts slowly around one frequency; a bass note steps to its own pitch and ends. So a reading counts only when it comes
 * from a new window, has a confidence of 0.70 or more and lies within 0.55 Hz of the frequency the notch had when tracking began
 * (or when anything but this tracker last moved the notch; the nearest notes to 50 and 60 Hz are 0.61 Hz away or more, at
 * A = 432 and 440 Hz). Any other new reading ends the run. The notch moves when three counted readings in a row agree within
 * 0.1 Hz and their mean is 0.03 Hz or more from it; six in a row when the mean is more than 0.25 Hz from it. */
typedef struct n60_mains_tracker {
    uint32_t structSize;      /* sizeof(n60_mains_tracker) as seen by the caller */
    uint32_t started;         /* the rest is the tracker's own */
    uint32_t lastWindow;
    uint32_t run;             /* counted readings in a row, at most 6 */
    double notchHz;           /* the notch as this tracker last saw or set it */
    double anchorHz;          /* the frequency it may not leave by more than 0.55 Hz */
    double readings[6];       /* the newest last */
} n60_mains_tracker;
/* `notchHz` is where the notch is now (40..70). `*retuneHz` is where it should go, or 0 to leave it. BAD_ARGUMENT for a null
 * pointer or a frequency out of range; ABI_MISMATCH on structSize. */
n60_status n60_mains_tracker_update(n60_mains_tracker *tracker, const n60_mains_readback *reading, double notchHz, double *retuneHz);

/* ABI v70 (E38 S48): what a DENOISER stage does now. Control thread, newest published snapshot, relaxed reads; nothing is
 * reset by a read. The profile values are as of the last block, the levels and suppression as of the last spectral frame.
 * A rebuild that keeps the FFT size goes on from the readings of the graph it replaces. meanSuppressionDb is weighted by the
 * power in each bin, maxSuppressionDb is the bin reduced most; both are 0 while the stage is shed. BAD_ARGUMENT for another
 * kind of stage; ABI_MISMATCH on structSize. */
typedef struct n60_denoiser_readback {
    uint32_t structSize;            /* sizeof(n60_denoiser_readback) as seen by the caller */
    uint32_t fftSize;
    uint32_t hopSize;
    uint32_t latencyFrames;
    uint32_t profileReady;          /* 0/1: learned or captured, so the stage reduces noise */
    uint32_t capturedProfile;       /* 0/1 */
    uint32_t captureActive;         /* 0/1 */
    float captureProgress;          /* 0..1; 1 with a captured profile */
    float estimatedNoiseDbfs;       /* of the profile; -120 until one is ready */
    float meanSuppressionDb;        /* positive = reduction */
    float maxSuppressionDb;
    uint32_t framesProcessed;       /* spectral frames, wraps */
} n60_denoiser_readback;
n60_status n60_graph_read_denoiser(n60_graph *graph, uint32_t stageId, n60_denoiser_readback *out);

/* ABI v70 (E38 S48): the state of a PAUSE_GATE stage at the end of the last block. Same rules. */
typedef struct n60_gate_readback {
    uint32_t structSize;            /* sizeof(n60_gate_readback) as seen by the caller */
    float gain;                     /* linear, 1 = fully open */
    uint32_t open;                  /* 0/1: the gate's decision; the gain follows over the fade times */
    uint32_t reserved;
} n60_gate_readback;
n60_status n60_graph_read_gate(n60_graph *graph, uint32_t stageId, n60_gate_readback *out);

/* ABI v24 (E6 S12c): the telemetry of a LOUDNESS stage as of the last block. Control thread, newest published snapshot,
 * relaxed reads. BAD_ARGUMENT for another kind of stage; ABI_MISMATCH on structSize. */
typedef struct n60_loudness_readback {
    uint32_t structSize;            /* sizeof(n60_loudness_readback) as seen by the caller */
    float shortTermLufs;            /* K-weighted 3 s loudness */
    float matchGainDb;
    float contourScale;             /* contour mix 0..1 */
    float lowCompensationDb;
    float highCompensationDb;
    float estimatedPhons;
    float dialogueProgramDbfs;
    float dialogueBandDbfs;
    float dialogueGapDb;
    float dialogueVoiceConfidence;
    float dialogueBoostDb;
    uint32_t reserved;
} n60_loudness_readback;
n60_status n60_graph_read_loudness(n60_graph *graph, uint32_t stageId, n60_loudness_readback *out);

/* ABI v25 (E6 S12d): per-band gain reduction of a MULTIBAND stage (dB, positive = reduction). grMaxDb is the peak since
 * the previous read (reset by the read); grNowDb is the value at the end of the last block. Control thread, newest
 * published snapshot. BAD_ARGUMENT for another kind of stage; ABI_MISMATCH on structSize. */
typedef struct n60_multiband_readback {
    uint32_t structSize;            /* sizeof(n60_multiband_readback) as seen by the caller */
    float grMaxDb[5];               /* bands 0..4, lowest first; bands at or above bandCount read 0 (ABI v42: five slots) */
    float grNowDb[5];
    uint32_t bandCount;             /* ABI v42: the stage's band count, 3 for the older blocks */
} n60_multiband_readback;
n60_status n60_graph_read_multiband(n60_graph *graph, uint32_t stageId, n60_multiband_readback *out);

/* ABI v62 (E38 S13; since v65 a DYN_RESTORE_HPR stage, the gain engine being retired): the state of a dynamics restore stage. liftNowDb is each band's gain change at the end of the last block (lift plus
 * soften, dB, negative while Soften turns onsets down; the lane of the largest size), liftMaxDb the largest lift since the
 * previous read (reset by the read; 0 while only softening). ceilingNowDb is the safety
 * ceiling's reduction of the lift in the last block and ceilingMaxDb its peak since the previous read (dB, positive = the
 * lift was cut; 0 = untouched). averageLiftDb is a 3 s power-weighted mean of the output against the all-pass input
 * (10 log10 of the mean-square ratio over the group, 0 in silence), for the content A/B loudness match. latencyFrames is L.
 * Control thread, newest published snapshot; relaxed reads.
 * BAD_ARGUMENT for a null pointer, an unknown id or another kind; ABI_MISMATCH on structSize. */
typedef struct n60_restore_readback {
    uint32_t structSize;            /* sizeof(n60_restore_readback) as seen by the caller */
    float liftNowDb[3];
    float liftMaxDb[3];
    float ceilingNowDb;
    float ceilingMaxDb;
    float averageLiftDb;
    uint32_t latencyFrames;
    /* ABI v64 (E38 S18), appended. engineKind is 1 (the HPR engine; 0 was the gain engine, retired in v65): contrastGainDb
     * is its Contrast gain at the end of the last block, and the shares are the harmonic, percussive and residual power over
     * 3 s as dB of their sum (each <= 0; the three powers add to 1). For the HPR engine liftNowDb is the Attacks gain
     * (percussive-energy weighted over the bins of each band) plus the Contrast gain, liftMaxDb the largest of that since the
     * previous read. */
    uint32_t engineKind;
    float contrastGainDb;
    float shareHarmonicDb;
    float sharePercussiveDb;
    float shareResidualDb;
} n60_restore_readback;
n60_status n60_graph_read_restore(n60_graph *graph, uint32_t stageId, n60_restore_readback *out);

/* MIMO treatment (ABI v33, E19 S4; design maths in n60/mimo.h). One stage on a lane mask of S = 1..8 source lanes (laneMask
 * non-zero, laneA = laneB = 0, capacityFrames 0); the k-th lane of the mask is source k of the design. Delta form:
 *     y_s = x_s z^-L + g(n) * up( sum over t of E_st * down(x_t) ),     L = 10 D + tauFrames
 * where down / up are the Kaiser-sinc resamplers of n60/mimo.h (decimation D = 16, 32, 64, 128; 5 D samples of delay each),
 * E is the S x S matrix of low-rate FIR filters designed by n60_mimo_design_solved and g is the arm gain. The stage runs at fs/D
 * for the filters: a direct-form head of 64 low-rate taps per filter plus a uniform-partition overlap-save FFT tail
 * (partition 64, FFT 128), so the matrix convolution adds no latency of its own. Unarmed (g = 0) the output is the input
 * delayed by exactly L frames, bit for bit; L is the same armed or not, and the same on every lane of the stage. The
 * host latency-matches the lanes outside the mask (E19 S6).
 * paramCount = 8 + S + S * S * T, all copied into the snapshot:
 *   [0] D (16, 32, 64 or 128; must be the family of the graph rate)  [1] T taps per filter (1..4096)
 *   [2] S (equals the lane count)  [3] tauFrames (integer, 0 .. 0.02 s of frames)
 *   [4] arm (0/1, LIVE)  [5] trip (0/1, LIVE)  [6] heartbeat (LIVE), [7] lease ms (0 = none): see "MIMO treatment, routed"
 *   [8 .. 8+S) per-source row gain bound G_s (linear, > 0): the design's bound on the RMS of delta_s over the RMS of the
 *        program feeds
 *   [8+S ..) taps, E_st at ((s * S + t) * T + n), n = 0 .. T-1 (the layout of n60_mimo_design_solved).
 * Only [4], [5] and [6] are live; everything else is topology (UNSUPPORTED).
 * Arming. arm = 1 starts a 3 s monotonic (smoothstep) fade of g from 0 to 1; arm = 0, trip = 1 or a latched fault brings it
 * back to 0 in 10 ms. trip = 1 also latches `held`. A graph rebuild latches `held` in both instances and starts the
 * incoming instance at g = 0 (the delta is never faded through a rebuild). While `held`, g stays 0; `held` and the fault
 * latch clear only when the host has written arm = 0 and trip = 0, so a re-arm always goes through the arm path.
 * Monitor. At the low rate the stage keeps a fast (10 ms) mean-square envelope of each source's delta and of the sum of the
 * source inputs, each peak-held with a 1 s release (so a filter's tail after the program stops is not counted as over
 * bound). A source is over bound when its delta envelope exceeds 10^(6/10) * G_s^2 times the input envelope (6 dB in
 * amplitude, 5.9 dB is within bound); 50 ms of continuous over-bound on any source latches a fault: `faultSource` names it,
 * g falls in 10 ms and `held` is set (`faultReason` 1).
 * Thermal budget (E19 S5, design note 6, owner decision D5; sliding since E19 S6, G18). Armed time (g > 0) feeds a sliding
 * 10 s window that moves in 0.1 s steps; per source the window sums the delta power (before g, as the monitor) and the
 * in-band program power (the decimated source feed). Once 10 s of armed time exist, every 0.1 s the last 10 s are judged:
 * delta power above 10^(-6/10) (-6 dB) of the program power latches a fault the same way (`faultReason` 2), so an overload
 * that straddles a window boundary still trips (the step adds at most 1 % of power, 0.04 dB, of uncertainty); -6.1 dB
 * passes. The window restarts whenever g returns to 0. A window whose program power is below -120 dB is not judged.
 * Window cost (E19 S7, G28): each 0.1 s step closes one bin and sums the 100 bins per source, O(100 * S) adds, bounded and
 * allocation free. The control plane caches the tap fingerprint of a staged design, so the 250 ms poll does not rehash taps.
 * Realtime: no allocation (every byte is in the snapshot arena), no locks, bounded work; one 128-point FFT per source and
 * one inverse per source every 64 low-rate samples (a bounded burst of S * S * (T / 64) complex multiply-adds). Sample
 * rates 44.1 to 384 kHz and the families above; 1..8 channels. Reset: a new snapshot only (history is zero, g = 0, held
 * after a rebuild). Latency L above. Telemetry: n60_graph_read_mimo. */
typedef struct n60_mimo_readback {
    uint32_t structSize;      /* sizeof(n60_mimo_readback) as seen by the caller */
    uint32_t state;           /* 0 off, 1 fading in, 2 armed, 3 fading out */
    float armGain;            /* g, 0..1 */
    uint32_t held;            /* 1 after a rebuild, trip or fault, until the host writes arm = 0 and trip = 0 */
    uint32_t faultLatched;    /* 1 after a monitor fault, same clearing rule */
    uint32_t faultSource;     /* 1 + the source that latched the fault, else 0 */
    uint32_t tripCount;       /* trips requested through param [5] */
    uint32_t sourceCount;
    uint32_t latencyFrames;   /* L */
    float boundRatioMax[8];   /* worst delta envelope over (G_s^2 * input envelope), linear power ratio, since the previous read (reset by the read) */
    float deltaPeak[8];       /* peak |delta| per source (before g) since the previous read (reset by the read) */
    uint32_t faultReason;     /* E19 S5: with faultLatched, 1 monitor bound, 2 thermal budget, 3 lease (E19 S10); 0 otherwise (was `reserved`, always 0; same size) */
} n60_mimo_readback;
n60_status n60_graph_read_mimo(n60_graph *graph, uint32_t stageId, n60_mimo_readback *out);

/* MIMO treatment, routed (ABI v40, E19 S10; design note 10). N60_STAGE_MIMO_ROUTED runs the kernel above on a routed graph,
 * at position 23.55 (after ROUTE, before XOVER, DRIVER_FIR, DELAY and PROTECTION), on a lane mask of W = 1..32 output lanes
 * (every way lane of the routing). Sources are speakers, not lanes: S = 1..8 (parameter [2]); source s listens to the lane at
 * mask position inPos_s (its lowest in-band way, its pre-crossover feed) and its delta is added to up to four lanes (its
 * in-band ways); every other lane of the mask, tweeters included, carries the program delayed by L exactly as the kernel
 * above delays it, so all lanes keep one latency. A lane takes the delta of at most one source. Unarmed, every lane is
 * the input delayed by L bit for bit. Matrix-only outputs may be in the mask (delta zero) or aligned by the host.
 * paramCount = 8 + S + S * S * T + 5 * S: the parameters of N60_STAGE_MIMO with parameter [2] = S, then per source
 *   inPos, inj0, inj1, inj2, inj3   (mask positions, -1 = unused; at least inj0 is used).
 * Arming, monitor, thermal budget, readback (`n60_graph_read_mimo`) and rebuild rules are the unrouted stage's.
 * Dead-man lease (both kinds, E19 G22): parameter [7] = lease in milliseconds (0 = none, integer up to 60000), [6] = heartbeat
 * word (LIVE, an integer of magnitude at most 10^6). When the lease is set and arm = 1, the host must change [6] at least
 * once per lease; if the word stays unchanged for the lease the stage latches a fault (`faultReason` 3), fades the delta out
 * in 10 ms and holds like any fault, so a stalled control plane cannot leave the stage armed. Counted in frames. Realtime:
 * no allocation, one extra history ring per mask lane (4 * ringN bytes each), O(W) work per frame beyond the kernel. */

/* Input overs (ABI v44, E33 S10). A METER_IN stage with paramCount 2 counts, per lane, the input frames whose reconstructed
 * signal exceeds 0 dBTP while detect (param [0]) is 1: 4x polyphase interpolation at 44.1 and 48 kHz, 2x at 88.2 and 96 kHz,
 * and plain sample overs from 176.4 kHz up (the limiter's true-peak factor rule; audio-band content can read up to about
 * 0.56 dB low at 1x). The count is monotonic: a read never clears it; a change of the generation (param [1]) zeroes it
 * (counting then continues from 0) and it survives a graph rebuild. Detect 0 runs nothing and changes no output bit; the
 * audio is never touched. Realtime: no allocation, one relaxed atomic add per block per lane, latency 0, any rate. */
n60_status n60_graph_read_input_overs(n60_graph *graph, uint32_t stageId, uint32_t lane, uint64_t *count);

/* Reads the over-range counter of a METER_IN, METER_OUT or FINAL_METER stage lane: samples with
 * |x| > 1.0 since the previous read (reset by the read). */
n60_status n60_graph_read_over_range(n60_graph *graph, uint32_t stageId, uint32_t lane, uint64_t *count);

void n60_graph_get_stats(const n60_graph *graph, n60_graph_stats *outStats);

/* E20 S2. Render load over the last completed one-second window: render time of n60_graph_process divided by the
 * block period (frames / sampleRate), on the calling thread. meanLoad is total render time over total period;
 * peakLoad is the worst single block. 1.0 means the callback used its whole period. windowBlocks is 0 until the
 * first window completes (loads read 0 then). Control thread, any time; values are the realtime thread's last
 * published window. Set outLoad->structSize = sizeof(n60_graph_load). */
typedef struct n60_graph_load {
    uint32_t structSize;
    uint32_t windowBlocks;       /* blocks in the published window */
    float meanLoad;
    float peakLoad;
    /* ABI v54 (E23 S7a). Late blocks, monotonic since build: n60_graph_process calls whose measured render time exceeded
     * deadlineFraction x the block period (frames / sampleRate). A block rendered while a rebuild warms or fades (two graphs
     * render), and the block that adopts a fade-less snapshot (its carries), counts in lateBlocksInRebuild instead of
     * lateBlocks: that cost belongs to the rebuild, not to overload. */
    float deadlineFraction;      /* the fraction in force (n60_graph_set_deadline_fraction) */
    uint32_t reserved;           /* 0 */
    uint64_t lateBlocks;
    uint64_t lateBlocksInRebuild;
} n60_graph_load;
n60_status n60_graph_read_load(const n60_graph *graph, n60_graph_load *outLoad);

/* ABI v54 (E23 S7a). Control thread, any time: the share of the block period n60_graph_process may use before the block
 * counts as late. 0.5 to 1.0 (default 0.9: the rest of the period is the host's own work around the graph); BAD_ARGUMENT
 * otherwise (NaN included). Atomic; takes effect at the next block. Counting needs no extra clock read: the load window
 * already times every call. */
#define N60_GRAPH_DEADLINE_FRACTION_DEFAULT 0.9f
n60_status n60_graph_set_deadline_fraction(n60_graph *graph, float fraction);

/* Overload shed (ABI v54, E23 S7a). A live switch that takes a stage out of the audio without a rebuild, so the host can
 * step down under CPU overload. The core only says which kinds MAY be shed; the host alone chooses (E23 design note S7).
 *
 * Sheddable kinds: ANALYSER_TAP_EQ, ANALYSER_TAP_DYN and METER_OUT (observers: shedding stops them; audio is untouched),
 * and DENOISER, MULTIBAND, DEESS, IMAGE, CROSSTALK and CROSSFEED. Every other kind (protection, crossovers, routing, delays,
 * gains, MUTE, ANC, MIMO, BINAURAL, GENERATOR, PROBE_FEED, DITHER, FINAL_METER, METER_IN, EQ, FIR, loudness, dynamics, ...)
 * refuses the record and the build flag with BAD_ARGUMENT.
 *
 * Shed: post { stageId, N60_PARAM_SHED, 1 } (0 restores) through n60_graph_post_params, or build the stage with
 * N60_STAGE_FLAG_SHED. A shed stage outputs its input delayed by exactly its own latency (the denoiser's FFT size, the
 * multiband look-ahead, 256 + m for CROSSTALK, 0 for the others) from a ring allocated at build, so n60_graph_latency_frames never moves and
 * nothing rebuilds. Going down: the stage keeps running while the ring fills for its latency, then its output crossfades
 * linearly over 10 ms to the delayed input (the two signals are correlated), then it stops and its state is frozen. Coming
 * back: the stage's signal state returns to its state at build (held state stays: the denoiser's learned or captured
 * profile; the copy is spread over callbacks within the graph's bulk allowance, so a large denoiser restarts a few blocks
 * later), it runs silently for its latency while the delayed input is heard, then crossfades back over 10 ms. Observers stop
 * and start at once (no fade: their audio is untouched). Live
 * parameters edited since the build reach their targets through the stage's own live-edit ramp. A record that reverses a
 * fade in progress reverses it from the same mix point. A stage built shed starts shed with no fade; a rebuild that keeps
 * it shed carries its ring, so it stays shed with no fade-in. A republish carries each stage's shed state (same id and
 * kind) and then applies its build flag as a record: published without the flag, a shed stage restores as above (the copy
 * spread over callbacks); published with it, a running stage sheds through the ring fill and fade. The ring carries only
 * when the stage's latency and lanes are unchanged; otherwise the delayed input is silent for at most the new latency. The
 * record is an applied parameter record, so it wakes an idle graph (S5); a shed stage's idle tail is its ring length.
 * Realtime: no allocation (rings, the state copy and one block of input per lane are in the snapshot arena), mailbox
 * records only, any rate, the stage's own lanes; the restore copy is bounded per callback (1 KiB per frame, at least 4 KiB). */
#define N60_PARAM_SHED 0xFFFF0001u

#define N60_SHED_RUNNING 0u   /* processing normally */
#define N60_SHED_SHEDDING 1u  /* filling its ring or fading out */
#define N60_SHED_SHED 2u      /* delayed input only; the stage does not run */
#define N60_SHED_RESTORING 3u /* running silently for its latency or fading back in */

/* Control thread. The shed state of a stage of the live graph (or of the newest published one when the live graph has no
 * such stage). BAD_ARGUMENT for an unknown id or a kind that is not sheddable. */
n60_status n60_graph_read_shed(n60_graph *graph, uint32_t stageId, uint32_t *outState);
/* 1 when stage kind `kind` may be shed (the table above), else 0. Pure. */
uint32_t n60_graph_stage_sheddable(uint32_t kind);

/* Control thread (ABI v60, E14 S2). The state of UPMIX stage `stageId` in the live graph (or the newest published one when
 * the live graph has no such stage). out->structSize must be sizeof(n60_upmix_readback) (ABI_MISMATCH otherwise);
 * BAD_ARGUMENT for a null pointer, an unknown id or another kind. Values are written by the realtime thread with relaxed
 * atomics, so fields may come from adjacent callbacks. */
n60_status n60_graph_read_upmix(n60_graph *graph, uint32_t stageId, n60_upmix_readback *out);

/* E20 S5. Parallel render: worker threads owned by the host. The core creates none.
 *
 * The builder marks runs of consecutive stages whose lanes are independent (today: program, room, speaker and driver FIR
 * stages in firScheme 1) as phases. With workers set and a phase of two or more lanes, n60_graph_process publishes one
 * job per lane, runs jobs itself, and waits only for jobs another thread has already claimed before it moves on, so the
 * output is bit-identical at any worker count (each job writes only its own lane and every lane's arithmetic is unchanged).
 * Everything else, cross-lane stages included, runs on the thread that calls n60_graph_process. Added to the ABI version current when it merged, without a
 * version bump: only new functions, no layout change.
 *
 * Wake protocol. Once per callback, at its first parallel phase, process calls the wake function (realtime thread:
 * the host must only signal a semaphore) with the worker count. Each woken worker thread calls n60_graph_worker_run with
 * its own index 1..N60_GRAPH_MAX_WORKERS; the call claims and runs jobs until the callback ends, then returns. A worker
 * that never runs (or runs late) costs nothing: the calling thread runs every unclaimed job. The calling thread spins
 * only on jobs another thread has claimed, and counts each such wait as a late join. Two threads must not use the
 * same worker index at the same time. n60_graph_worker_run allocates nothing and takes no lock.
 *
 * Host duties. Workers must run at realtime priority in the same audio workgroup (or platform equivalent) as the render
 * thread: the calling thread spins (yielding the core every few thousand spins), without a timeout, on a job a worker has already claimed, so a descheduled worker
 * delays the callback (n60_graph_parallel_stats.lateJoins counts these waits). Workers run with flush-to-zero on, as the
 * calling thread does. n60_graph_set_wake is for use while no callback is running (stop the stream first).
 * n60_graph_set_workers stores an atomic and may also be called while rendering, to lower or raise the live count up
 * to the thread count the host started (E20 S6 retunes it when a new spec is published); it needs no ABI change. Stop and join every worker before n60_graph_retire. A worker spins for the rest of the callback once
 * woken, so ask for no more workers than the cost model says pay off.
 * Worker stack: stage chunk scratch (BASS_MGMT about 25 KB, LOUDNESS 16 KB, compressor 64 lanes about 82 KB, in separate stages) means a
 * worker thread needs at least 128 KB of stack; the Apple host starts workers with 512 KB (E20 S10 part 4, G39).
 *
 * The worker count is a ceiling: the caller decides (S1 cost model) whether to ask for workers at all. */
#define N60_GRAPH_MAX_WORKERS 3u
typedef void (*n60_graph_wake_fn)(void *context, uint32_t workerCount);

/* Control thread. 0 = single-threaded (the default). Fails with BAD_ARGUMENT above N60_GRAPH_MAX_WORKERS. */
n60_status n60_graph_set_workers(n60_graph *graph, uint32_t workers);
/* Control thread. Registers or clears (NULL) the wake function. Clear it, or stop the workers, before freeing context. */
n60_status n60_graph_set_wake(n60_graph *graph, n60_graph_wake_fn wake, void *context);
/* Worker thread. Returns the number of jobs this call ran. */
uint32_t n60_graph_worker_run(n60_graph *graph, uint32_t workerIndex);

typedef struct n60_graph_parallel_stats {
    uint32_t structSize;          /* set to sizeof(n60_graph_parallel_stats) */
    uint32_t workers;             /* current setting */
    uint64_t parallelPhases;      /* phases published as jobs */
    uint64_t jobsOnWorkers;       /* jobs a worker ran */
    uint64_t jobsOnCaller;        /* jobs the calling thread ran */
    uint64_t lateJoins;           /* phases where the caller waited for a claimed job */
    uint64_t wakes;               /* callbacks that woke the workers */
} n60_graph_parallel_stats;
/* Any thread. */
n60_status n60_graph_read_parallel(const n60_graph *graph, n60_graph_parallel_stats *out);

/* Control thread. Frees the graph and every snapshot, only after the realtime
 * thread has stopped using it. NULL is allowed. */
void n60_graph_retire(n60_graph *graph);

/* ABI v13. Control thread. Registers (process != NULL) or clears (NULL) the host callback of the graph's EXTERNAL
 * stage. channels is 1..N60_GRAPH_MAX_CHANNELS. Allocates the rebuild-fade scratch, so it is not realtime. Change it
 * only while the realtime thread is not inside n60_graph_process, or clear it before the context is freed. */
n60_status n60_graph_set_external_processor(n60_graph *graph, n60_external_process_fn process, void *context,
                                            uint32_t channels);
/* ABI v76. Control thread, after n60_graph_set_external_processor: registers (or clears, NULL) the processor's
 * quiescence query; it is called with the processor's context. Registering or clearing the processor clears it.
 * BAD_ARGUMENT for a query with no processor registered. Same threading rule as the processor: change it only while the
 * realtime thread is not inside n60_graph_process, or clear it before the context is freed. */
n60_status n60_graph_set_external_quiescence(n60_graph *graph, n60_external_quiescent_fn quiescent);
/* Calls made to the callback and failures (callback returned 0) since registration. Safe at any time. */
void n60_graph_external_stats(const n60_graph *graph, uint64_t *calls, uint64_t *faults);

/* Howl guard status (ANC_GUARD). trip: 0 none, 1 growth, 2 error rise, 3 non-finite, 4 over ceiling. */
typedef struct n60_guard_status {
    uint32_t structSize;      /* sizeof(n60_guard_status) as seen by the caller (ABI v5) */
    uint32_t trip;
    uint32_t muted;
    uint64_t tripFrame;       /* frames since arm at the trip */
    uint64_t processedFrames;
    uint64_t tripCount;
} n60_guard_status;

/* Control thread. Reads the guard stage of the newest published snapshot. */
n60_status n60_graph_read_guard(n60_graph *graph, uint32_t stageId, n60_guard_status *out);

/* Control thread. Copies `frames` captured samples of one lane of an ANC_CAPTURE stage, starting at absolute
 * sample index startSample (counted from the snapshot's first frame), into dst. *written receives the number of
 * samples written so far. N60_STATUS_UNSUPPORTED when the range is not (or no longer) in the ring. */
n60_status n60_graph_read_capture(n60_graph *graph, uint32_t stageId, uint32_t lane, uint64_t startSample,
                                  float *dst, uint32_t frames, uint64_t *written);

/* Largest total latency in frames over the output lanes for the live graph: the sum, per
 * lane, of its DELAY stages, FIR-type stages (256 + declared latency), denoiser stages (FFT
 * size) and protection stages (oversampling plus look-ahead); 0 with none. Updated by the realtime thread when
 * it adopts a snapshot or applies a delay parameter. */
uint32_t n60_graph_latency_frames(const n60_graph *graph);
/* ABI v57: n60_graph_latency_frames and n60_graph_describe_latency (below) take each stage's frames from one per-stage
 * rule in the core, so the two always agree for the same description. */

/* ===== ABI v6 (E6 S7): program layouts and the graph builder ================================
 * Stereo is the 2-channel layout {FL, FR}; 5.1 and larger layouts are lists of semantic roles
 * (the numbering matches the app's N60ProgramChannelRole, so the shell converts by value).
 * n60_layout_graph_build turns a layout and a render mode into a ready n60_graph_desc: the same
 * builder produces stereo, 5.1 and larger speaker graphs and the binaural graph; switching mode is
 * publishing the other description (a topology rebuild with the fade). Control thread only. */
#define N60_LAYOUT_MAX_CHANNELS 32u

typedef enum n60_channel_role {
    N60_ROLE_UNUSED = 0, N60_ROLE_FRONT_LEFT = 1, N60_ROLE_FRONT_RIGHT = 2, N60_ROLE_FRONT_CENTER = 3,
    N60_ROLE_LFE = 4, N60_ROLE_SIDE_LEFT = 5, N60_ROLE_SIDE_RIGHT = 6, N60_ROLE_REAR_LEFT = 7,
    N60_ROLE_REAR_RIGHT = 8, N60_ROLE_WIDE_LEFT = 9, N60_ROLE_WIDE_RIGHT = 10,
    N60_ROLE_TOP_FRONT_LEFT = 11, N60_ROLE_TOP_FRONT_RIGHT = 12, N60_ROLE_TOP_MIDDLE_LEFT = 13,
    N60_ROLE_TOP_MIDDLE_RIGHT = 14, N60_ROLE_TOP_REAR_LEFT = 15, N60_ROLE_TOP_REAR_RIGHT = 16,
    N60_ROLE_CUSTOM_1 = 17 /* .. N60_ROLE_CUSTOM_1 + 15 = 32 */
} n60_channel_role;

typedef enum n60_layout_id {
    N60_LAYOUT_CUSTOM = 0, N60_LAYOUT_STEREO = 1, N60_LAYOUT_5_1 = 2, N60_LAYOUT_7_1 = 3,
    N60_LAYOUT_5_1_2 = 4, N60_LAYOUT_5_1_4 = 5, N60_LAYOUT_7_1_4 = 6, N60_LAYOUT_9_1_6 = 7
} n60_layout_id;

typedef struct n60_layout {
    uint32_t structSize;    /* sizeof(n60_layout) */
    uint32_t identifier;    /* n60_layout_id; a standard identifier must match its canonical role order */
    uint32_t channelCount;  /* 1..N60_LAYOUT_MAX_CHANNELS; channel c is graph lane c */
    uint32_t roles[N60_LAYOUT_MAX_CHANNELS];
} n60_layout;

/* Fills *out with a standard layout (identifier 1..7). BAD_ARGUMENT for custom or unknown identifiers. */
n60_status n60_layout_standard(uint32_t identifier, n60_layout *out);
/* OK when the structure is well formed: roles unique and semantic, standard identifiers canonical. */
n60_status n60_layout_validate(const n60_layout *layout);

#define N60_LAYOUT_MAX_PAIRS 16u
/* Pairing used for M/S and linked dynamics: (FL,FR), (SL,SR), (RL,RR), (WL,WR), (TFL,TFR), (TML,TMR),
 * (TRL,TRR) and (Custom 2k-1, Custom 2k), in that order, when both roles are present. */
typedef struct n60_layout_info {
    uint32_t structSize;     /* sizeof(n60_layout_info) */
    uint32_t pairCount;
    uint32_t pairLaneA[N60_LAYOUT_MAX_PAIRS];
    uint32_t pairLaneB[N60_LAYOUT_MAX_PAIRS];
    int32_t centerLane;      /* lane of FRONT_CENTER, or -1 */
    int32_t lfeLane;         /* lane of LFE, or -1 */
    int32_t frontLeftLane;   /* or -1 */
    int32_t frontRightLane;  /* or -1 */
    uint64_t pairedMask;     /* lanes that belong to a pair */
    uint64_t singleMask;     /* non-LFE lanes that are in no pair */
} n60_layout_info;

n60_status n60_layout_describe(const n60_layout *layout, n60_layout_info *out);

typedef enum n60_render_mode {
    N60_MODE_SPEAKERS = 0, /* every layout lane is an output (stereo, 5.1, ...) */
    N60_MODE_BINAURAL = 1  /* the layout's lanes are virtual speakers; the ears come out on lanes 0 and 1 */
} n60_render_mode;

/* Binaural response set for N60_MODE_BINAURAL: the data of the stage parameters [3]..[9] and the
 * responses, in the stage's order (set-major, then layout channel, then ear, then tap). */
typedef struct n60_binaural_profile {
    uint32_t structSize;      /* sizeof(n60_binaural_profile) */
    uint32_t taps;
    uint32_t orientations;
    float yawStartDeg;
    float yawStepDeg;
    uint32_t wrap;
    int32_t equalEarChannel;  /* layout channel index averaged to both ears (the LFE), or -1 */
    uint32_t declaredLatency;
    uint32_t tailTaps;        /* ABI v38: late-tail taps per response (0 = none); see the Binaural stage */
    const float *tailResponses; /* tailTaps * layout.channelCount * 2 floats (copied): channel, ear, tap */
    float headYawDeg, headPitchDeg, headRollDeg;  /* initial head pose */
    const float *responses;   /* orientations * layout.channelCount * 2 * taps floats (copied) */
    /* ABI v39 (E13 S5). elevations == 0: none of the following is read. Else `orientations` is elevations * yaw sets
     * (elevation-major), `responses` are onset-aligned and `delays` holds orientations * channelCount * 2 frames. */
    uint32_t elevations;
    float pitchStartDeg;      /* head pitch of elevation set 0 */
    float pitchStepDeg;       /* head pitch between elevation sets */
    const float *delays;      /* orientations * layout.channelCount * 2 floats (copied): set, channel, ear */
} n60_binaural_profile;

/* ABI v39. Splits each response into an onset-aligned response and a delay. `responses` holds sets * sources * 2 *
 * length floats (set, source, ear, sample), already trimmed to a common start. The arrival of a response is the
 * energy centroid around its peak (about 0.4 ms each side, sub-frame, stable against the fractional position of a
 * band-limited pulse); the delay is that arrival minus `leadFrames` (not below 0) and the aligned response is the original advanced by the delay with a 16-tap
 * windowed-sinc fractional shift, the same kernel the stage's delay line uses, so delay and shift cancel at the
 * sets. `aligned` receives sets * sources * 2 * keepFrames floats; it holds the response from the delay on, zeroed
 * from keepFrames - ceil(delay) so that delayed it ends at keepFrames (the host's early/tail split). The source
 * `equalEarSource` (or -1) is copied unaligned with delay 0 for both ears. `delays` receives sets * sources * 2
 * floats. BAD_ARGUMENT on a null pointer, zero count, keepFrames > length or a non-finite sample. Control thread. */
n60_status n60_binaural_delay_separate(double sampleRate, uint32_t sets, uint32_t sources, uint32_t length,
                                       const float *responses, uint32_t leadFrames, uint32_t keepFrames,
                                       int32_t equalEarSource, float *aligned, float *delays);

/* Well known stage ids in a built description, for live posts. */
#define N60_LSTAGE_SANITISE 1u
#define N60_LSTAGE_METER_IN 2u
#define N60_LSTAGE_INPUT_GAIN 3u      /* params[0] linear gain, all lanes */
#define N60_LSTAGE_PEQ 5u             /* LANE_ALL; the per-lane stages are N60_LSTAGE_PEQ_LANE + lane */
#define N60_LSTAGE_METER_OUT 7u
#define N60_LSTAGE_BINAURAL 60u
#define N60_LSTAGE_HEADPHONE 61u
#define N60_LSTAGE_PROTECTION 62u
#define N60_LSTAGE_FINAL_SANITISE 63u
#define N60_LSTAGE_FINAL_METER 64u
#define N60_LSTAGE_OUTPUT_GAIN 65u    /* + lane (speakers: one per layout lane; binaural: lanes 0 and 1) */
#define N60_LSTAGE_MS_ENCODE 100u     /* + pair index */
#define N60_LSTAGE_MS_DECODE 120u     /* + pair index */
#define N60_LSTAGE_PAIR_DYNAMICS 140u /* + pair index: linked compressor on the pair */
#define N60_LSTAGE_LANE_DYNAMICS 160u /* + lane: compressor on an unpaired non-LFE lane */
#define N60_LSTAGE_PEQ_LANE 200u      /* + lane */
#define N60_LSTAGE_SILENCE 300u       /* + lane: gain 0 on graph lanes beyond the layout */

typedef struct n60_layout_options {
    uint32_t structSize;          /* sizeof(n60_layout_options) */
    double sampleRate;
    uint32_t maxBlockFrames;
    uint32_t graphChannels;       /* channel count of the graph handle (in = out); 0 = layout.channelCount; else >= it */
    const n60_layout *layout;
    uint32_t mode;                /* n60_render_mode */
    float inputGain;              /* linear; 0 = 1 */
    uint32_t midSide;             /* 1: encode each pair to M/S around the PEQ */
    const float *peq;             /* optional PEQ section params (4 per section), applied on every layout lane */
    uint32_t peqParamCount;
    uint32_t linkedDynamics;      /* 1: one linked compressor per pair, one per unpaired non-LFE lane */
    const float *compressor;      /* 10 compressor params, or NULL for the defaults; [9] is forced linked on pairs */
    float headphoneCrossfeed;     /* 0 = off; else crossfeed amount 0..1 on the output pair */
    float outputGain;             /* linear; 0 = 1 */
    uint32_t protection;          /* 1: limiter on the output lanes (ceiling -1 dB) */
    const n60_binaural_profile *binaural; /* required in N60_MODE_BINAURAL */
    uint32_t reserved;            /* must be 0 */
} n60_layout_options;

typedef struct n60_layout_graph n60_layout_graph; /* opaque; owns the description and its parameter storage */

/* Builds a description. OK with *out set; BAD_ARGUMENT, OUT_OF_MEMORY or the validation status of the
 * description otherwise. The description is validated by n60_graph_build / n60_graph_publish as usual. */
n60_status n60_layout_graph_build(const n60_layout_options *options, n60_layout_graph **out);
/* Valid until n60_layout_graph_free. Pass to n60_graph_build or n60_graph_publish, which copy everything. */
const n60_graph_desc *n60_layout_graph_desc(const n60_layout_graph *graph);
void n60_layout_graph_free(n60_layout_graph *graph); /* NULL allowed */

/* ABI v53 (E23 S5a). Idle render path. When the host turns the policy on, n60_graph_process stops rendering after the
 * input has been exact digital zero (every sample +0 or -0; NaN and Inf are not silent) for max(graph tail, 100 ms)
 * with no blocker, and the last rendered block peaked at or below 2^-24 (or the dither step when a DITHER stage is
 * present; the dither noise floor is therefore absent while idle: idle output is exact zero, a deliberate choice).
 * Idle blocks write zeros to the output lanes and run the keep-running stages (meters, input-over detector, analyser taps,
 * the thermal limiter, the howl guard (v76) and, since E14 S4, the upmix, whose tail holds entry until its output is exact
 * zero, so it keeps its frame grid in step). Since E23 S5e the stages whose control state (detectors, gains, measurements,
 * releases) is still settling also render the silence, their output discarded, until the old full wait is reached (minutes);
 * they are held after that. n60_idle_status.tailFrames and holdFrames are therefore the audible wait, and idleBlocks are
 * not all skipped work.
 * The first block with a non-zero input sample renders in full in that same call. Any applied
 * parameter record, adopted snapshot or rebuild restarts the silence count. A graph that is not idle behaves exactly as before. The
 * policy defaults to off and is never read by the graph for anything else.
 * Blockers (idle is refused while any holds): an active generator or probe feed, an authorised ANC injection or capture,
 * an ANC guard with an error or reference lane (ABI v76: a guard over the anti-noise lane alone keeps running while idle), a
 * MIMO stage that is armed, tripped, leased or still fading, a bound EXTERNAL processor that has no quiescence query or
 * whose query says no (ABI v76), a stage kind the idle table has not audited, a gain rider that was switched off and still lets go (ABI v69), and a rebuild in progress. */
#define N60_IDLE_BLOCK_GENERATOR 0x01u
#define N60_IDLE_BLOCK_ANC 0x02u
#define N60_IDLE_BLOCK_MIMO 0x04u
#define N60_IDLE_BLOCK_EXTERNAL 0x08u
#define N60_IDLE_BLOCK_UNAUDITED 0x10u
#define N60_IDLE_BLOCK_REBUILD 0x20u
#define N60_IDLE_BLOCK_RIDER 0x40u /* ABI v69: a PROTECTION gain rider that is switched off still lets go */

typedef struct n60_idle_status {
    uint32_t structSize;      /* sizeof(n60_idle_status); set by the caller */
    uint32_t policy;          /* 1 = idle policy on */
    uint32_t idle;            /* 1 = idle: entered after a full render, and every block of exact-zero input is skipped until one is not */
    uint32_t blockers;        /* N60_IDLE_BLOCK_* bits seen at the last silent block */
    uint32_t tailFrames;      /* graph tail of the live snapshot, frames */
    uint32_t holdFrames;      /* frames of silence needed before idling: max(tailFrames, 100 ms) */
    uint32_t silentFrames;    /* frames of continuous silence so far (saturating) */
    uint32_t reserved;
    uint64_t entries;         /* times the graph entered idle */
    uint64_t idleBlocks;      /* blocks skipped */
    uint64_t refusedTail;     /* entries refused because the last block was above the entry bound */
} n60_idle_status;

/* Control thread. 1 = on, 0 = off (default). Atomic; takes effect at the next block. */
void n60_graph_set_idle_policy(n60_graph *graph, uint32_t enabled);
/* Any thread. Fills *out (needs out->structSize >= sizeof(n60_idle_status)). BAD_ARGUMENT otherwise. */
n60_status n60_graph_get_idle_status(const n60_graph *graph, n60_idle_status *out);

/* ===== ABI v57 (E31 S1): per-stage latency ======================================================================
 * One latency rule. n60_graph_describe_latency reports, for a description, the frames each stage adds and the latency
 * every output lane has accumulated after each stage, from the same per-stage function the graph uses for
 * n60_graph_latency_frames, so report->maxFrames equals n60_graph_latency_frames of a graph built (or published) from the
 * same description, before any live DELAY edit. Per stage:
 *  - DELAY and LANE_DELAY: params[0] (rounded as the build rounds it); FRAC_DELAY: params[0] (the whole frames);
 *  - FIR, ROOM_FIR, SPEAKER_IR, DRIVER_FIR (the EQ's linear-phase FIR included): 256 + capacityFrames;
 *  - ROOM_FIR_TWO_BAND and DRIVER_FIR_TWO_BAND: 4*18*(D-1) + 256*D + capacityFrames;
 *  - DENOISER: its FFT size; COMPRESSOR and CORE_DYNAMICS: lookahead [14]; EXPANDER: lookahead [13]; MULTIBAND: its
 *    lookahead; PROTECTION: the half-band delay plus the rounded-up look-ahead (see PROTECTION);
 *  - EXTERNAL: capacityFrames (the processor's declared latency); MIMO and MIMO_ROUTED: L = 10 D + tauFrames;
 *  - BINAURAL: 128 + [9] (+ N60_GRAPH_BINAURAL_FD_LATENCY with elevation sets). The ear lanes first take the largest
 *    latency of the source lanes, then add the stage's frames; the other source lanes go to 0 (the stage clears them);
 *  - every other kind: 0.
 * Any thread, no graph needed. It builds the snapshot exactly as n60_graph_prepare does (so it allocates, designs every
 * stage and takes as long as a prepare) and frees it before returning; never call it from an audio callback. Same
 * validation and status as n60_graph_prepare.
 * stages: NULL, or at least stageCapacity >= desc->stageCount entries, filled in description order.
 * pathFrames: NULL, or stageCapacity * desc->outputChannels entries: pathFrames[i * outputChannels + lane] is the latency
 * of output lane `lane` after stage i. Either non-NULL with stageCapacity < desc->stageCount is BAD_ARGUMENT.
 * report: needs report->structSize >= sizeof(n60_latency_report) (BAD_ARGUMENT otherwise); filled on N60_STATUS_OK.
 * Latency in frames at the description's rate; ms = frames * 1000 / sampleRate. */
typedef struct n60_stage_latency {
    uint32_t stageId;
    uint32_t kind;            /* the kind as described (LANE_DELAY stays LANE_DELAY) */
    uint32_t frames;          /* frames the stage adds to each lane it writes */
    uint32_t rateDivisor;     /* 1, or the decimation D of the stage's low band (two-band FIR [0], MIMO [0]) */
    uint64_t laneMask;        /* the lanes the stage adds `frames` to (BINAURAL: its two ear lanes) */
} n60_stage_latency;

typedef struct n60_latency_report {
    uint32_t structSize;      /* sizeof(n60_latency_report); set by the caller */
    uint32_t stageCount;      /* desc->stageCount */
    uint32_t outputChannels;  /* desc->outputChannels */
    uint32_t maxFrames;       /* largest laneFrames over the output lanes: n60_graph_latency_frames after the build */
    uint32_t laneFrames[N60_GRAPH_MAX_CHANNELS]; /* total per output lane; lanes >= outputChannels read 0 */
} n60_latency_report;

n60_status n60_graph_describe_latency(const n60_graph_desc *desc, n60_stage_latency *stages, uint32_t stageCapacity,
                                      uint32_t *pathFrames, n60_latency_report *report);

/* E21 S15 part 3c (G101). Off-thread, like n60_graph_describe_latency (which it calls): an upper bound, in frames, on
 * where any path's impulse response can still be non-zero, for the filter export (ExportImpulseRenderer). It is the
 * graph latency (the report's maxFrames) plus each FIR stage's ring extent summed along the chain: FIR, ROOM_FIR,
 * SPEAKER_IR and DRIVER_FIR add paramCount (their taps); ROOM_FIR_TWO_BAND and DRIVER_FIR_TWO_BAND add
 * N + E + M x max(1, D) from header words [0] D, [1] N, [2] M and, when paramCount is 4 + N + M, [3] E (E is 0 otherwise;
 * with fewer than 3 words they add paramCount). Other kinds add 0. The two-band header is checked before the snapshot
 * is built: N60_STATUS_BAD_ARGUMENT for a NULL pointer, NULL params with paramCount > 0, or a header word that is not
 * a finite whole number in range (D 0..32, N + M at most paramCount - 3, E 0..N60_GRAPH_MAX_DELAY_FRAMES); otherwise
 * the status of n60_graph_describe_latency. 64-bit sums: no overflow for any accepted description. */
n60_status n60_graph_impulse_extent_frames(const n60_graph_desc *desc, uint64_t *frames);

#ifdef __cplusplus
}
#endif

#endif /* N60_GRAPH_H */
