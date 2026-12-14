// MIMO shell maths (E21 S15 part 3m, G118). See the "Shell maths" section of n60/mimo.h.
//
// What the app's MIMO probe, capturer, verifiers, planner, plant model, evidence builder and controller computed in
// Swift, moved here unchanged in method and summation order (the Swift parity tests compare against the old code).
// Control or worker thread only, never the audio callback. Allocation: the medians, the planner grids and the row bound
// take nothrow scratch arrays and n60_mimo_row_gain_bounds makes one spectrum plan; everything else uses caller memory.
// No locks, no state, no exceptions (allocation failure is reported). Compiled with fp-contract off so the
// float accumulations round as the Swift code did.
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <limits>
#include <new>
#include "n60/measure.h"
#include "n60/mimo.h"
#include "n60/nothrow_array.hpp"

// The Xcode build has no per-file flags, so the contraction rule (CMake sets -ffp-contract=off) is also stated here.
#if defined(__clang__)
#pragma clang fp contract(off)
#endif

namespace {

constexpr double kPi = 3.14159265358979323846;
constexpr double kNaN = std::numeric_limits<double>::quiet_NaN();
constexpr uint64_t kBoundTransform = 8192;

// Swift's Int(x) for a finite non-negative x: truncation.
inline int64_t truncInt(double x) { return static_cast<int64_t>(x); }

using n60::NothrowArray;

// Sorts the first `count` values in place and returns their median (mean of the middle two for an even count).
double sortedMedianMeanOfMiddle(double *v, uint64_t count) {
    std::sort(v, v + count);
    const uint64_t mid = count / 2;
    return (count % 2 == 0) ? (v[mid - 1] + v[mid]) / 2 : v[mid];
}

double effortPower(const float *delta, uint32_t sources, uint32_t taps, double rate, uint32_t source, double centre) {
    double total = 0;
    for (int k = -2; k <= 2; ++k) {
        const double hz = centre * std::pow(2.0, static_cast<double>(k) / 12);
        const double w = 2 * kPi * hz / rate;
        if (!(hz < 0.5 * rate)) continue;
        for (uint32_t feed = 0; feed < sources; ++feed) {
            const uint64_t base = (static_cast<uint64_t>(source) * sources + feed) * taps;
            double re = 0, im = 0;
            for (uint32_t t = 0; t < taps; ++t) {
                const double tap = static_cast<double>(delta[base + t]);
                if (tap == 0) continue;
                re += tap * std::cos(w * static_cast<double>(t));
                im -= tap * std::sin(w * static_cast<double>(t));
            }
            total += re * re + im * im;
        }
    }
    return total / 5;
}

float peakAbs(const float *x, uint64_t count) {
    float peak = 0;
    for (uint64_t i = 0; i < count; ++i) peak = std::max(peak, std::fabs(x[i]));
    return peak;
}

}  // namespace

extern "C" {

int32_t n60_mimo_band_snr_db(const float *low, uint64_t count, double low_rate_hz, const double *centres_hz,
                             uint32_t centre_count, double *out_db) {
    if ((low == nullptr && count > 0) || (centres_hz == nullptr && centre_count > 0) || out_db == nullptr ||
        !(low_rate_hz > 0) || !std::isfinite(low_rate_hz))
        return N60_MIMO_ERR_ARGUMENT;
    const int64_t n = static_cast<int64_t>(count);
    const int64_t tail = std::max<int64_t>(truncInt(static_cast<double>(n) * N60_MIMO_SNR_NOISE_TAIL_FRACTION), 1);
    if (!(static_cast<double>(tail) / low_rate_hz >= N60_MIMO_SNR_MIN_TAIL_SECONDS) || centre_count == 0)
        return N60_MIMO_ERR_UNANALYSABLE;
    for (uint32_t c = 0; c < centre_count; ++c)
        if (!(centres_hz[c] < 0.45 * low_rate_hz)) return N60_MIMO_ERR_UNANALYSABLE;
    const int64_t signalEnd =
        std::min(n - tail, std::max<int64_t>(1, truncInt(N60_MIMO_SNR_SIGNAL_WINDOW_SECONDS * low_rate_hz)));
    const int64_t tailStart = n - tail;
    for (uint32_t c = 0; c < centre_count; ++c) {
        const double w0 = 2 * kPi * centres_hz[c] / low_rate_hz;
        const double bandwidth = 1.0 / 3.0;
        const double alpha = std::sin(w0) * std::sinh(std::log(2.0) / 2 * bandwidth * w0 / std::sin(w0));
        const double a0 = 1 + alpha;
        const double b0 = alpha / a0, b2 = -alpha / a0;
        const double a1 = -2 * std::cos(w0) / a0, a2 = (1 - alpha) / a0;
        double x1 = 0, x2 = 0, y1 = 0, y2 = 0, peak = 0, noise = 0;
        for (int64_t i = 0; i < n; ++i) {
            const double x = static_cast<double>(low[i]);
            const double y = b0 * x + b2 * x2 - a1 * y1 - a2 * y2;
            x2 = x1;
            x1 = x;
            y2 = y1;
            y1 = y;
            if (i < signalEnd) peak = std::max(peak, std::fabs(y));
            if (i >= tailStart) noise += y * y;
        }
        const double rms = std::sqrt(noise / static_cast<double>(tail));
        if (!(peak > 0)) {
            out_db[c] = 0;
            continue;
        }
        out_db[c] = rms > 0 ? 20 * std::log10(peak / rms) : N60_MIMO_SNR_NO_NOISE_DB;
    }
    return N60_MIMO_OK;
}

double n60_mimo_effort_slope_db_per_octave(const float *delta, uint32_t source_count, uint32_t tap_count,
                                           double low_rate_hz, uint32_t source, double limit_hz) {
    if (delta == nullptr || !std::isfinite(limit_hz) || !(limit_hz > 0) || source >= source_count ||
        !(low_rate_hz > 0))
        return 0;
    const double reference = effortPower(delta, source_count, tap_count, low_rate_hz, source, limit_hz);
    if (!(reference > 1e-14)) return 120;
    double slope = std::numeric_limits<double>::infinity();
    for (int octaves = 1; octaves <= 3; ++octaves) {
        const double below = effortPower(delta, source_count, tap_count, low_rate_hz, source,
                                         limit_hz / std::pow(2.0, static_cast<double>(octaves)));
        const double drop = 10 * std::log10(reference / std::max(below, 1e-18)) / static_cast<double>(octaves);
        slope = std::min(slope, drop);
    }
    return slope;
}

int32_t n60_mimo_third_octave_levels_db(const float *low, uint64_t count, double rate, const double *centres_hz,
                                        uint32_t centre_count, double *out_db) {
    if ((low == nullptr && count > 0) || (centres_hz == nullptr && centre_count > 0) || out_db == nullptr ||
        !(rate > 0) || !std::isfinite(rate))
        return N60_MIMO_ERR_ARGUMENT;
    if (count == 0) return N60_MIMO_ERR_UNANALYSABLE;
    const uint64_t used = std::min<uint64_t>(count, static_cast<uint64_t>(truncInt(rate)));
    for (uint32_t b = 0; b < centre_count; ++b) {
        double power = 0;
        for (int k = -2; k <= 2; ++k) {
            const double f = centres_hz[b] * std::pow(2.0, static_cast<double>(k) / 12);
            const double w = 2 * kPi * f / rate;
            const double c = 2 * std::cos(w);
            double s1 = 0, s2 = 0;
            for (uint64_t i = 0; i < used; ++i) {
                const double s0 = static_cast<double>(low[i]) + c * s1 - s2;
                s2 = s1;
                s1 = s0;
            }
            power += s1 * s1 + s2 * s2 - c * s1 * s2;
        }
        power /= 5;
        if (!(power > 0) || !std::isfinite(power)) return N60_MIMO_ERR_UNANALYSABLE;
        out_db[b] = 10 * std::log10(power);
    }
    return N60_MIMO_OK;
}

double n60_mimo_probe_sweep_level_db(double seat_level_dbfs, double ceiling_db) {
    return std::min(seat_level_dbfs - 20 * std::log10(std::sqrt(2.0)), ceiling_db);
}

float n60_mimo_probe_peak_gain(double effective_level_db) {
    return static_cast<float>(std::pow(10.0, effective_level_db / 20.0) * std::sqrt(2.0));
}

int32_t n60_mimo_probe_capture_response(const float *circular, uint64_t circular_count, const float *recording,
                                        uint64_t recording_count, uint64_t excitation_count, float gain,
                                        double sample_rate, double lead_seconds, double length_seconds, float *out,
                                        uint64_t out_capacity, n60_mimo_probe_capture *info) {
    if (circular == nullptr || recording == nullptr || out == nullptr || info == nullptr || !(gain > 0) ||
        !std::isfinite(gain) || !(sample_rate > 0) || out_capacity < circular_count)
        return N60_MIMO_ERR_ARGUMENT;
    *info = n60_mimo_probe_capture{};
    if (recording_count == 0) return N60_MIMO_ERR_UNANALYSABLE;
    for (uint64_t i = 0; i < recording_count; ++i)
        if (!std::isfinite(recording[i])) return N60_MIMO_ERR_UNANALYSABLE;
    const int64_t cc = static_cast<int64_t>(circular_count);
    const int64_t searchEnd = std::min<int64_t>(
        cc, std::max<int64_t>(1, static_cast<int64_t>(recording_count) - static_cast<int64_t>(excitation_count / 2)));
    int64_t peakIndex = 0;
    float peak = 0;
    for (int64_t i = 0; i < searchEnd; ++i) {
        if (std::fabs(circular[i]) > peak) {
            peak = std::fabs(circular[i]);
            peakIndex = i;
        }
    }
    double floorSum = 0;
    const int64_t floorStart = std::min(cc, peakIndex + truncInt(sample_rate * 0.8));
    const int64_t floorEnd = std::min(searchEnd, floorStart + truncInt(sample_rate * 0.5));
    if (floorEnd > floorStart)
        for (int64_t i = floorStart; i < floorEnd; ++i)
            floorSum += static_cast<double>(circular[i]) * static_cast<double>(circular[i]);
    const double floorRMS = floorEnd > floorStart ? std::sqrt(floorSum / static_cast<double>(floorEnd - floorStart)) : 0;
    if (!(peak > 0) || !(static_cast<double>(peak) > 4 * floorRMS)) return N60_MIMO_ERR_UNANALYSABLE;
    const int64_t lead = static_cast<int64_t>(std::round(lead_seconds * sample_rate));
    const int64_t start = std::max<int64_t>(0, peakIndex - lead);
    const int64_t end = std::min(cc, peakIndex + static_cast<int64_t>(std::round(length_seconds * sample_rate)));
    const float scale = 1 / gain;
    uint64_t written = 0;
    for (int64_t i = start; i < end; ++i) out[written++] = circular[i] * scale;
    const double capturePeak = static_cast<double>(peakAbs(recording, recording_count));
    info->start = static_cast<uint64_t>(start);
    info->count = written;
    info->peak_index = static_cast<uint64_t>(peakIndex);
    info->direct_arrival_seconds = static_cast<double>(peakIndex - start) / sample_rate;
    info->capture_peak_dbfs = capturePeak > 0 ? 20 * std::log10(capturePeak) : kNaN;
    info->estimated_snr_db = floorRMS > 0 ? 20 * std::log10(static_cast<double>(peak) / floorRMS) : kNaN;
    info->clipped = capturePeak >= 0.99 ? 1 : 0;
    return N60_MIMO_OK;
}

int32_t n60_mimo_decay_judge(const double *before, const double *after, const uint32_t *pairs_per_seat,
                             uint32_t seat_count, double *ratio_out, uint32_t *comparable_out,
                             double *median_improvement_out) {
    if (pairs_per_seat == nullptr || median_improvement_out == nullptr || (seat_count > 0 && comparable_out == nullptr))
        return N60_MIMO_ERR_ARGUMENT;
    uint64_t total = 0;
    for (uint32_t s = 0; s < seat_count; ++s) total += pairs_per_seat[s];
    if (total > 0 && (before == nullptr || after == nullptr || ratio_out == nullptr)) return N60_MIMO_ERR_ARGUMENT;
    NothrowArray<double> improvements;
    if (total > 0 && !improvements.allocate(total)) return N60_MIMO_ERR_ALLOC;
    uint64_t used = 0;
    {
        uint64_t i = 0;
        for (uint32_t s = 0; s < seat_count; ++s) {
            uint32_t comparable = 0;
            for (uint32_t p = 0; p < pairs_per_seat[s]; ++p, ++i) {
                const double b = before[i], a = after[i];
                ratio_out[i] = kNaN;
                if (std::isnan(b) || std::isnan(a) || !(b > 0)) continue;
                ++comparable;
                improvements[used++] = 1 - a / b;
                ratio_out[i] = a / b;
            }
            comparable_out[s] = comparable;
        }
        *median_improvement_out = used == 0 ? kNaN : sortedMedianMeanOfMiddle(improvements.data(), used);
    }
    return N60_MIMO_OK;
}

double n60_mimo_decay_disagreement(const double *predicted, const double *measured, uint64_t pair_count) {
    if (pair_count == 0 || predicted == nullptr || measured == nullptr) return kNaN;
    NothrowArray<double> differences;
    if (!differences.allocate(pair_count)) return kNaN;
    uint64_t used = 0;
    for (uint64_t i = 0; i < pair_count; ++i) {
        const double x = predicted[i], y = measured[i];
        if (std::isnan(x) || std::isnan(y) || !(x > 0)) continue;
        differences[used++] = std::fabs(y - x) / x;
    }
    return used == 0 ? kNaN : sortedMedianMeanOfMiddle(differences.data(), used);
}

double n60_mimo_upper_median(const double *values, uint64_t count) {
    if (values == nullptr || count == 0) return kNaN;
    NothrowArray<double> v;
    if (!v.allocate(count)) return kNaN;
    uint64_t used = 0;
    for (uint64_t i = 0; i < count; ++i)
        if (std::isfinite(values[i])) v[used++] = values[i];
    if (used == 0) return kNaN;
    std::sort(v.data(), v.data() + used);
    return v[used / 2];
}

double n60_mimo_magnitude_db(const float *response, uint64_t count, double hz, double sample_rate) {
    if (response == nullptr || count == 0) return N60_MIMO_SILENT_DB;
    const double w = 2 * kPi * hz / sample_rate;
    const double c = std::cos(w), s = std::sin(w);
    double re = 0, im = 0, pr = 1, pi = 0;
    for (uint64_t i = 0; i < count; ++i) {
        const double x = static_cast<double>(response[i]);
        re += x * pr;
        im -= x * pi;
        const double next = pr * c - pi * s;
        pi = pr * s + pi * c;
        pr = next;
    }
    return 20 * std::log10(std::max(1e-10, std::sqrt(re * re + im * im)));
}

uint32_t n60_mimo_planner_grid(double low_hz, double high_hz, double per_octave, double *out, uint32_t capacity) {
    if (!(high_hz > low_hz) || !(low_hz > 0)) {
        if (out != nullptr && capacity > 0) out[0] = low_hz;
        return 1;
    }
    const double steps = std::ceil(std::log2(high_hz / low_hz) * per_octave);
    if (!std::isfinite(steps) || steps < 0 || steps > 1.0e6) {
        if (out != nullptr && capacity > 0) out[0] = low_hz;
        return 1;
    }
    const uint32_t n = static_cast<uint32_t>(std::max<int64_t>(2, truncInt(steps) + 1));
    for (uint32_t i = 0; i < n && i < capacity && out != nullptr; ++i)
        out[i] = low_hz * std::pow(high_hz / low_hz, static_cast<double>(i) / static_cast<double>(n - 1));
    return n;
}

double n60_mimo_max_gain_db(const float *response, uint64_t count, double low_hz, double high_hz, double sample_rate) {
    const uint32_t n = n60_mimo_planner_grid(low_hz, high_hz, 12, nullptr, 0);
    double best = -std::numeric_limits<double>::infinity();
    NothrowArray<double> grid;
    if (!grid.allocate(n)) return N60_MIMO_SILENT_DB;
    n60_mimo_planner_grid(low_hz, high_hz, 12, grid.data(), n);
    for (double hz : grid) best = std::max(best, n60_mimo_magnitude_db(response, count, hz, sample_rate));
    return n == 0 ? N60_MIMO_SILENT_DB : best;
}

double n60_mimo_minus_ten_db_point(const float *capture, uint64_t count, double sample_rate) {
    {
        NothrowArray<double> reference, scan;
        if (!reference.allocate(n60_mimo_planner_grid(80, 150, 6, nullptr, 0))) return 0;
        n60_mimo_planner_grid(80, 150, 6, reference.data(), static_cast<uint32_t>(reference.size()));
        for (double &v : reference) v = n60_mimo_magnitude_db(capture, count, v, sample_rate);
        if (reference.empty()) return 0;
        std::sort(reference.begin(), reference.end());
        const double level = reference[reference.size() / 2] - 10;
        if (!scan.allocate(n60_mimo_planner_grid(10, 80, 12, nullptr, 0))) return 0;
        n60_mimo_planner_grid(10, 80, 12, scan.data(), static_cast<uint32_t>(scan.size()));
        bool havePrevious = false;
        double previousHz = 0, previousDb = 0;
        for (uint64_t k = scan.size(); k-- > 0;) {
            const double hz = scan[k];
            const double db = n60_mimo_magnitude_db(capture, count, hz, sample_rate);
            if (db < level) {
                if (!havePrevious) return hz;
                const double t = (previousDb - level) / std::max(1e-9, previousDb - db);
                return previousHz * std::pow(hz / previousHz, std::min(std::max(t, 0.0), 1.0));
            }
            havePrevious = true;
            previousHz = hz;
            previousDb = db;
        }
    }
    return 0;
}

uint64_t n60_mimo_trimmed_length(const float *response, uint64_t count, float floor_ratio) {
    if (response == nullptr || count == 0) return 0;
    const float peak = peakAbs(response, count);
    if (!(peak > 0)) return 0;
    const float floor = peak * floor_ratio;
    uint64_t end = count;
    while (end > 1 && std::fabs(response[end - 1]) < floor) --end;
    return end;
}

int32_t n60_mimo_arrival_index(const float *plant, uint64_t count, float onset_fraction, uint64_t *index_out) {
    if (plant == nullptr || index_out == nullptr || count == 0) return 0;
    const float peak = peakAbs(plant, count);
    if (!(peak > 0)) return 0;
    const float threshold = peak * onset_fraction;
    for (uint64_t i = 0; i < count; ++i) {
        if (std::fabs(plant[i]) >= threshold) {
            *index_out = i;
            return 1;
        }
    }
    return 0;
}

int32_t n60_mimo_row_gain_bounds(const float *delta, uint32_t source_count, uint32_t tap_count, float *bounds_out) {
    if (delta == nullptr || bounds_out == nullptr || tap_count < 1 || tap_count > kBoundTransform)
        return N60_MIMO_ERR_ARGUMENT;
    n60_measure_spectrum_plan *plan = nullptr;
    if (n60_measure_spectrum_plan_create(kBoundTransform, &plan) != N60_MEASURE_OK || plan == nullptr)
        return N60_MIMO_ERR_ALLOC;
    int32_t status = N60_MIMO_OK;
    NothrowArray<float> real;
    NothrowArray<double> power;
    if (!real.allocate(kBoundTransform) || !power.allocate(kBoundTransform / 2 + 1)) {
        status = N60_MIMO_ERR_ALLOC;
    } else {
        for (uint32_t s = 0; s < source_count; ++s) {
            float sumSquares = 0;
            for (uint32_t t = 0; t < source_count; ++t) {
                const uint64_t base = (static_cast<uint64_t>(s) * source_count + t) * tap_count;
                for (uint64_t i = 0; i < kBoundTransform; ++i) real[i] = i < tap_count ? delta[base + i] : 0.0f;
                n60_measure_spectrum_plan_power(plan, real.data(), power.data());
                const double maxPower = *std::max_element(power.begin(), power.end());
                const float peak = std::sqrt(static_cast<float>(maxPower));
                sumSquares += peak * peak;
            }
            bounds_out[s] = std::max(1e-4f, std::sqrt(sumSquares));
        }
    }
    n60_measure_spectrum_plan_destroy(plan);
    return status;
}

int32_t n60_mimo_log_frequency_grid(double min_hz, double max_hz, uint32_t count, double *out) {
    if (out == nullptr || count < 2) return N60_MIMO_ERR_ARGUMENT;
    const double ratio = max_hz / min_hz;
    for (uint32_t i = 0; i < count; ++i)
        out[i] = min_hz * std::pow(ratio, static_cast<double>(i) / static_cast<double>(count - 1));
    return N60_MIMO_OK;
}

int32_t n60_mimo_transfer_function(const float *ir, uint64_t count, double sample_rate, uint32_t points,
                                   double *frequencies_out, double *db_out) {
    if ((ir == nullptr && count > 0) || frequencies_out == nullptr || db_out == nullptr || points < 2 ||
        !(sample_rate > 0))
        return N60_MIMO_ERR_ARGUMENT;
    for (uint32_t index = 0; index < points; ++index) {
        const double hz = 10 * std::pow(20.0, static_cast<double>(index) / static_cast<double>(points - 1));
        const double step = 2 * kPi * hz / sample_rate;
        const double rotateRe = std::cos(step), rotateIm = -std::sin(step);
        double re = 0, im = 0, phaseRe = 1, phaseIm = 0;
        for (uint64_t i = 0; i < count; ++i) {
            const double x = static_cast<double>(ir[i]);
            re += x * phaseRe;
            im += x * phaseIm;
            const double nextRe = phaseRe * rotateRe - phaseIm * rotateIm;
            phaseIm = phaseRe * rotateIm + phaseIm * rotateRe;
            phaseRe = nextRe;
        }
        frequencies_out[index] = hz;
        db_out[index] = 20 * std::log10(std::max(std::sqrt(re * re + im * im), 1e-12));
    }
    return N60_MIMO_OK;
}

int32_t n60_mimo_interp_log_db(const double *frequencies, const double *db, uint64_t count, const double *at,
                               uint64_t at_count, double *out) {
    if (frequencies == nullptr || db == nullptr || count < 2 || (at_count > 0 && (at == nullptr || out == nullptr)))
        return N60_MIMO_ERR_ARGUMENT;
    for (uint64_t q = 0; q < at_count; ++q) {
        const double f = at[q];
        if (!std::isfinite(f) || !(f > 0)) return N60_MIMO_ERR_ARGUMENT;
        if (f <= frequencies[0]) {
            out[q] = db[0];
            continue;
        }
        if (f >= frequencies[count - 1]) {
            out[q] = db[count - 1];
            continue;
        }
        uint64_t lower = 0, upper = count - 1;
        while (upper - lower > 1) {
            const uint64_t mid = (lower + upper) / 2;
            if (frequencies[mid] <= f) lower = mid;
            else upper = mid;
        }
        const double lowHz = frequencies[lower], highHz = frequencies[upper];
        if (!(lowHz > 0) || !(highHz > lowHz)) return N60_MIMO_ERR_ARGUMENT;
        const double fraction = std::log(f / lowHz) / std::log(highHz / lowHz);
        out[q] = db[lower] + (db[upper] - db[lower]) * fraction;
    }
    return N60_MIMO_OK;
}

int32_t n60_mimo_spatial_stats_compute(const double *baseline_db, const double *treated_db, const double *weights,
                                       uint32_t source_count, uint32_t frequency_count, uint32_t seat_count,
                                       n60_mimo_spatial_stats *per_source_out, n60_mimo_spatial_stats *aggregate_out) {
    if (baseline_db == nullptr || treated_db == nullptr || weights == nullptr || per_source_out == nullptr ||
        aggregate_out == nullptr || source_count == 0 || frequency_count == 0 || seat_count == 0)
        return N60_MIMO_ERR_ARGUMENT;
    double totalWeight = 0;
    for (uint32_t s = 0; s < seat_count; ++s) {
        if (!std::isfinite(weights[s]) || !(weights[s] > 0)) return N60_MIMO_ERR_ARGUMENT;
        totalWeight += weights[s];
    }
    double aggBase = 0, aggTreated = 0, globalShift = 0, globalWorst = 0;
    uint64_t aggPoints = 0;
    for (uint32_t src = 0; src < source_count; ++src) {
        double srcBase = 0, srcTreated = 0, srcShift = 0, srcWorst = 0;
        uint64_t srcPoints = 0;
        for (uint32_t f = 0; f < frequency_count; ++f) {
            const uint64_t row = (static_cast<uint64_t>(src) * frequency_count + f) * seat_count;
            const double *b = baseline_db + row;
            const double *t = treated_db + row;
            double baseSum = 0, treatedSum = 0;
            for (uint32_t s = 0; s < seat_count; ++s) baseSum = baseSum + weights[s] * b[s];
            for (uint32_t s = 0; s < seat_count; ++s) treatedSum = treatedSum + weights[s] * t[s];
            const double baseMean = baseSum / totalWeight;
            const double treatedMean = treatedSum / totalWeight;
            const double shift = std::fabs(treatedMean - baseMean);
            srcShift = std::max(srcShift, shift);
            globalShift = std::max(globalShift, shift);
            for (uint32_t s = 0; s < seat_count; ++s) {
                const double w = weights[s] / totalWeight;
                const double baseError = b[s] - baseMean;
                const double uniformity = t[s] - treatedMean;
                const double targetError = t[s] - baseMean;
                const double increase = std::fabs(targetError) - std::fabs(baseError);
                srcBase += w * baseError * baseError;
                srcTreated += w * uniformity * uniformity;
                aggBase += w * baseError * baseError;
                aggTreated += w * uniformity * uniformity;
                srcWorst = std::max(srcWorst, increase);
                globalWorst = std::max(globalWorst, increase);
            }
            ++srcPoints;
            ++aggPoints;
        }
        n60_mimo_spatial_stats &out = per_source_out[src];
        out.baseline_rms_db = std::sqrt(srcBase / static_cast<double>(std::max<uint64_t>(srcPoints, 1)));
        out.treated_rms_db = std::sqrt(srcTreated / static_cast<double>(std::max<uint64_t>(srcPoints, 1)));
        out.max_mean_shift_db = srcShift;
        out.worst_seat_increase_db = srcWorst;
    }
    aggregate_out->baseline_rms_db = std::sqrt(aggBase / static_cast<double>(std::max<uint64_t>(aggPoints, 1)));
    aggregate_out->treated_rms_db = std::sqrt(aggTreated / static_cast<double>(std::max<uint64_t>(aggPoints, 1)));
    aggregate_out->max_mean_shift_db = globalShift;
    aggregate_out->worst_seat_increase_db = globalWorst;
    return N60_MIMO_OK;
}

uint64_t n60_mimo_source_filter_length(uint32_t tap_count, double tau_seconds, double low_rate_hz) {
    const double tau = std::round(tau_seconds * low_rate_hz);
    if (!std::isfinite(tau) || tau < 0) return 0;
    return std::max<uint64_t>(tap_count, static_cast<uint64_t>(tau) + 1) + 256;
}

int32_t n60_mimo_source_filters(const float *delta, uint32_t source_count, uint32_t tap_count, double tau_seconds,
                                double low_rate_hz, const float *feeds, const uint32_t *feed_lengths, int32_t solo,
                                int32_t with_delta, float *out, uint64_t out_capacity) {
    if (delta == nullptr || feed_lengths == nullptr || out == nullptr || source_count == 0 ||
        solo >= static_cast<int32_t>(source_count))
        return N60_MIMO_ERR_ARGUMENT;
    const double tauRounded = std::round(tau_seconds * low_rate_hz);
    if (!std::isfinite(tauRounded) || tauRounded < 0) return N60_MIMO_ERR_ARGUMENT;
    const uint64_t tauIndex = static_cast<uint64_t>(tauRounded);
    const uint64_t length = n60_mimo_source_filter_length(tap_count, tau_seconds, low_rate_hz);
    if (out_capacity < length * source_count) return N60_MIMO_ERR_ARGUMENT;
    const float *feedStart[N60_MIMO_MAX_SOURCES] = {};
    if (source_count > N60_MIMO_MAX_SOURCES) return N60_MIMO_ERR_ARGUMENT;
    uint64_t offset = 0;
    for (uint32_t s = 0; s < source_count; ++s) {
        if (feed_lengths[s] > 256 || (feeds == nullptr && feed_lengths[s] > 0)) return N60_MIMO_ERR_ARGUMENT;
        feedStart[s] = feeds == nullptr ? nullptr : feeds + offset;
        offset += feed_lengths[s];
    }
    for (uint32_t s = 0; s < source_count; ++s) {
        float *f = out + static_cast<uint64_t>(s) * length;
        for (uint64_t i = 0; i < length; ++i) f[i] = 0;
        const bool selfActive = solo < 0 || static_cast<uint32_t>(solo) == s;
        if (selfActive)
            for (uint32_t t = 0; t < feed_lengths[s]; ++t) f[tauIndex + t] += feedStart[s][t];
        if (with_delta == 0) continue;
        for (uint32_t r = 0; r < source_count; ++r) {
            if (solo >= 0 && static_cast<uint32_t>(solo) != r) continue;
            const uint64_t base = (static_cast<uint64_t>(s) * source_count + r) * tap_count;
            const float *u = feedStart[r];
            for (uint32_t t = 0; t < tap_count; ++t) {
                const float e = delta[base + t];
                if (e == 0) continue;
                for (uint32_t k = 0; k < feed_lengths[r]; ++k) f[t + k] += e * u[k];
            }
        }
    }
    return N60_MIMO_OK;
}

uint64_t n60_mimo_upsample_linear(const float *in, uint64_t count, uint32_t factor, float *out, uint64_t out_capacity) {
    if (in == nullptr || out == nullptr) return 0;
    if (factor <= 1 || count <= 1) {
        if (out_capacity < count) return 0;
        for (uint64_t i = 0; i < count; ++i) out[i] = in[i];
        return count;
    }
    const uint64_t n = (count - 1) * factor + 1;
    if (out_capacity < n) return 0;
    const float ff = static_cast<float>(factor);
    for (uint64_t i = 0; i + 1 < count; ++i)
        for (uint32_t k = 0; k < factor; ++k)
            out[i * factor + k] = in[i] + (in[i + 1] - in[i]) * static_cast<float>(k) / ff;
    out[n - 1] = in[count - 1];
    return n;
}

void n60_mimo_accumulate(float *acc, const float *x, uint64_t count) {
    if (acc == nullptr || x == nullptr) return;
    for (uint64_t i = 0; i < count; ++i) acc[i] += x[i];
}

uint32_t n60_mimo_analysis_factor(double low_rate_hz) {
    const double ratio = std::ceil(8000 / std::max(low_rate_hz, 1.0));
    return static_cast<uint32_t>(std::max<int64_t>(1, truncInt(ratio)));
}

uint64_t n60_mimo_fractional_delay_taps(double frames, float gain, float *out, uint64_t out_capacity) {
    const double delay = std::isfinite(frames) ? (frames > 0 ? frames : 0.0) : 0.0;
    if (!(delay < 9.2e18)) return 0;
    const double wholeFloor = std::floor(delay);
    const uint64_t whole = static_cast<uint64_t>(wholeFloor);
    const float fraction = static_cast<float>(delay - wholeFloor);
    const bool split = fraction > 1e-6f;
    const uint64_t count = whole + (split ? 2 : 1);
    if (out == nullptr || out_capacity < count) return count;
    for (uint64_t i = 0; i < count; ++i) out[i] = 0;
    out[whole] = gain * (1 - fraction);
    if (split) out[whole + 1] = gain * fraction;
    return count;
}

void n60_mimo_divide(const float *in, uint64_t count, float divisor, float *out) {
    if (in == nullptr || out == nullptr) return;
    for (uint64_t i = 0; i < count; ++i) out[i] = in[i] / divisor;
}

}  // extern "C"
