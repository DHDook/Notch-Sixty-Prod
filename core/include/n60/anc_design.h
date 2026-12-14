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

#define N60_ANC_DESIGN_ABI_VERSION 5u /* 2: ambient field analysis (E21 S10b); 3: Quiet Zone tonal maths (E21 S15 part 3e);
                                         4: Quiet Zone and feed-forward shell maths (E21 S15 part 3l);
                                         5: zone and virtual-design dB ratios, bass-mode thresholds, the path-band grid
                                            and the head-weight neighbour cap (E21 S15 part 3p) */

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

/* The classification edges (version 5 names them; the values are the version 1 ones): up to TIKHONOV_START_DB the
 * plant is free, up to COMMON_START_DB it is Tikhonov-damped with a lambda scale rising linearly from 1 to
 * MAX_LAMBDA_SCALE, above it (or non-finite or negative) it is common mode. */
#define N60_ANC_BASS_TIKHONOV_START_DB 10.0
#define N60_ANC_BASS_COMMON_START_DB 20.0
#define N60_ANC_BASS_MAX_LAMBDA_SCALE 10.0

/* Condition number in dB of [[a, b], [c, d]] (rows: error points, columns: L and R); infinity when singular. */
double n60_anc_bass_condition_db(n60_anc_complex a, n60_anc_complex b, n60_anc_complex c, n60_anc_complex d);
/* Classifies a condition number with the N60_ANC_BASS_* edges above: returns a N60_ANC_BASS_* mode and writes the
 * Tikhonov scale (1 unless TIKHONOV). Same as n60_anc_bass_mode_thresholds with those three macros. */
int32_t n60_anc_bass_mode(double conditionDB, double *lambdaScale);
/* Version 5 (E21 S15 part 3p): the same classification with caller-supplied edges (the Swift BassPlantConditioning
 * constants). commonModeStartDB must exceed tikhonovStartDB (both finite, tikhonovStartDB >= 0) and maximumLambdaScale
 * must be finite and >= 1; otherwise the plant reads as common mode (the most conservative mode) and the scale is 1. */
int32_t n60_anc_bass_mode_thresholds(double conditionDB, double tikhonovStartDB, double commonModeStartDB,
                                     double maximumLambdaScale, double *lambdaScale);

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

/* ==== Version 4 (E21 S15 part 3l, G117, G123): Quiet Zone, feed-forward and protection shell maths ====
 * Moved unchanged from the Swift control plane (FeedForwardEchoModel, FeedForwardLiveEchoFeed, FeedForwardDriveAligner,
 * FeedForwardLiveWeightsFeed, QuietZoneFeedForwardProbe, QuietZoneBenchLoopback, QuietZone/CombinedPathBandAnalysis,
 * QuietZone/SubActuatorMultibus, QuietZone/SubSweepAnalysis, QuietZone/SubPathMeasurement, QuietZone/BassPlantConditioning,
 * QuietZoneFeedForwardDesignSurvey, QuietZoneFeedForwardShadowSeed and Plan, QuietZoneVirtualMicrophone,
 * QuietZoneNoiseSurvey, QuietZoneHeadPosition, QuietZonePhysicalLatencyBudget, ExcursionCap, AdaptiveTonalLiveWorker,
 * the shadow readouts and the microphone signal check). Same operation order, no floating-point contraction.
 * Control plane only: stateless (the caller owns every state value), never called from an audio callback, no locks.
 * n60_anc_probe_onset, n60_anc_noise_floors and n60_anc_excursion_lower_limit_hz allocate one nothrow scratch array (the stable sort may take its own temporary buffer and falls back to in place)
 * (N60_ANC_DESIGN_ERR_ALLOC or "unusable" when it fails); nothing else allocates. Nothing here arms, enables, authorises or changes a
 * live path: every output is a measurement figure, a plan input or a readout, exactly as the Swift it replaces; the
 * safety checks (microphone health, excursion caps, thermal hold) return the same verdicts. Rates: any finite positive
 * rate (the eight standard rates are tested). Channels: mono impulse responses, two sources (L, R). */

#define N60_ANC_ERR_SILENT (-50)     /* no usable onset, energy or peak */
#define N60_ANC_ERR_DELAY (-51)      /* bulk delay over the limit */
#define N60_ANC_ERR_QUALITY (-52)    /* correlation, onset or pre-event noise not usable */

/* Scalar readouts. */
double n60_anc_amplitude_db_floor(double amplitude, double floor); /* 20 log10(max(amplitude, floor)) */
double n60_anc_power_db_floor(double power, double floor);         /* 10 log10(max(power, floor)) */
double n60_anc_power_ratio_db(double numerator, double denominator); /* 10 log10(numerator / denominator) */
double n60_anc_reduction_db(double before, double after);          /* 20 log10(before / max(after, 1e-15)) */
double n60_anc_phase_degrees(double re, double im);                 /* atan2(im, re) x 180 / pi */
/* |a - b| in degrees wrapped to at most 180. */
double n60_anc_phase_step_degrees(double a, double b);
/* 1 when two path phasors agree within toleranceDB and toleranceDegrees (magnitudes under 1e-9 compare within 1e-6). */
int32_t n60_anc_phasors_close(n60_anc_complex a, n60_anc_complex b, double toleranceDB, double toleranceDegrees);
/* Mean power in dB: 10 log10(power) when power > 0, else -infinity. */
double n60_anc_mean_power_db(double power);
/* 1 - exp(-dt / tau): one-pole smoothing coefficient for an elapsed time. */
double n60_anc_smoothing_alpha(double dt, double tau);

/* Feed-forward echo model. Ragged repeats are concatenated in data with one length per repeat. */
double n60_anc_l1(const float *x, uint32_t count);                                 /* sum |x| in double */
double n60_anc_upper_l1(const float *taps, const float *bound, uint32_t count);   /* sum |taps| + bound */
/* First index with |x| >= fraction x peak (float maths); -1 when the peak is zero or not finite. */
int32_t n60_anc_onset_index(const float *x, uint32_t count, float fraction);

typedef struct n60_anc_echo_side_result {
    int32_t bulkDelay;   /* frames at the decimated rate */
    uint32_t tapCount;   /* taps and bound written */
    double deviation;    /* sum of the largest repeat deviation over sum |mean| (0 for one repeat) */
} n60_anc_echo_side_result;
/* Mean of the repeats over the shortest length, the onset (onsetFraction of the peak) less marginFrames, the tail
 * (tailFraction of the peak) and the per-tap bound (largest deviation + sigmaMultiplier x the largest pre-arrival RMS).
 * taps and bound need maximumTaps entries. Returns OK, N60_ANC_ERR_SILENT or N60_ANC_ERR_DELAY (bulk > maximumBulk). */
int32_t n60_anc_echo_side(const float *data, const uint32_t *lengths, uint32_t repeats, float onsetFraction,
                          float tailFraction, int32_t marginFrames, uint32_t maximumTaps, int32_t maximumBulk,
                          double sigmaMultiplier, float *taps, float *bound, n60_anc_echo_side_result *out);
/* H(f) = sum h[n] e^{-j 2 pi f n / rate} by phasor recurrence, re-anchored every 4,096 samples. */
n60_anc_complex n60_anc_impulse_response_at(const float *impulse, uint32_t count, double frequencyHz, double sampleRate);
/* Direct H(f) of double taps, one cos and sin per tap (the causal FIR compiler's response). */
n60_anc_complex n60_anc_fir_response_direct(const double *taps, uint32_t count, double frequencyHz, double sampleRate);
/* Repeat coherence: per frequency |sum H_i|^2 / (N sum |H_i|^2), minimum over the bands with energy above 1e-6 of the
 * strongest. 0 with no band. */
double n60_anc_repeat_coherence(const float *data, const uint32_t *lengths, uint32_t repeats,
                                const double *frequenciesHz, uint32_t frequencyCount, double sampleRate);
/* Output length of the windowed-sinc echo resample: min(maximumTaps, max(1, round(count / ratio))). */
uint32_t n60_anc_echo_resample_count(uint32_t count, double ratio, uint32_t maximumTaps);
/* Hann-windowed sinc (half width 8) resample by ratio (source samples per output sample), scaled by ratio. */
void n60_anc_echo_resample(const float *taps, uint32_t count, double ratio, float *out, uint32_t outCount);
/* sum (a - b)^2 in float over `count` values of a (b NULL reads 0). A non-NULL b shorter than a (bCount < count) is a
 * caller error and returns NaN instead of reading past b. */
float n60_anc_change_energy(const float *a, uint32_t count, const float *b, uint32_t bCount);

/* Least-squares line of y against x relative to the first point. Returns OK, or N60_ANC_ERR_SILENT when the fit is
 * degenerate (denominator or slope not positive and finite). intercept is relative to (x[0], y[0]). */
int32_t n60_anc_line_fit(const double *x, const double *y, uint32_t count, double *slope, double *intercept,
                         double *worstResidual);
/* (measured / nominal - 1) x 1e6 with measured = (1 / driveSlope) / (1 / micSlope); 0 ratio when driveSlope is 0. */
double n60_anc_clock_drift_ppm(double driveSlope, double micSlope, double driveRate, double micRate);

/* Probe onset: the first offset whose normalised correlation reaches max(minimum, 0.9 best), its event RMS against the
 * pre-event RMS (at least 64 frames). Returns OK, N60_ANC_ERR_QUALITY or N60_ANC_DESIGN_ERR_ALLOC (scratch allocation failed). */
typedef struct n60_anc_probe_result {
    int32_t onset;
    double bestScore;
    double snrDB;
} n60_anc_probe_result;
int32_t n60_anc_probe_onset(const float *probe, uint32_t probeCount, const float *recorded, uint32_t recordedCount,
                            double minimumCorrelation, n60_anc_probe_result *out);
/* Bench loopback: the best normalised correlation, the best at least one window away, and the power SNR before the
 * best index (NaN when bestIndex < 1). Returns OK or N60_ANC_ERR_SILENT (stimulus energy not above 0.01). */
typedef struct n60_anc_loopback_result {
    int32_t bestIndex;
    double bestScore;
    double secondScore;
    double snrDB;
} n60_anc_loopback_result;
int32_t n60_anc_loopback_correlate(const float *stimulus, uint32_t stimulusCount, const float *recorded,
                                   uint32_t recordedCount, n60_anc_loopback_result *out);
/* Upper median (sorted[count / 2]) and the largest |value - median|. values is sorted in place. 0 with none. */
double n60_anc_upper_median_spread(double *values, uint32_t count, double *spread);

/* Combined path bands: third-octave centres 20-505 Hz, nine frequencies per band, mean magnitude and power-weighted
 * group delay (NaN when the band is 50 dB under the strongest). Returns the band count written (at most capacity). */
#define N60_ANC_PATH_BAND_FREQUENCIES 9u
#define N60_ANC_PATH_SILENCE_FLOOR_DB (-50.0)
#define N60_ANC_PATH_BAND_CAPACITY 16u
typedef struct n60_anc_path_band {
    double centerHz;
    double lowHz;
    double highHz;
    double gain;
    double delaySeconds; /* NaN: no usable delay */
} n60_anc_path_band;
uint32_t n60_anc_combined_path_bands(const float *impulse, uint32_t count, double sampleRate, n60_anc_path_band *out,
                                     uint32_t capacity);
/* Version 5 (E21 S15 part 3p): the band centres n60_anc_combined_path_bands walks, 20 x 10^(k / 10) for k = 0..28
 * kept while at most 505 Hz (15 centres, 20 Hz to about 502 Hz). Writes at most `capacity` (out may be NULL with
 * capacity 0) and returns the full count. */
uint32_t n60_anc_path_band_centres(double *out, uint32_t capacity);
/* Block-average decimation; returns count / factor values (copies when factor <= 1). */
uint32_t n60_anc_boxcar_decimate(const float *x, uint32_t count, uint32_t factor, float *out);
/* |X(f)|^2 of a Hann-windowed signal. */
double n60_anc_hann_power(const float *x, uint32_t count, double frequencyHz, double sampleRate);
/* Rendered / dry over nine frequencies across [lowHz, highHz]: the mean magnitude and the power-weighted phase-slope
 * delay (NaN when no weight). Returns OK or N60_ANC_ERR_SILENT when a dry bin has no energy. */
int32_t n60_anc_band_transfer(const float *dry, const float *rendered, uint32_t count, double lowHz, double highHz,
                              double sampleRate, double *gain, double *delaySeconds);
/* Exponential sweep with a linear fade: length = int(sweepSeconds x rate) + int(tailSeconds x rate). */
uint32_t n60_anc_log_sweep_length(double sampleRate, double sweepSeconds, double tailSeconds);
void n60_anc_log_sweep(double sampleRate, double startHz, double endHz, double sweepSeconds, double fadeSeconds,
                       double peak, float *out, uint32_t count);
/* Element-wise mean of ragged repeats in float (longest length; out needs it). Returns the length written. */
uint32_t n60_anc_ragged_mean(const float *data, const uint32_t *lengths, uint32_t repeats, float *out);
/* out = a + b zero-padded to the longer length; returns that length. */
uint32_t n60_anc_padded_sum(const float *a, uint32_t aCount, const float *b, uint32_t bCount, float *out);

/* Condition number in dB of an N x 2 plant from its Gram matrix; infinity for fewer than two rows or a singular plant. */
double n60_anc_bass_condition_gram_db(const n60_anc_complex *left, const n60_anc_complex *right, uint32_t count);
/* s x e^{j 2 pi f bulk / rate}. */
n60_anc_complex n60_anc_advance_phasor(n60_anc_complex s, double frequencyHz, int32_t bulkDelay, double sampleRate);
/* Complex mean and relative scatter (RMS deviation over |mean|). Returns OK or N60_ANC_ERR_SILENT when |mean| <= 1e-12. */
int32_t n60_anc_complex_mean_scatter(const n60_anc_complex *values, uint32_t count, n60_anc_complex *mean,
                                     double *scatter);
/* Noise survey: mean and population standard deviation. */
void n60_anc_mean_spread(const double *values, uint32_t count, double *mean, double *spread);
/* Per band (sorted by frequency): min(upper median of the other bands' means within an octave, own mean). */
/* Returns OK, N60_ANC_DESIGN_ERR_ARGUMENT or N60_ANC_DESIGN_ERR_ALLOC (scratch allocation failed; floorOut is not
 * written: the caller must treat the survey as unusable, never as a floor equal to the mean). */
int32_t n60_anc_noise_floors(const double *frequencyHz, const double *mean, uint32_t count, double *floorOut);
/* Head interpolation: inverse-square weights over the nearest `neighbours` points within trustRadius (stable by index).
 * positions are x, y, z triples. Returns the number of weights (0: none in range); a point under 1e-6 m returns one.
 * `neighbours` is capped at N60_ANC_HEAD_MAX_NEIGHBOURS (a fixed stack array, so the call never allocates): a larger
 * request uses the nearest 8 and indices and weights need at most min(neighbours, count, 8) entries. */
#define N60_ANC_HEAD_MAX_NEIGHBOURS 8u
uint32_t n60_anc_head_weights(const double *positions, uint32_t count, double x, double y, double z,
                              double trustRadius, uint32_t neighbours, uint32_t *indices, double *weights);
/* Euclidean distance of two points. */
double n60_anc_distance3(double ax, double ay, double az, double bx, double by, double bz);
/* Camera frame to room frame: the camera at (x, y, z) looks along room direction yaw; out is the room x, y, z. */
void n60_anc_head_room_position(double x, double y, double z, double yawRadians, double cameraX, double cameraY,
                                double cameraZ, double out[3]);
/* Stage sums: out[0] latency, out[1] upper bound minus latency, out[2] jitter, out[3] sigma, out[4] the path upper
 * bound out[0] + out[1] + out[2] + 3 out[3]. */
void n60_anc_latency_sums(const double *latency, const double *upper, const double *jitter, const double *sigma,
                          uint32_t count, double out[5]);

#ifdef N60_CORE_TEST_HOOKS
/* Test hook, compiled only into the core test targets (never a product build): the nth scratch allocation of the next
 * shell-maths calls (probe onset, noise floors, excursion lower limit) fails (1 = the next one); 0 clears. */
void n60_anc_design_test_fail_alloc(uint32_t nth);
#endif

/* ==== Version 5 (E21 S15 part 3p, G117): Quiet Zone zone and virtual-design readouts ====
 * Control plane only, stateless, never allocates. */

/* 20 log10(max(numerator, floor) / max(denominator, floor)): the level of one magnitude against another with both
 * floored (QuietZoneZones' other-point increase and zone reduction, QuietZoneVirtualDesign's monitor, seat and ear
 * changes, all with floor 1e-15). NaN inputs propagate (Swift max order: max(NaN, floor) is NaN). */
double n60_anc_amplitude_ratio_db(double numerator, double denominator, double floor);

/* Excursion protection (G123). The -10 dB point under the 200-1000 Hz mean (log-frequency interpolation). Returns 1
 * and writes *hz, 0 when unusable, or -1 when the scratch allocation failed (the caller must then take the most
 * conservative limit, never a looser one). */
int32_t n60_anc_excursion_lower_limit_hz(const double *frequenciesHz, const double *magnitudeDB, uint32_t count,
                                         double *hz);
/* One side of the cap curve: max(floor, passband - slope x max(0, log2(ratio))); ratio is f / (2 x crossover) for the
 * sub and mainLowerLimit / f for the mains. */
double n60_anc_excursion_slope_cap_dbfs(double ratio, double passbandDBFS, double slopeDBPerOctave, double floorDBFS);
/* The excursion cap curve at one frequency (subCrossoverHz NaN: no sub); tracked takes the lowest over +-track. */
double n60_anc_excursion_cap_dbfs(double frequencyHz, double mainLowerLimitHz, double subCrossoverHz,
                                  double passbandDBFS, double slopeDBPerOctave, double floorDBFS);
double n60_anc_excursion_tracked_cap_dbfs(double frequencyHz, double mainLowerLimitHz, double subCrossoverHz,
                                          double passbandDBFS, double slopeDBPerOctave, double floorDBFS,
                                          double trackFraction);
/* One step of a running mean power: mean + alpha (peak^2 / 2 - mean), alpha = 1 - exp(-dt / tau). */
double n60_anc_thermal_mean(double meanPower, double dt, double tau, double peakLinear);
/* Lowers a float complex gain to magnitude limit (only lowers). */
void n60_anc_limit_gain(float *re, float *im, float limit);

/* Tonal worker. Reconstructed anti-noise sum_k Re(W_k e^{j phase_k}) per sample; phases advance and wrap at 2 pi.
 * weights are interleaved float re, im (toneCount pairs). */
void n60_anc_tonal_synth(const float *weights, const double *frequencyHz, uint32_t toneCount, double sampleRate,
                         double *phases, float *out, uint32_t count);
/* W x reference / path in float complex (keeps the predicted anti-noise when the path is re-identified). Returns 0 and
 * leaves out unwritten when |path| (float hypot) is not above 1e-9, else 1. */
int32_t n60_anc_reseed_weight(const float weight[2], const float reference[2], const float path[2], float out[2]);

/* Microphone signal check of one block. */
#define N60_ANC_MIC_OK 0
#define N60_ANC_MIC_NON_FINITE 1
#define N60_ANC_MIC_FROZEN 2
#define N60_ANC_MIC_CLIPPED 3
#define N60_ANC_MIC_DC_OFFSET 4
int32_t n60_anc_microphone_check(const float *frames, uint32_t count, float clipMagnitude, double clippedFraction,
                                 double offsetLimit);

#ifdef __cplusplus
}
#endif

#endif
