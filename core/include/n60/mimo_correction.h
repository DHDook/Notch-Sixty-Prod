#ifndef N60MIMOCorrection_h
#define N60MIMOCorrection_h

#include "n60/nullability.h"
#include <float.h>
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>
#include <string.h>

#include "n60/program_layout.h"
#include "n60/mimo.h"

#ifdef __cplusplus
extern "C" {
#endif

#define N60_MIMO_MAX_FREQUENCY_BINS 64u
#define N60_MIMO_MAX_MEASUREMENTS N60_MAX_PROGRAM_CHANNELS
#ifdef __cplusplus
static_assert(N60_MIMO_MAX_SOURCES == N60_MAX_PROGRAM_CHANNELS, "one MIMO source limit (core n60/mimo.h)");
#else
_Static_assert(N60_MIMO_MAX_SOURCES == N60_MAX_PROGRAM_CHANNELS, "one MIMO source limit (core n60/mimo.h)");
#endif
#define N60_MIMO_MIN_PIVOT_POWER 1.0e-16

typedef struct {
    double real;
    double imaginary;
} N60MIMOComplex;

typedef struct {
    uint32_t sourceCount;
    uint32_t measurementCount;
    uint32_t frequencyCount;
    double sampleRate;
    float frequenciesHz[N60_MIMO_MAX_FREQUENCY_BINS];
    float measurementWeights[N60_MIMO_MAX_MEASUREMENTS];
    /// Frequency-major H[m,s]: measured complex transfer from source s to measurement m.
    N60MIMOComplex measured[
        N60_MIMO_MAX_FREQUENCY_BINS * N60_MIMO_MAX_MEASUREMENTS * N60_MIMO_MAX_SOURCES
    ];
} N60MIMOTransferSet;

typedef struct {
    double regularization;
    double maximumCoefficientGainDB;
} N60MIMODesignSettings;

typedef struct {
    uint32_t sourceCount;
    uint32_t targetCount;
    uint32_t frequencyCount;
    /// Frequency-major C[s,t]: source-domain correction matrix per target program lane.
    N60MIMOComplex correction[
        N60_MIMO_MAX_FREQUENCY_BINS * N60_MIMO_MAX_SOURCES * N60_MIMO_MAX_SOURCES
    ];
    /// Uniform per-target safety scale applied when any matrix coefficient would
    /// exceed the configured gain bound. This preserves matrix direction rather
    /// than independently clipping coefficients and corrupting spatial nulls.
    float targetSafetyScale[N60_MIMO_MAX_FREQUENCY_BINS][N60_MIMO_MAX_SOURCES];
    double weightedResidualPower[N60_MIMO_MAX_FREQUENCY_BINS];
} N60MIMOCorrectionDesign;

N60MIMOComplex N60MIMOComplexAdd(N60MIMOComplex lhs, N60MIMOComplex rhs);

N60MIMOComplex N60MIMOComplexSubtract(N60MIMOComplex lhs, N60MIMOComplex rhs);

N60MIMOComplex N60MIMOComplexMultiply(N60MIMOComplex lhs, N60MIMOComplex rhs);

N60MIMOComplex N60MIMOComplexScale(N60MIMOComplex value, double scale);

N60MIMOComplex N60MIMOComplexConjugate(N60MIMOComplex value);

double N60MIMOComplexPower(N60MIMOComplex value);

N60MIMOComplex N60MIMOComplexDivide(N60MIMOComplex numerator, N60MIMOComplex denominator);

size_t N60MIMOMeasuredOffset(uint32_t frequency, uint32_t measurement, uint32_t source);

size_t N60MIMOCorrectionOffset(uint32_t frequency, uint32_t source, uint32_t target);

N60MIMODesignSettings N60MIMODesignSettingsMakeDefault(void);

bool N60MIMOTransferSetIsValid(const N60MIMOTransferSet * N60_NULLABLE transfer);

bool N60MIMODesignSettingsIsValid(N60MIMODesignSettings settings);

bool N60MIMOSolveComplexSystem(
    uint32_t size,
    uint32_t rightHandColumns,
    N60MIMOComplex (* N60_NONNULL matrix)[N60_MIMO_MAX_SOURCES],
    N60MIMOComplex (* N60_NONNULL right)[N60_MIMO_MAX_SOURCES]
);

/// Offline regularized least-squares MIMO designer:
/// C = (Hᴴ W H + λI)^−1 Hᴴ W D.
/// `desired` is frequency-major D[m,t] with targetCount == sourceCount. The
/// caller defines the physical target policy; this layer does not invent a room-
/// correction target matrix. Regularization is mandatory and matrix columns are
/// uniformly safety-scaled instead of independently coefficient-clipped.
/// Offline only, never on an audio thread: allocates the 1.09 MB candidate design on the heap (E23 G114) and frees it
/// before returning. `designOut` is written only on success.
bool N60MIMODesignRegularizedCorrection(
    const N60MIMOTransferSet * N60_NONNULL transfer,
    const N60MIMOComplex * N60_NONNULL desired,
    N60MIMODesignSettings settings,
    N60MIMOCorrectionDesign * N60_NONNULL designOut
);

#ifdef __cplusplus
}
#endif

#endif

