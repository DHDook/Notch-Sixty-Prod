// E37 S4a: device offset estimate from a two-input loopback capture (n60/measure.h v6, "Device offset").
//
// Offline (control or worker thread): allocates, deterministic, never throws across the C boundary. The arrival of each
// probe is n60_measure_find_arrival (FFT cross-correlation refined by an exact band-limited evaluation of it), so the
// difference of two arrivals on one capture clock is sub-sample. Median over the repeats (robust to one disturbed repeat);
// the spread is the range.
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <vector>

#include "n60/measure.h"

namespace {

constexpr double kGraphDelayLimitFrames = 4194304.0;  // N60_GRAPH_MAX_DELAY_FRAMES (n60/graph.h)
constexpr double kCrossLevelDb = -20.0;               // a second arrival this far below the first is crosstalk, not a cable

bool validParams(const n60_measure_offset_params *p) {
    return p != nullptr && std::isfinite(p->capture_rate) && p->capture_rate > 0 && std::isfinite(p->master_rate) &&
           p->master_rate > 0 && std::isfinite(p->min_peak_db) && std::isfinite(p->max_spread_master_frames) &&
           p->max_spread_master_frames >= 0 && std::isfinite(p->max_offset_master_frames) && p->max_offset_master_frames > 0;
}

double median(std::vector<double> v) {
    std::sort(v.begin(), v.end());
    const size_t n = v.size();
    return n % 2 == 1 ? v[n / 2] : 0.5 * (v[n / 2 - 1] + v[n / 2]);
}

struct Arrival {
    int32_t status = N60_MEASURE_ERR_TIMING_REFERENCE;
    double frames = 0.0;
    double peakDb = -300.0;
};

Arrival arrival(const float *tmpl, uint64_t tmplCount, const float *capture, uint64_t count, double rate, double minPeak) {
    n60_measure_arrival a{};
    Arrival out;
    out.status = n60_measure_find_arrival(tmpl, tmplCount, capture, count, rate, minPeak, &a);
    out.frames = a.arrival_frames;
    out.peakDb = a.peak_to_neighbourhood_db;
    return out;
}

// Mean square of `capture` over the template's span from `start` (clamped to the capture).
double spanEnergy(const float *capture, uint64_t count, double start, uint64_t span) {
    const uint64_t a = start <= 0 ? 0 : std::min<uint64_t>(count, static_cast<uint64_t>(start));
    const uint64_t b = std::min<uint64_t>(count, a + span);
    double sum = 0.0;
    for (uint64_t i = a; i < b; ++i) sum += static_cast<double>(capture[i]) * capture[i];
    return b > a ? sum / static_cast<double>(b - a) : 0.0;
}

}  // namespace

extern "C" {

void n60_measure_offset_chirp_defaults(double sample_rate, n60_measure_chirp_params *p) {
    if (p == nullptr) return;
    n60_measure_chirp_defaults(sample_rate, p);
    p->start_hz = 2000.0;
    p->end_hz = 18000.0;
    p->duration_seconds = 0.05;
    p->level_dbfs = -30.0;
    p->fade_seconds = 0.005;
}

void n60_measure_offset_defaults(double capture_rate, double master_rate, n60_measure_offset_params *p) {
    if (p == nullptr) return;
    *p = n60_measure_offset_params{};
    p->capture_rate = capture_rate;
    p->master_rate = master_rate;
    p->min_peak_db = 20.0;
    p->max_spread_master_frames = 0.25;
    p->max_offset_master_frames = kGraphDelayLimitFrames;
}

int32_t n60_measure_offset_estimate(const n60_measure_offset_params *p, const float *tmpl, uint64_t tmplCount,
                                    const float *inputA, const float *inputB, uint64_t framesPerRepeat, uint32_t repeats,
                                    n60_measure_offset_result *out) {
    if (!validParams(p) || tmpl == nullptr || inputA == nullptr || inputB == nullptr || out == nullptr ||
        repeats == 0 || repeats > N60_MEASURE_OFFSET_MAX_REPEATS || tmplCount < 2 || framesPerRepeat < tmplCount) {
        return N60_MEASURE_ERR_ARGUMENT;
    }
    *out = n60_measure_offset_result{};
    out->repeat_count = repeats;
    out->weakest_peak_db = 300.0;
    std::vector<double> diffs;
    bool weak = false;
    for (uint32_t r = 0; r < repeats; ++r) {
        const uint64_t at = static_cast<uint64_t>(r) * framesPerRepeat;
        const Arrival a = arrival(tmpl, tmplCount, inputA + at, framesPerRepeat, p->capture_rate, p->min_peak_db);
        const Arrival b = arrival(tmpl, tmplCount, inputB + at, framesPerRepeat, p->capture_rate, p->min_peak_db);
        if (a.status == N60_MEASURE_ERR_ALLOC || b.status == N60_MEASURE_ERR_ALLOC) return N60_MEASURE_ERR_ALLOC;
        if (a.status == N60_MEASURE_ERR_ARGUMENT || b.status == N60_MEASURE_ERR_ARGUMENT ||
            a.status == N60_MEASURE_ERR_SIZE || b.status == N60_MEASURE_ERR_SIZE)
            return a.status != N60_MEASURE_OK ? a.status : b.status;
        out->weakest_peak_db = std::min(out->weakest_peak_db, std::min(a.peakDb, b.peakDb));
        weak = weak || a.status != N60_MEASURE_OK || b.status != N60_MEASURE_OK;
        const double d = (b.frames - a.frames) / p->capture_rate;
        out->difference_seconds[r] = d;
        diffs.push_back(d);
    }
    const auto [lo, hi] = std::minmax_element(diffs.begin(), diffs.end());
    out->offset_seconds = median(diffs);
    out->offset_master_frames = out->offset_seconds * p->master_rate;
    out->spread_master_frames = (*hi - *lo) * p->master_rate;
    if (weak) return N60_MEASURE_ERR_OFFSET_WEAK;
    if (out->spread_master_frames > p->max_spread_master_frames) return N60_MEASURE_ERR_OFFSET_SPREAD;
    if (std::fabs(out->offset_master_frames) > p->max_offset_master_frames) return N60_MEASURE_ERR_OFFSET_LIMIT;
    return N60_MEASURE_OK;
}

int32_t n60_measure_offset_check_cable(const n60_measure_offset_params *p, const float *tmpl, uint64_t tmplCount,
                                       const float *inputA, const float *inputB, uint64_t frames, uint32_t expected,
                                       n60_measure_offset_cable *out) {
    if (!validParams(p) || tmpl == nullptr || inputA == nullptr || inputB == nullptr || out == nullptr || expected > 1 ||
        tmplCount < 2 || frames < tmplCount) {
        return N60_MEASURE_ERR_ARGUMENT;
    }
    *out = n60_measure_offset_cable{};
    const Arrival a = arrival(tmpl, tmplCount, inputA, frames, p->capture_rate, p->min_peak_db);
    const Arrival b = arrival(tmpl, tmplCount, inputB, frames, p->capture_rate, p->min_peak_db);
    if (a.status == N60_MEASURE_ERR_ALLOC || b.status == N60_MEASURE_ERR_ALLOC) return N60_MEASURE_ERR_ALLOC;
    out->peak_db_a = a.peakDb;
    out->peak_db_b = b.peakDb;
    bool onA = a.status == N60_MEASURE_OK, onB = b.status == N60_MEASURE_OK;
    if (onA && onB) {
        // Both correlate: the weaker one is crosstalk unless its level is within kCrossLevelDb of the stronger.
        const double ea = spanEnergy(inputA, frames, a.frames, tmplCount);
        const double eb = spanEnergy(inputB, frames, b.frames, tmplCount);
        const double ratioDb = 10.0 * std::log10((std::min(ea, eb) + 1e-300) / (std::max(ea, eb) + 1e-300));
        if (ratioDb < kCrossLevelDb) {
            if (ea >= eb) onB = false;
            else onA = false;
        }
    }
    out->arrived_on = onA && onB ? 2u : onA ? 0u : onB ? 1u : 3u;
    if (!onA && !onB) return N60_MEASURE_ERR_OFFSET_WEAK;
    if (out->arrived_on != expected) return N60_MEASURE_ERR_OFFSET_WRONG_INPUT;
    return N60_MEASURE_OK;
}

}  // extern "C"
