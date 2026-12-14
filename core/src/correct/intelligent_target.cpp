// Adaptive room-correction target generator (E21 S16, n60/correct.h section 7b).
//
// The port of the numbers-to-numbers part of IntelligentRoomTargetGenerator in RoomCorrectionTargetDesigner.swift, with the
// same order of operations so the Swift tests hold. Offline only: control or worker thread, allocates freely, never
// called from an audio callback. Double precision, fixed summation order, no threads. Portable: no Apple framework.
// The file keeps multiply-add unfused (like the Swift it replaces) so results agree to the last bit on every compiler.
#if defined(__clang__)
#pragma clang fp contract(off)
#endif
#include <algorithm>
#include <cmath>
#include <vector>

#include "common.hpp"

namespace {

using n60::correct::kPi;

double clampTo(double v, double lo, double hi) { return std::min(std::max(v, lo), hi); }

double medianOf(std::vector<double> v) {
    if (v.empty()) return 0.0;
    std::sort(v.begin(), v.end());
    const size_t middle = v.size() / 2;
    if (v.size() % 2 == 0) return (v[middle - 1] + v[middle]) * 0.5;
    return v[middle];
}

bool validResponse(const double *f, const double *db, uint32_t n) {
    if (f == nullptr || db == nullptr || n == 0) return false;
    double previous = 0.0;
    for (uint32_t i = 0; i < n; ++i) {
        if (!std::isfinite(f[i]) || !(f[i] > previous) || !std::isfinite(db[i])) return false;
        previous = f[i];
    }
    return true;
}

// 2/3 octave raised-cosine smoothing, as n60_correct_magnitude_smooth.
void smoothDb(const std::vector<double> &f, const std::vector<double> &db, double octaves, std::vector<double> &out) {
    const size_t n = f.size();
    out.assign(n, 0.0);
    const double halfWidth = octaves * 0.5;
    for (size_t i = 0; i < n; ++i) {
        double weightedSum = 0.0;
        double totalWeight = 0.0;
        for (size_t k = 0; k < n; ++k) {
            const double distance = std::fabs(std::log2(f[k] / f[i]));
            if (!(distance <= halfWidth)) continue;
            const double normalized = halfWidth > 0.0 ? std::min(distance / halfWidth, 1.0) : 0.0;
            const double weight = 0.5 * (1.0 + std::cos(kPi * normalized));
            if (!(weight > 0.0)) continue;
            weightedSum += db[k] * weight;
            totalWeight += weight;
        }
        out[i] = totalWeight > 0.0 ? weightedSum / totalWeight : db[i];
    }
}

// Log-frequency interpolation held outside the grid. False when the response cannot be read.
bool interpolateAt(const double *f, const double *v, uint32_t n, double frequency, double *out) {
    if (f == nullptr || v == nullptr || n < 2 || !std::isfinite(frequency) || !(frequency > 0.0)) return false;
    if (frequency <= f[0]) { *out = v[0]; return true; }
    if (frequency >= f[n - 1]) { *out = v[n - 1]; return true; }
    uint32_t low = 0;
    uint32_t high = n - 1;
    while (high - low > 1) {
        const uint32_t middle = (low + high) / 2;
        if (f[middle] <= frequency) low = middle; else high = middle;
    }
    const double denominator = std::log(f[high] / f[low]);
    if (!(denominator > 0.0)) { *out = v[low]; return true; }
    const double fraction = std::log(frequency / f[low]) / denominator;
    *out = v[low] + (v[high] - v[low]) * fraction;
    return true;
}

double nominalBassShelf(uint32_t preference) {
    return preference == N60_CORRECT_TARGET_WARM ? 3.0 : preference == N60_CORRECT_TARGET_STUDIO ? 1.0 : 2.0;
}

double nominalTreble(uint32_t preference) {
    return preference == N60_CORRECT_TARGET_WARM ? -3.0 : preference == N60_CORRECT_TARGET_STUDIO ? -1.5 : -2.5;
}

double desiredGainDb(double frequency, double bassShelfDb, double trebleAt20kDb) {
    if (frequency <= 80.0) return bassShelfDb;
    if (frequency < 300.0) {
        const double fraction = std::log(frequency / 80.0) / std::log(300.0 / 80.0);
        return bassShelfDb * (1.0 - clampTo(fraction, 0.0, 1.0));
    }
    if (frequency <= 1000.0) return 0.0;
    const double fraction = std::log(frequency / 1000.0) / std::log(20000.0 / 1000.0);
    return trebleAt20kDb * clampTo(fraction, 0.0, 1.0);
}

struct Aggregate {
    std::vector<double> f;
    std::vector<double> db;
};

// The median of a band, or false when the band is empty or inverted.
bool robustBandLevel(const Aggregate &r, double low, double high, double *out) {
    if (!(high > low)) return false;
    std::vector<double> values;
    for (size_t i = 0; i < r.f.size(); ++i) {
        if (r.f[i] >= low && r.f[i] <= high) values.push_back(r.db[i]);
    }
    if (values.empty()) return false;
    *out = medianOf(values);
    return true;
}

bool sampleValid(const n60_correct_target_sample &s) {
    if (!std::isfinite(s.weight) || s.weight < 0.0) return false;
    return validResponse(s.frequency_hz, s.magnitude_db, s.count);
}

}  // namespace

extern "C" {

static int32_t intelligentTargetImpl(const n60_correct_intelligent_params *params, const n60_correct_target_sample *samples,
                                     uint32_t sample_count, const double *left_frequency_hz, const double *left_db,
                                     const double *right_frequency_hz, const double *right_db, uint32_t aggregate_count,
                                     n60_correct_intelligent_out *out) {
    if (params == nullptr || out == nullptr || (sample_count > 0 && samples == nullptr)) return N60_CORRECT_ERR_ARGUMENT;
    *out = n60_correct_intelligent_out{};
    out->error_sample = N60_CORRECT_NO_SAMPLE;
    for (uint32_t i = 0; i < sample_count; ++i) {
        if (!std::isfinite(samples[i].weight)) { out->error_sample = i; return N60_CORRECT_ERR_EVIDENCE; }
    }
    Aggregate agg;

    if (params->samples_define_aggregate != 0) {
        if (sample_count == 0) return N60_CORRECT_ERR_NO_EVIDENCE;
        if (!sampleValid(samples[0])) { out->error_sample = 0; return N60_CORRECT_ERR_EVIDENCE; }
        double totalWeight = 0.0;
        for (uint32_t i = 0; i < sample_count; ++i) totalWeight += std::max(samples[i].weight, 0.0);
        if (!std::isfinite(totalWeight) || !(totalWeight > 0.0)) return N60_CORRECT_ERR_NO_EVIDENCE;
        agg.f.assign(samples[0].frequency_hz, samples[0].frequency_hz + samples[0].count);
        agg.db.assign(samples[0].count, 0.0);
        for (uint32_t s = 0; s < sample_count; ++s) {
            if (!sampleValid(samples[s])) { out->error_sample = s; return N60_CORRECT_ERR_EVIDENCE; }
            const double normalizedWeight = std::max(samples[s].weight, 0.0) / totalWeight;
            for (size_t i = 0; i < agg.f.size(); ++i) {
                double value = 0.0;
                if (!interpolateAt(samples[s].frequency_hz, samples[s].magnitude_db, samples[s].count, agg.f[i], &value)) {
                    return N60_CORRECT_ERR_EVIDENCE;
                }
                agg.db[i] += value * normalizedWeight;
            }
        }
    } else {
        if (!validResponse(left_frequency_hz, left_db, aggregate_count) ||
            !validResponse(right_frequency_hz, right_db, aggregate_count)) {
            return N60_CORRECT_ERR_RESPONSE;
        }
        for (uint32_t i = 0; i < aggregate_count; ++i) {
            const double tolerance = std::max(1.0e-6, std::fabs(left_frequency_hz[i]) * 1.0e-9);
            if (std::fabs(left_frequency_hz[i] - right_frequency_hz[i]) > tolerance) return N60_CORRECT_ERR_GRID;
        }
        agg.f.assign(left_frequency_hz, left_frequency_hz + aggregate_count);
        agg.db.resize(aggregate_count);
        for (uint32_t i = 0; i < aggregate_count; ++i) agg.db[i] = (left_db[i] + right_db[i]) * 0.5;
    }

    const double lowLimit = params->correction_low_hz;
    const double highLimit = params->correction_high_hz;
    if (!(std::isfinite(lowLimit) && std::isfinite(highLimit) && lowLimit > 0.0 && highLimit > lowLimit &&
          std::isfinite(params->maximum_boost_db) && params->maximum_boost_db >= 0.0 &&
          std::isfinite(params->maximum_cut_db) && params->maximum_cut_db >= 0.0)) {
        return N60_CORRECT_ERR_PARAMETERS;
    }
    if (sample_count == 0) return N60_CORRECT_ERR_NO_EVIDENCE;
    if (!validResponse(agg.f.data(), agg.db.data(), static_cast<uint32_t>(agg.f.size()))) return N60_CORRECT_ERR_RESPONSE;

    double usableLow = std::max(lowLimit, agg.f.front());
    double usableHigh = std::min(highLimit, agg.f.back());
    for (uint32_t s = 0; s < sample_count; ++s) {
        if (samples[s].has_usable_low != 0 && std::isfinite(samples[s].usable_low_hz)) {
            usableLow = std::max(usableLow, samples[s].usable_low_hz);
        }
        if (samples[s].has_usable_high != 0 && std::isfinite(samples[s].usable_high_hz)) {
            usableHigh = std::min(usableHigh, samples[s].usable_high_hz);
        }
    }
    if (!(usableHigh > usableLow)) return N60_CORRECT_ERR_NO_BAND;

    Aggregate smoothed;
    smoothed.f = agg.f;
    smoothDb(agg.f, agg.db, N60_CORRECT_TARGET_ANALYSIS_SMOOTHING_OCTAVES, smoothed.db);
    std::vector<double> referenceValues;
    for (size_t i = 0; i < smoothed.f.size(); ++i) {
        if (smoothed.f[i] >= std::max(N60_CORRECT_TARGET_REFERENCE_LOW_HZ, usableLow) &&
            smoothed.f[i] <= std::min(N60_CORRECT_TARGET_REFERENCE_HIGH_HZ, usableHigh)) {
            referenceValues.push_back(smoothed.db[i]);
        }
    }
    const double referenceLevel = medianOf(referenceValues.empty() ? smoothed.db : referenceValues);
    Aggregate normalized;
    normalized.f = smoothed.f;
    normalized.db.resize(smoothed.db.size());
    for (size_t i = 0; i < smoothed.db.size(); ++i) normalized.db[i] = smoothed.db[i] - referenceLevel;
    const uint32_t gridCount = static_cast<uint32_t>(normalized.f.size());

    // Mean deviation across the listening positions (weighted standard deviation per frequency, then the mean).
    double spatialDeviation = 0.0;
    {
        std::vector<double> deviations;
        std::vector<std::pair<double, double>> values;
        for (size_t fi = 0; fi < normalized.f.size(); ++fi) {
            const double frequency = normalized.f[fi];
            if (!(frequency >= usableLow && frequency <= usableHigh)) continue;
            values.clear();
            for (uint32_t s = 0; s < sample_count; ++s) {
                if (!(samples[s].weight > 0.0)) continue;
                double v = 0.0;
                if (!interpolateAt(samples[s].frequency_hz, samples[s].magnitude_db, samples[s].count, frequency, &v)) {
                    return N60_CORRECT_ERR_EVIDENCE;
                }
                values.emplace_back(v, samples[s].weight);
            }
            double total = 0.0;
            for (const auto &p : values) total += p.second;
            if (!(total > 0.0)) continue;
            double mean = 0.0;
            for (const auto &p : values) mean += p.first * p.second / total;
            double variance = 0.0;
            for (const auto &p : values) variance += ((p.first - mean) * (p.first - mean)) * p.second / total;
            deviations.push_back(std::sqrt(std::max(variance, 0.0)));
        }
        if (!deviations.empty()) {
            double sum = 0.0;
            for (double d : deviations) sum += d;
            spatialDeviation = sum / static_cast<double>(deviations.size());
        }
    }

    // Confidence from each sample's measurement quality, the sample count and the spread.
    double confidence = 0.0;
    {
        double weighted = 0.0;
        double totalWeight = 0.0;
        for (uint32_t s = 0; s < sample_count; ++s) {
            const n60_correct_target_sample &sm = samples[s];
            if (!(sm.weight > 0.0)) continue;
            double base = 0.0;
            if (!(sm.clipped != 0 || sm.sweep_complete == 0)) {
                const double snr = sm.has_snr != 0 ? clampTo((sm.snr_db - 20.0) / 30.0, 0.0, 1.0) : 0.55;
                const double qLow = sm.has_usable_low != 0 ? sm.usable_low_hz : usableLow;
                const double qHigh = sm.has_usable_high != 0 ? sm.usable_high_hz : usableHigh;
                const double requested = std::max(std::log2(usableHigh / usableLow), 1.0e-9);
                const double overlapLow = std::max(usableLow, qLow);
                const double overlapHigh = std::min(usableHigh, qHigh);
                const double overlap = overlapHigh > overlapLow ? std::log2(overlapHigh / overlapLow) : 0.0;
                const double coverage = clampTo(overlap / requested, 0.0, 1.0);
                const double arrival = sm.has_direct_arrival != 0 ? 1.0 : 0.75;
                base = 0.55 * snr + 0.35 * coverage + 0.10 * arrival;
            }
            weighted += base * sm.weight;
            totalWeight += sm.weight;
        }
        if (totalWeight > 0.0) {
            const double evidence = weighted / totalWeight;
            const double sampleFactor = std::min(1.0, 0.85 + 0.025 * static_cast<double>(sample_count > 1 ? sample_count - 1 : 0));
            const double spatialFactor = clampTo(1.0 - std::max(spatialDeviation - 2.0, 0.0) / 12.0, 0.65, 1.0);
            confidence = clampTo(evidence * sampleFactor * spatialFactor, 0.0, 1.0);
        }
    }
    const bool fallback = confidence < N60_CORRECT_TARGET_MIN_CONFIDENCE;
    uint32_t flags = 0;
    if (fallback) flags |= N60_CORRECT_TARGET_FLAG_LOW_CONFIDENCE;
    if (spatialDeviation > 3.0) flags |= N60_CORRECT_TARGET_FLAG_HIGH_VARIANCE;

    // Bass extension: the first grid frequency whose interpolated level reaches the roll-off threshold.
    double bassExtension = 0.0;
    {
        const double upper = std::min(usableHigh, 200.0);
        bool found = false;
        for (uint32_t i = 0; i < gridCount && !found; ++i) {
            const double frequency = normalized.f[i];
            if (!(frequency >= usableLow && frequency <= upper)) continue;
            double level = 0.0;
            if (!interpolateAt(normalized.f.data(), normalized.db.data(), gridCount, frequency, &level)) {
                return N60_CORRECT_ERR_EVIDENCE;
            }
            if (level >= N60_CORRECT_TARGET_BASS_ROLL_OFF_DB) { bassExtension = frequency; found = true; }
        }
        if (!found) bassExtension = std::min(std::max(usableLow, upper), usableHigh);
    }
    if (bassExtension > 80.0) flags |= N60_CORRECT_TARGET_FLAG_LIMITED_BASS;

    double bassTrend = 0.0;
    (void)robustBandLevel(normalized, std::max(usableLow, 40.0), std::min(usableHigh, 160.0), &bassTrend);
    const double support = clampTo((120.0 - bassExtension) / 80.0, 0.0, 1.0);
    const double varianceAggressiveness = clampTo(1.0 - std::max(spatialDeviation - 1.5, 0.0) / 8.0, 0.45, 1.0);
    const double confidenceAggressiveness = 0.45 + 0.55 * confidence;
    const double measuredBassPrior = clampTo(bassTrend, 0.0, N60_CORRECT_TARGET_MAX_BASS_SHELF_DB);
    double bassShelf = (nominalBassShelf(params->preference) * 0.75 + measuredBassPrior * 0.25) * support *
                       varianceAggressiveness * confidenceAggressiveness;
    if (params->preference == N60_CORRECT_TARGET_WARM && support > 0.60 && confidence >= 0.60) {
        bassShelf = std::max(bassShelf, 0.5);
    }
    bassShelf = clampTo(bassShelf, 0.0, N60_CORRECT_TARGET_MAX_BASS_SHELF_DB);

    double measuredTreble = nominalTreble(params->preference);
    (void)robustBandLevel(normalized, std::max(usableLow, 4000.0), std::min(usableHigh, 12000.0), &measuredTreble);
    const double measuredTrebleBounded =
        clampTo(measuredTreble, N60_CORRECT_TARGET_MIN_TREBLE_AT_20K_DB, N60_CORRECT_TARGET_MAX_TREBLE_AT_20K_DB);
    double trebleAt20k = nominalTreble(params->preference) * 0.70 + measuredTrebleBounded * 0.30;
    const double tonalAggressiveness = varianceAggressiveness * confidenceAggressiveness;
    trebleAt20k = N60_CORRECT_TARGET_MAX_TREBLE_AT_20K_DB +
                  (trebleAt20k - N60_CORRECT_TARGET_MAX_TREBLE_AT_20K_DB) * tonalAggressiveness;
    trebleAt20k = clampTo(trebleAt20k, N60_CORRECT_TARGET_MIN_TREBLE_AT_20K_DB, N60_CORRECT_TARGET_MAX_TREBLE_AT_20K_DB);

    // Anchors: unique, sorted, rounded to a millihertz.
    std::vector<double> anchors;
    {
        const double candidates[] = {usableLow, 40.0, 80.0, 200.0, 300.0, 1000.0, 4000.0, 10000.0, usableHigh};
        for (double c : candidates) {
            if (c >= usableLow && c <= usableHigh) anchors.push_back(std::round(c * 1000.0) / 1000.0);
        }
        std::sort(anchors.begin(), anchors.end());
        anchors.erase(std::unique(anchors.begin(), anchors.end()), anchors.end());
        if (anchors.size() < 2) anchors = {usableLow, usableHigh};
    }

    double maximumBoost = 0.0;
    double maximumCut = 0.0;
    std::vector<double> gains;
    out->anchor_count = static_cast<uint32_t>(anchors.size());
    for (size_t a = 0; a < anchors.size(); ++a) {
        const double frequency = anchors[a];
        const double desired = desiredGainDb(frequency, bassShelf, trebleAt20k);
        double measured = 0.0;
        if (!interpolateAt(normalized.f.data(), normalized.db.data(), gridCount, frequency, &measured)) {
            return N60_CORRECT_ERR_EVIDENCE;
        }
        const double minimumFeasible = measured - params->maximum_cut_db;
        const double maximumFeasible = measured + params->maximum_boost_db;
        const double feasible = clampTo(desired, minimumFeasible, maximumFeasible);
        out->anchor_hz[a] = frequency;
        out->desired_db[a] = desired;
        out->feasible_db[a] = feasible;
        out->clamped[a] = std::fabs(feasible - desired) > 0.05 ? 1u : 0u;
        maximumBoost = std::max(maximumBoost, feasible - measured);
        maximumCut = std::max(maximumCut, measured - feasible);
        if (!std::isfinite(feasible)) return N60_CORRECT_ERR_TARGET_CURVE;
        gains.push_back(feasible);
    }

    // Keep the broad target perceptually bounded: move an unreachable boundary inward.
    size_t first = 0;
    size_t last = anchors.size() - 1;
    uint32_t lowMoves = 0;
    uint32_t highMoves = 0;
    while (last - first + 1 > 2 &&
           (gains[first] < -0.5 || gains[first] > N60_CORRECT_TARGET_MAX_BASS_SHELF_DB + 0.5)) {
        ++first;
        ++lowMoves;
        usableLow = anchors[first];
    }
    while (last - first + 1 > 2 &&
           (gains[last] < N60_CORRECT_TARGET_MIN_TREBLE_AT_20K_DB - 0.5 || gains[last] > 0.5)) {
        --last;
        ++highMoves;
        usableHigh = anchors[last];
    }
    if (maximumBoost > params->maximum_boost_db + 0.001 || maximumCut > params->maximum_cut_db + 0.001) {
        flags |= N60_CORRECT_TARGET_FLAG_SAFETY_CLAMP;
    }

    out->flags = flags;
    out->first_kept = static_cast<uint32_t>(first);
    out->last_kept = static_cast<uint32_t>(last);
    out->low_boundary_moves = lowMoves;
    out->high_boundary_moves = highMoves;
    out->confidence = confidence;
    out->reference_level_db = referenceLevel;
    out->bass_extension_hz = bassExtension;
    out->bass_shelf_db = bassShelf;
    out->treble_at_20k_db = trebleAt20k;
    out->effective_low_hz = usableLow;
    out->effective_high_hz = usableHigh;
    out->mean_spatial_deviation_db = spatialDeviation;
    out->maximum_boost_db = maximumBoost;
    out->maximum_cut_db = maximumCut;
    return N60_CORRECT_OK;
}

int32_t n60_correct_intelligent_target(const n60_correct_intelligent_params *params, const n60_correct_target_sample *samples,
                                       uint32_t sample_count, const double *left_frequency_hz, const double *left_db,
                                       const double *right_frequency_hz, const double *right_db, uint32_t aggregate_count,
                                       n60_correct_intelligent_out *out) {
    // The core builds without exceptions, so an allocation failure ends the process as everywhere else in the core.
    return intelligentTargetImpl(params, samples, sample_count, left_frequency_hz, left_db, right_frequency_hz, right_db,
                                 aggregate_count, out);
}

}  // extern "C"
