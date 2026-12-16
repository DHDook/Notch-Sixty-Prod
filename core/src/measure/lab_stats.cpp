// Measurement, Speaker Lab, System Setup and listening-test statistics (E21 S15 part 3k, gaps G116 and G120; measure
// ABI v21).
//
// Small offline maths that the shell held in Swift: scalar dB, power and Q conversions, column statistics over repeat
// captures, a gated single-frequency DFT of a captured impulse (quasi-anechoic window), fractional-octave power
// smoothing, System Setup band centres, band levels and the bass extension point, the log sweep and its Farina
// inverse, group delay from phase, block RMS, a peak envelope for drawing, the steady-state dynamics gain law, the
// nearest-direction HRTF blend and a PCM level accumulator.
//
// Derivations: DFT H(f) = sum h[n] w[n] exp(-i 2 pi f n / rate) (direct sum, double precision); raised-cosine (Hann)
// tapers w = 0.5 - 0.5 cos(pi x); exponential sweep x(t) = A sin(2 pi f1 T (e^(t / T) - 1)), T = D / ln(f2 / f1), with
// the inverse x(D - t) e^(-t ln(f2 / f1) / D) (Farina, AES 108th convention, 2000, preprint 5093); RBJ cookbook
// bandwidth relation Q = sqrt(2^N) / (2^N - 1); group delay -dphi / (2 pi df) by central differences; the quadratic
// soft knee of Giannoulis, Massberg and Reiss (JAES 60(6), 2012). Every function is a literal port of the Swift it
// replaces, in the same summation order, so results match the old Swift bit for bit (or to the last bit where a
// division moved). No state, deterministic, never called from an audio callback; only n60_measure_setup_bands,
// n60_measure_band_power_smooth and n60_measure_onset_blend allocate (scratch vectors), the rest do not.
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <limits>
#include <utility>
#include <vector>

#include "../dyn_law.hpp"
#include "n60/measure.h"

namespace {
constexpr double kPi = 3.14159265358979323846;

// Int(x) of Swift for a finite x: truncation toward zero. Values out of range clamp (Swift would trap).
int64_t swiftInt(double x) {
    if (!(x == x)) return 0;
    if (x >= 9.2e18) return INT64_MAX;
    if (x <= -9.2e18) return INT64_MIN;
    return static_cast<int64_t>(std::trunc(x));
}
}  // namespace

extern "C" {

// ---- Scalar conversions ----

double n60_measure_db_to_power(double db) { return std::pow(10.0, db / 10.0); }

double n60_measure_power_to_db(double power) { return 10.0 * std::log10(power); }

double n60_measure_raised_cosine(double x) { return 0.5 - 0.5 * std::cos(kPi * x); }

double n60_measure_bandwidth_to_q(double octaves) {
    if (!std::isfinite(octaves) || octaves <= 0) return NAN;
    const double power = std::pow(2.0, octaves);
    const double denominator = power - 1.0;
    if (!(denominator > 0)) return NAN;
    return std::sqrt(power) / denominator;
}

// ---- Statistics ----

double n60_measure_rms(const double *values, uint64_t count) {
    if (values == nullptr || count == 0) return NAN;
    double sum = 0;
    for (uint64_t i = 0; i < count; ++i) sum += values[i] * values[i];
    return std::sqrt(sum / static_cast<double>(count));
}

int32_t n60_measure_column_mean(const double *values, uint32_t rows, uint32_t columns, int32_t finite_only,
                                double *out) {
    if (values == nullptr || out == nullptr || rows == 0) return N60_MEASURE_ERR_ARGUMENT;
    for (uint32_t c = 0; c < columns; ++c) {
        double sum = 0;
        uint32_t used = 0;
        for (uint32_t r = 0; r < rows; ++r) {
            const double v = values[static_cast<size_t>(r) * columns + c];
            if (finite_only != 0 && !std::isfinite(v)) continue;
            sum += v;
            ++used;
        }
        out[c] = used == 0 ? NAN : sum / static_cast<double>(used);
    }
    return N60_MEASURE_OK;
}

double n60_measure_repeat_rms(const double *values, uint32_t rows, uint32_t columns) {
    if (values == nullptr || rows == 0 || columns == 0) return NAN;
    double squares = 0;
    for (uint32_t c = 0; c < columns; ++c) {
        double sum = 0;
        for (uint32_t r = 0; r < rows; ++r) sum += values[static_cast<size_t>(r) * columns + c];
        const double mean = sum / static_cast<double>(rows);
        for (uint32_t r = 0; r < rows; ++r) {
            const double residual = values[static_cast<size_t>(r) * columns + c] - mean;
            squares += residual * residual;
        }
    }
    return std::sqrt(squares / static_cast<double>(static_cast<uint64_t>(rows) * columns));
}

int32_t n60_measure_column_power_sum_db(const double *db, uint32_t rows, uint32_t columns, double floor_power,
                                        double *out) {
    if (db == nullptr || out == nullptr) return N60_MEASURE_ERR_ARGUMENT;
    for (uint32_t c = 0; c < columns; ++c) {
        double power = 0;
        for (uint32_t r = 0; r < rows; ++r) power += std::pow(10.0, db[static_cast<size_t>(r) * columns + c] / 10.0);
        out[c] = 10.0 * std::log10(std::max(power, floor_power));
    }
    return N60_MEASURE_OK;
}

void n60_measure_signal_level_reset(n60_measure_signal_level *level) {
    if (level == nullptr) return;
    level->sum_squares = 0;
    level->peak = 0;
    level->samples = 0;
    level->non_finite = 0;
}

int32_t n60_measure_signal_level_push(n60_measure_signal_level *level, const float *x, uint64_t count) {
    if (level == nullptr || (x == nullptr && count > 0)) return N60_MEASURE_ERR_ARGUMENT;
    for (uint64_t i = 0; i < count; ++i) {
        const double v = static_cast<double>(x[i]);
        if (!std::isfinite(v)) {
            level->non_finite = 1;
            return N60_MEASURE_ERR_ARGUMENT;
        }
        level->sum_squares += v * v;
        level->peak = std::max(level->peak, std::fabs(v));
        level->samples += 1;
    }
    return N60_MEASURE_OK;
}

double n60_measure_signal_level_rms(const n60_measure_signal_level *level) {
    if (level == nullptr) return NAN;
    const double n = static_cast<double>(level->samples > 0 ? level->samples : 1);
    return std::sqrt(level->sum_squares / n);
}

uint64_t n60_measure_block_rms_push(const float *x, uint64_t count, uint64_t block, double *partial_sum,
                                    uint64_t *partial_count, double *out, uint64_t capacity) {
    if (x == nullptr || partial_sum == nullptr || partial_count == nullptr || block == 0) return 0;
    uint64_t written = 0;
    for (uint64_t i = 0; i < count; ++i) {
        const double v = static_cast<double>(x[i]);
        *partial_sum += v * v;
        *partial_count += 1;
        if (*partial_count == block) {
            if (out != nullptr && written < capacity) out[written] = std::sqrt(*partial_sum / static_cast<double>(block));
            ++written;
            *partial_sum = 0;
            *partial_count = 0;
        }
    }
    return written;
}

// ---- Capture analysis ----

int32_t n60_measure_gated_dft_db(const float *impulse, uint64_t count, double sample_rate, uint64_t arrival,
                                 uint64_t pre_frames, uint64_t post_frames, uint64_t fade_frames,
                                 const double *frequencies, uint64_t frequency_count, double *out_db) {
    if (impulse == nullptr || frequencies == nullptr || out_db == nullptr) return N60_MEASURE_ERR_ARGUMENT;
    if (!(sample_rate > 0) || !std::isfinite(sample_rate) || arrival >= count || post_frames < 2 || fade_frames < 1)
        return N60_MEASURE_ERR_ARGUMENT;
    if (post_frames >= count || arrival > count - 1 - post_frames) return N60_MEASURE_ERR_ARGUMENT;
    const int64_t af = static_cast<int64_t>(arrival);
    const int64_t start = std::max<int64_t>(0, af - static_cast<int64_t>(std::min<uint64_t>(pre_frames, arrival)));
    const int64_t end = af + static_cast<int64_t>(post_frames) + 1;
    const int64_t fade = static_cast<int64_t>(std::min<uint64_t>(fade_frames, count));
    const int64_t taper = std::max(af, end - 1 - fade);
    for (uint64_t k = 0; k < frequency_count; ++k) {
        const double f = frequencies[k];
        double re = 0.0, im = 0.0;
        for (int64_t n = start; n < end; ++n) {
            double w;
            if (n < af && af > start) {
                const double x = static_cast<double>(n - start) / static_cast<double>(af - start);
                w = 0.5 - 0.5 * std::cos(kPi * x);
            } else if (n > taper && end - 1 > taper) {
                const double x = static_cast<double>(n - taper) / static_cast<double>(end - 1 - taper);
                w = 0.5 + 0.5 * std::cos(kPi * x);
            } else {
                w = 1;
            }
            const double v = static_cast<double>(impulse[n]) * w;
            const double phase = -2 * kPi * f * static_cast<double>(n) / sample_rate;
            re += v * std::cos(phase);
            im += v * std::sin(phase);
        }
        out_db[k] = 20 * std::log10(std::max(std::hypot(re, im), 1e-12));
    }
    return N60_MEASURE_OK;
}

int32_t n60_measure_windowed_rotor_power(const float *impulse, uint64_t count, double arrival_seconds,
                                         double sample_rate, double window_seconds, const double *frequencies,
                                         uint64_t frequency_count, double *out) {
    if (impulse == nullptr || frequencies == nullptr || out == nullptr) return N60_MEASURE_ERR_ARGUMENT;
    const int64_t start = std::max<int64_t>(0, swiftInt((arrival_seconds - 0.0005) * sample_rate));
    const int64_t available = static_cast<int64_t>(count) - start;
    const int64_t length = std::min(available, swiftInt(window_seconds * sample_rate));
    if (length <= 16) {
        for (uint64_t k = 0; k < frequency_count; ++k) out[k] = 0;
        return N60_MEASURE_OK;
    }
    const int64_t fadeStart = swiftInt(static_cast<double>(length) * 0.8);
    for (uint64_t k = 0; k < frequency_count; ++k) {
        const double omega = 2 * kPi * frequencies[k] / sample_rate;
        const double s0 = std::cos(omega), s1 = -std::sin(omega);
        double r0 = 1.0, r1 = 0.0, re = 0.0, im = 0.0;
        for (int64_t n = 0; n < length; ++n) {
            const double w = n < fadeStart ? 1
                                           : 0.5 * (1 + std::cos(kPi * static_cast<double>(n - fadeStart) /
                                                                 static_cast<double>(length - fadeStart)));
            const double x = static_cast<double>(impulse[start + n]) * w;
            re += x * r0;
            im += x * r1;
            const double n0 = r0 * s0 - r1 * s1, n1 = r0 * s1 + r1 * s0;
            r0 = n0;
            r1 = n1;
        }
        out[k] = re * re + im * im;
    }
    return N60_MEASURE_OK;
}

double n60_measure_extension_point(const double *power, uint64_t count, const double *low_grid, uint64_t low_count,
                                   double threshold_db) {
    if (power == nullptr || low_grid == nullptr || low_count == 0 || count < low_count) return NAN;
    const uint64_t referenceCount = count - low_count;
    double referenceSum = 0;
    for (uint64_t i = low_count; i < count; ++i) referenceSum += power[i];
    const double referenceMean = referenceSum / static_cast<double>(std::max<uint64_t>(referenceCount, 1));
    if (!(referenceMean > 0)) return low_grid[low_count - 1];
    const double halfWidth = std::pow(2.0, 1.0 / 6);
    for (uint64_t ii = low_count; ii-- > 0;) {
        const double f = low_grid[ii];
        double sum = 0.0, used = 0.0;
        for (uint64_t j = 0; j < low_count; ++j) {
            if (low_grid[j] >= f / halfWidth && low_grid[j] <= f * halfWidth) {
                sum += power[j];
                used += 1;
            }
        }
        const double smoothed = 10 * std::log10(std::max(sum / std::max(used, 1.0) / referenceMean, 1e-12));
        if (smoothed < threshold_db) return low_grid[ii];
    }
    return low_grid[0];
}

void n60_measure_octave_steps(double low_hz, double per_octave, uint64_t count, double *out) {
    if (out == nullptr) return;
    for (uint64_t i = 0; i < count; ++i) out[i] = low_hz * std::pow(2.0, static_cast<double>(i) / per_octave);
}

uint64_t n60_measure_setup_centres(double sample_rate, double low_hz, double high_hz, double per_octave, double *out,
                                   uint64_t capacity) {
    const double top = std::min(high_hz, sample_rate * 0.45);
    if (!(low_hz > 0) || !(top > low_hz) || !(per_octave > 0) || !std::isfinite(per_octave)) return 0;
    uint64_t index = 0;
    while (index < N60_MEASURE_CENTRES_MAX) {
        const double value = low_hz * std::pow(2.0, static_cast<double>(index) / per_octave);
        if (value > top * 1.0001 || !std::isfinite(value)) break;
        if (out != nullptr && index < capacity) out[index] = value;
        ++index;
    }
    return index;
}

int32_t n60_measure_setup_bands(const double *frequencies, const double *db, uint64_t count, const double *centres,
                                uint64_t centre_count, double per_octave, double *out) {
    if ((count > 0 && (frequencies == nullptr || db == nullptr)) || (centre_count > 0 && (centres == nullptr || out == nullptr)))
        return N60_MEASURE_ERR_ARGUMENT;
    std::vector<std::pair<double, double>> points;
    points.reserve(count);
    for (uint64_t i = 0; i < count; ++i)
        if (frequencies[i] > 0 && std::isfinite(frequencies[i]) && std::isfinite(db[i])) points.emplace_back(frequencies[i], db[i]);
    std::stable_sort(points.begin(), points.end(), [](const auto &a, const auto &b) { return a.first < b.first; });
    if (points.empty()) {
        for (uint64_t c = 0; c < centre_count; ++c) out[c] = NAN;
        return N60_MEASURE_OK;
    }
    const double half = std::pow(2.0, 0.5 / per_octave);
    size_t lowerIndex = 0;
    for (uint64_t c = 0; c < centre_count; ++c) {
        const double centre = centres[c];
        const double lower = centre / half, upper = centre * half;
        while (lowerIndex < points.size() && points[lowerIndex].first < lower) ++lowerIndex;
        double sum = 0.0;
        uint64_t number = 0;
        size_t cursor = lowerIndex;
        while (cursor < points.size() && points[cursor].first <= upper) {
            sum += std::pow(10.0, points[cursor].second / 10);
            ++number;
            ++cursor;
        }
        if (number > 0) {
            out[c] = 10 * std::log10(sum / static_cast<double>(number));
            continue;
        }
        size_t after = 0;
        while (after < points.size() && !(points[after].first > upper)) ++after;
        if (after == points.size() || after == 0) {
            out[c] = NAN;
            continue;
        }
        const auto &a = points[after - 1];
        const auto &b = points[after];
        const double t = std::log(centre / a.first) / std::log(b.first / a.first);
        out[c] = a.second + (b.second - a.second) * t;
    }
    return N60_MEASURE_OK;
}

int32_t n60_measure_band_power_smooth(const double *frequencies, const double *db, uint64_t count, double width_octaves,
                                      double *out) {
    if (frequencies == nullptr || db == nullptr || out == nullptr) return N60_MEASURE_ERR_ARGUMENT;
    if (count == 0) return N60_MEASURE_OK;
    std::vector<double> prefix(count + 1, 0.0);
    for (uint64_t i = 0; i < count; ++i) prefix[i + 1] = prefix[i] + std::pow(10.0, db[i] / 10);
    const double half = std::pow(2.0, width_octaves / 2);
    uint64_t lo = 0, hi = 0;
    for (uint64_t i = 0; i < count; ++i) {
        const double low = frequencies[i] / half, high = frequencies[i] * half;
        while (lo < count && frequencies[lo] < low) ++lo;
        while (hi < count && frequencies[hi] <= high) ++hi;
        const uint64_t n = hi > lo ? hi - lo : 1;
        const uint64_t top = std::max(hi, lo + 1);
        out[i] = 10 * std::log10(std::max(1e-300, (prefix[std::min<uint64_t>(top, count)] - prefix[std::min(lo, count)]) /
                                                      static_cast<double>(n)));
    }
    return N60_MEASURE_OK;
}

double n60_measure_log_crossfade_weight(double frequency_hz, double split_hz) {
    const double t = std::log2(frequency_hz / split_hz);
    if (t <= -0.5) return 0;
    if (t >= 0.5) return 1;
    return 0.5 - 0.5 * std::cos(kPi * (t + 0.5));
}

void n60_measure_log_crossfade_db(const double *pair_db, const double *sweep_db, const double *frequencies,
                                  uint64_t count, double split_hz, double *out) {
    if (pair_db == nullptr || sweep_db == nullptr || frequencies == nullptr || out == nullptr) return;
    for (uint64_t i = 0; i < count; ++i) {
        const double w = n60_measure_log_crossfade_weight(frequencies[i], split_hz);
        const double power = w * std::pow(10.0, pair_db[i] / 10) + (1 - w) * std::pow(10.0, sweep_db[i] / 10);
        out[i] = 10 * std::log10(std::max(power, 1e-30));
    }
}

double n60_measure_log_crossfade_difference(const double *pair_db, const double *sweep_db, const double *frequencies,
                                            uint64_t count, double split_hz) {
    if (pair_db == nullptr || sweep_db == nullptr || frequencies == nullptr) return NAN;
    double sum = 0;
    uint64_t used = 0;
    for (uint64_t i = 0; i < count; ++i) {
        if (!(std::fabs(std::log2(frequencies[i] / split_hz)) <= 0.5)) continue;
        sum = sum + pair_db[i] - sweep_db[i];
        ++used;
    }
    return used == 0 ? NAN : sum / static_cast<double>(used);
}

void n60_measure_high_taper_weights(const double *frequencies, uint64_t count, double limit_hz, double taper_octaves,
                                    double *out) {
    if (frequencies == nullptr || out == nullptr) return;
    const double start = limit_hz / std::pow(2.0, taper_octaves);
    for (uint64_t i = 0; i < count; ++i) {
        const double f = frequencies[i];
        if (f <= start) {
            out[i] = 1;
        } else if (f >= limit_hz) {
            out[i] = 0;
        } else {
            const double t = std::log2(f / start) / taper_octaves;
            out[i] = 0.5 * (1 + std::cos(kPi * t));
        }
    }
}

void n60_measure_group_delay_ms(const double *frequencies, const double *phase, uint64_t count, double *out) {
    if (frequencies == nullptr || phase == nullptr || out == nullptr) return;
    if (count < 2) {
        for (uint64_t k = 0; k < count; ++k) out[k] = 0;
        return;
    }
    for (uint64_t k = 0; k < count; ++k) {
        const uint64_t a = k > 0 ? k - 1 : 0, b = std::min(count - 1, k + 1);
        const double df = frequencies[b] - frequencies[a];
        out[k] = df > 0 ? -(phase[b] - phase[a]) / (2 * kPi * df) * 1000 : 0;
    }
}

// ---- Excitation ----

int32_t n60_measure_log_sweep_pair(double sample_rate, double start_hz, double end_hz, double duration_seconds,
                                   double level_dbfs, uint64_t fade_frames, uint64_t frames, float *sweep,
                                   float *inverse) {
    if (sweep == nullptr || inverse == nullptr || !(sample_rate > 0) || !std::isfinite(sample_rate) || !(start_hz > 0) ||
        !(end_hz > start_hz) || !std::isfinite(end_hz) || !(duration_seconds > 0) || !std::isfinite(duration_seconds) ||
        !std::isfinite(level_dbfs))
        return N60_MEASURE_ERR_ARGUMENT;
    const double logRatio = std::log(end_hz / start_hz);
    const double timeScale = duration_seconds / logRatio;
    const double linearAmplitude = std::pow(10.0, level_dbfs / 20.0);
    for (uint64_t index = 0; index < frames; ++index) {
        const double time = static_cast<double>(index) / sample_rate;
        const double phase = 2.0 * kPi * start_hz * timeScale * (std::exp(time / timeScale) - 1.0);
        double envelope = 1.0;
        if (fade_frames > 1 && index < fade_frames) {
            const double position = static_cast<double>(index) / static_cast<double>(fade_frames - 1);
            envelope *= 0.5 - 0.5 * std::cos(kPi * position);
        }
        if (fade_frames > 1 && index + fade_frames >= frames) {
            const double position = static_cast<double>(frames - 1 - index) / static_cast<double>(fade_frames - 1);
            envelope *= 0.5 - 0.5 * std::cos(kPi * position);
        }
        sweep[index] = static_cast<float>(linearAmplitude * envelope * std::sin(phase));
    }
    double inversePeak = 0.0;
    for (uint64_t index = 0; index < frames; ++index) {
        const double time = static_cast<double>(index) / sample_rate;
        const double weighting = std::exp(-time * logRatio / duration_seconds);
        const double value = static_cast<double>(sweep[frames - 1 - index]) * weighting;
        inverse[index] = static_cast<float>(value);
        inversePeak = std::max(inversePeak, std::fabs(value));
    }
    if (inversePeak > 0) {
        const float normalization = static_cast<float>(1.0 / inversePeak);
        for (uint64_t index = 0; index < frames; ++index) inverse[index] *= normalization;
    }
    return N60_MEASURE_OK;
}

// ---- Display shaping ----

void n60_measure_peak_envelope_db(const float *x, uint64_t count, uint64_t columns, double *out) {
    if (x == nullptr || out == nullptr || count < 2 || columns == 0) return;
    float peak = 0;
    for (uint64_t i = 0; i < count; ++i) peak = std::max(peak, std::fabs(x[i]));
    peak = std::max(peak, 1e-9f);
    for (uint64_t column = 0; column < columns; ++column) {
        // c * count / C split as c * (count / C) + c * (count % C) / C (exact for c <= C), so the product cannot wrap
        // while columns stays below 2^32.
        const auto split = [count, columns](uint64_t c) {
            return c * (count / columns) + c * (count % columns) / columns;
        };
        const uint64_t lo = split(column);
        const uint64_t hiRaw = split(column + 1);
        const uint64_t hi = std::max(lo + 1, hiRaw);
        float level = 0;
        for (uint64_t i = lo; i < std::min(hi, count); ++i) level = std::max(level, std::fabs(x[i]));
        level = level / peak;
        out[column] = std::max(20 * std::log10(static_cast<double>(std::max(level, 1e-6f))), -60.0);
    }
}

// ---- Dynamics law ----

namespace {
// E38 I10 S32: the laws live in core/src/dyn_law.hpp, shared with the engine stage.
double compressionDb(double input, double threshold, double ratio, double knee) {
    return n60::dynlaw::compression(input - threshold, 1 / std::max(ratio, 1.0) - 1, knee);
}

double expansionDb(double input, double threshold, double ratio, double knee) {
    return n60::dynlaw::expansion(input - threshold, ratio - 1, knee);
}
}  // namespace

double n60_measure_dynamics_upward_gain_db(double threshold_db, double ratio, double knee_db, double max_boost_db,
                                           double floor_db, double makeup_db, double input_db) {
    if (!std::isfinite(input_db)) return makeup_db;
    const double s = 1 - 1 / std::max(ratio, 1.0);
    return n60::dynlaw::upwardBoost(input_db, threshold_db, s, knee_db, std::max(max_boost_db, 0.0), floor_db) + makeup_db;
}

int32_t n60_measure_dynamics_input_for_boost(double threshold_db, double ratio, double knee_db, double max_boost_db,
                                             double floor_db, double boost_db, double *input_db) {
    if (input_db == nullptr || !std::isfinite(boost_db) || !std::isfinite(max_boost_db) || !std::isfinite(ratio) || !(ratio > 1)) return 0;
    const double s = 1 - 1 / ratio;
    return n60::dynlaw::upwardInputForBoost(threshold_db, s, knee_db, max_boost_db, floor_db, boost_db, input_db) ? 1 : 0;
}

double n60_measure_dynamics_gain_db(int32_t kind, double threshold_db, double ratio, double knee_db, double makeup_db,
                                    double floor_db, double input_db) {
    if (!std::isfinite(input_db)) return makeup_db;
    switch (kind) {
        case N60_MEASURE_DYNAMICS_LIMITER:
            return std::min(0.0, threshold_db - input_db);
        case N60_MEASURE_DYNAMICS_EXPANDER:
            return std::max(expansionDb(input_db, threshold_db, ratio, knee_db), floor_db);
        case N60_MEASURE_DYNAMICS_COMPRESSOR:
            return std::max(compressionDb(input_db, threshold_db, ratio, knee_db), floor_db) + makeup_db;
        default:
            return NAN;
    }
}

int32_t n60_measure_dynamics_input_for_reduction(int32_t kind, double threshold_db, double ratio, double knee_db,
                                                 double floor_db, double reduction_db, double *input_db) {
    if (input_db == nullptr || !std::isfinite(reduction_db) || !(reduction_db > 0)) return 0;
    switch (kind) {
        case N60_MEASURE_DYNAMICS_LIMITER:
            *input_db = threshold_db + reduction_db;
            return 1;
        case N60_MEASURE_DYNAMICS_EXPANDER: {
            if (!(ratio > 1)) return 0;
            if (!(reduction_db <= -floor_db)) return 0;
            const double slope = ratio - 1;
            if (knee_db <= 0) {
                *input_db = threshold_db - reduction_db / slope;
                return 1;
            }
            const double half = knee_db / 2;
            if (reduction_db >= slope * half) {
                *input_db = threshold_db - reduction_db / slope;
                return 1;
            }
            *input_db = threshold_db + half - std::sqrt(2 * knee_db * reduction_db / slope);
            return 1;
        }
        case N60_MEASURE_DYNAMICS_COMPRESSOR: {
            if (!(ratio > 1)) return 0;
            const double compression = reduction_db;
            if (compression > -floor_db) return 0;
            const double k = 1 - 1 / ratio;
            if (knee_db <= 0) {
                *input_db = threshold_db + compression / k;
                return 1;
            }
            const double half = knee_db / 2;
            if (compression >= k * half) {
                *input_db = threshold_db + compression / k;
                return 1;
            }
            *input_db = threshold_db + std::sqrt(2 * knee_db * compression / k) - half;
            return 1;
        }
        default:
            return 0;
    }
}

// ---- HRTF research blend ----

double n60_measure_angular_distance_deg(double azimuth_a, double elevation_a, double azimuth_b, double elevation_b) {
    const double azA = azimuth_a * kPi / 180, elA = elevation_a * kPi / 180;
    const double azB = azimuth_b * kPi / 180, elB = elevation_b * kPi / 180;
    const double a[3] = {std::cos(elA) * std::cos(azA), std::cos(elA) * std::sin(azA), std::sin(elA)};
    const double b[3] = {std::cos(elB) * std::cos(azB), std::cos(elB) * std::sin(azB), std::sin(elB)};
    double dot = 0.0;
    for (int i = 0; i < 3; ++i) dot = dot + a[i] * b[i];
    return std::acos(std::max(-1.0, std::min(1.0, dot))) * 180 / kPi;
}

int32_t n60_measure_onset_blend(const float *const *irs, const uint64_t *lengths, const double *distances_deg,
                                uint32_t count, float *out, uint64_t out_length) {
    if (irs == nullptr || lengths == nullptr || distances_deg == nullptr || out == nullptr || count == 0)
        return N60_MEASURE_ERR_ARGUMENT;
    for (uint32_t i = 0; i < count; ++i)
        if (irs[i] == nullptr && lengths[i] > 0) return N60_MEASURE_ERR_ARGUMENT;
    std::vector<double> weights(count);
    double total = 0;
    for (uint32_t i = 0; i < count; ++i) {
        weights[i] = 1.0 / std::max(1.0, distances_deg[i] * distances_deg[i]);
        total += weights[i];
    }
    for (uint32_t i = 0; i < count; ++i) weights[i] = weights[i] / total;
    std::vector<int64_t> centres(count);
    for (uint32_t i = 0; i < count; ++i) {
        float peak = 0;
        for (uint64_t j = 0; j < lengths[i]; ++j) peak = std::max(peak, std::fabs(irs[i][j]));
        int64_t onset = 0;
        for (uint64_t j = 0; j < lengths[i]; ++j) {
            if (std::fabs(irs[i][j]) >= peak * 0.25f) {
                onset = static_cast<int64_t>(j);
                break;
            }
        }
        centres[i] = onset;
    }
    double target = 0.0;
    for (uint32_t i = 0; i < count; ++i) target = target + static_cast<double>(centres[i]) * weights[i];
    const int64_t targetOnset = static_cast<int64_t>(std::round(target));
    for (uint64_t j = 0; j < out_length; ++j) out[j] = 0;
    for (uint32_t i = 0; i < count; ++i) {
        const int64_t shift = targetOnset - centres[i];
        const float w = static_cast<float>(weights[i]);
        for (uint64_t j = 0; j < lengths[i]; ++j) {
            const int64_t at = static_cast<int64_t>(j) + shift;
            if (at >= 0 && at < static_cast<int64_t>(out_length)) out[at] += w * irs[i][j];
        }
    }
    return N60_MEASURE_OK;
}

// ---- Master volume taper (E21 S15 part 3n, G119; measure ABI v23): literal port of MasterVolumeConfiguration ----

double n60_measure_volume_taper_exponent(void) { return 1.0 / (2.0 * std::log10(2.0)); }

double n60_measure_volume_taper_gain(double level) {
    if (!std::isfinite(level) || !(level > 0.0)) return 0.0;
    return std::pow(std::min(level, 1.0), n60_measure_volume_taper_exponent());
}

double n60_measure_volume_taper_level(double db) {
    if (!std::isfinite(db)) return db > 0.0 ? 1.0 : 0.0;
    return std::min(std::pow(10.0, std::min(db, 0.0) / (20.0 * n60_measure_volume_taper_exponent())), 1.0);
}

double n60_measure_power_law_db(double level, double exponent) {
    return 20.0 * exponent * std::log10(std::min(level, 1.0));
}

// ---- Remaining shell statistics (E21 S15 part 3o, G122; measure ABI v25) ----

double n60_measure_l1_norm(const float *x, uint64_t count) {
    if (x == nullptr) return 0.0;
    double sum = 0.0;
    for (uint64_t i = 0; i < count; ++i) sum += std::fabs(static_cast<double>(x[i]));
    return sum;
}

double n60_measure_band_offset_db(const double *frequencies, const double *a, const double *b, uint64_t count,
                                  double low_hz, double high_hz) {
    if (frequencies == nullptr || a == nullptr || b == nullptr) return 0.0;
    double sum = 0.0;
    uint64_t used = 0;
    for (uint64_t i = 0; i < count; ++i) {
        if (frequencies[i] >= low_hz && frequencies[i] <= high_hz) {
            sum += a[i] - b[i];
            ++used;
        }
    }
    return used == 0 ? 0.0 : sum / static_cast<double>(used);
}

int32_t n60_measure_relative_to_band_mean(const double *frequencies, const double *db, uint64_t count, double low_hz,
                                          double high_hz, double *out) {
    if (frequencies == nullptr || db == nullptr || out == nullptr || count == 0) return N60_MEASURE_ERR_ARGUMENT;
    double sum = 0.0;
    uint64_t used = 0;
    for (uint64_t i = 0; i < count; ++i) {
        if (frequencies[i] >= low_hz && frequencies[i] <= high_hz) {
            sum += db[i];
            ++used;
        }
    }
    if (used == 0) {
        for (uint64_t i = 0; i < count; ++i) sum += db[i];
        used = count;
    }
    const double mean = sum / static_cast<double>(used);
    for (uint64_t i = 0; i < count; ++i) out[i] = db[i] - mean;
    return N60_MEASURE_OK;
}

double n60_measure_curtain_weight(double hz, double low_hz, double high_hz, double transition_octaves) {
    if (!(hz > 0.0)) return 0.0;
    double weight = 1.0;
    if (high_hz > 0.0 && std::isfinite(high_hz)) {
        const double t = std::log2(hz / high_hz) / transition_octaves;
        weight *= n60_measure_raised_cosine(1.0 - std::min(std::max(t, 0.0), 1.0));
    }
    if (low_hz > 0.0 && std::isfinite(low_hz)) {
        const double t = std::log2(low_hz / hz) / transition_octaves;
        weight *= n60_measure_raised_cosine(1.0 - std::min(std::max(t, 0.0), 1.0));
    }
    return weight;
}

double n60_measure_tilt_offset_db(double level_db, double tilt_db_per_octave, double hz, double pivot_hz) {
    return level_db + tilt_db_per_octave * std::log2(std::max(hz, 1e-9) / pivot_hz);
}

double n60_measure_log_interp_unsorted(const double *frequencies, const double *values, uint64_t count, double hz) {
    if (frequencies == nullptr || values == nullptr || count == 0) return 0.0;
    std::vector<uint64_t> order(count);
    for (uint64_t i = 0; i < count; ++i) order[i] = i;
    std::stable_sort(order.begin(), order.end(), [&](uint64_t l, uint64_t r) { return frequencies[l] < frequencies[r]; });
    const uint64_t first = order.front(), last = order.back();
    if (hz <= frequencies[first]) return values[first];
    if (hz >= frequencies[last]) return values[last];
    for (uint64_t k = 1; k < count; ++k) {
        const uint64_t a = order[k - 1], b = order[k];
        if (!(hz <= frequencies[b])) continue;
        const double span = std::log(frequencies[b]) - std::log(frequencies[a]);
        if (!(span > 0.0)) return values[a];
        const double t = (std::log(hz) - std::log(frequencies[a])) / span;
        return values[a] + t * (values[b] - values[a]);
    }
    return values[last];
}

void n60_measure_test_tone(double frequency_hz, double sample_rate, uint64_t first_frame, uint64_t count,
                           double amplitude, int64_t impulse_frame, double impulse_amplitude, float *out) {
    if (out == nullptr) return;
    for (uint64_t i = 0; i < count; ++i) {
        const uint64_t frame = first_frame + i;
        const double phase = 2.0 * 3.14159265358979323846 * frequency_hz * static_cast<double>(frame) / sample_rate;
        const double impulse = (impulse_frame >= 0 && frame == static_cast<uint64_t>(impulse_frame)) ? impulse_amplitude : 0.0;
        out[i] = static_cast<float>(amplitude * std::sin(phase) + impulse);
    }
}

}  // extern "C"
