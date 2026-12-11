// Post-apply verification statistics (E21 S15 part 3h, G111; n60/speaker.h section 8). The ports of the measured
// acceptance maths of SpeakerOptimizerPostApplyVerifier and SpeakerOptimizerFIRPostApplyVerifier, in the same order of
// operations: ragged capture means, the deployed PEQ and FIR magnitudes, and the tracking, residual and regression
// statistics. Offline only: control or worker thread, never an audio callback. Portable: no Apple framework.
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <limits>
#include <vector>

#include "n60/speaker.h"

namespace {

constexpr double kPi = 3.14159265358979323846;
constexpr double kInf = std::numeric_limits<double>::infinity();

// RMS of the values; +inf when any is not finite, 0 for none (the Swift `indexedRMS` guard).
struct RMS {
    double sum = 0.0;
    uint64_t n = 0;
    bool finite = true;
    void add(double v) {
        if (!std::isfinite(v)) finite = false;
        sum += v * v;
        ++n;
    }
    double value() const {
        if (!finite) return kInf;
        return n == 0 ? 0.0 : std::sqrt(sum / static_cast<double>(n));
    }
};

double median(std::vector<double> &v) {
    if (v.empty()) return 0.0;
    std::sort(v.begin(), v.end());
    const size_t middle = v.size() / 2;
    if (v.size() % 2 == 0) return (v[middle - 1] + v[middle]) / 2.0;
    return v[middle];
}

// The RMS of `residuals` ([seat][count]) over the points `mask` selects (want = persistent or not), seats [first, last).
double indexedRMS(const std::vector<double> &residuals, uint32_t count, const uint8_t *mask, bool want, uint32_t first,
                  uint32_t last) {
    RMS rms;
    for (uint32_t s = first; s < last; ++s) {
        const double *r = residuals.data() + static_cast<size_t>(s) * count;
        for (uint32_t i = 0; i < count; ++i)
            if ((mask[i] != 0) == want) rms.add(r[i]);
    }
    return rms.value();
}

}  // namespace

extern "C" {

int32_t n60_speaker_mean_interpolated_ragged(const double *grid, const double *mags, const uint32_t *counts,
                                             uint32_t captures, const double *at, uint32_t count, double *out) {
    if (!grid || !mags || !counts || !at || !out || captures == 0) return N60_SPEAKER_ERR_ARGUMENT;
    size_t offset = 0;
    for (uint32_t c = 0; c < captures; ++c) {
        const uint32_t n = counts[c];
        if (n < 2) return N60_SPEAKER_ERR_ARGUMENT;
        const double *f = grid + offset, *m = mags + offset;
        for (uint32_t i = 0; i < n; ++i) {
            if (!std::isfinite(f[i]) || !(f[i] > 0.0) || !std::isfinite(m[i])) return N60_SPEAKER_ERR_ARGUMENT;
            if (i > 0 && !(f[i - 1] < f[i])) return N60_SPEAKER_ERR_ARGUMENT;
        }
        offset += n;
    }
    for (uint32_t k = 0; k < count; ++k) {
        const double hz = at[k];
        double sum = 0.0;
        offset = 0;
        for (uint32_t c = 0; c < captures; ++c) {
            const uint32_t n = counts[c];
            const double *f = grid + offset, *m = mags + offset;
            offset += n;
            if (!(hz >= f[0]) || !(hz <= f[n - 1])) return N60_SPEAKER_ERR_ARGUMENT;
            double v;
            if (hz == f[0]) {
                v = m[0];
            } else if (hz == f[n - 1]) {
                v = m[n - 1];
            } else {
                uint32_t low = 0, high = n - 1;
                while (high - low > 1) {
                    const uint32_t mid = (low + high) / 2;
                    if (f[mid] <= hz) low = mid; else high = mid;
                }
                const double fraction = std::log(hz / f[low]) / std::log(f[high] / f[low]);
                v = m[low] + fraction * (m[high] - m[low]);
            }
            sum += v;
        }
        out[k] = sum / static_cast<double>(captures);
    }
    return N60_SPEAKER_OK;
}

int32_t n60_speaker_peq_magnitude_db(const n60_speaker_peak_spec *bands, uint32_t band_count, double rate,
                                     const double *frequency_hz, uint32_t count, double *out) {
    if ((!bands && band_count > 0) || (!frequency_hz && count > 0) || (!out && count > 0)) return N60_SPEAKER_ERR_ARGUMENT;
    if (!std::isfinite(rate) || !(rate > 0.0)) return N60_SPEAKER_ERR_ARGUMENT;
    std::vector<double> coefficients(static_cast<size_t>(band_count) * 5);
    for (uint32_t b = 0; b < band_count; ++b) {
        const n60_speaker_peak_spec &band = bands[b];
        if (!std::isfinite(band.frequency_hz) || !std::isfinite(band.q) || !std::isfinite(band.gain_db) ||
            !(band.frequency_hz > 0.0) || !(band.frequency_hz < rate * 0.49) || !(band.q > 0.0))
            return N60_SPEAKER_ERR_ARGUMENT;
        const double w = 2.0 * kPi * band.frequency_hz / rate;
        const double a = std::pow(10.0, band.gain_db / 40.0);
        const double alpha = std::sin(w) / (2.0 * band.q);
        const double a0 = 1.0 + alpha / a;
        if (!std::isfinite(a0) || !(a0 > 0.0)) return N60_SPEAKER_ERR_ARGUMENT;
        const double c = std::cos(w);
        double *k = coefficients.data() + static_cast<size_t>(b) * 5;
        k[0] = (1.0 + alpha * a) / a0;
        k[1] = (-2.0 * c) / a0;
        k[2] = (1.0 - alpha * a) / a0;
        k[3] = (-2.0 * c) / a0;
        k[4] = (1.0 - alpha / a) / a0;
        for (int i = 0; i < 5; ++i)
            if (!std::isfinite(k[i])) return N60_SPEAKER_ERR_ARGUMENT;
        // The stable peaking prototype has its poles inside the unit circle; a fail-closed guard on malformed input.
        if (!(std::fabs(k[4]) < 1.0) || !(1.0 + k[3] + k[4] > 0.0) || !(1.0 - k[3] + k[4] > 0.0))
            return N60_SPEAKER_ERR_ARGUMENT;
    }
    for (uint32_t i = 0; i < count; ++i) {
        const double w = 2.0 * kPi * frequency_hz[i] / rate;
        const double c1 = std::cos(w), c2 = std::cos(2.0 * w), s1 = std::sin(w), s2 = std::sin(2.0 * w);
        double sum = 0.0;
        for (uint32_t b = 0; b < band_count; ++b) {
            const double *k = coefficients.data() + static_cast<size_t>(b) * 5;
            const double realN = k[0] + k[1] * c1 + k[2] * c2;
            const double imagN = -k[1] * s1 - k[2] * s2;
            const double realD = 1.0 + k[3] * c1 + k[4] * c2;
            const double imagD = -k[3] * s1 - k[4] * s2;
            const double num = realN * realN + imagN * imagN;
            const double den = realD * realD + imagD * imagD;
            const double db = (std::isfinite(num) && std::isfinite(den) && num > 0.0 && den > 0.0)
                                  ? 10.0 * std::log10(num / den)
                                  : std::numeric_limits<double>::quiet_NaN();
            sum += db;
        }
        out[i] = sum;
    }
    return N60_SPEAKER_OK;
}

int32_t n60_speaker_fir_magnitude_db(const float *taps, uint32_t tap_count, double rate, const double *frequency_hz,
                                     uint32_t count, double *out) {
    if (!taps || tap_count == 0 || (!frequency_hz && count > 0) || (!out && count > 0)) return N60_SPEAKER_ERR_ARGUMENT;
    if (!std::isfinite(rate) || !(rate > 0.0)) return N60_SPEAKER_ERR_ARGUMENT;
    for (uint32_t n = 0; n < tap_count; ++n)
        if (!std::isfinite(taps[n])) return N60_SPEAKER_ERR_ARGUMENT;
    for (uint32_t i = 0; i < count; ++i) {
        const double f = frequency_hz[i];
        if (!std::isfinite(f) || !(f > 0.0) || !(f < rate * 0.5)) return N60_SPEAKER_ERR_ARGUMENT;
    }
    for (uint32_t i = 0; i < count; ++i) {
        const double omega = 2.0 * kPi * frequency_hz[i] / rate;
        double real = 0.0, imaginary = 0.0;
        for (uint32_t n = 0; n < tap_count; ++n) {
            const double phase = omega * static_cast<double>(n);
            real += static_cast<double>(taps[n]) * std::cos(phase);
            imaginary -= static_cast<double>(taps[n]) * std::sin(phase);
        }
        out[i] = 20.0 * std::log10(std::max(std::hypot(real, imaginary), 1.0e-12));
    }
    return N60_SPEAKER_OK;
}

int32_t n60_speaker_verify_source(const double *frequency_hz, uint32_t count, const double *expected, const double *before,
                                  const double *after, uint32_t seats, const uint8_t *persistent, double octaves,
                                  n60_speaker_verify_stats *out) {
    if (!frequency_hz || !expected || !persistent || !out || count == 0 || (seats > 0 && (!before || !after)))
        return N60_SPEAKER_ERR_ARGUMENT;
    if (!std::isfinite(octaves) || octaves < 0.15 || octaves > 1.0) return N60_SPEAKER_ERR_ARGUMENT;
    bool anyPersistent = false, anyProtected = false;
    for (uint32_t i = 0; i < count; ++i) {
        if (persistent[i] != 0) anyPersistent = true; else anyProtected = true;
    }
    if (!anyPersistent) return N60_SPEAKER_ERR_ARGUMENT;

    const size_t total = static_cast<size_t>(seats) * count;
    std::vector<double> residualBefore(total), residualAfter(total), offsets(count);
    RMS tracking;
    for (uint32_t s = 0; s < seats; ++s) {
        const double *b = before + static_cast<size_t>(s) * count, *a = after + static_cast<size_t>(s) * count;
        for (uint32_t i = 0; i < count; ++i) offsets[i] = (a[i] - b[i]) - expected[i];
        // A non-finite offset already makes the tracking RMS +inf; skip the sort, which needs a strict weak order.
        bool finiteOffsets = true;
        for (uint32_t i = 0; i < count; ++i)
            if (!std::isfinite(offsets[i])) finiteOffsets = false;
        std::vector<double> sorted(offsets);
        const double level = finiteOffsets ? median(sorted) : std::numeric_limits<double>::quiet_NaN();
        for (uint32_t i = 0; i < count; ++i) tracking.add((a[i] - b[i]) - level - expected[i]);
        if (n60_speaker_local_residual(frequency_hz, b, count, octaves, residualBefore.data() + static_cast<size_t>(s) * count) !=
                N60_SPEAKER_OK ||
            n60_speaker_local_residual(frequency_hz, a, count, octaves, residualAfter.data() + static_cast<size_t>(s) * count) !=
                N60_SPEAKER_OK)
            return N60_SPEAKER_ERR_ARGUMENT;
    }
    out->tracking_rms_db = seats == 0 ? kInf : tracking.value();  // the Swift rms of no tracking error was +inf
    out->persistent_before_db = indexedRMS(residualBefore, count, persistent, true, 0, seats);
    out->persistent_after_db = indexedRMS(residualAfter, count, persistent, true, 0, seats);
    out->improvement_db = out->persistent_before_db - out->persistent_after_db;
    double worst = -kInf;
    for (uint32_t s = 0; s < seats; ++s) {
        const double d = indexedRMS(residualAfter, count, persistent, true, s, s + 1) -
                         indexedRMS(residualBefore, count, persistent, true, s, s + 1);
        worst = d >= worst ? d : worst;  // Swift.max(worst, d): a NaN difference keeps the running value
    }
    out->worst_seat_regression_db = std::isfinite(worst) ? worst : kInf;
    out->protected_before_db = anyProtected ? indexedRMS(residualBefore, count, persistent, false, 0, seats) : 0.0;
    out->protected_after_db = anyProtected ? indexedRMS(residualAfter, count, persistent, false, 0, seats) : 0.0;
    out->protected_regression_db = out->protected_after_db - out->protected_before_db;
    return N60_SPEAKER_OK;
}

}  // extern "C"
