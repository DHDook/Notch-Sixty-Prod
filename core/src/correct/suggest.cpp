// Crossover frequency suggestions (E38 S11, design note I5; n60/correct.h section 10).
//
// Offline only: control or worker thread, allocates freely, never called from an audio callback.
// Double precision, fixed summation order, no threads and no randomness, so two runs give identical bits.
//
// Derivation. Mains and subwoofers: each candidate crossover is scored by the joint bass optimiser (section 5)
// over one fixed fit band, so candidates are compared on the same seats and frequencies; the score adds the
// optimiser's two reported figures (RMS deviation from the target and seat-to-seat spread, owner Q19: equal
// weight). The range comes from where each source stops being usable: a -6 dB point of the seat-averaged,
// third-octave smoothed level against the source's own passband median, held for a third of an octave so a
// single room null is not read as a roll-off, kept half an octave away from the crossover (sqrt 2) so the
// crossover's own slope dominates the source's. Multi-way: two drivers with an ideal crossover of the boundary's
// family and order sum in power to |LP|^2 L + |HP|^2 U (each way normalised to its passband); the flatter that sum
// over the overlap (+-1 octave around fc), the less the crossover depends on the drivers' own roll-offs. The
// margins keep the drivers' roll-offs one (4th order), 1.5 (2nd, 3rd) or 2 (1st) octaves outside fc, since a
// shallower slope leaves more of each driver's out-of-band response in the sum.
#include <algorithm>
#include <cmath>
#include <complex>
#include <cstddef>
#include <cstring>
#include <vector>

#include "bass_internal.hpp"
#include "common.hpp"
#include "n60/measure.h"
#include "n60/xover.h"

namespace {

using namespace n60::correct;
using Complex = std::complex<double>;

constexpr uint32_t kGrid = N60_CORRECT_GRID_POINTS;
constexpr uint32_t kLattice = 4;           // grid points per 1/12 octave (48 per octave)
constexpr int kThirdOctavePoints = 16;     // a third of an octave on the grid
constexpr int kSmoothHalfWidth = 8;        // third-octave smoothing (+-1/6 octave)
constexpr double kSqrt2 = 1.4142135623730951;

uint32_t gridIndexDown(double hz) {
    return static_cast<uint32_t>(std::min<double>(kGrid - 1, std::max(0.0, std::floor(gridPosition(hz) + 1e-9))));
}
uint32_t gridIndexUp(double hz) {
    return static_cast<uint32_t>(std::min<double>(kGrid - 1, std::max(0.0, std::ceil(gridPosition(hz) - 1e-9))));
}

double median(std::vector<double> v) {
    if (v.empty()) return 0.0;
    std::sort(v.begin(), v.end());
    const size_t n = v.size();
    return (n % 2 == 1) ? v[n / 2] : 0.5 * (v[n / 2 - 1] + v[n / 2]);
}

// Candidate crossovers in [lo, hi]: the 1/12-octave lattice (grid indices that are multiples of 4, so 80 Hz is
// one), else the range's geometric centre.
void latticeCandidates(double lo, double hi, std::vector<double> &out) {
    out.clear();
    for (uint32_t g = 0; g < kGrid; g += kLattice) {
        const double f = gridFrequency(g);
        if (f >= lo * (1.0 - 1e-12) && f <= hi * (1.0 + 1e-12)) out.push_back(f);
    }
    if (out.empty() && lo <= hi) out.push_back(std::sqrt(lo * hi));
    if (out.size() > N60_CORRECT_SUGGEST_MAX_CANDIDATES) out.resize(N60_CORRECT_SUGGEST_MAX_CANDIDATES);
}

// Power-domain smoothing over +-kSmoothHalfWidth grid points, only over points that have data (NaN = none).
void smoothDb(const std::vector<double> &db, std::vector<double> &out) {
    out.assign(kGrid, std::nan(""));
    for (uint32_t g = 0; g < kGrid; ++g) {
        if (std::isnan(db[g])) continue;
        double sum = 0.0, count = 0.0;
        for (int j = -kSmoothHalfWidth; j <= kSmoothHalfWidth; ++j) {
            const int64_t at = static_cast<int64_t>(g) + j;
            if (at < 0 || at >= static_cast<int64_t>(kGrid) || std::isnan(db[static_cast<size_t>(at)])) continue;
            sum += std::pow(10.0, db[static_cast<size_t>(at)] / 10.0);
            count += 1.0;
        }
        out[g] = 10.0 * std::log10(std::max(sum / count, 1e-30));
    }
}

// ---- mains / subwoofers --------------------------------------------------------------------------

// Seat-power-averaged level (dB) of every channel with `role`, smoothed a third of an octave.
std::vector<double> roleLevel(const n60_correct_problem *problem, const n60_correct_bass_params *params,
                              const std::vector<std::vector<Complex>> &spectra, uint32_t role) {
    const uint32_t N = problem->channel_count, K = problem->seat_count;
    std::vector<double> power(kGrid, 0.0);
    double weightSum = 0.0;
    for (uint32_t n = 0; n < N; ++n) {
        if (params->channels[n].role != role) continue;
        for (uint32_t k = 0; k < K; ++k) {
            const double w = problem->irs[k].weight;
            const std::vector<Complex> &spectrum = spectra[static_cast<size_t>(n) * K + k];
            for (uint32_t g = 0; g < kGrid; ++g) power[g] += w * std::norm(spectrum[g]);
            weightSum += w;
        }
    }
    for (uint32_t g = 0; g < kGrid; ++g) power[g] /= weightSum;
    smoothPower(power, kSmoothHalfWidth);
    std::vector<double> db(kGrid);
    for (uint32_t g = 0; g < kGrid; ++g) db[g] = 10.0 * std::log10(std::max(power[g], 1e-30));
    return db;
}

double medianOver(const std::vector<double> &db, double lowHz, double highHz) {
    std::vector<double> values;
    for (uint32_t g = gridIndexUp(lowHz); g <= gridIndexDown(highHz); ++g) values.push_back(db[g]);
    return median(values);
}

// f_m: the highest grid point at or below 200 Hz whose third of an octave below (itself included) is all more than
// 6 dB under the 200 Hz .. 1 kHz median. 0 when none.
double mainsLimit(const std::vector<double> &db) {
    const double threshold = medianOver(db, 200.0, 1000.0) - 6.0;
    for (int64_t g = gridIndexDown(200.0); g >= kThirdOctavePoints; --g) {
        bool under = true;
        for (int64_t j = g - kThirdOctavePoints; j <= g && under; ++j) under = db[static_cast<size_t>(j)] < threshold;
        if (under) return gridFrequency(static_cast<uint32_t>(g));
    }
    return 0.0;
}

// f_s: the lowest grid point at or above 40 Hz whose third of an octave above is all more than 6 dB under the
// 30 .. 80 Hz median. 0 when none.
double subLimit(const std::vector<double> &db) {
    const double threshold = medianOver(db, 30.0, 80.0) - 6.0;
    for (uint32_t g = gridIndexUp(40.0); g + kThirdOctavePoints < kGrid; ++g) {
        bool under = true;
        for (uint32_t j = g; j <= g + kThirdOctavePoints && under; ++j) under = db[j] < threshold;
        if (under) return gridFrequency(g);
    }
    return 0.0;
}

struct Scorer {
    const n60_correct_problem *problem;
    n60_correct_bass_params params;  // a full v11 copy of the caller's
    const std::vector<std::vector<Complex>> *spectra;
    std::vector<double> storage;
    std::vector<n60_correct_design_grid> grids;

    int32_t score(double crossoverHz, n60_correct_suggest_candidate &out) {
        n60_correct_bass_params q = params;
        q.crossover_hz = crossoverHz;
        q.fit_low_hz = N60_CORRECT_SUGGEST_FIT_LOW_HZ;
        q.fit_high_hz = N60_CORRECT_SUGGEST_FIT_HIGH_HZ;
        q.fir_high_hz = std::max(2.0 * crossoverHz, static_cast<double>(N60_CORRECT_SUGGEST_FIT_HIGH_HZ));
        n60_correct_bass_report report{};
        const int32_t status = bassOptimise(problem, &q, spectra, grids.data(), &report, nullptr, nullptr);
        if (status != N60_CORRECT_OK) return status;
        out.crossover_hz = crossoverHz;
        out.flatness_db = report.target_rms_after_db;
        out.spread_db = report.seat_std_after_db;
        out.score_db = report.target_rms_after_db + report.seat_std_after_db;
        return std::isfinite(out.score_db) ? N60_CORRECT_OK : N60_CORRECT_ERR_NONFINITE;
    }
};

// ---- multi-way -------------------------------------------------------------------------------------

// Value of a curve at hz by log-frequency interpolation; NaN outside it or next to a no-data point.
double curveAt(const double *frequencies, const double *values, uint32_t count, double hz) {
    if (count < 2 || hz < frequencies[0] || hz > frequencies[count - 1]) return std::nan("");
    uint32_t i = 0;
    while (i + 2 < count && frequencies[i + 1] < hz) ++i;
    const double a = values[i], b = values[i + 1];
    if (a <= N60_MEASURE_NO_DATA_DB + 1.0 || b <= N60_MEASURE_NO_DATA_DB + 1.0) return std::nan("");
    const double span = std::log(frequencies[i + 1] / frequencies[i]);
    const double t = span > 0.0 ? std::log(hz / frequencies[i]) / span : 0.0;
    return a + std::clamp(t, 0.0, 1.0) * (b - a);
}

bool ascendingFinite(const double *f, const double *v, uint32_t count) {
    if (f == nullptr || v == nullptr) return false;
    for (uint32_t i = 0; i < count; ++i) {
        if (!std::isfinite(f[i]) || !std::isfinite(v[i]) || !(f[i] > 0.0)) return false;
        if (i > 0 && !(f[i] > f[i - 1])) return false;
    }
    return true;
}

struct Way {
    std::vector<double> smoothed;  // dB on the grid, NaN without data
    std::vector<double> thd;       // dB on the grid, NaN without data
    double median = 0, low = 0, high = 0, safe = 0;
    bool usable = false;
};

bool buildWay(const n60_correct_way_response &r, Way &way) {
    if (r.points < 2 || !ascendingFinite(r.frequencies_hz, r.level_db, r.points)) return false;
    const bool far = r.far_points > 0 && r.merge_hz > 0.0;
    if (far && (r.far_points < 2 || !ascendingFinite(r.far_frequencies_hz, r.far_level_db, r.far_points) || !std::isfinite(r.merge_hz))) {
        return false;
    }
    if (!std::isfinite(r.lowest_safe_hz) || r.lowest_safe_hz < 0.0) return false;
    if (r.harmonic_points > 0) {
        if (r.harmonic_points < 2 || r.harmonic_frequencies_hz == nullptr) return false;
        for (int h = 0; h < 4; ++h) {
            if (r.harmonic_db[h] != nullptr && !ascendingFinite(r.harmonic_frequencies_hz, r.harmonic_db[h], r.harmonic_points)) return false;
        }
    }
    double offset = 0.0;
    if (far) {
        const double nearAt = curveAt(r.frequencies_hz, r.level_db, r.points, r.merge_hz);
        const double farAt = curveAt(r.far_frequencies_hz, r.far_level_db, r.far_points, r.merge_hz);
        if (std::isnan(nearAt) || std::isnan(farAt)) return false;
        offset = nearAt - farAt;
    }
    std::vector<double> level(kGrid);
    for (uint32_t g = 0; g < kGrid; ++g) {
        const double f = gridFrequency(g);
        level[g] = far && f > r.merge_hz ? curveAt(r.far_frequencies_hz, r.far_level_db, r.far_points, f) + offset
                                         : curveAt(r.frequencies_hz, r.level_db, r.points, f);
    }
    smoothDb(level, way.smoothed);
    way.safe = r.lowest_safe_hz;
    way.thd.assign(kGrid, std::nan(""));
    if (r.harmonic_points > 0) {
        for (uint32_t g = 0; g < kGrid; ++g) {
            double power = 0.0;
            bool any = false;
            for (int h = 0; h < 4; ++h) {
                if (r.harmonic_db[h] == nullptr) continue;
                const double v = curveAt(r.harmonic_frequencies_hz, r.harmonic_db[h], r.harmonic_points, gridFrequency(g));
                if (std::isnan(v)) continue;
                power += std::pow(10.0, v / 10.0);
                any = true;
            }
            if (any) way.thd[g] = 10.0 * std::log10(std::max(power, 1e-30));
        }
    }
    // Passband: points within 20 dB of the smoothed maximum; usable: the longest run within 6 dB of their median.
    double peak = -1e300;
    for (double v : way.smoothed) if (!std::isnan(v)) peak = std::max(peak, v);
    std::vector<double> passband;
    for (double v : way.smoothed) if (!std::isnan(v) && v >= peak - 20.0) passband.push_back(v);
    if (passband.empty()) return true;
    way.median = median(passband);
    uint32_t bestStart = 0, bestLength = 0, start = 0, length = 0;
    for (uint32_t g = 0; g < kGrid; ++g) {
        const double v = way.smoothed[g];
        if (!std::isnan(v) && std::fabs(v - way.median) <= 6.0) {
            if (length == 0) start = g;
            ++length;
            if (length > bestLength) { bestLength = length; bestStart = start; }
        } else {
            length = 0;
        }
    }
    if (bestLength >= kLattice) {
        way.usable = true;
        way.low = gridFrequency(bestStart);
        way.high = gridFrequency(bestStart + bestLength - 1);
    }
    return true;
}

// |H|^2 of an analogue prototype split at s = j f / fc (high-pass: the s -> 1/s image).
double branchPower(const n60_xover_prototype &proto, bool highPass, double hz, double fc) {
    return std::norm(prototypeResponse(proto, highPass, hz, fc));
}

// Flatness and distortion penalty of one boundary candidate; false when the ways share fewer than 4 points.
bool scoreBoundary(const Way &lower, const Way &upper, const n60_xover_prototype &proto, double fc,
                   n60_correct_suggest_candidate &out, bool &distortionData) {
    std::vector<double> sum;
    for (uint32_t g = gridIndexUp(fc / 2.0); g <= gridIndexDown(2.0 * fc); ++g) {
        if (std::isnan(lower.smoothed[g]) || std::isnan(upper.smoothed[g])) continue;
        const double f = gridFrequency(g);
        const double p = branchPower(proto, false, f, fc) * std::pow(10.0, (lower.smoothed[g] - lower.median) / 10.0) +
                         branchPower(proto, true, f, fc) * std::pow(10.0, (upper.smoothed[g] - upper.median) / 10.0);
        sum.push_back(10.0 * std::log10(std::max(p, 1e-30)));
    }
    if (sum.size() < kLattice) return false;
    double mean = 0.0;
    for (double v : sum) mean += v;
    mean /= static_cast<double>(sum.size());
    double var = 0.0;
    for (double v : sum) var += (v - mean) * (v - mean);
    const double flatness = std::sqrt(var / static_cast<double>(sum.size()));
    double penalty = 0.0, count = 0.0;
    for (uint32_t g = gridIndexUp(fc / kSqrt2); g <= gridIndexDown(2.0 * fc); ++g) {
        if (std::isnan(upper.thd[g])) continue;
        penalty += std::max(0.0, upper.thd[g] - N60_CORRECT_SUGGEST_DISTORTION_LIMIT_DB);
        count += 1.0;
    }
    distortionData = count > 0.0;
    if (distortionData) penalty /= count;
    out.crossover_hz = fc;
    out.flatness_db = flatness;
    out.spread_db = penalty;
    out.score_db = flatness + penalty;
    return true;
}

double marginOctaves(uint32_t order) { return order <= 1 ? 2.0 : (order <= 3 ? 1.5 : 1.0); }

}  // namespace

extern "C" {

int32_t n60_correct_bass_suggest(const n60_correct_problem *problem, const n60_correct_bass_params *params,
                                 n60_correct_bass_suggestion *suggestion) {
    if (problem == nullptr || params == nullptr || suggestion == nullptr) return N60_CORRECT_ERR_ARGUMENT;
    *suggestion = n60_correct_bass_suggestion{};
    if (params->struct_size < offsetof(n60_correct_bass_params, crossover_family)) return N60_CORRECT_ERR_ARGUMENT;
    // A full v11 copy. A v10-sized struct also copies its 4 tail-padding bytes into crossover_family; crossover_order
    // stays 0, so the family is ignored (LR4), as the optimiser does for a v10 caller.
    n60_correct_bass_params full{};
    std::memcpy(&full, params, std::min<size_t>(params->struct_size, sizeof(n60_correct_bass_params)));
    full.struct_size = sizeof(n60_correct_bass_params);
    // Validate once with the optimiser's own checks, at a crossover and fit band every candidate shares in kind.
    n60_correct_bass_params probe = full;
    probe.crossover_hz = 80.0;
    probe.fit_low_hz = N60_CORRECT_SUGGEST_FIT_LOW_HZ;
    probe.fit_high_hz = N60_CORRECT_SUGGEST_FIT_HIGH_HZ;
    probe.fir_high_hz = N60_CORRECT_SUGGEST_FIT_HIGH_HZ;
    if (const int32_t status = bassValidate(problem, &probe); status != N60_CORRECT_OK) return status;
    bool hasMain = false, hasSub = false;
    for (uint32_t n = 0; n < problem->channel_count; ++n) {
        hasMain = hasMain || params->channels[n].role == N60_CORRECT_BASS_ROLE_MAIN;
        hasSub = hasSub || params->channels[n].role == N60_CORRECT_BASS_ROLE_SUB;
    }
    if (!hasMain || !hasSub) return N60_CORRECT_ERR_ARGUMENT;

    Scorer scorer;
    scorer.problem = problem;
    scorer.params = full;
    std::vector<std::vector<Complex>> spectra;
    if (!bassSpectra(problem, params->ir_seconds, spectra)) return N60_CORRECT_ERR_ALLOC;
    for (const auto &spectrum : spectra) {
        for (const Complex &v : spectrum) if (!std::isfinite(v.real()) || !std::isfinite(v.imag())) return N60_CORRECT_ERR_NONFINITE;
    }
    scorer.spectra = &spectra;
    scorer.storage.assign(static_cast<size_t>(problem->channel_count) * kGrid * 2, 0.0);
    scorer.grids.assign(problem->channel_count, n60_correct_design_grid{});
    for (uint32_t n = 0; n < problem->channel_count; ++n) {
        scorer.grids[n].correction_db = scorer.storage.data() + static_cast<size_t>(n) * kGrid * 2;
        scorer.grids[n].correction_phase_rad = scorer.grids[n].correction_db + kGrid;
    }

    n60_correct_bass_suggestion out{};
    out.mains_limit_hz = mainsLimit(roleLevel(problem, params, spectra, N60_CORRECT_BASS_ROLE_MAIN));
    out.sub_limit_hz = subLimit(roleLevel(problem, params, spectra, N60_CORRECT_BASS_ROLE_SUB));
    const double mainsLow = out.mains_limit_hz * kSqrt2;
    const double subHigh = out.sub_limit_hz > 0.0 ? out.sub_limit_hz / kSqrt2 : N60_CORRECT_SUGGEST_CAP_HZ;
    out.range_low_hz = std::max(mainsLow, static_cast<double>(N60_CORRECT_SUGGEST_FLOOR_HZ));
    out.range_high_hz = std::min(static_cast<double>(N60_CORRECT_SUGGEST_CAP_HZ), subHigh);
    if (out.range_low_hz > out.range_high_hz) {
        out.reason = mainsLow > N60_CORRECT_SUGGEST_CAP_HZ ? N60_CORRECT_SUGGEST_MAINS_HIGH
                   : subHigh < N60_CORRECT_SUGGEST_FLOOR_HZ ? N60_CORRECT_SUGGEST_SUB_LOW
                                                            : N60_CORRECT_SUGGEST_NO_OVERLAP;
    } else {
        std::vector<double> candidates;
        latticeCandidates(out.range_low_hz, out.range_high_hz, candidates);
        for (double fc : candidates) {
            const int32_t status = scorer.score(fc, out.candidates[out.candidate_count]);
            if (status != N60_CORRECT_OK) return status;
            ++out.candidate_count;
        }
        uint32_t best = 0;
        for (uint32_t i = 1; i < out.candidate_count; ++i) {
            if (out.candidates[i].score_db < out.candidates[best].score_db) best = i;
        }
        const double limit = out.candidates[best].score_db + N60_CORRECT_SUGGEST_TIE_DB;
        uint32_t chosen = best;
        double distance = 1e300;
        for (uint32_t i = 0; i < out.candidate_count; ++i) {
            if (out.candidates[i].score_db > limit) continue;
            const double d = std::fabs(std::log2(out.candidates[i].crossover_hz / 80.0));
            if (d < distance - 1e-12) { distance = d; chosen = i; }
        }
        out.best_index = chosen;
        out.suggested_hz = out.candidates[chosen].crossover_hz;
        out.suggested_score_db = out.candidates[chosen].score_db;
    }
    out.current_hz = params->crossover_hz;
    if (std::isfinite(params->crossover_hz) && params->crossover_hz >= 20.0 && params->crossover_hz <= 500.0) {
        n60_correct_suggest_candidate current{};
        const int32_t status = scorer.score(params->crossover_hz, current);
        if (status != N60_CORRECT_OK) return status;
        out.current_scored = 1;
        out.current_score_db = current.score_db;
    }
    *suggestion = out;
    return N60_CORRECT_OK;
}

void n60_correct_way_defaults(const n60_correct_way_response *ways, uint32_t way_count, n60_correct_way_params *params) {
    if (params == nullptr) return;
    *params = n60_correct_way_params{};
    params->struct_size = sizeof(n60_correct_way_params);
    params->way_count = way_count;
    params->ways = ways;
    for (uint32_t i = 0; i + 1 < N60_CORRECT_MAX_WAYS; ++i) {
        params->family[i] = N60_XOVER_FAMILY_LINKWITZ_RILEY;
        params->order[i] = 4;
    }
}

int32_t n60_correct_way_suggest(const n60_correct_way_params *params, n60_correct_way_suggestion *suggestion) {
    if (params == nullptr || suggestion == nullptr) return N60_CORRECT_ERR_ARGUMENT;
    *suggestion = n60_correct_way_suggestion{};
    if (params->struct_size < sizeof(n60_correct_way_params) || params->ways == nullptr || params->way_count < 2 ||
        params->way_count > N60_CORRECT_MAX_WAYS) {
        return N60_CORRECT_ERR_ARGUMENT;
    }
    const uint32_t W = params->way_count;
    n60_xover_prototype protos[N60_CORRECT_MAX_WAYS - 1];
    for (uint32_t b = 0; b + 1 < W; ++b) {
        if (n60_xover_prototype_design(params->family[b], params->order[b], &protos[b]) != N60_XOVER_OK) return N60_CORRECT_ERR_ARGUMENT;
    }
    std::vector<Way> ways(W);
    for (uint32_t i = 0; i < W; ++i) {
        if (!buildWay(params->ways[i], ways[i])) return N60_CORRECT_ERR_ARGUMENT;
    }
    n60_correct_way_suggestion out{};
    out.way_count = W;
    for (uint32_t i = 0; i < W; ++i) {
        out.usable_low_hz[i] = ways[i].usable ? ways[i].low : 0.0;
        out.usable_high_hz[i] = ways[i].usable ? ways[i].high : 0.0;
        out.passband_db[i] = ways[i].median;
    }
    for (uint32_t b = 0; b + 1 < W; ++b) {
        n60_correct_way_boundary &bd = out.boundaries[b];
        const Way &lower = ways[b], &upper = ways[b + 1];
        if (!lower.usable || !upper.usable) {
            bd.reason = N60_CORRECT_SUGGEST_NO_BAND;
            continue;
        }
        const double margin = std::exp2(marginOctaves(params->order[b]));
        const double fromBand = upper.low * margin;
        bd.range_low_hz = std::max(fromBand, upper.safe);
        bd.range_high_hz = lower.high / margin;
        if (bd.range_low_hz > bd.range_high_hz) {
            bd.reason = upper.safe > bd.range_high_hz && fromBand <= bd.range_high_hz ? N60_CORRECT_SUGGEST_SAFE_FLOOR
                                                                                      : N60_CORRECT_SUGGEST_NO_OVERLAP;
            continue;
        }
        std::vector<double> candidates;
        latticeCandidates(bd.range_low_hz, bd.range_high_hz, candidates);
        std::vector<uint8_t> hasData;
        for (double fc : candidates) {
            bool data = false;
            if (scoreBoundary(lower, upper, protos[b], fc, bd.candidates[bd.candidate_count], data)) {
                hasData.push_back(data ? 1 : 0);
                ++bd.candidate_count;
            }
        }
        if (bd.candidate_count == 0) {
            bd.reason = N60_CORRECT_SUGGEST_NO_OVERLAP;
            continue;
        }
        uint32_t best = 0;
        for (uint32_t i = 1; i < bd.candidate_count; ++i) {
            if (bd.candidates[i].score_db < bd.candidates[best].score_db) best = i;
        }
        // Ties go to the higher frequency: the candidates ascend, so the last one within the tie wins.
        const double limit = bd.candidates[best].score_db + N60_CORRECT_SUGGEST_TIE_DB;
        uint32_t chosen = best;
        for (uint32_t i = 0; i < bd.candidate_count; ++i) if (bd.candidates[i].score_db <= limit) chosen = i;
        bd.best_index = chosen;
        bd.suggested_hz = bd.candidates[chosen].crossover_hz;
        bd.suggested_score_db = bd.candidates[chosen].score_db;
        bd.distortion_data = hasData[chosen];
    }
    *suggestion = out;
    return N60_CORRECT_OK;
}

}  // extern "C"
