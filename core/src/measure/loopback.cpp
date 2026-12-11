// E21 S15 part 3a (G93): loopback probe analysis (n60/measure.h v13, "Loopback probe analysis").
//
// Moved from the shell's LoopbackProbe (E22 S0b) so the bench kit's maths live in the core (owner rule, 9 Dec 2026).
// Offline (control or worker thread): allocates, deterministic (fixed summation order, seeded noise), never throws
// across the C boundary and is never called from an audio callback.
//
// Derivations:
//  - delay: normalised cross-correlation r[k] = sum_j c[k + j] s[j] / sqrt(E_s E_c[k]) over the lag window, computed as
//    the linear convolution of the capture window with the reversed segment (n60_measure_convolve), read from m - 1.
//    The peak is refined by the vertex of the parabola through the three raw correlations around it.
//  - true peak: ITU-R BS.1770-4 annex 2 (oversample by 4 and take the largest magnitude); the interpolator is a
//    32-tap Hann-windowed sinc per fractional phase 1/4, 2/4, 3/4.
//  - null depth: 10 log10(sum (r - g c)^2 / sum r^2), g the least-squares gain sum r c / sum c^2 when fitted.
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <vector>

#include "n60/measure.h"

namespace {

constexpr double kPi = 3.14159265358979323846;
constexpr float kStimulusPeak = 0.25118864f;  // -12 dBFS
constexpr int64_t kMinSegment = 16;
constexpr int kTruePeakHalf = 16;  // 32 taps per phase

double toDb(double linear) {
    return linear > 0 ? std::max(N60_MEASURE_LOOPBACK_DB_FLOOR, 20.0 * std::log10(linear)) : N60_MEASURE_LOOPBACK_DB_FLOOR;
}

bool fitsInt64(uint64_t v) { return v <= static_cast<uint64_t>(INT64_MAX / 4); }

// Every double-to-integer cast below is of rate x seconds with both bounded here, so it is in range.
bool validRate(double rate) { return rate > 0 && rate <= N60_MEASURE_LOOPBACK_MAX_RATE; }
bool validSeconds(double s) { return s >= 0 && s <= N60_MEASURE_LOOPBACK_MAX_SECONDS; }

// Least-squares gain of the aligned capture onto the reference over n samples.
double fittedGain(const float *reference, const float *captured, uint64_t delay, uint64_t n) {
    double cross = 0.0;
    double capEnergy = 0.0;
    for (uint64_t i = 0; i < n; ++i) {
        const double r = reference[i];
        const double c = captured[i + delay];
        cross += r * c;
        capEnergy += c * c;
    }
    return capEnergy > 0 ? cross / capEnergy : 1.0;
}

// Shared by find_delay and drift: lags are signed here so the callers' range arithmetic cannot wrap.
bool findDelay(const float *reference, int64_t referenceCount, int64_t referenceStart, int64_t length,
               const float *captured, int64_t capturedCount, int64_t lagLo, int64_t lagHi, double sampleRate,
               n60_measure_loopback_delay *out) {
    if (reference == nullptr || captured == nullptr || out == nullptr) return false;
    if (!validRate(sampleRate) || lagLo < 0 || lagHi < lagLo || referenceStart < 0 ||
        referenceStart >= referenceCount || length <= 0) {
        return false;
    }
    const int64_t m = std::min(length, referenceCount - referenceStart);
    if (m < kMinSegment) return false;
    const int64_t lagCount = lagHi - lagLo + 1;
    const int64_t base = referenceStart + lagLo;
    const int64_t needed = referenceStart + lagHi + m;
    if (capturedCount < needed) return false;  // also bounds the buffers below by the caller's own capture
    const float *segment = reference + referenceStart;
    const float *window = captured + base;
    const int64_t windowCount = needed - base;

    // n60_measure_convolve refuses a result over N60_MEASURE_MAX_TRANSFORM; refuse it here, before allocating.
    if (static_cast<uint64_t>(windowCount + m - 1) > N60_MEASURE_MAX_TRANSFORM) return false;

    double segmentEnergy = 0.0;
    for (int64_t j = 0; j < m; ++j) segmentEnergy += static_cast<double>(segment[j]) * static_cast<double>(segment[j]);
    if (!(segmentEnergy > 0)) return false;

    std::vector<float> reversed(static_cast<size_t>(m));
    for (int64_t j = 0; j < m; ++j) reversed[static_cast<size_t>(j)] = segment[m - 1 - j];
    std::vector<float> full(static_cast<size_t>(windowCount + m - 1));
    uint64_t produced = 0;
    if (n60_measure_convolve(window, static_cast<uint64_t>(windowCount), reversed.data(), static_cast<uint64_t>(m),
                             full.data(), full.size(), &produced) != N60_MEASURE_OK) {
        return false;
    }
    if (static_cast<int64_t>(produced) < m - 1 + lagCount) return false;
    const float *corr = full.data() + (m - 1);

    // Running energy of the capture window for the normalisation.
    std::vector<double> prefix(static_cast<size_t>(windowCount + 1), 0.0);
    for (int64_t i = 0; i < windowCount; ++i) {
        prefix[static_cast<size_t>(i + 1)] = prefix[static_cast<size_t>(i)] +
                                             static_cast<double>(window[i]) * static_cast<double>(window[i]);
    }
    int64_t best = -1;
    double bestScore = 0.0;
    for (int64_t k = 0; k < lagCount; ++k) {
        const double e = prefix[static_cast<size_t>(k + m)] - prefix[static_cast<size_t>(k)];
        if (!(e > 0)) continue;
        const double score = static_cast<double>(corr[k]) / std::sqrt(segmentEnergy * e);
        if (score > bestScore) {
            bestScore = score;
            best = k;
        }
    }
    if (best < 0 || bestScore < N60_MEASURE_LOOPBACK_MIN_CORRELATION) return false;
    double fractional = 0.0;
    if (best > 0 && best < lagCount - 1) {
        const double a = corr[best - 1];
        const double b = corr[best];
        const double c = corr[best + 1];
        const double denominator = a - 2.0 * b + c;
        if (denominator < 0) fractional = 0.5 * (a - c) / denominator;
    }
    const double samples = static_cast<double>(lagLo + best) + fractional;
    out->samples = samples;
    out->seconds = samples / sampleRate;
    out->correlation = bestScore;
    return true;
}

}  // namespace

extern "C" {

uint64_t n60_measure_loopback_stimulus_frames(double sample_rate, double seconds) {
    if (!validRate(sample_rate) || !validSeconds(seconds)) return 0;
    return static_cast<uint64_t>(std::round(sample_rate * seconds));
}

int32_t n60_measure_loopback_stimulus(double sample_rate, uint64_t seed, float *out, uint64_t count) {
    if (count == 0) return N60_MEASURE_OK;
    if (out == nullptr || !validRate(sample_rate)) return N60_MEASURE_ERR_ARGUMENT;
    const uint64_t fade = std::max<uint64_t>(1, static_cast<uint64_t>(sample_rate * 0.005));
    uint64_t state = seed;
    for (uint64_t i = 0; i < count; ++i) {
        // SplitMix64 (Steele, Lea and Flood 2014): streams from different seeds are uncorrelated.
        state += 0x9E3779B97F4A7C15ull;
        uint64_t z = state;
        z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ull;
        z = (z ^ (z >> 27)) * 0x94D049BB133111EBull;
        z ^= z >> 31;
        const float unit = static_cast<float>(static_cast<int32_t>(static_cast<uint32_t>(z >> 32))) /
                           static_cast<float>(INT32_MAX);
        float gain = 1.0f;
        if (i < fade) gain = static_cast<float>(i) / static_cast<float>(fade);
        const uint64_t fromEnd = count - 1 - i;
        if (fromEnd < fade) gain = std::min(gain, static_cast<float>(fromEnd) / static_cast<float>(fade));
        out[i] = unit * kStimulusPeak * gain;
    }
    return N60_MEASURE_OK;
}

int32_t n60_measure_loopback_find_delay(const float *reference, uint64_t reference_count, uint64_t reference_start,
                                        uint64_t length, const float *captured, uint64_t captured_count,
                                        uint64_t lag_lo, uint64_t lag_hi, double sample_rate,
                                        n60_measure_loopback_delay *out) {
    if (!fitsInt64(reference_count) || !fitsInt64(reference_start) || !fitsInt64(length) ||
        !fitsInt64(captured_count) || !fitsInt64(lag_lo) || !fitsInt64(lag_hi)) {
        return 0;
    }
    return findDelay(reference, static_cast<int64_t>(reference_count), static_cast<int64_t>(reference_start),
                     static_cast<int64_t>(length), captured, static_cast<int64_t>(captured_count),
                     static_cast<int64_t>(lag_lo), static_cast<int64_t>(lag_hi), sample_rate, out)
               ? 1
               : 0;
}

double n60_measure_loopback_sample_peak_dbfs(const float *x, uint64_t count) {
    if (x == nullptr) return N60_MEASURE_LOOPBACK_DB_FLOOR;
    float peak = 0.0f;
    for (uint64_t i = 0; i < count; ++i) peak = std::max(peak, std::fabs(x[i]));
    return toDb(peak);
}

double n60_measure_loopback_true_peak_dbfs(const float *x, uint64_t count) {
    if (x == nullptr) return N60_MEASURE_LOOPBACK_DB_FLOOR;
    constexpr int taps = 2 * kTruePeakHalf;
    double phases[3][taps];
    for (int phase = 1; phase <= 3; ++phase) {
        const double offset = phase / 4.0;
        for (int j = 0; j < taps; ++j) {
            const double t = static_cast<double>(j - kTruePeakHalf + 1) - offset;  // distance from the point
            const double sinc = t == 0 ? 1.0 : std::sin(kPi * t) / (kPi * t);
            const double hann = 0.5 * (1.0 + std::cos(kPi * t / kTruePeakHalf));
            phases[phase - 1][j] = sinc * hann;
        }
    }
    double peak = 0.0;
    for (uint64_t i = 0; i < count; ++i) peak = std::max(peak, std::fabs(static_cast<double>(x[i])));
    if (count <= static_cast<uint64_t>(taps)) return toDb(peak);
    for (uint64_t n = kTruePeakHalf - 1; n < count - kTruePeakHalf; ++n) {
        const float *window = x + (n - kTruePeakHalf + 1);
        for (const auto &h : phases) {
            double acc = 0.0;
            for (int j = 0; j < taps; ++j) acc += h[j] * static_cast<double>(window[j]);
            peak = std::max(peak, std::fabs(acc));
        }
    }
    return toDb(peak);
}

int32_t n60_measure_loopback_null_depth_db(const float *reference, uint64_t reference_count, const float *captured,
                                           uint64_t captured_count, uint64_t delay, int32_t fit_gain, double *depth_db) {
    if (reference == nullptr || captured == nullptr || depth_db == nullptr || captured_count <= delay) return 0;
    const uint64_t n = std::min(reference_count, captured_count - delay);
    if (n == 0) return 0;
    double refEnergy = 0.0;
    for (uint64_t i = 0; i < n; ++i) refEnergy += static_cast<double>(reference[i]) * static_cast<double>(reference[i]);
    if (!(refEnergy > 0)) return 0;
    const double gain = fit_gain != 0 ? fittedGain(reference, captured, delay, n) : 1.0;
    double residual = 0.0;
    for (uint64_t i = 0; i < n; ++i) {
        const double d = static_cast<double>(reference[i]) - gain * static_cast<double>(captured[i + delay]);
        residual += d * d;
    }
    *depth_db = std::max(N60_MEASURE_LOOPBACK_DB_FLOOR, 10.0 * std::log10(std::max(residual / refEnergy, 1e-30)));
    return 1;
}

uint64_t n60_measure_loopback_step_events(const float *reference, uint64_t reference_count, const float *captured,
                                          uint64_t captured_count, uint64_t delay, double threshold_dbfs,
                                          uint64_t *events, uint64_t capacity) {
    if (reference == nullptr || captured == nullptr || captured_count <= delay || !std::isfinite(threshold_dbfs)) return 0;
    if (events == nullptr) capacity = 0;
    const uint64_t n = std::min(reference_count, captured_count - delay);
    if (n <= 1) return 0;
    const double gain = fittedGain(reference, captured, delay, n);
    const double limit = std::pow(10.0, threshold_dbfs / 20.0);
    uint64_t found = 0;
    double previous = static_cast<double>(reference[0]) - gain * static_cast<double>(captured[delay]);
    bool lastWasStep = false;
    for (uint64_t i = 1; i < n; ++i) {
        const double r = static_cast<double>(reference[i]) - gain * static_cast<double>(captured[i + delay]);
        if (std::fabs(r - previous) > limit) {
            if (!lastWasStep) {
                if (found < capacity) events[found] = i;
                ++found;
            }
            lastWasStep = true;
        } else {
            lastWasStep = false;
        }
        previous = r;
    }
    return found;
}

int32_t n60_measure_loopback_drift_ppm(const float *reference, uint64_t reference_count, const float *captured,
                                       uint64_t captured_count, double sample_rate, uint64_t window,
                                       double search_seconds, double *ppm) {
    if (reference == nullptr || captured == nullptr || ppm == nullptr || window == 0 || !fitsInt64(window) ||
        !fitsInt64(reference_count) || !fitsInt64(captured_count) || !validRate(sample_rate) ||
        !validSeconds(search_seconds)) {
        return 0;
    }
    const int64_t w = static_cast<int64_t>(window);
    const int64_t refCount = static_cast<int64_t>(reference_count);
    const int64_t capCount = static_cast<int64_t>(captured_count);
    if (refCount < 4 * w || capCount < 4 * w) return 0;
    const int64_t search = static_cast<int64_t>(sample_rate * search_seconds);
    n60_measure_loopback_delay first{};
    if (!findDelay(reference, refCount, w, w, captured, capCount, 0, search, sample_rate, &first)) return 0;
    const int64_t endStart = refCount - 2 * w;
    const int64_t expected = static_cast<int64_t>(std::llround(first.samples));
    const int64_t slack = std::max<int64_t>(64, static_cast<int64_t>(sample_rate * 0.01));
    const int64_t lower = std::max<int64_t>(0, expected - slack);
    const int64_t upper = std::min(capCount - w - endStart, expected + slack);  // endStart + d + w <= count
    n60_measure_loopback_delay last{};
    if (upper < lower || !findDelay(reference, refCount, endStart, w, captured, capCount, lower, upper, sample_rate, &last)) {
        return 0;
    }
    const double span = static_cast<double>(endStart - w);
    *ppm = (last.samples - first.samples) / span * 1.0e6;
    return 1;
}

int32_t n60_measure_loopback_analyse(const float *reference, uint64_t reference_count, const float *captured,
                                     uint64_t captured_count, double sample_rate, double search_seconds,
                                     int32_t fit_gain, n60_measure_loopback_report *report) {
    if (report == nullptr || (captured == nullptr && captured_count != 0) || !validRate(sample_rate) ||
        !validSeconds(search_seconds) || !fitsInt64(reference_count) ||
        !fitsInt64(captured_count)) {
        return N60_MEASURE_ERR_ARGUMENT;
    }
    *report = n60_measure_loopback_report{};
    report->sampleRate = sample_rate;
    report->frames = captured_count;
    report->samplePeakDbfs = n60_measure_loopback_sample_peak_dbfs(captured, captured_count);
    report->truePeakDbfs = n60_measure_loopback_true_peak_dbfs(captured, captured_count);
    report->nullDepthDb = N60_MEASURE_LOOPBACK_DB_FLOOR;
    if (reference == nullptr || reference_count == 0 || captured_count == 0) return N60_MEASURE_OK;

    const int64_t refCount = static_cast<int64_t>(reference_count);
    const int64_t capCount = static_cast<int64_t>(captured_count);
    const int64_t skip = std::min(refCount / 4, static_cast<int64_t>(sample_rate * 0.01));
    const int64_t length = std::min<int64_t>(N60_MEASURE_LOOPBACK_DEFAULT_LENGTH, refCount - skip);
    const int64_t search = std::min(static_cast<int64_t>(sample_rate * search_seconds), capCount - skip - length);
    n60_measure_loopback_delay estimate{};
    if (search < 0 || !findDelay(reference, refCount, skip, length, captured, capCount, 0, search, sample_rate, &estimate)) {
        return N60_MEASURE_OK;
    }
    report->hasLatency = 1;
    report->delaySamples = estimate.samples;
    report->correlation = estimate.correlation;
    report->latencyMs = estimate.samples / sample_rate * 1000.0;
    const uint64_t d = static_cast<uint64_t>(std::max<int64_t>(0, std::llround(estimate.samples)));
    double depth = 0.0;
    if (n60_measure_loopback_null_depth_db(reference, reference_count, captured, captured_count, d, fit_gain, &depth) == 1) {
        report->hasNullDepth = 1;
        report->nullDepthDb = depth;
    }
    uint64_t first = 0;
    report->stepCount = n60_measure_loopback_step_events(reference, reference_count, captured, captured_count, d,
                                                         N60_MEASURE_LOOPBACK_DEFAULT_STEP_DBFS, &first, 1);
    if (report->stepCount > 0) {
        report->hasFirstStep = 1;
        report->firstStepSeconds = static_cast<double>(first) / sample_rate;
    }
    double ppm = 0.0;
    if (n60_measure_loopback_drift_ppm(reference, reference_count, captured, captured_count, sample_rate,
                                       N60_MEASURE_LOOPBACK_DEFAULT_WINDOW,
                                       N60_MEASURE_LOOPBACK_DEFAULT_SEARCH_SECONDS, &ppm) == 1) {
        report->hasDrift = 1;
        report->driftPpm = ppm;
    }
    return N60_MEASURE_OK;
}

}  // extern "C"
