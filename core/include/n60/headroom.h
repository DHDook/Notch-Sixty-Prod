/*
 * libn60core headroom maths (E9 S6, design note 10). Offline design maths: nothing here runs on an audio callback.
 * Allocation: the function allocates scratch on the calling (control or worker) thread. Realtime: not for an audio
 * callback. Latency: not applicable. Sample rate: any rate; the grid stops at 0.45 * fs, band centres and one last point count up to fs / 2. Channels: one output per
 * call. Deterministic: a grid fixed by the input, fixed summation order, no threads, no randomness; results use the platform libm.
 *
 * What it computes. For one output lane it evaluates the composite magnitude, on a 1/48-octave grid from 10 Hz to
 * 0.45 fs, of everything that can reach that lane, for a full-scale input on every source, and returns the peak
 * gain, the frequency of the peak and the true-peak margin. The caller (Swift, E9 S7) fills the description from
 * the stage descriptors it already publishes.
 *
 * Narrow bands (v7, E38 S45, G173). A grid point can miss the top of a narrow boost (+12 dB at Q 20 read 1 dB low), so
 * n60_headroom_evaluate and n60_headroom_evaluate_injected also look at the centre frequency of every EQ and Dynamic EQ band
 * and of every biquad's pole pair, then close in on the 4 highest local maxima within 3 dB of the highest (bands that overlap
 * peak between their centres). One point just below fs / 2 covers a high shelf that still rises at 0.45 fs.
 * The figures can only rise by this. n60_headroom_weighted_level keeps the plain grid, on which every point has the same weight.
 *
 * Model. An output has one or more paths (a program lane, or each lane a bass manager redirects into a sub) and an
 * optional tail chain after the sum (sub EQ, output gain). Each path is a chain of stages with a complex response
 * (so delay and polarity count). Paths add as their combine mode says (owner Q3): COHERENT paths add as complex
 * numbers (the front pair of a stereo bass sum: +6.02 dB for two identical lanes); POWER paths add as power
 * (uncorrelated redirected lanes: +3.01 dB for two equal lanes). The Strict option makes every path coherent. The
 * sum is sqrt(|sum of coherent responses|^2 + sum of |power responses|^2).
 *
 * Stages. GAIN (signed linear gain; negative is polarity), PEQ (graph types 0..8 and the matched 16..20, 23, 24; 4 params per section), BIQUAD
 * (raw coefficients, for crossovers), DELAY (integer frames), FIR (any convolver stage: program, room, speaker IR,
 * driver; direct DFT of the taps, so any length to 262,144), DYN_EQ (graph parameter layout, each band at its
 * maximum static plus boost gain; a tilt band is a low shelf at -g/2 and a high shelf at +g/2), COMPRESSOR (its
 * make-up gain: the gain when the signal is below threshold). Anything else is not modelled and has unity gain,
 * so the caller must not pass a stage that can add level without describing it.
 *
 * True-peak margin. A sample-peak of 0 dBFS can read up to +0.5 dB at 4x oversampling, so a lane needs
 * peak + 0.5 dB of headroom against its ceiling. required_trim_db is that need, clamped at 0 (never boosts).
 */
#ifndef N60_HEADROOM_H
#define N60_HEADROOM_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define N60_HEADROOM_ABI_VERSION 7 /* 7 (E38 S45, G173): band centres and refined peaks, N60_HEADROOM_STAGE_DEVIATION; 6 (E38 S41, G166): n60_headroom_mimo_weights, n60_headroom_evaluate_injected; 5 (E21 S15 part 3n, G119): n60_headroom_two_band_taps, n60_headroom_deviation_biquad; 4 (E12 S28b1): n60_headroom_weighted_level; 3 (E19 S5): MIMO term and budget; 2 (E9 S7b): N60_HEADROOM_STAGE_LINKWITZ */

#define N60_HEADROOM_OK 0
#define N60_HEADROOM_ERR_ARGUMENT (-1) /* null pointer, bad struct size, bad rate or count */
#define N60_HEADROOM_ERR_STAGE (-2)    /* unknown stage kind, bad parameter count or a non-finite value */
#define N60_HEADROOM_ERR_ALLOC (-3)

#define N60_HEADROOM_TRUE_PEAK_MARGIN_DB 0.5
#define N60_HEADROOM_GRID_STEPS_PER_OCTAVE 48u
#define N60_HEADROOM_MIN_HZ 10.0
#define N60_HEADROOM_MAX_FRACTION 0.45 /* of the sample rate */
#define N60_HEADROOM_TOP_FRACTION 0.4999 /* of the sample rate: the last point; a peak there has no frequency of its own, the gain still rises */

#define N60_HEADROOM_STAGE_GAIN 1u     /* params[0] = linear gain (negative inverts polarity); count 1 */
#define N60_HEADROOM_STAGE_PEQ 2u      /* 4 per section: type 0..8, 11..14, 16..20, 23 or 24, Hz, dB, Q; count 4..64 */
#define N60_HEADROOM_STAGE_BIQUAD 3u   /* 5 per section: b0 b1 b2 a1 a2 (a0 = 1), cascade; count 5..40 */
#define N60_HEADROOM_STAGE_DELAY 4u    /* params[0] = frames (>= 0); count 1 */
#define N60_HEADROOM_STAGE_FIR 5u      /* taps (floats) in the `taps` pointer; tap_count 1..262144 */
#define N60_HEADROOM_STAGE_DYN_EQ 6u   /* params as the graph's Dynamic EQ: [0] linked, then 15 per band; 16, 31, ... */
#define N60_HEADROOM_STAGE_LINKWITZ 8u /* params f0 Hz, Q0, fp Hz, Qp (the XOVER stage's transform, designed in double); count 4 */
#define N60_HEADROOM_STAGE_DEVIATION 9u /* one biquad in deviation form (n60_headroom_deviation_biquad), rebuilt in double; count 5 (v7) */
#define N60_HEADROOM_STAGE_COMPRESSOR 7u /* graph Compressor params; uses [5] make-up dB; count >= 6 */

#define N60_HEADROOM_COMBINE_COHERENT 0u
#define N60_HEADROOM_COMBINE_POWER 1u

#define N60_HEADROOM_MAX_FIR_TAPS 262144u
#define N60_HEADROOM_MAX_PARAMS 1024u

typedef struct n60_headroom_stage {
    uint32_t kind;        /* N60_HEADROOM_STAGE_* */
    uint32_t param_count;
    const float *params;  /* param_count floats */
    uint32_t tap_count;   /* FIR only */
    const float *taps;    /* FIR only */
} n60_headroom_stage;

typedef struct n60_headroom_path {
    uint32_t combine;     /* N60_HEADROOM_COMBINE_* */
    uint32_t stage_count;
    const n60_headroom_stage *stages;
} n60_headroom_path;

typedef struct n60_headroom_output {
    uint32_t struct_size; /* sizeof(n60_headroom_output) */
    double sample_rate;   /* 8000..768000 */
    uint32_t strict;      /* 1: every path adds coherently (worst case) */
    uint32_t path_count;  /* 1..64 */
    const n60_headroom_path *paths;
    uint32_t tail_stage_count; /* stages after the sum, 0..64 */
    const n60_headroom_stage *tail_stages;
    double ceiling_db;    /* the lane's ceiling in dBFS, normally <= 0 */
} n60_headroom_output;

typedef struct n60_headroom_result {
    uint32_t struct_size;    /* sizeof(n60_headroom_result); set by the caller */
    double peak_gain_db;     /* highest composite gain found */
    double peak_hz;          /* where it occurs */
    double true_peak_margin_db; /* N60_HEADROOM_TRUE_PEAK_MARGIN_DB */
    double required_trim_db; /* max(0, peak + margin - ceiling_db): the attenuation that keeps a full-scale input under the ceiling */
    uint32_t grid_points;    /* grid frequencies plus band centres looked at (v7); refinement steps are not counted */
} n60_headroom_result;

uint32_t n60_headroom_abi_version(void);

/* Evaluates one output. Control or worker thread only. */
int n60_headroom_evaluate(const n60_headroom_output *output, n60_headroom_result *result);

/*
 * Weighted level (E12 S28b1, blind-listening level match). The same composite response as n60_headroom_evaluate (same
 * paths, tail, grid and combine rules), reduced to one number: the K-weighted (ITU-R BS.1770-4) power of pink noise
 * passed through the output, relative to the same noise through a flat unity chain, so a flat chain reads 0 dB at
 * every rate. Pink noise has equal power per octave, so every point of the log-spaced grid has the same weight.
 * `power_ratio` is the linear form, for summing several outputs of one side (electrical model: no room, no ear).
 * `ceiling_db` is ignored. Control or worker thread only; deterministic.
 */
#define N60_HEADROOM_LEVEL_MAX_HZ 20000.0 /* the level grid stops here (or at 0.45 fs), so the same chain reads alike at every rate */

typedef struct n60_headroom_level_result {
    uint32_t struct_size;  /* sizeof(n60_headroom_level_result); set by the caller */
    double level_db;       /* 10 log10(power_ratio) */
    double power_ratio;    /* weighted power of the output / weighted power of a flat unity chain */
    uint32_t grid_points;
} n60_headroom_level_result;

int n60_headroom_weighted_level(const n60_headroom_output *output, n60_headroom_level_result *result);

/*
 * MIMO term (E19 S5, design note 6). The MIMO stage (graph kind N60_STAGE_MIMO, `n60/graph.h`) sends program
 * source s through y_s = x_s z^-L + delta_s; for a full-scale input on every source the worst gain of row s is
 *     G_s(f) = sum over t of | E_st(f) + [t == s] e^(-j 2 pi f tau) |,
 * the same sum the design checks (`n60_mimo_info.peak_gain_db`, `n60_mimo_realisation.gain_peak_db`), here evaluated
 * on the stage's own published parameters so the headroom model and the stage cannot disagree. `params` is the
 * stage's parameter array in the graph layout (8 + S + S*S*T floats: D, T, S, tauFrames, ..., bounds, taps) and
 * `sample_rate` the graph rate. The grid is 0.25 Hz from 5 Hz to min(0.4 fs/D, 1,000 Hz); above it the delta is
 * zero and the gain is 1, so the result is never below 0 dB. Control or worker thread only; allocates nothing.
 * Returns N60_HEADROOM_OK, or N60_HEADROOM_ERR_ARGUMENT for a null pointer, bad source, rate or layout.
 */
int n60_headroom_mimo_term(double sample_rate, const float *params, uint32_t param_count, uint32_t source,
                           double *peak_gain_db, double *peak_hz);

/*
 * The gain budget of a MIMO source (dB re 1): the most the MIMO row's peak gain may reach. With `chain_peak_db` the
 * peak composite gain of everything after the stage on that output (`n60_headroom_evaluate` with the stage left out),
 * a full-scale input reaches the ceiling when row gain + chain peak + N60_HEADROOM_TRUE_PEAK_MARGIN_DB = ceiling_db.
 * The treatment may cost the program up to `trim_allowance_db` of output trim (the headroom assistant's Apply, E9 S7;
 * 3 dB by default, `N60_HEADROOM_MIMO_TRIM_ALLOWANCE_DB`), so
 *     budget = ceiling_db - N60_HEADROOM_TRUE_PEAK_MARGIN_DB - chain_peak_db + trim_allowance_db.
 * Pass it as the source's `gain_limit_db` in `n60_mimo_problem`; the design re-solves with more regularisation (at most
 * 4 steps) and then refuses by name. A budget below 0 dB means even the untreated path does not fit.
 */
#define N60_HEADROOM_MIMO_TRIM_ALLOWANCE_DB 3.0
double n60_headroom_mimo_budget_db(double ceiling_db, double trim_allowance_db, double chain_peak_db);

/*
 * Shell helpers of the output headroom model (v5, E21 S15 part 3n, G119). Offline, control or worker thread only.
 *
 * Two-band equivalent FIR. One full-rate FIR with the response of a two-band room FIR stage (`n60/graph.h`,
 * "Two-band room FIR", params [D, N, M, (E,) N full-rate taps, M low taps]): the full-rate taps after the pure delay E,
 * plus the low taps zero-stuffed by D and smoothed by a linear-phase unity-gain image-rejection low-pass with its
 * cut-off at half of the low band's Nyquist (Kaiser-windowed sinc, beta N60_HEADROOM_TWO_BAND_KAISER_BETA, half-length
 * 32 D taps, normalised to unity DC gain; the core's half-band cascade passes to 0.4 of that Nyquist and the designer
 * confines the low taps there). Both paths are shifted by the kernel's centre delay, which leaves the magnitude
 * unchanged. D must be 1, 2, 4, 8, 16 or 32. Writes `*out_count` taps (at most N60_HEADROOM_MAX_FIR_TAPS) to `out`.
 * Returns N60_HEADROOM_OK; N60_HEADROOM_ERR_STAGE for a malformed stage or an equivalent longer than
 * N60_HEADROOM_MAX_FIR_TAPS; N60_HEADROOM_ERR_ARGUMENT for a null pointer or `capacity` below the length (then
 * `*out_count` holds the length needed when out_count is not null). Allocates the kernel (at most 2049 doubles) and
 * a double accumulator of the output length.
 */
#define N60_HEADROOM_TWO_BAND_KAISER_BETA 5.65
int n60_headroom_two_band_taps(const float *params, uint32_t param_count, float *out, uint32_t capacity,
                               uint32_t *out_count);

/*
 * A biquad in the E23 S1b deviation form (graph.h PEQ type 9 with a flag set: n0, n1, n2 numerator deviations and d0,
 * d1 denominator deviations) as direct-form coefficients b0, b1, b2, a1, a2 (a0 = 1), rebuilt in double and rounded to
 * float. Float loses a corner of a few tens of Hz at high rates; a headroom chain uses N60_HEADROOM_STAGE_DEVIATION instead:
 *     b0 = n0 + n1 + n2, b1 = -n1 - 2 n2, b2 = n2, a1 = d1 + 2 d0 - 2, a2 = 1 - d0 - d1.
 * Returns N60_HEADROOM_OK, or N60_HEADROOM_ERR_ARGUMENT for a null pointer.
 */
int n60_headroom_deviation_biquad(const float *deviation5, float *direct5);

/*
 * Signals added after the volume and balance (v6, E38 S41, G166). Quiet Zone and an armed routed room treatment add to an
 * output lane after its gain, balance and trim, so they are not a multiple of what the lane itself carries: a lane at a
 * very low volume, or silenced by the balance, still plays them. The lane is therefore a sum of
 *     R(f) = P(f) w_p + A(f) sum_t w_t F_t(f)     what follows the programme (volume and trims scale all of it)
 *     I(f) = A(f) level                           what does not (an independent source at a fixed absolute level)
 * with P the lane's own composite gain (`programme`, null when the lane carries nothing; it includes every stage up to the
 * output), F_t the composite gain of the lane that source t of the treatment listens to (at the point of injection), A the
 * stages after the injection and `level` the highest absolute amplitude of the independent source (Quiet Zone: a full-scale
 * anti-noise lane at the inject gain). Magnitudes add, the worst case over phase, as in n60_headroom_mimo_term.
 *
 * The weights come from n60_headroom_mimo_weights, one row per frequency of the treatment, and the highest gain is taken
 * over every row and every grid frequency separately. That is what multiplying the chain peak by n60_headroom_mimo_term
 * does, so with every F_t and P equal (a centred balance) the result is that product; it is an upper bound otherwise.
 * When the lane carries no programme, only frequencies up to `feed_max_hz` count: half the treatment's low rate, above
 * which its resampler lets almost nothing through.
 *
 * One trim is taken out of the whole of R, so the feeds must carry the same trim as the lane (or all of them none). An output's
 * own trim does not lower what comes from another lane's feed: a shell must not set one from this figure when feeds play.
 *
 * Trim advice. An output trim scales R only. With C = 10^((ceiling_db - N60_HEADROOM_TRUE_PEAK_MARGIN_DB) / 20):
 *   - max I <= N60_HEADROOM_INJECTION_MAX_SHARE * C: required_trim_db is the least trim with R + I <= C everywhere, at most
 *     6.02 dB more than the programme needs by itself; trim_fits = 1.
 *   - above that share, making room would take most of the programme away for a signal the trim cannot reduce, so
 *     required_trim_db covers R alone and trim_fits = 0. over_at_trim then says whether the sum still passes the ceiling
 *     with the trim in place.
 * Nothing here changes what the graph renders. Control or worker thread only; deterministic; allocates scratch.
 */
#define N60_HEADROOM_INJECTION_MAX_SHARE 0.5

typedef struct n60_headroom_injection {
    uint32_t struct_size;      /* sizeof(n60_headroom_injection) */
    double level;              /* linear amplitude (>= 0) of the independent source; 0 = none */
    uint32_t feed_count;       /* sources of the treatment, 0..N60_MIMO_MAX_SOURCES */
    const n60_headroom_output *feeds; /* feed_count entries; path_count 0 = a feed that carries nothing */
    int32_t own_feed;          /* the feed that is the lane's own programme (weight column 0), or -1; -1 when the lane is silent */
    uint32_t weight_rows;      /* rows of `weights`; at least 1 when feed_count > 0 */
    const double *weights;     /* weight_rows * (feed_count + 1), from n60_headroom_mimo_weights */
    double feed_max_hz;        /* the highest frequency the treatment plays, from n60_headroom_mimo_weights */
    uint32_t after_stage_count; /* stages after the injection, 0..64 */
    const n60_headroom_stage *after_stages;
} n60_headroom_injection;

typedef struct n60_headroom_injected_result {
    uint32_t struct_size;      /* sizeof(n60_headroom_injected_result); set by the caller */
    double peak_gain_db;       /* highest R + I with the present trim taken out of R; -200 when nothing plays */
    double peak_hz;
    double programme_peak_db;  /* highest R, the present trim taken out; -200 when nothing plays */
    double injected_peak_db;   /* highest I; -200 when there is no independent source */
    double required_trim_db;   /* >= 0, see above */
    uint32_t trim_fits;
    uint32_t over_at_trim;     /* 1: R with the present trim plus I passes C by more than 0.05 dB */
    uint32_t grid_points;
} n60_headroom_injected_result;

/*
 * Weights of row `source` of a MIMO stage. `params` is the stage's array in the unrouted layout (see
 * n60_headroom_mimo_term), 1..N60_MIMO_MAX_SOURCES sources. Each row holds S + 1 values: [0] = |E_ss + e^(-j 2 pi f tau)|
 * (the lane's own programme with its direct path), [1 + t] = |E_st|. A lane whose own programme is not source s's feed uses
 * 1 for its programme and |E_ss| for the feed (n60_headroom_evaluate_injected does that when own_feed is -1). The first row is
 * the direct path alone (1, 0, ...). Rows that another row reaches or passes in every column are left out, because they
 * cannot set the highest gain. From 1,000 Hz (where n60_headroom_mimo_term stops) to `out_max_hz`, half the low rate (1,378 to
 * 1,500 Hz), one row holds the largest weight of each column, so a filter that rises there is never read too low; it is left out
 * when another row covers it. Writes at most N60_HEADROOM_MIMO_MAX_ROWS rows. Returns N60_HEADROOM_OK, or
 * N60_HEADROOM_ERR_ARGUMENT for a null pointer, a bad source, rate or layout, or `capacity_values` below
 * N60_HEADROOM_MIMO_MAX_ROWS * (S + 1).
 */
#define N60_HEADROOM_MIMO_MAX_ROWS 3982u /* 5 Hz to 1,000 Hz in 0.25 Hz steps, plus the direct row; the row above 1,000 Hz is merged into the last one when there is no room */
int n60_headroom_mimo_weights(double sample_rate, const float *params, uint32_t param_count, uint32_t source,
                              double *weights, uint32_t capacity_values, uint32_t *out_rows, double *out_max_hz);

/*
 * Evaluates one output with an injection. `programme` is null for a lane that carries nothing itself (then sample_rate is
 * the injection's rate); otherwise its ceiling_db and sample_rate are ignored for the arguments here. `trim_db` is the trim
 * already inside `programme` and the feeds. Returns N60_HEADROOM_OK, N60_HEADROOM_ERR_ARGUMENT or N60_HEADROOM_ERR_STAGE.
 */
int n60_headroom_evaluate_injected(double sample_rate, const n60_headroom_output *programme,
                                   const n60_headroom_injection *injection, double trim_db, double ceiling_db,
                                   n60_headroom_injected_result *result);

#ifdef __cplusplus
}
#endif

#endif
