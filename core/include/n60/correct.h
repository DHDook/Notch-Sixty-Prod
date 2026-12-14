/*
 * libn60core room-correction design interface (E10 S1). Offline design maths only: every
 * function here may allocate, runs on a control or worker thread, and must never be called
 * from an audio callback. Failures return a negative N60_CORRECT_ERR_* code; the library is built
 * without exceptions, so an allocation failure ends the process rather than unwinding into the
 * caller. Results are deterministic (fixed summation order, no threads, no randomness) and
 * bit-identical across runs on the same build; they use the platform libm, so compare across
 * platforms with tolerances, not bit for bit.
 *
 * The interface has four layers, from the bottom up:
 *   1. Minimum-phase synthesis of a magnitude curve (the port of the Swift designer).
 *   2. The correction grid: a fixed 1/48-octave log grid from 20 Hz that stores a design
 *      independent of sample rate (design note 6).
 *   3. Multi-seat design: frequency-dependent windowing, excess phase, coherence and the
 *      magnitude correction, producing a grid design (design notes 2 and 3).
 *   4. Rate-specific synthesis of that design into taps with a declared latency, and the
 *      pre-ringing audit of the predicted result (design note 4).
 *
 * Extension (E10 S6, joint bass optimiser, section 5): the problem description already holds every
 * channel and every seat (n60_correct_problem), so the joint optimiser is added as further
 * functions that take the same problem struct and return per-channel delay, gain, polarity
 * and a low-frequency grid design in the same n60_correct_design_grid form. Adding functions
 * does not change existing layouts. Every parameter struct starts with struct_size so a field
 * can be appended without breaking older callers; a caller sets it to sizeof(its struct).
 * New fields are only ever appended, and a smaller struct_size means "use the default".
 *
 * The version is separate from the graph ABI (n60/graph.h) and the measurement ABI
 * (n60/measure.h) so design changes never bump the realtime interface.
 */
#ifndef N60_CORRECT_H
#define N60_CORRECT_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define N60_CORRECT_ABI_VERSION 13 /* 13 (E21 S16): adaptive target generator (n60_correct_intelligent_target, section 7b); 12 (E30 S2): strength (0..1) appended to n60_correct_design_params and n60_correct_preview_params, 1 is the v11 design bit for bit, 0 is exactly no correction; a struct_size that ends before it reads 1; 11 (E38 S11): crossover_family/crossover_order appended to n60_correct_bass_params (order 0 is the v10 LR4, bit-identical), section 10 crossover suggestions (n60_correct_bass_suggest, n60_correct_way_suggest); 10 (E38 S4): N60_CORRECT_MODE_EXCESS_PHASE_ONLY, N60_CORRECT_ERR_NOT_ALLPASS, allpass_deviation_db appended to both synth reports, correction band appended to n60_correct_synth_params; 9 (E38 S1): measured_db_override appended to n60_correct_design_params; 8 (E23 S9 part 2): n60_correct_fdw_response removed (no caller) */

#define N60_CORRECT_OK 0
#define N60_CORRECT_ERR_ARGUMENT (-1)
#define N60_CORRECT_ERR_SIZE (-2)
#define N60_CORRECT_ERR_CAPACITY (-3)
#define N60_CORRECT_ERR_ALLOC (-4)
#define N60_CORRECT_ERR_NONFINITE (-5)
#define N60_CORRECT_ERR_PRERINGING (-6) /* the design is blocked: see the report for the band */
#define N60_CORRECT_ERR_TIMING (-7)     /* the problem has no inter-channel timing (E11 tier 3): blocked */
#define N60_CORRECT_ERR_TOO_LONG (-8)   /* ABI v4 (E9 S4): the design needs more taps than the stage scheme allows */
#define N60_CORRECT_ERR_NOT_ALLPASS (-9) /* ABI v10 (E38 S4): an excess-phase-only filter departs from 0 dB by more than the limit */

/* ABI v10 (E38 S4): the largest |magnitude| (dB) an excess-phase-only filter may have over its correction band. */
#define N60_CORRECT_ALLPASS_LIMIT_DB 0.25

/* Single-band stage limits: the uniform scheme (firScheme 0) and the non-uniform scheme (firScheme 1, e9.long-fir). */
#define N60_CORRECT_STAGE_TAPS 32768u
#define N60_CORRECT_STAGE_TAPS_LONG 262144u

/* Longest FIR the designer returns; equal to the legacy convolver limit. */
#define N60_CORRECT_MAX_TAPS 262144u
/* Points on the correction grid: 20 Hz * 2^(i/48), i = 0 .. 478 (19.93 kHz). */
#define N60_CORRECT_GRID_POINTS 479u
#define N60_CORRECT_GRID_START_HZ 20.0
#define N60_CORRECT_GRID_PER_OCTAVE 48u
/* Third-octave audit bands from 20 Hz to 20 kHz. */
#define N60_CORRECT_MAX_BANDS 32u

#define N60_CORRECT_MODE_MIN_PHASE 0u   /* magnitude only; low latency / video mode */
#define N60_CORRECT_MODE_MIXED_PHASE 1u /* excess phase corrected where seats agree; music mode */
/*
 * ABI v10 (E38 S4, timing-only correction): the excess phase of mixed mode with the magnitude correction at exactly
 * 0 dB at every grid point, so the filter is an all-pass that leaves the user's (minimum-phase) EQ in charge of tone.
 * design_channel fills measured_db, spread and coherence as in mixed mode and writes correction_phase_rad bit-identical
 * to mixed mode on the same seats and params; measured_db_override changes measured_db only. Synthesis treats it as
 * mixed and refuses (N60_CORRECT_ERR_NOT_ALLPASS) taps whose magnitude departs from 0 dB by more than
 * N60_CORRECT_ALLPASS_LIMIT_DB over the correction band. The pre-ringing audit runs.
 */
#define N60_CORRECT_MODE_EXCESS_PHASE_ONLY 2u

uint32_t n60_correct_abi_version(void);

/* ---- 1. Minimum-phase synthesis (parity with RoomCorrectionFIRDesigner) ---- */

typedef struct n60_correct_minphase_params {
    uint32_t struct_size;
    double sample_rate;
    uint32_t tap_count;           /* 1 .. N60_CORRECT_MAX_TAPS */
    double low_hz;                /* the curve applies strictly between low_hz and high_hz, 0 dB outside */
    double high_hz;
    double tail_taper_fraction;   /* half-Hann fade over the last fraction of the taps; 0.10 */
} n60_correct_minphase_params;

void n60_correct_minphase_defaults(double sample_rate, uint32_t tap_count, n60_correct_minphase_params *params);

/*
 * Real-cepstrum minimum-phase FIR for a desired correction given as (frequency, dB) points,
 * interpolated linearly in log frequency, with the curve taken as 0 dB outside the points and
 * outside (low_hz, high_hz). Same algorithm as the Swift designer, evaluated in double.
 */
int32_t n60_correct_minphase_synthesize(const n60_correct_minphase_params *params,
                                        const double *frequencies_hz, const double *gain_db, uint32_t points,
                                        float *taps, uint64_t capacity);

/* ---- 2. The correction grid ---- */

uint32_t n60_correct_grid_size(void);
/* Writes N60_CORRECT_GRID_POINTS frequencies. */
int32_t n60_correct_grid_frequencies(double *frequencies_hz, uint32_t capacity);

/* ---- 3. Multi-seat design ---- */

typedef struct n60_correct_seat_ir {
    const float *ir;           /* impulse response of one channel at one seat (E11 deconvolution output) */
    uint64_t frames;
    double arrival_frames;     /* direct arrival, the centre of the frequency-dependent window */
    double weight;             /* seat weight; 0 excludes the seat */
} n60_correct_seat_ir;

/* Every channel at every seat. The same sample rate for all. */
typedef struct n60_correct_problem {
    uint32_t struct_size;
    double sample_rate;
    uint32_t channel_count;
    uint32_t seat_count;
    uint32_t main_seat;               /* the seat the pre-ringing audit is evaluated at */
    const n60_correct_seat_ir *irs;   /* channel_count * seat_count entries, channel-major */
} n60_correct_problem;

typedef struct n60_correct_design_params {
    uint32_t struct_size;
    uint32_t mode;                    /* N60_CORRECT_MODE_* */
    double correction_low_hz;         /* 20 */
    double correction_high_hz;        /* 20000 */
    double smoothing_octaves;         /* power-domain smoothing of the measured magnitude; 1/6 */
    double max_boost_db;              /* 6 */
    double max_cut_db;                /* 12 */
    double fdw_cycles_low;            /* window width in cycles at and below fdw_knee_hz; 15 */
    double fdw_cycles_high;           /* cycles at 20 kHz; 5 */
    double fdw_knee_hz;               /* 200 */
    double spread_threshold_db;       /* seat-to-seat spread above which the boost limit is reduced; 6 */
    double phase_limit_hz;            /* excess phase is corrected only below this; 500 (100 .. 2000) */
    double coherence_low;             /* coherence below which no phase is corrected; 0.6 */
    double coherence_high;            /* coherence at which phase is fully corrected; 0.8 */
    const double *target_frequencies_hz; /* target curve (log-frequency interpolation); NULL: flat */
    const double *target_gain_db;
    uint32_t target_points;
    /* ABI v9 (E38 S1, Q2 hybrid): N60_CORRECT_GRID_POINTS magnitudes in dB on the correction grid, for example a
     * moving-microphone average. NULL (or a struct_size that ends before this field): the measured magnitude is the
     * seats' weighted power average, as before. Set: the measured magnitude is this response, power-smoothed by
     * smoothing_octaves like a seat; the seat spread, excess phase and coherence still come from the seats. */
    const double *measured_db_override;
    /* ABI v12 (E30 S2): correction strength, 0..1. Scales the correction magnitude in dB and the excess-phase correction
     * by the same factor after the boost and cut limits and the range edge. 1 (the default; also read when struct_size
     * ends before this field) is the v11 design bit for bit; 0 writes exactly 0 dB and 0 rad. Modes
     * N60_CORRECT_MODE_EXCESS_PHASE_ONLY (timing only) ignore it. Out of range or non-finite is an argument error. */
    double strength;
} n60_correct_design_params;

void n60_correct_design_defaults(uint32_t mode, n60_correct_design_params *params);

/* A design on the correction grid: independent of sample rate. All arrays hold GRID_POINTS values. */
typedef struct n60_correct_design_grid {
    double *correction_db;            /* magnitude of the correction */
    double *correction_phase_rad;     /* extra (excess-phase) correction phase; 0 in minimum-phase mode */
    double *coherence;                /* R(f), the weighted seat phase coherence */
    double *measured_db;              /* smoothed weighted power-average response used for the design */
    double *seat_spread_db;           /* max - min seat level */
    double *boost_limit_db;           /* the boost limit actually applied */
} n60_correct_design_grid;

/*
 * Excess phase of one seat on the grid in radians: the windowed phase less the minimum phase of
 * its magnitude, after the residual pure delay and constant phase are removed by a linear fit
 * from 100 Hz to 1 kHz.
 */
int32_t n60_correct_seat_excess_phase(const n60_correct_problem *problem, uint32_t channel, uint32_t seat,
                                      const n60_correct_design_params *params, double *phase_rad,
                                      uint32_t capacity);

int32_t n60_correct_design_channel(const n60_correct_problem *problem, uint32_t channel,
                                   const n60_correct_design_params *params, n60_correct_design_grid *grid);

/*
 * Default seat weights (design note 3): 1 for every seat, 2 for the main seat. Writes seat_count
 * values; main_seat >= seat_count gives all ones.
 */
int32_t n60_correct_default_seat_weights(uint32_t seat_count, uint32_t main_seat, double *weights, uint32_t capacity);

/*
 * Each seat's contribution to the multi-seat phase coherence of one channel, for the UI: the
 * weight-free mean of cos(angle between the seat's excess-phase phasor and the weighted mean
 * phasor), taken over the grid points below the phase limit where the coherence ramp g(R) is
 * above 0 and weighted by g(R). 1 means the seat agrees with the correction, 0 or below means it
 * disagrees. Writes seat_count values; a seat with zero weight, or a channel with no coherent
 * points, gives 0.
 */
int32_t n60_correct_seat_coherence_contribution(const n60_correct_problem *problem, uint32_t channel,
                                                const n60_correct_design_params *params, double *contribution,
                                                uint32_t capacity);

/* ---- Latency modes (design note 4) ---- */

#define N60_CORRECT_LATENCY_VIDEO 0u      /* minimum phase, low latency */
#define N60_CORRECT_LATENCY_MUSIC_20MS 1u /* mixed phase, budget 20 ms */
#define N60_CORRECT_LATENCY_MUSIC_50MS 2u /* mixed phase, budget 50 ms (default music mode) */
#define N60_CORRECT_LATENCY_MUSIC_100MS 3u
/* Upper bound on the latency video mode adds at any rate. */
#define N60_CORRECT_VIDEO_MAX_LATENCY_SECONDS 0.005

/*
 * Resolves a latency mode to the design mode (N60_CORRECT_MODE_*) and the budget L in seconds
 * (0 in video mode). Either output may be NULL. Unknown modes return ERR_ARGUMENT.
 */
int32_t n60_correct_latency_mode(uint32_t latency_mode, uint32_t *design_mode, double *budget_seconds);

/*
 * Tap count that holds the budget at a rate: the budget plus the response tail (120 ms in music
 * modes, 40 ms in video mode), rounded up to a multiple of 64 and capped at N60_CORRECT_MAX_TAPS.
 */
uint32_t n60_correct_latency_mode_tap_count(uint32_t latency_mode, double sample_rate);

/* ---- 4. Synthesis, declared latency and the pre-ringing audit ---- */

typedef struct n60_correct_synth_params {
    uint32_t struct_size;
    uint32_t mode;
    double sample_rate;
    uint32_t tap_count;             /* 1 .. N60_CORRECT_MAX_TAPS; must exceed the latency */
    double latency_seconds;         /* the budget L; rounded to whole frames; 0 in minimum-phase mode */
    double tail_taper_fraction;     /* 0.10 */
    /* ABI v10 (E38 S4): the band over which an excess-phase-only filter is checked to be all-pass (the design's
     * correction_low_hz and correction_high_hz; the top is limited to 0.45 fs). Defaults 20 Hz and 20 kHz; a
     * struct_size that ends before these fields means the defaults. Read only in N60_CORRECT_MODE_EXCESS_PHASE_ONLY. */
    double correction_low_hz;
    double correction_high_hz;
} n60_correct_synth_params;

void n60_correct_synth_defaults(uint32_t mode, double sample_rate, uint32_t tap_count, double latency_seconds,
                                n60_correct_synth_params *params);

typedef struct n60_correct_synth_report {
    uint32_t declared_latency_frames;  /* exactly round(latency_seconds * sample_rate) */
    double peak_gain_db;               /* largest positive gain of the taps, for headroom */
    uint32_t effective_latency_frames; /* mixed phase: the declared latency; minimum phase: the tap peak position */
    /* ABI v10 (E38 S4): in N60_CORRECT_MODE_EXCESS_PHASE_ONLY, the largest |20 log10 |H(f)|| of the taps at 1/48-octave
     * points from correction_low_hz to min(correction_high_hz, 0.45 fs), the end point included; 0 in other modes. Filled
     * also when the design is refused with N60_CORRECT_ERR_NOT_ALLPASS. */
    double allpass_deviation_db;
} n60_correct_synth_report;

/*
 * Synthesises a design into taps at any sample rate. Correction above the grid is unity. In
 * N60_CORRECT_MODE_EXCESS_PHASE_ONLY (ABI v10) the taps are written and then checked: N60_CORRECT_ERR_NOT_ALLPASS when
 * allpass_deviation_db exceeds N60_CORRECT_ALLPASS_LIMIT_DB (the taps must not be deployed); the two-band synthesis does
 * the same on its combined response.
 */
int32_t n60_correct_synthesize(const n60_correct_synth_params *params, const n60_correct_design_grid *grid,
                               float *taps, uint64_t capacity, n60_correct_synth_report *report);

/*
 * Two-band synthesis (ABI v2, E10 S8): the same design as n60_correct_synthesize, realised for N60_STAGE_ROOM_FIR_TWO_BAND
 * so a long filter fits the 32768-tap stage limit at every rate. params->tap_count is the whole span in full-rate frames
 * (latency plus tail, up to N60_CORRECT_MAX_TAPS) and params->latency_seconds the budget L. D is the stage's decimation
 * (1, 2, 4, 8, 16, 32: fs / D is 11.025 or 12 kHz), chosen with n60_correct_two_band_decimation.
 * The low band (0 to 0.18 fs / D, raised-cosine hand-over from 0.10 fs / D) is carried by the low taps at fs / D, divided by
 * the resampler's own in-band response; the full-rate taps carry the rest, after a pure delay of extra_delay_frames
 * (= L - ramp). declared_latency_frames is L, exactly; the stage reports it as capacityFrames.
 * Writes full_tap_count taps (<= 32768) and low_tap_count taps (<= 32768). D == 1 is refused (use n60_correct_synthesize).
 */
typedef struct n60_correct_two_band_report {
    uint32_t decimation;
    uint32_t extra_delay_frames;       /* E */
    uint32_t full_tap_count;           /* N */
    uint32_t low_tap_count;            /* M */
    uint32_t declared_latency_frames;  /* L */
    double peak_gain_db;               /* of the combined response, for headroom */
    double allpass_deviation_db;       /* ABI v10 (E38 S4): as in n60_correct_synth_report, of the combined response */
} n60_correct_two_band_report;

/* The decimation that makes fs / D 11.025 or 12 kHz (1 below 16 kHz). */
uint32_t n60_correct_two_band_decimation(double sample_rate);

int32_t n60_correct_synthesize_two_band(const n60_correct_synth_params *params, const n60_correct_design_grid *grid,
                                        float *full_taps, uint64_t full_capacity, float *low_taps, uint64_t low_capacity,
                                        n60_correct_two_band_report *report);

/*
 * Linear-phase (zero-phase, delayed) synthesis of an amplitude given as a function (ABI v3, E8 S7): the crossover designer's
 * route to N60_STAGE_DRIVER_FIR. amplitude(hz, user) is the real, non-negative zero-phase gain; the result is that gain
 * delayed by exactly group_delay_frames L, windowed with a Blackman window over 2 L + 1 frames (the Speaker Optimizer's
 * linear-phase window). Unlike the grid designs it needs no 20 Hz to 20 kHz grid, so a high-pass or low-pass may fall
 * anywhere. Two windowed designs of complementary amplitudes (a * a + b * b = 1 pairs such as Linkwitz-Riley) still sum to
 * a delay of exactly L, because windowing is linear and the window is 1 at its centre.
 *
 * Single band (decimation 1) when 2 L + 1 <= 32768: full_tap_count = 2 L + 1, low_tap_count = 0, extra_delay_frames 0,
 * for N60_STAGE_DRIVER_FIR. Otherwise two-band for N60_STAGE_DRIVER_FIR_TWO_BAND with the decimation of
 * n60_correct_two_band_decimation: the full-rate taps cover the centre +-K (K = 10 ms, at most L) after a pure delay of
 * E = L - K frames and carry the response above the hand-over (0.10 to 0.18 of fs / D); the low taps carry the rest. The
 * report holds the stage parameters. Writes no more than the capacities. L is 1 .. 2^18 and the sample rate 8 to 768 kHz.
 */
typedef double (*n60_correct_amplitude_fn)(double hz, void *user);

int32_t n60_correct_synthesize_linear_phase(double sample_rate, uint32_t group_delay_frames, n60_correct_amplitude_fn amplitude,
                                            void *user, float *full_taps, uint64_t full_capacity, float *low_taps,
                                            uint64_t low_capacity, n60_correct_two_band_report *report);

/*
 * Optional band limit for the linear-phase synthesis (ABI v3, E8 S8b): the Speaker Optimizer's measurement-band edge taper.
 * The gain in dB is scaled by t(f) = min(clamp(log2(f / low_hz) / edge_octaves), clamp(log2(high_hz / f) / edge_octaves)),
 * so the response is 0 dB outside (low_hz, high_hz) and the full requested gain edge_octaves inside each edge
 * (the optimizer uses 1/3). Pass NULL for no band limit; n60_correct_synthesize_linear_phase does, so crossover output is unchanged.
 */
typedef struct n60_correct_band_taper {
    double low_hz;
    double high_hz;
    double edge_octaves;
} n60_correct_band_taper;

int32_t n60_correct_synthesize_linear_phase_banded(double sample_rate, uint32_t group_delay_frames,
                                                   n60_correct_amplitude_fn amplitude, void *user,
                                                   const n60_correct_band_taper *taper, float *full_taps, uint64_t full_capacity,
                                                   float *low_taps, uint64_t low_capacity, n60_correct_two_band_report *report);

/*
 * Single-band cap (ABI v4, E9 S4). As n60_correct_synthesize_linear_phase_banded, with max_single_band_taps either
 * N60_CORRECT_STAGE_TAPS (today: a span above it is two-band) or up to N60_CORRECT_STAGE_TAPS_LONG (a span 2 L + 1 up to
 * the cap is single band; a longer one returns N60_CORRECT_ERR_TOO_LONG, never two-band). The banded function above is this
 * with N60_CORRECT_STAGE_TAPS, unchanged.
 */
int32_t n60_correct_synthesize_linear_phase_capped(double sample_rate, uint32_t group_delay_frames,
                                                   n60_correct_amplitude_fn amplitude, void *user,
                                                   const n60_correct_band_taper *taper, uint32_t max_single_band_taps,
                                                   float *full_taps, uint64_t full_capacity, float *low_taps,
                                                   uint64_t low_capacity, n60_correct_two_band_report *report);

/*
 * Which stage carries a design of span_frames full-rate taps (ABI v4, E9 S4): single band when it fits max_single_band_taps
 * (N60_CORRECT_STAGE_TAPS .. N60_CORRECT_STAGE_TAPS_LONG), two-band above N60_CORRECT_STAGE_TAPS with the short cap (up to
 * N60_CORRECT_MAX_TAPS), and N60_CORRECT_ERR_TOO_LONG otherwise (always, above the cap, with the long cap). Callers use this
 * for the room and Speaker Optimizer stage choice instead of a hard-coded 32768.
 */
typedef struct n60_correct_stage_plan {
    uint32_t two_band;   /* 1: N60_STAGE_ROOM_FIR_TWO_BAND */
    uint32_t tap_count;  /* the span */
} n60_correct_stage_plan;

int32_t n60_correct_plan_stage(uint64_t span_frames, uint32_t max_single_band_taps, n60_correct_stage_plan *plan);

/* A short, stable reason for a status code, for the UI. Never NULL. */
const char *n60_correct_status_name(int32_t status);

/*
 * The magnitude (dB) and the delay-removed phase of the stage's combined response for given taps, evaluated analytically
 * (full path, low path through the resampler's in-band response). frequencies_hz in, magnitude_db and phase_rad out;
 * the phase has the declared latency L removed. Used to verify a published design against its prediction.
 */
int32_t n60_correct_two_band_response(double sample_rate, uint32_t decimation, uint32_t extra_delay_frames,
                                      uint32_t declared_latency_frames, const float *full_taps, uint32_t full_tap_count,
                                      const float *low_taps, uint32_t low_tap_count, const double *frequencies_hz,
                                      uint32_t count, double *magnitude_db, double *phase_rad);

typedef struct n60_correct_prering_band {
    double centre_hz;
    double level_db;                   /* worst pre-peak envelope relative to the band peak */
    double margin_db;                  /* worst level above the allowed level; > 0 fails */
    double window_seconds;             /* exempt interval before the peak: max(2 ms, 2 / f) */
    uint32_t failed;
} n60_correct_prering_band;

typedef struct n60_correct_prering_report {
    uint32_t band_count;
    uint32_t failed_count;
    int32_t first_failed_band;         /* index into bands, -1 when all pass */
    double limit_db;                   /* -30 */
    n60_correct_prering_band bands[N60_CORRECT_MAX_BANDS];
} n60_correct_prering_report;

/*
 * Predicted corrected response at one seat (the seat IR convolved with the taps), analysed per
 * third-octave band between low_hz and high_hz. A band fails when its envelope before
 * t_peak - max(2 ms, 2 / f) rises above 30 dB below the band peak (allowing for the analysis
 * filter's own spread). Returns OK with the report filled; the caller decides what to block.
 */
int32_t n60_correct_audit_prering(const n60_correct_seat_ir *seat, double sample_rate, const float *taps,
                                  uint32_t tap_count, double low_hz, double high_hz,
                                  n60_correct_prering_report *report);

/* Output reports carry no struct_size: a caller must be built against the header of the core it links (ABI v10 grew
 * n60_correct_synth_report, which moved `prering` below). */
typedef struct n60_correct_channel_report {
    n60_correct_synth_report synth;
    n60_correct_prering_report prering;
} n60_correct_channel_report;

/*
 * One call: design the channel on the grid, synthesise at the problem's rate, audit at the main
 * seat. Returns N60_CORRECT_ERR_PRERINGING (taps written but not to be deployed) when a band
 * fails; minimum-phase mode skips the audit. In N60_CORRECT_MODE_EXCESS_PHASE_ONLY (ABI v10) the all-pass check uses
 * the design's correction_low_hz and correction_high_hz, and N60_CORRECT_ERR_NOT_ALLPASS (taps written but not to be
 * deployed, no audit) is returned when it fails.
 */
int32_t n60_correct_design_channel_taps(const n60_correct_problem *problem, uint32_t channel,
                                        const n60_correct_design_params *design,
                                        const n60_correct_synth_params *synth, float *taps, uint64_t capacity,
                                        n60_correct_channel_report *report);

/* ---- 5. Joint bass optimiser (E10 S6, design note 7) ----
 *
 * Offline, deterministic (fixed summation order, fixed starts, no threads or randomness, so bit-identical across
 * runs on one build). The problem is the same n60_correct_problem: every channel (mains and subwoofers) measured at
 * every seat in one time reference, so the inter-channel delay is in the data. The model of the system at seat k is
 *
 *     Y_k(f) = sum_n A_n(f) X_n(f) H_kn(f),   A_n(f) = C_n(f) 10^(g_n/20) (+1 or -1) e^(-j 2 pi f d_n)
 *
 * where C_n is the analytic BASS_MGMT crossover response (Linkwitz-Riley 4: high-pass for a main, low-pass for a sub,
 * for one mono bass signal of unit level; the bass-sum normalisation of the sub lane is applied by the caller that
 * publishes the gains), d_n the channel delay, g_n its gain, and X_n the channel's low-frequency correction on the
 * correction grid (unity outside the correction band). Two steps:
 *   (i)  delay, gain and polarity of every channel with a free degree of freedom: a grid search by coordinate descent
 *        from fixed starts, then Levenberg-Marquardt polish of the continuous delays and gains, on the log-magnitude
 *        spread of the seat responses across the fit band;
 *   (ii) per bin, the weighted regularised least squares  min sum_k w_k |sum_n B_kn X_n - T_k|^2 + lambda sum_n
 *        |X_n - 1|^2  (regularised towards unity, so a channel that cannot help keeps its response), with |X_n| capped
 *        at the boost limit (active set, fixed order). T_k is the target level (the shared target curve at the fitted
 *        mean level) with each seat's own phase, refined by reweighting the seats by 1/|Y_k|^2 so the error follows the
 *        log magnitude; a regularisation ladder is tried and a candidate is kept only if it beats unity. The solved
 *        filters are smoothed over +-3 bins (a sixteenth of an octave) so they fit a latency budget, then given a
 *        third-octave raised-cosine transition to unity at the edges of the correction band.
 * The result corrects magnitude and cancellation between channels, not an invented phase.
 * The output is static: filters (as correction-grid designs for n60_correct_synthesize), delays, gains and
 * polarities. It is not active decay cancellation.
 */
#define N60_CORRECT_MAX_BASS_CHANNELS 16u
#define N60_CORRECT_BASS_ROLE_MAIN 0u
#define N60_CORRECT_BASS_ROLE_SUB 1u
/* Timing tiers recorded by E11 (same values as N60_MEASURE_TIMING_*). Tier 3 blocks the design. */
#define N60_CORRECT_TIMING_LOOPBACK 1u
#define N60_CORRECT_TIMING_ACOUSTIC 2u
#define N60_CORRECT_TIMING_NONE 3u

typedef struct n60_correct_bass_channel {
    uint32_t role;           /* N60_CORRECT_BASS_ROLE_* */
    uint32_t free_delay;     /* 1: the optimiser may set the delay */
    uint32_t free_gain;      /* 1: it may set the gain */
    uint32_t free_polarity;  /* 1: it may invert the polarity */
    double min_gain_db;      /* gain range when free */
    double max_gain_db;
} n60_correct_bass_channel;

/* A sub: all three free, gain -12 .. +6 dB. A main: delay free; gain and polarity fixed at 0 dB and normal. */
void n60_correct_bass_channel_defaults(uint32_t role, n60_correct_bass_channel *channel);

typedef struct n60_correct_bass_params {
    uint32_t struct_size;
    uint32_t timing_tier;          /* N60_CORRECT_TIMING_*; NONE returns N60_CORRECT_ERR_TIMING */
    const n60_correct_bass_channel *channels; /* channel_count entries; required */
    double crossover_hz;           /* the BASS_MGMT crossover; 80 */
    double fit_low_hz;             /* 20 */
    double fit_high_hz;            /* the step (i) fit band and the report band end; 0: 1.5 * crossover_hz */
    double fir_high_hz;            /* the correction (filter) band end; 0: 2 * crossover_hz (crossover + 1 octave) */
    double max_delay_seconds;      /* 0.02 */
    double max_boost_db;           /* 6: cap on |X_n| */
    double regularisation;         /* lambda relative to the mean channel power; 0.01 */
    double ir_seconds;             /* use only this much of every IR (half-Hann fade over the last quarter); 0: all */
    const double *target_frequencies_hz; /* shared target (dB, log-frequency interpolation); NULL: flat */
    const double *target_gain_db;
    uint32_t target_points;
    /* ABI v11 (E38 S11, design note I5.2): the BASS_MGMT split family and order the system really uses (mains
     * high-pass and sub low-pass alike, analogue prototype of n60/xover.h at s = j f / crossover_hz). Order 0 (the
     * default, or a struct_size that ends before these fields) and Linkwitz-Riley 4 both use the v10 LR4 arithmetic,
     * bit-identical. Family N60_XOVER_FAMILY_* (0 Butterworth, 1 Bessel, 2 Linkwitz-Riley); orders as n60/xover.h. */
    uint32_t crossover_family;
    uint32_t crossover_order;
} n60_correct_bass_params;

void n60_correct_bass_defaults(const n60_correct_bass_channel *channels, n60_correct_bass_params *params);

typedef struct n60_correct_bass_channel_result {
    double delay_seconds;     /* the delay actually deployed: delay_frames / sample_rate; the earliest channel is 0 */
    uint32_t delay_frames;
    double gain_db;
    uint32_t polarity_invert; /* 0 normal, 1 inverted */
    double peak_boost_db;     /* largest boost of the low-frequency filter X_n (<= max_boost_db) */
    double peak_gain_db;      /* largest of the channel's gain plus the filter's boost, per grid point */
    double headroom_db;       /* max(0, peak_gain_db): attenuation needed so this channel cannot clip */
} n60_correct_bass_channel_result;

typedef struct n60_correct_bass_report {
    uint32_t channel_count;
    uint32_t seat_count;
    /* Seat-to-seat standard deviation of the level in dB, averaged over the grid points of the fit band: the
     * uncorrected system (no delay, gain 0 dB, normal polarity, X = 1), after step (i), and after step (ii). */
    double seat_std_before_db;
    double seat_std_aligned_db;
    double seat_std_after_db;
    /* RMS deviation of the seat levels from the target (mean level removed), same three stages. */
    double target_rms_before_db;
    double target_rms_after_db;
    double reference_level_db;     /* the fitted mean level the target is placed at */
    double headroom_db;            /* the largest channel headroom */
    uint32_t boost_limited_bins;   /* grid points where the boost cap was active on any channel */
    n60_correct_bass_channel_result channels[N60_CORRECT_MAX_BASS_CHANNELS];
} n60_correct_bass_report;

/*
 * Optimises the bass of every channel jointly. `grids` holds channel_count designs whose correction_db and
 * correction_phase_rad arrays (GRID_POINTS values) are written (the phase is the extra phase of
 * n60_correct_synthesize: the filter's phase less the minimum phase of its magnitude, unwrapped); the other
 * arrays may be NULL and are set to 0 (boost_limit_db: the cap). `before_db` / `after_db` are
 * optional (seat_count * GRID_POINTS values, seat-major, absolute level in dB) predicted seat responses of the
 * uncorrected and the optimised system. Errors: ERR_TIMING (tier NONE), ERR_ARGUMENT, ERR_NONFINITE, ERR_ALLOC.
 * main_seat is not used: seats are weighted only by their weights.
 */
int32_t n60_correct_bass_optimise(const n60_correct_problem *problem, const n60_correct_bass_params *params,
                                  n60_correct_design_grid *grids, n60_correct_bass_report *report,
                                  double *before_db, double *after_db);

/*
 * Section 6 (E8 A6a): deterministic search for the multi-subwoofer optimiser (delay, gain and polarity).
 *
 * Offline only (control or worker thread); allocates at entry, never from an audio callback. The input is a
 * precomputed table: the complex response of every sub at every seat and bin at unit gain, zero extra delay and
 * normal polarity (measured magnitude, phase and arrival included). Sub s at seat n and bin b contributes
 *   sign * 10^(gain_db / 20) * H[s][n][b] * exp(-j 2 pi f_b delay_s)
 * and the seat level is 10 log10 |sum over subs|^2. The objective is
 *   target_error_weight * E_w[(L - target)^2] + seat_variance_weight * Var_w[L], averaged over bins,
 *   plus boost_regularisation * sum over subs of max(0, gain_db)^2.
 * The search is a multi-start local search on the delay x gain x polarity grid. Start 0 first runs
 * `greedy_passes` cyclic coordinate sweeps (per sub: delay x polarity, then gain), then every start improves by
 * best-improvement moves (one sub, a relative delay between two subs, a swap of two subs' settings) with a strict
 * improvement test, so the result is never worse than the coordinate sweeps. The starts are fixed patterns and a
 * fixed-seed SplitMix64 stream (seed 0x4E36304D53). The smallest delay is shifted to 0, and the delay span is at
 * most min(grid span, 0.5 / smallest bin spacing). No threads, no randomness beyond the fixed seed, fixed
 * summation order: two runs give identical bits. Errors: ERR_ARGUMENT, ERR_NONFINITE, ERR_CAPACITY, ERR_ALLOC.
 */
#define N60_CORRECT_MULTISUB_MAX_SUBS 8u
#define N60_CORRECT_MULTISUB_MAX_DELAYS 4096u
#define N60_CORRECT_MULTISUB_MAX_GAINS 512u
#define N60_CORRECT_MULTISUB_SEED 0x4E36304D53ull

typedef struct n60_correct_multisub_problem {
    uint32_t struct_size;
    uint32_t sub_count;   /* 1 .. N60_CORRECT_MULTISUB_MAX_SUBS */
    uint32_t seat_count;
    uint32_t bin_count;
    const double *response_re; /* sub_count * seat_count * bin_count, [sub][seat][bin] */
    const double *response_im;
    const double *frequency_hz; /* bin_count, > 0 */
    const double *target_db;    /* bin_count */
    const double *seat_weight;  /* seat_count; 0 excludes the seat; at least one positive */
    const double *delay_seconds; uint32_t delay_count; /* ascending grid, delay_seconds[0] == 0 */
    const double *gain_db; uint32_t gain_count;        /* gain grid, ascending */
    double target_error_weight;
    double seat_variance_weight;
    double boost_regularisation;
    uint32_t greedy_passes;     /* 1 .. 8 */
    uint32_t starts;            /* 1 .. 64 */
    uint32_t rounds;            /* 1 .. 64 */
    uint64_t evaluation_budget; /* candidate evaluations; checked between rounds and starts */
} n60_correct_multisub_problem;

typedef struct n60_correct_multisub_result {
    uint32_t struct_size;
    uint32_t delay_index[N60_CORRECT_MULTISUB_MAX_SUBS];
    uint32_t gain_index[N60_CORRECT_MULTISUB_MAX_SUBS];
    uint32_t polarity[N60_CORRECT_MULTISUB_MAX_SUBS]; /* 1 inverted */
    double objective;
    double target_error;
    double seat_variance;
    uint64_t evaluations;
    uint32_t starts_run;
    uint32_t budget_exhausted;
    uint32_t delay_count_used; /* delay grid points kept after the span bound */
} n60_correct_multisub_result;

int32_t n60_correct_multisub_search(const n60_correct_multisub_problem *problem, n60_correct_multisub_result *result);

/*
 * Section 6 (E8 A6b): EQ stage of the multi-subwoofer optimiser, run after the delay, gain and polarity are fixed.
 *
 * Offline only; allocates at entry. The table holds the final complex response of every sub at every seat and bin
 * (gain, delay and polarity applied, EQ 0 dB). Each sub gets an EQ level from `eq_db` (ascending grid) at every bin.
 * The objective is the global objective of section 6 (target error and seat variance averaged over bins, plus
 * eq_regularisation / (subs * bins) * sum v^2 and eq_smoothness / (subs * bins) * sum (v[b] - v[b-1])^2; the boost
 * term is constant here). Start 0 runs `passes` per-bin, per-sub sweeps; with passes > 0, rounds of an exact
 * per-sub Viterbi pass over the bins and a joint two-sub move at each bin follow, each accepting strict
 * improvements only, so the result is never worse than start 0. Feasible levels: adjacent bins differ by at most
 * max(max_slope_db_per_octave * |log2(f_b / f_(b-1))|, smallest grid step); no positive level at a bin where an
 * active seat is more than null_guard_db below target with all EQ at 0 dB. The budget counts bin evaluations and
 * is checked between rounds. No threads, no randomness: two runs give identical bits.
 * Errors: ERR_ARGUMENT, ERR_NONFINITE, ERR_CAPACITY, ERR_ALLOC.
 */
#define N60_CORRECT_MULTISUB_MAX_EQ_BINS 128u
#define N60_CORRECT_MULTISUB_MAX_EQ_LEVELS 64u

typedef struct n60_correct_multisub_eq_problem {
    uint32_t struct_size;
    uint32_t sub_count;
    uint32_t seat_count;
    uint32_t bin_count; /* 1 .. N60_CORRECT_MULTISUB_MAX_EQ_BINS */
    const double *response_re; /* sub_count * seat_count * bin_count, [sub][seat][bin] */
    const double *response_im;
    const double *frequency_hz;
    const double *target_db;
    const double *seat_weight;
    const double *eq_db; uint32_t eq_count; /* ascending, 1 .. N60_CORRECT_MULTISUB_MAX_EQ_LEVELS */
    double target_error_weight;
    double seat_variance_weight;
    double eq_regularisation;
    double eq_smoothness;
    double max_slope_db_per_octave;
    double null_guard_db;
    uint32_t passes; /* 0 .. 8: start-0 sweeps; 0 leaves the EQ at 0 dB and skips the rounds */
    uint32_t rounds; /* 1 .. 32 */
    uint64_t evaluation_budget;
} n60_correct_multisub_eq_problem;

typedef struct n60_correct_multisub_eq_result {
    uint32_t struct_size;
    uint32_t eq_index[N60_CORRECT_MULTISUB_MAX_SUBS][N60_CORRECT_MULTISUB_MAX_EQ_BINS];
    double objective;
    double target_error;
    double seat_variance;
    uint64_t evaluations;
    uint32_t rounds_run;
    uint32_t budget_exhausted;
} n60_correct_multisub_eq_result;

int32_t n60_correct_multisub_eq_search(const n60_correct_multisub_eq_problem *problem, n60_correct_multisub_eq_result *result);

/* ---- 7. Room-correction FIR design maths (E21 S6a, S6b; ABI v5) ----------------------------------------------------------
 * The numbers-to-numbers part of RoomCorrectionFIRDesigner and the target designer: target curves (parse, built-ins,
 * interpolation), magnitude smoothing, the correction preview (target minus smoothed response with limits, null protection
 * and edge taper), the spectrum of a finished FIR on the response grid, the recommended headroom and the deployment scale.
 * Control thread only; allocates freely, never from an audio callback. Double precision throughout; fixed summation order.
 * Each failure returns one of the codes below and writes nothing past the arguments it names. */
#define N60_CORRECT_ERR_TARGET_POINTS (-9)   /* fewer than two unique target points */
#define N60_CORRECT_ERR_TARGET_CURVE (-10)   /* not finite and strictly increasing */
#define N60_CORRECT_ERR_RESPONSE (-11)       /* empty, mismatched, non-finite or non-increasing response */
#define N60_CORRECT_ERR_GRID (-12)           /* left and right responses use different frequency grids */
#define N60_CORRECT_ERR_SMOOTHING (-13)
#define N60_CORRECT_ERR_RANGE (-14)          /* correction range invalid */
#define N60_CORRECT_ERR_BOOST (-15)
#define N60_CORRECT_ERR_CUT (-16)
#define N60_CORRECT_ERR_TAP_COUNT (-17)
#define N60_CORRECT_ERR_USABLE (-18)         /* measured usable range invalid */
#define N60_CORRECT_ERR_NO_RANGE (-19)       /* the correction range does not overlap the usable range */
#define N60_CORRECT_ERR_PARSE_EMPTY (-20)    /* no data line in the target text */
#define N60_CORRECT_ERR_PARSE_LINE (-21)     /* malformed line; *error_line holds its 1-based number */
#define N60_CORRECT_ERR_PARSE_FREQUENCY (-22)
#define N60_CORRECT_ERR_PARSE_GAIN (-23)
#define N60_CORRECT_ERR_HEADROOM (-24)
#define N60_CORRECT_ERR_TRANSFORM (-25)      /* the FIR design transform would be larger than allowed */

#define N60_CORRECT_BUILTIN_TARGETS 3u       /* 0 flat, 1 gentle downward tilt, 2 bass shelf and tilt */
#define N60_CORRECT_BUILTIN_TARGET_MAX_POINTS 5u
#define N60_CORRECT_NARROW_NULL_START_DB 6.0
#define N60_CORRECT_EDGE_TAPER_OCTAVES (1.0 / 6.0)
#define N60_CORRECT_FIR_MIN_TRANSFORM 16384u
#define N60_CORRECT_FIR_OVERSAMPLING 8u

/* Points of a built-in target (ascending Hz and dB). capacity >= N60_CORRECT_BUILTIN_TARGET_MAX_POINTS. */
int32_t n60_correct_builtin_target(uint32_t index, double *frequency_hz, double *gain_db, uint32_t capacity,
                                   uint32_t *count);

/* Parses "frequency gain" text (comma or whitespace separated, one pair per line; lines starting with #, ;, * or // are
 * comments; duplicate frequencies are averaged; the result is sorted). text is UTF-8, not NUL terminated; length is in
 * bytes. Lines break at U+000A to U+000D, U+0085, U+2028 and U+2029 (Foundation's CharacterSet.newlines; a CRLF pair
 * counts two line numbers); fields split at tab and the Unicode space separators (CharacterSet.whitespaces). Numbers take
 * Swift's Double(String) forms (sign, decimal, exponent, 0x hex, inf, infinity, nan) and never depend on the process
 * locale (std::from_chars). Off-thread: allocates; under -fno-exceptions an allocation failure ends the process, as the
 * Swift parser's would (E21 G9). */
int32_t n60_correct_target_parse(const char *text, uint64_t length, double *frequency_hz, double *gain_db,
                                 uint32_t capacity, uint32_t *count, uint32_t *error_line);

/* Piecewise-linear in log frequency, held outside the curve. Validates the curve and every query. */
int32_t n60_correct_target_interpolate(const double *frequency_hz, const double *gain_db, uint32_t count,
                                       const double *query_hz, uint32_t query_count, double *out_db);

/* Raised-cosine smoothing over `octaves` (0 copies). */
int32_t n60_correct_magnitude_smooth(const double *frequency_hz, const double *magnitude_db, uint32_t count,
                                     double octaves, double *out_db);

typedef struct n60_correct_preview_params {
    uint32_t struct_size;
    uint32_t has_usable_low;
    uint32_t has_usable_high;
    uint32_t tap_count;
    uint32_t tap_limit;         /* the largest tap count the caller's convolver accepts */
    double usable_low_hz;
    double usable_high_hz;
    double correction_low_hz;
    double correction_high_hz;
    double smoothing_octaves;
    double maximum_boost_db;
    double maximum_cut_db;
    /* ABI v12 (E30 S2): correction strength 0..1 scaling both correction curves after the limits and edge taper.
     * 1 (also read when struct_size ends before this field) is the v11 preview bit for bit; 0 gives exactly 0 dB. */
    double strength;
} n60_correct_preview_params;

/* Caller-provided arrays of `count` doubles each. The right grid must match the left within max(1e-6, 1e-9 f) Hz. */
typedef struct n60_correct_preview_out {
    double *target_db;
    double *smoothed_left_db;
    double *smoothed_right_db;
    double *left_correction_db;
    double *right_correction_db;
    double effective_low_hz;
    double effective_high_hz;
    double maximum_positive_db;     /* at least 0 */
    double estimated_headroom_db;
} n60_correct_preview_out;

int32_t n60_correct_preview(const n60_correct_preview_params *params, const double *frequency_hz, uint32_t count,
                            const double *left_db, const double *right_frequency_hz, const double *right_db, const double *target_frequency_hz,
                            const double *target_gain_db, uint32_t target_count, n60_correct_preview_out *out);

/* Rounds a positive peak up to the next half dB with 0.25 dB margin; 0 when not positive. */
double n60_correct_recommended_headroom_db(double maximum_positive_db);

/* Analysis transform size for a tap count (power of two). N60_CORRECT_ERR_TAP_COUNT or N60_CORRECT_ERR_TRANSFORM. */
int32_t n60_correct_fir_transform_size(uint32_t tap_count, uint32_t tap_limit, uint32_t *size);

/* Magnitude of the FIR zero padded to transform_size, sampled at frequency_hz (linear interpolation of bin magnitudes),
 * and the largest positive gain over bins 0 .. size/2 in dB (0 when none). transform_size is a power of two >= tap_count. */
int32_t n60_correct_fir_response(const float *taps, uint32_t tap_count, double sample_rate, uint32_t transform_size,
                                 const double *frequency_hz, uint32_t count, double *out_db, double *maximum_positive_db);

/* taps * 10^(-headroom_db / 20), headroom_db finite and >= 0. */
int32_t n60_correct_scale_taps(const float *taps, uint32_t count, double headroom_db, float *out);

/* ---- 7b. Adaptive target generator (E21 S16, ABI v13) ----
 * The numbers-to-numbers part of IntelligentRoomTargetGenerator: a broad, editable target curve from measured evidence.
 * It heavily smooths the aggregate (2/3 octave), takes a median reference level between 300 Hz and 2 kHz, scores the
 * measurement confidence from each sample's quality and the spread across listening positions, estimates the bass
 * extension and the treble trend, builds a bass shelf and treble slope scaled by confidence and spread, clamps each anchor
 * to what the correction limits can reach and trims unreachable boundary anchors. Strings (labels, warnings) stay in the
 * shell; this reports flags and per-anchor numbers. Control thread only; allocates freely; deterministic. */
#define N60_CORRECT_ERR_EVIDENCE (-26)      /* a sample's response is invalid; out->error_sample names it (N60_CORRECT_NO_SAMPLE: not a sample) */
#define N60_CORRECT_ERR_NO_EVIDENCE (-27)
#define N60_CORRECT_ERR_NO_BAND (-28)       /* no trustworthy common correction band */
#define N60_CORRECT_ERR_PARAMETERS (-29)    /* invalid correction limits */
#define N60_CORRECT_NO_SAMPLE 0xFFFFFFFFu
#define N60_CORRECT_TARGET_MAX_ANCHORS 9u
#define N60_CORRECT_TARGET_ANALYSIS_SMOOTHING_OCTAVES (2.0 / 3.0)
#define N60_CORRECT_TARGET_MIN_CONFIDENCE 0.70
#define N60_CORRECT_TARGET_MAX_BASS_SHELF_DB 4.0
#define N60_CORRECT_TARGET_MIN_TREBLE_AT_20K_DB (-4.0)
#define N60_CORRECT_TARGET_MAX_TREBLE_AT_20K_DB (-1.0)
#define N60_CORRECT_TARGET_BASS_ROLL_OFF_DB (-6.0)
#define N60_CORRECT_TARGET_REFERENCE_LOW_HZ 300.0
#define N60_CORRECT_TARGET_REFERENCE_HIGH_HZ 2000.0
#define N60_CORRECT_TARGET_NEUTRAL 0u
#define N60_CORRECT_TARGET_WARM 1u
#define N60_CORRECT_TARGET_STUDIO 2u
#define N60_CORRECT_TARGET_FLAG_LOW_CONFIDENCE 1u   /* confidence below the minimum: aggressiveness was reduced */
#define N60_CORRECT_TARGET_FLAG_HIGH_VARIANCE 2u    /* mean spatial deviation above 3 dB */
#define N60_CORRECT_TARGET_FLAG_LIMITED_BASS 4u     /* bass extension above 80 Hz */
#define N60_CORRECT_TARGET_FLAG_SAFETY_CLAMP 8u     /* a requested boost or cut exceeded the limits */

typedef struct n60_correct_target_sample {
    const double *frequency_hz;   /* ascending, count points */
    const double *magnitude_db;
    uint32_t count;
    double weight;                /* samples with weight <= 0 are ignored by the statistics */
    uint32_t clipped;
    uint32_t sweep_complete;
    uint32_t has_snr;
    double snr_db;
    uint32_t has_usable_low;
    double usable_low_hz;
    uint32_t has_usable_high;
    double usable_high_hz;
    uint32_t has_direct_arrival;
} n60_correct_target_sample;

typedef struct n60_correct_intelligent_params {
    uint32_t struct_size;
    uint32_t preference;          /* N60_CORRECT_TARGET_NEUTRAL, WARM or STUDIO */
    double correction_low_hz;
    double correction_high_hz;
    double maximum_boost_db;
    double maximum_cut_db;
    /* Non-zero: every sample's response is validated first (non-negative finite weight, finite ascending grid) and the
     * aggregate is the weighted mean of the samples on the first sample's grid. Zero: the aggregate is given. */
    uint32_t samples_define_aggregate;
} n60_correct_intelligent_params;

typedef struct n60_correct_intelligent_out {
    uint32_t error_sample;        /* N60_CORRECT_ERR_EVIDENCE: the failing sample, or N60_CORRECT_NO_SAMPLE */
    uint32_t flags;               /* N60_CORRECT_TARGET_FLAG_* */
    uint32_t anchor_count;        /* every anchor before boundary trimming */
    uint32_t first_kept;          /* the target is anchors [first_kept, last_kept] */
    uint32_t last_kept;
    uint32_t low_boundary_moves;  /* anchors dropped from the low end */
    uint32_t high_boundary_moves;
    double anchor_hz[N60_CORRECT_TARGET_MAX_ANCHORS];
    double desired_db[N60_CORRECT_TARGET_MAX_ANCHORS];
    double feasible_db[N60_CORRECT_TARGET_MAX_ANCHORS];
    uint32_t clamped[N60_CORRECT_TARGET_MAX_ANCHORS];  /* |feasible - desired| above 0.05 dB */
    double confidence;
    double reference_level_db;
    double bass_extension_hz;
    double bass_shelf_db;
    double treble_at_20k_db;
    double effective_low_hz;
    double effective_high_hz;
    double mean_spatial_deviation_db;
    double maximum_boost_db;
    double maximum_cut_db;
} n60_correct_intelligent_out;

/* Aggregate (samples_define_aggregate == 0): the average of two responses on the same grid ((left + right) / 2),
 * given as left_frequency_hz/left_db and right_frequency_hz/right_db (same count, grids within max(1e-6, 1e-9 f));
 * N60_CORRECT_ERR_RESPONSE or N60_CORRECT_ERR_GRID otherwise. With samples_define_aggregate set the four pointers are
 * ignored (may be null) and aggregate_count is ignored. Returns N60_CORRECT_OK or N60_CORRECT_ERR_EVIDENCE,
 * _NO_EVIDENCE, _NO_BAND, _PARAMETERS, _RESPONSE, _GRID, _TARGET_CURVE. */
int32_t n60_correct_intelligent_target(const n60_correct_intelligent_params *params, const n60_correct_target_sample *samples,
                                       uint32_t sample_count, const double *left_frequency_hz, const double *left_db,
                                       const double *right_frequency_hz, const double *right_db, uint32_t aggregate_count,
                                       n60_correct_intelligent_out *out);

/* ---- 8. Multichannel calibration alignment (E21 S7a, ABI v6) ----
 * The numbers-to-numbers part of MultichannelCalibrationDesigner.swift: speaker time and level alignment across
 * weighted seats, the sub-versus-speaker timing offsets, the attenuation-only sub EQ fit and the grid and level
 * helpers. Single-precision arithmetic in the same order as the legacy N60MultichannelCalibration.h so results match
 * it; offline only (control or worker thread), no allocation except the sub EQ fit's temporary index list.
 * Per-seat weights: a seat that is excluded or has weight <= 0 is passed as weight 0 and skipped.
 */
#define N60_CORRECT_CALIB_MAX_TRIM_ATTENUATION_DB 24.0f

/* Log grid of count points from min_hz to max_hz, each Float(min * pow(max/min, i / (count - 1))).
 * N60_CORRECT_ERR_ARGUMENT unless count > 1 and max_hz > min_hz > 0. */
int32_t n60_correct_calib_grid(double min_hz, double max_hz, uint32_t count, float *out);

/* +1 or -1: the sign of the largest-magnitude sample in the 16 samples from arrival_frame (clamped into the impulse);
 * +1 for an empty impulse. */
int32_t n60_correct_calib_direct_polarity(const float *impulse, uint64_t count, uint64_t arrival_frame);

/* Mean magnitude over 100..10000 Hz (speaker) or 25..200 Hz (sub, is_sub != 0); over all bins when none falls inside;
 * 0 when empty. */
float n60_correct_calib_broadband_level_db(const float *frequency_hz, const float *magnitude_db, uint32_t count,
                                           int32_t is_sub);

typedef struct n60_correct_calib_align_problem {
    uint32_t struct_size;
    uint32_t seat_count;
    uint32_t source_count;
    const float *seat_weight;           /* seat_count */
    const uint8_t *source_is_speaker;   /* source_count; non-zero for a program speaker, 0 for a subwoofer */
    const uint32_t *arrival_frame;      /* source_count * seat_count, [source][seat] */
    const int8_t *polarity;             /* [source][seat], +1 or -1 */
    const float *level_db;              /* [source][seat] broadband level */
} n60_correct_calib_align_problem;

typedef struct n60_correct_calib_align_source {
    uint32_t valid;                     /* 1 for a speaker source */
    uint32_t polarity_inverted;
    uint32_t delay_frames;
    float trim_db;                      /* <= 0, at least -N60_CORRECT_CALIB_MAX_TRIM_ATTENUATION_DB */
    float weighted_arrival_frame;
    float weighted_level_db;
    float seat_variance_db2;
} n60_correct_calib_align_source;

typedef struct n60_correct_calib_align_result {
    uint32_t reference_arrival_frame;   /* ceil of the latest weighted speaker arrival */
    float common_level_db;              /* the quietest weighted speaker level */
    n60_correct_calib_align_source *sources; /* caller-owned, source_count entries (zeroed first) */
} n60_correct_calib_align_result;

/* Delay-only time alignment to the latest speaker and trim-only (attenuation) level alignment to the quietest.
 * N60_CORRECT_ERR_ARGUMENT for a null pointer, a zero count, no positive weight or no speaker source;
 * N60_CORRECT_ERR_NONFINITE for a non-finite weight or level. */
int32_t n60_correct_calib_align(const n60_correct_calib_align_problem *problem, n60_correct_calib_align_result *result);

typedef struct n60_correct_calib_timing_problem {
    uint32_t struct_size;
    uint32_t seat_count;
    uint32_t sub_count;
    double sample_rate;
    uint32_t speaker_reference_arrival_frame;
    const float *seat_weight;           /* seat_count, 0 excludes */
    const uint32_t *arrival_frame;      /* sub_count * seat_count, [sub][seat] */
    const float *additional_delay_ms;   /* sub_count, the optimiser's per-sub delay */
} n60_correct_calib_timing_problem;

/* Common delay (ms) to add to the speakers when the latest sub arrives after the speaker reference, else to add to the
 * subs. Both 0 for sub_count == 0. N60_CORRECT_ERR_ARGUMENT for no positive weight or a bad rate. */
int32_t n60_correct_calib_timing_offsets(const n60_correct_calib_timing_problem *problem, double *speaker_common_delay_ms,
                                         double *sub_common_delay_ms);

/* Attenuation-only parametric fit of one sub's EQ target: bins in [min_hz, max_hz] with a finite target <= -0.75 dB,
 * deepest first, at least 0.33 octave apart, gain max(-8, min(0, 0.72 * target)), Q 1.15, at most max_bands, returned
 * in ascending frequency. out_* hold max_bands entries. N60_CORRECT_ERR_ARGUMENT for a null pointer. */
int32_t n60_correct_calib_sub_eq_fit(const float *frequency_hz, const float *target_db, uint32_t count, float min_hz,
                                     float max_hz, uint32_t max_bands, double *out_frequency_hz, double *out_gain_db,
                                     double *out_q, uint32_t *out_count);

/* ---- 9. Multi-subwoofer optimiser (E21 S7b, ABI v7) ----
 * The port of N60MultiSubOptimize (legacy N60MultiSubOptimizer.h): builds the unit-gain table from measured magnitude,
 * phase and arrival, runs the section 6 delay, gain and polarity search, then the EQ search, and evaluates the final
 * objective. Standalone: it is not merged with `n60_correct_bass_optimise` (E21 Q5 unanswered). Settings, defaults and
 * rounding follow the legacy struct so results match it. Offline only; allocates at entry.
 * Seats with weight 0 are excluded (the caller folds "included" into the weight).
 */
#define N60_CORRECT_MULTISUB_OPT_MAX_BINS 128u

typedef struct n60_correct_multisub_opt_settings {
    float minimum_gain_db, maximum_gain_db, gain_step_db;
    float maximum_additional_delay_ms, delay_step_ms;
    uint32_t coordinate_passes;      /* 1 .. 8 */
    float target_error_weight, seat_variance_weight, boost_regularisation;
    float minimum_eq_db, maximum_eq_db, eq_step_db;   /* eq range within -12 .. 3 dB */
    uint32_t eq_passes;              /* 0 .. 8; 0 skips the EQ stage */
    float eq_regularisation, eq_smoothness;
    uint32_t search_starts, search_rounds, search_evaluation_budget;
    float maximum_eq_slope_db_per_octave;
    uint32_t eq_search_rounds, eq_search_evaluation_budget;
} n60_correct_multisub_opt_settings;

/* The legacy defaults (N60MultiSubOptimizationSettingsMakeDefault). */
void n60_correct_multisub_opt_defaults(n60_correct_multisub_opt_settings *settings);
/* 1 when every field is finite, in range and the grids fit the section 6 capacities. */
int32_t n60_correct_multisub_opt_settings_valid(const n60_correct_multisub_opt_settings *settings);

typedef struct n60_correct_multisub_opt_problem {
    uint32_t struct_size;
    uint32_t sub_count;       /* 1 .. N60_CORRECT_MULTISUB_MAX_SUBS */
    uint32_t seat_count;
    uint32_t bin_count;       /* 1 .. N60_CORRECT_MULTISUB_OPT_MAX_BINS */
    double sample_rate;
    const float *frequency_hz;   /* bin_count, ascending, below Nyquist */
    const float *target_db;      /* bin_count */
    const float *seat_weight;    /* seat_count; 0 excludes; at least one positive */
    const float *magnitude_db;   /* [sub][seat][bin] */
    const float *phase_rad;      /* [sub][seat][bin] */
    const uint32_t *arrival_frame; /* [sub][seat] direct arrival */
    const uint8_t *valid;        /* [sub][seat]; non-zero required for every used seat */
    n60_correct_multisub_opt_settings settings;
} n60_correct_multisub_opt_problem;

typedef struct n60_correct_multisub_opt_result {
    uint32_t struct_size;
    uint32_t sub_count, bin_count;
    float gain_db[N60_CORRECT_MULTISUB_MAX_SUBS];
    float additional_delay_ms[N60_CORRECT_MULTISUB_MAX_SUBS];
    uint8_t polarity_inverted[N60_CORRECT_MULTISUB_MAX_SUBS];
    float eq_target_db[N60_CORRECT_MULTISUB_MAX_SUBS][N60_CORRECT_MULTISUB_OPT_MAX_BINS];
    float objective, weighted_target_error_db2, seat_variance_db2;
    uint64_t search_evaluations;
    uint32_t search_starts_run;
    uint32_t search_budget_exhausted;
    uint64_t eq_search_evaluations;
    uint32_t eq_search_budget_exhausted;
} n60_correct_multisub_opt_result;

/* N60_CORRECT_ERR_ARGUMENT for a null pointer, bad counts, invalid settings, a non-ascending or non-finite grid, a
 * non-finite input or an invalid used response; N60_CORRECT_ERR_NONFINITE when the final objective is not finite;
 * N60_CORRECT_ERR_ALLOC; or any error of the section 6 searches. */
int32_t n60_correct_multisub_optimise(const n60_correct_multisub_opt_problem *problem,
                                      n60_correct_multisub_opt_result *result);

/* ---- 10. Crossover frequency suggestions (E38 S11, design note I5) ----
 *
 * Offline, deterministic design maths (control or worker thread; allocates; never from an audio callback). A
 * suggestion is advice only: nothing here changes a system, and the caller applies it only when the user asks.
 *
 * Candidates lie on the 1/12-octave lattice of the correction grid that passes through 80 Hz (grid points whose
 * index is a multiple of 4: 20 Hz * 2^(i/12)). When a range holds no lattice point, its geometric centre is the
 * only candidate.
 */
#define N60_CORRECT_SUGGEST_MAX_CANDIDATES 121u
#define N60_CORRECT_SUGGEST_CAP_HZ 120.0       /* Q19: a mains/sub suggestion is never above this */
#define N60_CORRECT_SUGGEST_FLOOR_HZ 40.0      /* and never below this */
#define N60_CORRECT_SUGGEST_FIT_LOW_HZ 20.0    /* every mains/sub candidate is scored over this fixed fit band */
#define N60_CORRECT_SUGGEST_FIT_HIGH_HZ 180.0
#define N60_CORRECT_SUGGEST_TIE_DB 0.1         /* scores this close are a tie */
#define N60_CORRECT_SUGGEST_DISTORTION_LIMIT_DB (-40.0) /* Q20: 1 per cent */

/* Why a suggestion has no range (a suggestion with candidates has N60_CORRECT_SUGGEST_OK). */
#define N60_CORRECT_SUGGEST_OK 0u
#define N60_CORRECT_SUGGEST_MAINS_HIGH 1u    /* the mains roll off so high that f_m * sqrt 2 is above 120 Hz */
#define N60_CORRECT_SUGGEST_SUB_LOW 2u       /* the subwoofers roll off so low that f_s / sqrt 2 is below 40 Hz */
#define N60_CORRECT_SUGGEST_NO_OVERLAP 3u    /* the limits do not leave a range between the two */
#define N60_CORRECT_SUGGEST_NO_BAND 4u       /* a way has no usable band (too few points, or none within 6 dB) */
#define N60_CORRECT_SUGGEST_SAFE_FLOOR 5u    /* the upper way's lowest safe frequency is above the lower way's limit */

typedef struct n60_correct_suggest_candidate {
    double crossover_hz;
    double score_db;              /* lower is better */
    double flatness_db;           /* mains/sub: target_rms_after_db; multi-way: RMS ripple of the power sum */
    double spread_db;             /* mains/sub: seat_std_after_db; multi-way: the distortion penalty */
} n60_correct_suggest_candidate;

/*
 * Mains and subwoofers (design note I5.1). The problem and params are those of n60_correct_bass_optimise (every
 * main and sub at every seat, full-band captures in one time reference; channels give the roles; params carry the
 * timing tier, family and order). From the uncorrected captures: f_m is the highest grid frequency at or below
 * 200 Hz where the seat-power-averaged (seat weights), third-octave power-smoothed mains level has stayed more than
 * 6 dB under its 200 Hz .. 1 kHz median for a third of an octave going down (0: no roll-off found); f_s is the lowest
 * grid frequency at or above 40 Hz where the sub level has stayed more than 6 dB under its 30 .. 80 Hz median for a
 * third of an octave going up (0: none found). The range is max(f_m * sqrt 2, 40 Hz) .. min(120 Hz, f_s / sqrt 2).
 * Each candidate runs the joint optimiser at that crossover with fit_low_hz = 20, fit_high_hz = 180 and fir_high_hz =
 * max(2 * crossover, 180) (other params as given); score = target_rms_after_db + seat_std_after_db. The best score
 * wins; scores within 0.1 dB of it tie, and the tie goes to the candidate nearest 80 Hz (in octaves; then the lower).
 * The current crossover (params->crossover_hz) is scored the same way for the "now" figure when it is within
 * 20 .. 500 Hz (current_scored = 1). The problem and params are checked once up front with the optimiser's own
 * checks, so an empty range never hides a bad argument.
 * Returns OK (an empty range is OK with a reason and no candidates), or the optimiser's error
 * (ERR_TIMING, ERR_ARGUMENT, ERR_NONFINITE); ERR_ARGUMENT also when there is no main or no sub. Like the rest of this
 * domain, a failed allocation ends the process (the core builds without exceptions); ERR_ALLOC only reports an FFT
 * size the backend refuses.
 */
typedef struct n60_correct_bass_suggestion {
    uint32_t reason;              /* N60_CORRECT_SUGGEST_* */
    uint32_t candidate_count;
    uint32_t best_index;          /* into candidates; meaningful when candidate_count > 0 */
    uint32_t current_scored;      /* 1 when current_score_db is valid */
    double mains_limit_hz;        /* f_m; 0 when none was found */
    double sub_limit_hz;          /* f_s; 0 when none was found */
    double range_low_hz;
    double range_high_hz;
    double suggested_hz;          /* 0 when there is no candidate */
    double suggested_score_db;
    double current_hz;
    double current_score_db;
    n60_correct_suggest_candidate candidates[N60_CORRECT_SUGGEST_MAX_CANDIDATES];
} n60_correct_bass_suggestion;

int32_t n60_correct_bass_suggest(const n60_correct_problem *problem, const n60_correct_bass_params *params,
                                 n60_correct_bass_suggestion *suggestion);

/*
 * Multi-way speakers (design notes I5.3, I5.4). Ways are ordered low to high. Each way's level is its near-field
 * response (dB on any ascending frequency list, log-frequency interpolated onto the correction grid, no data outside
 * the list), replaced above merge_hz by its far-field response (offset to meet the near field at merge_hz) when one
 * is given. The usable band is the longest contiguous run of grid points whose third-octave power-smoothed level is
 * within 6 dB of the passband median (the median of the points within 20 dB of the smoothed maximum); ties go to the
 * lower run. Between ways L and U (U above) with the boundary's family and order, candidates run from
 * max(U usable low * margin, U lowest_safe_hz) to L usable high / margin, margin 2 octaves for 1st order, 1.5 octaves
 * for 2nd and 3rd, one octave for 4th and steeper. A candidate's flatness is the RMS deviation (dB) from its mean of
 * the predicted power sum |LP|^2 L + |HP|^2 U (each way normalised to its passband median, analogue prototypes)
 * over the grid points from fc / 2 to 2 fc where both ways have data. Distortion (Q20): when U carries harmonic
 * curves (H2..H5 in dB relative to the fundamental, N60_MEASURE_NO_DATA_DB where absent) the penalty is the mean,
 * over grid points from fc / sqrt 2 to 2 fc with data, of max(0, THD dB + 40); with none it is 0 and
 * distortion_data is 0 ("no distortion data"). Score = flatness + penalty; ties within 0.1 dB go to the higher
 * frequency (more margin for the upper driver).
 */
#define N60_CORRECT_MAX_WAYS 4u

/* Passed as an array element, so it has no struct_size and is frozen: a later field goes in a new struct pointed to
 * from n60_correct_way_params (appended there, gated by offsetof). */
typedef struct n60_correct_way_response {
    const double *frequencies_hz;      /* near field; ascending */
    const double *level_db;
    uint32_t points;                   /* >= 2 */
    uint32_t harmonic_points;          /* 0: no distortion data */
    const double *far_frequencies_hz;  /* optional far field (NULL or 0 points: none) */
    const double *far_level_db;
    uint32_t far_points;
    uint32_t reserved;
    double merge_hz;                   /* far field is used above this; 0: near field only */
    double lowest_safe_hz;             /* Q21: the way's lowest safe crossover (spec sheet); 0: none */
    const double *harmonic_frequencies_hz; /* optional (Q20): fundamental frequencies of the harmonic curves */
    const double *harmonic_db[4];      /* H2, H3, H4, H5 relative to the fundamental; NULL entries skipped */
} n60_correct_way_response;

typedef struct n60_correct_way_params {
    uint32_t struct_size;
    uint32_t way_count;                                /* 2 .. N60_CORRECT_MAX_WAYS */
    const n60_correct_way_response *ways;              /* way_count entries, low to high */
    uint32_t family[N60_CORRECT_MAX_WAYS - 1];         /* per boundary (between way i and i + 1) */
    uint32_t order[N60_CORRECT_MAX_WAYS - 1];
} n60_correct_way_params;

typedef struct n60_correct_way_boundary {
    uint32_t reason;              /* N60_CORRECT_SUGGEST_* */
    uint32_t candidate_count;
    uint32_t best_index;
    uint32_t distortion_data;     /* 1 when the upper way had harmonic data at the suggestion */
    double range_low_hz;
    double range_high_hz;
    double suggested_hz;          /* 0 when there is no candidate */
    double suggested_score_db;
    n60_correct_suggest_candidate candidates[N60_CORRECT_SUGGEST_MAX_CANDIDATES];
} n60_correct_way_boundary;

typedef struct n60_correct_way_suggestion {
    uint32_t way_count;
    uint32_t reserved;
    double usable_low_hz[N60_CORRECT_MAX_WAYS];   /* 0 when the way has no usable band */
    double usable_high_hz[N60_CORRECT_MAX_WAYS];
    double passband_db[N60_CORRECT_MAX_WAYS];     /* the passband median */
    n60_correct_way_boundary boundaries[N60_CORRECT_MAX_WAYS - 1];
} n60_correct_way_suggestion;

/* Fills struct_size, way_count, ways and Linkwitz-Riley 4 on every boundary. */
void n60_correct_way_defaults(const n60_correct_way_response *ways, uint32_t way_count, n60_correct_way_params *params);

/* OK, or ERR_ARGUMENT (null pointers, counts, a bad family/order, non-ascending or non-finite input) or ERR_ALLOC. */
int32_t n60_correct_way_suggest(const n60_correct_way_params *params, n60_correct_way_suggestion *suggestion);

#ifdef __cplusplus
}
#endif

#endif
