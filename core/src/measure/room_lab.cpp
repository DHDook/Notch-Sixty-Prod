// Room-treatment, room-geometry, subwoofer-alignment and measurement-lab maths (E21 S15 part 3f, gap G106; measure
// ABI v16).
//
// What the shell's RoomTreatmentAdvisor.swift, RoomGeometryPlacement.swift, CoherentSubwooferAlignment.swift (and its
// single- and multi-sub post-apply verifiers), SpeakerMeasurementLabProtectedExcitation.swift and
// SpeakerMeasurementLabCoherentTiming.swift used to compute. Swift now gathers the measured arrays, calls these and
// keeps the decisions and wording. The loops keep the Swift evaluation order. Sources are in n60/measure.h:
// Schroeder integration and a T20 fit (ISO 3382-2), the RBJ band-pass, rectangular-room modes (Kuttruff), two-source
// summation and circular statistics (Fisher).
//
// Threading and memory: control plane only (main or worker thread, never the audio callback). band_decay_t20 and
// interseat_rms_db allocate std::vector scratch (under -fno-exceptions an out-of-memory ends the process, as the other
// offline measurement maths); everything else is allocation-free. No locks, no state, deterministic.
#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <vector>

#include "n60/measure.h"

namespace {

constexpr double kPi = 3.14159265358979323846;

double wrap(double x) { return std::atan2(std::sin(x), std::cos(x)); }

double coherenceEnergy(double relativeDB, double phase) {
    const double r = std::pow(10.0, relativeDB / 20);
    const double combined = 1 + r * r + 2 * r * std::cos(phase);
    const double ideal = (1 + r) * (1 + r);
    return std::max(1.0e-12, combined / std::max(ideal, 1.0e-12));
}

double crossoverWeight(double f, double crossover, double halfBand) {
    const double distance = std::fabs(std::log2(f / crossover));
    return std::max(0.05, 1 - distance / std::max(0.125, halfBand));
}

double energyDB(double energy, double weight) {
    if (!(weight > 0)) return -HUGE_VAL;
    return 10 * std::log10(std::max(1.0e-12, energy / weight));
}

void bandEdges(double crossover, double octaves, double *low, double *high) {
    const double half = octaves / 2;
    *low = crossover / std::pow(2.0, half);
    *high = crossover * std::pow(2.0, half);
}

double shape(const n60_measure_room_mode *mode, const double *p, const double *d) {
    return std::cos(static_cast<double>(mode->nx) * kPi * p[0] / d[0]) *
           std::cos(static_cast<double>(mode->ny) * kPi * p[1] / d[1]) *
           std::cos(static_cast<double>(mode->nz) * kPi * p[2] / d[2]);
}

}  // namespace

extern "C" {

int32_t n60_measure_band_decay_t20(const float *impulse, uint64_t count, double sample_rate, uint64_t direct_index,
                                   double centre_hz, double q, double min_r2, double *rt60_seconds, double *r2) {
    if (impulse == nullptr || rt60_seconds == nullptr || r2 == nullptr) return N60_MEASURE_ERR_ARGUMENT;
    if (!std::isfinite(sample_rate) || !(sample_rate > 0) || !std::isfinite(centre_hz) || !(centre_hz > 0) ||
        direct_index >= count) {
        return N60_MEASURE_ERR_ARGUMENT;
    }
    if (static_cast<double>(count - direct_index) < std::trunc(sample_rate * 0.06)) return N60_MEASURE_ERR_ARGUMENT;
    if (!(centre_hz < sample_rate * 0.5) || !(q > 0)) return N60_MEASURE_ERR_ARGUMENT;

    // RBJ band-pass (constant 0 dB peak gain), double precision, direct form I.
    const double omega = 2 * kPi * centre_hz / sample_rate;
    const double alpha = std::sin(omega) / (2 * q);
    const double a0 = 1 + alpha;
    const double b0 = alpha / a0, b1 = 0.0, b2 = -alpha / a0;
    const double a1 = -2 * std::cos(omega) / a0, a2 = (1 - alpha) / a0;
    std::vector<double> energy(count);
    double x1 = 0, x2 = 0, y1 = 0, y2 = 0;
    for (uint64_t i = 0; i < count; ++i) {
        const double x0 = static_cast<double>(impulse[i]);
        const double y0 = b0 * x0 + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2;
        energy[i] = y0;
        x2 = x1;
        x1 = x0;
        y2 = y1;
        y1 = y0;
    }
    // Schroeder backward integration from the end to the direct sound.
    double running = 0;
    for (uint64_t i = count; i-- > direct_index;) {
        running += energy[i] * energy[i];
        energy[i] = running;
    }
    const double reference = energy[direct_index];
    if (!std::isfinite(reference) || !(reference > 1.0e-18)) return N60_MEASURE_ERR_SIZE;

    std::vector<double> times;
    std::vector<double> levels;
    for (uint64_t i = direct_index; i < count; ++i) {
        const double db = 10 * std::log10(std::max(energy[i] / reference, 1.0e-15));
        if (db <= -5 && db >= -25) {
            times.push_back(static_cast<double>(i - direct_index) / sample_rate);
            levels.push_back(db);
        }
    }
    if (times.size() < 24 || times.back() - times.front() < 0.025) return N60_MEASURE_ERR_SIZE;

    // Least-squares line through the decay points.
    const double n = static_cast<double>(times.size());
    double sumX = 0, sumY = 0;
    for (size_t i = 0; i < times.size(); ++i) sumX += times[i];
    for (size_t i = 0; i < levels.size(); ++i) sumY += levels[i];
    const double meanX = sumX / n, meanY = sumY / n;
    double numerator = 0, denominator = 0, totalY = 0;
    for (size_t i = 0; i < times.size(); ++i) {
        const double dx = times[i] - meanX, dy = levels[i] - meanY;
        numerator += dx * dy;
        denominator += dx * dx;
        totalY += dy * dy;
    }
    if (!(denominator > 1.0e-18) || !(totalY > 1.0e-18)) return N60_MEASURE_ERR_SIZE;
    const double slope = numerator / denominator;
    const double intercept = meanY - slope * meanX;
    double residual = 0;
    for (size_t i = 0; i < times.size(); ++i) {
        const double e = levels[i] - (intercept + slope * times[i]);
        residual += e * e;
    }
    const double fit = std::max(0.0, std::min(1.0, 1 - residual / totalY));
    if (!std::isfinite(slope) || !(slope < -1) || !(fit >= min_r2)) return N60_MEASURE_ERR_SIZE;
    const double rt60 = -60 / slope;
    if (!std::isfinite(rt60) || rt60 < 0.05 || rt60 > 5) return N60_MEASURE_ERR_SIZE;
    *rt60_seconds = rt60;
    *r2 = fit;
    return N60_MEASURE_OK;
}

int32_t n60_measure_early_reflection(const float *impulse, uint64_t count, double sample_rate, uint64_t direct_index,
                                     double *delay_ms, double *level_db) {
    if (impulse == nullptr || delay_ms == nullptr || level_db == nullptr || direct_index >= count ||
        !std::isfinite(sample_rate) || !(sample_rate > 0)) {
        return N60_MEASURE_ERR_ARGUMENT;
    }
    const auto samplesFor = [&](double seconds, uint64_t least) {
        const double v = std::round(sample_rate * seconds);
        return std::max<uint64_t>(least, static_cast<uint64_t>(v));
    };
    const uint64_t radius = samplesFor(0.001, 1);
    const uint64_t directStart = direct_index > radius ? direct_index - radius : 0;
    const uint64_t directEnd = std::min(count, direct_index + radius + 1);
    double directPeak = 0;
    for (uint64_t i = directStart; i < directEnd; ++i) directPeak = std::max(directPeak, std::fabs(static_cast<double>(impulse[i])));
    if (!(directPeak > 1.0e-12)) return N60_MEASURE_ERR_SIZE;
    const uint64_t start = std::min(count, direct_index + samplesFor(0.002, 1));
    const uint64_t end = std::min(count, direct_index + samplesFor(0.020, 2));
    if (start >= end) return N60_MEASURE_ERR_SIZE;
    double peak = 0;
    uint64_t at = start;
    for (uint64_t i = start; i < end; ++i) {
        const double m = std::fabs(static_cast<double>(impulse[i]));
        if (m > peak) {
            peak = m;
            at = i;
        }
    }
    if (!(peak > 1.0e-12)) return N60_MEASURE_ERR_SIZE;
    *level_db = 20 * std::log10(peak / directPeak);
    *delay_ms = static_cast<double>(at - direct_index) / sample_rate * 1000;
    return N60_MEASURE_OK;
}

int32_t n60_measure_log_interp_db(const double *frequencies, const double *db, uint64_t count, double hz, double *out) {
    if (frequencies == nullptr || db == nullptr || out == nullptr || count < 2) return N60_MEASURE_ERR_ARGUMENT;
    if (!(hz >= frequencies[0]) || !(hz <= frequencies[count - 1])) return N60_MEASURE_ERR_ARGUMENT;
    if (hz == frequencies[0]) {
        *out = db[0];
        return N60_MEASURE_OK;
    }
    for (uint64_t upper = 1; upper < count; ++upper) {
        if (!(hz <= frequencies[upper])) continue;
        const uint64_t lower = upper - 1;
        const double span = std::log(frequencies[upper] / frequencies[lower]);
        if (!std::isfinite(span) || !(span > 0)) return N60_MEASURE_ERR_ARGUMENT;
        const double fraction = std::log(hz / frequencies[lower]) / span;
        *out = db[lower] + (db[upper] - db[lower]) * fraction;
        return N60_MEASURE_OK;
    }
    *out = db[count - 1];
    return N60_MEASURE_OK;
}

double n60_measure_median(double *values, uint64_t count) {
    if (values == nullptr || count == 0) return 0;
    std::sort(values, values + count);
    const uint64_t middle = count / 2;
    if (count % 2 == 0) return (values[middle - 1] + values[middle]) * 0.5;
    return values[middle];
}

int32_t n60_measure_local_contrast_db(const double *frequencies, const double *values, uint64_t count, double hz,
                                      double centre_db, uint32_t min_neighbours, double *scratch, double *out) {
    if (frequencies == nullptr || values == nullptr || scratch == nullptr || out == nullptr) return N60_MEASURE_ERR_ARGUMENT;
    const double lower = hz / std::sqrt(2.0);
    const double upper = hz * std::sqrt(2.0);
    uint64_t used = 0;
    for (uint64_t i = 0; i < count; ++i) {
        if (frequencies[i] >= lower && frequencies[i] <= upper && std::isfinite(values[i])) scratch[used++] = values[i];
    }
    if (used < min_neighbours || used == 0) return N60_MEASURE_ERR_SIZE;
    *out = centre_db - n60_measure_median(scratch, used);
    return N60_MEASURE_OK;
}

uint32_t n60_measure_room_modes(double width, double length, double height, double speed_of_sound, double max_hz,
                                uint32_t max_order, n60_measure_room_mode *out, uint32_t capacity) {
    if (!(width > 0) || !(length > 0) || !(height > 0) || !(speed_of_sound > 0) || !std::isfinite(width) ||
        !std::isfinite(length) || !std::isfinite(height) || !std::isfinite(speed_of_sound) || !std::isfinite(max_hz) ||
        max_order > 64) {
        return 0;
    }
    uint32_t found = 0;
    for (uint32_t nx = 0; nx <= max_order; ++nx) {
        for (uint32_t ny = 0; ny <= max_order; ++ny) {
            for (uint32_t nz = 0; nz <= max_order; ++nz) {
                const int nonzero = (nx != 0) + (ny != 0) + (nz != 0);
                if (nonzero == 0) continue;
                const double f = speed_of_sound / 2 *
                                 std::sqrt(std::pow(static_cast<double>(nx) / width, 2) +
                                           std::pow(static_cast<double>(ny) / length, 2) +
                                           std::pow(static_cast<double>(nz) / height, 2));
                if (!(f <= max_hz)) continue;
                if (out != nullptr && found < capacity) {
                    out[found] = {static_cast<int32_t>(nx), static_cast<int32_t>(ny), static_cast<int32_t>(nz), nonzero, f};
                }
                ++found;
            }
        }
    }
    return found;
}

double n60_measure_room_mode_shape(const n60_measure_room_mode *mode, const double *point3, const double *dims3) {
    if (mode == nullptr || point3 == nullptr || dims3 == nullptr) return 0;
    return shape(mode, point3, dims3);
}

double n60_measure_room_modal_coupling(const n60_measure_room_mode *mode, const double *listener3, const double *left3,
                                       const double *right3, const double *dims3) {
    if (mode == nullptr || listener3 == nullptr || left3 == nullptr || right3 == nullptr || dims3 == nullptr) return 0;
    const double listener = shape(mode, listener3, dims3);
    const double left = shape(mode, left3, dims3);
    const double right = shape(mode, right3, dims3);
    const double source = (std::fabs(left) + std::fabs(right)) / 2;
    return std::fabs(listener) * source;
}

double n60_measure_frequency_proximity(double predicted_hz, double measured_hz, double tolerance_fraction) {
    if (!(predicted_hz > 0) || !(measured_hz > 0) || !(tolerance_fraction > 0)) return 0;
    const double difference = std::fabs(std::log(predicted_hz / measured_hz));
    const double limit = std::log(1 + tolerance_fraction);
    return std::max(0.0, 1 - difference / limit);
}

double n60_measure_interseat_rms_db(const double *magnitudes, uint32_t captures, uint32_t stride,
                                    const uint32_t *seat_of_capture, uint32_t seats, const uint32_t *point_indices,
                                    uint32_t points) {
    if (magnitudes == nullptr || seat_of_capture == nullptr || point_indices == nullptr || seats == 0 || points == 0) {
        return NAN;
    }
    std::vector<uint32_t> perSeat(seats, 0);
    for (uint32_t c = 0; c < captures; ++c) {
        if (seat_of_capture[c] >= seats) return NAN;
        ++perSeat[seat_of_capture[c]];
    }
    for (uint32_t s = 0; s < seats; ++s) {
        if (perSeat[s] == 0) return NAN;
    }
    for (uint32_t p = 0; p < points; ++p) {
        if (point_indices[p] >= stride) return NAN;
    }
    std::vector<double> sums(seats);
    double spreadSum = 0;
    for (uint32_t p = 0; p < points; ++p) {
        std::fill(sums.begin(), sums.end(), 0.0);
        for (uint32_t c = 0; c < captures; ++c) {
            sums[seat_of_capture[c]] += magnitudes[static_cast<size_t>(c) * stride + point_indices[p]];
        }
        double centre = 0;
        for (uint32_t s = 0; s < seats; ++s) {
            sums[s] /= static_cast<double>(perSeat[s]);
            centre += sums[s];
        }
        centre /= static_cast<double>(seats);
        double variance = 0;
        for (uint32_t s = 0; s < seats; ++s) variance += std::pow(sums[s] - centre, 2);
        spreadSum += variance / static_cast<double>(seats);
    }
    return std::sqrt(spreadSum / static_cast<double>(points));
}

double n60_measure_angle_interp_mean_abs_db(const double *lower_db, const double *upper_db, const uint32_t *indices,
                                            uint32_t count, double lower_angle, double upper_angle, double angle) {
    if (lower_db == nullptr || upper_db == nullptr || indices == nullptr || count == 0) return NAN;
    const double gap = upper_angle - lower_angle;
    const double ratio = gap > 0 ? (angle - lower_angle) / gap : 0;
    double sum = 0;
    for (uint32_t k = 0; k < count; ++k) {
        const uint32_t i = indices[k];
        sum += std::fabs(lower_db[i] + ratio * (upper_db[i] - lower_db[i]));
    }
    return sum / static_cast<double>(count);
}

double n60_measure_sub_coherence_energy(double relative_db, double phase_radians) {
    return coherenceEnergy(relative_db, phase_radians);
}

double n60_measure_sub_crossover_weight(double hz, double crossover_hz, double half_band_octaves) {
    return crossoverWeight(hz, crossover_hz, half_band_octaves);
}

double n60_measure_energy_ratio_db(double energy, double weight) { return energyDB(energy, weight); }

uint32_t n60_measure_sub_band_indices(const double *frequencies, uint32_t count, double crossover_hz, double octaves,
                                      uint32_t *out) {
    if (frequencies == nullptr) return 0;
    double low = 0, high = 0;
    bandEdges(crossover_hz, octaves, &low, &high);
    uint32_t used = 0;
    for (uint32_t i = 0; i < count; ++i) {
        if (frequencies[i] >= low && frequencies[i] <= high) {
            if (out != nullptr) out[used] = i;
            ++used;
        }
    }
    return used;
}

double n60_measure_sub_coherence_score_db(const double *frequencies, const double *relative_db, const double *phase,
                                          uint64_t count, double crossover_hz, double delay_seconds, int32_t toggle_polarity,
                                          double half_band_octaves) {
    if (frequencies == nullptr || relative_db == nullptr || phase == nullptr) return -HUGE_VAL;
    double energy = 0, weight = 0;
    for (uint64_t i = 0; i < count; ++i) {
        const double f = frequencies[i];
        const double p = phase[i] - 2 * kPi * f * delay_seconds + (toggle_polarity != 0 ? kPi : 0);
        const double w = crossoverWeight(f, crossover_hz, half_band_octaves);
        energy += w * coherenceEnergy(relative_db[i], p);
        weight += w;
    }
    return energyDB(energy, weight);
}

int32_t n60_measure_sub_pair_verify(const double *frequencies, const double *before_db, const double *before_phase,
                                    const double *after_db, const double *after_phase, uint32_t count,
                                    double crossover_hz, double octaves, double delay_ms, int32_t toggle_polarity,
                                    n60_measure_sub_pair_verification *out) {
    if (frequencies == nullptr || before_db == nullptr || before_phase == nullptr || after_db == nullptr ||
        after_phase == nullptr || out == nullptr || out->struct_size < sizeof(n60_measure_sub_pair_verification)) {
        return N60_MEASURE_ERR_ARGUMENT;
    }
    double low = 0, high = 0;
    bandEdges(crossover_hz, octaves, &low, &high);
    const double halfBand = octaves / 2;
    uint32_t used = 0;
    double phaseSquares = 0, magnitudeSquares = 0;
    bool finitePhase = true, finiteMagnitude = true;
    double before = 0, after = 0, weight = 0;
    for (uint32_t i = 0; i < count; ++i) {
        const double f = frequencies[i];
        if (!(f >= low && f <= high)) continue;
        ++used;
        const double expected = -2 * kPi * f * delay_ms / 1000 + (toggle_polarity != 0 ? kPi : 0);
        const double observed = wrap(after_phase[i] - before_phase[i]);
        const double phaseError = wrap(observed - wrap(expected));
        const double magnitudeError = after_db[i] - before_db[i];
        finitePhase = finitePhase && std::isfinite(phaseError);
        finiteMagnitude = finiteMagnitude && std::isfinite(magnitudeError);
        phaseSquares += phaseError * phaseError;
        magnitudeSquares += magnitudeError * magnitudeError;
        const double w = crossoverWeight(f, crossover_hz, halfBand);
        before += w * coherenceEnergy(before_db[i], before_phase[i]);
        after += w * coherenceEnergy(after_db[i], after_phase[i]);
        weight += w;
    }
    out->point_count = used;
    out->phase_tracking_rms_radians = used > 0 && finitePhase ? std::sqrt(phaseSquares / used) : HUGE_VAL;
    out->magnitude_tracking_rms_db = used > 0 && finiteMagnitude ? std::sqrt(magnitudeSquares / used) : HUGE_VAL;
    out->before_energy = before;
    out->after_energy = after;
    out->weight = weight;
    out->before_db = energyDB(before, weight);
    out->after_db = energyDB(after, weight);
    return N60_MEASURE_OK;
}

double n60_measure_phase_wrap(double radians) { return wrap(radians); }

void n60_measure_phase_difference(const double *a, const double *b, uint64_t count, double *out) {
    if (a == nullptr || b == nullptr || out == nullptr) return;
    for (uint64_t i = 0; i < count; ++i) out[i] = wrap(a[i] - b[i]);
}

double n60_measure_circular_mean(const double *radians, uint64_t count) {
    if (radians == nullptr || count == 0) return NAN;
    double re = 0, im = 0;
    for (uint64_t i = 0; i < count; ++i) re += std::cos(radians[i]);
    for (uint64_t i = 0; i < count; ++i) im += std::sin(radians[i]);
    const double n = static_cast<double>(count);
    return std::atan2(im / n, re / n);
}

double n60_measure_circular_consistency(const double *radians, uint64_t count) {
    if (radians == nullptr || count == 0) return 0;
    for (uint64_t i = 0; i < count; ++i) {
        if (!std::isfinite(radians[i])) return 0;
    }
    double re = 0, im = 0;
    for (uint64_t i = 0; i < count; ++i) re += std::cos(radians[i]);
    for (uint64_t i = 0; i < count; ++i) im += std::sin(radians[i]);
    const double n = static_cast<double>(count);
    return std::hypot(re / n, im / n);
}

double n60_measure_mean_circular_consistency(const double *radians, uint32_t rows, uint32_t columns) {
    if (radians == nullptr || rows == 0 || columns == 0) return NAN;
    const size_t total = static_cast<size_t>(rows) * columns;
    for (size_t i = 0; i < total; ++i) {
        if (!std::isfinite(radians[i])) return NAN;
    }
    double sum = 0;
    for (uint32_t c = 0; c < columns; ++c) {
        double re = 0, im = 0;
        for (uint32_t r = 0; r < rows; ++r) re += std::cos(radians[static_cast<size_t>(r) * columns + c]);
        for (uint32_t r = 0; r < rows; ++r) im += std::sin(radians[static_cast<size_t>(r) * columns + c]);
        sum += std::hypot(re / rows, im / rows);
    }
    return sum / static_cast<double>(columns);
}

double n60_measure_rms_deviation_from_mean(const double *values, uint32_t rows, uint32_t columns) {
    if (values == nullptr || rows == 0 || columns == 0) return HUGE_VAL;
    const size_t total = static_cast<size_t>(rows) * columns;
    for (size_t i = 0; i < total; ++i) {
        if (!std::isfinite(values[i])) return HUGE_VAL;
    }
    double squared = 0;
    for (uint32_t c = 0; c < columns; ++c) {
        double sum = 0;
        for (uint32_t r = 0; r < rows; ++r) sum += values[static_cast<size_t>(r) * columns + c];
        const double mean = sum / rows;
        for (uint32_t r = 0; r < rows; ++r) {
            const double d = values[static_cast<size_t>(r) * columns + c] - mean;
            squared += d * d;
        }
    }
    return std::sqrt(squared / static_cast<double>(total));
}

double n60_measure_mean(const double *values, uint64_t count) {
    if (values == nullptr || count == 0) return NAN;
    double sum = 0;
    for (uint64_t i = 0; i < count; ++i) sum += values[i];
    return sum / static_cast<double>(count);
}

void n60_measure_reference_corrected_accumulate(const double *frequencies, const double *acoustic_phase,
                                                const double *reference_phase, const double *acoustic_db,
                                                const double *reference_db, uint64_t count, double acoustic_arrival_s,
                                                double reference_arrival_s, double divisor, double *magnitude_sum,
                                                double *real, double *imag) {
    if (frequencies == nullptr || acoustic_phase == nullptr || reference_phase == nullptr || real == nullptr ||
        imag == nullptr) {
        return;
    }
    const bool magnitudes = magnitude_sum != nullptr && acoustic_db != nullptr && reference_db != nullptr;
    for (uint64_t i = 0; i < count; ++i) {
        const double f = frequencies[i];
        if (magnitudes) magnitude_sum[i] += (acoustic_db[i] - reference_db[i]) / divisor;
        const double acoustic = acoustic_phase[i] - 2 * kPi * f * acoustic_arrival_s;
        const double reference = reference_phase[i] - 2 * kPi * f * reference_arrival_s;
        const double corrected = acoustic - reference;
        real[i] += std::cos(corrected) / divisor;
        imag[i] += std::sin(corrected) / divisor;
    }
}

void n60_measure_reference_aligned_accumulate(const double *acoustic_db, const double *reference_db,
                                              const double *acoustic_phase, const double *reference_phase, uint64_t count,
                                              double divisor, double *real, double *imag) {
    if (acoustic_db == nullptr || reference_db == nullptr || acoustic_phase == nullptr || reference_phase == nullptr ||
        real == nullptr || imag == nullptr) {
        return;
    }
    for (uint64_t i = 0; i < count; ++i) {
        const double magnitude = std::pow(10.0, (acoustic_db[i] - reference_db[i]) / 20.0);
        const double phase = wrap(acoustic_phase[i] - reference_phase[i]);
        real[i] += magnitude * std::cos(phase) / divisor;
        imag[i] += magnitude * std::sin(phase) / divisor;
    }
}

void n60_measure_complex_angle(const double *real, const double *imag, uint64_t count, double *out) {
    if (real == nullptr || imag == nullptr || out == nullptr) return;
    for (uint64_t i = 0; i < count; ++i) out[i] = std::atan2(imag[i], real[i]);
}

double n60_measure_pair_coherence_deficit_db(const double *a_real, const double *a_imag, const double *b_real,
                                             const double *b_imag, const double *frequencies, uint64_t count,
                                             double delay_seconds, int32_t delay_on, int32_t invert_b) {
    if (a_real == nullptr || a_imag == nullptr || b_real == nullptr || b_imag == nullptr || count == 0) return NAN;
    if (delay_on != 0 && frequencies == nullptr) return NAN;
    double sum = 0;
    for (uint64_t i = 0; i < count; ++i) {
        double ar = a_real[i], ai = a_imag[i], br = b_real[i], bi = b_imag[i];
        if (delay_on == 1 || delay_on == 2) {
            const double radians = 2 * kPi * frequencies[i] * delay_seconds;
            const double c = std::cos(radians), s = std::sin(radians);
            double &re = delay_on == 1 ? ar : br;
            double &im = delay_on == 1 ? ai : bi;
            const double r0 = re * c - im * s;
            const double i0 = re * s + im * c;
            re = r0;
            im = i0;
        }
        if (invert_b != 0) {
            br = -br;
            bi = -bi;
        }
        const double ideal = std::max(std::hypot(ar, ai) + std::hypot(br, bi), 1.0e-12);
        const double summed = std::max(std::hypot(ar + br, ai + bi), 1.0e-12);
        sum += std::max(0.0, 20 * std::log10(ideal / summed));
    }
    return sum / static_cast<double>(count);
}

}  // extern "C"
