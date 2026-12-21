// E38 I16 S37: the program-material source helpers for measuring with music: channel mix to mono and an offline
// windowed-sinc resampler. Worker thread only (allocates); deterministic, fixed summation order, no threads.
//
// Resampler: out(n) = sum_j x[j] h(j - n r), r = in_rate / out_rate, with h(t) = 2 fc sinc(2 fc t) K(t / H) where K is the
// Kaiser window (Kaiser 1974; beta = 11.2 for 110 dB) and fc = 0.475 min(in, out) / in cycles per input sample. The kernel
// half-width H is 72 samples of the lower rate, which gives a transition from 0.45 to 0.5 of the lower rate at 110 dB
// (N = (A - 7.95) / (2.285 dw), dw = 2 pi 0.05). The kernel is tabulated at 1024 steps per zero crossing and read with
// linear interpolation (error under -115 dB), so it never calls sin or the Bessel function per tap.
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <new>
#include <vector>

#include "n60/measure.h"

namespace {

constexpr double kPi = 3.14159265358979323846;
constexpr double kBeta = 11.2;
constexpr double kHalfWidthLower = 72.0;  // lower-rate samples each side
constexpr double kCutoff = 0.475;         // of the lower rate
constexpr int kStepsPerCrossing = 1024;

bool validRate(double r) { return std::isfinite(r) && r >= 8000.0 && r <= 768000.0; }

double besselI0(double x) {
    double sum = 1.0, term = 1.0;
    const double q = x * x / 4.0;
    for (int k = 1; k < 200; ++k) {
        term *= q / (static_cast<double>(k) * static_cast<double>(k));
        sum += term;
        if (term < 1e-18 * sum) break;
    }
    return sum;
}

}  // namespace

extern "C" {

int32_t n60_measure_mix_to_mono(const float *interleaved, uint64_t frames, uint32_t channels, float *out) {
    if (channels < 1 || channels > 64) return N60_MEASURE_ERR_ARGUMENT;
    if (frames == 0) return N60_MEASURE_OK;
    if (interleaved == nullptr || out == nullptr) return N60_MEASURE_ERR_ARGUMENT;
    const double scale = 1.0 / static_cast<double>(channels);
    for (uint64_t n = 0; n < frames; ++n) {
        double sum = 0.0;
        for (uint32_t c = 0; c < channels; ++c) sum += static_cast<double>(interleaved[n * channels + c]);
        out[n] = static_cast<float>(sum * scale);
    }
    return N60_MEASURE_OK;
}

uint64_t n60_measure_resample_count(uint64_t in_count, double in_rate, double out_rate) {
    if (!validRate(in_rate) || !validRate(out_rate)) return 0;
    if (in_rate == out_rate) return in_count;
    return static_cast<uint64_t>(std::floor(static_cast<double>(in_count) * out_rate / in_rate + 1e-9));
}

int32_t n60_measure_resample(const float *in, uint64_t in_count, double in_rate, double out_rate, float *out,
                             uint64_t capacity, uint64_t *out_count) {
    if (!validRate(in_rate) || !validRate(out_rate)) return N60_MEASURE_ERR_ARGUMENT;
    const uint64_t count = n60_measure_resample_count(in_count, in_rate, out_rate);
    if (out_count != nullptr) *out_count = count;
    if (count == 0) return N60_MEASURE_OK;
    if (in == nullptr || out == nullptr) return N60_MEASURE_ERR_ARGUMENT;
    if (capacity < count) return N60_MEASURE_ERR_CAPACITY;
    if (in_rate == out_rate) {
        std::memmove(out, in, static_cast<size_t>(count) * sizeof(float));
        return N60_MEASURE_OK;
    }

    const double lower = std::min(in_rate, out_rate);
    const double fc = kCutoff * lower / in_rate;                // cycles per input sample
    const double half = kHalfWidthLower * in_rate / lower;      // input samples each side
    const double crossings = half * 2.0 * fc;                   // zero crossings of the sinc inside the half-width
    const size_t tableSize = static_cast<size_t>(std::ceil(crossings * kStepsPerCrossing)) + 2;
    const double scale = static_cast<double>(tableSize - 2) / half;  // table steps per input sample of |t|
    std::vector<double> table(tableSize);
    const double i0Beta = besselI0(kBeta);
    for (size_t i = 0; i < tableSize; ++i) {
        const double t = static_cast<double>(i) / scale;
        const double u = t / half;
        const double window = u >= 1.0 ? 0.0 : besselI0(kBeta * std::sqrt(1.0 - u * u)) / i0Beta;
        const double a = 2.0 * kPi * fc * t;
        const double sinc = t == 0.0 ? 1.0 : std::sin(a) / a;
        table[i] = 2.0 * fc * sinc * window;
    }

    const double step = in_rate / out_rate;
    const int64_t reach = static_cast<int64_t>(std::ceil(half));
    const int64_t total = static_cast<int64_t>(in_count);
    for (uint64_t n = 0; n < count; ++n) {
        const double pos = static_cast<double>(n) * step;
        const int64_t centre = static_cast<int64_t>(std::floor(pos));
        const int64_t first = std::max<int64_t>(0, centre - reach + 1);
        const int64_t last = std::min<int64_t>(total - 1, centre + reach);
        double acc = 0.0;
        for (int64_t j = first; j <= last; ++j) {
            const double d = std::fabs(static_cast<double>(j) - pos) * scale;
            const size_t ip = static_cast<size_t>(d);
            if (ip + 1 >= tableSize) continue;
            const double frac = d - static_cast<double>(ip);
            acc += static_cast<double>(in[j]) * (table[ip] + (table[ip + 1] - table[ip]) * frac);
        }
        out[n] = static_cast<float>(acc);
    }
    return N60_MEASURE_OK;
}

}  // extern "C"
