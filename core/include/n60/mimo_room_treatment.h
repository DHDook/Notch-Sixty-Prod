#ifndef N60MIMORoomTreatment_h
#define N60MIMORoomTreatment_h

#include "n60/nullability.h"
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>

#include "n60/mimo_correction.h"

#ifdef __cplusplus
extern "C" {
#endif

#define N60_MIMO_ROOM_TREATMENT_DEFAULT_MIN_HZ 20.0
#define N60_MIMO_ROOM_TREATMENT_DEFAULT_MAX_HZ 150.0
#define N60_MIMO_ROOM_TREATMENT_ROBUSTNESS_CASES 4u
#define N60_MIMO_ROOM_TREATMENT_EPSILON 1.0e-18

typedef struct {
    double regularization;
    double maximumCoefficientGainDB;
    /// Bound on sum_s |C[s,t]|^2 for every target column, expressed as power gain.
    double maximumAggregateSourceGainDB;
    /// Bound on sum_t |C[s,t]|^2 for each physical actuator/source. This is a
    /// frequency-domain source-effort proxy; a later hardware layer can tighten
    /// it with measured driver excursion/thermal models.
    double maximumPerSourcePowerGainDB;
    /// Conservative attenuation applied to the weighted geometric-mean target.
    double targetHeadroomDB;
    double minimumPredictedImprovementDB;
    /// Positive value allows a small worst-case degradation under deterministic
    /// plant perturbation. Zero requires every robustness case to be no worse
    /// than the untreated field relative to the same target.
    double maximumRobustnessDegradationDB;
    double robustnessMagnitudeFraction;
    double robustnessPhaseDegrees;
    double minimumColumnSafetyScale;
} N60MIMORoomTreatmentSettings;

typedef struct {
    bool accepted;
    double targetMagnitudeMean;
    double untreatedResidualPower;
    double candidateResidualPower;
    double candidateImprovementDB;
    double worstCaseRelativeDegradationDB;
    double maximumCoefficientMagnitude;
    double maximumColumnPower;
    double maximumPerSourcePower;
    double minimumAppliedSafetyScale;
} N60MIMORoomTreatmentFrequencyReport;

typedef struct {
    uint32_t sourceCount;
    uint32_t measurementCount;
    uint32_t frequencyCount;
    uint32_t acceptedFrequencyCount;
    /// Safe correction matrix. Rejected frequency bins are exact identity.
    N60MIMOCorrectionDesign correction;
    N60MIMORoomTreatmentFrequencyReport reports[N60_MIMO_MAX_FREQUENCY_BINS];
} N60MIMORoomTreatmentDesign;

/// Control-plane allocation helpers. These exist so Swift does not copy the
/// large fixed-capacity PR59 matrices through stack values. Never call from an
/// audio callback.
N60MIMOTransferSet * N60_NULLABLE N60MIMORoomTreatmentTransferSetCreate(
    double sampleRate,
    uint32_t sourceCount,
    uint32_t measurementCount,
    const float * N60_NONNULL frequenciesHz,
    uint32_t frequencyCount,
    const float * N60_NONNULL measurementWeights
);

void N60MIMORoomTreatmentTransferSetDestroy(
    N60MIMOTransferSet * N60_NULLABLE transfer
);

bool N60MIMORoomTreatmentTransferSetMeasuredPolar(
    N60MIMOTransferSet * N60_NONNULL transfer,
    uint32_t frequency,
    uint32_t measurement,
    uint32_t source,
    double magnitude,
    double phaseRadians
);

N60MIMORoomTreatmentDesign * N60_NULLABLE
N60MIMORoomTreatmentDesignCreate(
    const N60MIMOTransferSet * N60_NONNULL transfer,
    N60MIMORoomTreatmentSettings settings
);

void N60MIMORoomTreatmentDesignDestroy(
    N60MIMORoomTreatmentDesign * N60_NULLABLE design
);

N60MIMORoomTreatmentFrequencyReport
N60MIMORoomTreatmentDesignReport(
    const N60MIMORoomTreatmentDesign * N60_NULLABLE design,
    uint32_t frequency
);

N60MIMOComplex N60MIMORoomTreatmentDesignCoefficient(
    const N60MIMORoomTreatmentDesign * N60_NULLABLE design,
    uint32_t frequency,
    uint32_t source,
    uint32_t target
);

N60MIMORoomTreatmentSettings N60MIMORoomTreatmentSettingsMakeDefault(void);

bool N60MIMORoomTreatmentSettingsIsValid(
    N60MIMORoomTreatmentSettings settings
);

double N60MIMORoomTreatmentMagnitude(N60MIMOComplex value);

N60MIMOComplex N60MIMORoomTreatmentUnitPhase(N60MIMOComplex value);

double N60MIMORoomTreatmentDBRatio(double numerator, double denominator);

void N60MIMORoomTreatmentSetIdentityAtFrequency(
    uint32_t frequency,
    uint32_t sourceCount,
    N60MIMOCorrectionDesign * N60_NONNULL correction
);

double N60MIMORoomTreatmentResidualPower(
    const N60MIMOTransferSet * N60_NONNULL transfer,
    const N60MIMOComplex * N60_NONNULL desired,
    const N60MIMOCorrectionDesign * N60_NULLABLE correction,
    uint32_t frequency
);

/// Builds a conservative magnitude target for each semantic/physical source.
///
/// For source t, the target magnitude is the weighted geometric mean of
/// |H[m,t]| across measurement seats, attenuated by targetHeadroomDB. The
/// measured phase at each seat is retained. This avoids asking the optimizer to
/// flatten propagation phase or to aggressively fill deep spatial nulls while
/// still giving the MIMO solver a common low-frequency magnitude objective.
bool N60MIMORoomTreatmentBuildSpatialTarget(
    const N60MIMOTransferSet * N60_NONNULL transfer,
    N60MIMORoomTreatmentSettings settings,
    N60MIMOComplex * N60_NONNULL desiredOut,
    double * N60_NULLABLE targetMagnitudeMeanOut
);

void N60MIMORoomTreatmentApplyAggregatePowerBound(
    uint32_t frequency,
    uint32_t sourceCount,
    N60MIMORoomTreatmentSettings settings,
    N60MIMOCorrectionDesign * N60_NONNULL correction,
    double * N60_NONNULL maximumCoefficientMagnitudeOut,
    double * N60_NONNULL maximumColumnPowerOut,
    double * N60_NONNULL minimumSafetyScaleOut
);

double N60MIMORoomTreatmentApplyPerSourcePowerBound(
    uint32_t frequency,
    uint32_t sourceCount,
    N60MIMORoomTreatmentSettings settings,
    N60MIMOCorrectionDesign * N60_NONNULL correction
);

N60MIMOComplex N60MIMORoomTreatmentPerturb(
    N60MIMOComplex value,
    uint32_t measurement,
    uint32_t source,
    uint32_t scenario,
    N60MIMORoomTreatmentSettings settings
);

double N60MIMORoomTreatmentWorstCaseRelativeDegradationDB(
    const N60MIMOTransferSet * N60_NONNULL transfer,
    const N60MIMOComplex * N60_NONNULL desired,
    const N60MIMOCorrectionDesign * N60_NONNULL correction,
    uint32_t frequency,
    N60MIMORoomTreatmentSettings settings
);

/// Offline-only bounded MIMO room-treatment candidate designer.
///
/// Accepted bins retain the regularized MIMO matrix. Rejected bins are replaced
/// with exact identity so a future compiler cannot accidentally deploy an
/// untrusted frequency-domain candidate.
///
/// This function does not create FIR/IIR filters and does not touch live audio.
bool N60MIMORoomTreatmentDesignSpatialEqualization(
    const N60MIMOTransferSet * N60_NONNULL transfer,
    N60MIMORoomTreatmentSettings settings,
    N60MIMORoomTreatmentDesign * N60_NONNULL designOut
);

N60MIMORoomTreatmentDesign * N60_NULLABLE
N60MIMORoomTreatmentDesignCreate(
    const N60MIMOTransferSet * N60_NONNULL transfer,
    N60MIMORoomTreatmentSettings settings
);

#ifdef __cplusplus
}
#endif

#endif

