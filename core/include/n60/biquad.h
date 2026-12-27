#ifndef N60Biquad_h
#define N60Biquad_h

#include "n60/nullability.h"
#include <math.h>
#include <stddef.h>
#include <stdbool.h>
#include <stdint.h>

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

#ifdef __cplusplus
extern "C" {
#endif

#define N60_EQ_MIN_GAIN_DB (-24.0)
#define N60_EQ_MAX_GAIN_DB (24.0)

typedef enum {
    N60BiquadFilterTypePeaking = 0,
    N60BiquadFilterTypeLowShelf = 1,
    N60BiquadFilterTypeHighShelf = 2,
    N60BiquadFilterTypeLowPass = 3,
    N60BiquadFilterTypeHighPass = 4,
    N60BiquadFilterTypeNotch = 5,
    N60BiquadFilterTypeAllPass = 6,
    N60BiquadFilterTypeBandPass = 7,
    N60BiquadFilterTypePeakingConstantQ = 8,
    N60BiquadFilterTypeLinkwitzTransform = 9,
    N60BiquadFilterTypeTilt = 10,
    /* E33 S26: matched-z designs (core n60_eq_design_section, graph.h N60_PEQ_SECTION_MATCHED_BASE + base type). Their
       coefficients are designed in core, never by N60BiquadDesign (which returns false for them). */
    N60BiquadFilterTypeMatchedPeaking = 16,
    N60BiquadFilterTypeMatchedLowShelf = 17,
    N60BiquadFilterTypeMatchedHighShelf = 18,
    N60BiquadFilterTypeMatchedLowPass = 19,
    N60BiquadFilterTypeMatchedHighPass = 20,
    N60BiquadFilterTypeMatchedBandPass = 23,
    N60BiquadFilterTypeMatchedPeakingConstantQ = 24,
} N60BiquadFilterType;

typedef struct {
    float b0;
    float b1;
    float b2;
    float a1;
    float a2;
} N60BiquadCoefficients;

typedef struct {
    float z1;
    float z2;
} N60BiquadState;

typedef struct {
    bool enabled;
    N60BiquadFilterType type;
    double frequencyHz;
    double gainDB;
    double q;
    N60BiquadCoefficients coefficients;
    // E23 S1b (E6 G31): the Linkwitz transform in double deviation form (n0, n1, n2, d0, d1; see
    // N60BiquadDesignLinkwitzTransformDeviation), valid when linkwitzDeviationValid. The unified graph uses it so the
    // poles near z = 1 are not quantised to float; the kernel keeps `coefficients`.
    double linkwitzDeviation[5];
    bool linkwitzDeviationValid;
} N60BiquadBandSnapshot;

static inline N60BiquadCoefficients N60BiquadCoefficientsMakeIdentity(void) {
    N60BiquadCoefficients coefficients = {
        .b0 = 1.0f,
        .b1 = 0.0f,
        .b2 = 0.0f,
        .a1 = 0.0f,
        .a2 = 0.0f,
    };
    return coefficients;
}

static inline bool N60BiquadCoefficientsAreFinite(N60BiquadCoefficients coefficients) {
    return isfinite(coefficients.b0)
        && isfinite(coefficients.b1)
        && isfinite(coefficients.b2)
        && isfinite(coefficients.a1)
        && isfinite(coefficients.a2);
}

static inline N60BiquadCoefficients N60BiquadNormalize(
    double b0,
    double b1,
    double b2,
    double a0,
    double a1,
    double a2
) {
    if (!isfinite(a0) || fabs(a0) < 1.0e-20) {
        return N60BiquadCoefficientsMakeIdentity();
    }

    N60BiquadCoefficients coefficients = {
        .b0 = (float)(b0 / a0),
        .b1 = (float)(b1 / a0),
        .b2 = (float)(b2 / a0),
        .a1 = (float)(a1 / a0),
        .a2 = (float)(a2 / a0),
    };
    return coefficients;
}

// Control-plane coefficient design in double precision: out = { b0, b1, b2, a1, a2 } normalised by a0, before the float
// rounding `N60BiquadDesign` applies. The drawn EQ curve uses these so it matches the engine near DC (E33 G16).
// Never call from the realtime render path.
static inline bool N60BiquadDesignDouble(
    N60BiquadFilterType type,
    double sampleRate,
    double frequencyHz,
    double gainDB,
    double q,
    double * N60_NONNULL out
) {
    if (out == NULL
        || !isfinite(sampleRate) || sampleRate <= 0.0
        || !isfinite(frequencyHz) || frequencyHz <= 0.0
        || frequencyHz >= sampleRate * 0.5
        || !isfinite(gainDB)
        || gainDB < N60_EQ_MIN_GAIN_DB || gainDB > N60_EQ_MAX_GAIN_DB
        || !isfinite(q) || q <= 0.0) {
        return false;
    }

    double omega = 2.0 * M_PI * frequencyHz / sampleRate;
    double cosOmega = cos(omega);
    double sinOmega = sin(omega);
    double alpha = sinOmega / (2.0 * q);
    double b0 = 0.0;
    double b1 = 0.0;
    double b2 = 0.0;
    double a0 = 1.0;
    double a1 = 0.0;
    double a2 = 0.0;

    switch (type) {
    case N60BiquadFilterTypePeaking: {
        double A = pow(10.0, gainDB / 40.0);
        b0 = 1.0 + alpha * A;
        b1 = -2.0 * cosOmega;
        b2 = 1.0 - alpha * A;
        a0 = 1.0 + alpha / A;
        a1 = -2.0 * cosOmega;
        a2 = 1.0 - alpha / A;
        break;
    }
    case N60BiquadFilterTypePeakingConstantQ: {
        // W3C Audio EQ Cookbook defines peaking-EQ Q such that A*Q is the
        // classic electrical-engineering Q. The product's Constant-Q control
        // exposes that classic Q directly, so hold it fixed by using
        // Qcookbook = Qclassic / A. This is control-plane coefficient design.
        double A = pow(10.0, gainDB / 40.0);
        double constantAlpha = A * sinOmega / (2.0 * q);
        b0 = 1.0 + constantAlpha * A;
        b1 = -2.0 * cosOmega;
        b2 = 1.0 - constantAlpha * A;
        a0 = 1.0 + constantAlpha / A;
        a1 = -2.0 * cosOmega;
        a2 = 1.0 - constantAlpha / A;
        break;
    }
    case N60BiquadFilterTypeLowShelf: {
        double A = pow(10.0, gainDB / 40.0);
        double beta = 2.0 * sqrt(A) * alpha;
        b0 = A * ((A + 1.0) - (A - 1.0) * cosOmega + beta);
        b1 = 2.0 * A * ((A - 1.0) - (A + 1.0) * cosOmega);
        b2 = A * ((A + 1.0) - (A - 1.0) * cosOmega - beta);
        a0 = (A + 1.0) + (A - 1.0) * cosOmega + beta;
        a1 = -2.0 * ((A - 1.0) + (A + 1.0) * cosOmega);
        a2 = (A + 1.0) + (A - 1.0) * cosOmega - beta;
        break;
    }
    case N60BiquadFilterTypeHighShelf: {
        double A = pow(10.0, gainDB / 40.0);
        double beta = 2.0 * sqrt(A) * alpha;
        b0 = A * ((A + 1.0) + (A - 1.0) * cosOmega + beta);
        b1 = -2.0 * A * ((A - 1.0) + (A + 1.0) * cosOmega);
        b2 = A * ((A + 1.0) + (A - 1.0) * cosOmega - beta);
        a0 = (A + 1.0) - (A - 1.0) * cosOmega + beta;
        a1 = 2.0 * ((A - 1.0) - (A + 1.0) * cosOmega);
        a2 = (A + 1.0) - (A - 1.0) * cosOmega - beta;
        break;
    }
    case N60BiquadFilterTypeLowPass:
        b0 = (1.0 - cosOmega) * 0.5;
        b1 = 1.0 - cosOmega;
        b2 = (1.0 - cosOmega) * 0.5;
        a0 = 1.0 + alpha;
        a1 = -2.0 * cosOmega;
        a2 = 1.0 - alpha;
        break;
    case N60BiquadFilterTypeHighPass:
        b0 = (1.0 + cosOmega) * 0.5;
        b1 = -(1.0 + cosOmega);
        b2 = (1.0 + cosOmega) * 0.5;
        a0 = 1.0 + alpha;
        a1 = -2.0 * cosOmega;
        a2 = 1.0 - alpha;
        break;
    case N60BiquadFilterTypeBandPass:
        // W3C/Web Audio Audio EQ Cookbook BPF: constant 0 dB peak gain.
        // Gain is intentionally ignored for this filter family; frequency and Q
        // define the pass-band center and bandwidth. Coefficients are designed
        // only on the control plane and consumed as immutable realtime snapshots.
        b0 = alpha;
        b1 = 0.0;
        b2 = -alpha;
        a0 = 1.0 + alpha;
        a1 = -2.0 * cosOmega;
        a2 = 1.0 - alpha;
        break;
    case N60BiquadFilterTypeNotch:
        b0 = 1.0;
        b1 = -2.0 * cosOmega;
        b2 = 1.0;
        a0 = 1.0 + alpha;
        a1 = -2.0 * cosOmega;
        a2 = 1.0 - alpha;
        break;
    case N60BiquadFilterTypeAllPass:
        // RBJ-style second-order all-pass. Magnitude is unity; frequency and Q
        // control the phase-rotation region. Coefficients are designed only on
        // the control plane and consumed as immutable snapshots in realtime.
        b0 = 1.0 - alpha;
        b1 = -2.0 * cosOmega;
        b2 = 1.0 + alpha;
        a0 = 1.0 + alpha;
        a1 = -2.0 * cosOmega;
        a2 = 1.0 - alpha;
        break;
    default:
        return false;
    }

    // a0 is 1 + alpha (or 1 + A*alpha) with alpha > 0 for every type, so this guard is unreachable for valid input;
    // the old float path would have returned identity here, this one fails the design instead.
    if (!isfinite(a0) || fabs(a0) < 1.0e-20) return false;
    out[0] = b0 / a0; out[1] = b1 / a0; out[2] = b2 / a0; out[3] = a1 / a0; out[4] = a2 / a0;
    return isfinite(out[0]) && isfinite(out[1]) && isfinite(out[2]) && isfinite(out[3]) && isfinite(out[4]);
}

// Control-plane coefficient design. Never call from the realtime render path.
static inline bool N60BiquadDesign(
    N60BiquadFilterType type,
    double sampleRate,
    double frequencyHz,
    double gainDB,
    double q,
    N60BiquadCoefficients * N60_NONNULL coefficients
) {
    double d[5];
    if (coefficients == NULL || !N60BiquadDesignDouble(type, sampleRate, frequencyHz, gainDB, q, d)) return false;
    N60BiquadCoefficients normalized = { .b0 = (float)d[0], .b1 = (float)d[1], .b2 = (float)d[2], .a1 = (float)d[3], .a2 = (float)d[4] };
    if (!N60BiquadCoefficientsAreFinite(normalized)) {
        return false;
    }
    *coefficients = normalized;
    return true;
}

static inline uint32_t N60BiquadButterworthSectionCount(uint32_t order) {
    if (order < 1u || order > 16u) return 0u;
    return (order + 1u) / 2u;
}

// b0 b1 b2 a1 a2 (a0 = 1) of a first-order pass, in double: the graph's own design (eqmatched.cpp).
static inline bool N60BiquadDesignFirstOrderLowHighPassDouble(
    N60BiquadFilterType type,
    double sampleRate,
    double frequencyHz,
    double * N60_NONNULL out
) {
    if (out == NULL
        || (type != N60BiquadFilterTypeLowPass && type != N60BiquadFilterTypeHighPass)
        || !isfinite(sampleRate) || sampleRate <= 0.0
        || !isfinite(frequencyHz) || frequencyHz <= 0.0 || frequencyHz >= sampleRate * 0.5) {
        return false;
    }
    double c = tan(M_PI * frequencyHz / sampleRate);
    double a0 = 1.0 + c;
    out[0] = (type == N60BiquadFilterTypeLowPass ? c : 1.0) / a0;
    out[1] = (type == N60BiquadFilterTypeLowPass ? c : -1.0) / a0;
    out[2] = 0.0;
    out[3] = (c - 1.0) / a0;
    out[4] = 0.0;
    return isfinite(out[0]) && isfinite(out[1]) && isfinite(out[3]);
}

static inline bool N60BiquadDesignFirstOrderLowHighPass(
    N60BiquadFilterType type,
    double sampleRate,
    double frequencyHz,
    N60BiquadCoefficients * N60_NONNULL coefficients
) {
    double c[5];
    if (coefficients == NULL || !N60BiquadDesignFirstOrderLowHighPassDouble(type, sampleRate, frequencyHz, c)) return false;
    N60BiquadCoefficients result = { (float)c[0], (float)c[1], (float)c[2], (float)c[3], (float)c[4] };
    if (!N60BiquadCoefficientsAreFinite(result)) return false;
    *coefficients = result;
    return true;
}

// Q of one section of an order-N Butterworth cascade (the sections of N60BiquadDesignButterworthSection). The
// first-order section of an odd order has no Q; it gets sqrt(1/2) so a stored section always carries a positive one.
static inline double N60BiquadButterworthSectionQ(uint32_t order, uint32_t sectionIndex) {
    const uint32_t first = order & 1u;
    if (sectionIndex < first) return M_SQRT1_2;
    double angle = ((2.0 * (double)(sectionIndex - first)) + 1.0) * M_PI / (2.0 * (double)order);
    return 1.0 / (2.0 * sin(angle));
}

static inline bool N60BiquadDesignButterworthSection(
    N60BiquadFilterType type,
    double sampleRate,
    double frequencyHz,
    uint32_t order,
    uint32_t sectionIndex,
    N60BiquadCoefficients * N60_NONNULL coefficients
) {
    uint32_t sectionCount = N60BiquadButterworthSectionCount(order);
    if (coefficients == NULL || sectionCount == 0u || sectionIndex >= sectionCount
        || (type != N60BiquadFilterTypeLowPass && type != N60BiquadFilterTypeHighPass)) {
        return false;
    }

    bool hasFirstOrder = (order & 1u) != 0u;
    if (hasFirstOrder && sectionIndex == 0u) {
        return N60BiquadDesignFirstOrderLowHighPass(type, sampleRate, frequencyHz, coefficients);
    }

    double q = N60BiquadButterworthSectionQ(order, sectionIndex);
    return N60BiquadDesign(type, sampleRate, frequencyHz, 0.0, q, coefficients);
}

static inline bool N60BiquadDesignFirstOrderShelfDouble(
    N60BiquadFilterType type,
    double sampleRate,
    double frequencyHz,
    double gainDB,
    double * N60_NONNULL out
) {
    if (out == NULL
        || (type != N60BiquadFilterTypeLowShelf && type != N60BiquadFilterTypeHighShelf)
        || !isfinite(sampleRate) || sampleRate <= 0.0
        || !isfinite(frequencyHz) || frequencyHz <= 0.0 || frequencyHz >= sampleRate * 0.5
        || !isfinite(gainDB) || gainDB < N60_EQ_MIN_GAIN_DB || gainDB > N60_EQ_MAX_GAIN_DB) {
        return false;
    }
    double c = tan(M_PI * frequencyHz / sampleRate);
    double gain = pow(10.0, gainDB / 20.0);
    double a0 = 1.0 + c;
    out[0] = (type == N60BiquadFilterTypeLowShelf ? 1.0 + gain * c : gain + c) / a0;
    out[1] = (type == N60BiquadFilterTypeLowShelf ? gain * c - 1.0 : c - gain) / a0;
    out[2] = 0.0;
    out[3] = (c - 1.0) / a0;
    out[4] = 0.0;
    return isfinite(out[0]) && isfinite(out[1]) && isfinite(out[3]);
}

static inline bool N60BiquadDesignFirstOrderShelf(
    N60BiquadFilterType type,
    double sampleRate,
    double frequencyHz,
    double gainDB,
    N60BiquadCoefficients * N60_NONNULL coefficients
) {
    double c[5];
    if (coefficients == NULL || !N60BiquadDesignFirstOrderShelfDouble(type, sampleRate, frequencyHz, gainDB, c)) return false;
    N60BiquadCoefficients result = { (float)c[0], (float)c[1], (float)c[2], (float)c[3], (float)c[4] };
    if (!N60BiquadCoefficientsAreFinite(result)) return false;
    *coefficients = result;
    return true;
}

static inline bool N60BiquadDesignLinkwitzTransform(
    double sampleRate,
    double f0Hz,
    double q0,
    double fpHz,
    double qp,
    N60BiquadCoefficients * N60_NONNULL coefficients
) {
    if (coefficients == NULL
        || !isfinite(sampleRate) || sampleRate <= 0.0
        || !isfinite(f0Hz) || f0Hz <= 0.0 || f0Hz >= sampleRate * 0.5
        || !isfinite(fpHz) || fpHz <= 0.0 || fpHz >= sampleRate * 0.5
        || !isfinite(q0) || q0 <= 0.0
        || !isfinite(qp) || qp <= 0.0) {
        return false;
    }

    // Linkwitz's published transform cancels the original sealed-box pole pair
    // (f0,Q0) with zeros and installs a target pole pair (fp,Qp). Pre-warp both
    // natural frequencies, then apply the bilinear transform. The leading s^2
    // terms are equal, preserving unity gain at high frequency.
    double k = 2.0 * sampleRate;
    double w0 = k * tan(M_PI * f0Hz / sampleRate);
    double wp = k * tan(M_PI * fpHz / sampleRate);
    double k2 = k * k;
    double w02 = w0 * w0;
    double wp2 = wp * wp;
    double numeratorDamping = (w0 / q0) * k;
    double denominatorDamping = (wp / qp) * k;

    N60BiquadCoefficients normalized = N60BiquadNormalize(
        k2 + numeratorDamping + w02,
        2.0 * (w02 - k2),
        k2 - numeratorDamping + w02,
        k2 + denominatorDamping + wp2,
        2.0 * (wp2 - k2),
        k2 - denominatorDamping + wp2
    );
    if (!N60BiquadCoefficientsAreFinite(normalized)) return false;
    *coefficients = normalized;
    return true;
}

// The same transform as N60BiquadDesignLinkwitzTransform in deviation form, for a numerator and denominator whose zeros and
// poles sit near z = 1. With y = 1 - 1/z the normalised numerator is n0 + n1 y + n2 y^2 and the denominator is
// d0 + d1 y + (1 - d0 - d1) y^2, so n0, n1, d0 and d1 (all small at a low corner and a high rate) are formed without the
// cancellation of b0 + b1 + b2 and 1 + a1 + a2. out = {n0, n1, n2, d0, d1}.
static inline bool N60BiquadDesignLinkwitzTransformDeviation(
    double sampleRate,
    double f0Hz,
    double q0,
    double fpHz,
    double qp,
    double * N60_NONNULL out
) {
    if (out == NULL
        || !isfinite(sampleRate) || sampleRate <= 0.0
        || !isfinite(f0Hz) || f0Hz <= 0.0 || f0Hz >= sampleRate * 0.5
        || !isfinite(fpHz) || fpHz <= 0.0 || fpHz >= sampleRate * 0.5
        || !isfinite(q0) || q0 <= 0.0
        || !isfinite(qp) || qp <= 0.0) {
        return false;
    }
    double k = 2.0 * sampleRate;
    double w0 = k * tan(M_PI * f0Hz / sampleRate);
    double wp = k * tan(M_PI * fpHz / sampleRate);
    double k2 = k * k;
    double w02 = w0 * w0;
    double wp2 = wp * wp;
    double nd = (w0 / q0) * k;
    double dd = (wp / qp) * k;
    double a0 = k2 + dd + wp2;
    if (!isfinite(a0) || fabs(a0) < 1.0e-30) return false;
    out[0] = 4.0 * w02 / a0;
    out[1] = (2.0 * nd - 4.0 * w02) / a0;
    out[2] = (k2 - nd + w02) / a0;
    out[3] = 4.0 * wp2 / a0;
    out[4] = (2.0 * dd - 4.0 * wp2) / a0;
    for (int i = 0; i < 5; ++i) {
        if (!isfinite(out[i])) return false;
    }
    return true;
}

static inline bool N60BiquadBandSnapshotMake(
    N60BiquadFilterType type,
    double sampleRate,
    double frequencyHz,
    double gainDB,
    double q,
    bool enabled,
    N60BiquadBandSnapshot * N60_NONNULL band
) {
    if (band == NULL) {
        return false;
    }

    N60BiquadCoefficients coefficients = N60BiquadCoefficientsMakeIdentity();
    if (enabled && !N60BiquadDesign(type, sampleRate, frequencyHz, gainDB, q, &coefficients)) {
        return false;
    }

    band->enabled = enabled;
    band->type = type;
    band->frequencyHz = frequencyHz;
    band->gainDB = gainDB;
    band->q = q;
    band->coefficients = coefficients;
    return true;
}

// Realtime-safe transposed-direct-form-II state processing.
static inline float N60BiquadProcessSample(
    N60BiquadCoefficients coefficients,
    N60BiquadState * N60_NONNULL state,
    float input
) {
    float output = coefficients.b0 * input + state->z1;
    state->z1 = coefficients.b1 * input - coefficients.a1 * output + state->z2;
    state->z2 = coefficients.b2 * input - coefficients.a2 * output;
    return output;
}

#ifdef __cplusplus
}
#endif

#endif
