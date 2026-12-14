// E21 S16: behavioural harness for the adaptive target generator (n60/correct.h section 7b), through the C ABI at the eight
// standard device rates. References are closed forms written here from the documented rules; nothing is shared with the
// implementation. The response grid runs from 20 Hz to the device Nyquist in twelfths of an octave.
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <vector>

#include "n60/correct.h"

static int failures = 0;
#define CHECK(cond, ...) do { if (!(cond)) { std::fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
    std::fprintf(stderr, __VA_ARGS__); std::fputc('\n', stderr); failures++; } } while (0)

static const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};

static std::vector<double> gridFor(double rate) {
    std::vector<double> f;
    for (int i = 0;; ++i) {
        const double hz = 20.0 * std::exp2(i / 12.0);
        if (hz > rate * 0.5) break;
        f.push_back(hz);
    }
    return f;
}

static n60_correct_target_sample goodSample(const std::vector<double> &f, const std::vector<double> &db, double weight) {
    n60_correct_target_sample s{};
    s.frequency_hz = f.data();
    s.magnitude_db = db.data();
    s.count = static_cast<uint32_t>(f.size());
    s.weight = weight;
    s.sweep_complete = 1;
    s.has_snr = 1;
    s.snr_db = 50.0;
    s.has_direct_arrival = 1;
    return s;
}

static n60_correct_intelligent_params paramsFor(uint32_t preference, double boost, double cut) {
    n60_correct_intelligent_params p{};
    p.struct_size = sizeof p;
    p.preference = preference;
    p.correction_low_hz = 20.0;
    p.correction_high_hz = 20000.0;
    p.maximum_boost_db = boost;
    p.maximum_cut_db = cut;
    return p;
}

static double desired(double hz, double bass, double treble) {
    if (hz <= 80.0) return bass;
    if (hz < 300.0) return bass * (1.0 - std::min(std::max(std::log(hz / 80.0) / std::log(300.0 / 80.0), 0.0), 1.0));
    if (hz <= 1000.0) return 0.0;
    return treble * std::min(std::max(std::log(hz / 1000.0) / std::log(20.0), 0.0), 1.0);
}

static void testFlatNeutral(double rate) {
    const auto f = gridFor(rate);
    const std::vector<double> flat(f.size(), 0.0);
    const n60_correct_target_sample sample = goodSample(f, flat, 1.0);
    const auto p = paramsFor(N60_CORRECT_TARGET_NEUTRAL, 6.0, 12.0);
    n60_correct_intelligent_out o{};
    CHECK(n60_correct_intelligent_target(&p, &sample, 1, f.data(), flat.data(), f.data(), flat.data(),
                                         static_cast<uint32_t>(f.size()), &o) == N60_CORRECT_OK, "ok at %.0f", rate);
    // Evidence 0.55 + 0.35 + 0.10 = 1, one sample factor 0.85, no spread.
    const double confidence = 0.85;
    CHECK(std::fabs(o.confidence - confidence) < 1e-12, "confidence %.12f at %.0f", o.confidence, rate);
    const double aggressiveness = 0.45 + 0.55 * confidence;
    const double bass = 2.0 * 0.75 * aggressiveness;
    const double treble = -1.0 + ((-2.5 * 0.7 + -1.0 * 0.3) + 1.0) * aggressiveness;
    CHECK(std::fabs(o.bass_shelf_db - bass) < 1e-12, "shelf %.12f vs %.12f at %.0f", o.bass_shelf_db, bass, rate);
    CHECK(std::fabs(o.treble_at_20k_db - treble) < 1e-12, "treble %.12f vs %.12f", o.treble_at_20k_db, treble);
    CHECK(o.flags == 0 && o.reference_level_db == 0.0 && o.mean_spatial_deviation_db == 0.0, "flags %u", o.flags);
    CHECK(o.anchor_count == 9 && o.first_kept == 0 && o.last_kept == 8, "anchors %u", o.anchor_count);
    const double want[] = {20, 40, 80, 200, 300, 1000, 4000, 10000, 20000};
    for (uint32_t i = 0; i < 9; ++i) {
        CHECK(o.anchor_hz[i] == want[i], "anchor %u = %g", i, o.anchor_hz[i]);
        CHECK(std::fabs(o.desired_db[i] - desired(want[i], bass, treble)) < 1e-12, "desired %u", i);
        CHECK(o.feasible_db[i] == o.desired_db[i] && o.clamped[i] == 0, "unclamped %u", i);
    }
    // The same evidence as the aggregate (samples define it) gives the same answer.
    auto q = p;
    q.samples_define_aggregate = 1;
    n60_correct_intelligent_out o2{};
    CHECK(n60_correct_intelligent_target(&q, &sample, 1, nullptr, nullptr, nullptr, nullptr, 0, &o2) == N60_CORRECT_OK, "sample path");
    CHECK(o2.bass_shelf_db == o.bass_shelf_db && o2.treble_at_20k_db == o.treble_at_20k_db, "paths agree");
}

static void testSpreadAndFallback(double rate) {
    const auto f = gridFor(rate);
    const std::vector<double> up(f.size(), 4.0), down(f.size(), -4.0);
    const n60_correct_target_sample two[] = {goodSample(f, up, 1.0), goodSample(f, down, 1.0)};
    auto p = paramsFor(N60_CORRECT_TARGET_WARM, 6.0, 12.0);
    p.samples_define_aggregate = 1;
    n60_correct_intelligent_out o{};
    CHECK(n60_correct_intelligent_target(&p, two, 2, nullptr, nullptr, nullptr, nullptr, 0, &o) == N60_CORRECT_OK, "spread");
    CHECK(std::fabs(o.mean_spatial_deviation_db - 4.0) < 1e-12, "deviation %.12f", o.mean_spatial_deviation_db);
    CHECK((o.flags & N60_CORRECT_TARGET_FLAG_HIGH_VARIANCE) != 0, "variance flag");
    CHECK(std::fabs(o.reference_level_db) < 1e-12, "reference of the mean");
    // A clipped capture has no evidence: confidence 0, the fallback flag, the warm shelf floor needs confidence 0.6.
    n60_correct_target_sample bad = goodSample(f, up, 1.0);
    bad.clipped = 1;
    n60_correct_intelligent_out o2{};
    CHECK(n60_correct_intelligent_target(&p, &bad, 1, nullptr, nullptr, nullptr, nullptr, 0, &o2) == N60_CORRECT_OK, "clipped");
    CHECK(o2.confidence == 0.0 && (o2.flags & N60_CORRECT_TARGET_FLAG_LOW_CONFIDENCE) != 0, "fallback");
}

static void testLimits(double rate) {
    const auto f = gridFor(rate);
    // A response 20 dB down below 100 Hz: with no boost allowed the shelf cannot be reached there, so the low anchors clamp
    // to the measured level and the boundary moves inward until the first kept anchor is bounded.
    std::vector<double> rolled(f.size(), 0.0);
    for (size_t i = 0; i < f.size(); ++i) if (f[i] < 100.0) rolled[i] = -20.0;
    const n60_correct_target_sample sample = goodSample(f, rolled, 1.0);
    auto p = paramsFor(N60_CORRECT_TARGET_NEUTRAL, 0.0, 12.0);
    p.samples_define_aggregate = 1;
    n60_correct_intelligent_out o{};
    CHECK(n60_correct_intelligent_target(&p, &sample, 1, nullptr, nullptr, nullptr, nullptr, 0, &o) == N60_CORRECT_OK, "limits");
    CHECK(o.clamped[0] == 1 && o.feasible_db[0] <= o.desired_db[0], "low anchor clamped");
    CHECK(o.low_boundary_moves >= 1 && o.first_kept == o.low_boundary_moves, "boundary moved %u", o.low_boundary_moves);
    CHECK(o.maximum_boost_db <= 1e-9, "no boost requested");
    CHECK(o.effective_low_hz == o.anchor_hz[o.first_kept], "effective low");
}

int main() {
    for (double rate : kRates) {
        testFlatNeutral(rate);
        testSpreadAndFallback(rate);
        testLimits(rate);
    }
    // Errors.
    const auto f = gridFor(48000);
    const std::vector<double> flat(f.size(), 0.0);
    const n60_correct_target_sample sample = goodSample(f, flat, 1.0);
    auto p = paramsFor(N60_CORRECT_TARGET_NEUTRAL, 6.0, 12.0);
    n60_correct_intelligent_out o{};
    const uint32_t n = static_cast<uint32_t>(f.size());
    CHECK(n60_correct_intelligent_target(&p, nullptr, 0, f.data(), flat.data(), f.data(), flat.data(), n, &o) ==
              N60_CORRECT_ERR_NO_EVIDENCE, "no evidence");
    auto bad = p;
    bad.maximum_boost_db = -1.0;
    CHECK(n60_correct_intelligent_target(&bad, &sample, 1, f.data(), flat.data(), f.data(), flat.data(), n, &o) ==
              N60_CORRECT_ERR_PARAMETERS, "parameters");
    std::vector<double> shifted = f;
    shifted[10] *= 1.01;
    CHECK(n60_correct_intelligent_target(&p, &sample, 1, f.data(), flat.data(), shifted.data(), flat.data(), n, &o) ==
              N60_CORRECT_ERR_GRID, "grid");
    n60_correct_target_sample narrow = sample;
    narrow.has_usable_low = 1;
    narrow.usable_low_hz = 30000.0;
    CHECK(n60_correct_intelligent_target(&p, &narrow, 1, f.data(), flat.data(), f.data(), flat.data(), n, &o) ==
              N60_CORRECT_ERR_NO_BAND, "no band");
    n60_correct_target_sample broken = sample;
    std::vector<double> nan(f.size(), 0.0);
    nan[3] = NAN;
    broken.magnitude_db = nan.data();
    auto q = p;
    q.samples_define_aggregate = 1;
    const n60_correct_target_sample pair[] = {sample, broken};
    CHECK(n60_correct_intelligent_target(&q, pair, 2, nullptr, nullptr, nullptr, nullptr, 0, &o) ==
              N60_CORRECT_ERR_EVIDENCE && o.error_sample == 1, "bad sample index %u", o.error_sample);
    n60_correct_target_sample zero = sample;
    zero.weight = 0.0;
    CHECK(n60_correct_intelligent_target(&q, &zero, 1, nullptr, nullptr, nullptr, nullptr, 0, &o) ==
              N60_CORRECT_ERR_NO_EVIDENCE, "zero weight");
    if (failures == 0) std::puts("intelligent target: OK");
    return failures == 0 ? 0 : 1;
}
