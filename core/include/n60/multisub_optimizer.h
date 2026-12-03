#ifndef N60MultiSubOptimizer_h
#define N60MultiSubOptimizer_h

#include "n60/nullability.h"
#include <float.h>
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>

#include "n60/multichannel_calibration.h"
#include "n60/correct.h"

#ifdef __cplusplus
extern "C" {
#endif

#define N60_MULTI_SUB_PI 3.14159265358979323846

typedef struct {
    float minimumGainDB;
    float maximumGainDB;
    float gainStepDB;
    float maximumAdditionalDelayMs;
    float delayStepMs;
    uint32_t coordinatePasses;
    float targetErrorWeight;
    float seatVarianceWeight;
    float boostRegularization;
    float minimumEQDB;
    float maximumEQDB;
    float eqStepDB;
    uint32_t eqPasses;
    float eqRegularization;
    float eqSmoothness;
    /// E8 A6a: multi-start search of the delay, gain and polarity grid (n60/correct.h section 6).
    uint32_t searchStarts;
    uint32_t searchRounds;
    uint32_t searchEvaluationBudget;
    /// E8 A6b: EQ stage search (n60/correct.h section 6). Adjacent bins differ by at most this slope (or one grid step).
    float maximumEQSlopeDBPerOctave;
    uint32_t eqSearchRounds;
    uint32_t eqSearchEvaluationBudget;
} N60MultiSubOptimizationSettings;

typedef struct {
    uint32_t subwooferCount;
    uint32_t frequencyCount;
    float gainDB[N60_CALIBRATION_MAX_SUBWOOFERS];
    float additionalDelayMs[N60_CALIBRATION_MAX_SUBWOOFERS];
    bool polarityInverted[N60_CALIBRATION_MAX_SUBWOOFERS];
    /// Frequency-domain correction targets for the later bounded PEQ/FIR fitter.
    /// They are not raw realtime filters and must not be applied sample-by-sample.
    float perSubEQTargetDB[N60_CALIBRATION_MAX_SUBWOOFERS][N60_CALIBRATION_MAX_FREQUENCY_BINS];
    float objective;
    float weightedTargetErrorDBSquared;
    float seatVarianceDBSquared;
    /// Search diagnostics (A6a): candidate evaluations, starts run, and whether the budget stopped the search.
    uint64_t searchEvaluations;
    uint32_t searchStartsRun;
    bool searchBudgetExhausted;
    /// EQ stage diagnostics (A6b): bin evaluations, and whether the budget stopped the search.
    uint64_t eqSearchEvaluations;
    bool eqSearchBudgetExhausted;
} N60MultiSubOptimizationResult;

N60MultiSubOptimizationSettings N60MultiSubOptimizationSettingsMakeDefault(void);

bool N60MultiSubOptimizationSettingsIsValid(
    N60MultiSubOptimizationSettings settings
);

bool N60MultiSubFindSourceIndices(
    const N60MultichannelCalibrationMatrix * N60_NONNULL matrix,
    uint32_t subwooferCount,
    uint32_t * N60_NONNULL sourceIndices
);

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
);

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
);

float N60MultiSubEvaluateObjective(
    const N60MultichannelCalibrationMatrix * N60_NONNULL matrix,
    const uint32_t * N60_NONNULL sourceIndices,
    uint32_t subwooferCount,
    const float * N60_NONNULL targetMagnitudeDB,
    const N60MultiSubOptimizationSettings * N60_NONNULL settings,
    const N60MultiSubOptimizationResult * N60_NONNULL result,
    float * N60_NULLABLE targetErrorOut,
    float * N60_NULLABLE seatVarianceOut
);

/// Builds the unit-gain response table and runs the core search (n60_correct_multisub_search). Fills gain,
/// delay and polarity of `result`; the EQ target stays zero. Control-plane only: it allocates.
bool N60MultiSubSearchDelayGainPolarity(
    const N60MultichannelCalibrationMatrix * N60_NONNULL matrix,
    const uint32_t * N60_NONNULL sourceIndices,
    uint32_t subwooferCount,
    const float * N60_NONNULL targetMagnitudeDB,
    const N60MultiSubOptimizationSettings * N60_NONNULL settings,
    N60MultiSubOptimizationResult * N60_NONNULL result
);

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
);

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
);

#ifdef __cplusplus
}
#endif

#endif

