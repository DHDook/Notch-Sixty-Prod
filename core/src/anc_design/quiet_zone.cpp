// E21 S15 part 3e (G104): the Quiet Zone tonal maths, moved from ActiveQuietZone.swift, ActiveQuietZoneSpatial.swift,
// ActiveQuietZoneSpatialSurvey.swift and QuietZoneNoiseSurvey.swift (n60/anc_design.h version 3).
//
// Every expression keeps the operation order of the Swift it replaces, and floating-point contraction is off in this
// file. Most results are bit-identical to the old Swift; the optimised build may fold pow(x, 2) to x * x and pair
// sin/cos, which can move the last bit, so the Swift parity tests allow 1e-12 relative there. Swift's min and max are
// mirrored (swiftMin, swiftMax) so equal and NaN operands pick the same side.
//
// Control plane only: stateless, no allocation, no locks, no reset. Never called from an audio callback. Nothing here
// arms, enables or authorises a live ANC path; every output is a plan, a prediction or a survey figure.
#if defined(__clang__)
#pragma clang fp contract(off)
#endif

#include <cmath>
#include <cstdint>

#include "n60/anc_design.h"

namespace {

struct Z {
    double re{0}, im{0};
};

inline Z in(n60_anc_complex z) { return Z{z.re, z.im}; }
inline n60_anc_complex ex(Z z) { return n60_anc_complex{z.re, z.im}; }
inline Z operator+(Z a, Z b) { return {a.re + b.re, a.im + b.im}; }
inline Z operator-(Z a, Z b) { return {a.re - b.re, a.im - b.im}; }
inline Z operator-(Z a) { return {-a.re, -a.im}; }
inline Z operator*(Z a, Z b) { return {a.re * b.re - a.im * b.im, a.re * b.im + a.im * b.re}; }
inline Z operator*(Z a, double s) { return {a.re * s, a.im * s}; }
inline Z operator/(Z a, double s) { return {a.re / s, a.im / s}; }
inline Z conj(Z a) { return {a.re, -a.im}; }
inline double mag(Z a) { return std::hypot(a.re, a.im); }
inline double arg(Z a) { return std::atan2(a.im, a.re); }
inline bool finite(Z a) { return std::isfinite(a.re) && std::isfinite(a.im); }
inline Z operator/(Z a, Z b) {
    const double d = b.re * b.re + b.im * b.im;
    if (!std::isfinite(d) || !(d > 1.0e-24)) return {NAN, NAN};
    return {(a.re * b.re + a.im * b.im) / d, (a.im * b.re - a.re * b.im) / d};
}

// Swift.max(x, y) is `y >= x ? y : x`; Swift.min(x, y) is `y < x ? y : x`.
inline double swiftMax(double x, double y) { return y >= x ? y : x; }
inline double swiftMin(double x, double y) { return y < x ? y : x; }

inline bool unit(Z z, Z *out) {
    const double size = mag(z);
    if (!std::isfinite(size) || !(size > 1.0e-12)) return false;
    *out = z / size;
    return true;
}

inline double linearPeak(double dbfs) { return std::pow(10.0, dbfs / 20.0); }

constexpr double kPi = 3.14159265358979323846; // Double.pi
constexpr double kTwoPi = 2.0 * kPi;

double barkOf(double f) { return 13.0 * std::atan(0.00076 * f) + 3.5 * std::atan(std::pow(f / 7500.0, 2.0)); }

double thresholdInQuiet(double f) {
    const double k = swiftMax(f, 20.0) / 1000.0;
    return 3.64 * std::pow(k, -0.8) - 6.5 * std::exp(-0.6 * std::pow(k - 3.3, 2.0)) + 0.001 * std::pow(k, 4.0);
}

double aWeighting(double f) {
    if (!(f > 0)) return -200.0;
    const double f2 = f * f;
    const double ra = 12194.0 * 12194.0 * f2 * f2
        / ((f2 + 20.6 * 20.6) * std::sqrt((f2 + 107.7 * 107.7) * (f2 + 737.9 * 737.9)) * (f2 + 12194.0 * 12194.0));
    return 20.0 * std::log10(ra) + 2.0;
}

double cWeighting(double f) {
    if (!(f > 0)) return -200.0;
    const double f2 = f * f;
    const double rc = 12194.0 * 12194.0 * f2 / ((f2 + 20.6 * 20.6) * (f2 + 12194.0 * 12194.0));
    return 20.0 * std::log10(rc) + 0.06;
}

double barkToHz(double z) {
    double lo = 20.0, hi = 20000.0;
    for (int i = 0; i < 40; ++i) {
        const double mid = (lo + hi) / 2.0;
        if (barkOf(mid) < z) {
            lo = mid;
        } else {
            hi = mid;
        }
    }
    return (lo + hi) / 2.0;
}

constexpr double kLowestHz = N60_AQZ_NOISE_LOWEST_HZ;
constexpr double kHighestHz = N60_AQZ_NOISE_HIGHEST_HZ;
constexpr double kMinimumExcessDB = N60_AQZ_NOISE_MIN_EXCESS_DB;
constexpr double kMaximumSteadySpreadDB = N60_AQZ_NOISE_MAX_STEADY_SPREAD_DB;
constexpr double kMaximumTonalReductionDB = N60_AQZ_NOISE_MAX_TONAL_REDUCTION_DB;
constexpr double kLoudnessCalibration = 1.73;
constexpr int kLoudnessGrid = 96; // 0.25 to 24 Bark in 0.25 steps

// One trial scale of the spatial solve: the weighted and worst-seat reductions, optionally writing the per-seat rows.
struct SpatialMetrics {
    double weighted;
    double worst;
};

SpatialMetrics spatialMetrics(const n60_aqz_spatial_seat *seats, uint32_t count, Z left, Z right, double scale,
                              double *reductionOut, double *beforeOut, double *afterOut) {
    double weightedBefore = 0.0;
    double weightedAfter = 0.0;
    double worst = INFINITY;
    for (uint32_t i = 0; i < count; ++i) {
        const Z d = in(seats[i].disturbance);
        const Z after = d + in(seats[i].left) * left * scale + in(seats[i].right) * right * scale;
        const double beforePower = std::pow(mag(d), 2.0);
        const double afterPower = std::pow(mag(after), 2.0);
        weightedBefore += seats[i].weight * beforePower;
        weightedAfter += seats[i].weight * afterPower;
        const double reduction = 10.0 * std::log10(swiftMax(beforePower, 1.0e-24) / swiftMax(afterPower, 1.0e-24));
        worst = swiftMin(worst, reduction);
        if (reductionOut) reductionOut[i] = reduction;
        if (beforeOut) beforeOut[i] = mag(d);
        if (afterOut) afterOut[i] = mag(after);
    }
    return {10.0 * std::log10(swiftMax(weightedBefore, 1.0e-24) / swiftMax(weightedAfter, 1.0e-24)), worst};
}

} // namespace

extern "C" {

double n60_anc_complex_abs(n60_anc_complex z) { return mag(in(z)); }
double n60_anc_complex_arg(n60_anc_complex z) { return arg(in(z)); }
double n60_anc_complex_db(n60_anc_complex z) { return 20.0 * std::log10(swiftMax(mag(in(z)), 1.0e-15)); }
n60_anc_complex n60_anc_complex_add(n60_anc_complex a, n60_anc_complex b) { return ex(in(a) + in(b)); }
n60_anc_complex n60_anc_complex_sub(n60_anc_complex a, n60_anc_complex b) { return ex(in(a) - in(b)); }
n60_anc_complex n60_anc_complex_mul(n60_anc_complex a, n60_anc_complex b) { return ex(in(a) * in(b)); }
n60_anc_complex n60_anc_complex_scale(n60_anc_complex a, double s) { return ex(in(a) * s); }
n60_anc_complex n60_anc_complex_div_real(n60_anc_complex a, double s) { return ex(in(a) / s); }
n60_anc_complex n60_anc_complex_div(n60_anc_complex a, n60_anc_complex b) { return ex(in(a) / in(b)); }

int32_t n60_anc_complex_unit(n60_anc_complex z, n60_anc_complex *out) {
    Z u;
    if (!out || !unit(in(z), &u)) return 0;
    *out = ex(u);
    return 1;
}

n60_anc_complex n60_anc_complex_limit(n60_anc_complex z, double maximum) {
    const Z v = in(z);
    const double size = mag(v);
    if (!std::isfinite(maximum) || !(maximum >= 0) || !(size > maximum) || !(size > 0)) return z;
    return ex(v * (maximum / size));
}

double n60_anc_db_to_linear(double db) { return linearPeak(db); }

int32_t n60_aqz_fir_bin(const float *impulse, uint32_t count, double frequencyHz, double sampleRate,
                        n60_anc_complex *out) {
    if (!out || (!impulse && count > 0)) return N60_ANC_DESIGN_ERR_ARGUMENT;
    const double omega = 2.0 * kPi * frequencyHz / sampleRate;
    double real = 0.0;
    double imaginary = 0.0;
    for (uint32_t index = 0; index < count; ++index) {
        const double phase = omega * static_cast<double>(index);
        const double sample = static_cast<double>(impulse[index]);
        real += sample * std::cos(phase);
        imaginary -= sample * std::sin(phase);
    }
    if (!std::isfinite(real) || !std::isfinite(imaginary)) return N60_AQZ_ERR_SIGNAL;
    *out = n60_anc_complex{real, imaginary};
    return N60_ANC_DESIGN_OK;
}

int32_t n60_aqz_tone_phasor(const float *samples, uint32_t count, double frequencyHz, double sampleRate,
                            n60_anc_complex *out) {
    if (!out || !samples || count < 2) return N60_ANC_DESIGN_ERR_ARGUMENT;
    const double omega = 2.0 * kPi * frequencyHz / sampleRate;
    const double denominator = static_cast<double>(count - 1);
    double real = 0.0;
    double imaginary = 0.0;
    double windowSum = 0.0;
    for (uint32_t index = 0; index < count; ++index) {
        const double window = 0.5 - 0.5 * std::cos(2.0 * kPi * static_cast<double>(index) / denominator);
        const double sample = static_cast<double>(samples[index]) * window;
        const double phase = omega * static_cast<double>(index);
        real += sample * std::cos(phase);
        imaginary -= sample * std::sin(phase);
        windowSum += window;
    }
    if (!(windowSum > 1.0e-12)) return N60_AQZ_ERR_SIGNAL;
    const double scale = 2.0 / windowSum;
    const Z result{real * scale, imaginary * scale};
    if (!finite(result)) return N60_AQZ_ERR_SIGNAL;
    *out = ex(result);
    return N60_ANC_DESIGN_OK;
}

int32_t n60_aqz_phase_basis(n60_anc_complex observed, n60_anc_complex scheduled, n60_anc_complex *out) {
    if (!out) return N60_ANC_DESIGN_ERR_ARGUMENT;
    const Z o = in(observed);
    const Z s = in(scheduled);
    Z phase;
    if (!finite(o) || !finite(s) || !(mag(o) > 1.0e-8) || !(mag(s) > 1.0e-8) || !unit(o / s, &phase)) {
        return N60_AQZ_ERR_DISTURBANCE;
    }
    *out = ex(phase);
    return N60_ANC_DESIGN_OK;
}

int32_t n60_aqz_runtime_coefficient(n60_anc_complex phasor, n60_anc_complex basis, n60_anc_complex *out) {
    if (!out) return N60_ANC_DESIGN_ERR_ARGUMENT;
    Z b;
    if (!unit(in(basis), &b)) return N60_AQZ_ERR_DISTURBANCE;
    const Z result = in(phasor) * conj(b);
    if (!finite(result)) return N60_AQZ_ERR_NONFINITE;
    *out = ex(result);
    return N60_ANC_DESIGN_OK;
}

int32_t n60_aqz_tones_within_limits(const n60_anc_complex *left, const n60_anc_complex *right, uint32_t count,
                                    double perTonePeakDBFS, double aggregatePeakDBFS) {
    if (count > 0 && (!left || !right)) return 0;
    const double maximumPerTone = linearPeak(perTonePeakDBFS);
    const double maximumAggregate = linearPeak(aggregatePeakDBFS);
    double leftAggregate = 0.0;
    double rightAggregate = 0.0;
    for (uint32_t i = 0; i < count; ++i) {
        const double l = mag(in(left[i]));
        const double r = mag(in(right[i]));
        if (!(l <= maximumPerTone + 1.0e-9) || !(r <= maximumPerTone + 1.0e-9)) return 0;
        leftAggregate += l;
        rightAggregate += r;
    }
    return (leftAggregate <= maximumAggregate + 1.0e-9 && rightAggregate <= maximumAggregate + 1.0e-9) ? 1 : 0;
}

double n60_aqz_maximum_source_magnitude(const n60_anc_complex *left, const n60_anc_complex *right, uint32_t count) {
    double l = 0.0;
    double r = 0.0;
    for (uint32_t i = 0; i < count && left; ++i) l = l + mag(in(left[i]));
    for (uint32_t i = 0; i < count && right; ++i) r = r + mag(in(right[i]));
    return swiftMax(l, r);
}

double n60_aqz_available_injection_peak(double headroomAttenuationDB, double ambientLevelRecoveryDB,
                                        double aggregatePeakDBFS) {
    const double effectiveProgramDB = headroomAttenuationDB + ambientLevelRecoveryDB;
    const double programPeak = std::pow(10.0, swiftMin(effectiveProgramDB, 0.0) / 20.0);
    const double fullScaleMargin = swiftMax(1.0 - programPeak, 0.0);
    return swiftMin(fullScaleMargin, linearPeak(aggregatePeakDBFS));
}

int32_t n60_aqz_solve_stereo(const n60_aqz_stereo_input *input, n60_aqz_stereo_result *out) {
    if (!input || !out) return N60_ANC_DESIGN_ERR_ARGUMENT;
    const Z d = in(input->disturbance);
    const Z hl = in(input->leftPath);
    const Z hr = in(input->rightPath);
    if (!finite(d) || !(mag(d) > 1.0e-12)) return N60_AQZ_ERR_DISTURBANCE;
    if (!std::isfinite(input->availableInjectionPeak) || !(input->availableInjectionPeak > 0)) {
        return N60_AQZ_ERR_HEADROOM;
    }
    const double pathPower = std::pow(mag(hl), 2.0) + std::pow(mag(hr), 2.0);
    if (!std::isfinite(pathPower) || !(pathPower > 1.0e-12)) return N60_AQZ_ERR_PATH;

    Z left;
    Z right;
    if (input->bassMode == N60_ANC_BASS_COMMON) {
        const Z summed = hl + hr;
        const double summedPower = std::pow(mag(summed), 2.0);
        if (!std::isfinite(summedPower) || !(summedPower > 1.0e-12)) return N60_AQZ_ERR_PATH;
        const double lambda = swiftMax(summedPower * input->regularization, 1.0e-12);
        const Z weight = -(conj(summed) * d) / (summedPower + lambda);
        left = weight;
        right = weight;
    } else {
        double lambdaScale = 1.0;
        if (input->bassMode == N60_ANC_BASS_TIKHONOV) lambdaScale = swiftMax(input->lambdaScale, 1.0);
        const double lambda = swiftMax(pathPower * input->regularization * lambdaScale, 1.0e-12);
        const double denominator = pathPower + lambda;
        left = -(conj(hl) * d) / denominator;
        right = -(conj(hr) * d) / denominator;
    }

    const double perToneMaximum = linearPeak(input->perTonePeakDBFS);
    const double aggregateMaximum = swiftMin(linearPeak(input->aggregatePeakDBFS), input->availableInjectionPeak);
    if (!(aggregateMaximum > 0)) return N60_AQZ_ERR_HEADROOM;

    const double candidateMaximum = swiftMax(mag(left), mag(right));
    const double permittedMaximum = swiftMin(perToneMaximum, aggregateMaximum);
    const double safetyScale = candidateMaximum > permittedMaximum ? permittedMaximum / candidateMaximum : 1.0;
    left = left * safetyScale;
    right = right * safetyScale;

    const Z contribution = hl * left + hr * right;
    // Do not chase theoretical silence: scale back to the smallest injection that reaches the target.
    const double targetMagnitude = mag(d) * std::pow(10.0, -input->targetReductionDB / 20.0);
    double targetScale = 1.0;
    const Z fullResidual = d + contribution;
    if (mag(fullResidual) < targetMagnitude) {
        double low = 0.0;
        double high = 1.0;
        for (int i = 0; i < 48; ++i) {
            const double middle = (low + high) * 0.5;
            const Z residual = d + contribution * middle;
            if (mag(residual) <= targetMagnitude) {
                high = middle;
            } else {
                low = middle;
            }
        }
        targetScale = high;
        left = left * targetScale;
        right = right * targetScale;
    }

    const Z predictedResidual = d + hl * left + hr * right;
    const double predictedReductionDB =
        20.0 * std::log10(swiftMax(mag(d), 1.0e-15) / swiftMax(mag(predictedResidual), 1.0e-15));
    const double combinedScale = safetyScale * targetScale;
    if (!finite(left) || !finite(right) || !finite(predictedResidual) || !std::isfinite(predictedReductionDB)
        || !std::isfinite(combinedScale) || !(combinedScale > 0) || !(combinedScale <= 1)) {
        return N60_AQZ_ERR_NONFINITE;
    }
    out->left = ex(left);
    out->right = ex(right);
    out->predictedResidual = ex(predictedResidual);
    out->safetyScale = combinedScale;
    out->predictedReductionDB = predictedReductionDB;
    out->availableInjectionPeak = aggregateMaximum;
    return N60_ANC_DESIGN_OK;
}

int32_t n60_aqz_spatial_solve(const n60_aqz_spatial_seat *seats, uint32_t count, const n60_aqz_spatial_options *options,
                              n60_aqz_spatial_result *out, double *seatReductionDB, double *seatBeforeMagnitude,
                              double *seatAfterMagnitude) {
    if (!seats || count == 0 || !options || !out || !seatReductionDB || !seatBeforeMagnitude || !seatAfterMagnitude) {
        return N60_ANC_DESIGN_ERR_ARGUMENT;
    }
    double totalWeight = 0.0;
    for (uint32_t i = 0; i < count; ++i) totalWeight = totalWeight + seats[i].weight;
    double pathPower = 0.0;
    for (uint32_t i = 0; i < count; ++i) {
        pathPower = pathPower
            + seats[i].weight * (std::pow(mag(in(seats[i].left)), 2.0) + std::pow(mag(in(seats[i].right)), 2.0));
    }
    pathPower = pathPower / totalWeight;
    if (!std::isfinite(pathPower) || !(pathPower > 1.0e-12)) return N60_AQZ_ERR_PATH;

    Z leftOutput;
    Z rightOutput;
    if (options->bassMode == N60_ANC_BASS_COMMON) {
        double summedPower = 0.0;
        for (uint32_t i = 0; i < count; ++i) {
            summedPower = summedPower + seats[i].weight * std::pow(mag(in(seats[i].left) + in(seats[i].right)), 2.0);
        }
        summedPower = summedPower / totalWeight;
        if (!std::isfinite(summedPower) || !(summedPower > 1.0e-12)) return N60_AQZ_ERR_PATH;
        const double lambda = swiftMax(summedPower * options->regularization, 1.0e-12);
        Z denominator{lambda, 0};
        Z numerator{};
        for (uint32_t i = 0; i < count; ++i) {
            const double w = seats[i].weight / totalWeight;
            const Z summed = in(seats[i].left) + in(seats[i].right);
            denominator = denominator + conj(summed) * summed * w;
            numerator = numerator - conj(summed) * in(seats[i].disturbance) * w;
        }
        if (!std::isfinite(mag(denominator)) || !(mag(denominator) > 1.0e-18)) return N60_AQZ_ERR_PATH;
        const Z weight = numerator / denominator;
        leftOutput = weight;
        rightOutput = weight;
    } else {
        double lambdaScale = 1.0;
        if (options->bassMode == N60_ANC_BASS_TIKHONOV) lambdaScale = swiftMax(options->lambdaScale, 1.0);
        const double lambda = swiftMax(pathPower * options->regularization * lambdaScale, 1.0e-12);
        Z a{lambda, 0};
        Z b{};
        Z dd{lambda, 0};
        Z y0{};
        Z y1{};
        for (uint32_t i = 0; i < count; ++i) {
            const double w = seats[i].weight / totalWeight;
            const Z l = in(seats[i].left);
            const Z r = in(seats[i].right);
            const Z d = in(seats[i].disturbance);
            a = a + conj(l) * l * w;
            b = b + conj(l) * r * w;
            dd = dd + conj(r) * r * w;
            y0 = y0 - conj(l) * d * w;
            y1 = y1 - conj(r) * d * w;
        }
        const Z det = a * dd - b * conj(b);
        if (!std::isfinite(mag(det)) || !(mag(det) > 1.0e-18) || !std::isfinite(mag(a)) || !std::isfinite(mag(dd))) {
            return N60_AQZ_ERR_PATH;
        }
        leftOutput = (dd * y0 - b * y1) / det;
        rightOutput = (a * y1 - conj(b) * y0) / det;
    }
    if (!finite(leftOutput) || !finite(rightOutput)) return N60_AQZ_ERR_PATH;

    const double perSource = std::pow(10.0, options->perTonePeakDBFS / 20.0);
    const double aggregate = std::pow(10.0, options->aggregatePeakDBFS / 20.0);
    const double maximum = swiftMin(swiftMin(perSource, aggregate), options->availableInjectionPeak);
    if (!(maximum > 0)) return N60_AQZ_ERR_HEADROOM;
    const double fullMagnitude = swiftMax(mag(leftOutput), mag(rightOutput));
    const double hardScale = fullMagnitude > maximum ? maximum / fullMagnitude : 1.0;
    leftOutput = leftOutput * hardScale;
    rightOutput = rightOutput * hardScale;

    // The trust gate includes every position: search for a bounded non-regressing scale.
    bool found = false;
    double acceptedFactor = 0.0;
    SpatialMetrics accepted{};
    for (int index = 100; index >= 1; --index) {
        const double factor = static_cast<double>(index) / 100.0;
        const SpatialMetrics m = spatialMetrics(seats, count, leftOutput, rightOutput, factor, nullptr, nullptr, nullptr);
        if (m.worst >= -options->maximumSeatRegressionDB && m.weighted >= options->minimumWeightedReductionDB) {
            found = true;
            acceptedFactor = factor;
            accepted = m;
            break;
        }
    }
    if (!found) return N60_AQZ_ERR_BENEFIT;

    // Reduce injection if a lower coefficient reaches the target while keeping non-regression and the minimum benefit.
    double chosenFactor = acceptedFactor;
    SpatialMetrics chosen = accepted;
    const int start = static_cast<int>(std::round(acceptedFactor * 100.0)) - 1;
    for (int index = start; index >= 1; --index) {
        const double factor = static_cast<double>(index) / 100.0;
        const SpatialMetrics m = spatialMetrics(seats, count, leftOutput, rightOutput, factor, nullptr, nullptr, nullptr);
        if (m.weighted >= swiftMin(options->targetReductionDB, accepted.weighted)
            && m.worst >= -options->maximumSeatRegressionDB && m.weighted >= options->minimumWeightedReductionDB) {
            chosenFactor = factor;
            chosen = m;
        }
    }
    (void)spatialMetrics(seats, count, leftOutput, rightOutput, chosenFactor, seatReductionDB, seatBeforeMagnitude,
                         seatAfterMagnitude);
    out->left = ex(leftOutput * chosenFactor);
    out->right = ex(rightOutput * chosenFactor);
    out->weightedReductionDB = chosen.weighted;
    out->worstSeatReductionDB = chosen.worst;
    out->appliedScale = hardScale * chosenFactor;
    return N60_ANC_DESIGN_OK;
}

int32_t n60_aqz_refine_tone_hz(const float *samples, uint32_t count, double sampleRate, double coarseHz, double *outHz) {
    if (!samples || !outHz || count < 2) return N60_ANC_DESIGN_ERR_ARGUMENT;
    const uint32_t strideLength = count / 4096u > 1u ? count / 4096u : 1u;
    const double radius = swiftMax(0.9, sampleRate / static_cast<double>(count));
    constexpr int steps = 60;
    const double spacing = 2.0 * radius / static_cast<double>(steps);
    double powers[steps + 1];
    int bestIndex = 0;
    for (int step = 0; step <= steps; ++step) {
        const double frequency = coarseHz - radius + static_cast<double>(step) * spacing;
        double re = 0.0;
        double im = 0.0;
        for (uint32_t frame = 0; frame < count; frame += strideLength) {
            const double window =
                0.5 - 0.5 * std::cos(2.0 * kPi * static_cast<double>(frame) / static_cast<double>(count - 1));
            const double sample = static_cast<double>(samples[frame]) * window;
            const double angle = 2.0 * kPi * frequency * static_cast<double>(frame) / sampleRate;
            re += sample * std::cos(angle);
            im -= sample * std::sin(angle);
        }
        powers[step] = re * re + im * im;
        if (powers[step] > powers[bestIndex]) bestIndex = step;
    }
    if (!(bestIndex > 0) || !(bestIndex < steps) || !std::isfinite(powers[bestIndex]) || !(powers[bestIndex] > 1.0e-12)) {
        return N60_AQZ_ERR_SIGNAL;
    }
    // Parabolic refinement within the small scan grid.
    const double before = powers[bestIndex - 1];
    const double center = powers[bestIndex];
    const double after = powers[bestIndex + 1];
    const double denominator = before - 2.0 * center + after;
    const double adjustment =
        std::fabs(denominator) > 1.0e-12 ? swiftMax(-1.0, swiftMin(1.0, 0.5 * (before - after) / denominator)) : 0.0;
    *outHz = coarseHz - radius + (static_cast<double>(bestIndex) + adjustment) * spacing;
    return N60_ANC_DESIGN_OK;
}

n60_anc_complex n60_aqz_shared_clock_phasor(n60_anc_complex local, double frequencyHz, uint64_t firstSampleIndex,
                                            double sampleRate) {
    const double phaseOffset =
        std::fmod(-2.0 * kPi * frequencyHz * (static_cast<double>(firstSampleIndex) / sampleRate), kTwoPi);
    const Z correction{std::cos(phaseOffset), std::sin(phaseOffset)};
    return ex(in(local) * correction);
}

int32_t n60_aqz_phasor_pair_stats(n60_anc_complex a, n60_anc_complex b, n60_aqz_phasor_pair *out) {
    if (!out) return N60_ANC_DESIGN_ERR_ARGUMENT;
    Z aPhase;
    Z bPhase;
    if (!unit(in(a), &aPhase) || !unit(in(b), &bPhase)) return N60_AQZ_ERR_DISTURBANCE;
    const double angle = std::fabs(arg(bPhase * conj(aPhase)));
    out->angleRadians = angle;
    out->variationDB = std::fabs(20.0 * std::log10(mag(in(a)) / mag(in(b))));
    out->coherence = swiftMax(0.0, 1.0 - angle / 2.0);
    out->average = ex((in(a) + in(b)) / 2.0);
    return N60_ANC_DESIGN_OK;
}

int32_t n60_aqz_anchor_closure_stats(n60_anc_complex start0, n60_anc_complex start1, n60_anc_complex return0,
                                     n60_anc_complex return1, n60_aqz_anchor_closure *out) {
    if (!out) return N60_ANC_DESIGN_ERR_ARGUMENT;
    const Z returnAnchor = (in(return0) + in(return1)) / 2.0;
    const Z startSum = in(start0) + in(start1);
    Z starting;
    Z ending;
    if (!unit(startSum, &starting) || !unit(returnAnchor, &ending)) return N60_AQZ_ERR_DISTURBANCE;
    const double closure = std::fabs(arg(ending * conj(starting)));
    out->closureRadians = closure;
    out->amplitudeDriftDB = std::fabs(20.0 * std::log10(mag(returnAnchor) / swiftMax(mag(startSum) / 2.0, 1.0e-12)));
    out->closureCoherence = 1.0 - closure / 2.0;
    return N60_ANC_DESIGN_OK;
}

double n60_aqz_a_weighting_db(double frequencyHz) { return aWeighting(frequencyHz); }
double n60_aqz_c_weighting_db(double frequencyHz) { return cWeighting(frequencyHz); }
double n60_aqz_bark(double frequencyHz) { return barkOf(frequencyHz); }
double n60_aqz_threshold_in_quiet_db(double frequencyHz) { return thresholdInQuiet(frequencyHz); }
double n60_aqz_bark_to_hz(double bark) { return barkToHz(bark); }

double n60_aqz_loudness_sone(const double *centerHz, const double *levelDB, uint32_t count) {
    if (count > 0 && (!centerHz || !levelDB)) return 0.0;
    constexpr double step = 0.25;
    double excitation[kLoudnessGrid] = {};
    for (uint32_t band = 0; band < count; ++band) {
        const double f = centerHz[band];
        const double level = levelDB[band];
        if (!(f > 0) || !std::isfinite(level)) continue;
        const double z0 = barkOf(f);
        const double upper = 24.0 + 0.23 / (f / 1000.0) - 0.2 * level;
        for (int i = 0; i < kLoudnessGrid; ++i) {
            const double z = step * static_cast<double>(i + 1);
            const double slope = z < z0 ? 27.0 * (z0 - z) : swiftMax(upper, 3.0) * (z - z0);
            excitation[i] += std::pow(10.0, (level - slope) / 10.0);
        }
    }
    double total = 0.0;
    for (int i = 0; i < kLoudnessGrid; ++i) {
        if (!(excitation[i] > 0)) continue;
        const double z = step * static_cast<double>(i + 1);
        const double f = barkToHz(z);
        const double eTQ = std::pow(10.0, thresholdInQuiet(f) / 10.0);
        const double n = 0.08 * std::pow(eTQ, 0.23) * (std::pow(0.5 + 0.5 * excitation[i] / eTQ, 0.23) - 1.0);
        total += swiftMax(0.0, n) * step;
    }
    return total * kLoudnessCalibration;
}

double n60_aqz_weighted_level_db(const double *centerHz, const double *levelDB, uint32_t count, int32_t weighting) {
    if (count > 0 && (!centerHz || !levelDB)) return -200.0;
    double power = 0.0;
    for (uint32_t i = 0; i < count; ++i) {
        const double w = weighting == 1 ? cWeighting(centerHz[i]) : aWeighting(centerHz[i]);
        power = power + std::pow(10.0, (levelDB[i] + w) / 10.0);
    }
    return power > 0 ? 10.0 * std::log10(power) : -200.0;
}

void n60_aqz_noise_band(double centerHz, double levelDB, double spreadDB, double floorDB, int32_t hasCoherence,
                        double coherence, n60_aqz_noise_band_result *out) {
    if (!out) return;
    int32_t cls;
    if (centerHz < kLowestHz) {
        cls = N60_AQZ_NOISE_NEGLIGIBLE;
    } else if (centerHz > kHighestHz) {
        cls = N60_AQZ_NOISE_ABOVE_ENVELOPE;
    } else if (levelDB - floorDB < kMinimumExcessDB) {
        cls = N60_AQZ_NOISE_NEGLIGIBLE;
    } else {
        cls = spreadDB <= kMaximumSteadySpreadDB ? N60_AQZ_NOISE_CANCELLABLE_TONAL : N60_AQZ_NOISE_NEEDS_REFERENCE;
    }
    double reduction = 0.0;
    int32_t masking = 0;
    switch (cls) {
    case N60_AQZ_NOISE_CANCELLABLE_TONAL:
        reduction = swiftMin(levelDB - floorDB, kMaximumTonalReductionDB);
        break;
    case N60_AQZ_NOISE_NEEDS_REFERENCE:
        if (hasCoherence) reduction = swiftMin(n60_anc_upstream_reduction_bound_db(coherence), levelDB - floorDB);
        break;
    case N60_AQZ_NOISE_ABOVE_ENVELOPE:
        if (levelDB > thresholdInQuiet(centerHz) + kMinimumExcessDB) masking = 1;
        break;
    default:
        break;
    }
    out->noiseClass = cls;
    out->predictedReductionDB = swiftMax(0.0, reduction);
    out->suggestMasking = masking;
}

} // extern "C"
