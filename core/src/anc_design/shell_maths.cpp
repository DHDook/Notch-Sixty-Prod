// E21 S15 part 3l (G117, G123): the Quiet Zone, feed-forward and protection shell maths, moved from the Swift control
// plane (n60/anc_design.h version 4). Each function names the Swift it replaces.
//
// Every expression keeps the operation order of the Swift it replaces, and floating-point contraction is off in this
// file (clang pragma here, -ffp-contract=off in CMake for GCC). Swift's min and max are mirrored (swiftMin, swiftMax) so
// equal and NaN operands pick the same side. Float maths stays float where the Swift was float.
//
// Control plane only: stateless (callers own every running value), no locks, never called from an audio callback.
// Three functions allocate one nothrow scratch array (probe onset, noise floors, excursion lower limit); the rest do
// not allocate. Nothing here arms, enables or authorises a live ANC path: the safety checks (microphone health,
// excursion caps, thermal hold) return the same verdicts as the Swift they replace.
#if defined(__clang__)
#pragma clang fp contract(off)
#endif

#include <algorithm>
#ifdef N60_CORE_TEST_HOOKS
#include <atomic>
#endif
#include <cfloat>
#include <cmath>
#include <cstdint>

#include "n60/anc_design.h"
#include "n60/nothrow_array.hpp"

namespace {

#ifdef N60_CORE_TEST_HOOKS
// Test builds only (the core test targets compile this file with N60_CORE_TEST_HOOKS; no product build defines it):
// countdown to a forced scratch allocation failure.
std::atomic<uint32_t> gFailAlloc{0};
inline bool forcedFailure() {
    uint32_t n = gFailAlloc.load(std::memory_order_relaxed);
    while (n > 0) {
        if (gFailAlloc.compare_exchange_weak(n, n - 1, std::memory_order_relaxed)) return n == 1;
    }
    return false;
}
#endif
template <typename T> inline bool scratch(n60::NothrowArray<T> &a, std::size_t count) {
#ifdef N60_CORE_TEST_HOOKS
    if (forcedFailure()) return false;
#endif
    return a.allocate(count);
}

constexpr double kPi = 3.14159265358979323846; // Double.pi

struct Z {
    double re{0}, im{0};
};
inline Z in(n60_anc_complex z) { return Z{z.re, z.im}; }
inline n60_anc_complex ex(Z z) { return n60_anc_complex{z.re, z.im}; }
inline Z operator+(Z a, Z b) { return {a.re + b.re, a.im + b.im}; }
inline Z operator-(Z a, Z b) { return {a.re - b.re, a.im - b.im}; }
inline Z operator*(Z a, Z b) { return {a.re * b.re - a.im * b.im, a.re * b.im + a.im * b.re}; }
inline Z operator/(Z a, double s) { return {a.re / s, a.im / s}; }
inline Z conj(Z a) { return {a.re, -a.im}; }
inline double mag(Z a) { return std::hypot(a.re, a.im); }
// ActiveQuietZoneComplex division (n60_anc_complex_div): NaN when |b|^2 is not finite or not above 1e-24.
inline Z divide(Z a, Z b) {
    const double d = b.re * b.re + b.im * b.im;
    if (!std::isfinite(d) || !(d > 1.0e-24)) return {NAN, NAN};
    return {(a.re * b.re + a.im * b.im) / d, (a.im * b.re - a.re * b.im) / d};
}

// Swift.max(x, y) is `y >= x ? y : x`; Swift.min(x, y) is `y < x ? y : x`.
template <typename T> inline T swiftMax(T x, T y) { return y >= x ? y : x; }
template <typename T> inline T swiftMin(T x, T y) { return y < x ? y : x; }

// Concatenated ragged repeats: row r starts at the sum of the earlier lengths.
inline const float *row(const float *data, const uint32_t *lengths, uint32_t r) {
    uint64_t offset = 0;
    for (uint32_t i = 0; i < r; ++i) offset += lengths[i];
    return data + offset;
}

// CombinedPathBandAnalyzer.dft: DFT of h[n] and n h[n] by rotation recurrence, renormalised every 16,384 samples.
void pathDft(const float *h, uint32_t count, double frequency, double sampleRate, Z *a, Z *b) {
    const double w = 2.0 * kPi * frequency / sampleRate;
    const double cw = std::cos(w), sw = -std::sin(w);
    double cr = 1.0, ci = 0.0;
    Z sa, sb;
    for (uint32_t n = 0; n < count; ++n) {
        const double x = static_cast<double>(h[n]);
        sa.re += x * cr;
        sa.im += x * ci;
        const double y = x * static_cast<double>(n);
        sb.re += y * cr;
        sb.im += y * ci;
        const double nr = cr * cw - ci * sw;
        ci = cr * sw + ci * cw;
        cr = nr;
        if ((n & 0x3FFFu) == 0x3FFFu) {
            const double m = std::sqrt(cr * cr + ci * ci);
            cr /= m;
            ci /= m;
        }
    }
    *a = sa;
    *b = sb;
}

// SubActuatorMultibus.dft: Hann-windowed single-bin DFT.
Z hannDft(const float *x, uint32_t count, double f, double fs) {
    double re = 0.0, im = 0.0;
    const double w0 = 2 * kPi * f / fs;
    const double n = static_cast<double>(count);
    for (uint32_t i = 0; i < count; ++i) {
        const float v = x[i];
        if (v == 0) continue;
        const double win = 0.5 - 0.5 * std::cos(2 * kPi * (static_cast<double>(i) + 0.5) / n);
        const double ph = w0 * static_cast<double>(i);
        re += win * static_cast<double>(v) * std::cos(ph);
        im -= win * static_cast<double>(v) * std::sin(ph);
    }
    return {re, im};
}

// The coherence of one frequency over the repeats; writes the band energy.
double bandCoherence(const float *data, const uint32_t *lengths, uint32_t repeats, double f, double fd, double *energy) {
    double sumRe = 0.0, sumIm = 0.0, e = 0.0;
    const float *r = data;
    for (uint32_t i = 0; i < repeats; ++i) {
        const n60_anc_complex h = n60_anc_impulse_response_at(r, lengths[i], f, fd);
        sumRe = sumRe + h.re;
        sumIm = sumIm + h.im;
        e = e + h.re * h.re + h.im * h.im;
        r += lengths[i];
    }
    *energy = e;
    return e > 0 ? (sumRe * sumRe + sumIm * sumIm) / (static_cast<double>(repeats) * e) : 0;
}

double slopeCap(double ratio, double passband, double slope, double floor) {
    return swiftMax(floor, passband - slope * swiftMax(0.0, std::log2(ratio)));
}

// ExcursionCapCurve.capDBFS: the sub's curve at or below the crossover (NaN: no sub), the mains' above it.
double capAt(double f, double mainLower, double subCrossover, double passband, double slope, double floor) {
    if (!std::isfinite(f) || !(f > 0)) return floor;
    if (!std::isnan(subCrossover) && f <= subCrossover) {
        const double edge = subCrossover * 2;
        return slopeCap(f / edge, passband, slope, floor);
    }
    return slopeCap(mainLower / f, passband, slope, floor);
}

} // namespace

extern "C" {

// ---- Scalar readouts (AdaptiveTonalLiveWorker, AdaptiveQuietZoneShadow, QuietZoneFeedForwardShadow, arming) ----

double n60_anc_amplitude_db_floor(double amplitude, double floor) {
    return 20 * std::log10(swiftMax(amplitude, floor));
}

double n60_anc_power_db_floor(double power, double floor) { return 10 * std::log10(swiftMax(power, floor)); }

double n60_anc_power_ratio_db(double numerator, double denominator) {
    return 10 * std::log10(numerator / denominator);
}

double n60_anc_reduction_db(double before, double after) {
    return 20 * std::log10(before / swiftMax(after, 1.0e-15));
}

double n60_anc_phase_degrees(double re, double im) { return std::atan2(im, re) * 180 / kPi; }

double n60_anc_phase_step_degrees(double a, double b) {
    double delta = std::fabs(a - b);
    if (delta > 180) delta = 360 - delta;
    return delta;
}

int32_t n60_anc_phasors_close(n60_anc_complex a_, n60_anc_complex b_, double toleranceDB, double toleranceDegrees) {
    const Z a = in(a_), b = in(b_);
    const double floor = 1.0e-9;
    if (mag(a) < floor || mag(b) < floor) return std::fabs(mag(a) - mag(b)) < 1.0e-6 ? 1 : 0;
    const Z ratio = divide(a, b);
    const double degrees = std::fabs(std::atan2(ratio.im, ratio.re)) * 180 / kPi;
    return (std::fabs(20 * std::log10(mag(ratio))) <= toleranceDB && degrees <= toleranceDegrees) ? 1 : 0;
}

double n60_anc_mean_power_db(double power) { return power > 0 ? 10 * std::log10(power) : -INFINITY; }

double n60_anc_smoothing_alpha(double dt, double tau) { return 1 - std::exp(-dt / tau); }

// ---- Feed-forward echo model (FeedForwardEchoModel, FeedForwardLiveEchoFeed, FeedForwardLiveWeightsFeed) ----

double n60_anc_l1(const float *x, uint32_t count) {
    double sum = 0.0;
    for (uint32_t i = 0; x && i < count; ++i) sum = sum + std::fabs(static_cast<double>(x[i]));
    return sum;
}

double n60_anc_upper_l1(const float *taps, const float *bound, uint32_t count) {
    double sum = 0.0;
    for (uint32_t i = 0; taps && bound && i < count; ++i)
        sum = sum + std::fabs(static_cast<double>(taps[i])) + static_cast<double>(bound[i]);
    return sum;
}

int32_t n60_anc_onset_index(const float *x, uint32_t count, float fraction) {
    if (!x) return -1;
    float peak = 0;
    for (uint32_t i = 0; i < count; ++i) peak = swiftMax(peak, std::fabs(x[i]));
    if (!(peak > 0) || !std::isfinite(peak)) return -1;
    const float threshold = fraction * peak;
    for (uint32_t i = 0; i < count; ++i)
        if (std::fabs(x[i]) >= threshold) return static_cast<int32_t>(i);
    return -1;
}

int32_t n60_anc_echo_side(const float *data, const uint32_t *lengths, uint32_t repeats, float onsetFraction,
                          float tailFraction, int32_t marginFrames, uint32_t maximumTaps, int32_t maximumBulk,
                          double sigmaMultiplier, float *taps, float *bound, n60_anc_echo_side_result *out) {
    if (!data || !lengths || !taps || !bound || !out || repeats == 0 || maximumTaps == 0) return N60_ANC_ERR_SILENT;
    uint32_t length = lengths[0];
    for (uint32_t r = 1; r < repeats; ++r) length = std::min(length, lengths[r]);
    if (length == 0) return N60_ANC_ERR_SILENT;
    const double n = static_cast<double>(repeats);
    // The mean is written into taps first (scratch), then moved down to start at the bulk delay.
    // It needs `length` entries, so it is computed on the fly instead.
    auto meanAt = [&](uint32_t t) -> float {
        double sum = 0.0;
        const float *r = data;
        for (uint32_t i = 0; i < repeats; ++i) {
            sum = sum + static_cast<double>(r[t]);
            r += lengths[i];
        }
        return static_cast<float>(sum / n);
    };
    float peak = 0;
    for (uint32_t t = 0; t < length; ++t) peak = swiftMax(peak, std::fabs(meanAt(t)));
    if (!(peak > 0) || !std::isfinite(peak)) return N60_ANC_ERR_SILENT;
    int64_t onset = -1;
    for (uint32_t t = 0; t < length; ++t)
        if (std::fabs(meanAt(t)) >= onsetFraction * peak) {
            onset = t;
            break;
        }
    if (onset < 0) return N60_ANC_ERR_SILENT;
    const int64_t bulk = std::max<int64_t>(onset - marginFrames, 0);
    if (bulk > maximumBulk) return N60_ANC_ERR_DELAY;
    int64_t tail = onset;
    for (int64_t t = static_cast<int64_t>(length) - 1; t >= 0; --t)
        if (std::fabs(meanAt(static_cast<uint32_t>(t))) >= tailFraction * peak) {
            tail = t;
            break;
        }
    const int64_t end = std::min({tail + 1, bulk + static_cast<int64_t>(maximumTaps), static_cast<int64_t>(length)});
    const int64_t upper = std::max(end, bulk + 1);

    // sigma: the pre-arrival noise of each repeat, or its last quarter when that is too short.
    double sigmaMax = 0;
    if (repeats > 1) {
        const float *r = data;
        bool first = true;
        for (uint32_t i = 0; i < repeats; ++i) {
            const uint64_t lo = onset >= 8 ? 0 : static_cast<uint64_t>(length) * 3 / 4;
            const uint64_t hi = onset >= 8 ? static_cast<uint64_t>(onset - 1) : length;
            double sigma = 0;
            if (hi > lo) {
                double sum = 0.0;
                for (uint64_t k = lo; k < hi; ++k) sum = sum + static_cast<double>(r[k]) * static_cast<double>(r[k]);
                sigma = std::sqrt(sum / static_cast<double>(hi - lo));
            }
            if (first || sigmaMax < sigma) sigmaMax = sigma; // Sequence.max(): replace when result < element
            first = false;
            r += lengths[i];
        }
    }
    double deviation = 0.0, magnitude = 0.0;
    uint32_t written = 0;
    for (int64_t t = bulk; t < upper; ++t) {
        const float meanValue = meanAt(static_cast<uint32_t>(t));
        const double m = static_cast<double>(meanValue);
        double d = 0;
        const float *r = data;
        for (uint32_t i = 0; i < repeats; ++i) {
            const double e = std::fabs(static_cast<double>(r[t]) - m);
            if (i == 0 || d < e) d = e;
            r += lengths[i];
        }
        taps[written] = meanValue;
        bound[written] = repeats > 1 ? static_cast<float>(d + sigmaMultiplier * sigmaMax) : 0;
        ++written;
        deviation += d;
        magnitude += std::fabs(m);
    }
    out->bulkDelay = static_cast<int32_t>(bulk);
    out->tapCount = written;
    out->deviation = repeats > 1 ? deviation / swiftMax(magnitude, 1.0e-9) : 0;
    return N60_ANC_DESIGN_OK;
}

n60_anc_complex n60_anc_impulse_response_at(const float *impulse, uint32_t count, double hz, double sampleRate) {
    const double step = -2 * kPi * hz / sampleRate;
    double re = 0.0, im = 0.0;
    double pr = 1.0, pi = 0.0;
    const double sr = std::cos(step), si = std::sin(step);
    for (uint32_t n = 0; impulse && n < count; ++n) {
        const double value = static_cast<double>(impulse[n]);
        re += value * pr;
        im += value * pi;
        if (n % 4096 == 4095) { // re-anchor the phasor
            const double angle = step * static_cast<double>(n + 1);
            pr = std::cos(angle);
            pi = std::sin(angle);
        } else {
            const double npr = pr * sr - pi * si;
            pi = pr * si + pi * sr;
            pr = npr;
        }
    }
    return n60_anc_complex{re, im};
}

n60_anc_complex n60_anc_fir_response_direct(const double *taps, uint32_t count, double frequency, double sampleRate) {
    double re = 0.0, im = 0.0;
    const double omega = 2 * kPi * frequency / sampleRate;
    for (uint32_t index = 0; taps && index < count; ++index) {
        const double angle = omega * static_cast<double>(index);
        re += taps[index] * std::cos(angle);
        im -= taps[index] * std::sin(angle);
    }
    return n60_anc_complex{re, im};
}

double n60_anc_repeat_coherence(const float *data, const uint32_t *lengths, uint32_t repeats,
                                const double *frequenciesHz, uint32_t frequencyCount, double sampleRate) {
    if (!data || !lengths || !frequenciesHz || repeats == 0 || frequencyCount == 0) return 0;
    double top = 0;
    for (uint32_t k = 0; k < frequencyCount; ++k) {
        double energy = 0;
        bandCoherence(data, lengths, repeats, frequenciesHz[k], sampleRate, &energy);
        if (k == 0 || top < energy) top = energy;
    }
    bool any = false;
    double lowest = 0;
    for (uint32_t k = 0; k < frequencyCount; ++k) {
        double energy = 0;
        const double value = bandCoherence(data, lengths, repeats, frequenciesHz[k], sampleRate, &energy);
        if (!(energy > 1.0e-6 * top)) continue;
        if (!any || value < lowest) lowest = value; // Sequence.min(): replace when element < result
        any = true;
    }
    return any ? lowest : 0;
}

uint32_t n60_anc_echo_resample_count(uint32_t count, double ratio, uint32_t maximumTaps) {
    const double rounded = std::round(static_cast<double>(count) / ratio);
    const int64_t n = std::max<int64_t>(1, static_cast<int64_t>(rounded));
    return static_cast<uint32_t>(std::min<int64_t>(maximumTaps, n));
}

void n60_anc_echo_resample(const float *taps, uint32_t count, double ratio, float *out, uint32_t outCount) {
    if (!taps || !out || count == 0) return;
    const double half = 8.0;
    for (uint32_t j = 0; j < outCount; ++j) {
        out[j] = 0;
        const double position = static_cast<double>(j) * ratio;
        const int64_t lo = std::max<int64_t>(0, static_cast<int64_t>(std::ceil(position - half)));
        const int64_t hi = std::min<int64_t>(static_cast<int64_t>(count) - 1, static_cast<int64_t>(std::floor(position + half)));
        if (lo > hi) continue;
        double sum = 0.0;
        for (int64_t k = lo; k <= hi; ++k) {
            const double x = position - static_cast<double>(k);
            const double sinc = x == 0 ? 1.0 : std::sin(kPi * x) / (kPi * x);
            const double window = 0.5 * (1 + std::cos(kPi * x / half));
            sum += static_cast<double>(taps[k]) * sinc * window;
        }
        out[j] = static_cast<float>(sum * ratio);
    }
}

float n60_anc_change_energy(const float *a, uint32_t count, const float *b, uint32_t bCount) {
    if (b && bCount < count) return NAN;
    float sum = 0;
    for (uint32_t i = 0; a && i < count; ++i) {
        const float d = a[i] - (b ? b[i] : 0.0f);
        sum += d * d;
    }
    return sum;
}

// ---- Drive aligner (FeedForwardDriveAligner) ----

int32_t n60_anc_line_fit(const double *x, const double *y, uint32_t count, double *slope, double *intercept,
                         double *worstResidual) {
    if (!x || !y || count == 0 || !slope || !intercept || !worstResidual) return N60_ANC_ERR_SILENT;
    const double n = static_cast<double>(count);
    const double i0 = x[0], t0 = y[0];
    double sx = 0.0, sy = 0.0, sxx = 0.0, sxy = 0.0;
    for (uint32_t k = 0; k < count; ++k) {
        const double xx = x[k] - i0, yy = y[k] - t0;
        sx += xx;
        sy += yy;
        sxx += xx * xx;
        sxy += xx * yy;
    }
    const double denominator = n * sxx - sx * sx;
    if (!(denominator > 0)) return N60_ANC_ERR_SILENT;
    const double s = (n * sxy - sx * sy) / denominator;
    const double c = (sy - s * sx) / n;
    if (!(s > 0) || !std::isfinite(s)) return N60_ANC_ERR_SILENT;
    double worst = 0.0;
    for (uint32_t k = 0; k < count; ++k) worst = swiftMax(worst, std::fabs(y[k] - t0 - (c + s * (x[k] - i0))));
    *slope = s;
    *intercept = c;
    *worstResidual = worst;
    return N60_ANC_DESIGN_OK;
}

double n60_anc_clock_drift_ppm(double driveSlope, double micSlope, double driveRate, double micRate) {
    const double measuredRatio = driveSlope == 0 ? 0 : (1 / driveSlope) / (1 / micSlope);
    const double nominalRatio = driveRate / micRate;
    return (measuredRatio / nominalRatio - 1) * 1.0e6;
}

// ---- Probe and bench loopback (QuietZoneFeedForwardProbe, QuietZoneBenchLoopback) ----

int32_t n60_anc_probe_onset(const float *probe, uint32_t probeCount, const float *recorded, uint32_t recordedCount,
                            double minimumCorrelation, n60_anc_probe_result *out) {
    if (!probe || !recorded || !out || probeCount == 0 || recordedCount < probeCount) return N60_ANC_ERR_QUALITY;
    double probeMean = 0.0;
    for (uint32_t i = 0; i < probeCount; ++i) probeMean = probeMean + static_cast<double>(probe[i]);
    probeMean = probeMean / static_cast<double>(probeCount);
    n60::NothrowArray<double> reference;
    const uint32_t offsets = recordedCount - probeCount + 1;
    n60::NothrowArray<double> scores;
    if (!scratch(reference, probeCount) || !scratch(scores, offsets)) return N60_ANC_DESIGN_ERR_ALLOC;
    double referencePower = 0.0;
    for (uint32_t i = 0; i < probeCount; ++i) {
        reference[i] = static_cast<double>(probe[i]) - probeMean;
        referencePower = referencePower + reference[i] * reference[i];
    }
    if (!(referencePower > 1.0e-7)) return N60_ANC_ERR_QUALITY;
    double bestScore = 0.0;
    for (uint32_t offset = 0; offset < offsets; ++offset) {
        double dot = 0.0, samplePower = 0.0, sampleMean = 0.0;
        for (uint32_t i = 0; i < probeCount; ++i) sampleMean += static_cast<double>(recorded[offset + i]);
        sampleMean /= static_cast<double>(probeCount);
        for (uint32_t i = 0; i < probeCount; ++i) {
            const double y = static_cast<double>(recorded[offset + i]) - sampleMean;
            dot += reference[i] * y;
            samplePower += y * y;
        }
        const double score = std::fabs(dot) / std::sqrt(swiftMax(referencePower * samplePower, 1.0e-20));
        scores[offset] = score;
        bestScore = swiftMax(bestScore, score);
    }
    if (!(bestScore >= minimumCorrelation)) return N60_ANC_ERR_QUALITY;
    // The first strong correlated onset, not the largest late reflected peak.
    const double threshold = swiftMax(minimumCorrelation, bestScore * 0.90);
    int64_t onset = -1;
    for (uint32_t i = 0; i < offsets; ++i)
        if (scores[i] >= threshold) {
            onset = i;
            break;
        }
    if (onset < 64) return N60_ANC_ERR_QUALITY; // no onset, or no trustworthy pre-event noise floor
    double event = 0.0;
    for (uint32_t i = 0; i < probeCount; ++i) {
        const double v = static_cast<double>(recorded[onset + i]);
        event = event + v * v;
    }
    const double eventRMS = std::sqrt(event / static_cast<double>(probeCount));
    double before = 0.0;
    for (int64_t i = 0; i < onset; ++i) {
        const double v = static_cast<double>(recorded[i]);
        before = before + v * v;
    }
    const double preNoise = std::sqrt(before / static_cast<double>(onset));
    out->onset = static_cast<int32_t>(onset);
    out->bestScore = bestScore;
    out->snrDB = 20 * std::log10(eventRMS / swiftMax(preNoise, 1.0e-8));
    return N60_ANC_DESIGN_OK;
}

int32_t n60_anc_loopback_correlate(const float *stimulus, uint32_t n, const float *recorded, uint32_t recordedCount,
                                   n60_anc_loopback_result *out) {
    if (!stimulus || !recorded || !out || n == 0 || recordedCount < n) return N60_ANC_ERR_SILENT;
    double mean = 0;
    for (uint32_t i = 0; i < n; ++i) mean = mean + static_cast<double>(stimulus[i]);
    mean = mean / static_cast<double>(n);
    double energy = 0;
    for (uint32_t i = 0; i < n; ++i) {
        const double c = static_cast<double>(stimulus[i]) - mean;
        energy = energy + c * c;
    }
    if (!(energy > 0.01)) return N60_ANC_ERR_SILENT;
    int64_t bestIndex = -1;
    double bestScore = 0.0, secondBest = 0.0;
    const int64_t window = n;
    for (uint32_t offset = 0; offset <= recordedCount - n; ++offset) {
        double yMean = 0.0;
        for (uint32_t i = 0; i < n; ++i) yMean += static_cast<double>(recorded[offset + i]);
        yMean /= static_cast<double>(n);
        double dot = 0.0, power = 0.0;
        for (uint32_t i = 0; i < n; ++i) {
            const double y = static_cast<double>(recorded[offset + i]) - yMean;
            dot += (static_cast<double>(stimulus[i]) - mean) * y;
            power += y * y;
        }
        const double correlation = std::fabs(dot) / std::sqrt(swiftMax(power * energy, 1.0e-20));
        const int64_t distance = std::llabs(static_cast<int64_t>(offset) - bestIndex);
        if (correlation > bestScore) {
            // Nearby offsets reflect the same impulse: the second best counts only a whole window away.
            if (bestIndex >= 0 && distance >= window) secondBest = swiftMax(secondBest, bestScore);
            bestScore = correlation;
            bestIndex = offset;
        } else if (bestIndex >= 0 && distance >= window) {
            secondBest = swiftMax(secondBest, correlation);
        }
    }
    double snr = NAN;
    if (bestIndex >= 1) {
        double noise = 0.0, signal = 0.0;
        for (int64_t i = 0; i < bestIndex; ++i) noise = noise + static_cast<double>(recorded[i]) * static_cast<double>(recorded[i]);
        noise = noise / static_cast<double>(bestIndex);
        for (uint32_t i = 0; i < n; ++i) {
            const double v = static_cast<double>(recorded[bestIndex + i]);
            signal = signal + v * v;
        }
        signal = signal / static_cast<double>(n);
        snr = 10 * std::log10(signal / swiftMax(noise, 1.0e-15));
    }
    out->bestIndex = static_cast<int32_t>(bestIndex);
    out->bestScore = bestScore;
    out->secondScore = secondBest;
    out->snrDB = snr;
    return N60_ANC_DESIGN_OK;
}

double n60_anc_upper_median_spread(double *values, uint32_t count, double *spread) {
    if (!values || count == 0) {
        if (spread) *spread = 0;
        return 0;
    }
    std::sort(values, values + count);
    const double median = values[count / 2];
    double variation = 0.0;
    for (uint32_t i = 0; i < count; ++i) variation = swiftMax(variation, std::fabs(values[i] - median));
    if (spread) *spread = variation;
    return median;
}

// ---- Combined path and multibus (QuietZone/CombinedPathBandAnalysis, QuietZone/SubActuatorMultibus) ----

uint32_t n60_anc_path_band_centres(double *out, uint32_t capacity) {
    uint32_t n = 0;
    for (int k = 0; k <= 28; ++k) {
        const double center = 20.0 * std::pow(10.0, static_cast<double>(k) / 10.0);
        if (!(center <= 505.0)) continue;
        if (out && n < capacity) out[n] = center;
        ++n;
    }
    return n;
}

uint32_t n60_anc_combined_path_bands(const float *h, uint32_t count, double sampleRate, n60_anc_path_band *out,
                                     uint32_t capacity) {
    if (!h || !out || count == 0 || !(sampleRate > 0) || !std::isfinite(sampleRate)) return 0;
    for (uint32_t i = 0; i < count; ++i)
        if (!std::isfinite(h[i])) return 0;
    const double perBand = static_cast<double>(N60_ANC_PATH_BAND_FREQUENCIES);
    const double edge = std::pow(2.0, 1.0 / 6.0);
    double energies[N60_ANC_PATH_BAND_CAPACITY];
    double delays[N60_ANC_PATH_BAND_CAPACITY];
    // One grid for the analysis and the Swift band list (n60_anc_path_band_centres).
    double centres[N60_ANC_PATH_BAND_CAPACITY];
    const uint32_t gridCount = std::min<uint32_t>(n60_anc_path_band_centres(centres, N60_ANC_PATH_BAND_CAPACITY),
                                                  N60_ANC_PATH_BAND_CAPACITY);
    uint32_t bands = 0;
    for (uint32_t k = 0; k < gridCount && bands < capacity; ++k) {
        const double center = centres[k];
        const double low = center / edge, high = center * edge;
        double weightSum = 0.0, weightedDelay = 0.0, magSum = 0.0;
        for (uint32_t j = 0; j < N60_ANC_PATH_BAND_FREQUENCIES; ++j) {
            const double f = low + (high - low) * static_cast<double>(j) / (perBand - 1);
            Z h0, h1;
            pathDft(h, count, f, sampleRate, &h0, &h1);
            const double power = h0.re * h0.re + h0.im * h0.im;
            if (!(power > 0)) continue;
            // Re(H1 / H0) = (H1 . conj(H0)) / |H0|^2, where H1 is the DFT of n h[n].
            const double tau = (h1.re * h0.re + h1.im * h0.im) / power / sampleRate;
            weightSum += power;
            weightedDelay += power * tau;
            magSum += std::sqrt(power);
        }
        energies[bands] = weightSum / perBand;
        delays[bands] = weightSum > 0 ? weightedDelay / weightSum : 0;
        out[bands] = n60_anc_path_band{center, low, high, magSum / perBand, NAN};
        ++bands;
    }
    if (bands == 0) return 0;
    double peak = energies[0];
    for (uint32_t i = 1; i < bands; ++i)
        if (peak < energies[i]) peak = energies[i];
    if (!(peak > 0)) return bands;
    const double floor = peak * std::pow(10.0, N60_ANC_PATH_SILENCE_FLOOR_DB / 10.0);
    for (uint32_t i = 0; i < bands; ++i)
        if (energies[i] >= floor) out[i].delaySeconds = delays[i];
    return bands;
}

uint32_t n60_anc_boxcar_decimate(const float *x, uint32_t count, uint32_t factor, float *out) {
    if (!x || !out) return 0;
    if (factor <= 1) {
        std::copy(x, x + count, out);
        return count;
    }
    const uint32_t n = count / factor;
    for (uint32_t i = 0; i < n; ++i) {
        double sum = 0.0;
        for (uint32_t k = 0; k < factor; ++k) sum += static_cast<double>(x[i * factor + k]);
        out[i] = static_cast<float>(sum / static_cast<double>(factor));
    }
    return n;
}

double n60_anc_hann_power(const float *x, uint32_t count, double frequencyHz, double sampleRate) {
    if (!x) return 0;
    const Z d = hannDft(x, count, frequencyHz, sampleRate);
    return d.re * d.re + d.im * d.im;
}

int32_t n60_anc_band_transfer(const float *dry, const float *rendered, uint32_t count, double lowHz, double highHz,
                              double sampleRate, double *gain, double *delaySeconds) {
    if (!dry || !rendered || !gain || !delaySeconds) return N60_ANC_ERR_SILENT;
    constexpr uint32_t kCount = N60_ANC_PATH_BAND_FREQUENCIES;
    double fs[kCount];
    Z h[kCount];
    for (uint32_t k = 0; k < kCount; ++k) {
        fs[k] = lowHz + (highHz - lowHz) * static_cast<double>(k) / static_cast<double>(kCount - 1);
        const Z x = hannDft(dry, count, fs[k], sampleRate), y = hannDft(rendered, count, fs[k], sampleRate);
        const double den = x.re * x.re + x.im * x.im;
        if (!(den > 0)) {
            *gain = 0;
            *delaySeconds = NAN;
            return N60_ANC_ERR_SILENT;
        }
        h[k] = Z{(y.re * x.re + y.im * x.im) / den, (y.im * x.re - y.re * x.im) / den};
    }
    double sum = 0;
    for (uint32_t k = 0; k < kCount; ++k) sum = sum + std::sqrt(h[k].re * h[k].re + h[k].im * h[k].im);
    *gain = sum / static_cast<double>(kCount);
    // Group delay from the phase slope between neighbouring frequencies, weighted by power.
    double weighted = 0.0, weights = 0.0;
    for (uint32_t k = 1; k < kCount; ++k) {
        const Z a = h[k - 1], b = h[k];
        const Z rel{b.re * a.re + b.im * a.im, b.im * a.re - b.re * a.im};
        const double dphi = std::atan2(rel.im, rel.re);
        const double power = (a.re * a.re + a.im * a.im) + (b.re * b.re + b.im * b.im);
        weighted += power * (-dphi / (2 * kPi * (fs[k] - fs[k - 1])));
        weights += power;
    }
    *delaySeconds = weights > 0 ? weighted / weights : NAN;
    return N60_ANC_DESIGN_OK;
}

// ---- Splitter sweep and sub-path records (QuietZone/SubSweepAnalysis, QuietZone/SubPathMeasurement) ----

uint32_t n60_anc_log_sweep_length(double sampleRate, double sweepSeconds, double tailSeconds) {
    if (!(sampleRate > 0) || !std::isfinite(sampleRate)) return 0;
    return static_cast<uint32_t>(static_cast<int64_t>(sweepSeconds * sampleRate) +
                                 static_cast<int64_t>(tailSeconds * sampleRate));
}

void n60_anc_log_sweep(double sampleRate, double startHz, double endHz, double sweepSeconds, double fadeSeconds,
                       double peak, float *out, uint32_t count) {
    if (!out) return;
    std::fill(out, out + count, 0.0f);
    if (!(sampleRate > 0) || !std::isfinite(sampleRate)) return;
    const int64_t n = static_cast<int64_t>(sweepSeconds * sampleRate);
    const double k = std::log(endHz / startHz);
    for (int64_t i = 0; i < n && i < static_cast<int64_t>(count); ++i) {
        const double t = static_cast<double>(i) / sampleRate;
        const double phase = 2 * kPi * startHz * sweepSeconds / k * (std::exp(t / sweepSeconds * k) - 1);
        const double fade = swiftMin(swiftMin(1.0, static_cast<double>(i) / (fadeSeconds * sampleRate)),
                                     static_cast<double>(n - i) / (fadeSeconds * sampleRate));
        out[i] = static_cast<float>(peak * fade * std::sin(phase));
    }
}

uint32_t n60_anc_ragged_mean(const float *data, const uint32_t *lengths, uint32_t repeats, float *out) {
    if (!data || !lengths || !out) return 0;
    uint32_t length = 0;
    for (uint32_t r = 0; r < repeats; ++r) length = std::max(length, lengths[r]);
    std::fill(out, out + length, 0.0f);
    for (uint32_t r = 0; r < repeats; ++r) {
        const float *x = row(data, lengths, r);
        for (uint32_t i = 0; i < lengths[r]; ++i) out[i] += x[i];
    }
    const float divisor = static_cast<float>(std::max<uint32_t>(repeats, 1));
    for (uint32_t i = 0; i < length; ++i) out[i] = out[i] / divisor;
    return length;
}

uint32_t n60_anc_padded_sum(const float *a, uint32_t aCount, const float *b, uint32_t bCount, float *out) {
    if (!out) return 0;
    const uint32_t length = std::max(aCount, bCount);
    std::fill(out, out + length, 0.0f);
    for (uint32_t i = 0; a && i < aCount; ++i) out[i] += a[i];
    for (uint32_t i = 0; b && i < bCount; ++i) out[i] += b[i];
    return length;
}

// ---- Plant, seed, virtual microphone, noise survey, head position, latency ----

double n60_anc_bass_condition_gram_db(const n60_anc_complex *left, const n60_anc_complex *right, uint32_t count) {
    if (!left || !right) return INFINITY;
    double a = 0.0, d = 0.0;
    Z b;
    for (uint32_t i = 0; i < count; ++i) {
        const Z l = in(left[i]), r = in(right[i]);
        a += mag(l) * mag(l);
        d += mag(r) * mag(r);
        b = b + conj(l) * r;
    }
    const double trace = a + d;
    const double det = a * d - mag(b) * mag(b);
    if (count < 2 || !std::isfinite(trace) || !(trace > 0) || !std::isfinite(det) || !(det > 1.0e-15 * trace * trace))
        return INFINITY;
    const double root = std::sqrt(swiftMax(trace * trace - 4 * det, 0.0));
    const double largest = (trace + root) / 2;
    const double smallest = det / largest;
    return 10 * std::log10(largest / smallest);
}

n60_anc_complex n60_anc_advance_phasor(n60_anc_complex s, double frequencyHz, int32_t bulkDelay, double sampleRate) {
    const double angle = 2 * kPi * frequencyHz * static_cast<double>(bulkDelay) / sampleRate;
    return ex(in(s) * Z{std::cos(angle), std::sin(angle)});
}

int32_t n60_anc_complex_mean_scatter(const n60_anc_complex *values, uint32_t count, n60_anc_complex *mean,
                                     double *scatter) {
    if (!values || count == 0 || !mean || !scatter) return N60_ANC_ERR_SILENT;
    Z sum;
    for (uint32_t i = 0; i < count; ++i) sum = sum + in(values[i]);
    const Z m = sum / static_cast<double>(count);
    if (!(mag(m) > 1.0e-12)) return N60_ANC_ERR_SILENT;
    double dev = 0.0;
    for (uint32_t i = 0; i < count; ++i) {
        const Z d = in(values[i]) - m;
        dev += d.re * d.re + d.im * d.im;
    }
    *mean = ex(m);
    *scatter = std::sqrt(dev / static_cast<double>(count)) / mag(m);
    return N60_ANC_DESIGN_OK;
}

void n60_anc_mean_spread(const double *values, uint32_t count, double *mean, double *spread) {
    if (!mean || !spread) return;
    double m = 0;
    for (uint32_t i = 0; values && i < count; ++i) m = m + values[i];
    m = m / static_cast<double>(count);
    double variance = 0;
    for (uint32_t i = 0; values && i < count; ++i) variance = variance + (values[i] - m) * (values[i] - m);
    variance = variance / static_cast<double>(count);
    *mean = m;
    *spread = std::sqrt(variance);
}

int32_t n60_anc_noise_floors(const double *frequencyHz, const double *mean, uint32_t count, double *floorOut) {
    if (!frequencyHz || !mean || !floorOut) return N60_ANC_DESIGN_ERR_ARGUMENT;
    n60::NothrowArray<double> neighbours;
    if (count > 0 && !scratch(neighbours, count)) return N60_ANC_DESIGN_ERR_ALLOC;
    for (uint32_t e = 0; e < count; ++e) {
        uint32_t used = 0;
        const double f = frequencyHz[e];
        for (uint32_t i = 0; i < count; ++i)
            if (frequencyHz[i] != f && frequencyHz[i] >= f / 2 && frequencyHz[i] <= f * 2) neighbours[used++] = mean[i];
        double floor = mean[e];
        if (used > 0) {
            std::sort(&neighbours[0], &neighbours[0] + used);
            floor = neighbours[used / 2];
        }
        floorOut[e] = swiftMin(floor, mean[e]);
    }
    return N60_ANC_DESIGN_OK;
}

double n60_anc_distance3(double ax, double ay, double az, double bx, double by, double bz) {
    return std::sqrt((ax - bx) * (ax - bx) + (ay - by) * (ay - by) + (az - bz) * (az - bz));
}

uint32_t n60_anc_head_weights(const double *positions, uint32_t count, double x, double y, double z,
                              double trustRadius, uint32_t neighbours, uint32_t *indices, double *weights) {
    if (!positions || !indices || !weights || count == 0 || neighbours == 0) return 0;
    auto distance = [&](uint32_t i) {
        const double dx = positions[3 * i] - x, dy = positions[3 * i + 1] - y, dz = positions[3 * i + 2] - z;
        return std::sqrt(dx * dx + dy * dy + dz * dz);
    };
    // The `neighbours` nearest in a stable order (ties keep the lower index), as a stable sort then a prefix.
    double chosen[N60_ANC_HEAD_MAX_NEIGHBOURS];
    const uint32_t want = std::min<uint32_t>(std::min<uint32_t>(neighbours, count), N60_ANC_HEAD_MAX_NEIGHBOURS);
    uint32_t picked = 0;
    while (picked < want) {
        int64_t best = -1;
        double bestDistance = 0;
        for (uint32_t i = 0; i < count; ++i) {
            bool taken = false;
            for (uint32_t j = 0; j < picked; ++j) taken = taken || indices[j] == i;
            if (taken) continue;
            const double d = distance(i);
            if (best < 0 || d < bestDistance) {
                best = i;
                bestDistance = d;
            }
        }
        indices[picked] = static_cast<uint32_t>(best);
        chosen[picked] = bestDistance;
        ++picked;
    }
    if (!(chosen[0] <= trustRadius)) return 0;
    if (chosen[0] < 1.0e-6) {
        weights[0] = 1;
        return 1;
    }
    uint32_t used = 0;
    for (uint32_t j = 0; j < picked; ++j) {
        if (!(chosen[j] <= trustRadius)) continue;
        indices[used] = indices[j];
        chosen[used] = chosen[j];
        ++used;
    }
    double total = 0;
    for (uint32_t j = 0; j < used; ++j) total = total + 1 / (chosen[j] * chosen[j]);
    for (uint32_t j = 0; j < used; ++j) weights[j] = (1 / (chosen[j] * chosen[j])) / total;
    return used;
}

void n60_anc_head_room_position(double x, double y, double z, double yawRadians, double cameraX, double cameraY,
                                double cameraZ, double out[3]) {
    if (!out) return;
    const double forward = -cameraZ;
    const double c = std::cos(yawRadians), s = std::sin(yawRadians);
    out[0] = x + forward * c + (-cameraX) * (-s);
    out[1] = y + forward * s + (-cameraX) * c;
    out[2] = z + cameraY;
}

void n60_anc_latency_sums(const double *latency, const double *upper, const double *jitter, const double *sigma,
                          uint32_t count, double out[5]) {
    if (!out) return;
    double nominal = 0.0, excess = 0.0, j = 0.0, s = 0.0;
    for (uint32_t i = 0; latency && upper && jitter && sigma && i < count; ++i) {
        nominal = nominal + latency[i];
        excess = excess + upper[i] - latency[i];
        j = j + jitter[i];
        s = s + sigma[i];
    }
    out[0] = nominal;
    out[1] = excess;
    out[2] = j;
    out[3] = s;
    out[4] = nominal + excess + j + 3 * s;
}

// ---- Excursion protection (ExcursionCap) ----

int32_t n60_anc_excursion_lower_limit_hz(const double *frequenciesHz, const double *magnitudeDB, uint32_t count,
                                         double *hz) {
    if (!frequenciesHz || !magnitudeDB || !hz || count < 4) return 0;
    struct P {
        double f, db;
    };
    n60::NothrowArray<P> points;
    if (!scratch(points, count)) return -1;
    uint32_t n = 0;
    for (uint32_t i = 0; i < count; ++i)
        if (std::isfinite(frequenciesHz[i]) && frequenciesHz[i] > 0 && std::isfinite(magnitudeDB[i]))
            points[n++] = P{frequenciesHz[i], magnitudeDB[i]};
    std::stable_sort(&points[0], &points[0] + n, [](const P &a, const P &b) { return a.f < b.f; });
    double sum = 0;
    uint32_t referenceCount = 0;
    for (uint32_t i = 0; i < n; ++i)
        if (points[i].f >= 200 && points[i].f <= 1000) {
            sum = sum + points[i].db;
            ++referenceCount;
        }
    if (referenceCount == 0) return 0;
    const double target = sum / static_cast<double>(referenceCount) - 10;
    int64_t index = -1;
    for (int64_t i = static_cast<int64_t>(n) - 1; i >= 0; --i)
        if (points[i].f < 200) {
            index = i;
            break;
        }
    if (index < 0) return 0;
    for (; index >= 0; --index) {
        if (points[index].db < target) {
            if (index + 1 >= static_cast<int64_t>(n)) return 0;
            const double f0 = points[index].f, l0 = points[index].db;
            const double f1 = points[index + 1].f, l1 = points[index + 1].db;
            if (!(l1 > l0)) {
                *hz = f1;
                return 1;
            }
            const double t = (target - l0) / (l1 - l0);
            *hz = std::exp(std::log(f0) + t * (std::log(f1) - std::log(f0)));
            return 1;
        }
    }
    return 0;
}

double n60_anc_excursion_slope_cap_dbfs(double ratio, double passbandDBFS, double slopeDBPerOctave,
                                        double floorDBFS) {
    return slopeCap(ratio, passbandDBFS, slopeDBPerOctave, floorDBFS);
}

double n60_anc_excursion_cap_dbfs(double frequencyHz, double mainLowerLimitHz, double subCrossoverHz,
                                  double passbandDBFS, double slopeDBPerOctave, double floorDBFS) {
    return capAt(frequencyHz, mainLowerLimitHz, subCrossoverHz, passbandDBFS, slopeDBPerOctave, floorDBFS);
}

double n60_anc_excursion_tracked_cap_dbfs(double f, double mainLower, double subCrossover, double passband,
                                          double slope, double floor, double span) {
    return swiftMin(swiftMin(capAt(f * (1 - span), mainLower, subCrossover, passband, slope, floor),
                             capAt(f, mainLower, subCrossover, passband, slope, floor)),
                    capAt(f * (1 + span), mainLower, subCrossover, passband, slope, floor));
}

double n60_anc_thermal_mean(double meanPower, double dt, double tau, double peakLinear) {
    const double alpha = 1 - std::exp(-dt / tau);
    return meanPower + alpha * (peakLinear * peakLinear / 2 - meanPower);
}

void n60_anc_limit_gain(float *re, float *im, float limit) {
    if (!re || !im) return;
    const float magnitude = std::hypot(*re, *im);
    if (magnitude > limit) {
        const float scale = limit / magnitude;
        *re *= scale;
        *im *= scale;
    }
}

// ---- Tonal worker (AdaptiveTonalLiveWorker) ----

void n60_anc_tonal_synth(const float *weights, const double *frequencyHz, uint32_t toneCount, double sampleRate,
                         double *phases, float *out, uint32_t count) {
    if (!out) return;
    for (uint32_t n = 0; n < count; ++n) {
        double value = 0.0;
        for (uint32_t k = 0; weights && frequencyHz && phases && k < toneCount; ++k) {
            value += static_cast<double>(weights[2 * k]) * std::cos(phases[k]) -
                     static_cast<double>(weights[2 * k + 1]) * std::sin(phases[k]);
            phases[k] += 2 * kPi * frequencyHz[k] / sampleRate;
            if (phases[k] > 2 * kPi) phases[k] -= 2 * kPi;
        }
        out[n] = static_cast<float>(value);
    }
}

int32_t n60_anc_reseed_weight(const float weight[2], const float reference[2], const float path[2], float out[2]) {
    if (!weight || !reference || !path || !out) return 0;
    if (!(std::hypot(path[0], path[1]) > 1.0e-9f)) return 0;
    const float pr = weight[0] * reference[0] - weight[1] * reference[1];
    const float pi = weight[0] * reference[1] + weight[1] * reference[0];
    const float d = path[0] * path[0] + path[1] * path[1];
    out[0] = (pr * path[0] + pi * path[1]) / d;
    out[1] = (pi * path[0] - pr * path[1]) / d;
    return 1;
}

// ---- Microphone signal check (LiveTreatmentArm MicrophoneSignalCheck) ----

int32_t n60_anc_microphone_check(const float *frames, uint32_t count, float clipMagnitude, double clippedFraction,
                                 double offsetLimit) {
    if (!frames || count == 0) return N60_ANC_MIC_OK;
    double sum = 0.0;
    uint32_t clipped = 0;
    float low = FLT_MAX, high = -FLT_MAX;
    for (uint32_t i = 0; i < count; ++i) {
        const float sample = frames[i];
        if (!std::isfinite(sample)) return N60_ANC_MIC_NON_FINITE;
        sum += static_cast<double>(sample);
        if (std::fabs(sample) >= clipMagnitude) ++clipped;
        low = swiftMin(low, sample);
        high = swiftMax(high, sample);
    }
    // All-zero blocks are digital silence, handled by the silence floor, not "frozen".
    if (low == high && low != 0) return N60_ANC_MIC_FROZEN;
    if (static_cast<double>(clipped) / static_cast<double>(count) >= clippedFraction) return N60_ANC_MIC_CLIPPED;
    if (std::fabs(sum / static_cast<double>(count)) >= offsetLimit) return N60_ANC_MIC_DC_OFFSET;
    return N60_ANC_MIC_OK;
}

// ---- Version 5: zone and virtual-design readouts (QuietZoneZones, QuietZoneVirtualDesign) ----

double n60_anc_amplitude_ratio_db(double numerator, double denominator, double floor) {
    return 20 * std::log10(swiftMax(numerator, floor) / swiftMax(denominator, floor));
}

#ifdef N60_CORE_TEST_HOOKS
void n60_anc_design_test_fail_alloc(uint32_t nth) { gFailAlloc.store(nth, std::memory_order_relaxed); }
#endif

} // extern "C"
