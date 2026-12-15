// E21 S16: the last audio and design maths of the Swift shell, moved into the core (owner rule, 9 Dec 2026).
// Control plane only (never an audio callback); deterministic, fixed summation order, never throws across the C boundary.
// Float expressions keep the order of the Swift originals, so contraction is off to keep the results bit-identical.
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <vector>

#include "n60/measure.h"

#if defined(__clang__)
#pragma clang fp contract(off)
#endif

namespace {

double medianOf(std::vector<double> &values) {
    if (values.empty()) return 0.0;
    std::sort(values.begin(), values.end());
    const size_t middle = values.size() / 2;
    if (values.size() % 2 == 0) return (values[middle - 1] + values[middle]) * 0.5;
    return values[middle];
}

}  // namespace

extern "C" {

void n60_measure_sum_channel_list(const float *interleaved, uint32_t stride, const uint32_t *channels, uint32_t channel_count,
                                  uint64_t frames, float *out) {
    if (out == nullptr) return;
    for (uint64_t n = 0; n < frames; ++n) {
        float sum = 0.0f;
        if (interleaved != nullptr && channels != nullptr) {
            for (uint32_t k = 0; k < channel_count; ++k) {
                if (channels[k] >= stride) continue;
                sum += interleaved[n * stride + channels[k]];
            }
        }
        out[n] = sum;
    }
}

static void regionalMaskingImpl(const double *centre_hz, const double *level_db, uint64_t count, double *out) {
    if (centre_hz == nullptr || level_db == nullptr) return;
    std::vector<double> centres;
    std::vector<double> levels;
    centres.reserve(count);
    levels.reserve(count);
    for (uint64_t i = 0; i < count; ++i) {
        if (std::isfinite(level_db[i]) && std::isfinite(centre_hz[i]) && centre_hz[i] > 0.0) {
            centres.push_back(centre_hz[i]);
            levels.push_back(level_db[i]);
        }
    }
    if (levels.empty()) return;
    std::vector<double> all = levels;
    const double overall = medianOf(all);
    const double lows[3] = {30.0, 800.0, 4000.0};
    const double highs[3] = {250.0, 4000.0, 16000.0};
    for (int r = 0; r < 3; ++r) {
        std::vector<double> values;
        for (size_t i = 0; i < levels.size(); ++i) {
            if (centres[i] >= lows[r] && centres[i] <= highs[r]) values.push_back(levels[i]);
        }
        if (values.empty()) continue;
        const double prominence = medianOf(values) - overall;
        out[r] = std::min(1.0, std::max(0.0, (prominence + 6.0) / 12.0));
    }
}

void n60_measure_regional_masking(const double *centre_hz, const double *level_db, uint64_t count, double *out) {
    if (out == nullptr) return;
    out[0] = out[1] = out[2] = 0.5;
    regionalMaskingImpl(centre_hz, level_db, count, out);  // the core builds without exceptions
}

float n60_measure_lagrange4(const float *x, uint64_t count, int64_t base, int64_t j, float mu) {
    const int64_t k = j - base;
    if (x == nullptr || k < 1 || k + 2 >= static_cast<int64_t>(count)) return 0.0f;
    const float y0 = x[k - 1], y1 = x[k], y2 = x[k + 1], y3 = x[k + 2];
    const float c0 = -mu * (mu - 1) * (mu - 2) / 6;
    const float c1 = (mu + 1) * (mu - 1) * (mu - 2) / 2;
    const float c2 = -(mu + 1) * mu * (mu - 2) / 2;
    const float c3 = (mu + 1) * mu * (mu - 1) / 6;
    return c0 * y0 + c1 * y1 + c2 * y2 + c3 * y3;
}

int32_t n60_measure_reference_averaging(double reference_rate, double output_rate) {
    if (!(std::isfinite(reference_rate) && std::isfinite(output_rate) && reference_rate > 0.0 && output_rate > 0.0)) return 1;
    const double ratio = std::ceil(reference_rate / output_rate);
    return static_cast<int32_t>(std::min(16.0, std::max(1.0, ratio)));
}

int64_t n60_measure_reference_half_width(int32_t averaging) {
    return static_cast<int64_t>(((averaging - 1) + 1) / 2) + 2;
}

int32_t n60_measure_reference_value(const float *x, uint64_t count, int64_t base, double position, int32_t averaging, float *out) {
    if (x == nullptr || out == nullptr || !std::isfinite(position)) return 0;
    const int32_t k = averaging < 1 ? 1 : averaging;
    const int64_t half = n60_measure_reference_half_width(k);
    const int64_t centre = static_cast<int64_t>(std::floor(position));
    if (!(centre - half >= base && centre + half <= base + static_cast<int64_t>(count) - 1)) return 0;
    if (k <= 1) {
        *out = n60_measure_lagrange4(x, count, base, centre, static_cast<float>(position - static_cast<double>(centre)));
        return 1;
    }
    float sum = 0.0f;
    const double offset = static_cast<double>(k - 1) / 2.0;
    for (int32_t m = 0; m < k; ++m) {
        const double p = position + static_cast<double>(m) - offset;
        const int64_t j = static_cast<int64_t>(std::floor(p));
        sum += n60_measure_lagrange4(x, count, base, j, static_cast<float>(p - static_cast<double>(j)));
    }
    *out = sum / static_cast<float>(k);
    return 1;
}

double n60_measure_clock_ppm(double reference_scalar, double device_scalar) {
    return (reference_scalar / device_scalar - 1.0) * 1e6;
}

double n60_measure_smooth_step(double previous, double value, double factor) {
    return previous + factor * (value - previous);
}

double n60_measure_floored_db(double linear, double threshold, double floor_db) {
    if (!std::isfinite(linear) || !(linear > threshold) || !(linear > 0.0)) return floor_db;
    const double db = 20.0 * std::log10(linear);
    return db > floor_db ? db : floor_db;
}

}  // extern "C"
