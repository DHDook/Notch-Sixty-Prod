// Protected-driver PEQ cuts, music at the seat, headphone target shaping and small dB helpers (E21 S15 part 3h, gaps
// G111 and G112; measure ABI v18). Ports of the shell's Swift maths in the same order of operations:
// SpeakerMeasurementLabProtectedExcitation's cut-only peak hypotheses, MusicAtSeatPredictor's band levels and
// importance-weighted confidence (ANSI S3.5-1997 band importance from n60_measure_sii_importance), the Headphones page's
// shelf-and-tilt target shaping, and the dB sums the headphone and comparison files did inline. Offline only: control or
// worker thread, deterministic (fixed order, no threads), never an audio callback. The cut search allocates its working
// arrays. Portable: no Apple framework.
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <vector>

#include "n60/measure.h"

namespace {

struct Candidate {
    double frequency;
    double deviation;
};

}  // namespace

extern "C" {

int32_t n60_measure_protected_peq_cuts(const double *grid, uint32_t count, const double *magnitude, uint32_t captures,
                                       double low, double high, const n60_measure_peq_cut_rules *rules,
                                       n60_measure_peq_cut *cuts, uint32_t capacity, uint32_t *cut_count) {
    if (cut_count != nullptr) *cut_count = 0;
    if (grid == nullptr || magnitude == nullptr || rules == nullptr || cut_count == nullptr || captures == 0 ||
        (cuts == nullptr && capacity > 0))
        return N60_MEASURE_ERR_ARGUMENT;
    if (!std::isfinite(low) || !std::isfinite(high) || !(high > low * N60_MEASURE_PEQ_CUTS_MIN_RATIO))
        return N60_MEASURE_ERR_NO_PASSBAND;
    for (uint32_t i = 0; i < count; ++i) {
        if (!std::isfinite(grid[i]) || !(grid[i] > 0.0) || (i > 0 && !(grid[i] > grid[i - 1])))
            return N60_MEASURE_ERR_ARGUMENT;
    }
    for (size_t k = 0; k < static_cast<size_t>(captures) * count; ++k)
        if (!std::isfinite(magnitude[k])) return N60_MEASURE_ERR_ARGUMENT;
    std::vector<uint32_t> indices;
    for (uint32_t i = 0; i < count; ++i)
        if (grid[i] >= low && grid[i] <= high) indices.push_back(i);
    if (indices.size() < N60_MEASURE_PEQ_CUTS_MIN_POINTS) return N60_MEASURE_ERR_NO_PASSBAND;

    std::vector<double> means(count);
    for (uint32_t i = 0; i < count; ++i) {
        double sum = 0.0;
        for (uint32_t c = 0; c < captures; ++c) sum += magnitude[static_cast<size_t>(c) * count + i];
        means[i] = sum / static_cast<double>(captures);
    }
    std::vector<uint32_t> stable;
    std::vector<uint8_t> isStable(count, 0);
    for (const uint32_t i : indices) {
        double lo = magnitude[i], hi = magnitude[i];
        for (uint32_t c = 1; c < captures; ++c) {
            const double v = magnitude[static_cast<size_t>(c) * count + i];
            lo = std::min(lo, v);
            hi = std::max(hi, v);
        }
        if (hi - lo <= rules->max_repeat_spread_db) {
            stable.push_back(i);
            isStable[i] = 1;
        }
    }
    if (stable.size() < N60_MEASURE_PEQ_CUTS_MIN_POINTS ||
        static_cast<double>(stable.size()) / static_cast<double>(indices.size()) < N60_MEASURE_PEQ_CUTS_MIN_STABLE_FRACTION)
        return N60_MEASURE_ERR_UNSTABLE;

    // Only local, repeat-stable bumps against the surrounding frequencies; never broadband tilt or narrow noise bins.
    std::vector<Candidate> possible;
    for (const uint32_t i : stable) {
        const double centre = grid[i];
        double surround = 0.0;
        uint32_t neighbours = 0;
        for (const uint32_t j : stable) {
            const double distance = std::fabs(std::log2(grid[j] / centre));
            if (distance >= N60_MEASURE_PEQ_CUTS_NEIGHBOUR_MIN_OCT && distance <= N60_MEASURE_PEQ_CUTS_NEIGHBOUR_MAX_OCT) {
                surround += means[j];
                ++neighbours;
            }
        }
        if (neighbours < N60_MEASURE_PEQ_CUTS_MIN_NEIGHBOURS || i == 0 || i + 1 >= count || !isStable[i - 1] ||
            !isStable[i + 1])
            continue;
        const double bump = means[i] - surround / static_cast<double>(neighbours);
        if (!(bump >= rules->min_peak_deviation_db) || !(means[i] >= means[i - 1]) || !(means[i] >= means[i + 1])) continue;
        possible.push_back({centre, bump});
    }
    std::sort(possible.begin(), possible.end(), [](const Candidate &a, const Candidate &b) {
        if (a.deviation != b.deviation) return a.deviation > b.deviation;
        return a.frequency < b.frequency;
    });
    uint32_t taken = 0;
    for (const Candidate &candidate : possible) {
        if (taken >= rules->max_bands || taken >= capacity) break;
        bool separated = true;
        for (uint32_t k = 0; k < taken; ++k) {
            if (!(std::fabs(std::log2(cuts[k].frequency_hz / candidate.frequency)) >= N60_MEASURE_PEQ_CUTS_MIN_SEPARATION_OCT)) {
                separated = false;
                break;
            }
        }
        if (!separated) continue;
        cuts[taken].frequency_hz = candidate.frequency;
        cuts[taken].gain_db = -std::min(rules->max_cut_db, candidate.deviation * N60_MEASURE_PEQ_CUTS_CUT_FRACTION);
        cuts[taken].deviation_db = candidate.deviation;
        ++taken;
    }
    *cut_count = taken;
    return N60_MEASURE_OK;
}

int32_t n60_measure_music_at_seat(const double *programme, const double *seat, const double *reference,
                                  const double *seat_confidence, const double *reference_confidence, double seat_gain_db,
                                  double reference_gain_db, double *levels, double *mean_confidence,
                                  double *minimum_confidence) {
    if (programme == nullptr || seat == nullptr || reference == nullptr || seat_confidence == nullptr ||
        reference_confidence == nullptr || levels == nullptr || mean_confidence == nullptr || minimum_confidence == nullptr)
        return N60_MEASURE_ERR_ARGUMENT;
    for (uint32_t i = 0; i < N60_MEASURE_SII_BANDS; ++i)
        if (!std::isfinite(programme[i]) || !std::isfinite(seat[i]) || !std::isfinite(reference[i]))
            return N60_MEASURE_ERR_ARGUMENT;
    // A louder measurement of the seat than of the reference would overstate the seat; take the difference out.
    const double gain = (std::isfinite(seat_gain_db) && std::isfinite(reference_gain_db)) ? reference_gain_db - seat_gain_db : 0.0;
    double importance[N60_MEASURE_SII_BANDS];
    n60_measure_sii_importance(importance);
    double weighted = 0.0, weights = 0.0, minimum = 1.0;
    for (uint32_t i = 0; i < N60_MEASURE_SII_BANDS; ++i) {
        levels[i] = programme[i] + (seat[i] - reference[i]) + gain;
        const double c = reference_confidence[i] < seat_confidence[i] ? reference_confidence[i] : seat_confidence[i];
        weighted += importance[i] * c;
        weights += importance[i];
        minimum = c < minimum ? c : minimum;
    }
    *mean_confidence = weights > 0 ? weighted / weights : 0.0;
    *minimum_confidence = minimum;
    return N60_MEASURE_OK;
}

void n60_measure_target_shaping_db(double shelf_db, double tilt_db, const double *frequencies, uint64_t count, double *out) {
    if (frequencies == nullptr || out == nullptr) return;
    const double span = std::log2(N60_MEASURE_SHAPING_TILT_END_HZ / N60_MEASURE_SHAPING_TILT_PIVOT_HZ);
    for (uint64_t i = 0; i < count; ++i) {
        const double f = std::max(frequencies[i], 1.0);
        const double ratio = f / N60_MEASURE_SHAPING_SHELF_HZ;
        const double shelf = shelf_db / (1.0 + ratio * ratio);
        const double position = std::min(1.0, std::max(0.0, std::log2(f / N60_MEASURE_SHAPING_TILT_PIVOT_HZ) / span));
        out[i] = shelf + tilt_db * position;
    }
}

double n60_measure_gain_to_db(double gain) { return 20.0 * std::log10(gain); }

double n60_measure_band_mean_db(const double *frequencies, const double *a, const double *b, uint64_t count, double low_hz,
                                double high_hz) {
    if (frequencies == nullptr || a == nullptr) return 0.0;
    double sum = 0.0;
    uint64_t used = 0;
    for (uint64_t i = 0; i < count; ++i) {
        if (!(frequencies[i] >= low_hz && frequencies[i] <= high_hz)) continue;
        sum = b != nullptr ? sum + a[i] + b[i] : sum + a[i];
        ++used;
    }
    if (used == 0) return 0.0;
    return sum / static_cast<double>(b != nullptr ? 2 * used : used);
}

int32_t n60_measure_sum_db(const double *a, const double *b, double add_db, double subtract_db, uint64_t count, double *out) {
    if (a == nullptr || out == nullptr) return count == 0 ? 1 : 0;
    const double offset = add_db - subtract_db;
    int32_t finite = 1;
    for (uint64_t i = 0; i < count; ++i) {
        out[i] = (b != nullptr ? a[i] + b[i] : a[i]) + offset;
        if (!std::isfinite(out[i])) finite = 0;
    }
    return finite;
}

}  // extern "C"
