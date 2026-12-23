#include "n60/dynamics_config.h"

#include <cmath>
#include <stddef.h>
#include <string.h>

// Unqualified C math names, as the C original used them (portable across libc++ and libstdc++).
using std::isfinite;
using std::fabs;
using std::floor;
using std::exp;
using std::sin;
using std::cos;
using std::pow;
using std::atan2;
using std::hypot;
using std::sqrt;
using std::fmin;
using std::fmax;

#define N60_DYNAMICS_EPSILON 1.0e-12f
#define N60_DYNAMICS_BYPASS_PARK_EPSILON 1.0e-5f
#define N60_DYNAMICS_MIN_TIME_MS 0.05f
#define N60_DYNAMICS_MAX_TIME_MS 5000.0f
#define N60_DEESSER_RATIO 4.0f
#define N60_DEESSER_ATTACK_MS 1.0f
#define N60_DEESSER_RELEASE_MS 50.0f
#define N60_MULTIBAND_RATIO 3.0f
#define N60_MULTIBAND_KNEE_DB 6.0f
#define N60_MULTIBAND_ATTACK_MS 10.0f
#define N60_MULTIBAND_RELEASE_MS 150.0f
#define N60_DC_CUTOFF_HZ 0.5
#define N60_LOUDNESS_LOW_SHELF_HZ 120.0
#define N60_LOUDNESS_HIGH_SHELF_HZ 8000.0
#define N60_LOUDNESS_MAX_BASS_DB 6.0
#define N60_LOUDNESS_MAX_TREBLE_DB 3.0
#define N60_LOUDNESS_K_HIGH_PASS_HZ 38.13547087602444
#define N60_LOUDNESS_K_HIGH_PASS_Q 0.5003270373238773
#define N60_LOUDNESS_K_SHELF_HZ 1681.974450955533
#define N60_LOUDNESS_K_SHELF_Q 0.7071752369554196
#define N60_LOUDNESS_K_SHELF_DB 3.999843853973347
#define N60_LOUDNESS_MEASUREMENT_SECONDS 3.0
#define N60_LOUDNESS_GATE_LUFS -60.0f
#define N60_LOUDNESS_FULL_CONTOUR_DB -30.0f
#define N60_LOUDNESS_FLAT_CONTOUR_DB -6.0f
#define N60_LOUDNESS_INTEGRATED_REFERENCE_LUFS -16.0f
#define N60_LOUDNESS_LOW_DB_PER_PHON 0.25f
#define N60_LOUDNESS_HIGH_DB_PER_PHON 0.125f
#define N60_LOUDNESS_LOW_CUT_DB_PER_PHON 0.15f
#define N60_LOUDNESS_HIGH_CUT_DB_PER_PHON 0.075f
#define N60_LOUDNESS_GAIN_RESPONSE_MS 50.0f
#define N60_MAINS_DETECTOR_SPAN_HZ 3.0
#define N60_MAINS_DETECTOR_BIN_SPACING_HZ 0.25
#define N60_MAINS_DETECTOR_TARGET_RATE 1000.0
#define N60_MAINS_DETECTOR_WINDOW_SECONDS 1.0
#define N60_MAINS_DETECTOR_MIN_LEVEL_DBFS -78.0
#define N60_MAINS_NOTCH_RETUNE_SECONDS 0.010

static float clampf(float value, float minimum, float maximum) {
    return fminf(fmaxf(value, minimum), maximum);
}

static float coefficient_for_time_ms(double sampleRate, float timeMs) {
    if (!isfinite(sampleRate) || sampleRate <= 0.0 || !isfinite(timeMs)) return NAN;
    float safeTimeMs = clampf(timeMs, N60_DYNAMICS_MIN_TIME_MS, N60_DYNAMICS_MAX_TIME_MS);
    double samples = sampleRate * ((double)safeTimeMs / 1000.0);
    return (float)exp(-1.0 / samples);
}

static float db_to_linear(float db) {
    return powf(10.0f, db / 20.0f);
}

static bool valid_coefficient(float coefficient) {
    return isfinite(coefficient) && coefficient >= 0.0f && coefficient < 1.0f;
}

static N60MainsNotchCoefficients mains_notch_identity(void) {
    N60MainsNotchCoefficients coefficients = {
        .b0 = 1.0,
        .b1 = 0.0,
        .b2 = 0.0,
        .a1 = 0.0,
        .a2 = 0.0,
    };
    return coefficients;
}

static bool mains_notch_coefficients_are_finite(N60MainsNotchCoefficients coefficients) {
    return isfinite(coefficients.b0)
        && isfinite(coefficients.b1)
        && isfinite(coefficients.b2)
        && isfinite(coefficients.a1)
        && isfinite(coefficients.a2);
}

// Control-plane design for a narrow peaking cut. Double coefficients are kept
// through the realtime section because 50/60 Hz at 384 kHz is an unusually low
// normalized frequency where float coefficient quantization loses several dB of
// requested notch depth. This function is never called from the render callback.
static bool design_mains_notch(
    double sampleRate,
    double frequencyHz,
    double depthDB,
    double q,
    N60MainsNotchCoefficients *coefficients
) {
    if (coefficients == NULL
        || !isfinite(sampleRate) || sampleRate <= 0.0
        || !isfinite(frequencyHz) || frequencyHz <= 0.0 || frequencyHz >= sampleRate * 0.5
        || !isfinite(depthDB) || depthDB < -40.0 || depthDB > 0.0
        || !isfinite(q) || q < 5.0 || q > 60.0) return false;

    double omega = 2.0 * M_PI * frequencyHz / sampleRate;
    double alpha = sin(omega) / (2.0 * q);
    double A = pow(10.0, depthDB / 40.0);
    double cosOmega = cos(omega);
    double a0 = 1.0 + alpha / A;
    if (!isfinite(a0) || fabs(a0) < 1.0e-20) return false;

    N60MainsNotchCoefficients designed = {
        .b0 = (1.0 + alpha * A) / a0,
        .b1 = (-2.0 * cosOmega) / a0,
        .b2 = (1.0 - alpha * A) / a0,
        .a1 = (-2.0 * cosOmega) / a0,
        .a2 = (1.0 - alpha / A) / a0,
    };
    if (!mains_notch_coefficients_are_finite(designed)) return false;
    *coefficients = designed;
    return true;
}


void N60DynamicsSnapshotInitBypassed(N60DynamicsSnapshot *out, double sampleRate) {
    if (out == NULL) return;
    memset(out, 0, sizeof(N60DynamicsSnapshot));
    N60DynamicsSnapshot &snapshot = *out;

    snapshot.stereoMode.mode = N60StereoModeStereo;
    snapshot.stereoWidener.enabled = false;
    snapshot.stereoWidener.monoLowBand = true;
    snapshot.stereoWidener.lowMidFrequencyHz = 200.0;
    snapshot.stereoWidener.midHighFrequencyHz = 4000.0;
    snapshot.stereoWidener.lowWidth = 0.0f;
    snapshot.stereoWidener.midWidth = 1.0f;
    snapshot.stereoWidener.highWidth = 1.0f;
    snapshot.stereoWidener.sectionCount = 0;
    for (uint32_t index = 0; index < N60_MAX_CROSSOVER_SECTIONS; ++index) {
        snapshot.stereoWidener.lowPass[index] = N60BiquadCoefficientsMakeIdentity();
        snapshot.stereoWidener.highPass[index] = N60BiquadCoefficientsMakeIdentity();
    }

    snapshot.dcOffsetFilter.enabled = false;
    snapshot.dcOffsetFilter.poleCoefficient = (float)exp(-2.0 * M_PI * N60_DC_CUTOFF_HZ / sampleRate);

    snapshot.infrasonicFilter.enabled = false;
    snapshot.infrasonicFilter.cutoffHz = 18.0;
    snapshot.infrasonicFilter.slope = N60InfrasonicSlope48DBPerOctave;
    snapshot.infrasonicFilter.sectionCount = 0;
    for (uint32_t index = 0; index < N60_MAX_INFRASONIC_SECTIONS; ++index) {
        snapshot.infrasonicFilter.highPass[index] = N60BiquadCoefficientsMakeIdentity();
    }

    snapshot.mainsNotch.enabled = false;
    snapshot.mainsNotch.fundamentalHz = 60.0;
    snapshot.mainsNotch.harmonicCount = 8;
    snapshot.mainsNotch.q = 30.0f;
    for (uint32_t index = 0; index < N60_MAX_MAINS_HARMONICS; ++index) {
        snapshot.mainsNotch.depthsDB[index] = 0.0f;
        snapshot.mainsNotch.filters[index] = mains_notch_identity();
    }

    snapshot.mainsHumDetector.enabled = false;
    snapshot.mainsHumDetector.searchCenterHz = 60.0;
    snapshot.mainsHumDetector.searchStartHz = 57.0;
    snapshot.mainsHumDetector.binSpacingHz = N60_MAINS_DETECTOR_BIN_SPACING_HZ;
    snapshot.mainsHumDetector.decimationFactor = 48;
    snapshot.mainsHumDetector.windowSamples = 1000;
    for (uint32_t index = 0; index < N60_MAINS_DETECTOR_BIN_COUNT; ++index) {
        snapshot.mainsHumDetector.oscillatorStepCos[index] = 1.0f;
        snapshot.mainsHumDetector.oscillatorStepSin[index] = 0.0f;
    }

    snapshot.spectralDenoiser = N60SpectralDenoiserSnapshotMakeBypassed(sampleRate);

    snapshot.loudnessMatch.enabled = false;
    snapshot.loudnessMatch.dialogueGateEnabled = false;
    snapshot.loudnessMatch.targetLUFS = -16.0f;
    snapshot.loudnessMatch.maxCorrectionDB = 12.0f;
    snapshot.loudnessMatch.attackCoefficient = coefficient_for_time_ms(sampleRate, 1000.0f);
    snapshot.loudnessMatch.releaseCoefficient = coefficient_for_time_ms(sampleRate, 3000.0f);
    snapshot.loudnessMatch.measurementCoefficient = (float)exp(-1.0 / (sampleRate * N60_LOUDNESS_MEASUREMENT_SECONDS));
    snapshot.loudnessMatch.kWeightHighPass = N60BiquadCoefficientsMakeIdentity();
    snapshot.loudnessMatch.kWeightShelf = N60BiquadCoefficientsMakeIdentity();

    snapshot.loudnessContour.enabled = false;
    snapshot.loudnessContour.strength = 1.0f;
    snapshot.loudnessContour.perBandMode = false;
    snapshot.loudnessContour.fullContourMasterGainLinear = db_to_linear(N60_LOUDNESS_FULL_CONTOUR_DB);
    snapshot.loudnessContour.flatContourMasterGainLinear = db_to_linear(N60_LOUDNESS_FLAT_CONTOUR_DB);
    snapshot.loudnessContour.lowShelf = N60BiquadCoefficientsMakeIdentity();
    snapshot.loudnessContour.highShelf = N60BiquadCoefficientsMakeIdentity();
    snapshot.loudnessContour.levelSource = N60LoudnessLevelSourceSystemVolume;
    snapshot.loudnessContour.referencePhons = 85.0f;
    snapshot.loudnessContour.maxBoostDB = 12.0f;
    snapshot.loudnessContour.maxCutDB = 6.0f;
    snapshot.loudnessContour.responseCoefficient = coefficient_for_time_ms(sampleRate, N60_LOUDNESS_GAIN_RESPONSE_MS);
    snapshot.loudnessContour.lowBandLowPass = N60BiquadCoefficientsMakeIdentity();
    snapshot.loudnessContour.highBandHighPass = N60BiquadCoefficientsMakeIdentity();

    snapshot.dialogueLeveler.enabled = false;
    snapshot.dialogueLeveler.voiceGateEnabled = false;
    snapshot.dialogueLeveler.bandLowHz = 300.0;
    snapshot.dialogueLeveler.bandHighHz = 3500.0;
    snapshot.dialogueLeveler.targetGapDB = 10.0f;
    snapshot.dialogueLeveler.boostRatio = 2.0f;
    snapshot.dialogueLeveler.maxBoostDB = 8.0f;
    snapshot.dialogueLeveler.programGateThresholdDB = -50.0f;
    snapshot.dialogueLeveler.detectorCoefficient = coefficient_for_time_ms(sampleRate, 300.0f);
    snapshot.dialogueLeveler.attackCoefficient = coefficient_for_time_ms(sampleRate, 150.0f);
    snapshot.dialogueLeveler.releaseCoefficient = coefficient_for_time_ms(sampleRate, 900.0f);
    snapshot.dialogueLeveler.voiceEnvelopeCoefficient = coefficient_for_time_ms(sampleRate, 15.0f);
    snapshot.dialogueLeveler.voiceMeasurementCoefficient = coefficient_for_time_ms(sampleRate, 700.0f);
    snapshot.dialogueLeveler.modulationHighPassPole = (float)exp(-2.0 * M_PI * 2.5 / sampleRate);
    snapshot.dialogueLeveler.modulationLowPassPole = (float)exp(-2.0 * M_PI * 7.5 / sampleRate);
    snapshot.dialogueLeveler.confidenceFloorIndex = 0.15f;
    snapshot.dialogueLeveler.confidenceCeilingIndex = 0.45f;
    snapshot.dialogueLeveler.minConfidence = 0.2f;
    snapshot.dialogueLeveler.bandHighPass = N60BiquadCoefficientsMakeIdentity();
    snapshot.dialogueLeveler.bandLowPass = N60BiquadCoefficientsMakeIdentity();

    N60DynamicEQSnapshotInitBypassed(&snapshot.dynamicEQ, sampleRate);

    snapshot.deHarsh.enabled = false;
    snapshot.deHarsh.frequencyHz = 3500.0;
    snapshot.deHarsh.amountDB = -1.5f;
    snapshot.deHarsh.highShelf = N60BiquadCoefficientsMakeIdentity();

    snapshot.deEsser.enabled = false;
    snapshot.deEsser.dynamicEQMode = true;
    snapshot.deEsser.frequencyHz = 6500.0;
    snapshot.deEsser.thresholdDB = -24.0f;
    snapshot.deEsser.ratio = N60_DEESSER_RATIO;
    snapshot.deEsser.rangeDB = -24.0f;
    snapshot.deEsser.detectionQ = 2.0f;
    snapshot.deEsser.attackCoefficient = coefficient_for_time_ms(sampleRate, N60_DEESSER_ATTACK_MS);
    snapshot.deEsser.releaseCoefficient = coefficient_for_time_ms(sampleRate, N60_DEESSER_RELEASE_MS);
    snapshot.deEsser.sidechainHighPass = N60BiquadCoefficientsMakeIdentity();
    snapshot.deEsser.sidechainLowPass = N60BiquadCoefficientsMakeIdentity();

    snapshot.multibandCompressor.enabled = false;
    snapshot.multibandCompressor.lowMidFrequencyHz = 120.0;
    snapshot.multibandCompressor.midHighFrequencyHz = 3500.0;
    snapshot.multibandCompressor.lowTopology = N60CrossoverTopologyLinkwitzRiley24;
    snapshot.multibandCompressor.highTopology = N60CrossoverTopologyLinkwitzRiley24;
    snapshot.multibandCompressor.lowSectionCount = 0;
    snapshot.multibandCompressor.highSectionCount = 0;
    for (uint32_t band = 0; band < N60_MULTIBAND_BAND_COUNT; ++band) {
        snapshot.multibandCompressor.thresholdDB[band] = -18.0f;
        snapshot.multibandCompressor.ratio[band] = N60_MULTIBAND_RATIO;
        snapshot.multibandCompressor.kneeWidthDB[band] = N60_MULTIBAND_KNEE_DB;
        snapshot.multibandCompressor.makeupGainDB[band] = 0.0f;
        snapshot.multibandCompressor.attackCoefficient[band] = coefficient_for_time_ms(sampleRate, N60_MULTIBAND_ATTACK_MS);
        snapshot.multibandCompressor.releaseCoefficient[band] = coefficient_for_time_ms(sampleRate, N60_MULTIBAND_RELEASE_MS);
        snapshot.multibandCompressor.sidechainHighPass[band] = N60BiquadCoefficientsMakeIdentity();
    }
    for (uint32_t index = 0; index < N60_MAX_CROSSOVER_SECTIONS; ++index) {
        snapshot.multibandCompressor.lowPass[index] = N60BiquadCoefficientsMakeIdentity();
        snapshot.multibandCompressor.highPass[index] = N60BiquadCoefficientsMakeIdentity();
    }

    snapshot.compressor.enabled = false;
    snapshot.compressor.topology = N60CompressorTopologyFeedForward;
    snapshot.compressor.programDependentRelease = false;
    snapshot.compressor.ratio = 1.0f;
    snapshot.compressor.attackCoefficient = coefficient_for_time_ms(sampleRate, 10.0f);
    snapshot.compressor.releaseCoefficient = coefficient_for_time_ms(sampleRate, 100.0f);
    snapshot.compressor.releaseFastCoefficient = coefficient_for_time_ms(sampleRate, 50.0f);
    snapshot.compressor.releaseSlowCoefficient = coefficient_for_time_ms(sampleRate, 200.0f);
    snapshot.compressor.sidechainHighPass = N60BiquadCoefficientsMakeIdentity();

    snapshot.expander.enabled = false;
    snapshot.expander.ratio = 1.0f;
    snapshot.expander.rangeDB = 0.0f;
    snapshot.expander.attackCoefficient = coefficient_for_time_ms(sampleRate, 5.0f);
    snapshot.expander.releaseCoefficient = coefficient_for_time_ms(sampleRate, 100.0f);

    snapshot.pauseGate.enabled = false;
    snapshot.pauseGate.thresholdDBFS = -60.0f;
    snapshot.pauseGate.hysteresisDB = 3.0f;
    snapshot.pauseGate.fadeOutCoefficient = coefficient_for_time_ms(sampleRate, 10.0f);
    snapshot.pauseGate.fadeInCoefficient = coefficient_for_time_ms(sampleRate, 200.0f);
    snapshot.pauseGate.detectorAttackCoefficient = coefficient_for_time_ms(sampleRate, 1.0f);
    snapshot.pauseGate.detectorReleaseCoefficient = coefficient_for_time_ms(sampleRate, 10.0f);
    snapshot.bypassTransitionCoefficient = coefficient_for_time_ms(sampleRate, 5.0f);
}

N60DynamicsSnapshot N60DynamicsSnapshotMakeBypassed(double sampleRate) {
    N60DynamicsSnapshot snapshot;
    N60DynamicsSnapshotInitBypassed(&snapshot, sampleRate);
    return snapshot;
}

bool N60DynamicsSnapshotSetStereoMode(
    N60DynamicsSnapshot *snapshot,
    N60StereoMode mode
) {
    if (snapshot == NULL) return false;
    if (mode != N60StereoModeStereo
        && mode != N60StereoModeWideMono
        && mode != N60StereoModeTrueMono) return false;
    snapshot->stereoMode.mode = mode;
    return true;
}

// A frequency the user types or drags to (18.3, 18.0371...) is held as the nearest float, so the stored value, the
// designed filter and the float parameter the core graph receives are the same number (E38: the unified-graph
// eligibility check compares them exactly). Non-finite and out-of-range values pass through to the range checks.
static double quantisedHz(double hz) {
    if (!(fabs(hz) < 3.0e38)) return hz;
    return (double)(float)hz;
}

bool N60DynamicsSnapshotSetStereoWidener(
    N60DynamicsSnapshot *snapshot,
    double sampleRate,
    bool enabled,
    bool monoLowBand,
    double lowMidFrequencyHz,
    double midHighFrequencyHz,
    float lowWidth,
    float midWidth,
    float highWidth
) {
    lowMidFrequencyHz = quantisedHz(lowMidFrequencyHz);
    midHighFrequencyHz = quantisedHz(midHighFrequencyHz);
    if (snapshot == NULL || !isfinite(sampleRate) || sampleRate <= 0.0
        || !isfinite(lowMidFrequencyHz) || lowMidFrequencyHz < 80.0 || lowMidFrequencyHz > 500.0
        || !isfinite(midHighFrequencyHz) || midHighFrequencyHz < 1500.0 || midHighFrequencyHz > 8000.0
        || lowMidFrequencyHz >= midHighFrequencyHz || midHighFrequencyHz >= sampleRate * 0.45
        || !isfinite(lowWidth) || lowWidth < 0.0f || lowWidth > 1.0f
        || !isfinite(midWidth) || midWidth < 1.0f || midWidth > 2.0f
        || !isfinite(highWidth) || highWidth < 1.0f || highWidth > 2.0f) return false;

    double qValues[N60_MAX_CROSSOVER_SECTIONS] = {};
    uint32_t sectionCount = 0;
    if (!N60CrossoverTopologyQValues(N60CrossoverTopologyLinkwitzRiley24, qValues, &sectionCount)) return false;

    N60StereoWidenerSnapshot configured = {};
    configured.enabled = enabled;
    configured.monoLowBand = monoLowBand;
    configured.lowMidFrequencyHz = lowMidFrequencyHz;
    configured.midHighFrequencyHz = midHighFrequencyHz;
    configured.lowWidth = lowWidth;
    configured.midWidth = midWidth;
    configured.highWidth = highWidth;
    configured.sectionCount = sectionCount;
    for (uint32_t index = 0; index < N60_MAX_CROSSOVER_SECTIONS; ++index) {
        configured.lowPass[index] = N60BiquadCoefficientsMakeIdentity();
        configured.highPass[index] = N60BiquadCoefficientsMakeIdentity();
    }
    for (uint32_t index = 0; index < sectionCount; ++index) {
        if (!N60BiquadDesign(N60BiquadFilterTypeLowPass, sampleRate, lowMidFrequencyHz, 0.0, qValues[index], &configured.lowPass[index])
            || !N60BiquadDesign(N60BiquadFilterTypeHighPass, sampleRate, midHighFrequencyHz, 0.0, qValues[index], &configured.highPass[index])) return false;
    }
    snapshot->stereoWidener = configured;
    return true;
}

bool N60DynamicsSnapshotSetDCOffsetFilter(
    N60DynamicsSnapshot *snapshot,
    double sampleRate,
    bool enabled
) {
    if (snapshot == NULL || !isfinite(sampleRate) || sampleRate <= 0.0) return false;
    N60DCOffsetFilterSnapshot configured = {};
    configured.enabled = enabled;
    configured.poleCoefficient = (float)exp(-2.0 * M_PI * N60_DC_CUTOFF_HZ / sampleRate);
    if (!isfinite(configured.poleCoefficient) || configured.poleCoefficient <= 0.0f || configured.poleCoefficient >= 1.0f) return false;
    snapshot->dcOffsetFilter = configured;
    return true;
}

bool N60DynamicsSnapshotSetInfrasonicFilter(
    N60DynamicsSnapshot *snapshot,
    double sampleRate,
    bool enabled,
    double cutoffHz,
    N60InfrasonicSlope slope
) {
    cutoffHz = quantisedHz(cutoffHz);
    if (snapshot == NULL || !isfinite(sampleRate) || sampleRate <= 0.0
        || !isfinite(cutoffHz) || cutoffHz < 10.0 || cutoffHz > 30.0
        || cutoffHz >= sampleRate * 0.45) return false;

    uint32_t sectionCount = 0;
    switch (slope) {
    case N60InfrasonicSlope24DBPerOctave: sectionCount = 2; break;
    case N60InfrasonicSlope48DBPerOctave: sectionCount = 4; break;
    case N60InfrasonicSlope96DBPerOctave: sectionCount = 8; break;
    default: return false;
    }

    N60InfrasonicFilterSnapshot configured = {};
    configured.enabled = enabled;
    configured.cutoffHz = cutoffHz;
    configured.slope = slope;
    configured.sectionCount = sectionCount;
    for (uint32_t index = 0; index < N60_MAX_INFRASONIC_SECTIONS; ++index) {
        configured.highPass[index] = N60BiquadCoefficientsMakeIdentity();
    }

    uint32_t order = sectionCount * 2;
    for (uint32_t index = 0; index < sectionCount; ++index) {
        double angle = ((2.0 * (double)index + 1.0) * M_PI) / (2.0 * (double)order);
        double q = 1.0 / (2.0 * cos(angle));
        if (!isfinite(q) || q <= 0.0
            || !N60BiquadDesign(
                N60BiquadFilterTypeHighPass,
                sampleRate,
                cutoffHz,
                0.0,
                q,
                &configured.highPass[index])) return false;
    }
    snapshot->infrasonicFilter = configured;
    return true;
}

bool N60DynamicsSnapshotSetMainsNotch(
    N60DynamicsSnapshot *snapshot,
    double sampleRate,
    bool enabled,
    double fundamentalHz,
    uint32_t harmonicCount,
    float q,
    const float *depthsDB,
    uint32_t depthCount
) {
    fundamentalHz = quantisedHz(fundamentalHz);
    if (snapshot == NULL || depthsDB == NULL
        || !isfinite(sampleRate) || sampleRate <= 0.0
        || !isfinite(fundamentalHz) || fundamentalHz < 40.0 || fundamentalHz > 70.0
        || harmonicCount < 1 || harmonicCount > N60_MAX_MAINS_HARMONICS
        || depthCount < harmonicCount || depthCount > N60_MAX_MAINS_HARMONICS
        || !isfinite(q) || q < 5.0f || q > 60.0f) return false;

    N60MainsNotchSnapshot configured = {};
    configured.enabled = enabled;
    configured.fundamentalHz = fundamentalHz;
    configured.harmonicCount = harmonicCount;
    configured.q = q;
    for (uint32_t index = 0; index < N60_MAX_MAINS_HARMONICS; ++index) {
        configured.depthsDB[index] = 0.0f;
        configured.filters[index] = mains_notch_identity();
    }

    for (uint32_t index = 0; index < harmonicCount; ++index) {
        float depthDB = depthsDB[index];
        if (!isfinite(depthDB) || depthDB < -40.0f || depthDB > 0.0f) return false;
        configured.depthsDB[index] = depthDB;
        double harmonicHz = fundamentalHz * (double)(index + 1u);
        if (harmonicHz >= sampleRate * 0.45 || fabsf(depthDB) < 1.0e-6f) continue;
        if (!design_mains_notch(sampleRate, harmonicHz, depthDB, q, &configured.filters[index])) return false;
    }

    snapshot->mainsNotch = configured;
    return true;
}

bool N60DynamicsSnapshotSetMainsHumDetector(
    N60DynamicsSnapshot *snapshot,
    double sampleRate,
    bool enabled,
    double searchCenterHz
) {
    searchCenterHz = quantisedHz(searchCenterHz);
    if (snapshot == NULL || !isfinite(sampleRate) || sampleRate <= 0.0
        || !isfinite(searchCenterHz) || searchCenterHz < 47.0 || searchCenterHz > 63.0) return false;
    uint32_t decimation = (uint32_t)llround(sampleRate / N60_MAINS_DETECTOR_TARGET_RATE);
    if (decimation < 1) decimation = 1;
    double detectorRate = sampleRate / (double)decimation;
    uint32_t windowSamples = (uint32_t)llround(detectorRate * N60_MAINS_DETECTOR_WINDOW_SECONDS);
    if (windowSamples < 128) windowSamples = 128;

    N60MainsHumDetectorSnapshot configured = {};
    configured.enabled = enabled;
    configured.searchCenterHz = searchCenterHz;
    configured.searchStartHz = searchCenterHz - N60_MAINS_DETECTOR_SPAN_HZ;
    configured.binSpacingHz = N60_MAINS_DETECTOR_BIN_SPACING_HZ;
    configured.decimationFactor = decimation;
    configured.windowSamples = windowSamples;
    for (uint32_t index = 0; index < N60_MAINS_DETECTOR_BIN_COUNT; ++index) {
        double frequency = configured.searchStartHz + (double)index * configured.binSpacingHz;
        double step = 2.0 * M_PI * frequency / detectorRate;
        configured.oscillatorStepCos[index] = (float)cos(step);
        configured.oscillatorStepSin[index] = (float)sin(step);
    }
    snapshot->mainsHumDetector = configured;
    return true;
}

bool N60DynamicsSnapshotSetSpectralDenoiser(
    N60DynamicsSnapshot *snapshot,
    double sampleRate,
    bool enabled,
    N60DenoiserTuning tuning,
    N60DenoiserQuality quality,
    float reductionAmount,
    float thresholdDBFS,
    bool protectedRangeEnabled,
    float protectedLowHz,
    float protectedHighHz,
    uint32_t profileRevision,
    N60DenoiserProfileCommand profileCommand
) {
    if (snapshot == NULL) return false;
    N60SpectralDenoiserSnapshot configured = N60SpectralDenoiserSnapshotMakeBypassed(sampleRate);
    if (!N60SpectralDenoiserSnapshotConfigure(
            &configured, sampleRate, enabled, tuning, quality, reductionAmount,
            thresholdDBFS, protectedRangeEnabled, protectedLowHz, protectedHighHz,
            profileRevision, profileCommand)) return false;
    snapshot->spectralDenoiser = configured;
    return true;
}

bool N60DynamicsSnapshotSetLoudnessMatch(
    N60DynamicsSnapshot *snapshot,
    double sampleRate,
    bool enabled,
    bool dialogueGateEnabled,
    float targetLUFS,
    float maxCorrectionDB,
    float attackSeconds,
    float releaseSeconds
) {
    if (snapshot == NULL || !isfinite(sampleRate) || sampleRate <= 0.0
        || !isfinite(targetLUFS) || targetLUFS < -24.0f || targetLUFS > -10.0f
        || !isfinite(maxCorrectionDB) || maxCorrectionDB < 3.0f || maxCorrectionDB > 20.0f
        || !isfinite(attackSeconds) || attackSeconds < 0.3f || attackSeconds > 5.0f
        || !isfinite(releaseSeconds) || releaseSeconds < 1.0f || releaseSeconds > 10.0f
        || N60_LOUDNESS_K_SHELF_HZ >= sampleRate * 0.45) return false;

    N60LoudnessMatchSnapshot configured = {};
    configured.enabled = enabled;
    configured.dialogueGateEnabled = dialogueGateEnabled;
    configured.targetLUFS = targetLUFS;
    configured.maxCorrectionDB = maxCorrectionDB;
    configured.attackCoefficient = coefficient_for_time_ms(sampleRate, attackSeconds * 1000.0f);
    configured.releaseCoefficient = coefficient_for_time_ms(sampleRate, releaseSeconds * 1000.0f);
    configured.measurementCoefficient = (float)exp(-1.0 / (sampleRate * N60_LOUDNESS_MEASUREMENT_SECONDS));
    if (!valid_coefficient(configured.attackCoefficient)
        || !valid_coefficient(configured.releaseCoefficient)
        || !valid_coefficient(configured.measurementCoefficient)
        || !N60BiquadDesign(N60BiquadFilterTypeHighPass, sampleRate, N60_LOUDNESS_K_HIGH_PASS_HZ, 0.0, N60_LOUDNESS_K_HIGH_PASS_Q, &configured.kWeightHighPass)
        || !N60BiquadDesign(N60BiquadFilterTypeHighShelf, sampleRate, N60_LOUDNESS_K_SHELF_HZ, N60_LOUDNESS_K_SHELF_DB, N60_LOUDNESS_K_SHELF_Q, &configured.kWeightShelf)) return false;
    snapshot->loudnessMatch = configured;
    return true;
}

bool N60DynamicsSnapshotSetLoudnessContour(
    N60DynamicsSnapshot *snapshot,
    double sampleRate,
    bool enabled,
    float strength
) {
    if (snapshot == NULL || !isfinite(sampleRate) || sampleRate <= 0.0
        || !isfinite(strength) || strength < 0.0f || strength > 1.0f
        || N60_LOUDNESS_HIGH_SHELF_HZ >= sampleRate * 0.45) return false;
    N60LoudnessContourSnapshot configured = {};
    configured.enabled = enabled;
    configured.strength = strength;
    configured.perBandMode = false;
    configured.fullContourMasterGainLinear = db_to_linear(N60_LOUDNESS_FULL_CONTOUR_DB);
    configured.flatContourMasterGainLinear = db_to_linear(N60_LOUDNESS_FLAT_CONTOUR_DB);
    double bassDB = N60_LOUDNESS_MAX_BASS_DB * strength;
    double trebleDB = N60_LOUDNESS_MAX_TREBLE_DB * strength;
    if (!N60BiquadDesign(N60BiquadFilterTypeLowShelf, sampleRate, N60_LOUDNESS_LOW_SHELF_HZ, bassDB, 0.7071067811865476, &configured.lowShelf)
        || !N60BiquadDesign(N60BiquadFilterTypeHighShelf, sampleRate, N60_LOUDNESS_HIGH_SHELF_HZ, trebleDB, 0.7071067811865476, &configured.highShelf)) return false;
    snapshot->loudnessContour = configured;
    return true;
}

bool N60DynamicsSnapshotSetPerBandLoudness(
    N60DynamicsSnapshot *snapshot,
    double sampleRate,
    bool enabled,
    float strength,
    float referencePhons,
    float maxBoostDB,
    float maxCutDB,
    N60LoudnessLevelSource levelSource
) {
    if (snapshot == NULL || !isfinite(sampleRate) || sampleRate <= 0.0
        || !isfinite(strength) || strength < 0.0f || strength > 1.0f
        || !isfinite(referencePhons) || referencePhons < 60.0f || referencePhons > 95.0f
        || !isfinite(maxBoostDB) || maxBoostDB < 6.0f || maxBoostDB > 20.0f
        || !isfinite(maxCutDB) || maxCutDB < 0.0f || maxCutDB > 6.0f
        || (levelSource != N60LoudnessLevelSourceSystemVolume && levelSource != N60LoudnessLevelSourceIntegrated
            && levelSource != N60LoudnessLevelSourceCalibrated)
        || N60_LOUDNESS_HIGH_SHELF_HZ >= sampleRate * 0.45) return false;

    N60LoudnessContourSnapshot configured = {};
    configured.enabled = enabled;
    configured.strength = strength;
    configured.perBandMode = true;
    configured.fullContourMasterGainLinear = db_to_linear(N60_LOUDNESS_FULL_CONTOUR_DB);
    configured.flatContourMasterGainLinear = db_to_linear(N60_LOUDNESS_FLAT_CONTOUR_DB);
    configured.lowShelf = N60BiquadCoefficientsMakeIdentity();
    configured.highShelf = N60BiquadCoefficientsMakeIdentity();
    configured.levelSource = levelSource;
    configured.referencePhons = referencePhons;
    configured.maxBoostDB = maxBoostDB;
    configured.maxCutDB = maxCutDB;
    configured.responseCoefficient = coefficient_for_time_ms(sampleRate, N60_LOUDNESS_GAIN_RESPONSE_MS);
    if (!valid_coefficient(configured.responseCoefficient)
        || !N60BiquadDesign(N60BiquadFilterTypeLowPass, sampleRate, N60_LOUDNESS_LOW_SHELF_HZ, 0.0, 0.7071067811865476, &configured.lowBandLowPass)
        || !N60BiquadDesign(N60BiquadFilterTypeHighPass, sampleRate, N60_LOUDNESS_HIGH_SHELF_HZ, 0.0, 0.7071067811865476, &configured.highBandHighPass)) return false;
    snapshot->loudnessContour = configured;
    return true;
}

bool N60DynamicsSnapshotSetCalibratedLoudnessLevel(N60DynamicsSnapshot *snapshot, float seatLevelDB) {
    if (snapshot == NULL || !snapshot->loudnessContour.perBandMode
        || !isfinite(seatLevelDB) || seatLevelDB < 0.0f || seatLevelDB > 140.0f) return false;
    snapshot->loudnessContour.levelSource = N60LoudnessLevelSourceCalibrated;
    snapshot->loudnessContour.calibratedSeatLevelDB = seatLevelDB;
    return true;
}

bool N60DynamicsSnapshotSetLaterVolume(N60DynamicsSnapshot *snapshot, float gainLinear) {
    if (snapshot == NULL || !snapshot->loudnessContour.perBandMode
        || !isfinite(gainLinear) || gainLinear < 0.0f || gainLinear > 1.0f) return false;
    snapshot->loudnessContour.hasLaterVolume = true;
    snapshot->loudnessContour.laterVolumeGainLinear = gainLinear;
    return true;
}

bool N60DynamicsSnapshotSetDialogueLeveler(
    N60DynamicsSnapshot *snapshot,
    double sampleRate,
    bool enabled,
    double bandLowHz,
    double bandHighHz,
    float targetGapDB,
    float boostRatio,
    float maxBoostDB,
    float detectorWindowMs,
    float attackMs,
    float releaseMs,
    float programGateThresholdDB,
    bool voiceGateEnabled,
    float modulationCenterHz,
    float modulationBandwidthHz,
    float voiceEnvelopeWindowMs,
    float voiceMeasurementWindowMs,
    float confidenceFloorIndex,
    float confidenceCeilingIndex,
    float minConfidence
) {
    bandLowHz = quantisedHz(bandLowHz);
    bandHighHz = quantisedHz(bandHighHz);
    if (snapshot == NULL || !isfinite(sampleRate) || sampleRate <= 0.0
        || !isfinite(bandLowHz) || !isfinite(bandHighHz)
        || bandLowHz < 100.0 || bandLowHz > 8000.0 || bandHighHz < 100.0 || bandHighHz > 8000.0
        || bandLowHz >= bandHighHz || bandHighHz >= sampleRate * 0.45
        || !isfinite(targetGapDB) || targetGapDB < 3.0f || targetGapDB > 20.0f
        || !isfinite(boostRatio) || boostRatio < 1.0f || boostRatio > 6.0f
        || !isfinite(maxBoostDB) || maxBoostDB < 0.0f || maxBoostDB > 15.0f
        || !isfinite(detectorWindowMs) || detectorWindowMs < 50.0f || detectorWindowMs > 500.0f
        || !isfinite(attackMs) || attackMs < 10.0f || attackMs > 1000.0f
        || !isfinite(releaseMs) || releaseMs < 50.0f || releaseMs > 3000.0f
        || !isfinite(programGateThresholdDB) || programGateThresholdDB < -70.0f || programGateThresholdDB > -30.0f
        || !isfinite(modulationCenterHz) || modulationCenterHz < 2.0f || modulationCenterHz > 10.0f
        || !isfinite(modulationBandwidthHz) || modulationBandwidthHz < 2.0f || modulationBandwidthHz > 8.0f
        || !isfinite(voiceEnvelopeWindowMs) || voiceEnvelopeWindowMs < 5.0f || voiceEnvelopeWindowMs > 30.0f
        || !isfinite(voiceMeasurementWindowMs) || voiceMeasurementWindowMs < 300.0f || voiceMeasurementWindowMs > 1500.0f
        || !isfinite(confidenceFloorIndex) || confidenceFloorIndex < 0.0f || confidenceFloorIndex > 1.0f
        || !isfinite(confidenceCeilingIndex) || confidenceCeilingIndex <= confidenceFloorIndex || confidenceCeilingIndex > 1.0f
        || !isfinite(minConfidence) || minConfidence < 0.0f || minConfidence > 1.0f) return false;

    float modulationLowHz = fmaxf(0.5f, modulationCenterHz - 0.5f * modulationBandwidthHz);
    float modulationHighHz = modulationCenterHz + 0.5f * modulationBandwidthHz;
    if (modulationHighHz >= sampleRate * 0.45f) return false;

    N60DialogueLevelerSnapshot configured = {};
    configured.enabled = enabled;
    configured.voiceGateEnabled = voiceGateEnabled;
    configured.bandLowHz = bandLowHz;
    configured.bandHighHz = bandHighHz;
    configured.targetGapDB = targetGapDB;
    configured.boostRatio = boostRatio;
    configured.maxBoostDB = maxBoostDB;
    configured.programGateThresholdDB = programGateThresholdDB;
    configured.detectorCoefficient = coefficient_for_time_ms(sampleRate, detectorWindowMs);
    configured.attackCoefficient = coefficient_for_time_ms(sampleRate, attackMs);
    configured.releaseCoefficient = coefficient_for_time_ms(sampleRate, releaseMs);
    configured.voiceEnvelopeCoefficient = coefficient_for_time_ms(sampleRate, voiceEnvelopeWindowMs);
    configured.voiceMeasurementCoefficient = coefficient_for_time_ms(sampleRate, voiceMeasurementWindowMs);
    configured.modulationHighPassPole = (float)exp(-2.0 * M_PI * (double)modulationLowHz / sampleRate);
    configured.modulationLowPassPole = (float)exp(-2.0 * M_PI * (double)modulationHighHz / sampleRate);
    configured.confidenceFloorIndex = confidenceFloorIndex;
    configured.confidenceCeilingIndex = confidenceCeilingIndex;
    configured.minConfidence = minConfidence;
    if (!valid_coefficient(configured.detectorCoefficient)
        || !valid_coefficient(configured.attackCoefficient)
        || !valid_coefficient(configured.releaseCoefficient)
        || !valid_coefficient(configured.voiceEnvelopeCoefficient)
        || !valid_coefficient(configured.voiceMeasurementCoefficient)
        || !valid_coefficient(configured.modulationHighPassPole)
        || !valid_coefficient(configured.modulationLowPassPole)
        || !N60BiquadDesign(N60BiquadFilterTypeHighPass, sampleRate, bandLowHz, 0.0, 0.7071067811865476, &configured.bandHighPass)
        || !N60BiquadDesign(N60BiquadFilterTypeLowPass, sampleRate, bandHighHz, 0.0, 0.7071067811865476, &configured.bandLowPass)) return false;
    snapshot->dialogueLeveler = configured;
    return true;
}

bool N60DynamicsSnapshotSetDeHarsh(
    N60DynamicsSnapshot *snapshot,
    double sampleRate,
    bool enabled,
    float amountDB,
    double frequencyHz
) {
    frequencyHz = quantisedHz(frequencyHz);
    if (snapshot == NULL || !isfinite(sampleRate) || sampleRate <= 0.0
        || !isfinite(amountDB) || amountDB < -6.0f || amountDB > 0.0f
        || !isfinite(frequencyHz) || frequencyHz < 1500.0 || frequencyHz > 10000.0
        || frequencyHz >= sampleRate * 0.45) return false;
    N60DeHarshSnapshot configured = {};
    configured.enabled = enabled;
    configured.frequencyHz = frequencyHz;
    configured.amountDB = amountDB;
    if (!N60BiquadDesign(N60BiquadFilterTypeHighShelf, sampleRate, frequencyHz, amountDB, 0.7071067811865476, &configured.highShelf)) return false;
    snapshot->deHarsh = configured;
    return true;
}

bool N60DynamicsSnapshotSetDynamicEQEnabled(
    N60DynamicsSnapshot *snapshot,
    bool enabled
) {
    if (snapshot == NULL) return false;
    return N60DynamicEQSnapshotSetEnabled(&snapshot->dynamicEQ, enabled);
}

bool N60DynamicsSnapshotSetDynamicEQBand(
    N60DynamicsSnapshot *snapshot,
    double sampleRate,
    uint32_t index,
    bool enabled,
    double frequencyHz,
    float q,
    float staticGainDB,
    float thresholdDB,
    float ratio,
    float rangeDB,
    float attackMs,
    float releaseMs,
    N60DynamicEQDirection direction,
    float boostThresholdDB,
    float boostRatio,
    float maxBoostDB,
    N60DynamicEQDetectorMode detectorMode,
    float rmsWindowMs
) {
    if (snapshot == NULL) return false;
    return N60DynamicEQSnapshotSetBand(
        &snapshot->dynamicEQ,
        sampleRate,
        index,
        enabled,
        frequencyHz,
        q,
        staticGainDB,
        thresholdDB,
        ratio,
        rangeDB,
        attackMs,
        releaseMs,
        direction,
        boostThresholdDB,
        boostRatio,
        maxBoostDB,
        detectorMode,
        rmsWindowMs
    );
}

bool N60DynamicsSnapshotSetDeEsser(
    N60DynamicsSnapshot *snapshot,
    double sampleRate,
    bool enabled,
    double frequencyHz,
    float thresholdDB,
    bool dynamicEQMode
) {
    return N60DynamicsSnapshotSetDeEsserAdvanced(
        snapshot, sampleRate, enabled, frequencyHz, thresholdDB,
        N60_DEESSER_RATIO, -24.0f, 2.0f,
        N60_DEESSER_ATTACK_MS, N60_DEESSER_RELEASE_MS, dynamicEQMode
    );
}

bool N60DynamicsSnapshotSetDeEsserAdvanced(
    N60DynamicsSnapshot *snapshot,
    double sampleRate,
    bool enabled,
    double frequencyHz,
    float thresholdDB,
    float ratio,
    float rangeDB,
    float detectionQ,
    float attackMs,
    float releaseMs,
    bool dynamicEQMode
) {
    frequencyHz = quantisedHz(frequencyHz);
    if (snapshot == NULL || !isfinite(sampleRate) || sampleRate <= 0.0
        || !isfinite(frequencyHz) || frequencyHz < 2000.0 || frequencyHz > 10000.0
        || frequencyHz >= sampleRate * 0.45
        || !isfinite(thresholdDB) || thresholdDB < -60.0f || thresholdDB > 0.0f
        || !isfinite(ratio) || ratio < 1.0f || ratio > 20.0f
        || !isfinite(rangeDB) || rangeDB < -24.0f || rangeDB > 0.0f
        || !isfinite(detectionQ) || detectionQ < 0.5f || detectionQ > 8.0f
        || !isfinite(attackMs) || attackMs < 0.1f || attackMs > 100.0f
        || !isfinite(releaseMs) || releaseMs < 10.0f || releaseMs > 1000.0f) return false;

    double octaveHalfWidth = 1.0 / (double)detectionQ;
    double lowerFrequency = frequencyHz * pow(2.0, -octaveHalfWidth);
    double upperFrequency = frequencyHz * pow(2.0, octaveHalfWidth);
    upperFrequency = fmin(upperFrequency, sampleRate * 0.45);
    if (lowerFrequency <= 0.0 || upperFrequency <= lowerFrequency) return false;

    N60DeEsserSnapshot configured = {};
    configured.enabled = enabled;
    configured.dynamicEQMode = dynamicEQMode;
    configured.frequencyHz = frequencyHz;
    configured.thresholdDB = thresholdDB;
    configured.ratio = ratio;
    configured.rangeDB = rangeDB;
    configured.detectionQ = detectionQ;
    configured.attackCoefficient = coefficient_for_time_ms(sampleRate, attackMs);
    configured.releaseCoefficient = coefficient_for_time_ms(sampleRate, releaseMs);
    if (!valid_coefficient(configured.attackCoefficient)
        || !valid_coefficient(configured.releaseCoefficient)
        || !N60BiquadDesign(N60BiquadFilterTypeHighPass, sampleRate, lowerFrequency, 0.0, 0.7071067811865476, &configured.sidechainHighPass)
        || !N60BiquadDesign(N60BiquadFilterTypeLowPass, sampleRate, upperFrequency, 0.0, 0.7071067811865476, &configured.sidechainLowPass)) return false;
    snapshot->deEsser = configured;
    return true;
}

bool N60DynamicsSnapshotSetMultibandCompressor(
    N60DynamicsSnapshot *snapshot,
    double sampleRate,
    bool enabled,
    double lowMidFrequencyHz,
    double midHighFrequencyHz,
    N60CrossoverTopology topology,
    float lowThresholdDB,
    float midThresholdDB,
    float highThresholdDB
) {
    return N60DynamicsSnapshotSetMultibandCompressorAdvanced(
        snapshot, sampleRate, enabled, lowMidFrequencyHz, midHighFrequencyHz,
        topology, topology,
        lowThresholdDB, midThresholdDB, highThresholdDB,
        N60_MULTIBAND_RATIO, N60_MULTIBAND_RATIO, N60_MULTIBAND_RATIO,
        N60_MULTIBAND_ATTACK_MS, N60_MULTIBAND_ATTACK_MS, N60_MULTIBAND_ATTACK_MS,
        N60_MULTIBAND_RELEASE_MS, N60_MULTIBAND_RELEASE_MS, N60_MULTIBAND_RELEASE_MS,
        N60_MULTIBAND_KNEE_DB, N60_MULTIBAND_KNEE_DB, N60_MULTIBAND_KNEE_DB,
        0.0f, 0.0f, 0.0f,
        0.0f, 0.0f, 0.0f
    );
}

bool N60DynamicsSnapshotSetMultibandCompressorAdvanced(
    N60DynamicsSnapshot *snapshot,
    double sampleRate,
    bool enabled,
    double lowMidFrequencyHz,
    double midHighFrequencyHz,
    N60CrossoverTopology lowTopology,
    N60CrossoverTopology highTopology,
    float lowThresholdDB,
    float midThresholdDB,
    float highThresholdDB,
    float lowRatio,
    float midRatio,
    float highRatio,
    float lowAttackMs,
    float midAttackMs,
    float highAttackMs,
    float lowReleaseMs,
    float midReleaseMs,
    float highReleaseMs,
    float lowKneeDB,
    float midKneeDB,
    float highKneeDB,
    float lowSidechainHPFHz,
    float midSidechainHPFHz,
    float highSidechainHPFHz,
    float lowMakeupDB,
    float midMakeupDB,
    float highMakeupDB
) {
    lowMidFrequencyHz = quantisedHz(lowMidFrequencyHz);
    midHighFrequencyHz = quantisedHz(midHighFrequencyHz);
    const float thresholds[3] = {lowThresholdDB, midThresholdDB, highThresholdDB};
    const float ratios[3] = {lowRatio, midRatio, highRatio};
    const float attacks[3] = {lowAttackMs, midAttackMs, highAttackMs};
    const float releases[3] = {lowReleaseMs, midReleaseMs, highReleaseMs};
    const float knees[3] = {lowKneeDB, midKneeDB, highKneeDB};
    const float sidechainHPF[3] = {lowSidechainHPFHz, midSidechainHPFHz, highSidechainHPFHz};
    const float makeup[3] = {lowMakeupDB, midMakeupDB, highMakeupDB};
    if (snapshot == NULL || !isfinite(sampleRate) || sampleRate <= 0.0
        || !isfinite(lowMidFrequencyHz) || lowMidFrequencyHz < 40.0 || lowMidFrequencyHz > 250.0
        || !isfinite(midHighFrequencyHz) || midHighFrequencyHz < 1000.0 || midHighFrequencyHz > 8000.0
        || lowMidFrequencyHz >= midHighFrequencyHz || midHighFrequencyHz >= sampleRate * 0.45) return false;
    for (uint32_t band = 0; band < 3; ++band) {
        if (!isfinite(thresholds[band]) || thresholds[band] < -60.0f || thresholds[band] > 0.0f
            || !isfinite(ratios[band]) || ratios[band] < 1.0f || ratios[band] > 20.0f
            || !isfinite(attacks[band]) || attacks[band] < 1.0f || attacks[band] > 200.0f
            || !isfinite(releases[band]) || releases[band] < 10.0f || releases[band] > 1000.0f
            || !isfinite(knees[band]) || knees[band] < 0.0f || knees[band] > 20.0f
            || !isfinite(sidechainHPF[band]) || sidechainHPF[band] < 0.0f || sidechainHPF[band] > 300.0f
            || !isfinite(makeup[band]) || makeup[band] < -12.0f || makeup[band] > 12.0f) return false;
    }

    double lowQ[N60_MAX_CROSSOVER_SECTIONS] = {};
    double highQ[N60_MAX_CROSSOVER_SECTIONS] = {};
    uint32_t lowCount = 0, highCount = 0;
    if (!N60CrossoverTopologyQValues(lowTopology, lowQ, &lowCount)
        || !N60CrossoverTopologyQValues(highTopology, highQ, &highCount)) return false;

    N60MultibandCompressorSnapshot configured = {};
    configured.enabled = enabled;
    configured.lowMidFrequencyHz = lowMidFrequencyHz;
    configured.midHighFrequencyHz = midHighFrequencyHz;
    configured.lowTopology = lowTopology;
    configured.highTopology = highTopology;
    configured.lowSectionCount = lowCount;
    configured.highSectionCount = highCount;
    for (uint32_t band = 0; band < 3; ++band) {
        configured.thresholdDB[band] = thresholds[band];
        configured.ratio[band] = ratios[band];
        configured.kneeWidthDB[band] = knees[band];
        configured.makeupGainDB[band] = makeup[band];
        configured.attackCoefficient[band] = coefficient_for_time_ms(sampleRate, attacks[band]);
        configured.releaseCoefficient[band] = coefficient_for_time_ms(sampleRate, releases[band]);
        configured.sidechainHighPass[band] = N60BiquadCoefficientsMakeIdentity();
        if (!valid_coefficient(configured.attackCoefficient[band])
            || !valid_coefficient(configured.releaseCoefficient[band])) return false;
        if (sidechainHPF[band] > 0.0f) {
            if (sidechainHPF[band] >= sampleRate * 0.45
                || !N60BiquadDesign(N60BiquadFilterTypeHighPass, sampleRate, sidechainHPF[band], 0.0, 0.7071067811865476, &configured.sidechainHighPass[band])) return false;
        }
    }
    for (uint32_t i = 0; i < N60_MAX_CROSSOVER_SECTIONS; ++i) {
        configured.lowPass[i] = N60BiquadCoefficientsMakeIdentity();
        configured.highPass[i] = N60BiquadCoefficientsMakeIdentity();
    }
    for (uint32_t i = 0; i < lowCount; ++i) {
        if (!N60BiquadDesign(N60BiquadFilterTypeLowPass, sampleRate, lowMidFrequencyHz, 0.0, lowQ[i], &configured.lowPass[i])) return false;
    }
    for (uint32_t i = 0; i < highCount; ++i) {
        if (!N60BiquadDesign(N60BiquadFilterTypeHighPass, sampleRate, midHighFrequencyHz, 0.0, highQ[i], &configured.highPass[i])) return false;
    }
    snapshot->multibandCompressor = configured;
    return true;
}

bool N60DynamicsSnapshotSetCompressor(
    N60DynamicsSnapshot *snapshot,
    double sampleRate,
    bool enabled,
    float thresholdDB,
    float ratio,
    float kneeWidthDB,
    float attackMs,
    float releaseMs,
    float makeupGainDB
) {
    return N60DynamicsSnapshotSetCompressorAdvanced(
        snapshot, sampleRate, enabled, thresholdDB, ratio, kneeWidthDB,
        attackMs, releaseMs, makeupGainDB,
        N60CompressorTopologyFeedForward, false, 0.0f
    );
}

bool N60DynamicsSnapshotSetCompressorAdvanced(
    N60DynamicsSnapshot *snapshot,
    double sampleRate,
    bool enabled,
    float thresholdDB,
    float ratio,
    float kneeWidthDB,
    float attackMs,
    float releaseMs,
    float makeupGainDB,
    N60CompressorTopology topology,
    bool programDependentRelease,
    float sidechainHighPassHz
) {
    if (snapshot == NULL || !isfinite(sampleRate) || sampleRate <= 0.0
        || !isfinite(thresholdDB) || thresholdDB < -96.0f || thresholdDB > 0.0f
        || !isfinite(ratio) || ratio < 1.0f || ratio > 100.0f
        || !isfinite(kneeWidthDB) || kneeWidthDB < 0.0f || kneeWidthDB > 24.0f
        || !isfinite(attackMs) || attackMs < 0.05f || attackMs > 1000.0f
        || !isfinite(releaseMs) || releaseMs < 1.0f || releaseMs > 5000.0f
        || !isfinite(makeupGainDB) || makeupGainDB < -24.0f || makeupGainDB > 24.0f
        || (topology != N60CompressorTopologyFeedForward && topology != N60CompressorTopologyFeedBack)
        || !isfinite(sidechainHighPassHz) || sidechainHighPassHz < 0.0f || sidechainHighPassHz > 300.0f) return false;

    N60CompressorSnapshot configured = {};
    configured.enabled = enabled;
    configured.topology = topology;
    configured.programDependentRelease = programDependentRelease;
    configured.thresholdDB = thresholdDB;
    configured.ratio = ratio;
    configured.kneeWidthDB = kneeWidthDB;
    configured.makeupGainDB = makeupGainDB;
    configured.attackCoefficient = coefficient_for_time_ms(sampleRate, attackMs);
    configured.releaseCoefficient = coefficient_for_time_ms(sampleRate, releaseMs);
    configured.releaseFastCoefficient = coefficient_for_time_ms(sampleRate, fmaxf(releaseMs * 0.5f, 1.0f));
    configured.releaseSlowCoefficient = coefficient_for_time_ms(sampleRate, fminf(releaseMs * 2.0f, 5000.0f));
    configured.sidechainHighPass = N60BiquadCoefficientsMakeIdentity();
    if (!valid_coefficient(configured.attackCoefficient)
        || !valid_coefficient(configured.releaseCoefficient)
        || !valid_coefficient(configured.releaseFastCoefficient)
        || !valid_coefficient(configured.releaseSlowCoefficient)) return false;
    if (sidechainHighPassHz > 0.0f) {
        if (sidechainHighPassHz >= sampleRate * 0.45
            || !N60BiquadDesign(N60BiquadFilterTypeHighPass, sampleRate, sidechainHighPassHz, 0.0, 0.7071067811865476, &configured.sidechainHighPass)) return false;
    }
    snapshot->compressor = configured;
    return true;
}

bool N60DynamicsSnapshotSetExpander(
    N60DynamicsSnapshot *snapshot,
    double sampleRate,
    bool enabled,
    float thresholdDB,
    float ratio,
    float rangeDB,
    float attackMs,
    float releaseMs
) {
    if (snapshot == NULL || !isfinite(sampleRate) || sampleRate <= 0.0
        || !isfinite(thresholdDB) || thresholdDB < -120.0f || thresholdDB > 0.0f
        || !isfinite(ratio) || ratio < 1.0f || ratio > 20.0f
        || !isfinite(rangeDB) || rangeDB < -96.0f || rangeDB > 0.0f
        || !isfinite(attackMs) || attackMs < 0.05f || attackMs > 1000.0f
        || !isfinite(releaseMs) || releaseMs < 1.0f || releaseMs > 5000.0f) return false;
    N60ExpanderSnapshot configured = {};
    configured.enabled = enabled;
    configured.thresholdDB = thresholdDB;
    configured.ratio = ratio;
    configured.rangeDB = rangeDB;
    configured.attackCoefficient = coefficient_for_time_ms(sampleRate, attackMs);
    configured.releaseCoefficient = coefficient_for_time_ms(sampleRate, releaseMs);
    if (!valid_coefficient(configured.attackCoefficient) || !valid_coefficient(configured.releaseCoefficient)) return false;
    snapshot->expander = configured;
    return true;
}

bool N60DynamicsSnapshotSetPauseGate(
    N60DynamicsSnapshot *snapshot,
    double sampleRate,
    bool enabled,
    float thresholdDBFS,
    float holdMs,
    float fadeOutAttackMs,
    float fadeInReleaseMs,
    float hysteresisDB
) {
    if (snapshot == NULL || !isfinite(sampleRate) || sampleRate <= 0.0
        || !isfinite(thresholdDBFS) || thresholdDBFS < -120.0f || thresholdDBFS > -20.0f
        || !isfinite(holdMs) || holdMs < 0.0f || holdMs > 5000.0f
        || !isfinite(fadeOutAttackMs) || fadeOutAttackMs < 0.05f || fadeOutAttackMs > 1000.0f
        || !isfinite(fadeInReleaseMs) || fadeInReleaseMs < 0.05f || fadeInReleaseMs > 5000.0f
        || !isfinite(hysteresisDB) || hysteresisDB < 0.0f || hysteresisDB > 24.0f) return false;
    double holdFramesDouble = sampleRate * ((double)holdMs / 1000.0);
    if (!isfinite(holdFramesDouble) || holdFramesDouble > (double)UINT32_MAX) return false;

    N60PauseGateSnapshot configured = {};
    configured.enabled = enabled;
    configured.thresholdDBFS = thresholdDBFS;
    configured.hysteresisDB = hysteresisDB;
    configured.holdFrames = (uint32_t)llround(holdFramesDouble);
    configured.fadeOutCoefficient = coefficient_for_time_ms(sampleRate, fadeOutAttackMs);
    configured.fadeInCoefficient = coefficient_for_time_ms(sampleRate, fadeInReleaseMs);
    configured.detectorAttackCoefficient = coefficient_for_time_ms(sampleRate, 1.0f);
    configured.detectorReleaseCoefficient = coefficient_for_time_ms(sampleRate, 10.0f);
    if (!valid_coefficient(configured.fadeOutCoefficient)
        || !valid_coefficient(configured.fadeInCoefficient)
        || !valid_coefficient(configured.detectorAttackCoefficient)
        || !valid_coefficient(configured.detectorReleaseCoefficient)) return false;
    snapshot->pauseGate = configured;
    return true;
}

bool N60DynamicsSnapshotIsValid(N60DynamicsSnapshot snapshot) {
    if (!valid_coefficient(snapshot.bypassTransitionCoefficient)) return false;
    if (snapshot.stereoMode.mode != N60StereoModeStereo
        && snapshot.stereoMode.mode != N60StereoModeWideMono
        && snapshot.stereoMode.mode != N60StereoModeTrueMono) return false;
    if (!isfinite(snapshot.stereoWidener.lowMidFrequencyHz)
        || snapshot.stereoWidener.lowMidFrequencyHz < 80.0 || snapshot.stereoWidener.lowMidFrequencyHz > 500.0
        || !isfinite(snapshot.stereoWidener.midHighFrequencyHz)
        || snapshot.stereoWidener.midHighFrequencyHz < 1500.0 || snapshot.stereoWidener.midHighFrequencyHz > 8000.0
        || snapshot.stereoWidener.lowMidFrequencyHz >= snapshot.stereoWidener.midHighFrequencyHz
        || !isfinite(snapshot.stereoWidener.lowWidth) || snapshot.stereoWidener.lowWidth < 0.0f || snapshot.stereoWidener.lowWidth > 1.0f
        || !isfinite(snapshot.stereoWidener.midWidth) || snapshot.stereoWidener.midWidth < 1.0f || snapshot.stereoWidener.midWidth > 2.0f
        || !isfinite(snapshot.stereoWidener.highWidth) || snapshot.stereoWidener.highWidth < 1.0f || snapshot.stereoWidener.highWidth > 2.0f
        || snapshot.stereoWidener.sectionCount > N60_MAX_CROSSOVER_SECTIONS) return false;
    for (uint32_t index = 0; index < snapshot.stereoWidener.sectionCount; ++index) {
        if (!N60BiquadCoefficientsAreFinite(snapshot.stereoWidener.lowPass[index])
            || !N60BiquadCoefficientsAreFinite(snapshot.stereoWidener.highPass[index])) return false;
    }
    if (!isfinite(snapshot.dcOffsetFilter.poleCoefficient) || snapshot.dcOffsetFilter.poleCoefficient <= 0.0f || snapshot.dcOffsetFilter.poleCoefficient >= 1.0f) return false;
    if (!isfinite(snapshot.infrasonicFilter.cutoffHz) || snapshot.infrasonicFilter.cutoffHz < 10.0 || snapshot.infrasonicFilter.cutoffHz > 30.0 || snapshot.infrasonicFilter.sectionCount > N60_MAX_INFRASONIC_SECTIONS) return false;
    for (uint32_t index = 0; index < snapshot.infrasonicFilter.sectionCount; ++index) {
        if (!N60BiquadCoefficientsAreFinite(snapshot.infrasonicFilter.highPass[index])) return false;
    }
    if (!isfinite(snapshot.mainsNotch.fundamentalHz)
        || snapshot.mainsNotch.fundamentalHz < 40.0 || snapshot.mainsNotch.fundamentalHz > 70.0
        || snapshot.mainsNotch.harmonicCount < 1 || snapshot.mainsNotch.harmonicCount > N60_MAX_MAINS_HARMONICS
        || !isfinite(snapshot.mainsNotch.q) || snapshot.mainsNotch.q < 5.0f || snapshot.mainsNotch.q > 60.0f) return false;
    for (uint32_t index = 0; index < snapshot.mainsNotch.harmonicCount; ++index) {
        if (!isfinite(snapshot.mainsNotch.depthsDB[index])
            || snapshot.mainsNotch.depthsDB[index] < -40.0f || snapshot.mainsNotch.depthsDB[index] > 0.0f
            || !mains_notch_coefficients_are_finite(snapshot.mainsNotch.filters[index])) return false;
    }
    if (!isfinite(snapshot.mainsHumDetector.searchCenterHz)
        || snapshot.mainsHumDetector.searchCenterHz < 47.0 || snapshot.mainsHumDetector.searchCenterHz > 63.0
        || !isfinite(snapshot.mainsHumDetector.searchStartHz)
        || !isfinite(snapshot.mainsHumDetector.binSpacingHz)
        || snapshot.mainsHumDetector.binSpacingHz <= 0.0
        || snapshot.mainsHumDetector.decimationFactor == 0
        || snapshot.mainsHumDetector.windowSamples == 0) return false;
    for (uint32_t index = 0; index < N60_MAINS_DETECTOR_BIN_COUNT; ++index) {
        if (!isfinite(snapshot.mainsHumDetector.oscillatorStepCos[index])
            || !isfinite(snapshot.mainsHumDetector.oscillatorStepSin[index])) return false;
    }
    if (!N60SpectralDenoiserSnapshotIsValid(snapshot.spectralDenoiser, snapshot.spectralDenoiser.sampleRate)) return false;
    if (!isfinite(snapshot.loudnessMatch.targetLUFS) || snapshot.loudnessMatch.targetLUFS < -24.0f || snapshot.loudnessMatch.targetLUFS > -10.0f
        || !isfinite(snapshot.loudnessMatch.maxCorrectionDB) || snapshot.loudnessMatch.maxCorrectionDB < 3.0f || snapshot.loudnessMatch.maxCorrectionDB > 20.0f
        || !valid_coefficient(snapshot.loudnessMatch.attackCoefficient)
        || !valid_coefficient(snapshot.loudnessMatch.releaseCoefficient)
        || !valid_coefficient(snapshot.loudnessMatch.measurementCoefficient)
        || !N60BiquadCoefficientsAreFinite(snapshot.loudnessMatch.kWeightHighPass)
        || !N60BiquadCoefficientsAreFinite(snapshot.loudnessMatch.kWeightShelf)) return false;
    if (!isfinite(snapshot.loudnessContour.strength) || snapshot.loudnessContour.strength < 0.0f || snapshot.loudnessContour.strength > 1.0f
        || !isfinite(snapshot.loudnessContour.fullContourMasterGainLinear) || snapshot.loudnessContour.fullContourMasterGainLinear <= 0.0f
        || !isfinite(snapshot.loudnessContour.flatContourMasterGainLinear) || snapshot.loudnessContour.flatContourMasterGainLinear <= snapshot.loudnessContour.fullContourMasterGainLinear
        || !N60BiquadCoefficientsAreFinite(snapshot.loudnessContour.lowShelf)
        || !N60BiquadCoefficientsAreFinite(snapshot.loudnessContour.highShelf)
        || (snapshot.loudnessContour.levelSource != N60LoudnessLevelSourceSystemVolume && snapshot.loudnessContour.levelSource != N60LoudnessLevelSourceIntegrated
            && snapshot.loudnessContour.levelSource != N60LoudnessLevelSourceCalibrated)
        || !isfinite(snapshot.loudnessContour.calibratedSeatLevelDB) || snapshot.loudnessContour.calibratedSeatLevelDB < 0.0f || snapshot.loudnessContour.calibratedSeatLevelDB > 140.0f
        || !isfinite(snapshot.loudnessContour.laterVolumeGainLinear) || snapshot.loudnessContour.laterVolumeGainLinear < 0.0f || snapshot.loudnessContour.laterVolumeGainLinear > 1.0f
        || !isfinite(snapshot.loudnessContour.referencePhons) || snapshot.loudnessContour.referencePhons < 60.0f || snapshot.loudnessContour.referencePhons > 95.0f
        || !isfinite(snapshot.loudnessContour.maxBoostDB) || snapshot.loudnessContour.maxBoostDB < 6.0f || snapshot.loudnessContour.maxBoostDB > 20.0f
        || !isfinite(snapshot.loudnessContour.maxCutDB) || snapshot.loudnessContour.maxCutDB < 0.0f || snapshot.loudnessContour.maxCutDB > 6.0f
        || !valid_coefficient(snapshot.loudnessContour.responseCoefficient)
        || !N60BiquadCoefficientsAreFinite(snapshot.loudnessContour.lowBandLowPass)
        || !N60BiquadCoefficientsAreFinite(snapshot.loudnessContour.highBandHighPass)) return false;
    if (!isfinite(snapshot.dialogueLeveler.bandLowHz) || !isfinite(snapshot.dialogueLeveler.bandHighHz)
        || snapshot.dialogueLeveler.bandLowHz < 100.0 || snapshot.dialogueLeveler.bandHighHz > 8000.0
        || snapshot.dialogueLeveler.bandLowHz >= snapshot.dialogueLeveler.bandHighHz
        || !isfinite(snapshot.dialogueLeveler.targetGapDB) || snapshot.dialogueLeveler.targetGapDB < 3.0f || snapshot.dialogueLeveler.targetGapDB > 20.0f
        || !isfinite(snapshot.dialogueLeveler.boostRatio) || snapshot.dialogueLeveler.boostRatio < 1.0f || snapshot.dialogueLeveler.boostRatio > 6.0f
        || !isfinite(snapshot.dialogueLeveler.maxBoostDB) || snapshot.dialogueLeveler.maxBoostDB < 0.0f || snapshot.dialogueLeveler.maxBoostDB > 15.0f
        || !isfinite(snapshot.dialogueLeveler.programGateThresholdDB) || snapshot.dialogueLeveler.programGateThresholdDB < -70.0f || snapshot.dialogueLeveler.programGateThresholdDB > -30.0f
        || !valid_coefficient(snapshot.dialogueLeveler.detectorCoefficient)
        || !valid_coefficient(snapshot.dialogueLeveler.attackCoefficient)
        || !valid_coefficient(snapshot.dialogueLeveler.releaseCoefficient)
        || !valid_coefficient(snapshot.dialogueLeveler.voiceEnvelopeCoefficient)
        || !valid_coefficient(snapshot.dialogueLeveler.voiceMeasurementCoefficient)
        || !valid_coefficient(snapshot.dialogueLeveler.modulationHighPassPole)
        || !valid_coefficient(snapshot.dialogueLeveler.modulationLowPassPole)
        || !isfinite(snapshot.dialogueLeveler.confidenceFloorIndex)
        || !isfinite(snapshot.dialogueLeveler.confidenceCeilingIndex)
        || snapshot.dialogueLeveler.confidenceFloorIndex < 0.0f
        || snapshot.dialogueLeveler.confidenceCeilingIndex <= snapshot.dialogueLeveler.confidenceFloorIndex
        || snapshot.dialogueLeveler.confidenceCeilingIndex > 1.0f
        || !isfinite(snapshot.dialogueLeveler.minConfidence) || snapshot.dialogueLeveler.minConfidence < 0.0f || snapshot.dialogueLeveler.minConfidence > 1.0f
        || !N60BiquadCoefficientsAreFinite(snapshot.dialogueLeveler.bandHighPass)
        || !N60BiquadCoefficientsAreFinite(snapshot.dialogueLeveler.bandLowPass)) return false;
    if (!N60DynamicEQSnapshotIsValid(snapshot.dynamicEQ)) return false;
    if (!isfinite(snapshot.deHarsh.frequencyHz) || snapshot.deHarsh.frequencyHz < 1500.0 || snapshot.deHarsh.frequencyHz > 10000.0
        || !isfinite(snapshot.deHarsh.amountDB) || snapshot.deHarsh.amountDB < -6.0f || snapshot.deHarsh.amountDB > 0.0f
        || !N60BiquadCoefficientsAreFinite(snapshot.deHarsh.highShelf)) return false;
    if (!isfinite(snapshot.deEsser.frequencyHz)
        || snapshot.deEsser.frequencyHz < 2000.0 || snapshot.deEsser.frequencyHz > 10000.0
        || !isfinite(snapshot.deEsser.thresholdDB)
        || snapshot.deEsser.thresholdDB < -60.0f || snapshot.deEsser.thresholdDB > 0.0f
        || snapshot.deEsser.ratio < 1.0f || snapshot.deEsser.ratio > 20.0f
        || !isfinite(snapshot.deEsser.rangeDB) || snapshot.deEsser.rangeDB < -24.0f || snapshot.deEsser.rangeDB > 0.0f
        || !isfinite(snapshot.deEsser.detectionQ) || snapshot.deEsser.detectionQ < 0.5f || snapshot.deEsser.detectionQ > 8.0f
        || !valid_coefficient(snapshot.deEsser.attackCoefficient)
        || !valid_coefficient(snapshot.deEsser.releaseCoefficient)
        || !N60BiquadCoefficientsAreFinite(snapshot.deEsser.sidechainHighPass)
        || !N60BiquadCoefficientsAreFinite(snapshot.deEsser.sidechainLowPass)) return false;
    if (!isfinite(snapshot.multibandCompressor.lowMidFrequencyHz)
        || !isfinite(snapshot.multibandCompressor.midHighFrequencyHz)
        || snapshot.multibandCompressor.lowMidFrequencyHz >= snapshot.multibandCompressor.midHighFrequencyHz
        || snapshot.multibandCompressor.lowSectionCount > N60_MAX_CROSSOVER_SECTIONS
        || snapshot.multibandCompressor.highSectionCount > N60_MAX_CROSSOVER_SECTIONS) return false;
    for (uint32_t band = 0; band < N60_MULTIBAND_BAND_COUNT; ++band) {
        if (!isfinite(snapshot.multibandCompressor.thresholdDB[band])
            || snapshot.multibandCompressor.thresholdDB[band] < -60.0f || snapshot.multibandCompressor.thresholdDB[band] > 0.0f
            || !isfinite(snapshot.multibandCompressor.ratio[band]) || snapshot.multibandCompressor.ratio[band] < 1.0f || snapshot.multibandCompressor.ratio[band] > 20.0f
            || !isfinite(snapshot.multibandCompressor.kneeWidthDB[band]) || snapshot.multibandCompressor.kneeWidthDB[band] < 0.0f || snapshot.multibandCompressor.kneeWidthDB[band] > 20.0f
            || !isfinite(snapshot.multibandCompressor.makeupGainDB[band]) || snapshot.multibandCompressor.makeupGainDB[band] < -12.0f || snapshot.multibandCompressor.makeupGainDB[band] > 12.0f
            || !valid_coefficient(snapshot.multibandCompressor.attackCoefficient[band])
            || !valid_coefficient(snapshot.multibandCompressor.releaseCoefficient[band])
            || !N60BiquadCoefficientsAreFinite(snapshot.multibandCompressor.sidechainHighPass[band])) return false;
    }
    for (uint32_t index = 0; index < snapshot.multibandCompressor.lowSectionCount; ++index) {
        if (!N60BiquadCoefficientsAreFinite(snapshot.multibandCompressor.lowPass[index])) return false;
    }
    for (uint32_t index = 0; index < snapshot.multibandCompressor.highSectionCount; ++index) {
        if (!N60BiquadCoefficientsAreFinite(snapshot.multibandCompressor.highPass[index])) return false;
    }
    if (snapshot.compressor.ratio < 1.0f || snapshot.compressor.ratio > 100.0f
        || (snapshot.compressor.topology != N60CompressorTopologyFeedForward && snapshot.compressor.topology != N60CompressorTopologyFeedBack)
        || !isfinite(snapshot.compressor.thresholdDB)
        || !isfinite(snapshot.compressor.kneeWidthDB)
        || !isfinite(snapshot.compressor.makeupGainDB)
        || !valid_coefficient(snapshot.compressor.attackCoefficient)
        || !valid_coefficient(snapshot.compressor.releaseCoefficient)
        || !valid_coefficient(snapshot.compressor.releaseFastCoefficient)
        || !valid_coefficient(snapshot.compressor.releaseSlowCoefficient)
        || !N60BiquadCoefficientsAreFinite(snapshot.compressor.sidechainHighPass)) return false;
    if (snapshot.expander.ratio < 1.0f || snapshot.expander.ratio > 20.0f
        || snapshot.expander.rangeDB > 0.0f
        || !isfinite(snapshot.expander.thresholdDB)
        || !isfinite(snapshot.expander.rangeDB)
        || !valid_coefficient(snapshot.expander.attackCoefficient)
        || !valid_coefficient(snapshot.expander.releaseCoefficient)) return false;
    if (!isfinite(snapshot.pauseGate.thresholdDBFS)
        || !isfinite(snapshot.pauseGate.hysteresisDB)
        || snapshot.pauseGate.hysteresisDB < 0.0f
        || !valid_coefficient(snapshot.pauseGate.fadeOutCoefficient)
        || !valid_coefficient(snapshot.pauseGate.fadeInCoefficient)
        || !valid_coefficient(snapshot.pauseGate.detectorAttackCoefficient)
        || !valid_coefficient(snapshot.pauseGate.detectorReleaseCoefficient)) return false;
    return true;
}

