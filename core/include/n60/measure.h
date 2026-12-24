/*
 * libn60core measurement interface (E11 S1). Offline analysis only: every function here
 * may allocate, runs on a control or worker thread, and must never be called from an
 * audio callback. No function throws across this boundary; failures return a negative
 * N60_MEASURE_ERR_* code. Results are deterministic (fixed summation order, no threads,
 * seeded noise).
 *
 * The version is separate from the graph ABI (n60/graph.h) so analysis changes never
 * bump the realtime interface.
 */
#ifndef N60_MEASURE_H
#define N60_MEASURE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define N60_MEASURE_ABI_VERSION 36 /* v36 (E30 S7): the seat level under the app's own gain (n60_measure_seat_level_at_stage_db); v35 (E30 S5): volume safety (n60_measure_volume_limit_level, n60_measure_volume_contour_gain, n60_measure_{system,integrated}_contour_headroom_db); v34 (E30 S4): seat level calibration (n60_measure_seat_*, n60_measure_band_pink_lufs); v33 (E39 S6b): capture time shift for output groups (n60_measure_shift_capture); v32 (E38 I16 S39): music measurement coverage (n60_measure_range_coverage, n60_measure_range_gaps, N60_MEASURE_MUSIC_COVERAGE_MIN); v31 (E38 I16 S38): music take sources (n60_measure_music_pink_period, n60_measure_music_pink, n60_measure_music_level_match); v30 (E38 I16 S37): measuring with music (n60_measure_dualfft_*: delay, drift, Welch H1, coherence, impulse response, confidence and room-noise verdicts; n60_measure_resample; n60_measure_mix_to_mono); v29 (E38 I15 S34): two-tone IMD and DFD (n60_measure_twotone_*, N60_MEASURE_TWOTONE_*, N60_MEASURE_ERR_BAND_TOO_NARROW); v28 (E38 I10 S32): upward compression law (n60_measure_dynamics_upward_gain_db, n60_measure_dynamics_input_for_boost, N60_MEASURE_DYNAMICS_UPWARD); v27 (E21 S16 part 2, G126): n60_measure_floored_db; v26 (E21 S16): n60_measure_sum_channel_list, n60_measure_regional_masking, n60_measure_lagrange4, n60_measure_reference_*, n60_measure_clock_ppm, n60_measure_smooth_step; v25 (E21 S15 part 3o, G122): remaining shell statistics (n60_measure_l1_norm, n60_measure_band_offset_db, n60_measure_relative_to_band_mean, n60_measure_curtain_weight, n60_measure_tilt_offset_db, n60_measure_log_interp_unsorted, n60_measure_test_tone); v24 (E38 I12): stereo scope display gain (n60_measure_scope_gain, N60_MEASURE_SCOPE_*); v23 (E21 S15 part 3n, G119): master volume taper (n60_measure_volume_taper_exponent, n60_measure_volume_taper_gain, n60_measure_volume_taper_level, n60_measure_power_law_db); v22 (E30 S1): guided quiet-baseline steadiness check (n60_measure_baseline_steadiness, N60_MEASURE_BASELINE_*); v21 (E21 S15 part 3k, G116, G120): Speaker Lab, System Setup, measurement and listening-test statistics (n60_measure_db_to_power, n60_measure_power_to_db, n60_measure_raised_cosine, n60_measure_bandwidth_to_q, n60_measure_rms, n60_measure_column_mean, n60_measure_repeat_rms, n60_measure_column_power_sum_db, n60_measure_signal_level_*, n60_measure_block_rms_push, n60_measure_gated_dft_db, n60_measure_windowed_rotor_power, n60_measure_extension_point, n60_measure_octave_steps, n60_measure_setup_centres, n60_measure_setup_bands, n60_measure_band_power_smooth, n60_measure_log_crossfade_*, n60_measure_high_taper_weights, n60_measure_group_delay_ms, n60_measure_log_sweep_pair, n60_measure_peak_envelope_db, n60_measure_dynamics_*, n60_measure_angular_distance_deg, n60_measure_onset_blend); v20 (E21 S15 part 3j, G115): room correction post-apply verifier (n60_measure_postapply_*, n60_measure_excess_group_delay, n60_measure_abs_argmax, n60_measure_rms_difference); v19 (E21 S15 part 3i, G113): imported response grids (n60_measure_log_grid, n60_measure_log_interp_clamped, n60_measure_reduce_to_grid, n60_measure_normalise_at) and n60_measure_db_to_gain; v18 (E21 S15 part 3h, G111, G112): protected-driver PEQ cuts (n60_measure_protected_peq_cuts), music at the seat (n60_measure_music_at_seat), headphone target shaping (n60_measure_target_shaping_db) and the small dB helpers (n60_measure_gain_to_db, n60_measure_band_mean_db, n60_measure_sum_db); v17 (E21 S15 part 3g, G108): routing and capture shaping (n60_measure_edge_fade, n60_measure_band_inverse_db, n60_measure_l2_norm), level matching (n60_measure_level_match_lanes, n60_measure_trim_pair, n60_measure_trimmed_difference_db, n60_measure_power_mean_db) and delayed trimmed taps (n60_measure_gain_delay_taps); v16 (E21 S15 part 3f): ambient and conversation-unmasking maths (n60_measure_sii_*, n60_measure_speech_*, n60_measure_unmask_*, n60_measure_band_energy_fraction, n60_measure_ambient_smooth, n60_measure_log_spaced), room, subwoofer and lab maths (n60_measure_band_decay_t20, n60_measure_early_reflection, n60_measure_log_interp_db, n60_measure_median, n60_measure_local_contrast_db, n60_measure_room_*, n60_measure_interseat_rms_db, n60_measure_sub_*, n60_measure_phase_*, n60_measure_circular_*, n60_measure_reference_*, n60_measure_pair_coherence_deficit_db); v15 (E21 S15 part 3d): live spectrogram ring, colour map, bit activity and the analysis sample-ring helpers (n60_measure_live_spectrogram_*, n60_measure_bit_activity_*, n60_measure_ring_*, n60_measure_deinterleave), listening-test and capture statistics (n60_measure_binomial_tail_p, n60_measure_impulse_snr_db, n60_measure_octave_grid, n60_measure_fir_band_level_db, n60_measure_power_mean_from_db); v14 (E21 S15 part 3b, #958): programme loudness meter (n60_measure_loudness_*, n60_measure_kweighting_design) and spectrum display shaping (n60_measure_display_*); v13 is E21 S15 part 3a (#957, loopback probe); v12 (E21 S15 part 2): analysis meters (n60_measure_meter_*: true peak and crest, K-weighted balance, per-band correlation, third-octave RTA) and the analysis view helpers (n60_measure_stereo_view, n60_measure_mix_channels, n60_measure_peak_abs); v11 (E21 S15): program-analyser maths (n60_measure_analyser_*: FFT size, phase correlation, goniometer rotation, dB clamp, peak hold); v10 (E21 S14 part 5): complex DFT plan (n60_measure_dft_plan_*); v9 (E21 S14 part 2): power spectrum, spectrum plan and linear convolution (n60_measure_power_spectrum, n60_measure_spectrum_plan_*, n60_measure_convolve); v8 (E11 S12): distortion and compression against level (n60_measure_level_*, n60_measure_multitone_*); v7 (E38 S1): moving-microphone average (n60_measure_movavg_*); v6 (E37 S4a): device offset estimate (n60_measure_offset_*) */

#define N60_MEASURE_OK 0
#define N60_MEASURE_ERR_ARGUMENT (-1)
#define N60_MEASURE_ERR_SIZE (-2)
#define N60_MEASURE_ERR_CAPACITY (-3)
#define N60_MEASURE_ERR_UNUSABLE_EXCITATION (-4)
#define N60_MEASURE_ERR_ALLOC (-5)
#define N60_MEASURE_ERR_TIMING_REFERENCE (-6)   /* reference correlation peak too weak (E11 S2) */
#define N60_MEASURE_ERR_NO_ACCEPTED_REPEATS (-7)
#define N60_MEASURE_ERR_NO_ARRIVAL (-8)         /* no direct arrival above the noise (E21 S5) */
#define N60_MEASURE_ERR_OFFSET_WEAK (-9)         /* v6: a probe arrival under the peak threshold */
#define N60_MEASURE_ERR_OFFSET_WRONG_INPUT (-10) /* v6: a probe arrived on the other input (swapped or crossed cable) */
#define N60_MEASURE_ERR_OFFSET_SPREAD (-11)      /* v6: the repeats disagree by more than the spread limit */
#define N60_MEASURE_ERR_OFFSET_LIMIT (-12)       /* v6: the offset is over the graph's delay limit */
#define N60_MEASURE_ERR_MOVAVG_TOO_FEW (-13)     /* v7: fewer accepted moving-mic frames than min_frames */
#define N60_MEASURE_ERR_MOVAVG_REJECTED (-14)    /* v7: more than max_reject_fraction of the frames were rejected */
#define N60_MEASURE_ERR_MOVAVG_NO_SIGNAL (-15)   /* v7: the cell SNR at snr_centre_hz is under snr_db */
#define N60_MEASURE_ERR_LEVEL_CAP (-16)          /* v8: a level plan or step above N60_MEASURE_LEVEL_CAP_DBFS */
#define N60_MEASURE_ERR_NO_PASSBAND (-17)        /* v18: too narrow or too sparse a usable passband */
#define N60_MEASURE_ERR_BAND_TOO_NARROW (-19)   /* v29: a pass band too narrow for a two-tone pair (IMD not measurable for this way) */
#define N60_MEASURE_ERR_UNSTABLE (-18)           /* v18: too few repeat-stable points */
#define N60_MEASURE_ERR_TOO_NOISY (-20)          /* v30: room noise too high for a music take (result still written) */
#define N60_MEASURE_ERR_NO_DELAY (-21)           /* v30: no delay between the played signal and the capture */

/* Largest offline transform: 2^24 points (a 30 s sweep plus tail at 384 kHz). */
#define N60_MEASURE_MAX_TRANSFORM 16777216u

uint32_t n60_measure_abi_version(void);

/* Smallest power of two >= required_frames (and >= 2). Fails with ERR_SIZE above the maximum. */
int32_t n60_measure_transform_size(uint64_t required_frames, uint64_t *size_out);

/* ---- Exponential sine sweep ---- */

typedef struct n60_measure_ess_params {
    double sample_rate;
    double start_hz;
    double end_hz;
    double duration_seconds;   /* requested; a synchronised sweep rounds it (see info) */
    double level_dbfs;         /* peak, <= 0 */
    double fade_seconds;       /* half-Hann rise and fall, <= duration / 2 */
    uint32_t synchronised;     /* 1: Novak et al. 2015 synchronised ESS; 0: plain Farina ESS */
} n60_measure_ess_params;

typedef struct n60_measure_ess_info {
    uint64_t frame_count;
    double sweep_rate_seconds; /* L: instantaneous frequency is start_hz * exp(t / L) */
    double duration_seconds;   /* actual: L * ln(end / start) */
} n60_measure_ess_info;

int32_t n60_measure_ess_describe(const n60_measure_ess_params *params, n60_measure_ess_info *info_out);

/* Writes info.frame_count samples; fails with ERR_CAPACITY when capacity is smaller. */
int32_t n60_measure_ess_generate(const n60_measure_ess_params *params, float *out, uint64_t capacity,
                                 n60_measure_ess_info *info_out);

/* Seconds by which the k-th harmonic impulse precedes the linear impulse (k >= 2): L ln k. */
double n60_measure_ess_harmonic_lead_seconds(const n60_measure_ess_info *info, uint32_t harmonic);

/* ---- Deconvolution ---- */

/*
 * Regularised frequency-domain division Y conj(X) / (|X|^2 + lambda) with
 * lambda = regularization_ratio * max |X|^2, on a transform of transform_size(observed_count)
 * points. Returns the full circular response: out_count = transform size, so negative time
 * (harmonic impulses of an ESS) sits at the end of the buffer. The output is not windowed.
 */
int32_t n60_measure_deconvolve(const float *excitation, uint64_t excitation_count,
                               const float *observed, uint64_t observed_count,
                               double regularization_ratio,
                               float *out, uint64_t out_capacity, uint64_t *out_count);

/* ---- Synthetic reference room ---- */

#define N60_MEASURE_ROOM_BANDS 7 /* octave bands 125 Hz .. 8 kHz */

typedef struct n60_measure_room_params {
    double sample_rate;
    uint32_t seed;
    double direct_delay_seconds;     /* acoustic path, added to the IR */
    double direct_gain;
    double ir_seconds;               /* IR length, longer than the longest RT60 */
    double rt60_seconds[N60_MEASURE_ROOM_BANDS]; /* per octave band, 125 Hz .. 8 kHz */
    double diffuse_level_db;         /* diffuse tail level relative to the direct impulse */
    double mode_frequencies_hz[4];   /* 0 disables a mode */
    double mode_decay_seconds[4];    /* RT60 of each mode */
    double mode_level_db[4];         /* relative to the direct impulse */
    /* Capture model (n60_measure_room_capture only). */
    double harmonic_db[4];           /* H2..H5 re the instantaneous fundamental; <= -200 off */
    double latency_seconds;          /* playback-to-capture latency */
    double drift_ppm;                /* capture clock fast (+) or slow (-) against playback */
    double noise_dbfs;               /* RMS of seeded white noise; <= -200 off */
    uint32_t noise_seed;             /* 0: use seed; else an independent noise stream (repeats) */
} n60_measure_room_params;

/* Fills a deterministic default room for the rate (flat direct, 0.4 s RT60, no distortion). */
void n60_measure_room_defaults(double sample_rate, n60_measure_room_params *params);

int32_t n60_measure_room_ir_length(const n60_measure_room_params *params, uint64_t *frames_out);
int32_t n60_measure_room_ir(const n60_measure_room_params *params, float *out, uint64_t capacity,
                            uint64_t *count_out);

/* Frames the capture of `excitation_count` samples occupies (excitation + IR + latency + guard). */
int32_t n60_measure_room_capture_length(const n60_measure_room_params *params,
                                        uint64_t excitation_count, uint64_t *frames_out);
/*
 * Ideal harmonic generator (exact H2..H5 relative to the fundamental), then the room IR,
 * latency, clock drift (cubic interpolation) and seeded noise.
 */
int32_t n60_measure_room_capture(const n60_measure_room_params *params,
                                 const float *excitation, uint64_t excitation_count,
                                 float *out, uint64_t capacity, uint64_t *count_out);

/* ---- Multi-source, multi-seat reference room (E10 S1) ----
 * N sources by K seats. Every seat shares the direct sound's early reflections (coherent), has its
 * own modal gains (so levels differ between seats), its own diffuse tail and noise, and one set of
 * second-order allpass sections gives every path a known excess phase and group delay.
 */
#define N60_MEASURE_MULTIROOM_MAX 8
#define N60_MEASURE_MULTIROOM_REFLECTIONS 4
#define N60_MEASURE_MULTIROOM_ALLPASS 4

typedef struct n60_measure_multiroom_params {
    uint32_t struct_size;
    n60_measure_room_params base;     /* direct path, modes, diffuse tail; capture fields unused */
    uint32_t source_count;            /* 1 .. MULTIROOM_MAX */
    uint32_t seat_count;              /* 1 .. MULTIROOM_MAX */
    double source_delay_seconds[N60_MEASURE_MULTIROOM_MAX]; /* added to the direct delay per source */
    double seat_delay_seconds[N60_MEASURE_MULTIROOM_MAX];   /* added to the direct delay per seat */
    double modal_variation;           /* seat modal gain = 1 + modal_variation * u, u in [-1, 1) seeded */
    uint32_t reflection_count;
    double reflection_delay_seconds[N60_MEASURE_MULTIROOM_REFLECTIONS]; /* after the base direct delay */
    double reflection_gain_db[N60_MEASURE_MULTIROOM_REFLECTIONS];       /* re the direct impulse */
    uint32_t allpass_count;
    double allpass_f0_hz[N60_MEASURE_MULTIROOM_ALLPASS];
    double allpass_q[N60_MEASURE_MULTIROOM_ALLPASS];
    double ir_noise_dbfs;             /* seeded white noise added per (source, seat) IR; <= -200 off */
    /* E19 S1: per-source modal gain and phase, so two sources can cancel a mode. Source s drives mode m with
     * gain source_mode_gain[s][m] (re the seat's modal level) and phase source_mode_phase_rad[s][m] added to
     * the mode's sine. n60_measure_multiroom_defaults sets gain 1 and phase 0 (the E10 room unchanged). Read
     * only when struct_size covers them, so callers built against ABI 3 keep their rooms. */
    double source_mode_gain[N60_MEASURE_MULTIROOM_MAX][4];
    double source_mode_phase_rad[N60_MEASURE_MULTIROOM_MAX][4];
} n60_measure_multiroom_params;

void n60_measure_multiroom_defaults(double sample_rate, n60_measure_multiroom_params *params);
int32_t n60_measure_multiroom_ir_length(const n60_measure_multiroom_params *params, uint64_t *frames_out);
int32_t n60_measure_multiroom_ir(const n60_measure_multiroom_params *params, uint32_t source, uint32_t seat,
                                 float *out, uint64_t capacity, uint64_t *count_out);
/* Direct arrival of one path in frames. */
double n60_measure_multiroom_arrival_frames(const n60_measure_multiroom_params *params, uint32_t source, uint32_t seat);
/* Analytic phase (radians, continuous from 0) and group delay (seconds) of the allpass sections. */
double n60_measure_multiroom_allpass_phase(const n60_measure_multiroom_params *params, double hz);
double n60_measure_multiroom_allpass_group_delay(const n60_measure_multiroom_params *params, double hz);

/* ---- Predicted treated impulse response (E19 S1, design note 2) ----
 * One seat, 1 .. PREDICT_MAX_SOURCES sources: out = sum over s of plants[s] * filters[s] (linear convolution).
 * The plant is the source's measured IR at the seat, already through the known downstream chain; the filter
 * is that source's treatment filter. Plants and filters share one rate (the device rate or fs/D); the maths
 * has no rate. A one-tap filter is applied exactly (identity gives the measured sum); longer filters use
 * double-precision FFT convolution (error under -120 dB re the output peak). Every source needs at least one
 * plant sample and one filter tap; an excluded source is passed with the single tap 0. Output length is
 * max over s of (plant_counts[s] + filter_counts[s] - 1). Offline; allocates; never on an audio thread.
 */
#define N60_MEASURE_PREDICT_MAX_SOURCES 8

int32_t n60_measure_predict_treated_length(uint32_t source_count, const uint64_t *plant_counts,
                                           const uint64_t *filter_counts, uint64_t *frames_out);
int32_t n60_measure_predict_treated_ir(uint32_t source_count, const float *const *plants, const uint64_t *plant_counts,
                                       const float *const *filters, const uint64_t *filter_counts,
                                       float *out, uint64_t capacity, uint64_t *count_out);

/* ---- Timing reference and repeat averaging (E11 S2, design notes 4 and 5) ---- */

#define N60_MEASURE_MAX_REPEATS 16

/* Timing tiers recorded on each measurement. */
#define N60_MEASURE_TIMING_LOOPBACK 1  /* electrical loopback channel: exact */
#define N60_MEASURE_TIMING_ACOUSTIC 2  /* reference chirp on a reference speaker */
#define N60_MEASURE_TIMING_NONE 3      /* direct arrival, no inter-channel delay reported */

typedef struct n60_measure_chirp_params {
    double sample_rate;
    double start_hz;          /* 2000 */
    double end_hz;            /* 0: min(20000, 0.45 * sample_rate) */
    double duration_seconds;  /* 0.25 */
    double level_dbfs;        /* peak, <= 0 */
    double fade_seconds;      /* half-Hann rise and fall; 0.005 */
} n60_measure_chirp_params;

void n60_measure_chirp_defaults(double sample_rate, n60_measure_chirp_params *params);
int32_t n60_measure_chirp_length(const n60_measure_chirp_params *params, uint64_t *frames_out);
int32_t n60_measure_chirp_generate(const n60_measure_chirp_params *params, float *out, uint64_t capacity,
                                   uint64_t *count_out);

typedef struct n60_measure_arrival {
    double arrival_frames;          /* sub-sample capture frame at which the template begins */
    double peak_to_neighbourhood_db;/* correlation peak over the RMS of the rest of the correlation */
} n60_measure_arrival;

/*
 * Matched-filter arrival of `tmpl` inside `capture` (FFT cross-correlation, parabolic peak).
 * Used for tier (a) (template = the loopback program) and tier (b) (template = the chirp).
 * Returns ERR_TIMING_REFERENCE when the peak is under `min_peak_db` above the neighbourhood
 * (default 20); `arrival_out` is still filled so the UI can show why it failed.
 */
int32_t n60_measure_find_arrival(const float *tmpl, uint64_t tmpl_count, const float *capture,
                                 uint64_t capture_count, double sample_rate, double min_peak_db,
                                 n60_measure_arrival *arrival_out);

/* Tier (c): sub-sample position of the largest |sample| of [begin, end) with a parabolic peak. */
int32_t n60_measure_peak_position(const float *data, uint64_t count, uint64_t begin, uint64_t end,
                                  double *position_out);

typedef struct n60_measure_average_params {
    double sample_rate;
    uint32_t repeat_count;           /* 1..N60_MEASURE_MAX_REPEATS */
    uint64_t length_frames;          /* every repeat has this many frames */
    uint64_t repeat_period_frames;   /* start-to-start spacing of the repeats, for the drift estimate */
    double min_coherence;            /* 0.9 */
    double max_level_diff_db;        /* 1.0, 200 Hz - 5 kHz level against the median repeat */
    double drift_warning_ppm;        /* 20 */
} n60_measure_average_params;

typedef struct n60_measure_average_result {
    uint32_t accepted_count;
    uint32_t rejected_mask;          /* bit r set: repeat r rejected */
    uint32_t drift_warning;          /* 1 when |drift_ppm| > drift_warning_ppm */
    double drift_ppm;                /* slope of the reference arrivals across repeats */
    double coherence[N60_MEASURE_MAX_REPEATS];
    double level_db[N60_MEASURE_MAX_REPEATS];
} n60_measure_average_result;

void n60_measure_average_defaults(double sample_rate, n60_measure_average_params *params);

/*
 * Aligns every repeat to repeat 0 using its reference `arrivals[r]` (frames, sub-sample, from
 * n60_measure_find_arrival or n60_measure_peak_position) with an exact FFT fractional shift,
 * rejects repeats whose coherence with the median repeat or whose level differ too much
 * (needs three or more repeats to reject), and writes the coherent time-domain mean of the
 * rest. Output length is length_frames. Deterministic.
 */
int32_t n60_measure_average_repeats(const n60_measure_average_params *params,
                                    const float *const *repeats, const double *arrivals,
                                    float *out, uint64_t capacity,
                                    n60_measure_average_result *result_out);

/* ---- Device offset (v6, E37 S4a) ----
 *
 * The fixed time between two output devices playing the same graph frame, measured with a loopback cable: the master
 * device's probe channel goes to input A and the satellite's to input B of one two-input device, so both arrivals share
 * one converter clock and the input's own latency and drift cancel in the difference. The probe is the timing chirp
 * (n60_measure_chirp_*) with the offset defaults below; the template is the same chirp generated at the capture rate.
 * The band stops at 18 kHz so the same continuous signal exists at every standard rate (below 0.45 x 44.1 kHz and inside
 * the clock resampler's passband), whatever the master, satellite and capture rates are.
 *
 * Per repeat, the sub-sample arrival on each input (n60_measure_find_arrival), then B - A; the result is the median of the
 * repeats and their spread (largest minus smallest). Refused by name: an arrival under min_peak_db (WEAK), a spread over
 * max_spread_master_frames (SPREAD), an offset over max_offset_master_frames (LIMIT). The cable check plays one probe at a
 * time and refuses an arrival on the other input (WRONG_INPUT). Offline: allocates, deterministic. */

#define N60_MEASURE_OFFSET_MAX_REPEATS 16

/* 2 kHz to 18 kHz, 50 ms, -30 dBFS peak, 5 ms fades, at `sample_rate`. */
void n60_measure_offset_chirp_defaults(double sample_rate, n60_measure_chirp_params *params);

typedef struct n60_measure_offset_params {
    double capture_rate;              /* the loopback input's rate (Hz) */
    double master_rate;               /* the graph's rate (Hz): the unit of the limits and of offset_master_frames */
    double min_peak_db;               /* 20: correlation peak over its neighbourhood */
    double max_spread_master_frames;  /* 0.25 */
    double max_offset_master_frames;  /* 4194304 (the graph's delay limit, N60_GRAPH_MAX_DELAY_FRAMES) */
} n60_measure_offset_params;

void n60_measure_offset_defaults(double capture_rate, double master_rate, n60_measure_offset_params *params);

typedef struct n60_measure_offset_result {
    uint32_t repeat_count;
    uint32_t reserved;
    double offset_seconds;            /* median B - A: positive when the satellite (input B) arrives later */
    double offset_master_frames;      /* offset_seconds x master_rate */
    double spread_master_frames;      /* (largest - smallest difference) x master_rate */
    double weakest_peak_db;           /* the lowest arrival peak of every repeat on both inputs */
    double difference_seconds[N60_MEASURE_OFFSET_MAX_REPEATS];
} n60_measure_offset_result;

/*
 * `input_a` and `input_b` hold `repeats` captures of `frames_per_repeat` frames each, back to back (repeat r starts at
 * r x frames_per_repeat), at capture_rate. `tmpl` is the chirp at capture_rate. The result is filled whenever the
 * arguments are valid, refused or not, so the UI can say why.
 */
int32_t n60_measure_offset_estimate(const n60_measure_offset_params *params, const float *tmpl, uint64_t tmpl_count,
                                    const float *input_a, const float *input_b, uint64_t frames_per_repeat,
                                    uint32_t repeats, n60_measure_offset_result *result_out);

typedef struct n60_measure_offset_cable {
    double peak_db_a;                 /* arrival peak on each input (-300 when no correlation at all) */
    double peak_db_b;
    uint32_t arrived_on;              /* 0 = A, 1 = B, 2 = both, 3 = neither */
    uint32_t reserved;
} n60_measure_offset_cable;

/* One probe played on one device only: OK when it arrives on `expected_input` (0 = A, 1 = B) and not on the other;
 * WRONG_INPUT when it arrives on the other (or on both); WEAK when it arrives on neither. */
int32_t n60_measure_offset_check_cable(const n60_measure_offset_params *params, const float *tmpl, uint64_t tmpl_count,
                                       const float *input_a, const float *input_b, uint64_t frames,
                                       uint32_t expected_input, n60_measure_offset_cable *cable_out);

/* ---- Loopback probe analysis (v13, E21 S15 part 3a; G93) ----
 *
 * Offline analysis of a loopback capture (a cable from an output to an input) for the bench kit (E22 S0b). The shell
 * only records the capture and shows the report; every number is computed here. Method: delay by normalised
 * cross-correlation of a reference segment against the capture (FFT, n60_measure_convolve) with a parabolic refinement
 * of the raw correlation peak (sub-sample); sample and true peak (4x oversampling with a 32-tap Hann-windowed sinc per
 * phase, as in ITU-R BS.1770-4 annex 2); null depth as the residual-to-reference energy ratio after alignment; steps as
 * jumps of the aligned, gain-fitted residual above a dBFS threshold between neighbouring samples; clock drift as the
 * change of delay between a window near the start and one near the end of the run. Every level is floored at
 * N60_MEASURE_LOOPBACK_DB_FLOOR so identical signals report a finite number. Valid at every rate to 384 kHz; mono.
 * Offline: allocates (an allocation failure terminates: the core builds without exceptions), deterministic (fixed
 * summation order), never called from an audio callback. Rates above N60_MEASURE_LOOPBACK_MAX_RATE and search or
 * stimulus lengths above N60_MEASURE_LOOPBACK_MAX_SECONDS are refused. */

#define N60_MEASURE_LOOPBACK_MAX_RATE 1.0e7
#define N60_MEASURE_LOOPBACK_MAX_SECONDS 3600.0
#define N60_MEASURE_LOOPBACK_DEFAULT_SEED 0x9E3779B97F4A7C15ull
#define N60_MEASURE_LOOPBACK_DB_FLOOR (-200.0)
#define N60_MEASURE_LOOPBACK_MIN_CORRELATION 0.3   /* weaker peaks report no delay */
#define N60_MEASURE_LOOPBACK_DEFAULT_LENGTH 16384u /* reference segment of a delay search */
#define N60_MEASURE_LOOPBACK_DEFAULT_WINDOW 8192u  /* drift window */
#define N60_MEASURE_LOOPBACK_DEFAULT_SEARCH_SECONDS 0.25
#define N60_MEASURE_LOOPBACK_DEFAULT_STEP_DBFS (-60.0)

/* Frames of a stimulus of `seconds` at `sample_rate`: round(sample_rate x seconds); 0 for a rate outside
 * (0, N60_MEASURE_LOOPBACK_MAX_RATE] or seconds outside (0, N60_MEASURE_LOOPBACK_MAX_SECONDS]. */
uint64_t n60_measure_loopback_stimulus_frames(double sample_rate, double seconds);

/* Deterministic white-noise probe at -12 dBFS peak with 5 ms linear fades (SplitMix64 from `seed`, so streams from
 * different seeds are uncorrelated). Writes `count` samples. ERR_ARGUMENT for a null output or a bad rate. */
int32_t n60_measure_loopback_stimulus(double sample_rate, uint64_t seed, float *out, uint64_t count);

typedef struct n60_measure_loopback_delay {
    double samples;     /* lag of the capture behind the reference, in samples (fractional) */
    double seconds;     /* samples / sample_rate */
    double correlation; /* normalised correlation at the peak, 0..1 */
} n60_measure_loopback_delay;

/* Delay of `captured` behind `reference`, searched over lags lag_lo..lag_hi (inclusive). The reference segment
 * reference_start .. reference_start + min(length, reference_count - reference_start) is slid over the capture.
 * Returns 1 and fills `out`, or 0 when there is no usable delay: a bad argument, a segment under 16 samples, a capture
 * too short for lag_hi, a searched capture window plus segment over N60_MEASURE_MAX_TRANSFORM samples, a silent
 * segment, or a peak correlation under N60_MEASURE_LOOPBACK_MIN_CORRELATION. */
int32_t n60_measure_loopback_find_delay(const float *reference, uint64_t reference_count, uint64_t reference_start,
                                        uint64_t length, const float *captured, uint64_t captured_count,
                                        uint64_t lag_lo, uint64_t lag_hi, double sample_rate,
                                        n60_measure_loopback_delay *out);

/* 20 log10 of the largest |x|, floored; the floor for no samples. */
double n60_measure_loopback_sample_peak_dbfs(const float *x, uint64_t count);

/* True peak by 4x oversampling, in dBFS, floored. Never below the sample peak. */
double n60_measure_loopback_true_peak_dbfs(const float *x, uint64_t count);

/* Residual energy over reference energy, in dB, after aligning `captured` `delay` samples behind `reference`. With
 * fit_gain the capture is scaled by the least-squares gain first (a level offset is not a null failure). Returns 1 and
 * writes the depth (floored), or 0 when nothing overlaps or the reference is silent. */
int32_t n60_measure_loopback_null_depth_db(const float *reference, uint64_t reference_count, const float *captured,
                                           uint64_t captured_count, uint64_t delay, int32_t fit_gain, double *depth_db);

/* Indices (into the reference) where the aligned, gain-fitted residual jumps by more than threshold_dbfs between
 * neighbouring samples (a click or a step from an edit, a switch or an arm). Adjacent indices collapse into one event.
 * Writes at most `capacity` events in order (events may be null when capacity is 0) and returns the total found;
 * 0 for a non-finite threshold. */
uint64_t n60_measure_loopback_step_events(const float *reference, uint64_t reference_count, const float *captured,
                                          uint64_t captured_count, uint64_t delay, double threshold_dbfs,
                                          uint64_t *events, uint64_t capacity);

/* Clock drift of the capture against the reference in parts per million: the change of delay between a window at the
 * start (from `window`) and one at the end (from reference_count - 2 window) of the run, over the distance between
 * them. Positive: the capture clock runs slow, so the delay grows. The first delay is searched over
 * 0 .. sample_rate x search_seconds, the second within max(64, 10 ms) of it. Returns 1 and writes ppm, or 0 when
 * either run is shorter than 4 windows or either delay is not found. */
int32_t n60_measure_loopback_drift_ppm(const float *reference, uint64_t reference_count, const float *captured,
                                       uint64_t captured_count, double sample_rate, uint64_t window,
                                       double search_seconds, double *ppm);

typedef struct n60_measure_loopback_report {
    double sampleRate;
    uint64_t frames;           /* captured frames */
    uint64_t stepCount;
    uint32_t hasLatency;       /* each has* flag says whether the matching value is meaningful */
    uint32_t hasNullDepth;
    uint32_t hasFirstStep;
    uint32_t hasDrift;
    double latencyMs;
    double delaySamples;
    double correlation;
    double samplePeakDbfs;     /* of the capture */
    double truePeakDbfs;
    double nullDepthDb;
    double firstStepSeconds;
    double driftPpm;
} n60_measure_loopback_report;

/* One whole run: the delay is searched in 0 .. sample_rate x search_seconds from a reference segment that starts
 * min(reference_count / 4, 10 ms) in (past any fade) and is at most N60_MEASURE_LOOPBACK_DEFAULT_LENGTH long; null
 * depth, steps (at N60_MEASURE_LOOPBACK_DEFAULT_STEP_DBFS) and drift use that delay, rounded. Nothing is hidden: a
 * missing correlation leaves the delay-based flags 0. The peaks are always filled. `reference` may be null with
 * reference_count 0 (levels only). Returns N60_MEASURE_OK, or ERR_ARGUMENT for a null report, a null capture with a
 * non-zero count, a rate outside 0 < rate <= N60_MEASURE_LOOPBACK_MAX_RATE, or search_seconds outside
 * 0 .. N60_MEASURE_LOOPBACK_MAX_SECONDS. Drift always searches N60_MEASURE_LOOPBACK_DEFAULT_SEARCH_SECONDS. */
int32_t n60_measure_loopback_analyse(const float *reference, uint64_t reference_count, const float *captured,
                                     uint64_t captured_count, double sample_rate, double search_seconds,
                                     int32_t fit_gain, n60_measure_loopback_report *report);

/* ---- Harmonic distortion from a synchronised-ESS response (E11 S3, design note 9) ---- */

#define N60_MEASURE_MAX_HARMONIC 5
#define N60_MEASURE_NO_DATA_DB (-999.0) /* a curve point whose harmonic lies above the sweep band */

typedef struct n60_measure_distortion_params {
    double sample_rate;
    double sweep_start_hz;
    double sweep_end_hz;
    double sweep_rate_seconds;       /* L from n60_measure_ess_info */
    uint64_t linear_index;           /* frame of the linear impulse; UINT64_MAX: largest |sample| in the first half */
    double smoothing_octaves;        /* power smoothing of every curve; 1/3 */
    uint32_t points_per_octave;      /* output grid density, log spaced; 12 */
    double response_seconds;         /* room response one wants inside each harmonic window; 0.05 */
    double edge_guard_octaves;       /* a harmonic point is reported only when its smoothing band ends this far
                                        below sweep_end_hz (the sweep's fade-out and the regularised division
                                        corrupt the last part of the band); 0.1 */
} n60_measure_distortion_params;

typedef struct n60_measure_distortion_info {
    uint32_t point_count;
    uint64_t linear_index;           /* as used */
    double min_window_seconds;       /* shortest harmonic window (H5), half the gap to H4 */
    double min_sweep_seconds;        /* shortest sweep whose H5 window holds response_seconds */
    uint32_t clean_separation;       /* 1 when the sweep is at least min_sweep_seconds */
} n60_measure_distortion_info;

void n60_measure_distortion_defaults(double sample_rate, const n60_measure_ess_info *sweep,
                                     double start_hz, double end_hz, n60_measure_distortion_params *params);

/* Shortest sweep over start..end for which the 5th harmonic window holds response_seconds. */
double n60_measure_distortion_min_sweep_seconds(double start_hz, double end_hz, double response_seconds);

/*
 * `response` is the full circular deconvolved response of a synchronised sweep (n60_measure_deconvolve
 * output). The k-th harmonic impulse sits L ln k before the linear one; each is windowed to half the
 * gap to the next impulse in time and its spectrum read at k f, so harmonic k is plotted against the
 * fundamental f in dB re the linear response at f. Arrays hold `capacity` points; frequency_hz and
 * the dB curves are filled for point_count points. harmonic_db[k-2] is N60_MEASURE_NO_DATA_DB where
 * k f exceeds the sweep band. thd_db sums the harmonics that are in band (power).
 */
int32_t n60_measure_distortion_analyze(const n60_measure_distortion_params *params,
                                       const float *response, uint64_t response_count,
                                       double *frequency_hz, double *fundamental_db,
                                       double *harmonic_db[N60_MEASURE_MAX_HARMONIC - 1], double *thd_db,
                                       uint32_t capacity, n60_measure_distortion_info *info_out);

/* ---- Decay times from an impulse response (E11 S3, design note 9) ---- */

#define N60_MEASURE_DECAY_OCTAVE 1
#define N60_MEASURE_DECAY_THIRD_OCTAVE 3

#define N60_MEASURE_DECAY_FLAG_EDT_RANGE 1u   /* decay range under 10 dB: EDT not reported */
#define N60_MEASURE_DECAY_FLAG_T20_RANGE 2u   /* under 25 dB: T20 not reported */
#define N60_MEASURE_DECAY_FLAG_T30_RANGE 4u   /* under 35 dB: T30 not reported */
#define N60_MEASURE_DECAY_FLAG_NO_DECAY 8u    /* no measurable decay (silent or not decaying) */

typedef struct n60_measure_decay_band {
    double centre_hz;                /* exact base-10 centre (1000 * 10^(0.1 n) for thirds) */
    double edt_seconds;              /* 0 when unavailable; see flags */
    double t20_seconds;
    double t30_seconds;
    double rt60_seconds;             /* T30 when available, else T20, else EDT, else 0 */
    double decay_range_db;           /* Schroeder drop reached before the noise floor */
    double noise_floor_db;           /* re the band peak */
    uint32_t flags;
} n60_measure_decay_band;

/*
 * Causal IEC 61260-1 base-10 band filters (double, order 3 Butterworth band-pass), Lundeby
 * truncation with noise compensation, Schroeder backward integration. Bands are those with
 * nominal centres in [min_centre_hz, max_centre_hz] (63..8000 by default; the analyser itself reaches down to 16 Hz) whose upper edge is
 * under 0.45 fs. bands_per_octave is 1 or 3.
 */
int32_t n60_measure_decay_analyze(const float *ir, uint64_t count, double sample_rate,
                                  uint32_t bands_per_octave, double min_centre_hz, double max_centre_hz,
                                  n60_measure_decay_band *bands, uint32_t capacity, uint32_t *band_count);

/* ---- Waterfall (cumulative spectral decay) and spectrogram (E11 S4, design note 9) ---- */

typedef struct n60_measure_waterfall_params {
    double sample_rate;
    uint64_t arrival_index;     /* direct arrival frame; UINT64_MAX: largest |sample| */
    double step_seconds;        /* slice spacing: 0.0003 (speaker) or 0.02 (room) */
    uint32_t slice_count;       /* 40 (speaker) or 30 (room) */
    double window_seconds;      /* fixed end of every window, measured from the arrival */
    double rise_seconds;        /* half-Hann rise ending at each slice start; 0.0001 */
    double smoothing_octaves;   /* power smoothing; 1/24 */
    uint32_t points_per_octave; /* log-spaced output grid; 24 */
    double min_hz;              /* 20 */
    double max_hz;              /* min(20000, 0.45 fs) */
} n60_measure_waterfall_params;

typedef struct n60_measure_waterfall_info {
    uint32_t point_count;       /* frequency points per slice */
    uint32_t slice_count;
    uint64_t arrival_index;     /* as used */
    uint64_t end_index;         /* fixed window end (exclusive), clamped to the response length */
} n60_measure_waterfall_info;

/* room = 0: speaker preset (0.3 ms x 40, window 3x the slice span); 1: room preset (20 ms x 30, 2x). */
void n60_measure_waterfall_defaults(double sample_rate, uint32_t room, n60_measure_waterfall_params *params);

/* Grid sizes only (no data needed). */
int32_t n60_measure_waterfall_describe(const n60_measure_waterfall_params *params, n60_measure_waterfall_info *info_out);

/*
 * Slice i covers [arrival + i step, end) with a half-Hann rise in the frames before it and a half-Hann
 * fall over the last quarter of the fixed window; its power spectrum is smoothed and read on the log
 * grid. out_db is slice-major (slice * point_count + point), dB with the loudest cell at 0, and holds
 * out_capacity cells (>= slice_count * point_count). A slice with under 16 frames left reads
 * N60_MEASURE_NO_DATA_DB.
 */
int32_t n60_measure_waterfall_analyze(const n60_measure_waterfall_params *params, const float *ir,
                                      uint64_t count, double *frequency_hz, double *out_db,
                                      uint64_t out_capacity, n60_measure_waterfall_info *info_out);

typedef struct n60_measure_spectrogram_params {
    double sample_rate;
    double window_seconds;      /* Hann (periodic); 0.01 */
    double max_hz;              /* 0: min(20000, 0.45 fs) */
    uint64_t begin_index;       /* first frame analysed */
    uint64_t end_index;         /* 0: the whole response */
} n60_measure_spectrogram_params;

typedef struct n60_measure_spectrogram_info {
    uint32_t frame_count;
    uint32_t bin_count;         /* bins 0 .. bin_count-1 at k * hz_per_bin */
    uint32_t window_frames;
    uint32_t hop_frames;        /* window / 4: 75 % overlap */
    uint32_t fft_size;
    double hz_per_bin;
    uint64_t begin_index;       /* frame j covers [begin + j hop, begin + j hop + window) */
} n60_measure_spectrogram_info;

void n60_measure_spectrogram_defaults(double sample_rate, n60_measure_spectrogram_params *params);
int32_t n60_measure_spectrogram_describe(const n60_measure_spectrogram_params *params, uint64_t count,
                                         n60_measure_spectrogram_info *info_out);
/* out_db is frame-major (frame * bin_count + bin), dB with the loudest cell at 0, floor -200. */
int32_t n60_measure_spectrogram_analyze(const n60_measure_spectrogram_params *params, const float *ir,
                                        uint64_t count, double *out_db, uint64_t out_capacity,
                                        n60_measure_spectrogram_info *info_out);

/* ---- Live monitor: SPSC ring, SPL meter, RTA (E11 S8, design note 7) ---- */

/*
 * Input monitor ring. One producer (the input-only IOProc) and one consumer (the analysis worker).
 * Mono float samples. Producer calls are wait-free and allocation-free; create and destroy are
 * control-plane. When the ring is full the frames that do not fit are dropped and counted, never
 * waited for.
 */
typedef struct n60_monitor_ring n60_monitor_ring;

/* capacity_frames: power of two, 256 .. 2^24. */
int32_t n60_monitor_ring_create(uint32_t capacity_frames, n60_monitor_ring **ring_out);
void n60_monitor_ring_destroy(n60_monitor_ring *ring);
/* Producer. Reads `frames` samples spaced `stride` floats apart (interleaved channel); non-finite samples are
 * stored as 0. Returns the frames accepted; the rest are counted as overruns. */
uint32_t n60_monitor_ring_push(n60_monitor_ring *ring, const float *samples, uint32_t stride, uint32_t frames);
/* Consumer. Returns frames copied (<= max_frames). */
uint32_t n60_monitor_ring_pop(n60_monitor_ring *ring, float *out, uint32_t max_frames);
uint32_t n60_monitor_ring_available(const n60_monitor_ring *ring);
uint64_t n60_monitor_ring_overrun_frames(const n60_monitor_ring *ring);
/* Consumer, while the producer is stopped. */
void n60_monitor_ring_reset(n60_monitor_ring *ring);

/*
 * SPL meter (IEC 61672-1 weightings as double-precision IIR designed per rate by the bilinear transform,
 * pre-warped at 1 kHz and normalised to 0 dB there). Levels are dB re digital full scale (a sine of peak 1.0
 * reads -3.01) plus the calibration offset. Fast and Slow are exponential time weightings (125 ms, 1 s) of
 * the weighted mean square; Leq is the weighted mean square since reset; C-peak is the largest absolute
 * C-weighted sample. Worker thread only. create allocates; process does not.
 */
#define N60_SPL_WEIGHT_Z 0
#define N60_SPL_WEIGHT_A 1
#define N60_SPL_WEIGHT_C 2
#define N60_SPL_FLOOR_DB (-200.0)

typedef struct n60_spl_meter n60_spl_meter;

typedef struct n60_spl_reading {
    double fast_db;
    double slow_db;
    double leq_db;
    double c_peak_db;
    double elapsed_seconds;
} n60_spl_reading;

int32_t n60_spl_create(double sample_rate, uint32_t weighting, n60_spl_meter **meter_out);
void n60_spl_destroy(n60_spl_meter *meter);
void n60_spl_reset(n60_spl_meter *meter);
/* Offset in dB added to every reading (acoustic calibrator or microphone sensitivity). */
int32_t n60_spl_set_calibration_db(n60_spl_meter *meter, double offset_db);
int32_t n60_spl_process(n60_spl_meter *meter, const float *samples, uint64_t count);
int32_t n60_spl_read(const n60_spl_meter *meter, n60_spl_reading *reading_out);
/* Magnitude in dB of the designed digital weighting at frequency_hz (0 dB at 1 kHz). */
int32_t n60_spl_weighting_response_db(double sample_rate, uint32_t weighting, double frequency_hz, double *db_out);

/*
 * Real-time analyser. IEC 61260-1 base-10 fractional-octave bands (1, 3, 6, 12, 24, 48 per octave) read from a
 * Hann-windowed FFT with 50 % overlap; each band is the power density integrated over its exact edges, so a
 * band narrower than a bin still reads correctly. Levels are dB re full scale plus calibration_db. Averaging
 * is in the power domain. Worker thread only.
 */
#define N60_RTA_AVERAGE_NONE 0
#define N60_RTA_AVERAGE_EXPONENTIAL 1
#define N60_RTA_AVERAGE_INFINITE 2

typedef struct n60_rta_params {
    double sample_rate;
    uint32_t fft_size;           /* power of two, 1024 .. 2^20; see n60_rta_default_fft_size */
    uint32_t bands_per_octave;   /* 1, 3, 6, 12, 24 or 48 */
    uint32_t averaging;          /* N60_RTA_AVERAGE_* */
    double time_constant_seconds;/* exponential averaging */
    double min_hz;               /* 0: 20 */
    double max_hz;               /* 0: min(20000, sample_rate / 2) */
    double calibration_db;
} n60_rta_params;

typedef struct n60_rta n60_rta;

/* Smallest power of two whose bin width is at most half the 20 Hz band width, within 4096 .. 2^20. */
int32_t n60_rta_default_fft_size(double sample_rate, uint32_t bands_per_octave, uint32_t *size_out);
/* Centres and edges of the bands with centre in [min_hz, max_hz] and upper edge at or below sample_rate / 2. */
int32_t n60_rta_band_layout(uint32_t bands_per_octave, double sample_rate, double min_hz, double max_hz,
                            double *centre_hz, double *lower_hz, double *upper_hz, uint32_t capacity,
                            uint32_t *band_count);
int32_t n60_rta_create(const n60_rta_params *params, n60_rta **rta_out);
void n60_rta_destroy(n60_rta *rta);
void n60_rta_reset(n60_rta *rta);
int32_t n60_rta_process(n60_rta *rta, const float *samples, uint64_t count);
uint32_t n60_rta_band_count(const n60_rta *rta);
uint64_t n60_rta_frames_analysed(const n60_rta *rta);
/* Writes band_count centres and levels (floor N60_SPL_FLOOR_DB); fails with ERR_CAPACITY when too small. */
int32_t n60_rta_read(const n60_rta *rta, double *centre_hz, double *level_db, uint32_t capacity, uint32_t *band_count);

/* ---- Room response analysis and program spectrum (E21 S5, ABI 5) ----
 * The maths of RoomCorrectionMeasurementAnalyzer and the program analyser, offline only (allocates,
 * deterministic, double precision). `impulse` is the full circular deconvolved response.
 */

/* Earliest credible onset (>= 10 % of the peak) in the first max(tail, 0.25 s) frames (at most half the
 * response), then the largest |sample| within 3 ms of it. ERR_NO_ARRIVAL for a silent response. */
int32_t n60_measure_direct_arrival(const float *impulse, uint64_t count, double sample_rate,
                                   uint64_t tail_frames, uint64_t *arrival_out);

/* Circular analysis window about the arrival: half-Hann rise over 10 ms before it, flat, half-Hann fall
 * over the last quarter of 500 ms after it; zero elsewhere. out holds `count` frames. */
int32_t n60_measure_window_impulse(const float *impulse, uint64_t count, uint64_t arrival_frame,
                                   double sample_rate, float *out, uint64_t capacity);

typedef struct n60_measure_response_params {
    double sample_rate;
    double start_hz;          /* sweep start; raised to one bin if lower */
    double end_hz;            /* sweep end; limited to 0.98 of Nyquist */
    uint32_t point_count;     /* log-spaced grid points, 2 .. 65536 (512 in the room-correction analyser) */
    double arrival_frames;    /* bulk delay removed from the phase */
} n60_measure_response_params;

/*
 * Transfer response of the windowed impulse (transform_size frames, a power of two) on a log grid:
 * mean power over the bins between each point's geometric neighbours (one bin when narrower), dB with a
 * -240 dB floor; phase with the arrival delay removed, wrapped then unwrapped along the grid.
 */
int32_t n60_measure_response_grid(const n60_measure_response_params *params, const float *windowed,
                                  uint64_t transform_size, double *frequency_hz, double *magnitude_db,
                                  double *phase_rad);

typedef struct n60_measure_stereo_bands_params {
    double sample_rate;
    uint32_t fft_size;        /* power of two; left and right each hold fft_size frames */
    uint32_t band_count;      /* log-spaced bands between min_hz and max_hz (288 in the analyser) */
    double min_hz;
    double max_hz;
} n60_measure_stereo_bands_params;

/*
 * Program analyser: Hann-windowed (symmetric) spectra of both channels; each band's linear amplitude
 * (2 / window sum) is the largest per-bin stereo energy mean sqrt((L^2 + R^2) / 2) across the band's bins.
 * frequency_hz receives the geometric band centres; callers convert to dB and hold peaks.
 */
int32_t n60_measure_stereo_band_amplitude(const n60_measure_stereo_bands_params *params, const float *left,
                                          const float *right, double *frequency_hz, double *amplitude);

/* ---- Program-analyser display maths (ABI v11, E21 S15) ----
 *
 * The maths the shell's analyser used to hold: window size, phase correlation, goniometer rotation, the dB clamp and the
 * peak hold. Swift gathers samples and shows the result. Offline or control thread; no allocation, no state.
 */
#define N60_MEASURE_ANALYSER_FLOOR_DB (-80.0f)
#define N60_MEASURE_ANALYSER_CEILING_DB 0.0f

/* Transform size of the analyser at a device rate: 4096 up to 72 kHz, 8192 to 144 kHz, 16384 to 288 kHz, else 32768. */
uint32_t n60_measure_analyser_fft_size(double sample_rate);

/* Normalised correlation sum(l r) / sqrt(sum l^2 sum r^2) over the first `count` frames (double sums), in [-1, 1].
 * Returns 1 and writes `*out` when valid; 0 (and leaves `*out`) when `count` is 0 or either channel is silent. */
int32_t n60_measure_analyser_phase_correlation(const float *left, const float *right, uint64_t count, float *out);

/* Goniometer rotation by 45 degrees: x = (l - r) / sqrt 2, y = (l + r) / sqrt 2. */
void n60_measure_analyser_goniometer(const float *left, const float *right, uint64_t count, float *x, float *y);

/* ---- Stereo scope display gain (ABI v24, E38 I12) ----
 *
 * A hardware goniometer's auto-gain for the Dashboard scope: a peak follower over the rotated points' radius with an
 * instant attack and a slow release (about 1.5 s), and a gain that brings the follower to N60_MEASURE_SCOPE_TARGET_RADIUS.
 * The gain never shrinks (it is at least 1), is capped at N60_MEASURE_SCOPE_MAX_GAIN (30 dB) so noise is never enlarged
 * more than that, and a follower below N60_MEASURE_SCOPE_FLOOR_RADIUS counts as that floor so silence stays dark.
 * Display only; the points themselves are unchanged. No allocation; the caller owns the follower float (start at 0).
 */
#define N60_MEASURE_SCOPE_TARGET_RADIUS 0.5f
#define N60_MEASURE_SCOPE_FLOOR_RADIUS 1.0e-4f
#define N60_MEASURE_SCOPE_MAX_GAIN 31.622776601683793f
#define N60_MEASURE_SCOPE_RELEASE_SECONDS 1.5f

/* Updates `*follower` from the peak radius of the `count` points (x, y), then returns the display gain. `dt_seconds` is the
 * time since the last call (0 or negative: no release). A null `follower` or points returns 1. */
float n60_measure_scope_gain(float *follower, const float *x, const float *y, uint64_t count, float dt_seconds);

/* 20 log10(amplitude) clamped to the floor and ceiling; the floor for a non-finite or non-positive amplitude. */
void n60_measure_analyser_amplitude_to_db(const double *amplitude, uint64_t count, float *db);

/* One peak-hold step per band. `reset` copies current into hold and zeroes the ages. Otherwise a band at or above its hold
 * takes the new level and age 0; a lower one ages for `hold_updates` steps, then the hold falls by `decay_db` per step but
 * never below the current level. */
void n60_measure_analyser_peak_hold(const float *current, float *hold, uint32_t *age, uint64_t count, int32_t reset,
                                    uint32_t hold_updates, float decay_db);

/* ---- Moving-microphone spatial average (ABI v7, E38 S1) ----
 *
 * The user moves the microphone slowly over the listening area while one speaker plays the generator's
 * N60_GENERATOR_PERIODIC_BAND_PINK (n60/graph.h, graph ABI v56) with period P. The mic stream is cut into consecutive,
 * non-overlapping frames of exactly P samples (rectangular window: leakage-free for a still mic, and a circular shift
 * leaves |Y_k| unchanged, so no reference channel and no arrival alignment are needed). Accepted frames are averaged in
 * power, P_k = mean |Y_k|^2, and |H_k|^2 = P_k / |X_k|^2, where |X_k| is the exact magnitude of the played table (the
 * same function the generator builds it from) times the level. Movement or a mic clock offset only moves power between
 * neighbouring bins, which the grid cells sum. This is a power average (peaks weigh more), unlike the dB mean the
 * sweep aggregator takes across positions.
 *
 * Grid: the sweep analyser's log grid (n60_measure_response_grid's frequencies for the same start, end and count).
 * Each point is the power mean of |H_k|^2 over the bins between its geometric neighbours; a cell with no bin
 * interpolates |H|^2 linearly between the two bins around its frequency. Nothing is smoothed. A unity loop reads 0 dB.
 *
 * Frames: a frame is rejected if any sample reaches clip_level, if a block pushed with N60_MEASURE_MOVAVG_DROPOUT
 * overlaps it, or if its in-band power (bins from low_hz to high_hz) is more than reject_db from the lower median of
 * the in-band powers of every frame so far that was not clipped or dropped (the current one included). Noise-floor
 * frames (pushed with the noise kind while nothing plays) give N_k; the usable range is the contiguous run of grid
 * points around snr_centre_hz whose cell SNR, (signal - noise) / noise, is at least snr_db. With no noise frames it is
 * the whole grid.
 *
 * Threading and memory: off-thread maths, not a graph stage. create allocates everything (frame buffer, FFT plan,
 * accumulators); push, snapshot and finish allocate nothing and never block. One thread at a time per object.
 * A push that completes a frame runs one period-length FFT (2^19 points at 384 kHz) and a median, so call it from
 * a worker thread, never from an audio IO callback.
 * Deterministic: fixed summation order, no threads, no randomness. */

#define N60_MEASURE_MOVAVG_PERIOD_MIN 32768u   /* 2^15, the period rule's floor; create also accepts any power of two from 256 */
#define N60_MEASURE_MOVAVG_PERIOD_MAX 1048576u /* 2^20, the generator's period limit */

#define N60_MEASURE_MOVAVG_DISCARD 0u /* countdown, fade-in, settling, fade-out: not analysed */
#define N60_MEASURE_MOVAVG_NOISE 1u   /* silence before the excitation starts: the noise floor */
#define N60_MEASURE_MOVAVG_SIGNAL 2u  /* the capture */

#define N60_MEASURE_MOVAVG_DROPOUT 1u /* push flag: the block overlaps a ring overrun or a reported dropout */

typedef struct n60_measure_movavg n60_measure_movavg; /* opaque */

typedef struct n60_measure_movavg_params {
    uint32_t struct_size;
    double sample_rate;         /* 8 kHz .. 768 kHz */
    uint32_t period_frames;     /* the generator period: n60_measure_movavg_period(sample_rate) */
    double low_hz;              /* excitation band edges, the generator's [4] and [5]: 20, min(20000, 0.45 fs) */
    double high_hz;
    double level_dbfs;          /* excitation RMS level, the generator's [0] after its ceiling clamp: -20 */
    double grid_start_hz;       /* the sweep grid: 20, 20000, 512 points */
    double grid_end_hz;
    uint32_t grid_points;       /* 2 .. 65536 */
    double reject_db;           /* in-band power distance from the running median that rejects a frame: 10 */
    double clip_level;          /* a sample magnitude at or above this rejects the frame: 0.999 */
    uint32_t min_frames;        /* accepted frames needed: 8 */
    double max_reject_fraction; /* rejected / (accepted + rejected) allowed: 0.25 */
    double snr_db;              /* cell SNR for the usable range: 10 */
    double snr_centre_hz;       /* the usable range grows from the grid point nearest this: 1000 */
    uint32_t max_frames;        /* frames whose in-band power is kept for the median (later frames are refused): 4096 */
} n60_measure_movavg_params;

/* Smallest power of two >= sample_rate x 1 s, clamped to [PERIOD_MIN, PERIOD_MAX]; 0 for a bad rate. */
uint32_t n60_measure_movavg_period(double sample_rate);
void n60_measure_movavg_defaults(double sample_rate, n60_measure_movavg_params *params);

/* One period of the excitation exactly as the generator's table holds it (type 6 with this period, edges and seed),
 * times the level: period_frames floats. The generator's lanes read the same table at different offsets. */
/* seed: 0 .. 16777216, as the generator. */
int32_t n60_measure_movavg_excitation(const n60_measure_movavg_params *params, uint32_t seed, float *out,
                                      uint64_t capacity);

int32_t n60_measure_movavg_create(const n60_measure_movavg_params *params, n60_measure_movavg **out);
void n60_measure_movavg_destroy(n60_measure_movavg *avg);

/* Appends `count` mono mic samples of one kind. A change of kind drops the partial frame and starts a new one.
 * flags: N60_MEASURE_MOVAVG_DROPOUT marks the frame these samples land in. */
int32_t n60_measure_movavg_push(n60_measure_movavg *avg, const float *samples, uint64_t count, uint32_t kind,
                                uint32_t flags);

typedef struct n60_measure_movavg_status {
    uint32_t accepted_frames;
    uint32_t rejected_frames;   /* clipped + dropout + level */
    uint32_t rejected_clipped;
    uint32_t rejected_dropout;
    uint32_t rejected_level;
    uint32_t noise_frames;
    double last_frame_level_db; /* in-band power of the last signal frame re the median (0 before any) */
    double frame_spread_db;     /* max - min in-band power of the accepted frames (0 before two) */
    double usable_low_hz;       /* finish only: the usable range (0, 0 when none) */
    double usable_high_hz;
    uint32_t noise_frames_skipped; /* noise frames that clipped or overlapped a dropout (not in the noise floor) */
    uint32_t refused_frames;       /* signal frames after max_frames level records (not analysed) */
} n60_measure_movavg_status;

/* The running average after the frames so far, for a live view. frequency_hz and magnitude_db take grid_points
 * values (either may be NULL); a grid point reads -240 dB before any accepted frame. status may be NULL. */
int32_t n60_measure_movavg_snapshot(const n60_measure_movavg *avg, double *frequency_hz, double *magnitude_db,
                                    uint64_t capacity, n60_measure_movavg_status *status);

/* The final average: as snapshot, plus the usable range in status and, when snr_db_out is not NULL, the cell SNR in
 * dB per grid point (+240 with no noise frames). Returns ERR_MOVAVG_TOO_FEW, ERR_MOVAVG_REJECTED or
 * ERR_MOVAVG_NO_SIGNAL when the take fails; the arrays and status are still written. */
int32_t n60_measure_movavg_finish(const n60_measure_movavg *avg, double *frequency_hz, double *magnitude_db,
                                  double *snr_db_out, uint64_t capacity, n60_measure_movavg_status *status);

/* ---- Distortion and compression against level (E11 S12, measure v8) ----
 * Stepped-level sweeps per speaker (owner, 7 Dec 2026, E11 G3): start at -30 dBFS, step up 6 dB, never above the cap;
 * stop when THD reaches 3 % or compression reaches 1 dB. Levels are the sweep's peak level (a sweep's RMS is 3 dB lower),
 * so the top step's RMS stays under the generator's -6 dBFS RMS ceiling. Offline only, like the rest of this header:
 * allocates, never throws, deterministic.
 */
#define N60_MEASURE_LEVEL_CAP_DBFS (-6.0)     /* no plan or step may exceed this (owner, E11 G3) */
#define N60_MEASURE_LEVEL_MAX_STEPS 16u
#define N60_MEASURE_LEVEL_BANDS 10u           /* octave bands centred 1 kHz x 2^k, k = -5 .. 4 (31.25 Hz .. 16 kHz) */

#define N60_MEASURE_LEVEL_STOP_THD 1u         /* THD reached thd_stop_percent somewhere in the evaluation band */
#define N60_MEASURE_LEVEL_STOP_COMPRESSION 2u /* an octave band compressed by compression_stop_db or more */

typedef struct n60_measure_level_params {
    uint32_t struct_size;
    double start_dbfs;            /* first step: -30 */
    double step_db;               /* rise per step: 6 (1 .. 12) */
    double cap_dbfs;              /* last allowed step: -6; must be <= N60_MEASURE_LEVEL_CAP_DBFS */
    double thd_stop_percent;      /* 3 */
    double compression_stop_db;   /* 1 */
    double low_hz;                /* evaluation band for THD and compression: 20 .. 20000 */
    double high_hz;
    uint32_t min_band_points;     /* an octave band with fewer transfer points reports no compression: 3 */
} n60_measure_level_params;

void n60_measure_level_defaults(n60_measure_level_params *params);

/* The ascending step levels start, start + step, ... up to cap (inclusive within 1e-9 dB), at most MAX_STEPS.
 * ERR_LEVEL_CAP when cap_dbfs or start_dbfs is above N60_MEASURE_LEVEL_CAP_DBFS. */
int32_t n60_measure_level_plan(const n60_measure_level_params *params, double *levels_dbfs, uint32_t capacity,
                               uint32_t *count_out);

/* Centre of octave band `band` (0 .. N60_MEASURE_LEVEL_BANDS - 1); 0 for a bad index. */
double n60_measure_level_band_centre_hz(uint32_t band);

typedef struct n60_measure_level_step {
    double level_dbfs;
    double max_thd_percent;       /* largest THD over the evaluation band (0 when no point is in band) */
    double max_thd_hz;            /* the fundamental where it occurs (0 when none) */
    uint32_t thd_points;          /* THD points inside the band */
    double max_compression_db;    /* largest octave-band compression (0 with no transfer delta) */
    double max_compression_hz;    /* that band's centre (0 when none) */
    uint32_t stop_flags;          /* N60_MEASURE_LEVEL_STOP_* */
} n60_measure_level_step;

/*
 * One step. thd_db is the distortion analysis's THD curve (dB re the fundamental, N60_MEASURE_NO_DATA_DB where no
 * harmonic is in band) against thd_frequency_hz. transfer_delta_db is this step's level-normalised transfer function
 * minus the reference (lowest) step's, against delta_frequency_hz; pass NULL and 0 for the reference step. Compression
 * in an octave band is minus the mean delta of its points (positive when the output rose less than the input).
 * band_compression_db (N60_MEASURE_LEVEL_BANDS values, may be NULL) gets each band's compression or
 * N60_MEASURE_NO_DATA_DB. ERR_LEVEL_CAP when level_dbfs is above the cap.
 */
int32_t n60_measure_level_assess_step(const n60_measure_level_params *params, double level_dbfs,
                                      const double *thd_frequency_hz, const double *thd_db, uint32_t thd_count,
                                      const double *delta_frequency_hz, const double *transfer_delta_db,
                                      uint32_t delta_count, double *band_compression_db, n60_measure_level_step *out);

typedef struct n60_measure_level_verdict {
    uint32_t steps_run;           /* steps up to and including the first stop */
    int32_t stop_index;           /* first step with a stop flag, or -1 */
    uint32_t stop_flags;          /* that step's flags */
    double clean_level_dbfs;      /* the highest step below the stop; N60_MEASURE_NO_DATA_DB when the first step stopped */
    uint32_t reached_cap;         /* 1 when no step stopped and the last step is the plan's last level */
} n60_measure_level_verdict;

/* Steps must ascend (ERR_ARGUMENT otherwise). Steps after the first stop are ignored (the runner never plays them). */
int32_t n60_measure_level_verdict_of(const n60_measure_level_params *params, const n60_measure_level_step *steps,
                                     uint32_t count, n60_measure_level_verdict *out);

/* ---- Multitone distortion (E11 S12, measure v8) ----
 * A periodic multitone: equal-amplitude tones on odd FFT bins of one period (so second-order products land between
 * tones), log spaced at tones_per_octave, seeded phases, scaled so the period's peak is peak_dbfs. Analysis averages
 * the power spectra of whole periods under a 4-term Blackman-Harris window (robust to a separate-clock microphone's
 * drift); a tone owns its bin +- guard_bins, and everything in the bins between two tones is distortion and noise.
 */
#define N60_MEASURE_MULTITONE_MAX_TONES 512u

typedef struct n60_measure_multitone_params {
    uint32_t struct_size;
    double sample_rate;           /* 8 kHz .. 768 kHz */
    uint32_t period_frames;       /* power of two, 4096 .. 2^21: n60_measure_multitone_period(sample_rate) */
    double low_hz;                /* 20 */
    double high_hz;               /* min(20000, 0.45 fs) */
    uint32_t tones_per_octave;    /* 1 .. 24: 3 */
    uint32_t guard_bins;          /* 2 .. 16: 4 (the window's main lobe) */
    double peak_dbfs;             /* the step level; <= 0 */
    uint32_t seed;                /* phases: 1 */
} n60_measure_multitone_params;

/* Smallest power of two >= sample_rate (one second or more), at least 4096; 0 for a bad rate. */
uint32_t n60_measure_multitone_period(double sample_rate);
void n60_measure_multitone_defaults(double sample_rate, double peak_dbfs, n60_measure_multitone_params *params);

/* The tone bins (ascending, odd). A candidate closer than 2 guard_bins + 3 bins to the previous tone is skipped. */
int32_t n60_measure_multitone_tones(const n60_measure_multitone_params *params, uint32_t *bins, uint32_t capacity,
                                    uint32_t *count_out);

/* One period (period_frames floats). Its largest |sample| is 10^(peak_dbfs / 20); rms_dbfs_out may be NULL. */
int32_t n60_measure_multitone_generate(const n60_measure_multitone_params *params, float *out, uint64_t capacity,
                                       double *rms_dbfs_out);

typedef struct n60_measure_multitone_info {
    uint32_t tone_count;
    uint32_t gap_count;           /* points written: tone_count - 1 */
    uint32_t periods_used;
    double total_dn_db;           /* all gap power over all tone power */
    double total_dn_percent;      /* 100 sqrt(that ratio) */
} n60_measure_multitone_info;

/*
 * `periods` whole periods of `capture` from start_frame (start past the playback latency and the room's settling).
 * Per gap between tones k and k + 1: frequency_hz the geometric mean of the two tones, tone_db their mean power (dB re
 * a full-scale sine), dn_db the gap's power re that mean (distortion and noise). Arrays hold `capacity` points.
 */
int32_t n60_measure_multitone_analyze(const n60_measure_multitone_params *params, const float *capture, uint64_t count,
                                      uint64_t start_frame, uint32_t periods, double *frequency_hz, double *tone_db,
                                      double *dn_db, uint32_t capacity, n60_measure_multitone_info *info_out);

/* ---- Two-tone intermodulation (IMD) and difference-frequency distortion (DFD) (E38 I15 S34, measure v29) ----
 * Offline maths, deterministic, never throws. One period (n60_measure_multitone_period) holds two tones on exact bins,
 * so every product lands on a bin of the same period.
 *   SMPTE: f1 low, f2 high, amplitudes 4:1 (SMPTE RP 120; IEC 60268-21). Reference A(f2).
 *     dn = (A(f2 - n f1) + A(f2 + n f1)) / A(f2); d2 = d1 of n = 1, d3 = n = 2, total = sqrt(sum dn^2, n = 1..4).
 *   DFD: equal tones f1 < f2 (CCIF twin tone). Reference A1 + A2.
 *     d2 = A(f2 - f1) / ref; d3 = (A(2 f1 - f2) + A(2 f2 - f1)) / ref; total = sqrt(d2^2 + d3^2).
 *     A product above 0.45 fs is not measured (upper_unmeasured); d3 then uses the lower product only.
 * Tones: the standard pair on the full band (SMPTE 60 Hz + 7 kHz; DFD min(20 kHz, 0.45 fs) and 1 kHz below it, from
 * f2 - max(80 Hz, f2 / 20)); a pass band [band_low_hz, band_high_hz] (a way's -6 dB edges) moves them: SMPTE f1 =
 * max(60, 2 fL), f2 = min(7000, fH / 2); DFD f2 = min(0.7 fH, standard f2), f1 = f2 - max(80, f2 / 20). A band that
 * leaves f2 <= 4 f1 (SMPTE) or no room for the products returns N60_MEASURE_ERR_BAND_TOO_NARROW.
 * Scaled so the period's peak is peak_dbfs (the series' peak rule).
 */
#define N60_MEASURE_TWOTONE_SMPTE 0u
#define N60_MEASURE_TWOTONE_DFD 1u
#define N60_MEASURE_TWOTONE_MAX_PRODUCTS 8u

typedef struct n60_measure_twotone_params {
    uint32_t struct_size;
    uint32_t kind;                /* N60_MEASURE_TWOTONE_SMPTE or _DFD */
    double sample_rate;           /* 8 kHz .. 768 kHz */
    uint32_t period_frames;       /* n60_measure_multitone_period(sample_rate) (power of two, 4096 .. 2^21) */
    double band_low_hz;           /* the pass band's lower edge; <= 20 is an open edge */
    double band_high_hz;          /* the upper edge; >= min(20000, 0.45 fs) is an open edge */
    double peak_dbfs;             /* the step level; <= 0 */
    uint32_t guard_bins;          /* 2 .. 16: 4 (the window's main lobe) */
} n60_measure_twotone_params;

void n60_measure_twotone_defaults(uint32_t kind, double sample_rate, double peak_dbfs, n60_measure_twotone_params *params);

typedef struct n60_measure_twotone_product {
    int32_t order_index;          /* SMPTE: n (1..4); DFD: 2 for f2 - f1, 3 for the two third-order products */
    int32_t side;                 /* -1 lower product, +1 upper */
    uint32_t bin;
    uint32_t measured;            /* 0 when above 0.45 fs (not measured) */
    uint32_t below_noise;         /* 1 when within 3 dB of the local noise floor: an upper bound, not a value */
    double frequency_hz;
    double ratio;                 /* amplitude re the reference (0 when not measured) */
    double level_db;              /* 20 log10 ratio (-300 when not measured) */
    double noise_db;              /* the local noise floor, same reference */
} n60_measure_twotone_product;

typedef struct n60_measure_twotone_tones {
    uint32_t struct_size;
    uint32_t kind;
    uint32_t period_frames;
    uint32_t f1_bin;
    uint32_t f2_bin;
    double f1_hz;                 /* on its bin */
    double f2_hz;
    double f1_amplitude;          /* before scaling: SMPTE 4 and 1, DFD 1 and 1 */
    double f2_amplitude;
    uint32_t product_count;
    uint32_t reserved;
    n60_measure_twotone_product products[N60_MEASURE_TWOTONE_MAX_PRODUCTS]; /* bin and frequency filled, level fields 0 */
} n60_measure_twotone_plan;

/* The tone and product bins for the params; ERR_BAND_TOO_NARROW when the pair does not fit the band. */
int32_t n60_measure_twotone_tones(const n60_measure_twotone_params *params, n60_measure_twotone_plan *out);

/* One period (period_frames floats); its largest |sample| is 10^(peak_dbfs / 20). */
int32_t n60_measure_twotone_generate(const n60_measure_twotone_params *params, float *out, uint64_t capacity);

typedef struct n60_measure_twotone_result {
    uint32_t struct_size;
    uint32_t kind;
    uint32_t periods_used;
    uint32_t product_count;
    uint32_t d2_upper_bound;      /* 1 when a product behind d2 is below noise: the percent is an upper bound */
    uint32_t d3_upper_bound;
    uint32_t total_upper_bound;
    uint32_t upper_unmeasured;    /* DFD: the upper third-order product is above 0.45 fs and was left out of d3 */
    double d2_percent, d3_percent, total_percent;
    double d2_db, d3_db, total_db;
    double f1_db, f2_db;          /* tone levels re a full-scale sine */
    n60_measure_twotone_product products[N60_MEASURE_TWOTONE_MAX_PRODUCTS];
} n60_measure_twotone_result;

/* `periods` whole periods of `capture` from start_frame, Blackman-Harris windowed, power averaged (robust to a
 * separate-clock microphone). Each product also reports its local noise floor (median power of the bins within +- 20
 * of it, clear of the tones and products, mean-corrected). */
int32_t n60_measure_twotone_analyze(const n60_measure_twotone_params *params, const float *capture, uint64_t count,
                                    uint64_t start_frame, uint32_t periods, n60_measure_twotone_result *out);

/* ---- Spectrum and convolution helpers (v9, E21 S14 part 2) ----
 * Shell analysis maths that used Accelerate (BRIR capture compensation, MIMO row-gain bounds, the unrouted plant model,
 * the spectrogram and meters, the loopback probe) call these instead, so the maths are portable. Double precision. */

/* |X[k]|^2 for k = 0 .. size/2 (size/2 + 1 values) of the first `count` samples of x zero padded (or cut) to `size`
 * points, a power of two in [4, N60_MEASURE_MAX_TRANSFORM]. Unnormalised: X[k] = sum x[j] exp(-2 pi i jk / size).
 * Allocates; for many frames of one size use a spectrum plan. */
int32_t n60_measure_power_spectrum(const float *x, uint64_t count, uint64_t size, double *power_out,
                                   uint64_t capacity);

/* A reusable plan for many frames of one size (a worker thread's spectrogram or meter). Create allocates everything;
 * n60_measure_spectrum_plan_power allocates nothing, so a worker may call it per frame. Not for the audio callback
 * (double-precision offline transform, about 2 size log2(size) flops). One plan belongs to one thread at a time. */
typedef struct n60_measure_spectrum_plan n60_measure_spectrum_plan;

/* size a power of two in [4, N60_MEASURE_MAX_TRANSFORM]. Returns ERR_ARGUMENT, ERR_SIZE or ERR_ALLOC on failure. */
int32_t n60_measure_spectrum_plan_create(uint64_t size, n60_measure_spectrum_plan **plan_out);
void n60_measure_spectrum_plan_destroy(n60_measure_spectrum_plan *plan);
uint64_t n60_measure_spectrum_plan_size(const n60_measure_spectrum_plan *plan);

/* x holds `size` samples (window them first); power_out receives size/2 + 1 values, as n60_measure_power_spectrum. */
int32_t n60_measure_spectrum_plan_power(n60_measure_spectrum_plan *plan, const float *x, double *power_out);

/* A reusable complex DFT plan (E21 S14 part 5, G90: replaces the shell's vDSP_DFT users). Out of place, float in and
 * out, double inside, unnormalised in both directions: forward is exp(-i), inverse exp(+i), and the caller scales the
 * inverse by 1/size. Create allocates everything; execute allocates nothing. Not for the audio callback. One plan
 * belongs to one thread at a time. size a power of two in [2, N60_MEASURE_MAX_TRANSFORM]. */
typedef struct n60_measure_dft_plan n60_measure_dft_plan;
int32_t n60_measure_dft_plan_create(uint64_t size, n60_measure_dft_plan **plan_out);
void n60_measure_dft_plan_destroy(n60_measure_dft_plan *plan);
uint64_t n60_measure_dft_plan_size(const n60_measure_dft_plan *plan);
/* Every array holds `size` floats; the output may alias the input. inverse != 0 selects the inverse. */
int32_t n60_measure_dft_plan_execute(n60_measure_dft_plan *plan, int32_t inverse, const float *in_re,
                                     const float *in_im, float *out_re, float *out_im);

/* Full linear convolution of a (a_count) and b (b_count): out_count = a_count + b_count - 1, which must fit
 * out_capacity. Direct summation (double) when the shorter input has at most 32 samples, otherwise by FFT on the
 * smallest power of two that holds the result (up to N60_MEASURE_MAX_TRANSFORM, else ERR_SIZE). */
int32_t n60_measure_convolve(const float *a, uint64_t a_count, const float *b, uint64_t b_count, float *out,
                             uint64_t out_capacity, uint64_t *out_count);

/* ---- Analysis meters (ABI v12, E21 S15 part 2, G92) ----
 *
 * The program meters of the Levels and Analysis pages: what the shell's AnalysisMeters.swift used to compute. Swift
 * gathers the output pair, calls these and shows the result.
 *
 *  PEAK_CREST (3 values): [0] true peak since the last reset, dBTP; [1] true peak over the last 3 s (thirty 100 ms
 *    blocks), dBTP; [2] crest factor over 300 ms, sample peak minus RMS per channel, the larger of the two, dB. True peak is a 4x
 *    polyphase interpolator (a 48-tap Kaiser-windowed sinc, beta 5, unity DC gain per phase, in four 12-tap phases: the
 *    structure of ITU-R BS.1770-4 Annex 2 with independently designed coefficients); each sample reads the largest of
 *    |x| and the four phase outputs. A linear peak of 1e-9 or less reads as no reading.
 *  BALANCE (1 value): K-weighted (BS.1770-4 shelf and RLB high-pass, designed per rate by bilinear transform) mean
 *    square of each side over the last thirty 100 ms blocks, 10 log10(left / right), clamped to
 *    +/-N60_MEASURE_BALANCE_CLAMP_DB. No reading until ten blocks or while both sides are silent (mean square <= 1e-12).
 *  BAND_CORRELATION (3 values): L/R correlation below 200 Hz, 200 Hz to 2 kHz and above 2 kHz (4th-order
 *    Linkwitz-Riley splits: two cascaded RBJ Butterworth sections, Q 1/sqrt 2) over six 50 ms blocks, sum(lr) /
 *    sqrt(sum l^2 sum r^2) clamped to [-1, 1]. No reading while filling or for a silent band (denominator <= 1e-12).
 *  THIRD_OCTAVE (31 values): IEC 61260 base-10 third-octave bands n = -17 .. 13 (centre 1000 10^(n/10), 20 Hz to
 *    20 kHz), dBFS (a full-scale sine reads 0 dB in its band, floor N60_MEASURE_THIRD_OCTAVE_FLOOR_DB). The 14 bands
 *    from 1 kHz come from a Hann-windowed FFT of the full-rate signal (the smallest power of two from 256 with bins of
 *    50 Hz or less); the 17 below come from a 32,768-point FFT of the signal decimated by a power of two to at most
 *    50 kHz (8th-order Butterworth anti-alias low-pass at a quarter of the decimated rate, none when not decimated).
 *    Each band integrates one-sided bin power over its exact edges (fractional bins); left and right are averaged in
 *    power. No reading until both windows have filled.
 *
 * Every reading is double; NaN means "no reading". Threading and memory: worker thread only, never the audio
 * callback. create allocates everything (the RTA's rings and two spectrum plans, about 300 KB); process, read and
 * reset allocate nothing and never block. Rate: any rate up to 768 kHz (tested at the eight standard rates to
 * 384 kHz); block lengths are rounded to whole frames per rate; the K-weighting design rate is held at 8 kHz or more.
 * Channels: one stereo pair per meter. Reset clears every accumulator and filter state. Input: finite samples; a NaN or
 * infinite sample enters the balance, correlation and RTA filter state and leaves those readings NaN until reset (true
 * peak ignores it). The RTA keeps its windows in float and transforms in double. */
#define N60_MEASURE_METER_PEAK_CREST 1u
#define N60_MEASURE_METER_BALANCE 2u
#define N60_MEASURE_METER_BAND_CORRELATION 3u
#define N60_MEASURE_METER_THIRD_OCTAVE 4u
#define N60_MEASURE_BALANCE_CLAMP_DB 30.0
#define N60_MEASURE_THIRD_OCTAVE_BANDS 31u
#define N60_MEASURE_THIRD_OCTAVE_LOW_BANDS 17u
#define N60_MEASURE_THIRD_OCTAVE_LOW_SIZE 32768u
#define N60_MEASURE_THIRD_OCTAVE_FLOOR_DB (-120.0)

typedef struct n60_measure_meter n60_measure_meter;

/* Number of values a kind reads (3, 1, 3 or 31); 0 for an unknown kind. */
uint32_t n60_measure_meter_value_count(uint32_t kind);
/* ERR_ARGUMENT for an unknown kind, a null out pointer or a rate that is not finite, positive and at most 768 kHz;
 * ERR_ALLOC when the meter or a spectrum plan cannot be allocated (the RTA's vectors, like the rest of the core built
 * without exceptions, end the process when the heap is exhausted). */
int32_t n60_measure_meter_create(uint32_t kind, double sample_rate, n60_measure_meter **meter_out);
void n60_measure_meter_destroy(n60_measure_meter *meter);
void n60_measure_meter_reset(n60_measure_meter *meter);
/* `frames` samples of each side; left and right may be the same pointer (a mono view). */
int32_t n60_measure_meter_process(n60_measure_meter *meter, const float *left, const float *right, uint64_t frames);
/* Writes the kind's values (NaN for no reading); ERR_CAPACITY when `capacity` is short. The RTA runs its two transforms
 * here, so read once per display tick. */
int32_t n60_measure_meter_read(n60_measure_meter *meter, double *values, uint32_t capacity);

/* Third-octave layout at a rate: the low branch's decimation factor and the high branch's transform size. */
uint32_t n60_measure_third_octave_decimation(double sample_rate);
uint32_t n60_measure_third_octave_high_size(double sample_rate);
/* Exact centre of band `band` (0 .. 30, 20 Hz upwards): 1000 10^((band - 17) / 10); 0 for a band out of range. */
double n60_measure_third_octave_centre(uint32_t band);

/* ---- Analysis view helpers (ABI v12, E21 S15 part 2, G92 and G94) ----
 * Plain buffer kernels the analysis feeds use per block. No allocation, no state; any thread except the audio
 * callback is fine (they would be realtime-safe, but nothing calls them there). */
#define N60_MEASURE_VIEW_STEREO 0u /* left and right unchanged */
#define N60_MEASURE_VIEW_LEFT 1u   /* left on both sides */
#define N60_MEASURE_VIEW_RIGHT 2u  /* right on both sides */
#define N60_MEASURE_VIEW_MID 3u    /* (l + r) / 2 on both sides */
#define N60_MEASURE_VIEW_SIDE 4u   /* (l - r) / 2 on both sides */

/* Applies a view to `frames` samples. The outputs may alias the inputs. ERR_ARGUMENT for an unknown view. */
int32_t n60_measure_stereo_view(uint32_t view, const float *left, const float *right, uint64_t frames, float *out_left,
                                float *out_right);
/* Mix of chosen channels of an interleaved block (`stride` channels per frame): for each frame, the float sum of
 * channels[0 .. channel_count) in that order, skipping any index at or above `stride`, scaled by 1/sqrt(n) for the n
 * channels used, so uncorrelated channels keep their power and one channel passes unchanged. Zeros when none is used. */
void n60_measure_mix_channels(const float *interleaved, uint32_t stride, const uint32_t *channels, uint32_t channel_count,
                              uint64_t frames, float *out);
/* Largest |x| of `count` samples; 0 for none. */
float n60_measure_peak_abs(const float *x, uint64_t count);

/* ---- Spectrogram, bit activity and sample rings (ABI v15, E21 S15 part 3d, G94) ----
 *
 * LIVE SPECTROGRAM: what the shell's SpectrogramRing used to compute (E33 S9 design note 18, D2). A mono stream (the
 * caller's mean of two channels, see push_stereo) fills a ring of the newest fft_size samples, fft_size =
 * n60_measure_analyser_fft_size(rate). Every `hop` samples once fft_size have arrived, hop = max(round(window_seconds
 * rate / N60_MEASURE_LIVE_SPECTROGRAM_COLUMNS), 1), the newest fft_size samples in time order are Hann windowed (periodic:
 * 0.5 - 0.5 cos(2 pi n / N)), transformed (n60_measure_spectrum_plan_power) and scaled by 4 / (sum of window)^2, so a
 * full-scale sine reads 0 dBFS. Rows are log spaced from 20 Hz to max_hz = min(20 kHz, 0.45 rate): row r has centre
 * 20 ratio^r, ratio = (max_hz / 20)^(1 / (rows - 1)), and covers bins floor(centre / sqrt(ratio) / bin_hz) to
 * ceil(centre sqrt(ratio) / bin_hz), both held to [1, fft_size / 2 - 1] and high >= low. Each row reads the largest
 * bin power in its range in dB (floor N60_MEASURE_LIVE_SPECTROGRAM_FLOOR_DB for none), stored as the byte
 * round(255 clamp((dB - floor) / -floor, 0, 1)). The image is column-major, `rows` bytes per column, row 0 the
 * lowest frequency; column total % columns holds the newest once the ring has wrapped.
 *
 * BIT ACTIVITY (D3): each sample becomes q = round(x 2^23) clamped to [-2^23, 2^23 - 1]; per channel the meter keeps
 * the bits of the 24-bit two's-complement word seen as 1 and as 0, the sample count and the newest
 * N60_MEASURE_BIT_ACTIVITY_WINDOW words. A channel's depth is 24 minus the lowest bit ever set (at least 1). When bit 0
 * is ever set the meter looks for a coarser lattice: the non-zero |differences| of consecutive words in the window
 * (more than 256 of them from more than 512 words), sorted; the candidate step is the smallest neighbour gap above 6
 * LSB, kept when at least 8; it is refined by least squares on multiples up to 4, 16, 64, 256 and then all, and
 * accepted when every difference sits within 3 LSB of a multiple. A lattice reads as "scaled", about
 * round(24 - log2(step)) bits (at least 1).
 *
 * Threading and memory: worker thread only, never the audio callback. create allocates everything (a spectrum plan,
 * the window, ring and image; per channel a window of words and a sort buffer); push, readout, copy and reset
 * allocate nothing and never block. Deterministic. Rates: any finite positive rate up to 768 kHz (tested at the eight
 * standard rates to 384 kHz). Reset clears the ring, the image and every counter. */
#define N60_MEASURE_LIVE_SPECTROGRAM_ROWS 192u
#define N60_MEASURE_LIVE_SPECTROGRAM_COLUMNS 480u
#define N60_MEASURE_LIVE_SPECTROGRAM_FLOOR_DB (-100.0)
#define N60_MEASURE_LIVE_SPECTROGRAM_MIN_HZ 20.0
#define N60_MEASURE_BIT_ACTIVITY_WINDOW 8192u
#define N60_MEASURE_BIT_ACTIVITY_MAX_CHANNELS 64u
#define N60_MEASURE_BIT_VERDICT_SILENT 0
#define N60_MEASURE_BIT_VERDICT_EXACT 1
#define N60_MEASURE_BIT_VERDICT_SCALED 2

typedef struct n60_measure_live_spectrogram n60_measure_live_spectrogram;

typedef struct n60_measure_live_spectrogram_info {
    uint32_t struct_size; /* sizeof, set by the caller */
    uint32_t rows;
    uint32_t columns;
    uint32_t reserved;
    uint64_t fft_size;
    uint64_t hop; /* samples between columns */
    double min_hz;
    double max_hz;
    double bin_hz;
} n60_measure_live_spectrogram_info;

/* ERR_ARGUMENT for a null out pointer, a rate that is not finite, positive and at most 768 kHz or a window that is
 * not finite and positive; ERR_ALLOC when the object cannot be allocated; otherwise the spectrum plan's own status
 * when it cannot be created (v16; it was always ERR_ALLOC). */
int32_t n60_measure_live_spectrogram_create(double sample_rate, double window_seconds, n60_measure_live_spectrogram **out);
void n60_measure_live_spectrogram_destroy(n60_measure_live_spectrogram *spectrogram);
void n60_measure_live_spectrogram_reset(n60_measure_live_spectrogram *spectrogram);
int32_t n60_measure_live_spectrogram_get_info(const n60_measure_live_spectrogram *spectrogram, n60_measure_live_spectrogram_info *info);
/* `frames` samples of each side, each read with its own stride in floats (1 for a plain buffer; an interleaved frame
 * struct passes its float stride). The ring takes 0.5 (left + right) per frame, or 0 when that is not finite (v16);
 * left and right may be the same. */
int32_t n60_measure_live_spectrogram_push_stereo(n60_measure_live_spectrogram *spectrogram, const float *left, uint64_t left_stride,
                                            const float *right, uint64_t right_stride, uint64_t frames);
uint64_t n60_measure_live_spectrogram_total_columns(const n60_measure_live_spectrogram *spectrogram);
/* The image storage (rows x columns bytes); valid until destroy. It never moves. */
const uint8_t *n60_measure_live_spectrogram_image(const n60_measure_live_spectrogram *spectrogram);
/* Sample count at which column `index` (from 0) is complete: (ceil(fft_size / hop) + index) hop. */
uint64_t n60_measure_live_spectrogram_column_end_sample(uint64_t index, uint64_t fft_size, uint64_t hop);
/* Centre of row `row` of `rows` log-spaced rows from min_hz to max_hz. */
double n60_measure_live_spectrogram_row_centre_hz(double min_hz, double max_hz, uint32_t rows, uint32_t row);
/* The row whose band holds `hz` (nearest centre on the log axis), or -1 outside [min_hz, max_hz] or with rows < 2. */
int32_t n60_measure_live_spectrogram_row_for_hz(double min_hz, double max_hz, uint32_t rows, double hz);
/* The 256-entry RGB colour map (768 bytes): a perceptually uniform dark-to-bright ramp, linear between nine anchor
 * colours of the published viridis map, rounded to bytes. */
void n60_measure_live_spectrogram_colour_map(uint8_t *rgb_out);
/* RGBA pixels of an image ring, `columns` wide and `rows` high, oldest column left, lowest frequency at the bottom;
 * columns not yet written draw level 0. rgba_out holds rows x columns x 4 bytes. ERR_ARGUMENT for null pointers or an
 * empty size. */
int32_t n60_measure_live_spectrogram_rgba(const uint8_t *image, uint32_t rows, uint32_t columns, uint64_t total_columns,
                                     uint8_t *rgba_out);

typedef struct n60_measure_bit_activity n60_measure_bit_activity;

typedef struct n60_measure_bit_activity_channel {
    uint32_t struct_size;   /* sizeof, set by the caller */
    uint32_t toggled_mask;  /* bit i set when bit i has been both 0 and 1 since reset */
    int32_t depth_bits;     /* 0 until a non-zero word */
    int32_t verdict;        /* N60_MEASURE_BIT_VERDICT_* */
    int32_t verdict_bits;   /* exact depth, or the approximate depth of a scaled word; 0 when silent */
    int32_t has_scaled_step;
    double scaled_step_lsb; /* the lattice step in 24-bit LSBs when has_scaled_step */
    uint64_t samples;
} n60_measure_bit_activity_channel;

/* channels 1 .. N60_MEASURE_BIT_ACTIVITY_MAX_CHANNELS, else ERR_ARGUMENT. */
int32_t n60_measure_bit_activity_create(uint32_t channels, n60_measure_bit_activity **out);
void n60_measure_bit_activity_destroy(n60_measure_bit_activity *meter);
void n60_measure_bit_activity_reset(n60_measure_bit_activity *meter);
uint32_t n60_measure_bit_activity_channels(const n60_measure_bit_activity *meter);
/* `count` samples of one channel, read `stride` floats apart. ERR_ARGUMENT for a channel out of range. */
int32_t n60_measure_bit_activity_push(n60_measure_bit_activity *meter, uint32_t channel, const float *x, uint64_t stride,
                                      uint64_t count);
/* Not const: the lattice search sorts in the meter's own buffer. */
int32_t n60_measure_bit_activity_readout(n60_measure_bit_activity *meter, uint32_t channel,
                                         n60_measure_bit_activity_channel *out);
/* round(x 2^23) clamped to the 24-bit range; NaN reads 0 and an infinity the clamped full-scale word (v16). */
int32_t n60_measure_bit_fixed_point(float x);

/* Sample rings of the wide analysis feed. Plain copies, no allocation, no state; any thread but the audio callback. */
/* Appends `frames` samples to a ring of `capacity` at `write`; a block longer than the ring keeps its newest `capacity`
 * samples. Returns the new write index, (write + frames) % capacity (0 for an empty ring). */
uint64_t n60_measure_ring_append(float *ring, uint64_t capacity, uint64_t write, const float *source, uint64_t frames);
/* Copies `count` (at most capacity) samples from ring index `start` (wrapping) to the front of out. */
void n60_measure_ring_copy(const float *ring, uint64_t capacity, uint64_t start, uint64_t count, float *out);
/* Ring index of the oldest of the newest `count` samples before `write`. */
uint64_t n60_measure_ring_latest_start(uint64_t capacity, uint64_t write, uint64_t count);
/* Decimates the newest min(filled, history) samples of two rings to at most `limit` points: every
 * max(usable / min(usable, limit), 1)-th sample from the oldest. Returns the number of points written to out_a/out_b. */
uint64_t n60_measure_ring_decimate_pair(const float *ring_a, const float *ring_b, uint64_t capacity, uint64_t write,
                                        uint64_t filled, uint64_t history, uint64_t limit, float *out_a, float *out_b);
/* Channel `channel` of an interleaved block of `stride` channels into a plain buffer of `frames`. */
void n60_measure_deinterleave(const float *interleaved, uint32_t stride, uint32_t channel, uint64_t frames, float *out);

/* ---- Listening-test and capture statistics (ABI v15, E21 S15 part 3d, G98) ----
 * Small offline maths the shell's routing files used to hold. Any thread but the audio callback; no allocation. */

/* Exact one-sided binomial tail P(X >= correct) for `total` fair guesses (p = 1/2): sum over k >= correct of
 * C(total, k) 2^-total, built by the term recurrence t(k+1) = t(k) (total - k) / (k + 1) from 2^-total, clamped to
 * [0, 1]. NaN unless 1 <= total <= 128 and correct <= total. */
double n60_measure_binomial_tail_p(uint32_t correct, uint32_t total);
/* Peak-to-noise ratio of a circular impulse response, dB: the peak |x| of the first half against the RMS of the last
 * quarter of the first half (positive time; the tail long after any decay worth keeping). 0 when the half holds fewer
 * than 64 samples, the peak is not finite and positive or the tail is not finite; +infinity for a silent tail. */
double n60_measure_impulse_snr_db(const float *response, uint64_t count);
/* Log-spaced grid: low_hz, low_hz 2^(1/per_octave), ... while <= high_hz (1e-7 relative slack). Writes at most
 * `capacity` values and returns how many the grid holds (call with capacity 0 to size it). 0 for a bad range. */
uint64_t n60_measure_octave_grid(double low_hz, double high_hz, double per_octave, double *out, uint64_t capacity);
/* Mean power of the FIR `taps` over that grid, by direct DFT in double precision, 10 log10(mean |H(f)|^2). -infinity
 * when the grid is empty or the power is zero. */
double n60_measure_fir_band_level_db(const float *taps, uint64_t count, double sample_rate, double low_hz, double high_hz,
                                     double per_octave);
/* Mean linear power of dB values: (1 / n) sum 10^(db / 10). 0 for none. */
double n60_measure_power_mean_from_db(const double *db, uint64_t count);
/* 10 log10 of n60_measure_power_mean_from_db: the power-mean level in dB of a dB response (ABI v17, E21 S15 part 3g).
 * -inf when the mean is 0 (null, empty or all-silent input). */
double n60_measure_power_mean_db(const double *db, uint64_t count);

/* ---- Imported response grids (ABI v19, E21 S15 part 3i, G113) ----
 * The grid, interpolation, reduction and level maths of imported frequency responses and target curves (AutoEq, REW,
 * squig.link, FRD), used by the headphone fitting and target shaping. Any thread but the audio callback; no
 * allocation, no state, deterministic. */

/* Fixed log grid (kept beside n60_measure_octave_grid, which multiplies step by step with slack at the top, because
 * this one reproduces the importer's reference grid bit for bit): round(log2(high_hz / low_hz) per_octave) + 1 points, out[i] = low_hz 2^(i / per_octave), so the last
 * point lands on high_hz to rounding. Writes at most `capacity` values and returns how many the grid holds (call with
 * capacity 0 to size it). 0 for a range or per_octave that is not finite and positive, or high_hz < low_hz. */
uint64_t n60_measure_log_grid(double low_hz, double high_hz, double per_octave, double *out, uint64_t capacity);
/* Log-frequency linear interpolation of a response (ascending frequencies, count >= 1) at each of `at_count`
 * frequencies, clamped to the end values outside the response; a query at a repeated frequency reads its last copy; a
 * one-point response reads its value everywhere; otherwise a NaN frequency reads NaN. Unlike n60_measure_log_interp_db
 * (which refuses points outside the response) this clamps, as the importer always has. ERR_ARGUMENT for a null pointer or an empty response (nothing written). OK for at_count 0. */
int32_t n60_measure_log_interp_clamped(const double *frequencies, const double *db, uint64_t count, const double *at,
                                       uint64_t at_count, double *out);
/* Reduces a dense response (ascending frequencies) onto `grid` (from n60_measure_log_grid at per_octave): each grid
 * point within half a grid step of the response's span takes the mean of the response points within half a grid step
 * either side of it, or the clamped log interpolation when none lie there. out_frequencies and out_db hold grid_count
 * values. Returns the number of points written; 0 for a null pointer, an empty response or a bad per_octave. */
uint64_t n60_measure_reduce_to_grid(const double *frequencies, const double *db, uint64_t count, const double *grid,
                                    uint64_t grid_count, double per_octave, double *out_frequencies, double *out_db);
/* out[i] = db[i] minus the clamped log interpolation of the response at hz (out may alias db). ERR_ARGUMENT for a null
 * pointer or an empty response. */
int32_t n60_measure_normalise_at(const double *frequencies, const double *db, uint64_t count, double hz, double *out);
/* 10^(db / 20): a dB gain as a linear factor. */
double n60_measure_db_to_gain(double db);

/* ---- Routing and capture shaping, level matching (ABI v17, E21 S15 part 3g, G108) ----
 *
 * Small offline maths the shell's routing files (BRIRCapture, RoomCorrectionABX, BlindComparisonService's
 * ComparisonLevelMatch) used to compute in Swift. Control plane only: no allocation, no state, deterministic, never
 * called from an audio callback. */
/* In place: a half-Hann fade-in over min(pre_roll_frames / 2, count / 4) samples, gain 0.5 - 0.5 cos(pi (i + 0.5) / n),
 * and a fade-out over the last count / 4, gain 0.5 + 0.5 cos(pi (i + 0.5) / n). Nothing for NULL. */
void n60_measure_edge_fade(float *taps, uint64_t count, uint64_t pre_roll_frames);
/* The headphone-to-ear inverse (BRIR capture, design note 11): averages `spectrum_count` power spectra of
 * `fft_size / 2` bins each (bin k at k rate / fft_size; bin 0 unused), smooths to 1/6 octave on a 1/12-octave grid from
 * 20 Hz to min(20 kHz, 0.45 rate) (mean power over bins ceil(f 2^(-1/12) / bin) .. floor(f 2^(1/12) / bin)), inverts
 * about the mean level over 200 Hz to 2 kHz, clamps to [-max_cut_db, +max_boost_db] and fades to 0 dB by a raised
 * cosine over 20 to 40 Hz and from min(14 kHz, 0.4 rate) to the top. Writes the grid and gains (dB); *out_count gets the
 * point count. Returns 1, or 0 for a NULL pointer, fft_size below 4, capacity below the grid, an empty reference band
 * or a reference band point with no bins or no power (below -250 dB). */
#define N60_MEASURE_BAND_INVERSE_MAX_POINTS 128u
int32_t n60_measure_band_inverse_db(const double *const *spectra, uint32_t spectrum_count, uint64_t fft_size,
                                    double sample_rate, double max_boost_db, double max_cut_db, double *out_hz,
                                    double *out_gain_db, uint64_t capacity, uint64_t *out_count);
/* sqrt(sum x^2) in double; 0 for NULL. */
double n60_measure_l2_norm(const float *x, uint64_t count);
/* Level match of two sides from per-lane linear powers (decision 27, E12 S26): each side's level is 10 log10 of its
 * mean lane power, the louder side is trimmed down to the quieter one (gain at most 1), and the remaining difference
 * is the largest per-lane |(dB A + trim A) - (dB B + trim B)|. */
typedef struct n60_measure_level_match {
    uint32_t struct_size; /* sizeof(n60_measure_level_match) */
    uint32_t reserved;
    double level_a_db;
    double level_b_db;
    double gain_a;
    double gain_b;
    double remaining_difference_db;
} n60_measure_level_match;
/* Returns 1, or 0 for a NULL pointer, count 0, a short struct_size or a power that is not finite and positive. */
int32_t n60_measure_level_match_lanes(const double *powers_a, const double *powers_b, uint64_t count,
                                      n60_measure_level_match *out);
/* Linear trims that bring two levels (dB) to the lower: gain = 10^((min - level) / 20). Returns 1, or 0 for NULL
 * outputs or a level that is not finite. */
int32_t n60_measure_trim_pair(double level_a_db, double level_b_db, double *gain_a, double *gain_b);
/* The level difference left after the trims: |(level_a + 20 log10 gain_a) - (level_b + 20 log10 gain_b)|. NaN for a
 * gain that is not finite and positive. */
double n60_measure_trimmed_difference_db(double level_a_db, double gain_a, double level_b_db, double gain_b);
/* `delay` zeros, then each tap times `gain` (in double, rounded to float). Returns delay + count, the frames written,
 * or 0 for a NULL pointer, a gain that is not finite or capacity below delay + count. */
uint64_t n60_measure_gain_delay_taps(const float *taps, uint64_t count, double gain, uint64_t delay, float *out,
                                     uint64_t capacity);

/* ---- Programme loudness meter (ABI v14, E21 S15 part 3b, G96) ----
 *
 * The Meters page's BS.1770-4 / EBU R128 meter, moved from the shell's UI/LoudnessMeter.swift. Sources: ITU-R
 * BS.1770-4 (K-weighting, Table 3 channel weights, gating), EBU Tech 3341 (momentary 400 ms, short-term 3 s,
 * integrated with the -70 LUFS absolute and -10 LU relative gates) and EBU Tech 3342 (loudness range: short-term
 * windows gated at -70 LUFS and 20 LU under their power mean, 95th minus 10th percentile).
 *
 * Audio is K-weighted per channel (the two-stage filter designed per rate by bilinear transform, the design rate held
 * at 8 kHz or more), squared, weighted and summed over channels, and cut into 100 ms sub-blocks (rate x 0.1 rounded,
 * at least 1 frame); the momentary value is the mean of the last four, the short-term value of the last thirty. Each
 * momentary block and short-term window enters a history (a fixed ring of the most recent `history limit` entries;
 * 24 h by default) and a 0.01 dB histogram from -70 to +30 LUFS whose sums are rebuilt from the ring once per turnover
 * and at a lowered limit. A normal read refreshes integrated and range from the histograms at most every
 * N60_MEASURE_LOUDNESS_REFRESH_BLOCKS blocks (within one bin, 0.01 dB, of the exact value); an exact read applies the
 * gates to the histories themselves. Readings are LUFS (LU for the range); NaN means no reading. Part 3c (G103): the
 * harness checks EBU Tech 3341 cases 1 to 6 and Tech 3342 cases 1 to 4 at the eight standard rates.
 *
 * Threading and memory: worker thread only, never the audio callback. create allocates everything (nothrow): the
 * histograms (about 480 KB) and two rings of N60_MEASURE_LOUDNESS_MAX_HISTORY doubles (about 6.9 MB each, untouched
 * until written). process, append and set_history_limit never allocate; process works in runs up to the next 100 ms
 * sub-block edge. Each history's histogram is rebuilt from its ring once per ring turnover (linear in the history
 * limit, about 10 ms at the 24 h limit, once a day; the two rings are staggered by about half a ring), and
 * set_history_limit rebuilds both when it trims. The first exact read allocates a scratch ring (ERR_ALLOC if it
 * cannot). One meter belongs to one thread at a time. Rate: any finite rate up to 768 kHz (tested at the eight standard
 * rates). Channels: 0 to N60_MEASURE_LOUDNESS_MAX_CHANNELS, each with a weight >= 0 (0 skips the channel, as the LFE).
 * Reset clears everything; a discontinuity restarts the momentary and short-term windows and the filters but keeps the
 * integrated history. Input: finite samples; a NaN or infinite sample poisons the filter
 * state and the current windows until the next discontinuity or reset. */
#define N60_MEASURE_LOUDNESS_OFFSET_LU (-0.691)
#define N60_MEASURE_LOUDNESS_ABSOLUTE_GATE_LUFS (-70.0)
#define N60_MEASURE_LOUDNESS_INTEGRATED_GATE_LU (-10.0)
#define N60_MEASURE_LOUDNESS_RANGE_GATE_LU (-20.0)
#define N60_MEASURE_LOUDNESS_SURROUND_WEIGHT 1.41
#define N60_MEASURE_LOUDNESS_MAX_HISTORY 864000u /* 24 h of 100 ms blocks */
#define N60_MEASURE_LOUDNESS_MAX_CHANNELS 128u
#define N60_MEASURE_LOUDNESS_REFRESH_BLOCKS 10

typedef struct n60_measure_loudness_meter n60_measure_loudness_meter;

typedef struct n60_measure_loudness_readout {
    uint32_t structSize; /* sizeof(n60_measure_loudness_readout) */
    uint32_t gapped;     /* 1 when frames were lost while integrating (the value may read low) */
    double momentary;
    double shortTerm;
    double integrated;
    double range;
    double momentaryMax;
    double shortTermMax;
    double measuredSeconds; /* audio in the integrated history: (blocks + 3) x 0.1 s, 0 with no block */
} n60_measure_loudness_readout;

/* BS.1770-4 Table 3 weight of a channel: 0 for the LFE; 1 at 30 degrees elevation or more; otherwise
 * N60_MEASURE_LOUDNESS_SURROUND_WEIGHT (+1.5 dB) beyond 60 degrees azimuth from the centre line, else 1. */
double n60_measure_loudness_channel_weight(double azimuth_degrees, double elevation_degrees, int32_t is_lfe);
/* -0.691 + 10 log10(power), and its inverse. */
double n60_measure_loudness_from_power(double power);
double n60_measure_loudness_to_power(double lufs);
/* The K-weighting the meter runs at `sample_rate`: the shelf and the RLB high-pass as b0, b1, b2, a1, a2 (a0 = 1). */
int32_t n60_measure_kweighting_design(double sample_rate, double *shelf5, double *high_pass5);

/* ERR_ARGUMENT for a null out pointer, a rate that is not finite, positive and at most 768 kHz, too many channels or
 * a weight that is negative or not finite; ERR_ALLOC when the meter, its histograms or its rings cannot be allocated. */
int32_t n60_measure_loudness_create(double sample_rate, const double *weights, uint32_t channel_count,
                                    n60_measure_loudness_meter **meter_out);
void n60_measure_loudness_destroy(n60_measure_loudness_meter *meter);
uint32_t n60_measure_loudness_sub_block_frames(const n60_measure_loudness_meter *meter);
/* Entries kept per history, clamped to 1..N60_MEASURE_LOUDNESS_MAX_HISTORY (tests lower it to reach a trim quickly).
 * A lower limit drops the oldest entries at once and rebuilds the histograms; the next read refreshes. */
void n60_measure_loudness_set_history_limit(n60_measure_loudness_meter *meter, uint32_t limit);
uint32_t n60_measure_loudness_history_limit(const n60_measure_loudness_meter *meter);
/* `frames` samples of each channel, one plane per configured channel (channel_count must match). */
int32_t n60_measure_loudness_process_planar(n60_measure_loudness_meter *meter, const float *const *channels,
                                            uint32_t channel_count, uint64_t frames);
/* Interleaved frames: channel c of frame n at frames[n * frame_stride + c]; frame_stride >= the channel count (a
 * wider stride skips the trailing values, so a struct of floats can be read in place). */
int32_t n60_measure_loudness_process_interleaved(n60_measure_loudness_meter *meter, const float *frames,
                                                 uint32_t frame_stride, uint64_t frame_count);
/* The input stopped being contiguous; frames_lost != 0 marks the integrated value gapped. */
void n60_measure_loudness_mark_discontinuity(n60_measure_loudness_meter *meter, int32_t frames_lost);
void n60_measure_loudness_reset(n60_measure_loudness_meter *meter);
/* exact != 0 recomputes integrated and range from the histories themselves (tests); otherwise from the histograms at
 * most every N60_MEASURE_LOUDNESS_REFRESH_BLOCKS blocks. ERR_ARGUMENT for a null pointer or a short structSize;
 * ERR_ALLOC when the first exact read cannot allocate its scratch. */
int32_t n60_measure_loudness_read(n60_measure_loudness_meter *meter, int32_t exact, n60_measure_loudness_readout *readout);
/* Adds one momentary block power and one short-term window power without audio (tests reach the trim this way). */
int32_t n60_measure_loudness_append_synthetic(n60_measure_loudness_meter *meter, double block_power,
                                              double short_term_power);
/* The exact gates over plain arrays of mean-square powers: Tech 3341 integrated loudness of 400 ms block powers and
 * Tech 3342 loudness range of short-term powers; NaN when nothing passes the gates (range 0 with one window). The
 * range allocates a scratch copy of the kept values (nothrow; NaN if it cannot). */
double n60_measure_loudness_integrated(const double *block_powers, uint64_t count);
double n60_measure_loudness_range(const double *short_term_powers, uint64_t count);

/* ---- Spectrum display shaping (ABI v14, E21 S15 part 3b, G96) ----
 * The Meters page's spectrum options over the analyser's log-spaced bands, moved from UI/SpectrumDisplayProcessor.swift.
 * Main or worker thread, never the audio callback; no state, deterministic; only smoothing allocates (two band arrays). */
/* Averaging weight for one new frame: 1 - exp(-max(dt, 0) / tau) for a finite positive time constant, otherwise the
 * running mean 1 / frames_averaged (frames including the new one). */
double n60_measure_display_average_weight(double delta_seconds, double time_constant_seconds, uint64_t frames_averaged);
/* power[i] = 10^(levels_db[i] / 10) when restart != 0, else power[i] += (that - power[i]) x weight. */
int32_t n60_measure_display_average(const float *levels_db, double *power, uint32_t count, double weight,
                                    int32_t restart);
/* 10 log10(power) per band; floor_db for a power that is not finite and positive. */
int32_t n60_measure_display_decibels(const double *power, uint32_t count, float floor_db, float *out_db);
/* The tilt's dB offset at a frequency: db_per_octave x log2(f / 1 kHz) (float), 0 for f <= 0. */
float n60_measure_display_tilt_db(double frequency, double db_per_octave);
/* Smoothing then tilt. smoothing_octaves <= 0 (or one band) is off: otherwise each band reads the power average over a
 * window that wide in octaves about it, where bands inside count fully and a band at the edge fades linearly across one
 * mean band spacing (positions log2(max(f, 1))), each row normalised; the result is 10 log10 (floor_db when not
 * positive). A non-zero tilt then adds n60_measure_display_tilt_db. out_db may alias levels_db only with smoothing off. */
int32_t n60_measure_display_shape(const double *frequencies, const float *levels_db, uint32_t count,
                                  double smoothing_octaves, double tilt_db_per_octave, float floor_db, float *out_db);

/* ---- Ambient and conversation-unmasking maths (ABI v16, E21 S15 part 3f, G105) ----
 * Moved from the shell's AmbientCompensation.swift, AmbientUnmaskOverlay.swift, ConversationUnmasking.swift and
 * ConversationUnmaskingInputs.swift (E4 S30). Control plane only (main or worker thread, never the audio callback): no
 * allocation, no locks, no state, deterministic (fixed loop order). Rates: any finite positive rate (tested at the eight
 * standard rates to 384 kHz).
 *
 * Sources: ANSI S3.5-1997 (Speech Intelligibility Index) one-third-octave band importance (normalised to sum 1; no
 * licensed copy is held, so treat the weights as approximate) and the audibility ramp A = clamp((SNR + 15) / 30, 0, 1);
 * syllable-rate envelope modulation of speech (Houtgast and Steeneken, 1985); the RBJ audio-EQ cookbook peaking filter
 * (Bristow-Johnson) and its magnitude on the unit circle. */
#define N60_MEASURE_SII_BANDS 17u
#define N60_MEASURE_UNMASK_MAX_PLANNED_CUT_DB 6.0
#define N60_MEASURE_UNMASK_MIN_SECTION_GAIN_DB (-8.0)
#define N60_MEASURE_UNMASK_MAX_REALISED_CUT_DB 7.0
#define N60_MEASURE_UNMASK_HIGHEST_SECTION_FRACTION 0.45
#define N60_MEASURE_UNMASK_FIT_ITERATIONS 3u
/* The 17 one-third-octave centres, 200 Hz to 8 kHz, and their normalised importance. */
void n60_measure_sii_centres(double *out17);
void n60_measure_sii_importance(double *out17);
double n60_measure_sii_audibility(double snr_db);
/* sum_i importance_i A(speech_i - masker_i), masker_i = music_i - cuts_i, power-summed with noise_i when noise is not
 * NULL. Each array holds 17 values; 0 for a NULL speech, music or cuts. */
double n60_measure_sii(const double *speech_db, const double *music_db, const double *cuts_db, const double *noise_db);
/* Block-RMS envelope: block = max(trunc(rate / envelope_rate), 1) samples, one value per whole block. Returns the
 * number of blocks (count / block); writes min(that, capacity) values when out is not NULL. 0 for a rate or envelope
 * rate that is not positive. */
uint64_t n60_measure_speech_envelope(const float *samples, uint64_t count, double sample_rate, double envelope_rate_hz,
                                     double *out, uint64_t capacity);
/* Speech likelihood 0..1 of an envelope: x = e / mean(e) - 1; modulation power |DFT|^2 / n^2 at 0.5, 1.0, .. 32 Hz;
 * ratio = power at 2..8 Hz over the total; depth = rms(x); result clamp((ratio - 0.35) / 0.4) clamp((depth - 0.15) / 0.35).
 * 0 when envelope_rate < 64, fewer than 2 s of envelope, any value not finite, mean <= 1e-9 or total <= 1e-12. */
double n60_measure_speech_confidence(const double *envelope, uint64_t count, double envelope_rate_hz);

typedef struct n60_measure_unmask_config {
    uint32_t struct_size; /* sizeof, set by the caller */
    uint32_t reserved;
    double max_band_cut_db;        /* largest cut in one band (6) */
    double max_overall_cut_db;     /* largest overall programme change (3) */
    double untouched_below_hz;     /* bands below are never cut (150) */
    double step_db;                /* greedy step (0.5) */
    double min_speech_confidence;  /* below it nothing is cut (0.5) */
    double min_music_masker_share; /* music share of music plus noise power needed to cut a band (0.5) */
} n60_measure_unmask_config;

typedef struct n60_measure_unmask_plan_result {
    uint32_t struct_size; /* sizeof, set by the caller */
    uint32_t reserved;
    double cuts_db[17];
    double sii_before;
    double sii_after;
    double overall_change_db;
} n60_measure_unmask_plan_result;

/* Greedy plan: while some band at or above untouched_below_hz can take one more step (cut + step <= max + 1e-9), its
 * music share is at least min_music_masker_share (1 with no noise) and the overall change stays >= -max_overall, cut
 * the band with the largest SII gain above 1e-9 (lowest index on a tie). Overall change = 10 log10 of the power sum of
 * low_music and the cut bands over the uncut sum. ERR_ARGUMENT for a NULL pointer (noise may be NULL), a short
 * struct_size or any value that is not finite. */
int32_t n60_measure_unmask_plan(const n60_measure_unmask_config *config, const double *speech_db, const double *music_db,
                                double low_music_db, double speech_confidence, const double *noise_db,
                                n60_measure_unmask_plan_result *out);
/* The overall programme change in dB for these cuts (17 values) against no cut; 0 for a NULL pointer. */
double n60_measure_unmask_overall_db(const double *music_db, double low_music_db, const double *cuts_db);
/* Moves previous toward target: up by at most attack_db, down by at most release_db, per element. */
void n60_measure_unmask_rate_limit(const double *previous, const double *target, uint32_t count, double attack_db,
                                   double release_db, double *out);
/* Re-bins log-spaced analyser bands onto the 17 SII bands (+/- 1/6 octave about each centre), each band's power spread
 * uniformly in log frequency, so power is conserved; outside_db is the level of the rest (10 log10 max(p, 1e-20)).
 * ERR_ARGUMENT for no band, a NULL pointer, a level that is not finite or an edge pair that is not 0 < lower < upper;
 * ERR_SIZE when any SII band is covered by less than 98 % of its width. */
int32_t n60_measure_sii_aggregate(const double *lower_hz, const double *upper_hz, const double *level_db, uint64_t count,
                                  double *band_db_out17, double *outside_db);
/* Speech level per band: 10 log10 max(max(r - b, b 10^(-floor_below_db / 10)), 1e-20) with r and b the residual and
 * baseline band powers. */
void n60_measure_unmask_speech_levels(const double *residual_db, const double *baseline_db, double floor_below_db,
                                      double *out17);
/* RBJ peaking magnitude in dB at hz, Q one third octave (n60_measure_unmask_section_q), 0 for gain 0 or a centre at or
 * above Nyquist. */
double n60_measure_unmask_section_q(void);
double n60_measure_unmask_peaking_db(double centre_hz, double gain_db, double hz, double sample_rate);
/* Sum of the 17 sections (gains in dB, centres at the SII centres) at hz. */
double n60_measure_unmask_response_db(const double *gains_db17, double hz, double sample_rate);
/* Smallest response over 512 log-spaced points from 20 Hz to 0.45 fs (never above 0). */
double n60_measure_unmask_minimum_response_db(const double *gains_db17, double sample_rate);
/* Section gains realising 17 planned cuts (positive dB, each 0..6): a section above 0.45 fs stays 0 dB; others start
 * at clamp(-cut, -8, 0) and take three Gauss-Newton steps of a ridge (1e-3) weighted least-squares fit of the summed
 * response to the targets at the centres (weight 1) and geometric midpoints (weight 0.35, mean of the two cuts),
 * clamped to -8..0; then the whole set scales down (up to 12 times, by 0.98 x limit / worst) until no frequency is cut
 * by more than 7 dB. ERR_ARGUMENT for an invalid plan or rate. */
int32_t n60_measure_unmask_section_gains(const double *planned_cuts_db17, double sample_rate, double *gains_db_out17);
/* count frequencies log-spaced from low to high inclusive (low alone for count 1): low (high / low)^(i / (count - 1)). */
void n60_measure_log_spaced(double low_hz, double high_hz, uint32_t count, double *out);
/* Power share of the bands with centre in [low, high] over those in [denominator_low, denominator_high]; bands with a
 * centre or level that is not finite are skipped; clamped to 0..1; 0 when the denominator power is at or below 1e-30. */
double n60_measure_band_energy_fraction(const double *centre_hz, const double *level_db, uint64_t count, double low_hz,
                                        double high_hz, double denominator_low_hz, double denominator_high_hz);
/* One-pole step toward target over elapsed seconds: alpha = 1 - exp(-elapsed / max(tau, 0.001)), tau = rise when
 * |target| > |current| + 1e-6, else fall; current unchanged for elapsed <= 0. */
double n60_measure_ambient_smooth(double current, double target, double elapsed_seconds, double rise_seconds,
                                  double fall_seconds);

/* ---- Room, subwoofer and measurement-lab maths (ABI v16, E21 S15 part 3f, G106) ----
 * Moved from RoomTreatmentAdvisor.swift, RoomGeometryPlacement.swift, CoherentSubwooferAlignment.swift and its two
 * post-apply verifiers, SpeakerMeasurementLabProtectedExcitation.swift and SpeakerMeasurementLabCoherentTiming.swift.
 * Control plane only, deterministic (fixed order). Only band_decay_t20 and interseat_rms_db allocate
 * (std::vector scratch); local_contrast_db and median use caller memory; nothing locks. Sources: Schroeder backward integration and a T20
 * least-squares decay fit (ISO 3382-2); the RBJ cookbook band-pass; rectangular-room modes f = c/2 sqrt((nx/W)^2 +
 * (ny/L)^2 + (nz/H)^2) with cos(n pi x / W) pressure shapes (Kuttruff, "Room Acoustics"); two-source summation
 * |1 + r e^(j phi)|^2 = 1 + r^2 + 2 r cos phi; circular statistics (Fisher, "Statistical Analysis of Circular Data"). */
/* T20-derived RT60 in one band: the RBJ band-pass (constant 0 dB peak gain) at centre_hz with Q, Schroeder integration
 * back to direct_index, a least-squares line through the -5..-25 dB points (at least 24 points over at least 25 ms),
 * rt60 = -60 / slope. ERR_ARGUMENT for invalid input or fewer than 60 ms after the direct sound; ERR_SIZE when the fit
 * is rejected (slope >= -1 dB/s, r2 < min_r2, rt60 outside 0.05..5 s, too few points). */
int32_t n60_measure_band_decay_t20(const float *impulse, uint64_t count, double sample_rate, uint64_t direct_index,
                                   double centre_hz, double q, double min_r2, double *rt60_seconds, double *r2);
/* Strongest |x| 2 ms to 20 ms after direct_index against the direct peak within +/- 1 ms: delay_ms and level_db =
 * 20 log10(reflection / direct). ERR_ARGUMENT for invalid input; ERR_SIZE when either peak is at or below 1e-12 or the
 * window is empty. */
int32_t n60_measure_early_reflection(const float *impulse, uint64_t count, double sample_rate, uint64_t direct_index,
                                     double *delay_ms, double *level_db);
/* Log-frequency linear interpolation of a response (ascending frequencies) at hz; ERR_ARGUMENT outside the grid, for
 * fewer than 2 points or a span that is not positive. */
int32_t n60_measure_log_interp_db(const double *frequencies, const double *db, uint64_t count, double hz, double *out);
/* Median (mean of the middle two for an even count), sorting `values` in place; 0 for none. */
double n60_measure_median(double *values, uint64_t count);
/* centre_db minus the median of the finite values whose frequency lies in [hz / sqrt 2, hz sqrt 2] (half an octave
 * each side). scratch holds count doubles. ERR_SIZE with fewer than min_neighbours such values. */
int32_t n60_measure_local_contrast_db(const double *frequencies, const double *values, uint64_t count, double hz,
                                      double centre_db, uint32_t min_neighbours, double *scratch, double *out);

typedef struct n60_measure_room_mode {
    int32_t nx;
    int32_t ny;
    int32_t nz;
    int32_t nonzero; /* 1 axial, 2 tangential, 3 oblique */
    double hz;
} n60_measure_room_mode;
/* Modes with every order 0..max_order (not all 0) at or below max_hz, in loop order (nx, then ny, then nz); returns
 * how many there are and writes the first min(that, capacity). 0 for dimensions or speed that are not positive. */
uint32_t n60_measure_room_modes(double width, double length, double height, double speed_of_sound, double max_hz,
                                uint32_t max_order, n60_measure_room_mode *out, uint32_t capacity);
/* cos(nx pi x / W) cos(ny pi y / L) cos(nz pi z / H); point and dims are (x, y, z) and (W, L, H). */
double n60_measure_room_mode_shape(const n60_measure_room_mode *mode, const double *point3, const double *dims3);
/* |shape at listener| x (|shape at left| + |shape at right|) / 2. */
double n60_measure_room_modal_coupling(const n60_measure_room_mode *mode, const double *listener3, const double *left3,
                                       const double *right3, const double *dims3);
/* max(0, 1 - |ln(predicted / measured)| / ln(1 + tolerance)); 0 for a value that is not positive. */
double n60_measure_frequency_proximity(double predicted_hz, double measured_hz, double tolerance_fraction);
/* Seat spread: per point, the seat means (mean of each seat's captures) and their population variance; result
 * sqrt(mean variance over the points). magnitudes is captures x stride row-major, point_indices picks the points,
 * seat_of_capture maps each capture to 0..seats-1. NaN when a seat has no capture or nothing is finite. The caller owns
 * the bounds: every point index must be below stride and every seat below seats. */
double n60_measure_interseat_rms_db(const double *magnitudes, uint32_t captures, uint32_t stride,
                                    const uint32_t *seat_of_capture, uint32_t seats, const uint32_t *point_indices,
                                    uint32_t points);
/* Mean |lower + ratio (upper - lower)| over the indices, ratio = (angle - lower_angle) / (upper_angle - lower_angle)
 * (0 for an empty gap). NaN for no index. The caller owns the bounds: every index must be inside both arrays. */
double n60_measure_angle_interp_mean_abs_db(const double *lower_db, const double *upper_db, const uint32_t *indices,
                                            uint32_t count, double lower_angle, double upper_angle, double angle);

/* Subwoofer crossover coherence. A point's coherence energy is |1 + r e^(j phi)|^2 / (1 + r)^2 (at least 1e-12) with
 * r = 10^(relative_db / 20); its weight max(0.05, 1 - |log2(f / crossover)| / max(0.125, half_band_octaves)). */
double n60_measure_sub_coherence_energy(double relative_db, double phase_radians);
double n60_measure_sub_crossover_weight(double hz, double crossover_hz, double half_band_octaves);
/* 10 log10(max(1e-12, energy / weight)); -inf for weight <= 0. */
double n60_measure_energy_ratio_db(double energy, double weight);
/* Indices of the frequencies in [crossover / 2^(octaves / 2), crossover 2^(octaves / 2)]; returns how many (out holds
 * count values, may be NULL to count only). */
uint32_t n60_measure_sub_band_indices(const double *frequencies, uint32_t count, double crossover_hz, double octaves,
                                      uint32_t *out);
/* Weighted coherence over points after a signed delay (phase - 2 pi f delay) and optional polarity flip (+pi), in dB
 * (n60_measure_energy_ratio_db); -inf with no point. */
double n60_measure_sub_coherence_score_db(const double *frequencies, const double *relative_db, const double *phase,
                                          uint64_t count, double crossover_hz, double delay_seconds, int32_t toggle_polarity,
                                          double half_band_octaves);

typedef struct n60_measure_sub_pair_verification {
    uint32_t struct_size; /* sizeof, set by the caller */
    uint32_t point_count;
    double phase_tracking_rms_radians; /* +inf when any error is not finite or no point */
    double magnitude_tracking_rms_db;
    double before_energy; /* weighted sums, for an overall figure across pairs */
    double after_energy;
    double weight;
    double before_db;
    double after_db;
} n60_measure_sub_pair_verification;
/* One main/sub pair before and after an applied delay (delay_ms, signed) and polarity toggle: over the band indices
 * (octaves wide about crossover), the RMS of wrap(wrap(after - before phase) - wrap(-2 pi f delay + pi toggle)), the
 * RMS of the magnitude change, and the weighted coherence energy before and after. ERR_ARGUMENT for NULL pointers or
 * a short struct_size. */
int32_t n60_measure_sub_pair_verify(const double *frequencies, const double *before_db, const double *before_phase,
                                    const double *after_db, const double *after_phase, uint32_t count,
                                    double crossover_hz, double octaves, double delay_ms, int32_t toggle_polarity,
                                    n60_measure_sub_pair_verification *out);

/* Circular helpers for measured phase (radians). wrap = atan2(sin x, cos x). */
double n60_measure_phase_wrap(double radians);
/* out[i] = wrap(a[i] - b[i]). */
void n60_measure_phase_difference(const double *a, const double *b, uint64_t count, double *out);
/* atan2 of the mean unit vector; NaN for none. */
double n60_measure_circular_mean(const double *radians, uint64_t count);
/* Length of the mean unit vector over all values; 0 for none or any value that is not finite. */
double n60_measure_circular_consistency(const double *radians, uint64_t count);
/* Per column, the length of the mean unit vector of the rows; their mean. rows x columns row-major. NaN for an empty
 * matrix or any value that is not finite. */
double n60_measure_mean_circular_consistency(const double *radians, uint32_t rows, uint32_t columns);
/* RMS of every value's distance from its column mean; +inf for an empty matrix or any value that is not finite. Squares
 * are summed column by column, so a row-by-row caller may differ in the last bit. */
double n60_measure_rms_deviation_from_mean(const double *values, uint32_t rows, uint32_t columns);
/* Arithmetic mean; NaN for none. */
double n60_measure_mean(const double *values, uint64_t count);
/* One capture's reference-corrected response added into running means, each term divided by `divisor` (the capture
 * count, so the sums end as means): phase
 * (acoustic - 2 pi f t_acoustic) - (reference - 2 pi f t_reference) as a unit vector into real and imag, and, when
 * magnitude_sum is not NULL, acoustic_db - reference_db (reference_db may then not be NULL). */
void n60_measure_reference_corrected_accumulate(const double *frequencies, const double *acoustic_phase,
                                                const double *reference_phase, const double *acoustic_db,
                                                const double *reference_db, uint64_t count, double acoustic_arrival_s,
                                                double reference_arrival_s, double divisor, double *magnitude_sum,
                                                double *real, double *imag);
/* One capture's reference-relative complex response, divided by `divisor` (the capture count), added into real and
 * imag: 10^((a - r) / 20) e^(j wrap(pa - pr)) / divisor. */
void n60_measure_reference_aligned_accumulate(const double *acoustic_db, const double *reference_db,
                                              const double *acoustic_phase, const double *reference_phase, uint64_t count,
                                              double divisor, double *real, double *imag);
/* out[i] = atan2(imag[i], real[i]). */
void n60_measure_complex_angle(const double *real, const double *imag, uint64_t count, double *out);
/* Mean over points of max(0, 20 log10((|a| + |b|) / |a + b|)) (each term at least 1e-12) after rotating `a` (delay_on
 * 1) or `b` (delay_on 2) by +2 pi f delay_seconds and, when invert_b, negating b; NaN for no point. */
double n60_measure_pair_coherence_deficit_db(const double *a_real, const double *a_imag, const double *b_real,
                                             const double *b_imag, const double *frequencies, uint64_t count,
                                             double delay_seconds, int32_t delay_on, int32_t invert_b);

/* ---- Protected-driver PEQ cuts, music at the seat, headphone target shaping (ABI v18, E21 S15 part 3h, G111, G112) ----
 *
 * Offline statistics the shell's lab and headphone files used to compute in Swift (SpeakerMeasurementLabProtectedExcitation,
 * MusicAtSeat, HeadphoneResponseFitting, HeadphonePageSupport, HeadphoneDeviceProfileConfiguration and
 * BlindComparisonService). Control plane only: deterministic, never called from an audio callback. The protected PEQ cut
 * search allocates its working arrays (off-thread design maths). */

/* The fixed rules of the protected-driver cut search: the passband is usable only above this ratio and point count, the
 * repeat-stable points must be this fraction of it, neighbours lie this many octaves from the centre and number at least
 * this many, the cut is this fraction of the bump, and accepted cuts sit at least this many octaves apart. */
#define N60_MEASURE_PEQ_CUTS_MIN_RATIO 1.7
#define N60_MEASURE_PEQ_CUTS_MIN_POINTS 24u
#define N60_MEASURE_PEQ_CUTS_MIN_STABLE_FRACTION 0.90
#define N60_MEASURE_PEQ_CUTS_NEIGHBOUR_MIN_OCT 0.22
#define N60_MEASURE_PEQ_CUTS_NEIGHBOUR_MAX_OCT 0.80
#define N60_MEASURE_PEQ_CUTS_MIN_NEIGHBOURS 12u
#define N60_MEASURE_PEQ_CUTS_CUT_FRACTION 0.55
#define N60_MEASURE_PEQ_CUTS_MIN_SEPARATION_OCT 0.55

typedef struct n60_measure_peq_cut_rules {
    double max_repeat_spread_db;  /* a point is repeat-stable when max - min over the captures is at most this */
    double min_peak_deviation_db; /* a bump below this over its surround is not a candidate */
    double max_cut_db;            /* the deepest cut (positive dB) */
    uint32_t max_bands;           /* at most this many cuts */
    uint32_t reserved;
} n60_measure_peq_cut_rules;

typedef struct n60_measure_peq_cut {
    double frequency_hz;
    double gain_db;      /* -min(max_cut_db, deviation_db * N60_MEASURE_PEQ_CUTS_CUT_FRACTION) */
    double deviation_db; /* the bump over the mean of its surround */
} n60_measure_peq_cut;

/* Cut-only peak hypotheses from repeated near-field captures ([capture][count] dB on one ascending grid) inside
 * [low_hz, high_hz]. A point is repeat-stable when its spread over the captures is at most max_repeat_spread_db; a
 * stable point with stable neighbours on both sides, at least N60_MEASURE_PEQ_CUTS_MIN_NEIGHBOURS stable points between
 * NEIGHBOUR_MIN_OCT and NEIGHBOUR_MAX_OCT away, a capture mean at least both side neighbours' and at least
 * min_peak_deviation_db over the mean of those neighbours is a candidate. Candidates sort by deviation (largest first,
 * then lower frequency) and are taken while they sit MIN_SEPARATION_OCT from every taken cut, up to max_bands and
 * `capacity`. N60_MEASURE_ERR_NO_PASSBAND when the bounds are not finite, high_hz is not above MIN_RATIO low_hz or
 * fewer than MIN_POINTS grid points lie inside; N60_MEASURE_ERR_UNSTABLE when fewer than MIN_POINTS (or under
 * MIN_STABLE_FRACTION) of those are repeat-stable; N60_MEASURE_ERR_ARGUMENT for a null pointer, no capture, a grid
 * that is not finite, positive and strictly ascending, or a non-finite magnitude (checked after the bounds). */
int32_t n60_measure_protected_peq_cuts(const double *grid_hz, uint32_t count, const double *magnitude_db, uint32_t captures,
                                       double low_hz, double high_hz, const n60_measure_peq_cut_rules *rules,
                                       n60_measure_peq_cut *cuts, uint32_t capacity, uint32_t *cut_count);

/* Music level at a seat per speech-intelligibility band (the 17 n60_measure_sii_centres bands): programme + (seat -
 * reference) + (reference_gain_db - seat_gain_db), the gain term 0 unless both stamps are finite. The confidence of a
 * band is min(seat, reference); mean_confidence is its band-importance-weighted mean (n60_measure_sii_importance) and
 * minimum_confidence the smallest (at most 1). N60_MEASURE_ERR_ARGUMENT for a null pointer or a non-finite programme,
 * seat or reference level. */
int32_t n60_measure_music_at_seat(const double *programme_db17, const double *seat_db17, const double *reference_db17,
                                  const double *seat_confidence17, const double *reference_confidence17,
                                  double seat_gain_db, double reference_gain_db, double *levels_out17,
                                  double *mean_confidence, double *minimum_confidence);

/* The headphone target shaping (E13 S9): a bass shelf of shelf_db / (1 + (f / SHELF_HZ)^2) plus a treble tilt rising
 * linearly in log frequency from 0 at TILT_PIVOT_HZ to tilt_db at TILT_END_HZ and held beyond (f floored at 1 Hz). */
#define N60_MEASURE_SHAPING_SHELF_HZ 105.0
#define N60_MEASURE_SHAPING_TILT_PIVOT_HZ 1000.0
#define N60_MEASURE_SHAPING_TILT_END_HZ 10000.0
void n60_measure_target_shaping_db(double shelf_db, double tilt_db, const double *frequencies, uint64_t count, double *out);

/* 20 log10(gain): -inf for 0, NaN for a negative or NaN gain. */
double n60_measure_gain_to_db(double gain);
/* The mean of a[i] and b[i] (b may be NULL: a alone) over the points whose frequency lies in [low_hz, high_hz]; 0 when
 * none does. */
double n60_measure_band_mean_db(const double *frequencies, const double *a, const double *b, uint64_t count, double low_hz,
                                double high_hz);
/* out[i] = a[i] + b[i] + (add_db - subtract_db) (b may be NULL: 0). Returns 1 when every output is finite, else 0. */
int32_t n60_measure_sum_db(const double *a, const double *b, double add_db, double subtract_db, uint64_t count, double *out);

/* ---- Room correction post-apply verifier (ABI v20, E21 S15 part 3j, G115) ----
 * The banded response, joint-path prediction and acceptance statistics that RoomCorrectionPostApply and
 * RoomCorrectionPostApplyMulti held in Swift (E24 design notes 8 and 9). Each band is the power average of
 * N60_MEASURE_POSTAPPLY_SUBS direct-DFT points spread evenly in log frequency over the band
 * (f_j = c / h * (h^2)^((j + 0.5) / SUBS), h = 2^(1 / (2 bands_per_octave))). The DFT runs a unit phasor by complex
 * multiplication from exp(-i w t0), w = 2 pi f / rate, in double precision. Group delay of one impulse is
 * Re{DFT[t h] / DFT[h]} about the origin (no unwrapping); of a summed prediction it is -arg(conj(H(f-)) H(f+)) /
 * (2 pi (f+ - f-)) with f+- = f (1 +- N60_MEASURE_POSTAPPLY_EPS). Off-thread, no allocation, deterministic. */
#define N60_MEASURE_POSTAPPLY_SUBS 4
#define N60_MEASURE_POSTAPPLY_EPS 0.002
/* 1/bands_per_octave-octave centres on the 1 kHz base from low_hz up to min(high_hz, 0.4 sample_rate):
 * 1000 2^(k / bands_per_octave) for k from ceil(log2(low_hz / 1000) bands_per_octave). Writes at most `capacity` and
 * returns how many there are (call with capacity 0 to size it; at most 65536); 0 for a non-finite or non-positive
 * input or bands_per_octave 0. */
uint64_t n60_measure_postapply_centres(double low_hz, double high_hz, uint32_t bands_per_octave, double sample_rate,
                                       double *out, uint64_t capacity);
/* The banded magnitude (dB, power floor 1e-30) and group delay (seconds) of `impulse` about origin_frame (sub-sample
 * direct arrival). The window starts pre_frames before floor(origin_frame) (at least 0) and ends at
 * trunc(origin_frame) + trunc(analysis_seconds sample_rate) (at most count). ERR_ARGUMENT for a null pointer, a
 * non-positive or non-finite rate or bands_per_octave 0; ERR_UNUSABLE_EXCITATION when the window holds 16 frames or
 * fewer, the impulse has a non-finite sample, or the origin or window length is beyond 2^52 frames (nothing
 * written). */
int32_t n60_measure_postapply_banded(const float *impulse, uint64_t count, double origin_frame, int64_t pre_frames,
                                     double analysis_seconds, double sample_rate, uint32_t bands_per_octave,
                                     const double *centres, uint64_t centre_count, double *magnitude_db,
                                     double *group_delay_seconds);
/* Single-path prediction: out_db[i] = room_db[i] + filter_db[i]; out_gd[i] = room_gd[i] - wrap(phase[2n + i] -
 * phase[n + i]) / (2 pi (centres[i] (1 + EPS) - centres[i] (1 - EPS))), where `filter_phase` holds the filter's phase
 * at the n centres, then at centres (1 - EPS), then at centres (1 + EPS) (3n values) and wrap is atan2(sin, cos).
 * ERR_ARGUMENT for a null pointer. */
int32_t n60_measure_postapply_combine(const double *room_db, const double *room_gd, const double *filter_db,
                                      const double *filter_phase, const double *centres, uint64_t n, double *out_db,
                                      double *out_gd);
/* The evaluation frequencies of a summed prediction: per centre, per sub-point f_j, the triple f_j, f_j (1 - EPS),
 * f_j (1 + EPS). `out` holds 3 SUBS centre_count values. ERR_ARGUMENT for a null pointer or bands_per_octave 0. */
int32_t n60_measure_postapply_frequencies(const double *centres, uint64_t centre_count, uint32_t bands_per_octave,
                                          double *out);
/* Adds one path's complex response at `frequencies` into total_re / total_im: the DFT of impulse over
 * [max(0, floor(arrival_frames) - 64), trunc(arrival_frames) + trunc(analysis_seconds rate)) with time measured from
 * origin_frame, times gain 10^(gain_db / 20) (negated when polarity_inverted), the extra delay exp(-i w delay_seconds
 * rate) and, when stage_db and stage_phase are both given, the stage's 10^(stage_db / 20) exp(i stage_phase).
 * ERR_ARGUMENT for a null required pointer or a non-positive or non-finite rate; ERR_UNUSABLE_EXCITATION for a window of
 * 16 frames or fewer, a non-finite sample, or an arrival, origin or window length beyond 2^52 frames (totals
 * untouched). */
int32_t n60_measure_postapply_add_path(const float *impulse, uint64_t count, double arrival_frames, double origin_frame,
                                       double analysis_seconds, double sample_rate, const double *frequencies,
                                       uint64_t frequency_count, const double *stage_db, const double *stage_phase,
                                       double gain_db, int32_t polarity_inverted, double delay_seconds,
                                       double *total_re, double *total_im);
/* Reduces summed totals (laid out as n60_measure_postapply_frequencies) to the banded magnitude (power average of the
 * SUBS points, dB, floor 1e-30) and group delay (mean of the SUBS phase-difference delays) per centre. ERR_ARGUMENT for
 * a null pointer. */
int32_t n60_measure_postapply_reduce(const double *total_re, const double *total_im, const double *frequencies,
                                     uint64_t centre_count, double *magnitude_db, double *group_delay_seconds);
/* Largest |gd[i] - median| with the median taken as the upper middle of the sorted values (index count / 2); 0 for
 * count 0 or a null pointer; NaN when any value is non-finite. Allocation-free (an O(n^2) rank selection; the
 * verifier passes about 60 bands). */
double n60_measure_excess_group_delay(const double *gd, uint64_t count);
/* Top of the post-apply band range: min(high_hz, 0.4 sample_rate). The centres and the design-grid selection of the
 * prediction check both use it. A NaN high_hz gives NaN (the old Swift min(high, 0.4 rate) did too; no band lies below
 * NaN, so the range is empty), decided in E21 S15 part 3k (G121). */
double n60_measure_postapply_top_hz(double high_hz, double sample_rate);
/* Shape error of measured against predicted: offset = mean(measured - predicted), worst = max |measured - predicted -
 * offset|. ERR_ARGUMENT for a null pointer, count 0 or any non-finite value (from ABI v21, G121: a NaN band fails the
 * check rather than passing it). */
int32_t n60_measure_postapply_shape_error(const double *predicted_db, const double *measured_db, uint64_t count,
                                          double *offset_db, double *worst_db);
/* Frames before the arrival that n60_measure_postapply_add_path keeps in its window (ABI v21). */
#define N60_MEASURE_POSTAPPLY_PRE_FRAMES 64
/* 1 when n60_measure_postapply_add_path (pre_frames N60_MEASURE_POSTAPPLY_PRE_FRAMES) or n60_measure_postapply_banded would accept the window of
 * this impulse: every sample finite, origin and seconds * rate bounded, |pre_frames| below 2^52, more than 16 frames
 * in [floor(origin) - pre, trunc(origin) + trunc(seconds rate)) clipped to the impulse; 0 otherwise (ABI v21, G121).
 * The verifier checks it before computing a path's stage response. */
int32_t n60_measure_postapply_window_ok(const float *impulse, uint64_t count, double origin_frame, int64_t pre_frames,
                                        double analysis_seconds, double sample_rate);
/* sqrt(sum (a[i] - b[i])^2 / max(count, 1)); 0 for a null pointer. */
double n60_measure_rms_difference(const double *a, const double *b, uint64_t count);
/* Index of the first largest |x[i]| over [0, count); 0 for a null pointer or count 0. */
uint64_t n60_measure_abs_argmax(const float *x, uint64_t count);

/* ---- E21 S15 part 3k (G116, G120; ABI v21): Speaker Lab, System Setup, measurement and listening-test statistics.
 * Literal ports of the Swift they replace, same summation order (core/src/measure/lab_stats.cpp). Offline only: no
 * function here is called from an audio callback. n60_measure_setup_bands, n60_measure_band_power_smooth and
 * n60_measure_onset_blend allocate scratch vectors; the rest do not allocate. ---- */

/* 10^(db / 10): a dB level as linear power. */
double n60_measure_db_to_power(double db);
/* 10 log10(power): -inf for 0, NaN for a negative or NaN power. */
double n60_measure_power_to_db(double power);
/* 0.5 - 0.5 cos(pi x): the raised-cosine (Hann) rise, 0 at x = 0 and 1 at x = 1. */
double n60_measure_raised_cosine(double x);
/* RBJ cookbook Q of a band `octaves` wide: sqrt(2^N) / (2^N - 1). NaN for a bandwidth that is not finite and
 * positive (the caller keeps its own default). */
double n60_measure_bandwidth_to_q(double octaves);

/* sqrt(sum x^2 / n); NaN for none. A non-finite value propagates. */
double n60_measure_rms(const double *values, uint64_t count);
/* Per column c of a rows x columns row-major matrix: the mean of the rows, summed in row order. With finite_only the
 * non-finite values are skipped and a column with none reads NaN. ERR_ARGUMENT for a null pointer or rows 0. */
int32_t n60_measure_column_mean(const double *values, uint32_t rows, uint32_t columns, int32_t finite_only, double *out);
/* Repeatability of rows x columns values (rows are repeats): sqrt of the mean squared distance of every value from
 * its column mean. NaN for an empty matrix. */
double n60_measure_repeat_rms(const double *values, uint32_t rows, uint32_t columns);
/* Per column: 10 log10(max(sum over rows of 10^(db / 10), floor_power)): uncorrelated sources adding in power. Rows 0
 * gives the floor in every column (an empty power sum), unlike n60_measure_column_mean, which has no empty mean. */
int32_t n60_measure_column_power_sum_db(const double *db, uint32_t rows, uint32_t columns, double floor_power,
                                        double *out);

/* PCM level accumulator: sum of squares, |peak| and sample count in double. */
typedef struct n60_measure_signal_level {
    double sum_squares;
    double peak;
    uint64_t samples;
    int32_t non_finite; /* 1 once a pushed sample was not finite */
    int32_t reserved;
} n60_measure_signal_level;
void n60_measure_signal_level_reset(n60_measure_signal_level *level);
/* Adds `count` samples in order; ERR_ARGUMENT (and non_finite = 1) at the first sample that is not finite, the
 * samples before it counted. */
int32_t n60_measure_signal_level_push(n60_measure_signal_level *level, const float *x, uint64_t count);
/* sqrt(sum_squares / max(samples, 1)). */
double n60_measure_signal_level_rms(const n60_measure_signal_level *level);
/* Streaming block RMS: squares of x are added to *partial_sum; each time *partial_count reaches `block` the value
 * sqrt(partial_sum / block) is written to out (up to `capacity`) and the partials restart. Returns the number of
 * blocks finished (some may not have been written when capacity is short). 0 for a null pointer or block 0. */
uint64_t n60_measure_block_rms_push(const float *x, uint64_t count, uint64_t block, double *partial_sum,
                                    uint64_t *partial_count, double *out, uint64_t capacity);

/* Quasi-anechoic magnitude of a captured impulse: a direct DFT at each frequency over [arrival - pre, arrival + post]
 * with a raised-cosine rise up to the arrival and a raised-cosine fade over the last `fade_frames` frames,
 * 20 log10(max(|H|, 1e-12)). ERR_ARGUMENT for a null pointer, a rate that is not finite and positive, post_frames < 2,
 * fade_frames 0, or a window that ends past the impulse. */
int32_t n60_measure_gated_dft_db(const float *impulse, uint64_t count, double sample_rate, uint64_t arrival,
                                 uint64_t pre_frames, uint64_t post_frames, uint64_t fade_frames,
                                 const double *frequencies, uint64_t frequency_count, double *out_db);
/* |H(f)|^2 of the impulse from 0.5 ms before the arrival over `window_seconds`, flat for the first 80% then a
 * half-cosine fade, by a rotating phasor. Zeros when the window is 16 frames or shorter. */
int32_t n60_measure_windowed_rotor_power(const float *impulse, uint64_t count, double arrival_seconds,
                                         double sample_rate, double window_seconds, const double *frequencies,
                                         uint64_t frequency_count, double *out);
/* Bass extension: power[0..low_count) is on low_grid, power[low_count..count) the reference band. Scanning down from
 * the top of low_grid, the first point whose 1/3-octave box mean relative to the reference mean is below threshold_db;
 * low_grid[0] when none is; the top of low_grid when the reference mean is not positive. NaN for bad input. */
double n60_measure_extension_point(const double *power, uint64_t count, const double *low_grid, uint64_t low_count,
                                   double threshold_db);
/* out[i] = low_hz 2^(i / per_octave). */
void n60_measure_octave_steps(double low_hz, double per_octave, uint64_t count, double *out);
/* Band centres low_hz 2^(i / per_octave) up to min(high_hz, 0.45 rate) (with 0.01% slack); returns the count (at most
 * N60_MEASURE_CENTRES_MAX), writing up to `capacity`. 0 for a bad range or bands per octave. */
#define N60_MEASURE_CENTRES_MAX 65536u
uint64_t n60_measure_setup_centres(double sample_rate, double low_hz, double high_hz, double per_octave, double *out,
                                   uint64_t capacity);
/* The response averaged in power over half a band either side of each centre (finite points with f > 0, sorted by
 * frequency); a band with no point takes the log-frequency interpolation of its neighbours; NaN outside the data. */
int32_t n60_measure_setup_bands(const double *frequencies, const double *db, uint64_t count, const double *centres,
                                uint64_t centre_count, double per_octave, double *out);
/* Fractional-octave power smoothing of an ascending response: each point is the mean power of the points within
 * width_octaves / 2 either side (prefix sums), in dB with a 1e-300 floor. */
int32_t n60_measure_band_power_smooth(const double *frequencies, const double *db, uint64_t count, double width_octaves,
                                      double *out);
/* One-octave raised-cosine crossfade weight centred on split_hz in log frequency: 0 half an octave below, 1 half an
 * octave above. */
double n60_measure_log_crossfade_weight(double frequency_hz, double split_hz);
/* Power crossfade of pair_db (above the split) into sweep_db (below), point by point, 1e-30 power floor. */
void n60_measure_log_crossfade_db(const double *pair_db, const double *sweep_db, const double *frequencies,
                                  uint64_t count, double split_hz, double *out);
/* Mean of pair_db - sweep_db over the points within half an octave of split_hz; NaN when none is. */
double n60_measure_log_crossfade_difference(const double *pair_db, const double *sweep_db, const double *frequencies,
                                            uint64_t count, double split_hz);
/* 1 at or below limit_hz / 2^taper_octaves, 0 at or above limit_hz, a raised cosine in log frequency between. */
void n60_measure_high_taper_weights(const double *frequencies, uint64_t count, double limit_hz, double taper_octaves,
                                    double *out);
/* Group delay in ms by central differences of unwrapped phase: -(phi[k+1] - phi[k-1]) / (2 pi (f[k+1] - f[k-1]))
 * x 1000 (one-sided at the ends); 0 where the span is not positive and everywhere for fewer than 2 points. */
void n60_measure_group_delay_ms(const double *frequencies, const double *phase, uint64_t count, double *out);
/* Exponential sweep of `frames` frames from start_hz to end_hz over duration_seconds at level_dbfs, with raised-cosine
 * fades of fade_frames at both ends, and its Farina inverse (time-reversed, e^(-t ln(f2 / f1) / D) weighted, peak
 * normalised to 1). ERR_ARGUMENT for a null pointer or a bad rate, band, duration or level. */
int32_t n60_measure_log_sweep_pair(double sample_rate, double start_hz, double end_hz, double duration_seconds,
                                   double level_dbfs, uint64_t fade_frames, uint64_t frames, float *sweep,
                                   float *inverse);
/* For drawing: per column of `columns`, the |peak| of its slice relative to the whole peak, in dB floored at -60. */
void n60_measure_peak_envelope_db(const float *x, uint64_t count, uint64_t columns, double *out);

/* The steady-state dynamics law the Dynamics page draws (the engine's quadratic soft knee). floor_db -inf for none. */
#define N60_MEASURE_DYNAMICS_LIMITER 0
#define N60_MEASURE_DYNAMICS_EXPANDER 1
#define N60_MEASURE_DYNAMICS_COMPRESSOR 2
#define N60_MEASURE_DYNAMICS_UPWARD 3 /* ABI v28: use n60_measure_dynamics_upward_gain_db; n60_measure_dynamics_gain_db returns NaN for it */
/* Gain in dB (negative is reduction) at a steady input level, the compressor's makeup included; makeup_db for an
 * input that is not finite; NaN for an unknown kind. */
double n60_measure_dynamics_gain_db(int32_t kind, double threshold_db, double ratio, double knee_db, double makeup_db,
                                    double floor_db, double input_db);
/* The input level whose reduction is reduction_db (> 0), in closed form; returns 1 and writes it, or 0 when no input
 * gives it (no reduction, ratio 1, beyond the floor, unknown kind). */
int32_t n60_measure_dynamics_input_for_reduction(int32_t kind, double threshold_db, double ratio, double knee_db,
                                                 double floor_db, double reduction_db, double *input_db);

/* ABI v28 (E38 I10 S32): the upward compressor's steady gain in dB (>= makeup_db) at a level: boost + makeup, boost =
 * max(0, min(max_boost, u) - max(0, floor - level)), u the mirrored quadratic knee law (core/src/dyn_law.hpp). Above the
 * threshold the gain is makeup_db. makeup_db for an input that is not finite. */
double n60_measure_dynamics_upward_gain_db(double threshold_db, double ratio, double knee_db, double max_boost_db,
                                           double floor_db, double makeup_db, double input_db);
/* The level whose lift (the gain without make-up) is boost_db (0 < boost <= max_boost), on the louder side of the floor, in
 * closed form; returns 1 and writes it, or 0 when no level gives it (ratio 1, boost out of range, level below the floor). */
int32_t n60_measure_dynamics_input_for_boost(double threshold_db, double ratio, double knee_db, double max_boost_db,
                                             double floor_db, double boost_db, double *input_db);

/* Great-circle angle in degrees between two (azimuth, elevation) directions in degrees. */
double n60_measure_angular_distance_deg(double azimuth_a, double elevation_a, double azimuth_b, double elevation_b);
/* Weighted blend of `count` impulse responses (weights 1 / max(1, d^2) normalised over the distances in degrees),
 * each shifted so its onset (first |x| >= 1/4 of its peak) lands on the weighted mean onset; out_length taps.
 * ERR_ARGUMENT for a null pointer or count 0. */
int32_t n60_measure_onset_blend(const float *const *irs, const uint64_t *lengths, const double *distances_deg,
                                uint32_t count, float *out, uint64_t out_length);

/* ---- Master volume taper (v23, E21 S15 part 3n, G119) ----
 * The software master volume follows perceived loudness (Stevens' power law: loudness in sones doubles per +10 dB), so
 * a slider level L in 0..1 gives gain L^e with e = 1 / (2 log10 2) (about 1.661): 10 dB per halving of the level. */
/* 1 / (2 log10 2). */
double n60_measure_volume_taper_exponent(void);
/* min(level, 1)^e; 0 for a level that is not finite or not positive. */
double n60_measure_volume_taper_gain(double level);
/* The inverse: min(10^(min(db, 0) / (20 e)), 1); a non-finite db gives 1 when positive, else 0 (NaN gives 0). */
double n60_measure_volume_taper_level(double db);
/* 20 exponent log10(min(level, 1)): the dB of a power-law taper level^exponent (the legacy cubic taper uses 3);
 * -inf at level 0, NaN for a negative level. */
double n60_measure_power_law_db(double level, double exponent);

/* ---- Guided quiet baseline (ABI v22, E30 S1) ----
 * Decides whether a run of ambient analysis windows is a steady, quiet room that can serve as Playback Adaptation's
 * quiet baseline. Inputs, one entry per window (oldest first): the broadband ambient level (dBFS), the playback peak over
 * the window (dBFS; -inf when the app is stopped or the reference is digital silence, NaN when playback cannot be
 * confirmed paused) and, row-major windows x bands, the band levels (dBFS; bands may be 0 with band_dbfs NULL).
 * Levels are floored at N60_MEASURE_BASELINE_FLOOR_DBFS so a silent microphone does not read as unsteady.
 *
 * The rules, checked in this order (the first that fails is the verdict):
 *   1. every window's playback peak is at most MAX_PLAYBACK_DBFS (NaN fails)                 -> PLAYING
 *   2. windows x window_seconds covers at least REQUIRED_SECONDS (less than 1 ms slack)       -> TOO_SHORT
 *   3. broadband max - min at most MAX_LEVEL_RANGE_DB, and its population standard deviation
 *      at most MAX_LEVEL_SPREAD_DB                                                            -> LEVEL_UNSTEADY
 *   4. the median over bands of each band's population standard deviation at most
 *      MAX_BAND_SPREAD_DB                                                                      -> SPECTRUM_UNSTEADY
 * Outputs (each may be NULL): the power mean of the broadband level (10 log10 of the mean of 10^(L/10)), the power mean
 * of each band (bands entries), and stats[3] = {level range dB, level deviation dB, median band deviation dB}. The
 * outputs are written whatever the verdict, so the shell can show how far off a refusal was.
 * Returns a verdict >= 0, N60_MEASURE_ERR_ARGUMENT (NULL level or playback, a NULL band matrix with bands > 0, no
 * windows, a window length not finite and positive, a non-finite level) or N60_MEASURE_ERR_SIZE (bands above
 * N60_MEASURE_BASELINE_MAX_BANDS). Control plane; no allocation; deterministic. */
#define N60_MEASURE_BASELINE_STEADY 0
#define N60_MEASURE_BASELINE_PLAYING 1
#define N60_MEASURE_BASELINE_TOO_SHORT 2
#define N60_MEASURE_BASELINE_LEVEL_UNSTEADY 3
#define N60_MEASURE_BASELINE_SPECTRUM_UNSTEADY 4
#define N60_MEASURE_BASELINE_REQUIRED_SECONDS 3.0
#define N60_MEASURE_BASELINE_MAX_PLAYBACK_DBFS (-70.0)
#define N60_MEASURE_BASELINE_MAX_LEVEL_RANGE_DB 6.0
#define N60_MEASURE_BASELINE_MAX_LEVEL_SPREAD_DB 1.5
#define N60_MEASURE_BASELINE_MAX_BAND_SPREAD_DB 3.0
#define N60_MEASURE_BASELINE_FLOOR_DBFS (-160.0)
#define N60_MEASURE_BASELINE_MAX_BANDS 256
int32_t n60_measure_baseline_steadiness(const double *level_dbfs, const double *playback_peak_dbfs, uint64_t windows,
                                        double window_seconds, const double *band_dbfs, uint64_t bands,
                                        double *out_level_dbfs, double *out_band_dbfs, double *out_stats);

/* ---- Remaining shell statistics (E21 S15 part 3o, G122; v25) ---- */
/* sum |x| in double; 0 for NULL. */
double n60_measure_l1_norm(const float *x, uint64_t count);
/* The mean of a[i] - b[i] over the points whose frequency lies in [low_hz, high_hz]; 0 when none does. */
double n60_measure_band_offset_db(const double *frequencies, const double *a, const double *b, uint64_t count, double low_hz,
                                  double high_hz);
/* out[i] = db[i] - mean of db over the points in [low_hz, high_hz] (the whole response when none lies there).
 * ERR_ARGUMENT for a null pointer or count 0. */
int32_t n60_measure_relative_to_band_mean(const double *frequencies, const double *db, uint64_t count, double low_hz,
                                          double high_hz, double *out);
/* Correction weight 0..1: raised-cosine fall over `transition_octaves` beyond each curtain. A curtain that is not > 0 or
 * not finite is absent; 0 for hz <= 0. */
double n60_measure_curtain_weight(double hz, double low_hz, double high_hz, double transition_octaves);
/* level_db + tilt_db_per_octave * log2(max(hz, 1e-9) / pivot_hz). */
double n60_measure_tilt_offset_db(double level_db, double tilt_db_per_octave, double hz, double pivot_hz);
/* Linear in log frequency over points in any order (stable-sorted by frequency), held at the ends; 0 for none. Allocates:
 * off the realtime thread only. */
double n60_measure_log_interp_unsorted(const double *frequencies, const double *values, uint64_t count, double hz);
/* Offline test tone: out[i] = amplitude * sin(2 pi f (first_frame + i) / sample_rate), plus impulse_amplitude at absolute
 * frame impulse_frame (negative: none). */
void n60_measure_test_tone(double frequency_hz, double sample_rate, uint64_t first_frame, uint64_t count, double amplitude,
                           int64_t impulse_frame, double impulse_amplitude, float *out);

/* ---- Closeout maths (ABI v26, E21 S16): the last audio and design maths of the Swift shell ----
 * Control plane only (main or a worker thread), never an audio callback; no allocation except regional_masking (two small
 * vectors); deterministic, fixed order. Moved from ThroughFeedSplitterRender, SubActuatorMultibus, AmbientCompensation,
 * CrossDevicePairCapture, FeedForwardLiveReferencePump, ClockDriftMeter and SatelliteDriftWatch. */

/* out[n] = the float sum, in the listed order, of interleaved[n * stride + channels[k]] for k = 0 .. channel_count - 1
 * (starting from 0; an index at or above stride is skipped). `interleaved` must hold frames * stride floats. */
void n60_measure_sum_channel_list(const float *interleaved, uint32_t stride, const uint32_t *channels, uint32_t channel_count,
                                  uint64_t frames, float *out);

/* How masked three regions of an ambient spectrum are: for 30..250 Hz, 800..4000 Hz and 4000..16000 Hz, the median level of
 * the bands centred in the region minus the median of every finite band, plus 6 dB, over 12 dB, held to 0..1. Bands whose
 * level or centre is not finite (or whose centre is not positive) are ignored. out[3] reads 0.5 each for no usable band and
 * 0.5 for a region with no band. */
void n60_measure_regional_masking(const double *centre_hz, const double *level_db, uint64_t count, double *out);

/* 4-point Lagrange through x[k-1] .. x[k+2] (k = j - base) at fraction mu in [0, 1), in float. The caller guarantees
 * k - 1 >= 0 and k + 2 < count; otherwise 0 is returned. */
float n60_measure_lagrange4(const float *x, uint64_t count, int64_t base, int64_t j, float mu);
/* Reference samples averaged for one output sample when the reference runs faster than the output: ceil(reference / output),
 * held to 1..16; 1 for a rate that is not finite and positive. */
int32_t n60_measure_reference_averaging(double reference_rate, double output_rate);
/* Whole samples needed each side of a position for an average of k: ((k - 1) + 1) / 2 + 2. */
int64_t n60_measure_reference_half_width(int32_t averaging);
/* The reference value at an absolute index `position` (x starts at absolute index `base`): Lagrange at one sample, else the
 * mean of k Lagrange reads centred on the position. Returns 1 and the value, or 0 when x does not cover the neighbourhood. */
int32_t n60_measure_reference_value(const float *x, uint64_t count, int64_t base, double position, int32_t averaging, float *out);

/* ppm = (reference / device - 1) * 1e6 for two host-tick scalars. */
double n60_measure_clock_ppm(double reference_scalar, double device_scalar);
/* previous + factor * (value - previous). */
double n60_measure_smooth_step(double previous, double value, double factor);
/* Meter dB: 20 log10(linear), or floor_db when linear is not finite or is <= threshold; never below floor_db. */
double n60_measure_floored_db(double linear, double threshold, double floor_db);

/* ---- E38 I16 S37 (measure v30): measuring with music or noise -------------------------------------------------------
 * Offline dual-channel FFT estimator. X is the exact signal played (mono), Y the microphone. H1 = sum conj(X) Y / sum
 * |X|^2 over Hann frames with 50 % overlap (Welch, IEEE Trans. Audio Electroacoust. 15(2), 1967), coherence
 * g2 = |sum conj(X) Y|^2 / (sum |X|^2 sum |Y|^2) (Bendat and Piersol, Random Data, 4th ed., 2010, ch. 6 and 9). Control or
 * worker thread only: allocates and runs FFTs; never call it from an audio callback. Deterministic: fixed summation
 * order, no threads, no randomness.
 *
 * The capture holds `preroll_frames` of silence (the room noise) and then the take, which starts when the reference
 * starts playing. Every sample rate is supported; the frame is the power of two at or above frame_seconds. */

#define N60_DUALFFT_MAX_RANGES 32u
#define N60_DUALFFT_VERDICT_TOO_NOISY 1u      /* SNR under snr_db in more than too_noisy_fraction of the valid bands */
#define N60_DUALFFT_VERDICT_NOISE_DURING 2u   /* incoherent output power beat the noise by noise_burst_db for noise_burst_seconds */

typedef struct n60_measure_dualfft_params {
    uint32_t struct_size;
    double sample_rate;           /* 8 kHz .. 768 kHz */
    double frame_seconds;         /* 0.5: the frame is the power of two at or above this */
    double max_delay_seconds;     /* 0.3: the search range for the bulk delay when none is known */
    double lead_seconds;          /* 0.001: the delay left in the impulse response so the direct sound is not at index 0 */
    double drift_limit_ppm;       /* 2: above this the capture is resampled (Lagrange-4) before framing */
    double dynamic_range_db;      /* 40: a bin is confident only within this of the excitation maximum (1/6 octave) */
    double coherence_min;         /* 0.8: after smoothing */
    double snr_db;                /* 10: against the pre-roll noise */
    double smoothing_octaves;     /* 1/6 */
    double noise_band_low_hz;     /* 50: the 1/3-octave bands the noise verdicts use */
    double noise_band_high_hz;    /* 10000 */
    double too_noisy_fraction;    /* 1/3 */
    double noise_burst_db;        /* 10 */
    double noise_burst_seconds;   /* 2 */
} n60_measure_dualfft_params;

typedef struct n60_measure_dualfft_range {
    double low_hz;
    double high_hz;
} n60_measure_dualfft_range;

typedef struct n60_measure_dualfft_info {
    uint32_t struct_size;
    uint32_t frame_size;          /* N: also the impulse response length */
    uint32_t bins;                /* N / 2 + 1 */
    uint32_t frames_used;         /* Welch frames */
    uint32_t noise_frames;        /* pre-roll frames behind the noise spectrum (0: none, noise checks skipped) */
    double delay_samples;         /* bulk delay of the capture behind the reference, fractional */
    int64_t removed_samples;      /* the whole samples taken off it: impulse response index i is true time i + removed */
    double drift_ppm;             /* measured clock drift (0 when the take was too short to measure it) */
    uint32_t drift_corrected;     /* 1 when |drift| exceeded the limit and the capture was resampled */
    uint32_t verdict;             /* N60_DUALFFT_VERDICT_* bits */
    uint32_t valid_bands;         /* 1/3-octave bands with excitation inside the dynamic range */
    uint32_t noisy_bands;         /* of those, SNR under snr_db */
    uint32_t burst_bands;         /* bands marked low-confidence for noise during the take */
    double burst_seconds;         /* the longest noisy stretch over the bands */
    uint32_t range_count;         /* confident frequency ranges, ascending (at most N60_DUALFFT_MAX_RANGES) */
    n60_measure_dualfft_range ranges[N60_DUALFFT_MAX_RANGES];
} n60_measure_dualfft_info;

typedef struct n60_measure_dualfft_result n60_measure_dualfft_result; /* opaque */

void n60_measure_dualfft_defaults(double sample_rate, n60_measure_dualfft_params *params);
/* The frame size analyse uses: the power of two at or above sample_rate x frame_seconds; 0 for a bad argument. */
uint32_t n60_measure_dualfft_frame_size(double sample_rate, double frame_seconds);

/* reference: the played mono signal, reference_count samples (at least 4 frames long). capture: the microphone at the same
 * rate, capture_count samples, whose first preroll_frames samples are the silent pre-roll (0: none; otherwise at least one
 * frame) and the rest the take, recorded long enough to hold the delay and the room's decay after the reference ends.
 * known_delay_samples: the bulk delay from a loopback reference (relative to the take start), or a negative number to
 * search for it. Returns N60_MEASURE_OK with *out set; N60_MEASURE_ERR_TOO_NOISY with *out set (the verdict is in info);
 * N60_MEASURE_ERR_NO_DELAY, ERR_SIZE, ERR_ARGUMENT or ERR_ALLOC with *out NULL. Free *out with destroy. */
int32_t n60_measure_dualfft_analyse(const n60_measure_dualfft_params *params, const float *reference,
                                    uint64_t reference_count, const float *capture, uint64_t capture_count,
                                    uint64_t preroll_frames, double known_delay_samples,
                                    n60_measure_dualfft_result **out);
void n60_measure_dualfft_destroy(n60_measure_dualfft_result *result);
int32_t n60_measure_dualfft_info_get(const n60_measure_dualfft_result *result, n60_measure_dualfft_info *info);
/* The impulse response: frame_size floats (H1 inverse transformed; bins outside the dynamic range are zero). */
int32_t n60_measure_dualfft_ir(const n60_measure_dualfft_result *result, float *out, uint64_t capacity);
/* Per bin (bins values each; any array may be NULL): frequency, |H1| in dB (floored at -240), phase in radians (the
 * removed delay is not put back), smoothed coherence and the confidence flag (1 or 0). */
int32_t n60_measure_dualfft_response(const n60_measure_dualfft_result *result, double *frequency_hz, double *magnitude_db,
                                     double *phase_rad, double *coherence, uint8_t *confident, uint64_t capacity);
/* Fraction (0..1) of a 1/24-octave grid across [low_hz, high_hz] whose bin is confident; 0 for a bad band. */
double n60_measure_dualfft_coverage(const n60_measure_dualfft_result *result, double low_hz, double high_hz);

/* Q49 (E38 I16 S39): a music measurement may feed room correction only when its confident ranges cover this fraction of the
 * correction band, taken on the same 1/24-octave grid as n60_measure_dualfft_coverage. 0.9 lets a 30 Hz to 20 kHz band
 * (about 226 grid points) lose at most about 0.9 octave in total; a take with no energy above 6 kHz covers about 81 % and is
 * refused. */
#define N60_MEASURE_MUSIC_COVERAGE_MIN 0.9
/* The same fraction from stored ranges (ascending or not; they may touch), so a saved record can be judged without the
 * analysis handle. 0 for a bad band, no ranges or a NULL pointer with count > 0. */
double n60_measure_range_coverage(const n60_measure_dualfft_range *ranges, uint32_t count, double low_hz, double high_hz);
/* The complement: the parts of [low_hz, high_hz] outside every range, ascending, for shading. Writes up to `capacity` ranges
 * and returns the number found (which may exceed capacity, so the caller can size a second call); negative for a bad
 * argument. */
int32_t n60_measure_range_gaps(const n60_measure_dualfft_range *ranges, uint32_t count, double low_hz, double high_hz,
                               n60_measure_dualfft_range *out, uint32_t capacity);

/* Mixes interleaved channels to mono (the mean of the channels, in double, rounded to float). `channels` 1 .. 64. */
int32_t n60_measure_mix_to_mono(const float *interleaved, uint64_t frames, uint32_t channels, float *out);

/* Offline windowed-sinc resampler (Kaiser, beta 11.2; passband to 0.45 and stopband from 0.5 of the lower rate, at least
 * 100 dB) from `in_rate` to `out_rate`, DC gain 1, no delay (output n is at input time n x in_rate / out_rate; the input is
 * zero outside its length). out_count = floor(in_count x out_rate / in_rate); equal rates copy. Returns N60_MEASURE_OK,
 * ERR_ARGUMENT (rates outside 8 kHz .. 768 kHz) or ERR_CAPACITY (capacity under the count; *out_count still written).
 * Worker thread only (it builds a table and runs about 2 x 72 x max(1, in/out) multiply-adds per output). */
uint64_t n60_measure_resample_count(uint64_t in_count, double in_rate, double out_rate);
int32_t n60_measure_resample(const float *in, uint64_t in_count, double in_rate, double out_rate, float *out,
                             uint64_t capacity, uint64_t *out_count);

/* E38 I16 S38: the sources of a music take. n60_measure_music_pink writes `floor(sample_rate x seconds)` samples of periodic
 * band pink (10 Hz to min(20 kHz, 0.45 fs), unit RMS, seeded; the period is n60_measure_music_pink_period, the power of two
 * at or above one second) and sets *out_count; ERR_CAPACITY when capacity is under it (count still written), ERR_ARGUMENT
 * for a bad rate or length. n60_measure_music_level_match scales x in place so its RMS equals the room sweep's RMS (the
 * sweep's peak level less 3.0103 dB), with the peak held to peak_cap_dbfs (the smaller gain wins); *gain_db (may be NULL)
 * is the gain applied. ERR_ARGUMENT for a silent or non-finite track or levels above 0 dBFS. Worker thread only. */
uint32_t n60_measure_music_pink_period(double sample_rate);
int32_t n60_measure_music_pink(double sample_rate, double seconds, uint64_t seed, float *out, uint64_t capacity,
                               uint64_t *out_count);
int32_t n60_measure_music_level_match(float *x, uint64_t count, double sweep_level_dbfs, double peak_cap_dbfs,
                                      double *gain_db);

/* E39 S6b: y(n) = x(n + advance_frames), so a positive value removes a late arrival. `advance_frames` may be fractional
 * (whole frames are an exact copy; a fraction is a band-limited FFT shift, in overlapping
 * blocks above about 4 million samples, so there is no length limit). Samples from outside the capture are
 * zero. `in` and `out` hold `count` samples and may be the same buffer. ERR_ARGUMENT for a NULL pointer, count 0 or a
 * non-finite shift or one of `count` frames or more; ERR_CAPACITY when capacity is under count. Worker thread only. */
int32_t n60_measure_shift_capture(const float *in, uint64_t count, double advance_frames, float *out, uint64_t capacity);

/* ---- Seat level (ABI v34, E30 S4) ----
 * An estimate of the sound pressure level at the listening seat, from one reading of a calibrated microphone.
 *   K = SPL - LUFS at the output - device volume dB        (the calibration offset)
 *   seat SPL = K + short-term LUFS at the output + device volume dB
 * "At the output" is after every digital gain of the app, its software volume included; device volume dB is the output
 * device's own volume, 0 when the app does the volume in software. The estimate holds while nothing after the device (the
 * amplifier's knob, the seat) changes; programme whose spectrum differs from the noise reads within the difference of the
 * room and speaker response. All functions are pure, O(1) or a fixed loop, allocate nothing and are deterministic; control
 * or UI thread. Rates: n60_measure_band_pink_lufs takes any rate from 8 kHz to 768 kHz (tested at the eight standard
 * rates); the rest do not depend on a rate. */
#define N60_MEASURE_SEAT_PROGRAMME_LUFS (-20.0) /* the programme level the LOUDNESS stage's [33] refers to */
#define N60_MEASURE_SEAT_SPL_MIN 45.0           /* a reading outside this range is not used (room noise, a wrong setting) */
#define N60_MEASURE_SEAT_SPL_MAX 120.0
#define N60_MEASURE_SEAT_LEVEL_MAX 140.0        /* LOUDNESS [33] is 0..this */

/* The level meter's calibration offset (n60_spl, where a full-scale sine reads -3.01 dB) for a microphone file that
 * states the level its converter gives at 94 dB SPL. The file's dBFS is read by the AES17 definition (a full-scale sine is
 * 0 dBFS RMS): 94 - sensitivity + 3.0103. NaN unless the sensitivity is finite and within -120..0. */
double n60_measure_seat_sensitivity_offset_db(double sensitivity_dbfs);

/* BS.1770 loudness of the generator's band-limited pink noise (N60_GENERATOR type 2: noise power density 1/f, a second-order
 * 10 Hz high-pass and 4th-order edges at low_hz and high_hz) at level_dbfs RMS per channel, on `count` channels with
 * these BS.1770 weights (uncorrelated between channels, so their powers add). Integrates the K-weighting's
 * power response at `sample_rate` over the band. NaN for a bad rate, band (10 Hz .. 0.45 fs, high above low), level (above
 * 0 or not finite) or weights (NULL, a negative one, or a sum that is not positive). */
double n60_measure_band_pink_lufs(double sample_rate, double low_hz, double high_hz, double level_dbfs,
                                  const double *channel_weights, uint32_t count);

/* K. ERR_ARGUMENT (*offset_db untouched) unless SPL is within N60_MEASURE_SEAT_SPL_MIN..MAX, LUFS within -70..0 and the
 * volume finite and within -120..24 dB. */
int32_t n60_measure_seat_calibration_offset(double spl_db, double output_lufs, double device_volume_db, double *offset_db);
/* Seat SPL now; NaN when an input is not finite (no short-term reading, unknown volume). */
double n60_measure_seat_level_db(double offset_db, double output_lufs, double device_volume_db);
/* The LOUDNESS stage's [33]: the seat level of an N60_MEASURE_SEAT_PROGRAMME_LUFS programme at this volume, clamped to
 * 0..N60_MEASURE_SEAT_LEVEL_MAX (minus infinity, a muted volume, gives 0). volume_db is every volume after the stage that
 * its master gain [13] does not hold. NaN when the offset is not finite or the volume is NaN or plus infinity. */
double n60_measure_seat_programme_level_db(double offset_db, double volume_db);
/* The digital headroom, dB >= 0, that the LOUDNESS contour needs with level source 2 at seat level [33] = seat_db: its low
 * shelf boost less the attenuation of the master gain [13] (linear, 0..1) that follows it. Pass 1 when the volume is
 * applied after the graph or by the device: that attenuation comes too late to protect a sample. reference_phons is [10],
 * strength [7], max_boost_db [11]. System volume (source 0) never needs any. NaN for an argument out of range. */
double n60_measure_seat_contour_headroom_db(double seat_db, double master_gain, double reference_phons, double strength,
                                            double max_boost_db);

/* The LOUDNESS stage's [33] when the graph itself changes the programme's level (ABI v36, E30 S7): `seat_db` (from
 * n60_measure_seat_programme_level_db) plus gain_db, the graph's static broadband gain around the stage without the master
 * gain, less the Automatic Headroom reserve. The reserve holds the contour's own boost
 * (n60_measure_seat_contour_headroom_db) and the boost follows the level, so the result is the level at which the two
 * agree: level = seat_db + gain_db - min(max_reserve_db, other_reserve_db + headroom(level)). Unique, because the boost
 * grows by at most a quarter dB per dB. max_reserve_db 0 is Automatic Headroom off; other_reserve_db is what it already
 * holds for the EQ. Within 0..N60_MEASURE_SEAT_LEVEL_MAX; fixed iteration count. NaN for an argument that is not finite,
 * a negative reserve, or one n60_measure_seat_contour_headroom_db refuses. */
double n60_measure_seat_level_at_stage_db(double seat_db, double gain_db, double master_gain, double reference_phons,
                                          double strength, double max_boost_db, double other_reserve_db,
                                          double max_reserve_db);

/* ---- Volume safety (E30 S5) ----
 * Pure, O(1), allocate nothing, no dependence on a sample rate; control or UI thread. */
/* The slider level under a maximum-level limit: min(level, n60_measure_volume_taper_level(limit_db)). A limit above 0 dB
 * counts as 0 dB. Fails quiet: a level or a limit that is NaN, or a level that is not finite, gives 0. */
double n60_measure_volume_limit_level(double level, double limit_db);
/* LOUDNESS [13] when part of the volume is applied after the stage and is not in the graph's own OUTPUT_GAIN (the output
 * device's volume, or the software volume of an N-channel or binaural session): master_gain * 10^(min(later_db, 0) / 20),
 * within 0..1. Minus infinity gives 0. NaN for a gain outside 0..1 or a NaN or plus infinite later_db. */
double n60_measure_volume_contour_gain(double master_gain, double later_db);
/* As n60_measure_seat_contour_headroom_db for level source 0 (System Volume) when later_db of volume follows the graph:
 * the contour's boost follows the whole volume, but only master_gain attenuates it before the graph's output. 0 when
 * later_db is 0 (up to 0.25 strength of boost per dB of volume never outruns the volume itself). */
double n60_measure_system_contour_headroom_db(double later_db, double master_gain, double strength, double max_boost_db);
/* As above for level source 1 (Integrated Loudness): the boost follows the programme, not the volume, and its 3 s window
 * holds a quiet passage's boost into the next loud one, so the whole max_boost_db * strength is reserved less master_gain. */
double n60_measure_integrated_contour_headroom_db(double master_gain, double strength, double max_boost_db);

#ifdef __cplusplus
}
#endif

#endif
