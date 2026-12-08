// E38 S11: suggested crossover frequency (n60/correct.h section 10) and the optimiser's family and order
// (n60_correct_bass_params ABI v11), through the C ABI at the eight standard rates.
//
// Mains/sub room: two mains and one sub at three seats. Each channel's IR is a digital filter of the n60/xover.h
// designer (mains: a Linkwitz-Riley 4 high-pass, -6 dB at its corner; sub: an LR4 low-pass) placed at its arrival,
// plus one reflection per channel and seat so the seats disagree. Multi-way: a woofer and a tweeter given as level
// curves (dB on a log frequency list) from the same designer at each rate.
#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdio>
#include <cstring>
#include <vector>

#include "n60/correct.h"
#include "n60/measure.h"
#include "n60/xover.h"

static int failures = 0;
#define CHECK(cond, ...) do { if (!(cond)) { std::fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
    std::fprintf(stderr, __VA_ARGS__); std::fputc('\n', stderr); failures++; } } while (0)

static const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};

namespace {

constexpr uint32_t kSeats = 3;

struct Source {
    uint32_t role;
    uint32_t family;
    uint32_t order;
    double corner_hz;
    double delay_seconds;
};

struct Room {
    double fs = 0;
    std::vector<std::vector<float>> irs;
    std::vector<n60_correct_seat_ir> seats;
    std::vector<n60_correct_bass_channel> channels;
    n60_correct_problem problem{};
    n60_correct_bass_params params{};
};

void filterInto(const n60_xover_cascade &c, std::vector<double> &x) {
    for (uint32_t s = 0; s < c.count; ++s) {
        const n60_xover_biquad &q = c.sections[s];
        double x1 = 0, x2 = 0, y1 = 0, y2 = 0;
        for (double &v : x) {
            const double y = q.b0 * v + q.b1 * x1 + q.b2 * x2 - q.a1 * y1 - q.a2 * y2;
            x2 = x1; x1 = v; y2 = y1; y1 = y; v = y;
        }
    }
}

void buildRoom(Room &room, double fs, const std::vector<Source> &sources) {
    room.fs = fs;
    const uint64_t frames = static_cast<uint64_t>(std::llround(0.3 * fs));
    const uint32_t N = static_cast<uint32_t>(sources.size());
    room.irs.assign(static_cast<size_t>(N) * kSeats, std::vector<float>(frames, 0.0f));
    room.seats.assign(static_cast<size_t>(N) * kSeats, n60_correct_seat_ir{});
    room.channels.assign(N, n60_correct_bass_channel{});
    for (uint32_t n = 0; n < N; ++n) {
        n60_correct_bass_channel_defaults(sources[n].role, &room.channels[n]);
        n60_xover_spec spec{sizeof(n60_xover_spec), sources[n].family, sources[n].order, sources[n].corner_hz};
        n60_xover_cascade cascade{};
        CHECK(n60_xover_design(&spec, sources[n].role == N60_CORRECT_BASS_ROLE_MAIN ? 1 : 0, fs, &cascade) == 0, "design");
        for (uint32_t k = 0; k < kSeats; ++k) {
            std::vector<double> x(frames, 0.0);
            const double arrival = (sources[n].delay_seconds + 0.0006 * k) * fs;
            const uint64_t at = static_cast<uint64_t>(std::llround(arrival));
            x[at] = 1.0;
            // One reflection: 3 .. 9 ms later at -12 dB, different per channel and seat.
            const uint64_t late = at + static_cast<uint64_t>(std::llround((0.003 + 0.0021 * ((n + 2 * k) % 4)) * fs));
            x[late] += (k % 2 == 0 ? 0.25 : -0.25);
            filterInto(cascade, x);
            std::vector<float> &ir = room.irs[static_cast<size_t>(n) * kSeats + k];
            for (uint64_t i = 0; i < frames; ++i) ir[i] = static_cast<float>(x[i]);
            n60_correct_seat_ir &seat = room.seats[static_cast<size_t>(n) * kSeats + k];
            seat.ir = ir.data();
            seat.frames = frames;
            seat.arrival_frames = static_cast<double>(at);
            seat.weight = 1.0;
        }
    }
    room.problem.struct_size = sizeof(n60_correct_problem);
    room.problem.sample_rate = fs;
    room.problem.channel_count = N;
    room.problem.seat_count = kSeats;
    room.problem.irs = room.seats.data();
    n60_correct_bass_defaults(room.channels.data(), &room.params);
    room.params.timing_tier = N60_CORRECT_TIMING_ACOUSTIC;
}

std::vector<Source> standardSources(double mainsHz, double subHz) {
    return {{N60_CORRECT_BASS_ROLE_MAIN, N60_XOVER_FAMILY_LINKWITZ_RILEY, 4, mainsHz, 0.0},
            {N60_CORRECT_BASS_ROLE_MAIN, N60_XOVER_FAMILY_LINKWITZ_RILEY, 4, mainsHz, 0.0004},
            {N60_CORRECT_BASS_ROLE_SUB, N60_XOVER_FAMILY_LINKWITZ_RILEY, 4, subHz, 0.0031}};
}

double octaves(double a, double b) { return std::fabs(std::log2(a / b)); }

// The public optimiser at a candidate with the suggestion's fixed fit band: its score.
double bruteScore(const Room &room, double fc) {
    n60_correct_bass_params q = room.params;
    q.crossover_hz = fc;
    q.fit_low_hz = N60_CORRECT_SUGGEST_FIT_LOW_HZ;
    q.fit_high_hz = N60_CORRECT_SUGGEST_FIT_HIGH_HZ;
    q.fir_high_hz = std::max(2.0 * fc, N60_CORRECT_SUGGEST_FIT_HIGH_HZ);
    const uint32_t N = room.problem.channel_count;
    std::vector<double> storage(static_cast<size_t>(N) * N60_CORRECT_GRID_POINTS * 2);
    std::vector<n60_correct_design_grid> grids(N);
    for (uint32_t n = 0; n < N; ++n) {
        grids[n].correction_db = storage.data() + static_cast<size_t>(n) * N60_CORRECT_GRID_POINTS * 2;
        grids[n].correction_phase_rad = grids[n].correction_db + N60_CORRECT_GRID_POINTS;
    }
    n60_correct_bass_report report{};
    const int32_t status = n60_correct_bass_optimise(&room.problem, &q, grids.data(), &report, nullptr, nullptr);
    CHECK(status == N60_CORRECT_OK, "brute optimise %d at %.1f Hz", status, fc);
    return report.target_rms_after_db + report.seat_std_after_db;
}

void testMainsSub(double fs) {
    // Mains -6 dB at 70 Hz, sub -6 dB at 180 Hz: f_m about 70, f_s about 180, range 99 .. 120 Hz.
    Room room;
    buildRoom(room, fs, standardSources(70.0, 180.0));
    n60_correct_bass_suggestion s{};
    const int32_t status = n60_correct_bass_suggest(&room.problem, &room.params, &s);
    CHECK(status == N60_CORRECT_OK, "%.0f: suggest %d", fs, status);
    CHECK(octaves(s.mains_limit_hz, 70.0) <= 1.0 / 12.0 + 1e-9, "%.0f: f_m %.2f Hz not within 1/12 octave of 70", fs, s.mains_limit_hz);
    CHECK(s.sub_limit_hz > 150.0, "%.0f: f_s %.2f Hz", fs, s.sub_limit_hz);
    CHECK(s.reason == N60_CORRECT_SUGGEST_OK && s.candidate_count > 0, "%.0f: reason %u, %u candidates", fs, s.reason, s.candidate_count);
    for (uint32_t i = 0; i < s.candidate_count; ++i) {
        const double fc = s.candidates[i].crossover_hz;
        CHECK(fc >= 98.0 && fc <= N60_CORRECT_SUGGEST_CAP_HZ, "%.0f: candidate %.2f Hz outside 100 .. 120", fs, fc);
        // The suggestion's cached spectra give the public optimiser's bits.
        CHECK(s.candidates[i].score_db == bruteScore(room, fc), "%.0f: candidate %.2f score differs from the brute-force run", fs, fc);
    }
    // Brute force: best score, ties within 0.1 dB nearest 80 Hz.
    double bestScore = 1e300;
    for (uint32_t i = 0; i < s.candidate_count; ++i) bestScore = std::min(bestScore, s.candidates[i].score_db);
    double chosen = 0.0, distance = 1e300;
    for (uint32_t i = 0; i < s.candidate_count; ++i) {
        if (s.candidates[i].score_db > bestScore + N60_CORRECT_SUGGEST_TIE_DB) continue;
        const double d = octaves(s.candidates[i].crossover_hz, 80.0);
        if (d < distance - 1e-12) { distance = d; chosen = s.candidates[i].crossover_hz; }
    }
    CHECK(s.suggested_hz == chosen, "%.0f: suggested %.2f, brute force %.2f", fs, s.suggested_hz, chosen);
    CHECK(s.suggested_hz >= 99.0 && s.suggested_hz <= 120.0, "%.0f: suggested %.2f", fs, s.suggested_hz);
    CHECK(s.current_scored == 1 && s.current_hz == 80.0 && s.current_score_db == bruteScore(room, 80.0), "%.0f: current", fs);
    // Bit-identical rerun.
    n60_correct_bass_suggestion again{};
    CHECK(n60_correct_bass_suggest(&room.problem, &room.params, &again) == N60_CORRECT_OK, "rerun");
    CHECK(std::memcmp(&s, &again, sizeof(s)) == 0, "%.0f: rerun differs", fs);
    std::printf("  %.0f Hz: f_m %.1f, f_s %.1f, range %.1f..%.1f, %u candidates, suggested %.1f (%.2f dB; now %.2f dB)\n", fs,
                s.mains_limit_hz, s.sub_limit_hz, s.range_low_hz, s.range_high_hz, s.candidate_count, s.suggested_hz,
                s.suggested_score_db, s.current_score_db);
}

void testCapAndEmptyRanges(double fs) {
    {
        // Wide mains and a wide sub: the range is the whole 40 .. 120 Hz window, never above 120 Hz.
        Room room;
        buildRoom(room, fs, standardSources(25.0, 400.0));
        n60_correct_bass_suggestion s{};
        CHECK(n60_correct_bass_suggest(&room.problem, &room.params, &s) == N60_CORRECT_OK, "wide");
        CHECK(s.reason == N60_CORRECT_SUGGEST_OK && s.range_high_hz <= N60_CORRECT_SUGGEST_CAP_HZ && s.range_low_hz >= N60_CORRECT_SUGGEST_FLOOR_HZ,
              "%.0f: wide range %.1f..%.1f", fs, s.range_low_hz, s.range_high_hz);
        for (uint32_t i = 0; i < s.candidate_count; ++i) CHECK(s.candidates[i].crossover_hz <= N60_CORRECT_SUGGEST_CAP_HZ, "cap");
        CHECK(s.suggested_hz > 0.0 && s.suggested_hz <= N60_CORRECT_SUGGEST_CAP_HZ, "%.0f: wide suggested %.2f", fs, s.suggested_hz);
    }
    // The sub limit is measured against the sub's own 30 .. 80 Hz median, so a sub that stops early only reads as
    // "too low" when it stops steeply: an LR8 at 38 Hz puts f_s near 51 Hz and f_s / sqrt 2 under 40 Hz.
    const struct { double mains, sub; uint32_t subOrder; uint32_t reason; } cases[] = {
        {100.0, 400.0, 4, N60_CORRECT_SUGGEST_MAINS_HIGH},  // f_m * sqrt 2 = 141 Hz > 120
        {25.0, 38.0, 8, N60_CORRECT_SUGGEST_SUB_LOW},       // f_s / sqrt 2 about 36 Hz < 40
        {80.0, 100.0, 4, N60_CORRECT_SUGGEST_NO_OVERLAP},   // 113 Hz .. 71 Hz
    };
    for (const auto &c : cases) {
        Room room;
        std::vector<Source> sources = standardSources(c.mains, c.sub);
        sources[2].order = c.subOrder;
        buildRoom(room, fs, sources);
        n60_correct_bass_suggestion s{};
        CHECK(n60_correct_bass_suggest(&room.problem, &room.params, &s) == N60_CORRECT_OK, "empty");
        CHECK(s.reason == c.reason && s.candidate_count == 0 && s.suggested_hz == 0.0,
              "%.0f: mains %.0f sub %.0f gave reason %u (want %u), %u candidates, f_m %.1f f_s %.1f", fs, c.mains, c.sub, s.reason, c.reason,
              s.candidate_count, s.mains_limit_hz, s.sub_limit_hz);
        CHECK(s.current_scored == 1, "the current crossover is still scored");
    }
}

bool sameReport(const n60_correct_bass_report &a, const n60_correct_bass_report &b) {
    return std::memcmp(&a, &b, sizeof(a)) == 0;
}

void testFamilyAndOrder(double fs) {
    Room room;
    buildRoom(room, fs, standardSources(40.0, 200.0));
    const uint32_t N = room.problem.channel_count;
    auto run = [&](const n60_correct_bass_params &p, n60_correct_bass_report &report, std::vector<double> &storage) {
        storage.assign(static_cast<size_t>(N) * N60_CORRECT_GRID_POINTS * 2, 0.0);
        std::vector<n60_correct_design_grid> grids(N);
        for (uint32_t n = 0; n < N; ++n) {
            grids[n].correction_db = storage.data() + static_cast<size_t>(n) * N60_CORRECT_GRID_POINTS * 2;
            grids[n].correction_phase_rad = grids[n].correction_db + N60_CORRECT_GRID_POINTS;
        }
        return n60_correct_bass_optimise(&room.problem, &p, grids.data(), &report, nullptr, nullptr);
    };
    n60_correct_bass_params v10 = room.params;
    v10.struct_size = static_cast<uint32_t>(offsetof(n60_correct_bass_params, crossover_family));
    v10.crossover_family = N60_XOVER_FAMILY_BESSEL;  // beyond a v10 struct_size: ignored
    v10.crossover_order = 8;
    n60_correct_bass_params zero = room.params;
    n60_correct_bass_params lr4 = room.params;
    lr4.crossover_family = N60_XOVER_FAMILY_LINKWITZ_RILEY;
    lr4.crossover_order = 4;
    n60_correct_bass_params lr8 = room.params;
    lr8.crossover_family = N60_XOVER_FAMILY_LINKWITZ_RILEY;
    lr8.crossover_order = 8;
    n60_correct_bass_report rv10{}, rzero{}, rlr4{}, rlr8{};
    std::vector<double> sv10, szero, slr4, slr8;
    CHECK(run(v10, rv10, sv10) == N60_CORRECT_OK && run(zero, rzero, szero) == N60_CORRECT_OK && run(lr4, rlr4, slr4) == N60_CORRECT_OK &&
          run(lr8, rlr8, slr8) == N60_CORRECT_OK, "%.0f: optimise", fs);
    CHECK(sameReport(rv10, rzero) && sv10 == szero, "%.0f: order 0 differs from a v10-sized struct", fs);
    CHECK(sameReport(rlr4, rzero) && slr4 == szero, "%.0f: explicit LR4 differs from the v10 arithmetic", fs);
    CHECK(!sameReport(rlr8, rzero) && slr8 != szero, "%.0f: LR48 did not change the optimiser result", fs);
    n60_correct_bass_params bad = room.params;
    bad.crossover_family = N60_XOVER_FAMILY_LINKWITZ_RILEY;
    bad.crossover_order = 3;  // LR orders are even
    n60_correct_bass_report rb{};
    std::vector<double> sb;
    CHECK(run(bad, rb, sb) == N60_CORRECT_ERR_ARGUMENT, "%.0f: LR3 accepted", fs);
    // The suggestion follows the family: LR48 scores differ from LR24 on the same candidates.
    n60_correct_bass_suggestion s4{}, s8{};
    CHECK(n60_correct_bass_suggest(&room.problem, &lr4, &s4) == N60_CORRECT_OK && n60_correct_bass_suggest(&room.problem, &lr8, &s8) == N60_CORRECT_OK, "suggest family");
    CHECK(s4.candidate_count == s8.candidate_count && s4.candidate_count > 0 && s4.candidates[0].score_db != s8.candidates[0].score_db,
          "%.0f: the suggestion ignored the family", fs);
}

void testErrors(double fs) {
    Room room;
    buildRoom(room, fs, standardSources(70.0, 180.0));
    n60_correct_bass_suggestion s{};
    CHECK(n60_correct_bass_suggest(nullptr, &room.params, &s) == N60_CORRECT_ERR_ARGUMENT, "null problem");
    CHECK(n60_correct_bass_suggest(&room.problem, &room.params, nullptr) == N60_CORRECT_ERR_ARGUMENT, "null out");
    n60_correct_bass_params p = room.params;
    p.timing_tier = N60_CORRECT_TIMING_NONE;
    CHECK(n60_correct_bass_suggest(&room.problem, &p, &s) == N60_CORRECT_ERR_TIMING, "tier none");
    std::vector<n60_correct_bass_channel> mainsOnly = room.channels;
    n60_correct_bass_channel_defaults(N60_CORRECT_BASS_ROLE_MAIN, &mainsOnly[2]);
    p = room.params;
    p.channels = mainsOnly.data();
    CHECK(n60_correct_bass_suggest(&room.problem, &p, &s) == N60_CORRECT_ERR_ARGUMENT, "no sub");
}

// ---- multi-way ----

struct WayCurve {
    std::vector<double> f, db;
};

// A driver as a band-pass of n60/xover.h cascades at fs: level in dB on a 1/24-octave list 20 Hz .. min(20 kHz, 0.45 fs).
WayCurve wayCurve(double fs, double highPassHz, uint32_t hpOrder, double lowPassHz, uint32_t lpOrder, double levelDb) {
    WayCurve c;
    n60_xover_cascade hp{}, lp{};
    n60_xover_spec hs{sizeof(n60_xover_spec), N60_XOVER_FAMILY_BUTTERWORTH, hpOrder, highPassHz};
    n60_xover_spec ls{sizeof(n60_xover_spec), N60_XOVER_FAMILY_BUTTERWORTH, lpOrder, lowPassHz};
    CHECK(n60_xover_design(&hs, 1, fs, &hp) == 0, "hp");
    const bool hasLp = lowPassHz > 0.0;
    if (hasLp) CHECK(n60_xover_design(&ls, 0, fs, &lp) == 0, "lp");
    for (double f = 20.0; f <= std::min(20000.0, 0.45 * fs); f *= std::exp2(1.0 / 24.0)) {
        double a = 0, b = 0;
        n60_xover_magnitude_db(&hp, fs, f, &a);
        if (hasLp) n60_xover_magnitude_db(&lp, fs, f, &b);
        c.f.push_back(f);
        c.db.push_back(levelDb + a + b);
    }
    return c;
}

n60_correct_way_response response(const WayCurve &c, double safeHz) {
    n60_correct_way_response r{};
    r.frequencies_hz = c.f.data();
    r.level_db = c.db.data();
    r.points = static_cast<uint32_t>(c.f.size());
    r.lowest_safe_hz = safeHz;
    return r;
}

void testMultiWay(double fs) {
    // Woofer 40 Hz .. 6 kHz (2nd-order edges), tweeter from 1.2 kHz (2nd order), 4 dB more sensitive.
    const WayCurve woofer = wayCurve(fs, 40.0, 2, 6000.0, 2, 88.0);
    const WayCurve tweeter = wayCurve(fs, 1200.0, 2, 0.0, 0, 92.0);
    n60_correct_way_response ways[2] = {response(woofer, 0.0), response(tweeter, 0.0)};
    n60_correct_way_params p{};
    n60_correct_way_defaults(ways, 2, &p);
    n60_correct_way_suggestion free{};
    CHECK(n60_correct_way_suggest(&p, &free) == N60_CORRECT_OK, "way suggest");
    const n60_correct_way_boundary &fb = free.boundaries[0];
    CHECK(fb.reason == N60_CORRECT_SUGGEST_OK && fb.candidate_count > 0, "%.0f: way reason %u (usable %.0f..%.0f, %.0f..%.0f)", fs, fb.reason,
          free.usable_low_hz[0], free.usable_high_hz[0], free.usable_low_hz[1], free.usable_high_hz[1]);
    CHECK(fb.distortion_data == 0, "no harmonic curves means no distortion data");
    CHECK(fb.range_low_hz >= free.usable_low_hz[1] * 2.0 * (1 - 1e-12) && fb.range_high_hz <= free.usable_high_hz[0] / 2.0 * (1 + 1e-12),
          "%.0f: LR4 margin is one octave", fs);

    // Lowest safe frequency (Q21): never below it.
    const double safe = fb.suggested_hz * 1.1;
    ways[1].lowest_safe_hz = safe;
    n60_correct_way_suggestion floored{};
    CHECK(n60_correct_way_suggest(&p, &floored) == N60_CORRECT_OK, "floored");
    const n60_correct_way_boundary &lb = floored.boundaries[0];
    if (lb.candidate_count > 0) {
        for (uint32_t i = 0; i < lb.candidate_count; ++i) CHECK(lb.candidates[i].crossover_hz >= safe * (1 - 1e-12), "below the floor");
        CHECK(lb.suggested_hz >= safe * (1 - 1e-12), "%.0f: suggested %.1f below the safe %.1f", fs, lb.suggested_hz, safe);
    } else {
        CHECK(lb.reason == N60_CORRECT_SUGGEST_SAFE_FLOOR, "floored reason %u", lb.reason);
    }
    ways[1].lowest_safe_hz = 10000.0;
    n60_correct_way_suggestion refused{};
    CHECK(n60_correct_way_suggest(&p, &refused) == N60_CORRECT_OK && refused.boundaries[0].reason == N60_CORRECT_SUGGEST_SAFE_FLOOR &&
          refused.boundaries[0].candidate_count == 0, "%.0f: a safe floor above the woofer gives SAFE_FLOOR (%u)", fs, refused.boundaries[0].reason);
    ways[1].lowest_safe_hz = 0.0;

    // Distortion (Q20). A woofer to 2.5 kHz with a +6 dB cone break-up at 1.2 kHz and a tweeter from 600 Hz: the
    // break-up pulls the free suggestion under the top of the range. An H3 that rises steeply below 1.2 times the free
    // suggestion (-70 dB at and above, +60 dB per octave below) then moves it up.
    WayCurve lowWoofer = wayCurve(fs, 40.0, 2, 2500.0, 2, 88.0);
    for (size_t i = 0; i < lowWoofer.f.size(); ++i) {
        const double x = std::log2(lowWoofer.f[i] / 1200.0) / 0.25;
        lowWoofer.db[i] += 6.0 * std::exp(-x * x);
    }
    const WayCurve lowTweeter = wayCurve(fs, 600.0, 2, 0.0, 0, 92.0);
    n60_correct_way_response mid[2] = {response(lowWoofer, 0.0), response(lowTweeter, 0.0)};
    n60_correct_way_params mp{};
    n60_correct_way_defaults(mid, 2, &mp);
    n60_correct_way_suggestion clean{};
    CHECK(n60_correct_way_suggest(&mp, &clean) == N60_CORRECT_OK && clean.boundaries[0].reason == N60_CORRECT_SUGGEST_OK, "clean");
    const n60_correct_way_boundary &cb = clean.boundaries[0];
    CHECK(cb.suggested_hz < cb.range_high_hz / std::exp2(1.0 / 6.0), "%.0f: free suggestion %.1f not under the top %.1f", fs, cb.suggested_hz,
          cb.range_high_hz);
    const double knee = 1.2 * cb.suggested_hz;
    std::vector<double> hf, h3, h2;
    for (double f = 200.0; f <= 20000.0; f *= std::exp2(1.0 / 12.0)) {
        hf.push_back(f);
        h3.push_back(f >= knee ? -70.0 : -70.0 + 60.0 * std::log2(knee / f));
        h2.push_back(N60_MEASURE_NO_DATA_DB);  // absent everywhere: skipped
    }
    mid[1].harmonic_frequencies_hz = hf.data();
    mid[1].harmonic_db[0] = h2.data();
    mid[1].harmonic_db[1] = h3.data();
    mid[1].harmonic_points = static_cast<uint32_t>(hf.size());
    n60_correct_way_suggestion distorted{};
    CHECK(n60_correct_way_suggest(&mp, &distorted) == N60_CORRECT_OK, "distorted");
    const n60_correct_way_boundary &db = distorted.boundaries[0];
    CHECK(db.distortion_data == 1, "%.0f: distortion data not seen", fs);
    CHECK(db.suggested_hz > cb.suggested_hz, "%.0f: rising H3 did not move it up (%.1f -> %.1f, range %.1f..%.1f)", fs, cb.suggested_hz,
          db.suggested_hz, cb.range_low_hz, cb.range_high_hz);
    for (uint32_t i = 0; i < db.candidate_count; ++i) {
        CHECK(db.candidates[i].crossover_hz == cb.candidates[i].crossover_hz && db.candidates[i].flatness_db == cb.candidates[i].flatness_db &&
              db.candidates[i].score_db == db.candidates[i].flatness_db + db.candidates[i].spread_db && db.candidates[i].spread_db >= 0.0,
              "%.0f: candidate %u: the penalty adds to an unchanged flatness", fs, i);
    }
    n60_correct_way_suggestion again{};
    CHECK(n60_correct_way_suggest(&mp, &again) == N60_CORRECT_OK && std::memcmp(&again, &distorted, sizeof(again)) == 0, "way rerun differs");

    // Arguments.
    n60_correct_way_params bad = p;
    bad.way_count = 1;
    CHECK(n60_correct_way_suggest(&bad, &again) == N60_CORRECT_ERR_ARGUMENT, "one way");
    bad = p;
    bad.order[0] = 5;  // LR5
    CHECK(n60_correct_way_suggest(&bad, &again) == N60_CORRECT_ERR_ARGUMENT, "LR5");
    std::printf("  %.0f Hz: woofer usable %.0f..%.0f, tweeter %.0f..%.0f, range %.0f..%.0f, suggested %.0f (%.2f dB), with H3 %.0f\n", fs,
                free.usable_low_hz[0], free.usable_high_hz[0], free.usable_low_hz[1], free.usable_high_hz[1], fb.range_low_hz,
                fb.range_high_hz, fb.suggested_hz, fb.suggested_score_db, db.suggested_hz);
}

}  // namespace

int main() {
    CHECK(n60_correct_abi_version() == N60_CORRECT_ABI_VERSION, "abi");
    for (double fs : kRates) {
        testMainsSub(fs);
        testCapAndEmptyRanges(fs);
        testFamilyAndOrder(fs);
        testErrors(fs);
        testMultiWay(fs);
    }
    if (failures != 0) {
        std::fprintf(stderr, "%d failure(s)\n", failures);
        return 1;
    }
    std::printf("correct suggest: all checks passed\n");
    return 0;
}
