/*
 * ANC design maths (E21 S10a, domain version N60_ANC_DESIGN_ABI_VERSION). Numbers-to-numbers only: the Quiet Zone virtual
 * seat designer (per-band regularised stereo least squares with the rank-one bass conditioning), the causal FIR compiler
 * (Tikhonov real-tap fit with the common-mode tie), the HAL sample-clock analysis and the upstream survey (lead
 * estimator and assessment), from version 2 the passive ambient field analysis and, from version 3, the Quiet Zone tonal
 * planner, spatial solve, spatial phase survey and noise survey maths (see the version 3 section). Controllers, evidence capture, readiness and value types stay in Swift.
 *
 * Offline only: control or worker thread, allocates (never throws across this boundary), deterministic (fixed order, no
 * threads). Never called from an audio callback. Nothing here arms, enables or changes a live ANC path: every output is a
 * preview or a diagnostic, exactly as the Swift maths it replaces. No Apple framework.
 *
 * Per stage (E21 S14, G31). None of these runs on an audio thread, so none adds output latency; "latency" below is the
 * signal delay a stage's own result carries.
 *   Virtual seat designer, causal FIR compiler: stateless functions (no reset). Rate: band frequencies are in Hz; the
 *     FIR compiler designs at options.sampleRate (any finite positive rate; tested at 48 kHz and five rates up to
 *     384 kHz). Channels: two secondary sources (L, R), one listener and one reference point. Allocation: per call,
 *     through NothrowArray; failure returns N60_ANC_DESIGN_ERR_ALLOC. Latency: the compiled taps are causal from tap 0
 *     (at most N60_ANC_DESIGN_MAX_TAPS) and the fit budgets options.reserveSeconds of the acoustic lead.
 *   HAL clock analysis: stateless (no reset). Rate: nominal rate argument, any finite positive value. Allocation: none.
 *   Upstream lead estimator: a handle. Rate: 1 kHz to 768 kHz at create; it low-passes at 400 Hz and decimates by
 *     round(rate / 4 kHz) with a linear-phase FIR of 8 x decimation + 1 taps (group delay 4 decimated samples, applied
 *     equally to both streams so the measured lead is unaffected). Channels: one reference and one error stream. Reset:
 *     mark_discontinuity clears the filter history only; the decimated streams are kept. Allocation: create and ingest
 *     grow the streams through nothrow allocation; an ingest that cannot grow returns N60_ANC_DESIGN_ERR_ALLOC and the
 *     handle fails closed (every later ingest returns the error and estimate returns 0; the samples stored before the
 *     failure stay readable).
 *   Upstream assessment: stateless; no allocation.
 *   Ambient field analysis: stateless per call (no reset). Rate: the sampleRate argument (the eight standard rates are
 *     tested). Channels: one microphone and `sourceCount` modelled playback sources. Allocation: per call; the FFT work
 *     buffers report failure as N60_ANC_DESIGN_ERR_ALLOC, the remaining std::vector scratch ends the process on
 *     out-of-memory under -fno-exceptions (as the Swift analyser's arrays would). Latency: none added; the playback
 *     alignment lag it finds is reported in the result.
 */
#ifndef N60_ANC_DESIGN_H
#define N60_ANC_DESIGN_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define N60_ANC_DESIGN_ABI_VERSION 3u /* 2: ambient field analysis (E21 S10b); 3: Quiet Zone tonal maths (E21 S15 part 3e) */

#define N60_ANC_DESIGN_MAX_BANDS 64u
#define N60_ANC_DESIGN_MAX_TAPS 64u

/* Result codes. The virtual seat designer and FIR compiler have their own ranges so Swift maps them to its errors. */
#define N60_ANC_DESIGN_OK 0
#define N60_ANC_DESIGN_ERR_ARGUMENT (-1)
#define N60_ANC_DESIGN_ERR_ALLOC (-2)
/* Virtual seat designer. */
#define N60_ANC_SEAT_ERR_MEASUREMENTS (-10) /* empty or more than 64 bands */
#define N60_ANC_SEAT_ERR_MODEL (-11)        /* invalid transfer values, grid or non-finite result */
#define N60_ANC_SEAT_ERR_COHERENCE (-12)
#define N60_ANC_SEAT_ERR_AUTHORITY (-13)
#define N60_ANC_SEAT_ERR_LEAKAGE (-14)
#define N60_ANC_SEAT_ERR_BENEFIT (-15)
#define N60_ANC_SEAT_ERR_BUDGET (-16)
/* Causal FIR compiler. */
#define N60_ANC_FIR_ERR_CLOCK (-20) /* sample rate, tap count or budget */
#define N60_ANC_FIR_ERR_MODEL (-21)
#define N60_ANC_FIR_ERR_RANK (-22)
#define N60_ANC_FIR_ERR_GAIN (-23)
#define N60_ANC_FIR_ERR_NONCAUSAL (-24)
#define N60_ANC_FIR_ERR_REDUCTION (-25)
/* HAL clock analysis. */
#define N60_ANC_CLOCK_ERR_INSUFFICIENT (-30)
#define N60_ANC_CLOCK_ERR_TIMEBASE (-31)
#define N60_ANC_CLOCK_ERR_DISCONTINUITY (-32)
#define N60_ANC_CLOCK_ERR_DRIFT (-33)
#define N60_ANC_CLOCK_ERR_JITTER (-34)

uint32_t n60_anc_design_abi_version(void);

typedef struct n60_anc_complex {
    double re;
    double im;
} n60_anc_complex;

/* Limits shared with the Swift side (read by tests, never literals). */
typedef struct n60_anc_seat_limits {
    double minimumCoherence;           /* 0.85 */
    double maximumLeakageFraction;     /* 0.10 */
    double minimumModeledReductionDB;  /* 0.25 */
    double minimumAuthority;           /* 1e-5 */
    double minimumReserveSeconds;      /* 0.002 */
    double firPeakGainLimit;           /* 0.0630957... (-24 dB) */
    double firMaximumRelativeFitError; /* 0.18 */
    double firMinimumSampleRate;       /* 1000 */
    double firMaximumSampleRate;       /* 768000 */
} n60_anc_seat_limits;
void n60_anc_seat_limits_get(n60_anc_seat_limits *out);

/* ---- Bass plant conditioning (rank-one handling of the 2x2 plant) ---- */
#define N60_ANC_BASS_FREE 0
#define N60_ANC_BASS_TIKHONOV 1
#define N60_ANC_BASS_COMMON 2

/* Condition number in dB of [[a, b], [c, d]] (rows: error points, columns: L and R); infinity when singular. */
double n60_anc_bass_condition_db(n60_anc_complex a, n60_anc_complex b, n60_anc_complex c, n60_anc_complex d);
/* Classifies a condition number: returns a N60_ANC_BASS_* mode and writes the Tikhonov scale (1 unless TIKHONOV). */
int32_t n60_anc_bass_mode(double conditionDB, double *lambdaScale);

/* ---- Virtual seat designer ---- */
typedef struct n60_anc_seat_band {
    double frequencyHz;
    n60_anc_complex sourceToReference;
    n60_anc_complex sourceToListener;
    n60_anc_complex leftSecondaryAtListener;
    n60_anc_complex rightSecondaryAtListener;
    n60_anc_complex leftLeakageAtReference;
    n60_anc_complex rightLeakageAtReference;
    double measuredCoherence;
} n60_anc_seat_band;

typedef struct n60_anc_seat_band_result {
    double frequencyHz;
    n60_anc_complex disturbanceTransfer;
    n60_anc_complex leftFilter;
    n60_anc_complex rightFilter;
    n60_anc_complex predictedResidual;
    double modeledReductionDB;
    double predictedReferenceLeakageFraction;
} n60_anc_seat_band_result;

typedef struct n60_anc_seat_options {
    uint32_t structSize;          /* sizeof(n60_anc_seat_options) */
    double reserveSeconds;        /* conservative budget reserve; NaN when the budget is not physically plausible */
    double minimumFrequencyHz;    /* validated ActiveQuietZoneConfiguration range */
    double maximumFrequencyHz;
    double maximumPerSourceTonePeakDBFS;
    double maximumAggregateSourcePeakDBFS;
    int32_t bassConditioning;     /* nonzero: condition each band by the measured 2x2 plant */
    double pathChangeToleranceDB; /* the bass path watch gain tolerance (leakage limit is divided by it in shared bands) */
} n60_anc_seat_options;

/* `bands` may be in any order; `results` has room for `bandCount` entries and is written in ascending frequency order.
 * Writes the worst modelled reduction and the lowest coherence. */
int32_t n60_anc_virtual_seat_design(const n60_anc_seat_band *bands, uint32_t bandCount, const n60_anc_seat_options *options,
                                    n60_anc_seat_band_result *results, double *worstReductionDB,
                                    double *minimumCoherence);

/* ---- Causal FIR compiler ---- */
typedef struct n60_anc_fir_options {
    uint32_t structSize;
    double reserveSeconds; /* as above */
    double sampleRate;
    uint32_t tapCount;
    int32_t bassConditioning;
    double pathChangeToleranceDB;
} n60_anc_fir_options;

typedef struct n60_anc_fir_result {
    float leftTaps[N60_ANC_DESIGN_MAX_TAPS];
    float rightTaps[N60_ANC_DESIGN_MAX_TAPS];
    uint32_t tapCount;
    double worstPredictedReductionDB;
    double maximumRelativeFitError;
    double maximumReferenceEchoFraction;
} n60_anc_fir_result;

/* `results` must be the output of n60_anc_virtual_seat_design for the same bands (ascending, same frequencies). */
int32_t n60_anc_causal_fir_compile(const n60_anc_seat_band *bands, const n60_anc_seat_band_result *results,
                                   uint32_t bandCount, const n60_anc_fir_options *options, n60_anc_fir_result *out);

/* ---- HAL clock analysis ---- */
typedef struct n60_anc_clock_observation {
    double hostTimeSeconds;
    double sampleFrame;
} n60_anc_clock_observation;

typedef struct n60_anc_clock_health {
    double measuredInputRateHz;
    double measuredOutputRateHz;
    double relativeDriftPPM;
    double worstInputResidualSeconds;
    double worstOutputResidualSeconds;
    double observationDurationSeconds;
} n60_anc_clock_health;

typedef struct n60_anc_clock_limits {
    uint32_t minimumObservations;       /* 8 */
    double minimumObservationDuration;  /* 2 s */
    double maximumRelativeDriftPPM;     /* 100 */
    double maximumNominalRateErrorPPM;  /* 200 */
    double maximumWorstResidualSeconds; /* 0.0005 */
} n60_anc_clock_limits;
void n60_anc_clock_limits_get(n60_anc_clock_limits *out);

int32_t n60_anc_hal_clock_analyze(double nominalSampleRate, const n60_anc_clock_observation *input, uint32_t inputCount,
                                  const n60_anc_clock_observation *output, uint32_t outputCount,
                                  n60_anc_clock_health *health);

/* ---- Upstream survey ---- */
typedef struct n60_anc_upstream_lead_estimator n60_anc_upstream_lead_estimator;

typedef struct n60_anc_upstream_estimate {
    double leadSeconds;
    double peakCorrelation;
    double resolutionSeconds;
} n60_anc_upstream_estimate;

/* NULL on a bad rate or allocation failure. Control thread only. */
n60_anc_upstream_lead_estimator *n60_anc_upstream_lead_create(double sampleRate);
void n60_anc_upstream_lead_destroy(n60_anc_upstream_lead_estimator *);
/* A lost callback: forget the filter history so no output spans the gap. */
void n60_anc_upstream_lead_mark_discontinuity(n60_anc_upstream_lead_estimator *);
/* Returns 0, or N60_ANC_DESIGN_ERR_ALLOC when a stream cannot grow (the handle then fails closed; see the top note). */
int32_t n60_anc_upstream_lead_ingest(n60_anc_upstream_lead_estimator *, const float *reference, const float *error,
                                     uint32_t frames);
uint32_t n60_anc_upstream_lead_decimation(const n60_anc_upstream_lead_estimator *);
uint32_t n60_anc_upstream_lead_decimated_count(const n60_anc_upstream_lead_estimator *);
/* Copies up to `capacity` decimated samples of each stream; returns the count available. */
uint32_t n60_anc_upstream_lead_decimated(const n60_anc_upstream_lead_estimator *, float *reference, float *error,
                                         uint32_t capacity);
/* 1 and fills `out` when there is enough signal (2 s or more) and energy; 0 otherwise. */
int32_t n60_anc_upstream_lead_estimate(const n60_anc_upstream_lead_estimator *, n60_anc_upstream_estimate *out);

#define N60_ANC_UPSTREAM_SUITABLE 0
#define N60_ANC_UPSTREAM_MOVE_FURTHER_OUT 1
#define N60_ANC_UPSTREAM_LOW_COHERENCE 2
#define N60_ANC_UPSTREAM_NO_COMMON_NOISE 3

typedef struct n60_anc_upstream_survey_band {
    double frequencyHz;
    double coherence;
} n60_anc_upstream_survey_band;

typedef struct n60_anc_upstream_assessment {
    int32_t verdict; /* N60_ANC_UPSTREAM_* */
    double leadSeconds;
    double leadUncertaintySeconds;
    double budgetSeconds;
    double meanCoherence;
    uint32_t bandCount;          /* in-band rows written to bandsOut */
    double predictedReductionDB; /* valid when hasPrediction */
    int32_t hasPrediction;
} n60_anc_upstream_assessment;

/* The coherence bound -10 log10(1 - g^2), capped at 30 dB (Nelson and Elliott, Active Control of Sound, ch. 7). */
double n60_anc_upstream_reduction_bound_db(double coherence);

/* Assesses the upstream position. `estimate` may be NULL. The 25-150 Hz rows of `survey` are copied to `bandsOut` and
 * their coherence bounds to `boundsOut` (both with capacity `surveyCount`). */
void n60_anc_upstream_assess(const n60_anc_upstream_estimate *estimate, const n60_anc_upstream_survey_band *survey,
                             uint32_t surveyCount, double latencySeconds, double flightSeconds, double clockOffsetErrorSeconds,
                             n60_anc_upstream_survey_band *bandsOut, double *boundsOut, n60_anc_upstream_assessment *out);

/* ---- Ambient field analysis (E21 S10b, version 2) ----------------------------------------------------------------
 * Passive, offline estimator: removes the modelled playback from a microphone window (bounded alignment search, bounded
 * least-squares gain, segment-stability confidence) and reports the residual's level, band spectrum, tones, stationarity,
 * periodicity and character. It never generates cancellation audio and runs on a worker thread only. Maths is the former
 * Swift `AmbientFieldAnalyzer`, in double precision on the offline FFT (n60::fft::offline), so results agree with the Swift
 * float vDSP path to within float rounding. Allocates, never throws, deterministic. */

#define N60_AMBIENT_MAX_BANDS 256u

#define N60_AMBIENT_ERR_SAMPLE_RATE (-40)
#define N60_AMBIENT_ERR_INSUFFICIENT (-41)
#define N60_AMBIENT_ERR_LENGTH_MISMATCH (-42)
#define N60_AMBIENT_ERR_NONFINITE_MICROPHONE (-43)
#define N60_AMBIENT_ERR_NONFINITE_PLAYBACK (-44)
#define N60_AMBIENT_ERR_ACOUSTIC_MODEL (-45)
#define N60_AMBIENT_ERR_CONFIGURATION (-46)
#define N60_AMBIENT_ERR_TRANSFORM_TOO_LARGE (-47)

#define N60_AMBIENT_MODE_MICROPHONE_ONLY 0
#define N60_AMBIENT_MODE_MODELED_SUBTRACTION 1
#define N60_AMBIENT_MODE_MODEL_UNAVAILABLE 2

#define N60_AMBIENT_CHARACTER_QUIET 0
#define N60_AMBIENT_CHARACTER_BROADBAND 1
#define N60_AMBIENT_CHARACTER_TONAL 2
#define N60_AMBIENT_CHARACTER_TONAL_PERIODIC 3
#define N60_AMBIENT_CHARACTER_NONSTATIONARY 4
#define N60_AMBIENT_CHARACTER_MIXED 5

typedef struct n60_ambient_config {
    uint32_t structSize; /* sizeof(n60_ambient_config) */
    int32_t minimumAnalysisFrames;
    int32_t maximumAnalysisFrames;
    int32_t maximumImpulseTaps;
    int32_t spectrumBandCount;
    int32_t segmentCount;
    double minimumFrequencyHz;
    double maximumFrequencyHz;
    double lowFrequencyUpperHz;
    double tonalSearchUpperHz;
    double minimumTonalProminenceDB;
    int32_t maximumTonalComponents;
    double negligiblePlaybackDBFS;
    double maximumPlaybackAlignmentSeconds;
    double alignmentSearchRateHz;
} n60_ambient_config;

/* The production configuration (the Swift `AmbientAnalysisConfiguration.production` values). */
void n60_ambient_config_default(n60_ambient_config *out);

typedef struct n60_ambient_source {
    const float *samples;         /* same length as the microphone */
    const float *impulse;         /* NULL when the acoustic path is unknown */
    uint32_t impulseCount;
} n60_ambient_source;

typedef struct n60_ambient_band {
    double lowerFrequencyHz;
    double centerFrequencyHz;
    double upperFrequencyHz;
    double levelDBFS;
} n60_ambient_band;

typedef struct n60_ambient_tone {
    double frequencyHz;
    double levelDBFS;
    double prominenceDB;
    double phaseRadians;
} n60_ambient_tone;

typedef struct n60_ambient_result {
    uint32_t analyzedFrames;
    int32_t separationMode;      /* N60_AMBIENT_MODE_* */
    double separationConfidence;
    int32_t hasPredictionGain;
    double predictionGain;
    double microphoneLevelDBFS;
    int32_t hasPredictedLevel;
    double predictedPlaybackLevelDBFS;
    double ambientLevelDBFS;
    double stationarityScore;
    double periodicityScore;
    int32_t hasPeriodicFrequency;
    double periodicFrequencyHz;
    double lowFrequencyEnergyFraction;
    double cancellationCandidateScore;
    int32_t character;           /* N60_AMBIENT_CHARACTER_* */
    uint32_t spectrumCount;      /* rows written to spectrumOut */
    uint32_t tonalCount;         /* rows written to tonesOut */
    int32_t hasAlignment;
    int32_t alignmentLagFrames;
    double alignmentConfidence;
    int32_t hasModeledSpectrum;  /* modeledSpectrumOut written (spectrumCount rows) */
} n60_ambient_result;

/* Frames the analysis will use for `microphoneCount` samples: min(count, maximumAnalysisFrames). */
uint32_t n60_ambient_window_frames(const n60_ambient_config *config, uint32_t microphoneCount);

/* Analyses the last window_frames samples of `microphone` and of each source. Capacities: `residualOut` and
 * `spectrumOut`/`modeledSpectrumOut` at least n60_ambient_window_frames and config.spectrumBandCount rows; `tonesOut` at
 * `toneCapacity` rows (the tone count is min(config.maximumTonalComponents, toneCapacity)). Returns N60_ANC_DESIGN_OK or
 * an N60_AMBIENT_ERR_* / N60_ANC_DESIGN_ERR_* code, and leaves `result` untouched on error. */
int32_t n60_ambient_analyze(const n60_ambient_config *config, const float *microphone, uint32_t microphoneCount,
                            const n60_ambient_source *sources, uint32_t sourceCount, double sampleRate,
                            n60_ambient_result *result, n60_ambient_band *spectrumOut, n60_ambient_band *modeledSpectrumOut,
                            n60_ambient_tone *tonesOut, uint32_t toneCapacity, float *residualOut);

/* ---- Quiet Zone tonal maths (E21 S15 part 3e, version 3) -----------------------------------------------------------
 * The maths behind ActiveQuietZone.swift, ActiveQuietZoneSpatial.swift, ActiveQuietZoneSpatialSurvey.swift and
 * QuietZoneNoiseSurvey.swift, moved unchanged (same operation order, no floating-point contraction; results match the
 * Swift they replace to the last bit or within 1e-12 relative where the optimiser folds pow or sin/cos). Swift keeps
 * the input checks, the error mapping and the value types.
 * Control plane only: stateless, no allocation, no reset; never called from an audio callback, and nothing here arms,
 * enables or authorises a live path (every output is a plan, a prediction or a survey figure). Rates: any finite positive
 * sample rate (the eight standard rates are tested). Channels: two secondary sources (L, R), one or more error points. */

/* Complex helpers of the Swift ActiveQuietZoneComplex value type. */
double n60_anc_complex_abs(n60_anc_complex z);                     /* hypot(re, im) */
double n60_anc_complex_arg(n60_anc_complex z);                     /* atan2(im, re) */
double n60_anc_complex_db(n60_anc_complex z);                      /* 20 log10(max(|z|, 1e-15)) */
n60_anc_complex n60_anc_complex_add(n60_anc_complex a, n60_anc_complex b);
n60_anc_complex n60_anc_complex_sub(n60_anc_complex a, n60_anc_complex b);
n60_anc_complex n60_anc_complex_mul(n60_anc_complex a, n60_anc_complex b);
n60_anc_complex n60_anc_complex_scale(n60_anc_complex a, double s);
n60_anc_complex n60_anc_complex_div_real(n60_anc_complex a, double s);
/* a / b; NaN + jNaN when |b|^2 is not finite or not above 1e-24. */
n60_anc_complex n60_anc_complex_div(n60_anc_complex a, n60_anc_complex b);
/* z / |z|; returns 0 and leaves *out untouched when |z| is not finite or not above 1e-12. */
int32_t n60_anc_complex_unit(n60_anc_complex z, n60_anc_complex *out);
/* z scaled down to magnitude `maximum` when |z| exceeds it (finite, non-negative maximum); otherwise z. */
n60_anc_complex n60_anc_complex_limit(n60_anc_complex z, double maximum);
/* pow(10, dB / 20). */
double n60_anc_db_to_linear(double db);

/* Result codes of the tonal planner (Swift maps each to its ActiveQuietZoneError / ActiveQuietZoneSpatialError). */
#define N60_AQZ_ERR_DISTURBANCE (-40) /* invalid or too small disturbance, or no unit phase */
#define N60_AQZ_ERR_HEADROOM (-41)    /* no injection headroom */
#define N60_AQZ_ERR_PATH (-42)        /* unusable secondary path (or spatial plant) */
#define N60_AQZ_ERR_NONFINITE (-43)   /* non-finite solution */
#define N60_AQZ_ERR_BENEFIT (-44)     /* spatial: no non-regressing scale meets the minimum benefit */
#define N60_AQZ_ERR_SIGNAL (-45)      /* non-finite DFT result, tiny window sum or no interior power peak */

/* H(e^jw) of a FIR at one frequency: sum h[n] e^{-jwn}, w = 2 pi f / rate. Returns N60_ANC_DESIGN_OK, or
 * N60_AQZ_ERR_SIGNAL when the sum is not finite. The caller validates rate, frequency and taps. */
int32_t n60_aqz_fir_bin(const float *impulse, uint32_t count, double frequencyHz, double sampleRate, n60_anc_complex *out);
/* Hann-weighted exact-frequency peak phasor (a real A cos(wn + phi) returns about A e^{j phi}), scaled by 2 / sum(w).
 * Returns OK or N60_AQZ_ERR_SIGNAL (window sum not above 1e-12 or non-finite result). */
int32_t n60_aqz_tone_phasor(const float *samples, uint32_t count, double frequencyHz, double sampleRate,
                            n60_anc_complex *out);
/* Phase basis of the realtime oscillator: unit(observed / scheduled). N60_AQZ_ERR_DISTURBANCE when either input is
 * non-finite or not above 1e-8, or the ratio has no unit phase. */
int32_t n60_aqz_phase_basis(n60_anc_complex observed, n60_anc_complex scheduled, n60_anc_complex *out);
/* phasor * conj(unit(basis)). N60_AQZ_ERR_DISTURBANCE without a unit basis, N60_AQZ_ERR_NONFINITE on a non-finite
 * result. */
int32_t n60_aqz_runtime_coefficient(n60_anc_complex phasor, n60_anc_complex basis, n60_anc_complex *out);
/* 1 when every |left[i]| and |right[i]| is within the per-tone peak and each channel's sum of magnitudes within the
 * aggregate peak (dBFS limits, 1e-9 tolerance); else 0. A null pointer with count > 0 returns 0. */
int32_t n60_aqz_tones_within_limits(const n60_anc_complex *left, const n60_anc_complex *right, uint32_t count,
                                    double perTonePeakDBFS, double aggregatePeakDBFS);
/* max(sum |left[i]|, sum |right[i]|); a null channel sums to 0. */
double n60_aqz_maximum_source_magnitude(const n60_anc_complex *left, const n60_anc_complex *right, uint32_t count);
/* min(max(1 - 10^(min(headroom + recovery, 0) / 20), 0), 10^(aggregate / 20)). */
double n60_aqz_available_injection_peak(double headroomAttenuationDB, double ambientLevelRecoveryDB,
                                        double aggregatePeakDBFS);

typedef struct n60_aqz_stereo_input {
    n60_anc_complex disturbance;
    n60_anc_complex leftPath;
    n60_anc_complex rightPath;
    double availableInjectionPeak;
    double perTonePeakDBFS;
    double aggregatePeakDBFS;
    double regularization;
    double targetReductionDB;
    int32_t bassMode;   /* N60_ANC_BASS_* */
    double lambdaScale; /* TIKHONOV: the Tikhonov scale (raised to at least 1) */
} n60_aqz_stereo_input;

typedef struct n60_aqz_stereo_result {
    n60_anc_complex left;
    n60_anc_complex right;
    n60_anc_complex predictedResidual;
    double safetyScale; /* headroom scale x target scale, in (0, 1] */
    double predictedReductionDB;
    double availableInjectionPeak; /* the aggregate maximum actually used */
} n60_aqz_stereo_result;

/* Single-error-point, two-source regularised least-energy inverse: minimise |d + H_L w_L + H_R w_R|^2 + lambda ||w||^2
 * (COMMON: one weight into both), held to the per-tone and aggregate peaks, then scaled back (48-step bisection) to the
 * smallest injection that reaches targetReductionDB. Returns OK or N60_AQZ_ERR_DISTURBANCE, _HEADROOM, _PATH, _NONFINITE
 * (same order of checks as the Swift planner). */
int32_t n60_aqz_solve_stereo(const n60_aqz_stereo_input *input, n60_aqz_stereo_result *out);

typedef struct n60_aqz_spatial_seat {
    double weight;
    n60_anc_complex disturbance; /* live anchor x the seat's ratio to the anchor */
    n60_anc_complex left;
    n60_anc_complex right;
} n60_aqz_spatial_seat;

typedef struct n60_aqz_spatial_options {
    double regularization;
    int32_t bassMode;   /* N60_ANC_BASS_* */
    double lambdaScale; /* TIKHONOV only */
    double perTonePeakDBFS;
    double aggregatePeakDBFS;
    double availableInjectionPeak;
    double maximumSeatRegressionDB;
    double minimumWeightedReductionDB;
    double targetReductionDB;
} n60_aqz_spatial_options;

typedef struct n60_aqz_spatial_result {
    n60_anc_complex left;
    n60_anc_complex right;
    double weightedReductionDB;
    double worstSeatReductionDB;
    double appliedScale;
} n60_aqz_spatial_result;

/* Weighted two-source, N-error-point regularised complex least squares with the hard output limits and the per-seat
 * regression gate (a 1/100-step scale search). seatReductionDB, seatBeforeMagnitude and seatAfterMagnitude (count rows
 * each) receive the chosen per-seat predictions. Returns OK or N60_AQZ_ERR_PATH (unusable plant), _HEADROOM, _BENEFIT,
 * N60_ANC_DESIGN_ERR_ARGUMENT (no seats or NULL pointers). */
int32_t n60_aqz_spatial_solve(const n60_aqz_spatial_seat *seats, uint32_t count, const n60_aqz_spatial_options *options,
                              n60_aqz_spatial_result *out, double *seatReductionDB, double *seatBeforeMagnitude,
                              double *seatAfterMagnitude);

/* Sub-bin refinement of a strong isolated tone near coarseHz: a 61-point Hann single-bin power scan over
 * +-max(0.9, rate / count) Hz on every max(1, count / 4096)th sample, then a parabolic peak. N60_AQZ_ERR_SIGNAL when the
 * peak is at an edge or its power is not finite or not above 1e-12. The caller validates the inputs. */
int32_t n60_aqz_refine_tone_hz(const float *samples, uint32_t count, double sampleRate, double coarseHz, double *outHz);
/* A window phasor moved to the shared microphone clock: local x e^{j fmod(-2 pi f (firstSample / rate), 2 pi)}. */
n60_anc_complex n60_aqz_shared_clock_phasor(n60_anc_complex local, double frequencyHz, uint64_t firstSampleIndex,
                                            double sampleRate);

typedef struct n60_aqz_phasor_pair {
    double angleRadians; /* |arg(unit(b) conj(unit(a)))| */
    double variationDB;  /* |20 log10(|a| / |b|)| */
    double coherence;    /* max(0, 1 - angle / 2) */
    n60_anc_complex average; /* (a + b) / 2 */
} n60_aqz_phasor_pair;
/* Repeated-window statistics of one position. N60_AQZ_ERR_DISTURBANCE when either phasor has no unit phase. */
int32_t n60_aqz_phasor_pair_stats(n60_anc_complex a, n60_anc_complex b, n60_aqz_phasor_pair *out);

typedef struct n60_aqz_anchor_closure {
    double closureRadians;   /* |arg(unit(return average) conj(unit(start0 + start1)))| */
    double amplitudeDriftDB; /* |20 log10(|return average| / max(|start0 + start1| / 2, 1e-12))| */
    double closureCoherence; /* 1 - closure / 2 */
} n60_aqz_anchor_closure;
/* Anchor-revisit closure. N60_AQZ_ERR_DISTURBANCE when the start sum or the return average has no unit phase. */
int32_t n60_aqz_anchor_closure_stats(n60_anc_complex start0, n60_anc_complex start1, n60_anc_complex return0,
                                     n60_anc_complex return1, n60_aqz_anchor_closure *out);

/* Noise survey (E4 S28): estimates from public material only, never ISO 532 or DIN 45680 values. */
double n60_aqz_a_weighting_db(double frequencyHz);       /* IEC 61672 analogue A response, -200 at f <= 0 */
double n60_aqz_c_weighting_db(double frequencyHz);       /* IEC 61672 analogue C response, -200 at f <= 0 */
double n60_aqz_bark(double frequencyHz);                 /* Zwicker and Terhardt critical-band rate */
double n60_aqz_threshold_in_quiet_db(double frequencyHz); /* Terhardt, f clamped to at least 20 Hz */
double n60_aqz_bark_to_hz(double bark);                  /* 40-step bisection on 20 Hz to 20 kHz */
/* Stationary Zwicker-style loudness in sone of third-octave levels (dB SPL); bands with f <= 0 or a non-finite level
 * are skipped. Calibrated so a 1 kHz band at 40 dB reads about 1 sone. A null pointer with count > 0 returns 0. */
double n60_aqz_loudness_sone(const double *centerHz, const double *levelDB, uint32_t count);
/* Power sum of the bands in dB(A) or dB(C) (weighting 0 = A, 1 = C); -200 when the power is not positive or a pointer
 * is null with count > 0. */
double n60_aqz_weighted_level_db(const double *centerHz, const double *levelDB, uint32_t count, int32_t weighting);

#define N60_AQZ_NOISE_CANCELLABLE_TONAL 0
#define N60_AQZ_NOISE_NEEDS_REFERENCE 1
#define N60_AQZ_NOISE_ABOVE_ENVELOPE 2
#define N60_AQZ_NOISE_NEGLIGIBLE 3
/* The noise survey envelope (docs/ANC_QUALIFICATION.md section 1; E21 S15 part 3j, G114): one source for the core
 * classifier and the Swift card. */
#define N60_AQZ_NOISE_LOWEST_HZ 20.0
#define N60_AQZ_NOISE_HIGHEST_HZ 150.0
#define N60_AQZ_NOISE_MIN_EXCESS_DB 6.0
#define N60_AQZ_NOISE_MAX_STEADY_SPREAD_DB 2.0
#define N60_AQZ_NOISE_MAX_TONAL_REDUCTION_DB 25.0
typedef struct n60_aqz_noise_band_result {
    int32_t noiseClass;          /* N60_AQZ_NOISE_* */
    double predictedReductionDB; /* >= 0 */
    int32_t suggestMasking;      /* above the envelope and 6 dB over the threshold in quiet */
} n60_aqz_noise_band_result;
/* Classifies one survey band (20-150 Hz envelope, 6 dB excess, 2 dB steadiness) and predicts its reduction (tonal:
 * the excess capped at 25 dB; reference: the coherence bound capped at the excess when hasCoherence). */
void n60_aqz_noise_band(double centerHz, double levelDB, double spreadDB, double floorDB, int32_t hasCoherence,
                        double coherence, n60_aqz_noise_band_result *out); /* null out: no-op */

#ifdef __cplusplus
}
#endif

#endif
