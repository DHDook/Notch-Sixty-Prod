// Spectrum display shaping (E21 S15 part 3b, gap G96; measure ABI v14), moved from the shell's
// UI/SpectrumDisplayProcessor.swift: power averaging of the analyser's log-spaced bands, fractional-octave smoothing,
// and the dB-per-octave tilt about 1 kHz.
//
// Averaging is a one-pole low-pass on power per band, weight 1 - exp(-dt / tau) (a time constant tau), or the running
// mean (weight 1 / n) for an infinite time constant. Smoothing averages power over a window `octaves` wide centred on
// each band; a band inside the window counts fully and one at the edge fades linearly over one band spacing (so a
// window narrower than the spacing still smooths a little); each row is normalised to unit weight.
//
// Threading and memory: main or worker thread, never the audio callback. Smoothing allocates two band-sized arrays and
// is O(n^2) in the band count (the analyser draws a few hundred bands); nothing else allocates. No locks, deterministic
// (fixed summation order).
#include <cmath>
#include <cstdint>
#include <vector>

#include "n60/measure.h"

namespace {

inline double powerOfDb(float db) { return std::pow(10.0, static_cast<double>(db) / 10); }

inline float dbOfPower(double power, float floorDb) {
    if (!std::isfinite(power) || !(power > 0)) return floorDb;
    return static_cast<float>(10 * std::log10(power));
}

inline double position(double frequency) { return std::log2(std::fmax(frequency, 1.0)); }

}  // namespace

extern "C" {

double n60_measure_display_average_weight(double deltaSeconds, double timeConstantSeconds, uint64_t framesAveraged) {
    if (std::isfinite(timeConstantSeconds) && timeConstantSeconds > 0)
        return 1 - std::exp(-std::fmax(deltaSeconds, 0.0) / timeConstantSeconds);
    return framesAveraged > 0 ? 1 / static_cast<double>(framesAveraged) : 1;
}

int32_t n60_measure_display_average(const float *levelsDb, double *power, uint32_t count, double weight,
                                    int32_t restart) {
    if (count > 0 && (levelsDb == nullptr || power == nullptr)) return N60_MEASURE_ERR_ARGUMENT;
    for (uint32_t i = 0; i < count; ++i) {
        const double now = powerOfDb(levelsDb[i]);
        if (restart != 0)
            power[i] = now;
        else
            power[i] += (now - power[i]) * weight;
    }
    return N60_MEASURE_OK;
}

int32_t n60_measure_display_decibels(const double *power, uint32_t count, float floorDb, float *outDb) {
    if (count > 0 && (power == nullptr || outDb == nullptr)) return N60_MEASURE_ERR_ARGUMENT;
    for (uint32_t i = 0; i < count; ++i) outDb[i] = dbOfPower(power[i], floorDb);
    return N60_MEASURE_OK;
}

float n60_measure_display_tilt_db(double frequency, double dbPerOctave) {
    if (!(frequency > 0)) return 0;
    return static_cast<float>(dbPerOctave) * static_cast<float>(std::log2(frequency / 1000));
}

int32_t n60_measure_display_shape(const double *frequencies, const float *levelsDb, uint32_t count,
                                  double smoothingOctaves, double tiltDbPerOctave, float floorDb, float *outDb) {
    if (count > 0 && (frequencies == nullptr || levelsDb == nullptr || outDb == nullptr)) return N60_MEASURE_ERR_ARGUMENT;
    if (levelsDb == outDb && count > 1 && smoothingOctaves > 0) return N60_MEASURE_ERR_ARGUMENT;
    const bool smooth = smoothingOctaves > 0 && std::isfinite(smoothingOctaves) && count > 1;
    if (smooth) {
        // Positions and powers once per band (O(n) storage), then the O(n^2) window sums.
        std::vector<double> positions(count), powers(count);
        for (uint32_t i = 0; i < count; ++i) {
            positions[i] = position(frequencies[i]);
            powers[i] = powerOfDb(levelsDb[i]);
        }
        const double spacing = std::fmax((positions[count - 1] - positions[0]) / static_cast<double>(count - 1), 1e-6);
        const double half = smoothingOctaves / 2;
        const auto weightOf = [&](uint32_t centre, uint32_t other) {
            const double distance = std::fabs(positions[other] - positions[centre]);
            if (distance > half + spacing) return 0.0;
            if (other == centre) return 1.0;
            return std::fmin(std::fmax((half - distance) / spacing + 0.5, 0.0), 1.0);
        };
        for (uint32_t centre = 0; centre < count; ++centre) {
            double total = 0;
            for (uint32_t other = 0; other < count; ++other) total += weightOf(centre, other);
            double sum = 0;
            for (uint32_t other = 0; other < count; ++other) {
                const double w = weightOf(centre, other);
                if (w > 0) sum += powers[other] * (w / total);
            }
            outDb[centre] = dbOfPower(sum, floorDb);
        }
    } else {
        for (uint32_t i = 0; i < count; ++i) outDb[i] = levelsDb[i];
    }
    if (tiltDbPerOctave != 0) {
        for (uint32_t i = 0; i < count; ++i) outDb[i] += n60_measure_display_tilt_db(frequencies[i], tiltDbPerOctave);
    }
    return N60_MEASURE_OK;
}

}  // extern "C"
