// Port of the legacy header-only N60MultiSubOptimizer.h (E21 S12 part 9): the same C names and arithmetic, now out of line in the core.
// Offline design maths except the MIMO FIR runtime, which allocates only in Create and never in ProcessBlock.
#include "n60/multisub_optimizer.h"

#include <float.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

N60MultiSubOptimizationSettings N60MultiSubOptimizationSettingsMakeDefault(void) {
    return (N60MultiSubOptimizationSettings){
        .minimumGainDB = -12.0f,
        .maximumGainDB = 3.0f,
        .gainStepDB = 1.0f,
        .maximumAdditionalDelayMs = 20.0f,
        .delayStepMs = 0.25f,
        .coordinatePasses = 3u,
        .targetErrorWeight = 1.0f,
        .seatVarianceWeight = 1.5f,
        .boostRegularization = 0.02f,
        .minimumEQDB = -8.0f,
        .maximumEQDB = 3.0f,
        .eqStepDB = 1.0f,
        .eqPasses = 2u,
        .eqRegularization = 0.03f,
        .eqSmoothness = 0.08f,
        .searchStarts = 12u,
        .searchRounds = 24u,
        .searchEvaluationBudget = 2000000u,
        .maximumEQSlopeDBPerOctave = 12.0f,
        .eqSearchRounds = 8u,
        .eqSearchEvaluationBudget = 4000000u,
    };
}

bool N60MultiSubOptimizationSettingsIsValid(
    N60MultiSubOptimizationSettings settings
) {
    return isfinite(settings.minimumGainDB)
        && isfinite(settings.maximumGainDB)
        && settings.maximumGainDB >= settings.minimumGainDB
        && isfinite(settings.gainStepDB)
        && settings.gainStepDB > 0.0f
        && isfinite(settings.maximumAdditionalDelayMs)
        && settings.maximumAdditionalDelayMs >= 0.0f
        && isfinite(settings.delayStepMs)
        && settings.delayStepMs > 0.0f
        && settings.coordinatePasses > 0u
        && settings.coordinatePasses <= 8u
        && isfinite(settings.targetErrorWeight)
        && settings.targetErrorWeight > 0.0f
        && isfinite(settings.seatVarianceWeight)
        && settings.seatVarianceWeight >= 0.0f
        && isfinite(settings.boostRegularization)
        && settings.boostRegularization >= 0.0f
        && isfinite(settings.minimumEQDB)
        && isfinite(settings.maximumEQDB)
        && settings.maximumEQDB >= settings.minimumEQDB
        && isfinite(settings.eqStepDB)
        && settings.eqStepDB > 0.0f
        && settings.eqPasses <= 8u
        && isfinite(settings.eqRegularization)
        && settings.eqRegularization >= 0.0f
        && isfinite(settings.eqSmoothness)
        && settings.eqSmoothness >= 0.0f
        && settings.searchStarts >= 1u && settings.searchStarts <= 64u
        && settings.searchRounds >= 1u && settings.searchRounds <= 64u
        && settings.searchEvaluationBudget > 0u
        && settings.maximumEQDB <= 3.0f
        && settings.minimumEQDB >= -12.0f
        && isfinite(settings.maximumEQSlopeDBPerOctave)
        && settings.maximumEQSlopeDBPerOctave >= 0.0f
        && settings.eqSearchRounds >= 1u && settings.eqSearchRounds <= 32u
        && settings.eqSearchEvaluationBudget > 0u
        && (settings.maximumEQDB - settings.minimumEQDB) / settings.eqStepDB
            < (float)(N60_CORRECT_MULTISUB_MAX_EQ_LEVELS - 1u)
        && settings.maximumAdditionalDelayMs / settings.delayStepMs
            < (float)(N60_CORRECT_MULTISUB_MAX_DELAYS - 1u)
        && (settings.maximumGainDB - settings.minimumGainDB) / settings.gainStepDB
            < (float)(N60_CORRECT_MULTISUB_MAX_GAINS - 1u);
}

bool N60MultiSubFindSourceIndices(
    const N60MultichannelCalibrationMatrix * N60_NONNULL matrix,
    uint32_t subwooferCount,
    uint32_t * N60_NONNULL sourceIndices
) {
    if (matrix == NULL
        || sourceIndices == NULL
        || subwooferCount == 0u
        || subwooferCount > N60_CALIBRATION_MAX_SUBWOOFERS) {
        return false;
    }
    for (uint32_t sub = 0; sub < subwooferCount; ++sub) {
        const int32_t index = N60MultichannelCalibrationSourceIndexForSubwoofer(matrix, sub);
        if (index < 0) return false;
        sourceIndices[sub] = (uint32_t)index;
    }
    return true;
}

void N60MultiSubComplexContribution(
    const N60MultichannelCalibrationMatrix * N60_NONNULL matrix,
    const N60CalibrationMeasuredResponse * N60_NONNULL response,
    uint32_t frequencyIndex,
    float gainDB,
    float additionalDelayMs,
    bool polarityInverted,
    float eqDB,
    double * N60_NONNULL realOut,
    double * N60_NONNULL imaginaryOut
) {
    const double frequencyHz = matrix->frequenciesHz[frequencyIndex];
    const double magnitudeLinear = pow(
        10.0,
        ((double)response->magnitudeDB[frequencyIndex] + (double)gainDB + (double)eqDB) / 20.0
    );
    const double measuredDelaySeconds = (double)response->directArrivalFrame / matrix->sampleRate;
    const double additionalDelaySeconds = (double)additionalDelayMs * 0.001;
    double phase = (double)response->phaseRadians[frequencyIndex]
        - 2.0 * N60_MULTI_SUB_PI * frequencyHz * (measuredDelaySeconds + additionalDelaySeconds);
    if (polarityInverted) phase += N60_MULTI_SUB_PI;
    *realOut = magnitudeLinear * cos(phase);
    *imaginaryOut = magnitudeLinear * sin(phase);
}

bool N60MultiSubEvaluateFrequency(
    const N60MultichannelCalibrationMatrix * N60_NONNULL matrix,
    const uint32_t * N60_NONNULL sourceIndices,
    uint32_t subwooferCount,
    const float * N60_NONNULL targetMagnitudeDB,
    const N60MultiSubOptimizationSettings * N60_NONNULL settings,
    const N60MultiSubOptimizationResult * N60_NONNULL result,
    uint32_t frequencyIndex,
    float * N60_NONNULL targetErrorOut,
    float * N60_NONNULL seatVarianceOut
) {
    if (matrix == NULL
        || sourceIndices == NULL
        || targetMagnitudeDB == NULL
        || settings == NULL
        || result == NULL
        || targetErrorOut == NULL
        || seatVarianceOut == NULL
        || frequencyIndex >= matrix->frequencyCount) {
        return false;
    }

    const float totalWeight = N60CalibrationIncludedWeight(matrix);
    if (!isfinite(totalWeight) || totalWeight <= 0.0f) return false;

    float seatDB[N60_CALIBRATION_MAX_SEATS] = {};
    float weightedMeanDB = 0.0f;
    for (uint32_t seat = 0; seat < matrix->seatCount; ++seat) {
        if (!matrix->seats[seat].included || matrix->seats[seat].weight <= 0.0f) continue;
        double sumReal = 0.0;
        double sumImaginary = 0.0;
        for (uint32_t sub = 0; sub < subwooferCount; ++sub) {
            const N60CalibrationMeasuredResponse *response =
                &matrix->responses[sourceIndices[sub]][seat];
            if (!response->valid) return false;
            double real = 0.0;
            double imaginary = 0.0;
            N60MultiSubComplexContribution(
                matrix,
                response,
                frequencyIndex,
                result->gainDB[sub],
                result->additionalDelayMs[sub],
                result->polarityInverted[sub],
                result->perSubEQTargetDB[sub][frequencyIndex],
                &real,
                &imaginary
            );
            sumReal += real;
            sumImaginary += imaginary;
        }
        const double magnitude = hypot(sumReal, sumImaginary);
        const float db = (float)(20.0 * log10(fmax(magnitude, 1.0e-12)));
        seatDB[seat] = db;
        weightedMeanDB += db * (matrix->seats[seat].weight / totalWeight);
    }

    float variance = 0.0f;
    float targetError = 0.0f;
    for (uint32_t seat = 0; seat < matrix->seatCount; ++seat) {
        if (!matrix->seats[seat].included || matrix->seats[seat].weight <= 0.0f) continue;
        const float normalized = matrix->seats[seat].weight / totalWeight;
        const float meanDifference = seatDB[seat] - weightedMeanDB;
        const float targetDifference = seatDB[seat] - targetMagnitudeDB[frequencyIndex];
        variance += normalized * meanDifference * meanDifference;
        targetError += normalized * targetDifference * targetDifference;
    }
    *targetErrorOut = targetError;
    *seatVarianceOut = variance;
    return true;
}

float N60MultiSubEvaluateObjective(
    const N60MultichannelCalibrationMatrix * N60_NONNULL matrix,
    const uint32_t * N60_NONNULL sourceIndices,
    uint32_t subwooferCount,
    const float * N60_NONNULL targetMagnitudeDB,
    const N60MultiSubOptimizationSettings * N60_NONNULL settings,
    const N60MultiSubOptimizationResult * N60_NONNULL result,
    float * N60_NULLABLE targetErrorOut,
    float * N60_NULLABLE seatVarianceOut
) {
    if (matrix == NULL
        || sourceIndices == NULL
        || targetMagnitudeDB == NULL
        || settings == NULL
        || result == NULL) {
        return INFINITY;
    }

    float targetError = 0.0f;
    float variance = 0.0f;
    for (uint32_t frequency = 0; frequency < matrix->frequencyCount; ++frequency) {
        float binError = 0.0f;
        float binVariance = 0.0f;
        if (!N60MultiSubEvaluateFrequency(
                matrix,
                sourceIndices,
                subwooferCount,
                targetMagnitudeDB,
                settings,
                result,
                frequency,
                &binError,
                &binVariance)) {
            return INFINITY;
        }
        targetError += binError / (float)matrix->frequencyCount;
        variance += binVariance / (float)matrix->frequencyCount;
    }

    float regularization = 0.0f;
    for (uint32_t sub = 0; sub < subwooferCount; ++sub) {
        const float boost = fmaxf(0.0f, result->gainDB[sub]);
        regularization += settings->boostRegularization * boost * boost;
        for (uint32_t frequency = 0; frequency < matrix->frequencyCount; ++frequency) {
            const float eq = result->perSubEQTargetDB[sub][frequency];
            regularization += settings->eqRegularization * eq * eq
                / (float)(subwooferCount * matrix->frequencyCount);
            if (frequency > 0u) {
                const float delta = eq - result->perSubEQTargetDB[sub][frequency - 1u];
                regularization += settings->eqSmoothness * delta * delta
                    / (float)(subwooferCount * matrix->frequencyCount);
            }
        }
    }

    if (targetErrorOut != NULL) *targetErrorOut = targetError;
    if (seatVarianceOut != NULL) *seatVarianceOut = variance;
    return settings->targetErrorWeight * targetError
        + settings->seatVarianceWeight * variance
        + regularization;
}

/// Builds the unit-gain response table and runs the core search (n60_correct_multisub_search). Fills gain,
/// delay and polarity of `result`; the EQ target stays zero. Control-plane only: it allocates.
bool N60MultiSubSearchDelayGainPolarity(
    const N60MultichannelCalibrationMatrix * N60_NONNULL matrix,
    const uint32_t * N60_NONNULL sourceIndices,
    uint32_t subwooferCount,
    const float * N60_NONNULL targetMagnitudeDB,
    const N60MultiSubOptimizationSettings * N60_NONNULL settings,
    N60MultiSubOptimizationResult * N60_NONNULL result
) {
    const uint32_t seats = matrix->seatCount;
    const uint32_t bins = matrix->frequencyCount;
    const size_t tableCount = (size_t)subwooferCount * seats * bins;
    const uint32_t delaySteps = (uint32_t)floorf(
        settings->maximumAdditionalDelayMs / settings->delayStepMs + 0.5f);
    const uint32_t gainSteps = (uint32_t)floorf(
        (settings->maximumGainDB - settings->minimumGainDB) / settings->gainStepDB + 0.5f);
    double *storage = (double *)malloc(
        (2u * tableCount + 2u * (size_t)bins + seats + (size_t)delaySteps + 1u + (size_t)gainSteps + 1u)
        * sizeof(double));
    if (storage == NULL) return false;
    double *re = storage;
    double *im = re + tableCount;
    double *frequency = im + tableCount;
    double *target = frequency + bins;
    double *weight = target + bins;
    double *delay = weight + seats;
    double *gain = delay + delaySteps + 1u;

    bool ok = true;
    for (uint32_t sub = 0; sub < subwooferCount && ok; ++sub) {
        for (uint32_t seat = 0; seat < seats && ok; ++seat) {
            const N60CalibrationMeasuredResponse *response = &matrix->responses[sourceIndices[sub]][seat];
            const bool used = matrix->seats[seat].included && matrix->seats[seat].weight > 0.0f;
            if (used && !response->valid) ok = false;
            for (uint32_t bin = 0; bin < bins; ++bin) {
                const size_t index = ((size_t)sub * seats + seat) * bins + bin;
                double real = 0.0, imaginary = 0.0;
                if (used) {
                    N60MultiSubComplexContribution(matrix, response, bin, 0.0f, 0.0f, false, 0.0f, &real, &imaginary);
                }
                re[index] = real;
                im[index] = imaginary;
            }
        }
    }
    for (uint32_t bin = 0; bin < bins; ++bin) {
        frequency[bin] = matrix->frequenciesHz[bin];
        target[bin] = targetMagnitudeDB[bin];
    }
    for (uint32_t seat = 0; seat < seats; ++seat) {
        const bool used = matrix->seats[seat].included && matrix->seats[seat].weight > 0.0f;
        weight[seat] = used ? (double)matrix->seats[seat].weight : 0.0;
    }
    for (uint32_t step = 0; step <= delaySteps; ++step) {
        delay[step] = 0.001 * (double)fminf(settings->maximumAdditionalDelayMs, (float)step * settings->delayStepMs);
    }
    for (uint32_t step = 0; step <= gainSteps; ++step) {
        gain[step] = (double)fminf(settings->maximumGainDB, settings->minimumGainDB + (float)step * settings->gainStepDB);
    }

    n60_correct_multisub_result found;
    memset(&found, 0, sizeof found);
    if (ok) {
        n60_correct_multisub_problem problem;
        memset(&problem, 0, sizeof problem);
        problem.struct_size = sizeof problem;
        problem.sub_count = subwooferCount;
        problem.seat_count = seats;
        problem.bin_count = bins;
        problem.response_re = re;
        problem.response_im = im;
        problem.frequency_hz = frequency;
        problem.target_db = target;
        problem.seat_weight = weight;
        problem.delay_seconds = delay;
        problem.delay_count = delaySteps + 1u;
        problem.gain_db = gain;
        problem.gain_count = gainSteps + 1u;
        problem.target_error_weight = settings->targetErrorWeight;
        problem.seat_variance_weight = settings->seatVarianceWeight;
        problem.boost_regularisation = settings->boostRegularization;
        problem.greedy_passes = settings->coordinatePasses;
        problem.starts = settings->searchStarts;
        problem.rounds = settings->searchRounds;
        problem.evaluation_budget = settings->searchEvaluationBudget;
        ok = n60_correct_multisub_search(&problem, &found) == N60_CORRECT_OK;
    }
    if (ok) {
        for (uint32_t sub = 0; sub < subwooferCount; ++sub) {
            result->gainDB[sub] = (float)gain[found.gain_index[sub]];
            result->additionalDelayMs[sub] = fminf(
                settings->maximumAdditionalDelayMs,
                (float)found.delay_index[sub] * settings->delayStepMs);
            result->polarityInverted[sub] = found.polarity[sub] != 0u;
        }
        result->searchEvaluations = found.evaluations;
        result->searchStartsRun = found.starts_run;
        result->searchBudgetExhausted = found.budget_exhausted != 0u;
    }
    free(storage);
    return ok;
}

/// Offline only: never call from a render callback (it allocates).
/// Builds the final-response table (gain, delay and polarity of `result` applied, EQ 0 dB) and runs the core EQ
/// search (n60_correct_multisub_eq_search). Fills perSubEQTargetDB. Control-plane only: it allocates.
bool N60MultiSubSearchEQ(
    const N60MultichannelCalibrationMatrix * N60_NONNULL matrix,
    const uint32_t * N60_NONNULL sourceIndices,
    uint32_t subwooferCount,
    const float * N60_NONNULL targetMagnitudeDB,
    const N60MultiSubOptimizationSettings * N60_NONNULL settings,
    N60MultiSubOptimizationResult * N60_NONNULL result
) {
    const uint32_t seats = matrix->seatCount;
    const uint32_t bins = matrix->frequencyCount;
    if (bins > N60_CORRECT_MULTISUB_MAX_EQ_BINS) return false;
    const size_t tableCount = (size_t)subwooferCount * seats * bins;
    const uint32_t eqSteps = (uint32_t)floorf(
        (settings->maximumEQDB - settings->minimumEQDB) / settings->eqStepDB + 0.5f);
    double *storage = (double *)malloc(
        (2u * tableCount + 3u * (size_t)bins + seats + (size_t)eqSteps + 1u) * sizeof(double));
    n60_correct_multisub_eq_result *found = (n60_correct_multisub_eq_result *)malloc(sizeof *found);
    if (storage == NULL || found == NULL) {
        free(storage);
        free(found);
        return false;
    }
    double *re = storage;
    double *im = re + tableCount;
    double *frequency = im + tableCount;
    double *target = frequency + bins;
    double *weight = target + bins;
    double *eq = weight + seats;

    bool ok = true;
    for (uint32_t sub = 0; sub < subwooferCount && ok; ++sub) {
        for (uint32_t seat = 0; seat < seats && ok; ++seat) {
            const N60CalibrationMeasuredResponse *response = &matrix->responses[sourceIndices[sub]][seat];
            const bool used = matrix->seats[seat].included && matrix->seats[seat].weight > 0.0f;
            if (used && !response->valid) ok = false;
            for (uint32_t bin = 0; bin < bins; ++bin) {
                const size_t index = ((size_t)sub * seats + seat) * bins + bin;
                double real = 0.0, imaginary = 0.0;
                if (used) {
                    N60MultiSubComplexContribution(
                        matrix, response, bin, result->gainDB[sub], result->additionalDelayMs[sub],
                        result->polarityInverted[sub], 0.0f, &real, &imaginary);
                }
                re[index] = real;
                im[index] = imaginary;
            }
        }
    }
    for (uint32_t bin = 0; bin < bins; ++bin) {
        frequency[bin] = matrix->frequenciesHz[bin];
        target[bin] = targetMagnitudeDB[bin];
    }
    for (uint32_t seat = 0; seat < seats; ++seat) {
        const bool used = matrix->seats[seat].included && matrix->seats[seat].weight > 0.0f;
        weight[seat] = used ? (double)matrix->seats[seat].weight : 0.0;
    }
    for (uint32_t step = 0; step <= eqSteps; ++step) {
        eq[step] = (double)fminf(settings->maximumEQDB, settings->minimumEQDB + (float)step * settings->eqStepDB);
    }
    if (ok) {
        n60_correct_multisub_eq_problem problem;
        memset(&problem, 0, sizeof problem);
        problem.struct_size = sizeof problem;
        problem.sub_count = subwooferCount;
        problem.seat_count = seats;
        problem.bin_count = bins;
        problem.response_re = re;
        problem.response_im = im;
        problem.frequency_hz = frequency;
        problem.target_db = target;
        problem.seat_weight = weight;
        problem.eq_db = eq;
        problem.eq_count = eqSteps + 1u;
        problem.target_error_weight = settings->targetErrorWeight;
        problem.seat_variance_weight = settings->seatVarianceWeight;
        problem.eq_regularisation = settings->eqRegularization;
        problem.eq_smoothness = settings->eqSmoothness;
        problem.max_slope_db_per_octave = settings->maximumEQSlopeDBPerOctave;
        problem.null_guard_db = 10.0;
        problem.passes = settings->eqPasses;
        problem.rounds = settings->eqSearchRounds;
        problem.evaluation_budget = settings->eqSearchEvaluationBudget;
        ok = n60_correct_multisub_eq_search(&problem, found) == N60_CORRECT_OK;
    }
    if (ok) {
        for (uint32_t sub = 0; sub < subwooferCount; ++sub) {
            for (uint32_t bin = 0; bin < bins; ++bin) {
                result->perSubEQTargetDB[sub][bin] = (float)eq[found->eq_index[sub][bin]];
            }
        }
        result->eqSearchEvaluations = found->evaluations;
        result->eqSearchBudgetExhausted = found->budget_exhausted != 0u;
    }
    free(storage);
    free(found);
    return ok;
}

/// Offline/control-plane coordinate optimizer. It first alternates polarity/delay
/// and broad gain per physical sub, then derives a smooth bounded frequency-domain
/// correction target per sub. The EQ target is intentionally a design target, not
/// a realtime graphic EQ; a later bounded PEQ/FIR fitter converts it into deployable
/// filters while preserving the PR55 per-sub processing contract.
bool N60MultiSubOptimize(
    const N60MultichannelCalibrationMatrix * N60_NONNULL matrix,
    uint32_t subwooferCount,
    const float * N60_NONNULL targetMagnitudeDB,
    N60MultiSubOptimizationSettings settings,
    N60MultiSubOptimizationResult * N60_NONNULL resultOut
) {
    if (matrix == NULL
        || targetMagnitudeDB == NULL
        || resultOut == NULL
        || subwooferCount == 0u
        || subwooferCount > N60_CALIBRATION_MAX_SUBWOOFERS
        || !N60MultiSubOptimizationSettingsIsValid(settings)
        || !N60MultichannelCalibrationMatrixIsValid(matrix, subwooferCount)) {
        return false;
    }
    for (uint32_t frequency = 0; frequency < matrix->frequencyCount; ++frequency) {
        if (!isfinite(targetMagnitudeDB[frequency])) return false;
    }

    uint32_t sourceIndices[N60_CALIBRATION_MAX_SUBWOOFERS] = {};
    if (!N60MultiSubFindSourceIndices(matrix, subwooferCount, sourceIndices)) return false;

    N60MultiSubOptimizationResult result = {};
    result.subwooferCount = subwooferCount;
    result.frequencyCount = matrix->frequencyCount;

    if (!N60MultiSubSearchDelayGainPolarity(
            matrix, sourceIndices, subwooferCount, targetMagnitudeDB, &settings, &result)) {
        return false;
    }

    if (settings.eqPasses > 0u
        && !N60MultiSubSearchEQ(matrix, sourceIndices, subwooferCount, targetMagnitudeDB, &settings, &result)) {
        return false;
    }

    result.objective = N60MultiSubEvaluateObjective(
        matrix,
        sourceIndices,
        subwooferCount,
        targetMagnitudeDB,
        &settings,
        &result,
        &result.weightedTargetErrorDBSquared,
        &result.seatVarianceDBSquared
    );
    if (!isfinite(result.objective)) return false;
    *resultOut = result;
    return true;
}

