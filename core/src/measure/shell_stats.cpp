// Listening-test and capture statistics (E21 S15 part 3d, gap G98; measure ABI v15).
//
// Small offline maths that the shell's routing files (BlindABXValidation, BRIRCapturePassQuality, RoomCorrectionABX
// and its lane match) used to compute in Swift. Derivations: the exact binomial tail by the multiplicative term
// recurrence C(n, k + 1) = C(n, k) (n - k) / (k + 1); a direct DFT H(f) = sum h[n] exp(-i 2 pi f n / rate) in double
// precision; dB power as 10 log10. No allocation, no state, deterministic; never called from an audio callback.
#include <cmath>
#include <cstdint>
#include <limits>

#include "n60/measure.h"

namespace {
constexpr double kPi = 3.14159265358979323846;
}

extern "C" {

double n60_measure_binomial_tail_p(uint32_t correct, uint32_t total) {
    if (total < 1 || total > 128 || correct > total) return std::numeric_limits<double>::quiet_NaN();
    double term = std::pow(0.5, static_cast<double>(total));
    double tail = 0;
    for (uint32_t k = 0; k <= total; ++k) {
        if (k >= correct) tail += term;
        if (k < total) term *= static_cast<double>(total - k) / static_cast<double>(k + 1);
    }
    return std::fmin(1.0, std::fmax(0.0, tail));
}

double n60_measure_impulse_snr_db(const float *response, uint64_t count) {
    if (response == nullptr) return 0;
    const uint64_t half = count / 2;
    if (half < 64) return 0;
    const uint64_t start = half - half / 4;
    double sum = 0;
    for (uint64_t i = start; i < half; ++i) sum += static_cast<double>(response[i]) * static_cast<double>(response[i]);
    const double noise = std::sqrt(sum / static_cast<double>(half - start));
    double peak = 0;
    for (uint64_t i = 0; i < half; ++i) peak = std::fmax(peak, static_cast<double>(std::fabs(response[i])));
    if (!(peak > 0) || !std::isfinite(peak)) return 0;
    if (!std::isfinite(noise)) return 0;  // a corrupt tail is not a perfect one
    if (!(noise > 0)) return std::numeric_limits<double>::infinity();
    return 20 * std::log10(peak / noise);
}

uint64_t n60_measure_octave_grid(double low_hz, double high_hz, double per_octave, double *out, uint64_t capacity) {
    if (!(low_hz > 0) || !std::isfinite(high_hz) || !(per_octave > 0) || !std::isfinite(per_octave)) return 0;
    const double step = std::pow(2.0, 1.0 / per_octave);
    uint64_t n = 0;
    for (double f = low_hz; f <= high_hz * 1.0000001; f *= step) {
        if (out != nullptr && n < capacity) out[n] = f;
        ++n;
        if (n > 1000000) break;  // a guard against a step of 1 after rounding
    }
    return n;
}

double n60_measure_fir_band_level_db(const float *taps, uint64_t count, double sample_rate, double low_hz, double high_hz,
                                     double per_octave) {
    const double minusInf = -std::numeric_limits<double>::infinity();
    if (taps == nullptr || count == 0 || !(sample_rate > 0)) return minusInf;
    if (!(low_hz > 0) || !std::isfinite(high_hz) || !(per_octave > 0) || !std::isfinite(per_octave)) return minusInf;
    const double step = std::pow(2.0, 1.0 / per_octave);
    double power = 0;
    uint64_t points = 0;
    for (double f = low_hz; f <= high_hz * 1.0000001 && points <= 1000000; f *= step) {
        const double w = 2.0 * kPi * f / sample_rate;
        double re = 0, im = 0;
        for (uint64_t n = 0; n < count; ++n) {
            const double a = w * static_cast<double>(n);
            re += static_cast<double>(taps[n]) * std::cos(a);
            im -= static_cast<double>(taps[n]) * std::sin(a);
        }
        power += re * re + im * im;
        ++points;
    }
    if (points == 0 || !(power > 0)) return minusInf;
    return 10.0 * std::log10(power / static_cast<double>(points));
}

double n60_measure_power_mean_from_db(const double *db, uint64_t count) {
    if (db == nullptr || count == 0) return 0;
    double power = 0;
    for (uint64_t i = 0; i < count; ++i) power += std::pow(10.0, db[i] / 10.0);
    return power / static_cast<double>(count);
}

}  // extern "C"
