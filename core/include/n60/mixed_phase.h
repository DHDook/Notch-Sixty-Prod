#ifndef N60_MIXED_PHASE_H
#define N60_MIXED_PHASE_H
/* E21 S12 part 5 (G52): ported to core C++ from the C original, behaviour unchanged. Control plane only: design and validation
 * functions never run in an audio callback and never allocate. Latency: none. Rates: any finite rate (8 kHz to 384 kHz validated
 * where the design needs it). Channels: not applicable (the snapshots feed the stereo graph). Reset: plain values, nothing to reset. */

#include <math.h>
#include <stdbool.h>
#include <stdint.h>

#include "n60/biquad.h"

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

#ifdef __cplusplus
extern "C" {
#endif

#define N60_MIXED_PHASE_MAX_SECTIONS_PER_LANE 6u
#define N60_MIXED_PHASE_ANALYSIS_POINTS 96u

/// Control-plane result for the fixed Mixed Phase mode.
///
/// The correction cascade is all-pass only: magnitude remains unity and no
/// fixed/buffer latency is introduced. `fittedDelaySamples` is the best-fit
/// pure-delay slope of the resulting phase response, not graph latency.
typedef struct {
    uint32_t sectionCount;
    N60BiquadBandSnapshot sections[N60_MIXED_PHASE_MAX_SECTIONS_PER_LANE];
    double inputPhaseResidualRadiansRMS;
    double outputPhaseResidualRadiansRMS;
    double fittedDelaySamples;
} N60MixedPhaseDesignInfo;

typedef struct {
    double real;
    double imag;
} N60MixedComplex;

N60MixedComplex N60MixedComplexMultiply(N60MixedComplex lhs, N60MixedComplex rhs);
N60MixedComplex N60MixedPhaseSectionResponse(
    N60BiquadCoefficients coefficients,
    double omega
);

N60BiquadBandSnapshot N60MixedPhaseDesignSectionAt(
    const N60MixedPhaseDesignInfo * info,
    uint32_t index
);

/// Designs a small all-pass cascade that reduces the active biquad chain's
/// nonlinear phase residual. This function is control-plane only.
bool N60MixedPhaseDesign(
    double sampleRate,
    const N60BiquadBandSnapshot * sourceSections,
    uint32_t sourceCount,
    N60MixedPhaseDesignInfo * info
);

#ifdef __cplusplus
}
#endif

#endif /* N60_MIXED_PHASE_H */
