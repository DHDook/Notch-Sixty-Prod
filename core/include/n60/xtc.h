/*
 * libn60core crosstalk cancellation design interface (E35 S1; design note in docs/epics/E35.md).
 *
 * Offline design only: every function here may allocate, runs on a control or worker thread and must never be called
 * from an audio callback. Nothing here touches the realtime graph, so this header has its own version and does not bump
 * the graph ABI (n60/graph.h). Results are deterministic (fixed summation order, no threads, no noise).
 *
 * The problem. Two speakers (L, R) reach two ears (l, r) through the 2 x 2 plant H(f), H[ear][speaker]. A 2 x 2 filter
 * matrix C(f), C[speaker][input], is designed so that H C is close to a pure delay times the identity: each input
 * reaches its own ear only.
 *
 * The method (owner decisions of 17 Nov and 5 Dec 2026). Regularised inversion with one constant regularisation value
 * beta (Kirkeby, Nelson, Hamada and Orduna-Bustamante, "Fast deconvolution of multichannel systems using
 * regularization", IEEE Trans. Speech and Audio Processing 6(2), 1998; Kirkeby and Nelson, "Digital filter design for
 * inversion problems in sound reproduction", J. Audio Eng. Soc. 47(7/8), 1999):
 *
 *     C(f) = (H(f)^H H(f) + beta I)^-1 H(f)^H exp(-j 2 pi f m / fs)
 *
 * where m is the modelling delay (tap_count / 2 frames). beta is the value in the options, the same at every frequency
 * and for every plant. It is never computed from the inverse, never searched to reach a gain or flatness target, never
 * tied to the playback volume, and the filter gain is never clamped. The plant is first scaled by one broadband number
 * so that its mean ipsilateral power over 200 Hz .. 8 kHz is 1 (level calibration: a measured plant carries the
 * microphone's arbitrary gain); beta is then the same number relative to that unit level.
 *
 * Gain bound. For any plant every singular value of (H^H H + beta I)^-1 H^H is s / (s^2 + beta) <= 1 / (2 sqrt beta).
 * So the largest gain from the two inputs to one speaker (|C_i0| + |C_i1|, the worst case over the inputs' phases,
 * reached when both inputs arrive in phase after filtering) is at most
 * sqrt 2 / (2 sqrt beta), and with strength a (C_a = a C + (1 - a) delay I) at most a sqrt 2 / (2 sqrt beta) + 1 - a.
 * n60_xtc_gain_bound_db returns that figure from beta and strength alone. Cutting the filters to tap_count taps can
 * overshoot it slightly when the ideal inverse is longer than the filter (a reflective measured plant), so the design
 * also reports headroom_db, the larger of the bound and the realised gain on a dense grid, plus a 0.35 dB allowance
 * (an allowance, not a proof) for the gain between grid points; that is the figure given to E9. Both are
 * steady-state gains per frequency, not bounds on the sample peak of a broadband signal.
 *
 * Two sources for the plant.
 *  - Model mode: two point sources in free space and two points for the ears; no head, sphere or obstructed-field model
 *    (owner decision). H[e][s] = (r_min / r_es) exp(-j 2 pi f (r_es - r_min) / c).
 *  - Measured mode: four speaker-to-ear impulse responses on one common time base (one capture clock: the relative
 *    timing between the two speakers is part of the plant and must not be trimmed per speaker). The earliest onset of
 *    the four (first sample within 20 dB of the largest peak, less 1 ms) is removed from all four together.
 *
 * Output. tap_count taps per filter, four filters in this order: speaker L from input L, speaker L from input R,
 * speaker R from input L, speaker R from input R. The filters are causal with latency tap_count / 2 frames. The design
 * runs on a grid of 2 * tap_count bins (more for a long measured response); the result is cut to tap_count taps with a
 * Tukey taper of tap_count / 16 at each end.
 *
 * Rates: 44.1 .. 384 kHz. Channels: two speakers, two ears. Reset: stateless.
 */
#ifndef N60_XTC_H
#define N60_XTC_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define N60_XTC_ABI_VERSION 1

#define N60_XTC_OK 0
#define N60_XTC_ERR_ARGUMENT (-1) /* null pointer, short struct, beta outside the range, strength outside 0 .. 1 */
#define N60_XTC_ERR_RATE (-2)     /* rate outside 44.1 .. 384 kHz */
#define N60_XTC_ERR_TAPS (-3)     /* tap_count not a power of two in [N60_XTC_MIN_TAPS, N60_XTC_MAX_TAPS] */
#define N60_XTC_ERR_GEOMETRY (-4) /* speakers not in front, not left and right, or too close; ear spacing out of range */
#define N60_XTC_ERR_CAPACITY (-5) /* output shorter than 4 * tap_count */
#define N60_XTC_ERR_UNUSABLE (-6) /* measured responses empty, too long, or silent in the level band */
#define N60_XTC_ERR_ALLOC (-7)

#define N60_XTC_MIN_TAPS 256u
#define N60_XTC_MAX_TAPS 32768u
#define N60_XTC_MAX_RESPONSE_FRAMES 262144u
#define N60_XTC_DEFAULT_REGULARISATION 0.05
#define N60_XTC_MIN_REGULARISATION 1e-6 /* smaller beta is refused: the inverse would be mostly rounding error */
#define N60_XTC_MAX_REGULARISATION 100.0
#define N60_XTC_DEFAULT_SECONDS 0.04 /* tap_count is the power of two at or above this duration */
#define N60_XTC_DEFAULT_EAR_SPACING_M 0.175
#define N60_XTC_SPEED_OF_SOUND_M_S 343.0

typedef struct n60_xtc_options {
    uint32_t struct_size;  /* sizeof(n60_xtc_options) */
    uint32_t tap_count;    /* per filter; power of two, 256 .. 32768 */
    double sample_rate;    /* Hz, 44100 .. 384000 */
    double regularisation; /* beta, constant, 1e-6 .. 100, relative to unit ipsilateral power; default 0.05 */
    double strength;       /* 0 (pure delay) .. 1 (full canceller); default 1 */
} n60_xtc_options;

/* Horizontal plane, metres. The head centre is the origin, facing +y; the ears are at (-ear_spacing/2, 0) and
 * (+ear_spacing/2, 0). */
typedef struct n60_xtc_geometry {
    uint32_t struct_size; /* sizeof(n60_xtc_geometry) */
    uint32_t reserved;
    double left_x_m;
    double left_y_m;
    double right_x_m;
    double right_y_m;
    double ear_spacing_m;      /* 0.05 .. 0.40 */
    double speed_of_sound_m_s; /* 300 .. 400 */
} n60_xtc_geometry;

/* Four impulse responses of `length` frames at the options' rate, on one common time base. */
typedef struct n60_xtc_responses {
    uint32_t struct_size; /* sizeof(n60_xtc_responses) */
    uint32_t length;      /* 1 .. N60_XTC_MAX_RESPONSE_FRAMES */
    const float *left_speaker_left_ear;
    const float *left_speaker_right_ear;
    const float *right_speaker_left_ear;
    const float *right_speaker_right_ear;
} n60_xtc_responses;

typedef struct n60_xtc_info {
    uint32_t struct_size;        /* set by the caller to sizeof(n60_xtc_info); a smaller value is refused */
    uint32_t tap_count;
    uint32_t latency_frames;     /* modelling delay, tap_count / 2 */
    uint32_t onset_frames;       /* measured mode: common onset removed from all four responses; 0 in model mode */
    uint32_t grid_size;          /* design FFT size */
    uint32_t reserved;
    double regularisation;       /* beta used: always the options value */
    double plant_scale;          /* broadband level calibration applied to the plant */
    double max_gain_db;          /* realised filters: max over the dense grid of max_i (|C_i0| + |C_i1|) */
    double gain_bound_db;        /* n60_xtc_gain_bound_db(beta, strength): the ideal inverse never exceeds it */
    double headroom_db;          /* the figure for E9: the larger of gain_bound_db and the realised row gain on a dense
                                    grid (at least 8 x tap_count points), plus a 0.35 dB allowance (an allowance, not a
                                    proof) for the gain between those points */
    double predicted_separation_db; /* own ear against other ear, power sums over 200 Hz .. min(8 kHz, 0.45 fs) */
} n60_xtc_info;

uint32_t n60_xtc_abi_version(void);

/* Default options at a rate: beta 0.05, strength 1, tap_count the power of two at or above 40 ms. */
int32_t n60_xtc_defaults(double sample_rate, n60_xtc_options *out);

/* Symmetric geometry: speakers at +-half_angle_deg (0 is straight ahead) and distance_m from the head centre, default
 * ear spacing and speed of sound. */
int32_t n60_xtc_geometry_symmetric(double half_angle_deg, double distance_m, n60_xtc_geometry *out);

/* The a-priori gain bound in dB for beta and strength (see the header comment). Returns +inf for beta <= 0. */
double n60_xtc_gain_bound_db(double regularisation, double strength);

/* Model mode. filters_out holds at least 4 * tap_count floats. info may be null; if not, its struct_size must be set. */
int32_t n60_xtc_design_model(const n60_xtc_options *options, const n60_xtc_geometry *geometry, float *filters_out,
                             uint64_t capacity, n60_xtc_info *info);

/* Measured mode. filters_out holds at least 4 * tap_count floats. info may be null; if not, its struct_size must be set. */
int32_t n60_xtc_design_measured(const n60_xtc_options *options, const n60_xtc_responses *responses, float *filters_out,
                                uint64_t capacity, n60_xtc_info *info);

#ifdef __cplusplus
}
#endif

#endif
