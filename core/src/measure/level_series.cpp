// E11 S12: distortion and compression against level (n60/measure.h v8, "Distortion and compression against level").
//
// Off-thread measurement maths, not a graph stage: no allocation at all, no locks, never throws, deterministic (points
// are summed in index order). The runner (Swift, SpeakerMeasurementLabLevelSeries) plays one stepped-level sweep per
// step and passes each step's THD curve and its transfer delta against the lowest step here; this file owns the plan,
// the per-step stop test and the verdict, so the owner's rules (E11 G3, 7 Dec 2026) live in one place:
//   - steps start at -30 dBFS and rise 6 dB, never above N60_MEASURE_LEVEL_CAP_DBFS (-6 dBFS peak, -9 dBFS RMS for a
//     sweep, under the generator's -6 dBFS RMS ceiling);
//   - a step stops the series when THD reaches 3 % anywhere in the evaluation band, or when any octave band has
//     compressed by 1 dB or more;
//   - the clean level is the highest step below the stop.
//
// THD in percent is 100 x 10^(thd_db / 20) (amplitude ratio of the harmonic sum to the fundamental, IEC 60268-21
// section 22's definition of total harmonic distortion relative to the fundamental). Compression at a band is minus the
// mean of (level-normalised transfer at this step) - (the same at the lowest step): a linear speaker reads 0 dB, a
// speaker whose output rises 1 dB less than its input over the 6 dB step reads 1 dB.
#include <cmath>
#include <cstdint>

#include "n60/measure.h"

namespace {

constexpr double kCapEpsilon = 1e-9;

bool validParams(const n60_measure_level_params *p) {
    if (p == nullptr || p->struct_size < sizeof(n60_measure_level_params)) return false;
    const auto finite = [](double v) { return std::isfinite(v); };
    if (!finite(p->start_dbfs) || !finite(p->step_db) || !finite(p->cap_dbfs)) return false;
    if (p->step_db < 1.0 || p->step_db > 12.0) return false;
    if (p->start_dbfs < -120.0 || p->cap_dbfs < p->start_dbfs) return false;
    if (!finite(p->thd_stop_percent) || p->thd_stop_percent <= 0.0 || p->thd_stop_percent > 100.0) return false;
    if (!finite(p->compression_stop_db) || p->compression_stop_db <= 0.0 || p->compression_stop_db > 24.0) return false;
    if (!finite(p->low_hz) || !finite(p->high_hz) || p->low_hz < 1.0 || p->high_hz <= p->low_hz) return false;
    if (p->min_band_points < 1u) return false;
    return true;
}

bool aboveCap(double dbfs) { return dbfs > N60_MEASURE_LEVEL_CAP_DBFS + kCapEpsilon; }

}  // namespace

extern "C" {

void n60_measure_level_defaults(n60_measure_level_params *params) {
    if (params == nullptr) return;
    *params = n60_measure_level_params{};
    params->struct_size = sizeof(n60_measure_level_params);
    params->start_dbfs = -30.0;
    params->step_db = 6.0;
    params->cap_dbfs = N60_MEASURE_LEVEL_CAP_DBFS;
    params->thd_stop_percent = 3.0;
    params->compression_stop_db = 1.0;
    params->low_hz = 20.0;
    params->high_hz = 20000.0;
    params->min_band_points = 3u;
}

int32_t n60_measure_level_plan(const n60_measure_level_params *params, double *levels_dbfs, uint32_t capacity,
                               uint32_t *count_out) {
    if (count_out != nullptr) *count_out = 0;
    if (!validParams(params) || levels_dbfs == nullptr || count_out == nullptr) return N60_MEASURE_ERR_ARGUMENT;
    if (aboveCap(params->cap_dbfs) || aboveCap(params->start_dbfs)) return N60_MEASURE_ERR_LEVEL_CAP;
    uint32_t n = 0;
    for (uint32_t k = 0; k < N60_MEASURE_LEVEL_MAX_STEPS; ++k) {
        const double level = params->start_dbfs + params->step_db * static_cast<double>(k);
        if (level > params->cap_dbfs + kCapEpsilon) break;
        if (n >= capacity) return N60_MEASURE_ERR_CAPACITY;
        levels_dbfs[n++] = level;
    }
    *count_out = n;
    return N60_MEASURE_OK;
}

double n60_measure_level_band_centre_hz(uint32_t band) {
    if (band >= N60_MEASURE_LEVEL_BANDS) return 0.0;
    return 1000.0 * std::ldexp(1.0, static_cast<int>(band) - 5);
}

int32_t n60_measure_level_assess_step(const n60_measure_level_params *params, double level_dbfs,
                                      const double *thd_frequency_hz, const double *thd_db, uint32_t thd_count,
                                      const double *delta_frequency_hz, const double *transfer_delta_db,
                                      uint32_t delta_count, double *band_compression_db, n60_measure_level_step *out) {
    if (!validParams(params) || out == nullptr || !std::isfinite(level_dbfs)) return N60_MEASURE_ERR_ARGUMENT;
    if (thd_count > 0 && (thd_frequency_hz == nullptr || thd_db == nullptr)) return N60_MEASURE_ERR_ARGUMENT;
    if (delta_count > 0 && (delta_frequency_hz == nullptr || transfer_delta_db == nullptr)) return N60_MEASURE_ERR_ARGUMENT;
    if (aboveCap(level_dbfs)) return N60_MEASURE_ERR_LEVEL_CAP;

    n60_measure_level_step step{};
    step.level_dbfs = level_dbfs;
    const double lo = params->low_hz;
    const double hi = params->high_hz;

    double maxThdDb = -HUGE_VAL;
    for (uint32_t i = 0; i < thd_count; ++i) {
        const double f = thd_frequency_hz[i];
        const double d = thd_db[i];
        if (!std::isfinite(f) || f < lo || f > hi) continue;
        if (!std::isfinite(d) || d <= N60_MEASURE_NO_DATA_DB + 0.5) continue;
        ++step.thd_points;
        if (d > maxThdDb) {
            maxThdDb = d;
            step.max_thd_hz = f;
        }
    }
    if (step.thd_points > 0) step.max_thd_percent = 100.0 * std::pow(10.0, maxThdDb / 20.0);

    // Octave bands: [centre / sqrt 2, centre x sqrt 2), clipped to the evaluation band.
    bool anyBand = false;
    for (uint32_t b = 0; b < N60_MEASURE_LEVEL_BANDS; ++b) {
        const double centre = n60_measure_level_band_centre_hz(b);
        const double bandLo = centre / std::sqrt(2.0);
        const double bandHi = centre * std::sqrt(2.0);
        double sum = 0.0;
        uint32_t n = 0;
        for (uint32_t i = 0; i < delta_count; ++i) {
            const double f = delta_frequency_hz[i];
            const double d = transfer_delta_db[i];
            if (!std::isfinite(f) || !std::isfinite(d) || f < lo || f > hi || f < bandLo || f >= bandHi) continue;
            sum += d;
            ++n;
        }
        double compression = N60_MEASURE_NO_DATA_DB;
        if (n >= params->min_band_points) {
            compression = -sum / static_cast<double>(n);
            if (!anyBand || compression > step.max_compression_db) {
                step.max_compression_db = compression;
                step.max_compression_hz = centre;
            }
            anyBand = true;
        }
        if (band_compression_db != nullptr) band_compression_db[b] = compression;
    }
    if (!anyBand) {
        step.max_compression_db = 0.0;
        step.max_compression_hz = 0.0;
    }

    if (step.thd_points > 0 && step.max_thd_percent >= params->thd_stop_percent) step.stop_flags |= N60_MEASURE_LEVEL_STOP_THD;
    if (anyBand && step.max_compression_db >= params->compression_stop_db) {
        step.stop_flags |= N60_MEASURE_LEVEL_STOP_COMPRESSION;
    }
    *out = step;
    return N60_MEASURE_OK;
}

int32_t n60_measure_level_verdict_of(const n60_measure_level_params *params, const n60_measure_level_step *steps,
                                     uint32_t count, n60_measure_level_verdict *out) {
    if (!validParams(params) || out == nullptr || (count > 0 && steps == nullptr)) return N60_MEASURE_ERR_ARGUMENT;
    for (uint32_t i = 1; i < count; ++i) {
        if (!(steps[i].level_dbfs > steps[i - 1].level_dbfs)) return N60_MEASURE_ERR_ARGUMENT;
    }
    n60_measure_level_verdict v{};
    v.stop_index = -1;
    v.clean_level_dbfs = N60_MEASURE_NO_DATA_DB;
    for (uint32_t i = 0; i < count; ++i) {
        if (aboveCap(steps[i].level_dbfs)) return N60_MEASURE_ERR_LEVEL_CAP;
        v.steps_run = i + 1;
        if (steps[i].stop_flags != 0u) {
            v.stop_index = static_cast<int32_t>(i);
            v.stop_flags = steps[i].stop_flags;
            break;
        }
        v.clean_level_dbfs = steps[i].level_dbfs;
    }
    if (v.stop_index < 0 && count > 0) {
        // The plan's last level: the highest start + k step that is not above the cap.
        double planLast = params->start_dbfs;
        for (uint32_t k = 1; k < N60_MEASURE_LEVEL_MAX_STEPS; ++k) {
            const double level = params->start_dbfs + params->step_db * static_cast<double>(k);
            if (level > params->cap_dbfs + kCapEpsilon) break;
            planLast = level;
        }
        v.reached_cap = std::fabs(steps[count - 1].level_dbfs - planLast) < 1e-6 ? 1u : 0u;
    }
    *out = v;
    return N60_MEASURE_OK;
}

}  // extern "C"
