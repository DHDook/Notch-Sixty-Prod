// Routing and capture shaping, level matching (E21 S15 part 3g, gap G108; measure ABI v17).
//
// Moved from the shell's BRIRCapture.swift (edge fades, the headphone-inverse band smoothing and gain curve, the energy
// norm), RoomCorrectionABX.swift (trim pair and delayed trimmed taps) and BlindComparisonService.swift
// (ComparisonLevelMatch.make). Derivations: a raised-cosine (Hann) half window; power averaging over FFT bins in
// fractional-octave bands; dB power as 10 log10 and amplitude gain as 10^(dB / 20). No allocation, no state,
// deterministic (fixed summation order); never called from an audio callback.
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <limits>

#include "n60/measure.h"

namespace {
constexpr double kPi = 3.14159265358979323846;

double fade(double x) {
    const double c = x < 0 ? 0 : (x > 1 ? 1 : x);
    return 0.5 - 0.5 * std::cos(kPi * c);
}
}  // namespace

extern "C" {

void n60_measure_edge_fade(float *taps, uint64_t count, uint64_t pre_roll_frames) {
    if (taps == nullptr) return;
    const uint64_t fadeIn = std::min<uint64_t>(pre_roll_frames / 2, count / 4);
    for (uint64_t i = 0; i < fadeIn; ++i)
        taps[i] *= static_cast<float>(0.5 - 0.5 * std::cos(kPi * (static_cast<double>(i) + 0.5) / static_cast<double>(fadeIn)));
    const uint64_t fadeOut = count / 4;
    for (uint64_t i = 0; i < fadeOut; ++i) {
        const double w = 0.5 + 0.5 * std::cos(kPi * (static_cast<double>(i) + 0.5) / static_cast<double>(fadeOut));
        taps[count - fadeOut + i] *= static_cast<float>(w);
    }
}

int32_t n60_measure_band_inverse_db(const double *const *spectra, uint32_t spectrum_count, uint64_t fft_size,
                                    double sample_rate, double max_boost_db, double max_cut_db, double *out_hz,
                                    double *out_gain_db, uint64_t capacity, uint64_t *out_count) {
    if (spectra == nullptr || spectrum_count == 0 || fft_size < 4 || out_hz == nullptr || out_gain_db == nullptr ||
        out_count == nullptr || !std::isfinite(sample_rate) || !(sample_rate > 0) || !std::isfinite(max_boost_db) ||
        !(max_boost_db >= 0) || !std::isfinite(max_cut_db) || !(max_cut_db >= 0))
        return 0;
    for (uint32_t s = 0; s < spectrum_count; ++s)
        if (spectra[s] == nullptr) return 0;
    *out_count = 0;
    const uint64_t half = fft_size / 2;
    const double binHz = sample_rate / static_cast<double>(fft_size);
    const double highEdge = std::fmin(20000.0, 0.45 * sample_rate);
    const double highFull = std::fmin(14000.0, 0.4 * sample_rate);
    const double step = std::pow(2.0, 1.0 / 12.0);
    const double halfWidth = step;
    uint64_t n = 0;
    double referenceSum = 0;
    uint64_t referenceCount = 0;
    bool referenceBad = false;
    // Grid and levels (dB in out_gain_db until the reference is known).
    for (double f = 20.0; f <= highEdge; f *= step) {
        if (n >= capacity) return 0;
        const double loF = std::ceil(f / halfWidth / binHz);
        const double hiF = std::floor(f * halfWidth / binHz);
        const uint64_t lo = loF < 1 ? 1 : static_cast<uint64_t>(loF);
        const uint64_t hi = hiF > static_cast<double>(half - 1) ? half - 1 : (hiF < 0 ? 0 : static_cast<uint64_t>(hiF));
        double level = -300;
        if (lo <= hi) {
            double sum = 0;
            for (uint64_t k = lo; k <= hi; ++k) {
                double p = 0;
                for (uint32_t s = 0; s < spectrum_count; ++s) p += spectra[s][k] / static_cast<double>(spectrum_count);
                sum += p;
            }
            level = 10 * std::log10(std::fmax(sum / static_cast<double>(hi - lo + 1), 1e-30));
        }
        out_hz[n] = f;
        out_gain_db[n] = level;
        if (f >= 200 && f <= 2000) {
            referenceSum += level;
            ++referenceCount;
            if (!(level > -250)) referenceBad = true;
        }
        ++n;
    }
    if (referenceCount == 0 || referenceBad) return 0;
    const double reference = referenceSum / static_cast<double>(referenceCount);
    for (uint64_t i = 0; i < n; ++i) {
        const double f = out_hz[i];
        const double raw = std::fmin(std::fmax(reference - out_gain_db[i], -max_cut_db), max_boost_db);
        const double low = fade(std::log2(f / 20));
        const double high = fade(std::log2(highEdge / f) / std::log2(highEdge / highFull));
        out_gain_db[i] = raw * low * high;
    }
    *out_count = n;
    return 1;
}

double n60_measure_l2_norm(const float *x, uint64_t count) {
    if (x == nullptr) return 0;
    double sum = 0;
    for (uint64_t i = 0; i < count; ++i) sum += static_cast<double>(x[i]) * static_cast<double>(x[i]);
    return std::sqrt(sum);
}

int32_t n60_measure_level_match_lanes(const double *powers_a, const double *powers_b, uint64_t count,
                                      n60_measure_level_match *out) {
    if (powers_a == nullptr || powers_b == nullptr || out == nullptr || count == 0 ||
        out->struct_size < sizeof(n60_measure_level_match))
        return 0;
    double sumA = 0, sumB = 0;
    for (uint64_t i = 0; i < count; ++i) {
        if (!(powers_a[i] > 0) || !std::isfinite(powers_a[i]) || !(powers_b[i] > 0) || !std::isfinite(powers_b[i]))
            return 0;
        sumA += powers_a[i];
        sumB += powers_b[i];
    }
    const double levelA = 10 * std::log10(sumA / static_cast<double>(count));
    const double levelB = 10 * std::log10(sumB / static_cast<double>(count));
    const double target = std::fmin(levelA, levelB);
    const double trimA = target - levelA, trimB = target - levelB;
    double residual = 0;
    for (uint64_t i = 0; i < count; ++i) {
        const double d = std::fabs((10 * std::log10(powers_a[i]) + trimA) - (10 * std::log10(powers_b[i]) + trimB));
        residual = std::fmax(residual, d);
    }
    out->level_a_db = levelA;
    out->level_b_db = levelB;
    out->gain_a = std::pow(10.0, trimA / 20);
    out->gain_b = std::pow(10.0, trimB / 20);
    out->remaining_difference_db = residual;
    return 1;
}

int32_t n60_measure_trim_pair(double level_a_db, double level_b_db, double *gain_a, double *gain_b) {
    if (gain_a == nullptr || gain_b == nullptr || !std::isfinite(level_a_db) || !std::isfinite(level_b_db)) return 0;
    const double target = std::fmin(level_a_db, level_b_db);
    *gain_a = std::pow(10.0, (target - level_a_db) / 20.0);
    *gain_b = std::pow(10.0, (target - level_b_db) / 20.0);
    return 1;
}

double n60_measure_power_mean_db(const double *db, uint64_t count) {
    const double mean = n60_measure_power_mean_from_db(db, count);
    if (!(mean > 0)) return -std::numeric_limits<double>::infinity();
    return 10 * std::log10(mean);
}

double n60_measure_trimmed_difference_db(double level_a_db, double gain_a, double level_b_db, double gain_b) {
    if (!(gain_a > 0) || !(gain_b > 0) || !std::isfinite(gain_a) || !std::isfinite(gain_b))
        return std::numeric_limits<double>::quiet_NaN();
    return std::fabs((level_a_db + 20 * std::log10(gain_a)) - (level_b_db + 20 * std::log10(gain_b)));
}

uint64_t n60_measure_gain_delay_taps(const float *taps, uint64_t count, double gain, uint64_t delay, float *out,
                                     uint64_t capacity) {
    if ((taps == nullptr && count > 0) || out == nullptr || capacity < delay || capacity - delay < count ||
        !std::isfinite(gain))
        return 0;
    for (uint64_t i = 0; i < delay; ++i) out[i] = 0;
    for (uint64_t i = 0; i < count; ++i) out[delay + i] = static_cast<float>(static_cast<double>(taps[i]) * gain);
    return delay + count;
}

}  // extern "C"
