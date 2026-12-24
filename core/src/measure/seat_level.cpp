// Seat level calibration maths (E30 S4; contracts in n60/measure.h "Seat level"). ITU-R BS.1770-4 loudness, the AES17
// full-scale definition, and the generator's own band shape (excitation.hpp), so the closed form cannot drift from what
// plays. No allocation, no exceptions, fixed summation order; control or UI thread.
#include <algorithm>
#include <cmath>
#include <limits>

#include "../contour_law.hpp"
#include "excitation.hpp"
#include "n60/measure.h"

namespace {

constexpr double kPi = 3.14159265358979323846;
constexpr double kNaN = std::numeric_limits<double>::quiet_NaN();
constexpr double kCalibratorSpl = 94.0;         // 1 Pa
constexpr double kSineRmsBelowPeakDb = 3.010299956639812;
constexpr int kSteps = 4096;                    // log-frequency midpoints; within 0.001 dB of a tenfold finer grid

// |H(e^jw)|^2 of b0, b1, b2, a1, a2 (a0 = 1).
double powerResponse(const double *c, double w) {
    const double c1 = std::cos(w), s1 = std::sin(w), c2 = std::cos(2 * w), s2 = std::sin(2 * w);
    const double nr = c[0] + c[1] * c1 + c[2] * c2, ni = c[1] * s1 + c[2] * s2;
    const double dr = 1 + c[3] * c1 + c[4] * c2, di = c[3] * s1 + c[4] * s2;
    return (nr * nr + ni * ni) / (dr * dr + di * di);
}

}  // namespace

extern "C" {

double n60_measure_seat_sensitivity_offset_db(double sensitivityDbfs) {
    if (!(sensitivityDbfs >= -120.0 && sensitivityDbfs <= 0.0)) return kNaN;
    return kCalibratorSpl - sensitivityDbfs + kSineRmsBelowPeakDb;
}

double n60_measure_band_pink_lufs(double rate, double lowHz, double highHz, double levelDbfs,
                                  const double *weights, uint32_t count) {
    if (weights == nullptr) return kNaN;
    double weightSum = 0.0;
    for (uint32_t i = 0; i < count; ++i) {
        if (!(weights[i] >= 0.0)) return kNaN;
        weightSum += weights[i];
    }
    if (!(rate >= 8000.0 && rate <= 768000.0) || !(lowHz >= 10.0) || !(highHz > lowHz) || !(highHz <= 0.45 * rate)
        || !std::isfinite(levelDbfs) || levelDbfs > 0.0 || !(weightSum > 0.0) || !std::isfinite(weightSum)) return kNaN;
    double shelf[5], highPass[5];
    if (n60_measure_kweighting_design(rate, shelf, highPass) != N60_MEASURE_OK) return kNaN;
    // Power per bin is |m(f)|^2 df; on a log grid df = f dln f, and the constant step cancels in the ratio.
    const double start = std::log(1.0), step = (std::log(rate * 0.5) - start) / kSteps;
    double plain = 0.0, weighted = 0.0;
    for (int i = 0; i < kSteps; ++i) {
        const double f = std::exp(start + (i + 0.5) * step);
        const double m = n60::measure::noiseMagnitude(n60::measure::NoiseShape::BandPink, f, lowHz, highHz);
        const double w = 2 * kPi * f / rate, power = m * m * f;
        plain += power;
        weighted += power * powerResponse(shelf, w) * powerResponse(highPass, w);
    }
    if (!(plain > 0.0)) return kNaN;
    return n60_measure_loudness_from_power(weightSum * std::pow(10.0, levelDbfs / 10.0) * weighted / plain);
}

int32_t n60_measure_seat_calibration_offset(double spl, double lufs, double volumeDb, double *offsetDb) {
    if (offsetDb == nullptr || !(spl >= N60_MEASURE_SEAT_SPL_MIN && spl <= N60_MEASURE_SEAT_SPL_MAX)
        || !(lufs >= -70.0 && lufs <= 0.0) || !(volumeDb >= -120.0 && volumeDb <= 24.0)) return N60_MEASURE_ERR_ARGUMENT;
    *offsetDb = spl - lufs - volumeDb;
    return N60_MEASURE_OK;
}

double n60_measure_seat_level_db(double offsetDb, double lufs, double volumeDb) {
    if (!std::isfinite(offsetDb) || !std::isfinite(lufs) || !std::isfinite(volumeDb)) return kNaN;
    return offsetDb + lufs + volumeDb;
}

double n60_measure_seat_programme_level_db(double offsetDb, double volumeDb) {
    if (!std::isfinite(offsetDb) || std::isnan(volumeDb) || volumeDb == std::numeric_limits<double>::infinity()) return kNaN;
    return std::clamp(offsetDb + N60_MEASURE_SEAT_PROGRAMME_LUFS + volumeDb, 0.0, N60_MEASURE_SEAT_LEVEL_MAX);
}

double n60_measure_seat_contour_headroom_db(double seatDb, double masterGain, double referencePhons, double strength,
                                            double maxBoostDb) {
    if (!std::isfinite(seatDb) || !std::isfinite(referencePhons) || !(masterGain >= 0.0 && masterGain <= 1.0)
        || !(strength >= 0.0 && strength <= 1.0) || !(maxBoostDb >= 0.0) || !std::isfinite(maxBoostDb)) return kNaN;
    if (masterGain == 0.0) return 0.0;
    // The stage's own law. The low shelf is the larger of the two, and the master gain follows the stage.
    const double masterDb = 20.0 * std::log10(masterGain);
    const double deficit = std::max(0.0, referencePhons - (seatDb + masterDb));
    const double boost = std::min(maxBoostDb, deficit * double(n60::contour::kLowDbPerPhon)) * strength;
    return std::max(0.0, boost + masterDb);
}

double n60_measure_seat_level_at_stage_db(double seatDb, double gainDb, double masterGain, double referencePhons,
                                          double strength, double maxBoostDb, double otherReserveDb, double maxReserveDb) {
    if (!std::isfinite(gainDb) || !(otherReserveDb >= 0.0) || !std::isfinite(otherReserveDb) || !(maxReserveDb >= 0.0)
        || !std::isfinite(maxReserveDb)
        || std::isnan(n60_measure_seat_contour_headroom_db(seatDb, masterGain, referencePhons, strength, maxBoostDb))) return kNaN;
    double level = std::clamp(seatDb + gainDb, 0.0, N60_MEASURE_SEAT_LEVEL_MAX);
    if (maxReserveDb == 0.0) return level;
    // A contraction: each round shrinks the error to at most kLowDbPerPhon of itself, so 24 rounds leave less than 1e-11 dB.
    for (int i = 0; i < 24; ++i) {
        const double boost = n60_measure_seat_contour_headroom_db(level, masterGain, referencePhons, strength, maxBoostDb);
        level = std::clamp(seatDb + gainDb - std::min(maxReserveDb, otherReserveDb + boost), 0.0, N60_MEASURE_SEAT_LEVEL_MAX);
    }
    return level;
}

// ---- Volume safety (E30 S5) ----

double n60_measure_volume_limit_level(double level, double limitDb) {
    if (!std::isfinite(level) || std::isnan(limitDb)) return 0.0;
    return std::min(std::clamp(level, 0.0, 1.0), n60_measure_volume_taper_level(std::min(limitDb, 0.0)));
}

double n60_measure_volume_contour_gain(double masterGain, double laterDb) {
    if (!(masterGain >= 0.0 && masterGain <= 1.0) || std::isnan(laterDb)
        || laterDb == std::numeric_limits<double>::infinity()) return kNaN;
    return std::clamp(masterGain * std::pow(10.0, std::min(laterDb, 0.0) / 20.0), 0.0, 1.0);
}

double n60_measure_system_contour_headroom_db(double laterDb, double masterGain, double strength, double maxBoostDb) {
    if (std::isnan(laterDb) || laterDb == std::numeric_limits<double>::infinity()) return kNaN;
    // Source 0 estimates [10] + ([13] - flat); the reference cancels, so any value serves. Below -200 dB nothing changes.
    const double later = std::clamp(laterDb, -200.0, 0.0);
    return n60_measure_seat_contour_headroom_db(later - double(n60::contour::kFlatContourDb), masterGain, 0.0, strength,
                                                maxBoostDb);
}

double n60_measure_integrated_contour_headroom_db(double masterGain, double strength, double maxBoostDb) {
    if (!(masterGain >= 0.0 && masterGain <= 1.0) || !(strength >= 0.0 && strength <= 1.0) || !(maxBoostDb >= 0.0)
        || !std::isfinite(maxBoostDb)) return kNaN;
    if (masterGain == 0.0) return 0.0;
    return std::max(0.0, maxBoostDb * strength + 20.0 * std::log10(masterGain));
}

}  // extern "C"
