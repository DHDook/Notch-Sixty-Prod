/*
 * libn60core MIMO room treatment design interface (E19 S2, design notes 1-4 and 6).
 *
 * Offline design only: every function here may allocate, runs on a control or worker thread and must
 * never be called from an audio callback. Nothing here touches the realtime graph, so this header has
 * its own version and does not bump the graph ABI (n60/graph.h). Results are deterministic (fixed
 * summation order, no threads).
 *
 * The problem. N sources (physical speakers or subs) play N program feeds x_t. Treatment adds a delta:
 *     y_s = x_s z^-tau + sum over t of E_st * x_t        (C = E + I z^-tau is the full filter matrix)
 * so arming changes only the delta mix. E is designed at the low rate fs/D, with D = 16, 32, 64, 128 for
 * the 44.1/48, 88.2/96, 176.4/192 and 352.8/384 kHz families, and applied in a multirate stage (S4).
 *
 * The target. For feed t at seat m the target is the feed's own program plant P_tm shifted by tau and
 * multiplied after its direct arrival by exp(-6.91 t / T_target), so the target decays with the room's
 * modal tail pulled down towards T_target; its in-band level is matched to the untreated level at the
 * seat. The solver finds, per frequency, the E that moves the response through the injection plants Q
 * (equal to P unrouted; the in-band ways only when routed) onto the target (per-bin Tikhonov least
 * squares, Kirkeby and Nelson, "Digital filter design for inversion problems in sound reproduction",
 * J. Audio Eng. Soc. 47(7/8), 1999; decay cancellation after Celestinos and Nielsen, "Controlled
 * acoustic bass system (CABS)", J. Audio Eng. Soc. 56(11), 2008). The grid is in Hz (0.5 Hz spacing), so
 * designs depend on the rate only through the plants' sampling.
 *
 * Support and exclusion. Each source has a support range [low, high] Hz. Outside it the regularisation
 * weight rises 24 dB per octave and the row of E is tapered to 46 dB down at one octave outside (then
 * 24 dB per octave further); an excluded source's row and column of E are exactly zero (it plays its
 * own program only). Per-source effort is capped (excursion corner: 12 dB per octave below the corner).
 */
#ifndef N60_MIMO_H
#define N60_MIMO_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define N60_MIMO_ABI_VERSION 5 /* 5 also carries, append-only and without a bump (E21 S15 part 3q, G124: the version is part of the MIMO self-qualification engine binding, and a shell-maths addition must not void stored permits): n60_mimo_fractional_delay_taps, n60_mimo_divide; 5 (E21 S15 part 3m, G118): shell maths of the probe, verifier, planner and evidence builder (n60_mimo_band_snr_db, n60_mimo_effort_slope_db_per_octave, n60_mimo_third_octave_levels_db, n60_mimo_probe_*, n60_mimo_decay_*, n60_mimo_magnitude_db, n60_mimo_planner_grid, n60_mimo_max_gain_db, n60_mimo_minus_ten_db_point, n60_mimo_trimmed_length, n60_mimo_arrival_index, n60_mimo_upper_median, n60_mimo_row_gain_bounds, n60_mimo_log_frequency_grid, n60_mimo_transfer_function, n60_mimo_interp_log_db, n60_mimo_spatial_stats, n60_mimo_source_filter*, n60_mimo_upsample_linear, n60_mimo_accumulate, n60_mimo_analysis_factor) and N60_MIMO_ERR_UNANALYSABLE; 4 (E23 S9 part 2): n60_mimo_design removed, use n60_mimo_design_solved; 3 (E21 S1): N60_MIMO_MAX_SOURCES is 32 (was 8) */

#define N60_MIMO_OK 0
#define N60_MIMO_ERR_ARGUMENT (-1)
#define N60_MIMO_ERR_CAPACITY (-2)
#define N60_MIMO_ERR_ALLOC (-3)
#define N60_MIMO_ERR_RATE (-4)          /* rate outside 44.1 .. 384 kHz */
#define N60_MIMO_ERR_TAU (-5)           /* tau outside 0 .. 20 ms (D1) */
#define N60_MIMO_ERR_MISSING_PLANT (-6) /* info.bad_source / bad_seat name the missing measurement */
#define N60_MIMO_ERR_SUPPORT (-7)       /* support range invalid or no active source */
#define N60_MIMO_ERR_UNUSABLE (-8)      /* plants carry no energy in the support band */
#define N60_MIMO_ERR_HEADROOM (-9)      /* source bad_source cannot meet its gain limit */
#define N60_MIMO_ERR_THERMAL (-10)      /* source bad_source cannot meet the thermal budget */
#define N60_MIMO_ERR_CAUSALITY (-11)    /* too much of the solution lies before t = 0: raise tau */
#define N60_MIMO_ERR_UNANALYSABLE (-12) /* v5 shell maths: the response is too short, silent or carries no usable signal */

/* The one source-count limit (owner decision 12 Nov 2026): the designer, the MIMO stage and the app header all use it.
 * It must equal N60_MAX_PROGRAM_CHANNELS in the core n60/program_layout.h (checked there with a static assert). */
#define N60_MIMO_MAX_SOURCES 32
#define N60_MIMO_MAX_SEATS 8
#define N60_MIMO_MAX_TAPS 4096u
#define N60_MIMO_MAX_TAU_SECONDS 0.020
#define N60_MIMO_GRID_STEP_HZ 0.5
#define N60_MIMO_DENSE_STEP_HZ 0.25 /* post-realisation check grid */

typedef struct n60_mimo_source {
    uint32_t excluded;            /* 1: plays its own program only; delta row and column exactly zero */
    double support_low_hz;        /* 10 .. support_high_hz */
    double support_high_hz;       /* up to 400 Hz */
    double excursion_corner_hz;   /* effort falls 12 dB/octave below it; 0: use support_low_hz */
    double effort_limit_db;       /* cap on the row effort sqrt(sum_t |E_st|^2) at and above the corner (dB re 1) */
    double gain_limit_db;         /* headroom budget: peak of sum_t |C_st| must stay at or under it (dB re 1) */
} n60_mimo_source;

typedef struct n60_mimo_seat {
    uint32_t included;
    double weight;                /* > 0; relative importance in the least squares */
} n60_mimo_seat;

typedef struct n60_mimo_problem {
    uint32_t struct_size;
    double sample_rate;           /* rate of the plants: 44.1 .. 384 kHz */
    uint32_t source_count;        /* 1 .. MAX_SOURCES */
    uint32_t seat_count;          /* 1 .. MAX_SEATS */
    uint32_t primary_seat;        /* must be included */
    double tau_seconds;           /* bass time target re the untreated arrival: 0 .. 20 ms */
    double decay_seconds;         /* T_target (T60): 0.05 .. 2 s */
    uint32_t taps;                /* low-rate FIR length, 64 .. MAX_TAPS */
    double regularisation;        /* relative to the mean in-band plant power; 1e-3 */
    double thermal_limit_db;      /* delta RMS re program RMS over the support range; -6 (D5) */
    double causality_limit_db;    /* energy before t = 0 re total; -12 (a causal projection pulls the solve towards t >= 0) */
    n60_mimo_source sources[N60_MIMO_MAX_SOURCES];
    n60_mimo_seat seats[N60_MIMO_MAX_SEATS];
    /* Raw per-output IRs at the plant rate (already through the known downstream chain), one per active
     * source and included seat. program_* is what the feed plays untreated; injection_* is the control path
     * (NULL: same as program). program_arrival_seconds < 0 detects the arrival as the largest sample. */
    const float *program_plant[N60_MIMO_MAX_SOURCES][N60_MIMO_MAX_SEATS];
    uint64_t program_count[N60_MIMO_MAX_SOURCES][N60_MIMO_MAX_SEATS];
    const float *injection_plant[N60_MIMO_MAX_SOURCES][N60_MIMO_MAX_SEATS];
    uint64_t injection_count[N60_MIMO_MAX_SOURCES][N60_MIMO_MAX_SEATS];
    double program_arrival_seconds[N60_MIMO_MAX_SOURCES][N60_MIMO_MAX_SEATS];
} n60_mimo_problem;

typedef struct n60_mimo_info {
    uint32_t decimation;          /* D */
    double low_rate_hz;           /* fs / D */
    uint32_t taps;
    double tau_seconds;
    double grid_low_hz;           /* solved band */
    double grid_high_hz;
    uint32_t grid_bins;
    double regularisation_used;
    uint32_t regularisation_steps; /* 0 .. 4 re-solves with 4x more regularisation */
    uint32_t capped_bins;         /* bins where the effort cap acted */
    double peak_gain_db[N60_MIMO_MAX_SOURCES];    /* max over frequency of sum_t |C_st| */
    double effort_peak_db[N60_MIMO_MAX_SOURCES];  /* max over frequency of sqrt(sum_t |E_st|^2); -400 for an excluded source */
    double thermal_db[N60_MIMO_MAX_SOURCES];      /* delta RMS re program RMS over the support range */
    double pre_energy_db;         /* energy before t = 0 re total, over all of E */
    int32_t bad_source;           /* source named by a MISSING_PLANT, HEADROOM or THERMAL error, else -1 */
    int32_t bad_seat;
} n60_mimo_info;

uint32_t n60_mimo_abi_version(void);

/* Fills deterministic defaults: tau 15 ms, T_target 0.3 s, 4096 taps, every seat included at weight 1, every
 * source active with support 25 .. 150 Hz, effort limit +9 dB, gain limit +9 dB. */
void n60_mimo_defaults(double sample_rate, uint32_t source_count, uint32_t seat_count, n60_mimo_problem *problem);

/* Setters for hosts that cannot index the fixed pointer tables (Swift). Bounds are checked; the plant pointers must
 * stay valid until n60_mimo_design_solved returns. `injection` may be NULL (same as program); a negative arrival detects it. */
int32_t n60_mimo_problem_set_plant(n60_mimo_problem *problem, uint32_t source, uint32_t seat, const float *program,
                                   uint64_t program_count, const float *injection, uint64_t injection_count,
                                   double program_arrival_seconds);
int32_t n60_mimo_problem_set_source(n60_mimo_problem *problem, uint32_t source, const n60_mimo_source *value);
int32_t n60_mimo_problem_set_seat(n60_mimo_problem *problem, uint32_t seat, const n60_mimo_seat *value);

/* Decimation factor and low rate for a plant rate (D = 16, 32, 64, 128 by family). */
int32_t n60_mimo_low_rate(double sample_rate, uint32_t *decimation_out, double *low_rate_out);

/* Low-pass (Kaiser sinc, flat to 0.4 fs/D) and keep every D-th sample, no delay: out[j] = x[j D]. The output
 * has ceil(count / D) samples. */
int32_t n60_mimo_decimate(double sample_rate, const float *in, uint64_t count, float *out, uint64_t capacity,
                          uint64_t *count_out);

/* The inverse of n60_mimo_decimate: zero-stuff by D and low-pass with the same kernel (gain D), no delay, so
 * out[j D] = in[j] for a signal inside the pass band. The output has count * D samples. Used to bring a
 * low-rate filter or predicted IR back to the device rate. */
int32_t n60_mimo_interpolate(double sample_rate, const float *in, uint64_t count, float *out, uint64_t capacity,
                             uint64_t *count_out);

/* Complex response of a tap array at `hz` for a rate (DTFT, double). */
void n60_mimo_tap_response(const float *taps, uint32_t count, double sample_rate, double hz, double *re_out,
                           double *im_out);

/*
 * Designs E. `delta_out` holds source_count * source_count * taps floats at the low rate, E_st at
 * ((s * source_count + t) * taps), with t = 0 the plant time origin (E is the delta on top of the tau delay).
 * Errors name the source or seat in info (bad_source, bad_seat), which is filled on every return.
 * It also writes the solved per-bin response E_st(f_k) before it is synthesised into
 * taps (required, non-null): `solved_out` holds source_count * source_count * grid_bins complex values as interleaved floats (re, im),
 * E_st bin k at ((s * source_count + t) * grid_bins + k) * 2, on the grid f_k = grid_low_hz + k * 0.5 Hz.
 * Needs source_count^2 * grid_bins * 2 floats (grid_bins is at most 1,700; there is no size query:
 * allocate source_count^2 * 1700 * 2 and pass that capacity).
 */
int32_t n60_mimo_design_solved(const n60_mimo_problem *problem, float *delta_out, uint64_t capacity, float *solved_out,
                               uint64_t solved_capacity, n60_mimo_info *info);

/* E19 S3 post-realisation check of the taps against the solved response (design note 3, the existing overshoot
 * limits). Dense (0.25 Hz) over the solved band. Deviation is judged inside each active source's support range
 * (its support range less a third of an octave at each end, where the design's own roll-off is steep): 20 log10(1 + |E_realised - E_solved| / sum_t |C_st|) with the row error taken
 * over all t, so 0.25 dB is a 2.9 percent row error. */
typedef struct n60_mimo_realisation {
    double max_deviation_db;                              /* worst in-band deviation over active sources */
    double max_deviation_hz;                              /* where it occurs */
    double edge_energy_fraction;                          /* worst filter: energy in the last eighth of the taps */
    double gain_peak_db[N60_MIMO_MAX_SOURCES];            /* dense max over frequency of sum_t |C_st| */
    double effort_peak_db[N60_MIMO_MAX_SOURCES];          /* dense max of sqrt(sum_t |E_st|^2) */
    double gain_overshoot_db[N60_MIMO_MAX_SOURCES];       /* gain peak re the source's gain limit; -400 if excluded */
    double effort_overshoot_db[N60_MIMO_MAX_SOURCES];     /* effort peak re the source's effort limit; -400 if excluded */
} n60_mimo_realisation;

int32_t n60_mimo_realise_check(const n60_mimo_problem *problem, const float *delta, uint64_t delta_count,
                               const float *solved, uint64_t solved_count, const n60_mimo_info *info,
                               n60_mimo_realisation *out);

/* ---- Shell maths (ABI v5, E21 S15 part 3m, G118) ----
 *
 * What the app's MIMO probe, probe capturer, decay verifier, spatial verifier, routed planner, unrouted plant model,
 * self-qualification evidence builder and treatment controller used to compute in Swift. Swift gathers the inputs,
 * calls these and shows the result. Control or worker thread only, never the audio callback: n60_mimo_row_gain_bounds,
 * the medians, n60_mimo_decay_*, n60_mimo_max_gain_db and n60_mimo_minus_ten_db_point allocate scratch (nothrow arrays, a
 * spectrum plan; a failed allocation is reported, never thrown); nothing else allocates; nothing locks or keeps
 * state; every result is deterministic (fixed summation order). Rates: any finite positive rate; the callers pass the
 * MIMO low rate (fs / D) or the device rate (44.1 to 384 kHz). Channel counts: up to N60_MIMO_MAX_SOURCES sources.
 * Sources: RBJ Audio EQ Cookbook (constant 0 dB peak band-pass); Goertzel, "An algorithm for the evaluation of finite
 * trigonometric series", Amer. Math. Monthly 65(1), 1958; ISO 3382-2 for the decay statistics; the delta model of the
 * header comment above for the predicted filters. "nil" in the Swift callers is NaN here.
 */

#define N60_MIMO_SNR_NOISE_TAIL_FRACTION 0.25 /* noise-only tail: the last quarter of the response */
#define N60_MIMO_SNR_MIN_TAIL_SECONDS 0.08    /* the shortest tail that counts */
#define N60_MIMO_SNR_SIGNAL_WINDOW_SECONDS 0.3 /* the signal is the largest filtered sample in the first 0.3 s */
#define N60_MIMO_SNR_NO_NOISE_DB 200.0        /* reported when the tail is exactly silent */
#define N60_MIMO_SILENT_DB (-200.0)           /* n60_mimo_magnitude_db of an empty response, and its floor */

/* In-band SNR of each third octave of `centres_hz` in a low-rate response: band-passed by an RBJ band-pass a third of
 * an octave wide; the signal is the largest |y| in the first 0.3 s (never past the tail), the noise the RMS of the last
 * quarter (which must last at least 80 ms). A band with no signal reads 0 dB; one with an exactly silent tail reads
 * 200 dB. ERR_ARGUMENT for a null pointer or a rate that is not positive; ERR_UNANALYSABLE when the tail is too short,
 * there are no centres or a centre is at or above 0.45 of the rate (nothing written). */
int32_t n60_mimo_band_snr_db(const float *low, uint64_t count, double low_rate_hz, const double *centres_hz,
                             uint32_t centre_count, double *out_db);

/* How fast the designed effort of `source` (row `source` of the delta E, every feed) falls below limit_hz, in dB per
 * octave: the smallest of 10 log10(P(limit) / P(limit / 2^k)) / k for k = 1, 2, 3, where P is the mean |E|^2 over five
 * frequencies a semitone apart around the point (points at or above half the rate are skipped). 0 for a limit that
 * is not finite and positive, a null delta or a source out of range; 120 when the effort at the limit is below 1e-14. */
double n60_mimo_effort_slope_db_per_octave(const float *delta, uint32_t source_count, uint32_t tap_count,
                                           double low_rate_hz, uint32_t source, double limit_hz);

/* Third-octave levels (dB) of a low-rate response over the first second (the first `rate` samples): each band is
 * the mean Goertzel power at five frequencies a semitone apart around its centre. ERR_UNANALYSABLE when the response
 * is empty or a band's power is not finite and positive. */
int32_t n60_mimo_third_octave_levels_db(const float *low, uint64_t count, double rate, const double *centres_hz,
                                        uint32_t centre_count, double *out_db);

/* The probe sweep's generator level (RMS, dBFS): the seat sweep's peak level less 3.01 dB (a sine's crest), never above
 * ceiling_db. */
double n60_mimo_probe_sweep_level_db(double seat_level_dbfs, double ceiling_db);
/* The peak amplitude the generator plays at an RMS level: 10^(level / 20) sqrt 2. */
float n60_mimo_probe_peak_gain(double effective_level_db);

typedef struct n60_mimo_probe_capture {
    uint64_t start;                /* first kept sample of the circular deconvolution */
    uint64_t count;                /* samples written to out */
    uint64_t peak_index;           /* the direct arrival (largest |x| before the last half sweep) */
    double direct_arrival_seconds; /* (peak_index - start) / rate */
    double capture_peak_dbfs;      /* 20 log10 of the recording's largest |x|; NaN when it is silent */
    double estimated_snr_db;       /* 20 log10(peak / floor RMS 0.8 s to 1.3 s after it); NaN when the floor is 0 */
    int32_t clipped;               /* 1 when the recording reaches 0.99 */
    int32_t reserved;
} n60_mimo_probe_capture;

/* Keeps the impulse response from `lead_seconds` before the direct arrival to `length_seconds` after it, scaled by
 * 1 / gain, out of the circular deconvolution of a probe recording against its excitation (harmonic impulses at the
 * end of the circular result are left out). out needs circular_count floats. ERR_ARGUMENT for a null pointer, a gain
 * that is not finite and positive or a capacity below circular_count; ERR_UNANALYSABLE when the recording is empty or
 * not finite, or the response is silent or its peak is not 4 times above the floor. */
int32_t n60_mimo_probe_capture_response(const float *circular, uint64_t circular_count, const float *recording,
                                        uint64_t recording_count, uint64_t excitation_count, float gain,
                                        double sample_rate, double lead_seconds, double length_seconds, float *out,
                                        uint64_t out_capacity, n60_mimo_probe_capture *info);

/* Decay comparison of the verifier. before[i] and after[i] are paired band decay times (NaN for unreliable), with
 * pairs_per_seat[s] pairs for seat s in order. ratio_out[i] = after / before where neither is NaN and before > 0,
 * else NaN; comparable_out[s] counts the comparable pairs of seat s; *median_improvement_out is the median (mean of the
 * middle two) of 1 - ratio over every comparable pair, or NaN when there is none. ERR_ARGUMENT for a null pointer,
 * ERR_ALLOC when the scratch cannot be allocated. */
int32_t n60_mimo_decay_judge(const double *before, const double *after, const uint32_t *pairs_per_seat,
                             uint32_t seat_count, double *ratio_out, uint32_t *comparable_out,
                             double *median_improvement_out);
/* Median (mean of the middle two) of |measured - predicted| / predicted over the pairs where neither is NaN and
 * predicted > 0; NaN when there is none or a pointer is null. */
double n60_mimo_decay_disagreement(const double *predicted, const double *measured, uint64_t pair_count);

/* Upper median (values[count / 2] after sorting, the controller's and plant model's rule) of the finite values; NaN
 * when there is none. Does not modify `values`. */
double n60_mimo_upper_median(const double *values, uint64_t count);

/* |H(hz)| in dB of a response by a direct sum with a rotating phasor, floored at -200 dB (also for an empty one). */
double n60_mimo_magnitude_db(const float *response, uint64_t count, double hz, double sample_rate);
/* The planner's log grid: max(2, ceil(log2(high / low) per_octave) + 1) points from low to high with
 * low (high / low)^(i / (n - 1)); one point (low) when high <= low or low <= 0. Writes at most `capacity`, returns n. */
uint32_t n60_mimo_planner_grid(double low_hz, double high_hz, double per_octave, double *out, uint32_t capacity);
/* Highest n60_mimo_magnitude_db on the 12-per-octave planner grid from low_hz to high_hz. */
double n60_mimo_max_gain_db(const float *response, uint64_t count, double low_hz, double high_hz, double sample_rate);
/* Where a capture falls 10 dB under its 80-150 Hz level (the upper median of a 6-per-octave grid), scanning down from
 * 80 Hz on a 12-per-octave grid and interpolating geometrically between the two points around the crossing; 0 when it
 * does not fall that far above 10 Hz. */
double n60_mimo_minus_ten_db_point(const float *capture, uint64_t count, double sample_rate);
/* Length of a response with its tail below floor_ratio of the peak dropped (at least 1); 0 for a silent response. */
uint64_t n60_mimo_trimmed_length(const float *response, uint64_t count, float floor_ratio);
/* The first index whose |x| reaches onset_fraction of the peak: 1 and *index_out, or 0 for silence or a null pointer. */
int32_t n60_mimo_arrival_index(const float *plant, uint64_t count, float onset_fraction, uint64_t *index_out);

/* Upper bound of each row of the delta over the programme feeds: sqrt(sum over t of max_f |E_st(f)|^2) from an
 * 8,192-point transform of every filter, never below 1e-4. ERR_ARGUMENT when tap_count is 0 or above 8,192, or a
 * pointer is null; ERR_ALLOC when the plan cannot be made. bounds_out holds source_count floats. */
int32_t n60_mimo_row_gain_bounds(const float *delta, uint32_t source_count, uint32_t tap_count, float *bounds_out);

/* out[i] = min_hz (max_hz / min_hz)^(i / (count - 1)) for count >= 2 (ERR_ARGUMENT otherwise). */
int32_t n60_mimo_log_frequency_grid(double min_hz, double max_hz, uint32_t count, double *out);
/* Magnitude (dB, floored at 1e-12) of an impulse response on the log grid from 10 to 200 Hz by a direct sum with a
 * rotating phasor; frequencies_out and db_out hold `points` (>= 2) values. */
int32_t n60_mimo_transfer_function(const float *ir, uint64_t count, double sample_rate, uint32_t points,
                                   double *frequencies_out, double *db_out);
/* Log-frequency linear interpolation of a response (ascending frequencies, count >= 2) at each of `at`, clamped to the
 * end values; ERR_ARGUMENT for a null pointer, fewer than 2 points, a query that is not finite and positive or two
 * neighbouring points that are not ascending and positive. */
int32_t n60_mimo_interp_log_db(const double *frequencies, const double *db, uint64_t count, const double *at,
                               uint64_t at_count, double *out);

typedef struct n60_mimo_spatial_stats {
    double baseline_rms_db;        /* RMS over frequency of the weighted seat deviation from the weighted seat mean */
    double treated_rms_db;         /* the same for the treated levels, about the treated mean */
    double max_mean_shift_db;      /* largest |treated mean - baseline mean| over frequency */
    double worst_seat_increase_db; /* largest |treated - baseline mean| - |baseline - baseline mean|, at least 0 */
} n60_mimo_spatial_stats;

/* The spatial verifier's statistics. baseline_db and treated_db hold source_count * frequency_count * seat_count
 * levels at ((source * frequency_count + f) * seat_count + seat); weights are the seat weights (finite, positive).
 * per_source_out holds source_count records; aggregate_out pools every source and frequency. ERR_ARGUMENT for a null
 * pointer, zero counts or a weight that is not finite and positive. */
int32_t n60_mimo_spatial_stats_compute(const double *baseline_db, const double *treated_db, const double *weights,
                                       uint32_t source_count, uint32_t frequency_count, uint32_t seat_count,
                                       n60_mimo_spatial_stats *per_source_out, n60_mimo_spatial_stats *aggregate_out);

/* Per-source low-rate filters of the delta model: source s plays (if active) its own feed delayed by tau, plus (when
 * with_delta) sum over active r of E(s, r) convolved with feed r. Active is every source when solo < 0, else only
 * `solo`. feeds holds the concatenated feeds (feed_lengths[s] samples each, at most 256). out holds source_count
 * filters of n60_mimo_source_filter_length samples each. ERR_ARGUMENT for a null pointer, a feed above 256 samples,
 * a solo out of range or a tau that is negative or not finite. */
uint64_t n60_mimo_source_filter_length(uint32_t tap_count, double tau_seconds, double low_rate_hz);
int32_t n60_mimo_source_filters(const float *delta, uint32_t source_count, uint32_t tap_count, double tau_seconds,
                                double low_rate_hz, const float *feeds, const uint32_t *feed_lengths, int32_t solo,
                                int32_t with_delta, float *out, uint64_t out_capacity);

/* Linear interpolation by `factor`: (count - 1) factor + 1 samples (count when factor <= 1 or count <= 1, a copy).
 * Returns the number written, 0 when out_capacity is too small or a pointer is null. */
uint64_t n60_mimo_upsample_linear(const float *in, uint64_t count, uint32_t factor, float *out, uint64_t out_capacity);
/* acc[i] += x[i] for i < count. */
void n60_mimo_accumulate(float *acc, const float *x, uint64_t count);

/* ---- Shell maths (ABI v5, append-only, E21 S15 part 3q, G124): the unrouted plant model and the routed planner ----
 * Control or worker thread only; neither call allocates, locks or keeps state. */

/* Taps of a delay of `frames` samples with a gain: frames is clamped to at least 0 (0 when not finite), whole =
 * floor(frames), fraction = (float)(frames - whole); taps[whole] = gain (1 - fraction) and, when fraction > 1e-6,
 * taps[whole + 1] = gain fraction (linear interpolation of the fraction); every other tap is 0. Returns the tap count
 * whole + 1 (+ 1 with a fraction), and writes the taps only when out_capacity holds them (pass NULL and 0 to size the
 * buffer first). Returns 0 when the count does not fit in a uint64_t (frames >= 2^63). */
uint64_t n60_mimo_fractional_delay_taps(double frames, float gain, float *out, uint64_t out_capacity);
/* out[i] = in[i] / divisor in float (a true division, as the Swift it replaces, so the result is bit-identical);
 * in-place (out == in) is allowed. The caller passes a non-zero divisor (the probe impulse amplitude). */
void n60_mimo_divide(const float *in, uint64_t count, float divisor, float *out);
/* The integer upsampling factor that brings a low rate to at least 8 kHz for the decay analyser (at least 1). */
uint32_t n60_mimo_analysis_factor(double low_rate_hz);

#ifdef __cplusplus
}
#endif

#endif
