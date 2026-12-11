// Listening-test and capture statistics (E21 S15 part 3d, gap G98; measure ABI v15).
//
// Small offline maths that the shell's routing files (BlindABXValidation, BRIRCapturePassQuality, RoomCorrectionABX
// and its lane match) used to compute in Swift. Derivations: the exact binomial tail by the multiplicative term
// recurrence C(n, k + 1) = C(n, k) (n - k) / (k + 1); a direct DFT H(f) = sum h[n] exp(-i 2 pi f n / rate) in double
// precision; dB power as 10 log10. No allocation, no state, deterministic; never called from an audio callback.
//
// Imported response grids (E21 S15 part 3i, gap G113; measure ABI v19): the fixed 1/N-octave grid, the clamped
// log-frequency interpolation, the box-average reduction and the 1 kHz normalisation that FrequencyResponseImporter
// held in Swift for imported frequency responses and target curves. Linear interpolation in ln(f) between the
// bracketing points; a box average of the points within half a grid step either side of each grid point.
//
// Room correction post-apply verifier (E21 S15 part 3j, gap G115; measure ABI v20): the banded response, the joint-path
// prediction and the acceptance statistics of E24 design notes 8 and 9, moved from RoomCorrectionPostApply(Multi).swift
// with the same loops in the same order. Direct DFT H(f) = sum h[n] exp(-i 2 pi f t_n / rate) by a recursively rotated
// unit phasor; group delay Re{DFT[t h] / DFT[h]} (the derivative of the phase, -d arg H / d w, without unwrapping) or a
// finite phase difference over f (1 +- 0.002).
#include <algorithm>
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

namespace {
// Clamped log-frequency interpolation; frequencies ascending, count >= 1. The span guard only fires for a one-point
// response (lo == hi) or input that does not rise, and then takes the lower point.
double clampedLogInterp(const double *f, const double *v, uint64_t count, double hz) {
    if (hz <= f[0]) return v[0];
    if (hz >= f[count - 1]) return v[count - 1];  // a NaN hz falls through and reads NaN
    uint64_t lo = 0, hi = count - 1;
    while (hi - lo > 1) {
        const uint64_t mid = lo + (hi - lo) / 2;
        if (f[mid] <= hz) lo = mid; else hi = mid;
    }
    const double span = std::log(f[hi] / f[lo]);
    if (!(span > 0) || !std::isfinite(span)) return v[lo];
    const double t = std::log(hz / f[lo]) / span;
    return v[lo] + t * (v[hi] - v[lo]);
}
}  // namespace

uint64_t n60_measure_log_grid(double low_hz, double high_hz, double per_octave, double *out, uint64_t capacity) {
    if (!(low_hz > 0) || !std::isfinite(low_hz) || !(high_hz >= low_hz) || !std::isfinite(high_hz) ||
        !(per_octave > 0) || !std::isfinite(per_octave))
        return 0;
    const double steps = std::round(std::log2(high_hz / low_hz) * per_octave);
    if (!(steps < 1000000)) return 0;
    const uint64_t n = static_cast<uint64_t>(steps) + 1;
    if (out != nullptr) {
        for (uint64_t i = 0; i < n && i < capacity; ++i)
            out[i] = low_hz * std::pow(2.0, static_cast<double>(i) / per_octave);
    }
    return n;
}

int32_t n60_measure_log_interp_clamped(const double *frequencies, const double *db, uint64_t count, const double *at,
                                       uint64_t at_count, double *out) {
    if (at_count == 0) return N60_MEASURE_OK;
    if (frequencies == nullptr || db == nullptr || at == nullptr || out == nullptr || count == 0)
        return N60_MEASURE_ERR_ARGUMENT;
    for (uint64_t i = 0; i < at_count; ++i) out[i] = clampedLogInterp(frequencies, db, count, at[i]);
    return N60_MEASURE_OK;
}

uint64_t n60_measure_reduce_to_grid(const double *frequencies, const double *db, uint64_t count, const double *grid,
                                    uint64_t grid_count, double per_octave, double *out_frequencies, double *out_db) {
    if (frequencies == nullptr || db == nullptr || grid == nullptr || out_frequencies == nullptr || out_db == nullptr ||
        count == 0 || !(per_octave > 0) || !std::isfinite(per_octave))
        return 0;
    const double half = std::pow(2.0, 0.5 / per_octave);
    const double first = frequencies[0] / half, last = frequencies[count - 1] * half;
    uint64_t written = 0, lo = 0;
    for (uint64_t k = 0; k < grid_count; ++k) {
        const double g = grid[k];
        const double low = g / half, high = g * half;
        if (g < first || g > last) continue;
        while (lo < count && frequencies[lo] < low) ++lo;
        double sum = 0;
        uint64_t n = 0;
        for (uint64_t j = lo; j < count && frequencies[j] <= high; ++j) {
            sum += db[j];
            ++n;
        }
        out_frequencies[written] = g;
        out_db[written] = n > 0 ? sum / static_cast<double>(n) : clampedLogInterp(frequencies, db, count, g);
        ++written;
    }
    return written;
}

int32_t n60_measure_normalise_at(const double *frequencies, const double *db, uint64_t count, double hz, double *out) {
    if (frequencies == nullptr || db == nullptr || out == nullptr || count == 0) return N60_MEASURE_ERR_ARGUMENT;
    const double offset = clampedLogInterp(frequencies, db, count, hz);
    for (uint64_t i = 0; i < count; ++i) out[i] = db[i] - offset;
    return N60_MEASURE_OK;
}

double n60_measure_db_to_gain(double db) { return std::pow(10.0, db / 20.0); }


// ---- Room correction post-apply verifier (ABI v20, E21 S15 part 3j, G115) ----

double n60_measure_postapply_top_hz(double high_hz, double sample_rate) {
    if (std::isnan(high_hz)) return NAN;  // G121: as the old Swift min; an empty range
    return std::fmin(high_hz, 0.4 * sample_rate);
}

static constexpr uint64_t kMaxPostApplyCentres = 65536;

uint64_t n60_measure_postapply_centres(double low_hz, double high_hz, uint32_t bands_per_octave, double sample_rate,
                                       double *out, uint64_t capacity) {
    if (!(low_hz > 0) || !std::isfinite(low_hz) || !std::isfinite(high_hz) || !(sample_rate > 0) ||
        !std::isfinite(sample_rate) || bands_per_octave == 0)
        return 0;
    const double top = n60_measure_postapply_top_hz(high_hz, sample_rate);
    const double per = static_cast<double>(bands_per_octave);
    int64_t k = static_cast<int64_t>(std::ceil(std::log2(low_hz / 1000.0) * per));
    uint64_t n = 0;
    while (n < kMaxPostApplyCentres) {
        const double f = 1000.0 * std::pow(2.0, static_cast<double>(k) / per);
        if (f > top) break;
        if (out != nullptr && n < capacity) out[n] = f;
        ++n;
        ++k;
    }
    return n;
}

namespace {

// [start, end) of the analysis window: start floor(origin) - pre (at least 0), end trunc(origin) + trunc(seconds rate).
bool postApplyWindow(const float *impulse, uint64_t count, double origin, int64_t pre, double seconds, double rate,
                     int64_t *start, int64_t *end) {
    for (uint64_t i = 0; i < count; ++i)
        if (!std::isfinite(impulse[i])) return false;
    // Bound the frame arithmetic before the integer casts (2^52: exact in double, far inside int64).
    constexpr double kLimit = 4503599627370496.0;
    const double span = seconds * rate;
    if (!std::isfinite(origin) || !std::isfinite(span) || std::fabs(origin) >= kLimit || std::fabs(span) >= kLimit)
        return false;
    // G121: bound pre so floor(origin) - pre cannot overflow int64.
    if (pre >= static_cast<int64_t>(kLimit) || pre <= -static_cast<int64_t>(kLimit)) return false;
    *start = std::max<int64_t>(0, static_cast<int64_t>(std::floor(origin)) - pre);
    *end = std::min<int64_t>(static_cast<int64_t>(count),
                             static_cast<int64_t>(origin) + static_cast<int64_t>(seconds * rate));
    return *end - *start > 16;
}

double postApplySub(double centre, double half_band, uint32_t j) {
    return centre / half_band *
           std::pow(half_band * half_band, (static_cast<double>(j) + 0.5) / static_cast<double>(N60_MEASURE_POSTAPPLY_SUBS));
}

}  // namespace

int32_t n60_measure_postapply_banded(const float *impulse, uint64_t count, double origin_frame, int64_t pre_frames,
                                     double analysis_seconds, double sample_rate, uint32_t bands_per_octave,
                                     const double *centres, uint64_t centre_count, double *magnitude_db,
                                     double *group_delay_seconds) {
    if (impulse == nullptr || (centre_count > 0 && (centres == nullptr || magnitude_db == nullptr ||
                                                    group_delay_seconds == nullptr)) ||
        !(sample_rate > 0) || !std::isfinite(sample_rate) || bands_per_octave == 0)
        return N60_MEASURE_ERR_ARGUMENT;
    int64_t start = 0, end = 0;
    if (!postApplyWindow(impulse, count, origin_frame, pre_frames, analysis_seconds, sample_rate, &start, &end))
        return N60_MEASURE_ERR_UNUSABLE_EXCITATION;
    const double halfBand = std::pow(2.0, 1.0 / static_cast<double>(2 * bands_per_octave));
    const int64_t n = end - start;
    const double t0 = static_cast<double>(start) - origin_frame;
    for (uint64_t c = 0; c < centre_count; ++c) {
        double power = 0.0;
        double gd = 0.0;
        for (uint32_t j = 0; j < N60_MEASURE_POSTAPPLY_SUBS; ++j) {
            const double f = postApplySub(centres[c], halfBand, j);
            const double w = 2 * kPi * f / sample_rate;
            const double stepRe = std::cos(w), stepIm = -std::sin(w);
            double re = 0.0, im = 0.0, nRe = 0.0, nIm = 0.0;
            double phRe = std::cos(w * t0), phIm = -std::sin(w * t0);
            for (int64_t i = 0; i < n; ++i) {
                const double v = static_cast<double>(impulse[start + i]);
                const double t = static_cast<double>(start + i) - origin_frame;
                re += v * phRe;
                im += v * phIm;
                nRe += v * t * phRe;
                nIm += v * t * phIm;
                const double r = phRe * stepRe - phIm * stepIm;
                phIm = phRe * stepIm + phIm * stepRe;
                phRe = r;
            }
            const double p = re * re + im * im;
            power += p;
            if (p > 0) gd += (nRe * re + nIm * im) / p;
        }
        magnitude_db[c] = 10 * std::log10(std::fmax(power / static_cast<double>(N60_MEASURE_POSTAPPLY_SUBS), 1e-30));
        group_delay_seconds[c] = gd / static_cast<double>(N60_MEASURE_POSTAPPLY_SUBS) / sample_rate;
    }
    return N60_MEASURE_OK;
}

int32_t n60_measure_postapply_combine(const double *room_db, const double *room_gd, const double *filter_db,
                                      const double *filter_phase, const double *centres, uint64_t n, double *out_db,
                                      double *out_gd) {
    if (n > 0 && (room_db == nullptr || room_gd == nullptr || filter_db == nullptr || filter_phase == nullptr ||
                  centres == nullptr || out_db == nullptr || out_gd == nullptr))
        return N60_MEASURE_ERR_ARGUMENT;
    const double eps = N60_MEASURE_POSTAPPLY_EPS;
    for (uint64_t i = 0; i < n; ++i) {
        const double lower = centres[i] * (1 - eps), upper = centres[i] * (1 + eps);
        double dphi = filter_phase[2 * n + i] - filter_phase[n + i];
        dphi = std::atan2(std::sin(dphi), std::cos(dphi));
        const double filterDelay = -dphi / (2 * kPi * (upper - lower));
        out_db[i] = room_db[i] + filter_db[i];
        out_gd[i] = room_gd[i] + filterDelay;
    }
    return N60_MEASURE_OK;
}

int32_t n60_measure_postapply_frequencies(const double *centres, uint64_t centre_count, uint32_t bands_per_octave,
                                          double *out) {
    if (bands_per_octave == 0 || (centre_count > 0 && (centres == nullptr || out == nullptr)))
        return N60_MEASURE_ERR_ARGUMENT;
    const double eps = N60_MEASURE_POSTAPPLY_EPS;
    const double halfBand = std::pow(2.0, 1.0 / static_cast<double>(2 * bands_per_octave));
    uint64_t k = 0;
    for (uint64_t c = 0; c < centre_count; ++c)
        for (uint32_t j = 0; j < N60_MEASURE_POSTAPPLY_SUBS; ++j) {
            const double f = postApplySub(centres[c], halfBand, j);
            out[k++] = f;
            out[k++] = f * (1 - eps);
            out[k++] = f * (1 + eps);
        }
    return N60_MEASURE_OK;
}

int32_t n60_measure_postapply_add_path(const float *impulse, uint64_t count, double arrival_frames, double origin_frame,
                                       double analysis_seconds, double sample_rate, const double *frequencies,
                                       uint64_t frequency_count, const double *stage_db, const double *stage_phase,
                                       double gain_db, int32_t polarity_inverted, double delay_seconds,
                                       double *total_re, double *total_im) {
    if (impulse == nullptr || !(sample_rate > 0) || !std::isfinite(sample_rate) ||
        (frequency_count > 0 && (frequencies == nullptr || total_re == nullptr || total_im == nullptr)))
        return N60_MEASURE_ERR_ARGUMENT;
    int64_t start = 0, end = 0;
    if (!postApplyWindow(impulse, count, arrival_frames, N60_MEASURE_POSTAPPLY_PRE_FRAMES, analysis_seconds, sample_rate, &start, &end))
        return N60_MEASURE_ERR_UNUSABLE_EXCITATION;
    const bool hasStage = stage_db != nullptr && stage_phase != nullptr;
    const double gain = std::pow(10.0, gain_db / 20) * (polarity_inverted ? -1 : 1);
    const int64_t n = end - start;
    const double t0 = static_cast<double>(start) - origin_frame;
    for (uint64_t index = 0; index < frequency_count; ++index) {
        const double w = 2 * kPi * frequencies[index] / sample_rate;
        const double stepRe = std::cos(w), stepIm = -std::sin(w);
        double re = 0.0, im = 0.0;
        double phRe = std::cos(w * t0), phIm = -std::sin(w * t0);
        for (int64_t i = 0; i < n; ++i) {
            const double v = static_cast<double>(impulse[start + i]);
            re += v * phRe;
            im += v * phIm;
            const double r = phRe * stepRe - phIm * stepIm;
            phIm = phRe * stepIm + phIm * stepRe;
            phRe = r;
        }
        double magnitude = gain;
        double phase = -w * delay_seconds * sample_rate;
        if (hasStage) {
            magnitude *= std::pow(10.0, stage_db[index] / 20);
            phase += stage_phase[index];
        }
        const double cr = std::cos(phase) * magnitude, ci = std::sin(phase) * magnitude;
        total_re[index] += re * cr - im * ci;
        total_im[index] += re * ci + im * cr;
    }
    return N60_MEASURE_OK;
}

int32_t n60_measure_postapply_reduce(const double *total_re, const double *total_im, const double *frequencies,
                                     uint64_t centre_count, double *magnitude_db, double *group_delay_seconds) {
    if (centre_count > 0 && (total_re == nullptr || total_im == nullptr || frequencies == nullptr ||
                             magnitude_db == nullptr || group_delay_seconds == nullptr))
        return N60_MEASURE_ERR_ARGUMENT;
    const uint64_t subs = N60_MEASURE_POSTAPPLY_SUBS;
    for (uint64_t c = 0; c < centre_count; ++c) {
        double power = 0.0, gd = 0.0;
        for (uint64_t j = 0; j < subs; ++j) {
            const uint64_t base = (c * subs + j) * 3;
            const double re = total_re[base], im = total_im[base];
            power += re * re + im * im;
            const uint64_t lo = base + 1, hi = base + 2;
            const double pr = total_re[lo] * total_re[hi] + total_im[lo] * total_im[hi];
            const double pi = total_re[lo] * total_im[hi] - total_im[lo] * total_re[hi];
            const double dphi = std::atan2(pi, pr);
            gd += -dphi / (2 * kPi * (frequencies[hi] - frequencies[lo]));
        }
        magnitude_db[c] = 10 * std::log10(std::fmax(power / static_cast<double>(subs), 1e-30));
        group_delay_seconds[c] = gd / static_cast<double>(subs);
    }
    return N60_MEASURE_OK;
}

double n60_measure_excess_group_delay(const double *gd, uint64_t count) {
    if (gd == nullptr || count == 0) return 0;
    for (uint64_t i = 0; i < count; ++i)
        if (!std::isfinite(gd[i])) return std::numeric_limits<double>::quiet_NaN();
    // The upper-middle order statistic (sorted[count / 2]) by rank: value v sits at sorted indices [less, less + equal).
    const uint64_t k = count / 2;
    double median = gd[0];
    for (uint64_t i = 0; i < count; ++i) {
        uint64_t less = 0, equal = 0;
        for (uint64_t j = 0; j < count; ++j) {
            if (gd[j] < gd[i]) ++less;
            else if (gd[j] == gd[i]) ++equal;
        }
        if (less <= k && k < less + equal) {
            median = gd[i];
            break;
        }
    }
    double worst = 0;
    for (uint64_t i = 0; i < count; ++i) worst = std::fmax(worst, std::fabs(gd[i] - median));
    return worst;
}

int32_t n60_measure_postapply_shape_error(const double *predicted_db, const double *measured_db, uint64_t count,
                                          double *offset_db, double *worst_db) {
    if (predicted_db == nullptr || measured_db == nullptr || offset_db == nullptr || worst_db == nullptr || count == 0)
        return N60_MEASURE_ERR_ARGUMENT;
    for (uint64_t i = 0; i < count; ++i)  // G121: a non-finite band fails the check
        if (!std::isfinite(predicted_db[i]) || !std::isfinite(measured_db[i])) return N60_MEASURE_ERR_ARGUMENT;
    double sum = 0;
    for (uint64_t i = 0; i < count; ++i) sum += measured_db[i] - predicted_db[i];
    const double offset = sum / static_cast<double>(count);
    double worst = 0;
    for (uint64_t i = 0; i < count; ++i) worst = std::fmax(worst, std::fabs(measured_db[i] - predicted_db[i] - offset));
    *offset_db = offset;
    *worst_db = worst;
    return N60_MEASURE_OK;
}

int32_t n60_measure_postapply_window_ok(const float *impulse, uint64_t count, double origin_frame, int64_t pre_frames,
                                        double analysis_seconds, double sample_rate) {
    if (impulse == nullptr || !(sample_rate > 0) || !std::isfinite(sample_rate)) return 0;
    int64_t start = 0, end = 0;
    return postApplyWindow(impulse, count, origin_frame, pre_frames, analysis_seconds, sample_rate, &start, &end) ? 1 : 0;
}

double n60_measure_rms_difference(const double *a, const double *b, uint64_t count) {
    if (a == nullptr || b == nullptr) return 0;
    double sum = 0;
    for (uint64_t i = 0; i < count; ++i) {
        const double e = a[i] - b[i];
        sum += e * e;
    }
    return std::sqrt(sum / static_cast<double>(std::max<uint64_t>(count, 1)));
}

uint64_t n60_measure_abs_argmax(const float *x, uint64_t count) {
    if (x == nullptr || count == 0) return 0;
    uint64_t best = 0;
    for (uint64_t i = 1; i < count; ++i)
        if (std::fabs(x[i]) > std::fabs(x[best])) best = i;
    return best;
}

}  // extern "C"
