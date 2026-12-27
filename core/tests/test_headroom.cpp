// E9 S6: per-output headroom maths (n60/headroom.h) at the eight standard rates.
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <vector>

#include "n60/headroom.h"
#include "snapshot.hpp"

static int failures = 0;
#define CHECK(cond, ...) do { if (!(cond)) { std::fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
    std::fprintf(stderr, __VA_ARGS__); std::fputc('\n', stderr); failures++; } } while (0)

static const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};

struct Chain {
    std::vector<n60_headroom_stage> stages;
};

static n60_headroom_stage stage(uint32_t kind, const std::vector<float> &p) {
    n60_headroom_stage s{};
    s.kind = kind;
    s.param_count = static_cast<uint32_t>(p.size());
    s.params = p.empty() ? nullptr : p.data();
    return s;
}

static n60_headroom_result run(double fs, const std::vector<n60_headroom_path> &paths, bool strict = false,
                               const std::vector<n60_headroom_stage> &tail = {}, double ceiling = 0.0, int *rc = nullptr) {
    n60_headroom_output o{};
    o.struct_size = sizeof(o);
    o.sample_rate = fs;
    o.strict = strict ? 1 : 0;
    o.path_count = static_cast<uint32_t>(paths.size());
    o.paths = paths.data();
    o.tail_stage_count = static_cast<uint32_t>(tail.size());
    o.tail_stages = tail.empty() ? nullptr : tail.data();
    o.ceiling_db = ceiling;
    n60_headroom_result r{};
    r.struct_size = sizeof(r);
    const int code = n60_headroom_evaluate(&o, &r);
    if (rc) *rc = code; else CHECK(code == 0, "evaluate returned %d", code);
    return r;
}

static n60_headroom_path path(const std::vector<n60_headroom_stage> &s, uint32_t combine = N60_HEADROOM_COMBINE_COHERENT) {
    n60_headroom_path p{};
    p.combine = combine;
    p.stage_count = static_cast<uint32_t>(s.size());
    p.stages = s.empty() ? nullptr : s.data();
    return p;
}

// ---- v6 (E38 S41, G166): signals added after the volume ----

static double toDb(double x) { return 20.0 * std::log10(x); }

// The lane's own programme (null = silent) plus an injection, as the caller describes it.
static n60_headroom_injected_result runInjected(double fs, const std::vector<n60_headroom_path> &own, n60_headroom_injection x,
                                                double trim = 0.0, double ceiling = 0.0, int *rc = nullptr) {
    n60_headroom_output o{};
    o.struct_size = sizeof(o);
    o.sample_rate = fs;
    o.path_count = static_cast<uint32_t>(own.size());
    o.paths = own.data();
    x.struct_size = sizeof(x);
    n60_headroom_injected_result r{};
    r.struct_size = sizeof(r);
    const int code = n60_headroom_evaluate_injected(fs, own.empty() ? nullptr : &o, &x, trim, ceiling, &r);
    if (rc) *rc = code; else CHECK(code == 0, "evaluate_injected returned %d", code);
    return r;
}

static n60_headroom_injection constant(double level) {
    n60_headroom_injection x{};
    x.level = level;
    x.own_feed = -1;
    return x;
}

// An independent source keeps its level whatever the programme's gain is, and the trim is what the programme needs.
static void testConstantInjection(double fs) {
    for (double volume : {1.0e-4, 0.01, 0.5, 1.0, 2.0}) {
        const std::vector<float> g = {static_cast<float>(volume)};
        const std::vector<n60_headroom_stage> st = {stage(N60_HEADROOM_STAGE_GAIN, g)};
        const auto r = runInjected(fs, {path(st)}, constant(0.25));
        CHECK(std::fabs(r.peak_gain_db - toDb(volume + 0.25)) < 1e-4, "fs %.0f volume %g: %.4f dB", fs, volume, r.peak_gain_db);
        CHECK(std::fabs(r.programme_peak_db - toDb(volume)) < 1e-4, "programme %.4f", r.programme_peak_db);
        CHECK(std::fabs(r.injected_peak_db - toDb(0.25)) < 1e-9, "injected %.4f", r.injected_peak_db);
        const double c = std::pow(10.0, -0.5 / 20.0), need = std::max(0.0, toDb(volume / (c - 0.25)));
        CHECK(r.trim_fits == 1 && std::fabs(r.required_trim_db - need) < 1e-4, "fs %.0f volume %g needs %.4f, want %.4f", fs, volume, r.required_trim_db, need);
        // The trim it asks for does make room, and is never more than 6.02 dB over the programme's own need.
        CHECK(volume * std::pow(10.0, -r.required_trim_db / 20.0) + 0.25 <= c + 1e-6, "the advised trim fits");
        CHECK(r.required_trim_db <= std::max(0.0, toDb(volume / c)) + 6.03, "bounded cost");
    }
    // Silent programme: the injection alone, and nothing for a trim to do.
    const auto alone = runInjected(fs, {}, constant(1.0), 0.0, -1.0);
    CHECK(std::fabs(alone.peak_gain_db) < 1e-9 && alone.programme_peak_db == -200.0 && alone.required_trim_db == 0.0, "silent programme");
    CHECK(alone.trim_fits == 0 && alone.over_at_trim == 1, "a full-scale injection passes a -1 dB ceiling by itself");
    // Too large to make room for: the trim covers the programme alone.
    const std::vector<float> two = {2.0f};
    const std::vector<n60_headroom_stage> st = {stage(N60_HEADROOM_STAGE_GAIN, two)};
    const auto big = runInjected(fs, {path(st)}, constant(0.9));
    CHECK(big.trim_fits == 0 && std::fabs(big.required_trim_db - (toDb(2.0) + 0.5)) < 1e-4, "programme alone: %.4f", big.required_trim_db);
    // A trim already in the programme is taken out again.
    const std::vector<float> half = {0.5f};
    const std::vector<n60_headroom_stage> trimmed = {stage(N60_HEADROOM_STAGE_GAIN, two), stage(N60_HEADROOM_STAGE_GAIN, half)};
    const auto back = runInjected(fs, {path(trimmed)}, constant(0.25), toDb(0.5));
    CHECK(std::fabs(back.peak_gain_db - toDb(2.25)) < 1e-4, "trim removed %.4f", back.peak_gain_db);
    // Nothing injected: the plain evaluation, exactly.
    const std::vector<float> peq = {0, 640.0f, 6.0f, 1.0f};
    const std::vector<n60_headroom_stage> eq = {stage(N60_HEADROOM_STAGE_PEQ, peq)};
    const auto none = runInjected(fs, {path(eq)}, constant(0.0), 0.0, -1.0);
    const auto plain = run(fs, {path(eq)}, false, {}, -1.0);
    CHECK(std::fabs(none.peak_gain_db - plain.peak_gain_db) < 1e-12 && none.peak_hz == plain.peak_hz, "nothing injected");
    CHECK(std::fabs(none.required_trim_db - plain.required_trim_db) < 1e-9, "nothing injected, need");
}

// Two sources, one tap each: E_00 = 0.5, E_01 = 0.25, E_10 = 0.4, E_11 = 0.
static void testTreatmentInjection(double fs) {
    const float D = fs <= 48000.0 ? 16.0f : fs <= 96000.0 ? 32.0f : fs <= 192000.0 ? 64.0f : 128.0f;
    const std::vector<float> p = {D, 1, 2, 0, 1, 0, 0, 0, 10, 10, 0.5f, 0.25f, 0.4f, 0.0f};
    std::vector<double> w(N60_HEADROOM_MIMO_MAX_ROWS * 3);
    uint32_t rows = 0;
    double maxHz = 0;
    for (uint32_t s = 0; s < 2; ++s) {
        double term = 0, hz = 0;
        CHECK(n60_headroom_mimo_term(fs, p.data(), uint32_t(p.size()), s, &term, &hz) == 0, "term");
        CHECK(n60_headroom_mimo_weights(fs, p.data(), uint32_t(p.size()), s, w.data(), uint32_t(w.size()), &rows, &maxHz) == 0, "weights");
        CHECK(rows >= 1 && maxHz >= 1378.0 && maxHz <= 1500.5 && w[0] == 1.0 && w[1] == 0.0, "direct row first");
        const std::vector<float> loud = {1.6f}, soft = {0.2f}, eq = {0, 100.0f, 6.0f, 1.0f};
        const std::vector<n60_headroom_stage> a = {stage(N60_HEADROOM_STAGE_GAIN, loud)}, b = {stage(N60_HEADROOM_STAGE_GAIN, soft)};
        const std::vector<n60_headroom_stage> after = {stage(N60_HEADROOM_STAGE_PEQ, eq)};
        const std::vector<n60_headroom_path> pa = {path(a)}, pb = {path(b)};
        const auto feed = [&](const std::vector<n60_headroom_path> &paths) {
            n60_headroom_output o{};
            o.struct_size = sizeof(o);
            o.sample_rate = fs;
            o.path_count = static_cast<uint32_t>(paths.size());
            o.paths = paths.empty() ? nullptr : paths.data();
            return o;
        };
        n60_headroom_injection x{};
        x.feed_count = 2;
        x.weight_rows = rows;
        x.weights = w.data();
        x.feed_max_hz = maxHz;
        x.own_feed = static_cast<int32_t>(s);
        x.after_stage_count = 1;
        x.after_stages = after.data();
        const std::vector<n60_headroom_stage> own = {a[0], after[0]};
        const double peakAfter = run(fs, {path(after)}).peak_gain_db;
        // Equal feeds: the chain peak times the design check's own term.
        const n60_headroom_output same[2] = {feed(pa), feed(pa)};
        x.feeds = same;
        const auto equal = runInjected(fs, {path(own)}, x);
        CHECK(std::fabs(equal.peak_gain_db - (toDb(1.6) + peakAfter + term)) < 1e-4, "fs %.0f row %u: %.4f vs %.4f", fs, s, equal.peak_gain_db, toDb(1.6) + peakAfter + term);
        // The other speaker's level counts at its own level.
        n60_headroom_output mixed[2] = {feed(pa), feed(pa)};
        mixed[1 - s] = feed(pb);
        x.feeds = mixed;
        const double cross = s == 0 ? 0.25 : 0.4, direct = s == 0 ? 1.5 : 1.0;
        const auto uneven = runInjected(fs, {path(own)}, x);
        CHECK(std::fabs(uneven.peak_gain_db - (toDb(1.6 * direct + 0.2 * cross) + peakAfter)) < 0.01, "fs %.0f row %u uneven %.4f", fs, s, uneven.peak_gain_db);
        // This side silent: only the correction made from the other speaker is left, inside the treatment's band.
        n60_headroom_output silent[2] = {feed(pa), feed(pa)};
        silent[s] = feed({});
        x.feeds = silent;
        x.own_feed = -1;
        const auto only = runInjected(fs, {}, x);
        CHECK(std::fabs(only.peak_gain_db - (toDb(1.6 * cross) + peakAfter)) < 0.01, "fs %.0f row %u silent side %.4f", fs, s, only.peak_gain_db);
        CHECK(only.peak_hz <= maxHz, "peak inside the treatment band");
        // Both sides silent: nothing plays.
        const n60_headroom_output none[2] = {feed({}), feed({})};
        x.feeds = none;
        CHECK(runInjected(fs, {}, x).peak_gain_db == -200.0, "nothing plays");
        int rc = 0;
        x.own_feed = 2;
        runInjected(fs, {}, x, 0.0, 0.0, &rc);
        CHECK(rc == N60_HEADROOM_ERR_ARGUMENT, "own feed out of range %d", rc);
        x.own_feed = static_cast<int32_t>(s);
        runInjected(fs, {}, x, 0.0, 0.0, &rc);
        CHECK(rc == N60_HEADROOM_ERR_ARGUMENT, "a silent lane has no own feed %d", rc);
        // Another way of the speaker, at its own level: its programme plus the whole correction.
        x.own_feed = -1;
        x.feeds = same;
        const std::vector<n60_headroom_stage> way = {b[0], after[0]};
        const double row = s == 0 ? 0.75 : 0.4;
        const auto other = runInjected(fs, {path(way)}, x);
        CHECK(std::fabs(other.peak_gain_db - (toDb(0.2 + 1.6 * row) + peakAfter)) < 0.01, "fs %.0f row %u other way %.4f", fs, s, other.peak_gain_db);
        x.weight_rows = 0;
        runInjected(fs, {path(way)}, x, 0.0, 0.0, &rc);
        CHECK(rc == N60_HEADROOM_ERR_ARGUMENT, "no rows %d", rc);
        x.weight_rows = 1;
        for (double bad : {-1.0, std::nan("")}) {
            const double row3[3] = {1.0, bad, 0.0};
            x.weights = row3;
            runInjected(fs, {path(way)}, x, 0.0, 0.0, &rc);
            CHECK(rc == N60_HEADROOM_ERR_ARGUMENT, "bad weight %d", rc);
        }
        runInjected(fs, {path(way)}, constant(-0.1), 0.0, 0.0, &rc);
        CHECK(rc == N60_HEADROOM_ERR_ARGUMENT, "negative level %d", rc);
    }
    CHECK(n60_headroom_mimo_weights(fs, p.data(), uint32_t(p.size()), 2, w.data(), uint32_t(w.size()), &rows, &maxHz) == N60_HEADROOM_ERR_ARGUMENT, "bad source");
    CHECK(n60_headroom_mimo_weights(fs, p.data(), uint32_t(p.size()), 0, w.data(), 10, &rows, &maxHz) == N60_HEADROOM_ERR_ARGUMENT, "small buffer");
}

// Leaving covered rows out must not change the highest gain (longer filters, many distinct rows).
static void testWeightsKeepTheHighestGain(double fs) {
    const float D = fs <= 48000.0 ? 16.0f : fs <= 96000.0 ? 32.0f : fs <= 192000.0 ? 64.0f : 128.0f;
    const uint32_t S = 3, T = 24;
    std::vector<float> p = {D, float(T), float(S), 40, 1, 0, 0, 0, 10, 10, 10};
    for (uint32_t i = 0; i < S * S * T; ++i) p.push_back(0.3f * std::sin(0.7f * float(i * i % 101)) * std::exp(-0.1f * float(i % T)));
    std::vector<double> w(N60_HEADROOM_MIMO_MAX_ROWS * (S + 1));
    uint32_t rows = 0;
    double maxHz = 0, term = 0, hz = 0;
    for (uint32_t s = 0; s < S; ++s) {
        CHECK(n60_headroom_mimo_weights(fs, p.data(), uint32_t(p.size()), s, w.data(), uint32_t(w.size()), &rows, &maxHz) == 0, "weights");
        CHECK(n60_headroom_mimo_term(fs, p.data(), uint32_t(p.size()), s, &term, &hz) == 0, "term");
        double best = 0;
        for (uint32_t r = 0; r < rows; ++r) {
            double sum = w[size_t(r) * (S + 1)];
            for (uint32_t t = 0; t < S; ++t) if (t != s) sum += w[size_t(r) * (S + 1) + 1 + t];
            best = std::max(best, sum);
        }
        // Up to 1,000 Hz the design check's term; above it the largest weight of each column (E38 S42), worked out here again.
        double top[4] = {0, 0, 0, 0};
        const double fsLow = fs / double(D);
        for (double f = 1000.0; f <= 0.5 * fsLow; f += 0.25) {
            for (uint32_t t = 0; t < S; ++t) {
                double re = 0, im = 0;
                for (uint32_t n = 0; n < T; ++n) {
                    const double tap = p[8 + S + (size_t(s) * S + t) * T + n], a = -2.0 * M_PI * f / fsLow * n;
                    re += tap * std::cos(a);
                    im += tap * std::sin(a);
                }
                if (t == s) {
                    top[0] = std::max(top[0], std::hypot(re + std::cos(2.0 * M_PI * f * 40.0 / fs), im - std::sin(2.0 * M_PI * f * 40.0 / fs)));
                } else {
                    top[1 + t] = std::max(top[1 + t], std::hypot(re, im));
                }
            }
        }
        const double want = std::max(toDb(top[0] + top[1] + top[2] + top[3]), term);
        CHECK(std::fabs(toDb(best) - want) < 1e-9, "fs %.0f row %u: %.6f vs %.6f (%u rows)", fs, s, toDb(best), want, rows);
    }
}

// G168: one side silent, the other side's programme peaks between 1,000 Hz and the treatment's upper limit, and so does the filter.
static void testSilentSidePeakAboveOneKilohertz(double fs) {
    const float D = fs <= 48000.0 ? 16.0f : fs <= 96000.0 ? 32.0f : fs <= 192000.0 ? 64.0f : 128.0f;
    const double fsLow = fs / double(D);
    // E_10 = 0.5 - 0.5 z^-1: |E| = sin(w / 2), rising all the way to half the low rate, where it is 1.
    const std::vector<float> p = {D, 2, 2, 40, 1, 0, 0, 0, 10, 10, 0, 0, 0, 0, 0.5f, -0.5f, 0, 0};
    std::vector<double> w(N60_HEADROOM_MIMO_MAX_ROWS * 3);
    uint32_t rows = 0;
    double maxHz = 0;
    CHECK(n60_headroom_mimo_weights(fs, p.data(), uint32_t(p.size()), 1, w.data(), uint32_t(w.size()), &rows, &maxHz) == 0, "weights");
    CHECK(maxHz > 1300.0 && std::fabs(maxHz - 0.5 * fsLow) < 1e-9, "upper limit %.1f", maxHz);
    for (double hz : {1050.0, 1200.0, 1350.0}) {
        const std::vector<float> eq = {0, float(hz), 12.0f, 8.0f};
        const std::vector<n60_headroom_stage> st = {stage(N60_HEADROOM_STAGE_PEQ, eq)};
        const std::vector<n60_headroom_path> paths = {path(st)};
        n60_headroom_output feeds[2] = {};
        for (auto &f : feeds) {
            f.struct_size = sizeof(f);
            f.sample_rate = fs;
        }
        feeds[0].path_count = 1;
        feeds[0].paths = paths.data();
        n60_headroom_injection x{};
        x.feed_count = 2;
        x.weight_rows = rows;
        x.weights = w.data();
        x.feed_max_hz = maxHz;
        x.own_feed = -1;
        x.feeds = feeds;
        const auto r = runInjected(fs, {}, x);
        const double real = 12.0 + toDb(std::sin(M_PI * hz / fsLow));
        CHECK(r.peak_gain_db >= real - 0.05, "fs %.0f peak at %.0f Hz reads %.3f, really %.3f", fs, hz, r.peak_gain_db, real);
        CHECK(r.peak_gain_db <= 12.0 + 0.01, "fs %.0f: %.3f is more than peak times weight", fs, r.peak_gain_db);
        CHECK(std::fabs(r.peak_hz / hz - 1.0) < 0.02, "fs %.0f: peak at %.1f, want %.0f", fs, r.peak_hz, hz);
    }
}

// ---- v7 (E38 S45, G173): narrow bands between the grid's points ----

// RBJ cookbook peaking filter, |H| at f, written out here so the reference shares nothing with the evaluator.
static double peakingGain(double fs, double f, double hz, double gainDb, double q) {
    const double a = std::pow(10.0, gainDb / 40.0), w0 = 2.0 * M_PI * hz / fs, alpha = std::sin(w0) / (2.0 * q), w = 2.0 * M_PI * f / fs;
    // |b0 + b1 z^-1 + b2 z^-2| with a common phase of one sample taken out.
    const double c = 2.0 * std::cos(w) - 2.0 * std::cos(w0), num = std::hypot(c, 2.0 * alpha * a * std::sin(w)),
                 den = std::hypot(c, 2.0 * alpha / a * std::sin(w));
    return num / den;
}

// Halfway between two grid points, in octaves: the worst place for the plain grid.
static double offGrid(double near) {
    return N60_HEADROOM_MIN_HZ * std::exp2((std::floor(48.0 * std::log2(near / N60_HEADROOM_MIN_HZ)) + 0.5) / 48.0);
}

static void testNarrowBandsReadTheirFullGain(double fs) {
    for (double near : {20.0, 63.0, 1000.0, 7000.0, 19900.0}) {
        for (double q : {4.0, 8.0, 10.0, 20.0}) {
            const float hz = float(offGrid(near));
            const std::vector<float> peq = {0, hz, 12.0f, float(q)};
            const std::vector<n60_headroom_stage> st = {stage(N60_HEADROOM_STAGE_PEQ, peq)};
            const auto r = run(fs, {path(st)});
            CHECK(std::fabs(r.peak_gain_db - 12.0) < 1e-3, "fs %.0f, %.1f Hz Q %g reads %.4f", fs, hz, q, r.peak_gain_db);
            CHECK(std::fabs(r.peak_hz / hz - 1.0) < 1e-3, "fs %.0f: peak at %.2f, want %.2f", fs, r.peak_hz, hz);
            // The same band behind an injection, and as a feed the injection is made from.
            const auto own = runInjected(fs, {path(st)}, constant(0.25));
            CHECK(std::fabs(own.peak_gain_db - toDb(std::pow(10.0, 0.6) + 0.25)) < 1e-3, "fs %.0f, %.1f Hz Q %g injected %.4f", fs, hz, q, own.peak_gain_db);
            CHECK(std::fabs(own.programme_peak_db - 12.0) < 1e-3, "programme %.4f", own.programme_peak_db);
            // Dynamic EQ: static +2, up to +10 more.
            const std::vector<float> dq = {0.0f, 0, hz, float(q), 2.0f, -30.0f, 2.0f, -12.0f, 10.0f, 100.0f, 1.0f, -40.0f, 2.0f, 10.0f, 0.0f, 20.0f};
            const std::vector<n60_headroom_stage> dyn = {stage(N60_HEADROOM_STAGE_DYN_EQ, dq)};
            CHECK(std::fabs(run(fs, {path(dyn)}).peak_gain_db - 12.0) < 1e-3, "fs %.0f, %.1f Hz Q %g Dynamic EQ", fs, hz, q);
        }
    }
    // A narrow band after the injected signal shapes both.
    const std::vector<float> eq = {0, float(offGrid(1000.0)), 12.0f, 20.0f};
    const std::vector<n60_headroom_stage> after = {stage(N60_HEADROOM_STAGE_PEQ, eq)};
    n60_headroom_injection x = constant(0.5);
    x.after_stage_count = 1;
    x.after_stages = after.data();
    CHECK(std::fabs(runInjected(fs, {}, x).peak_gain_db - (toDb(0.5) + 12.0)) < 1e-3, "after stages %.4f", runInjected(fs, {}, x).peak_gain_db);
}

// Matched types (16 + base) are the types the graph renders; before v7 the caller had no way to say so. The reference is the
// graph's own matched section design.
static void testMatchedAndResonantTypes(double fs) {
    for (uint32_t type : {8u, 16u, 17u, 18u, 23u, 24u}) {
        const float hz = float(offGrid(1500.0));
        const std::vector<float> peq = {float(type), hz, 9.0f, 9.0f};
        const std::vector<n60_headroom_stage> st = {stage(N60_HEADROOM_STAGE_PEQ, peq)};
        double b[5];
        CHECK(n60::designEqSection(type, fs, hz, 9.0, 9.0, b), "type %u designs", type);
        double top = 0;
        for (double f = 10.0; f < 0.45 * fs; f *= 1.0002) {
            const double w = 2.0 * M_PI * f / fs, c1 = std::cos(w), s1 = std::sin(w), c2 = std::cos(2 * w), s2 = std::sin(2 * w);
            top = std::max(top, std::hypot(b[0] + b[1] * c1 + b[2] * c2, b[1] * s1 + b[2] * s2) /
                                    std::hypot(1.0 + b[3] * c1 + b[4] * c2, b[3] * s1 + b[4] * s2));
        }
        const double got = run(fs, {path(st)}).peak_gain_db;
        CHECK(std::fabs(got - toDb(top)) < 0.002, "fs %.0f type %u reads %.4f, dense scan %.4f", fs, type, got, toDb(top));
    }
}

// Two overlapping boosts peak between their centres; no centre is the maximum there.
static void testOverlappingBands(double fs) {
    for (double near : {40.0, 900.0, 9000.0}) {
        const float a = float(offGrid(near)), b = float(double(a) * std::exp2(1.7 / 48.0));
        const std::vector<float> peq = {0, a, 9.0f, 14.0f, 0, b, 8.0f, 16.0f};
        const std::vector<n60_headroom_stage> st = {stage(N60_HEADROOM_STAGE_PEQ, peq)};
        double top = 0;
        for (double f = a * 0.9; f < b * 1.1; f *= 1.00001) top = std::max(top, peakingGain(fs, f, a, 9.0, 14.0) * peakingGain(fs, f, b, 8.0, 16.0));
        const double got = run(fs, {path(st)}).peak_gain_db;
        CHECK(std::fabs(got - toDb(top)) < 1e-3, "fs %.0f %.0f Hz pair reads %.4f, dense scan %.4f", fs, near, got, toDb(top));
    }
}

// Raw and deviation-form sections find their own centre from the poles; a deviation-form Linkwitz keeps its response at 384 kHz.
static void testCoefficientSections(double fs) {
    const double hz = offGrid(5000.0);
    double b[5];
    CHECK(n60::designEqSection(0, fs, hz, 12.0, 20.0, b), "design");
    const std::vector<float> raw = {float(b[0]), float(b[1]), float(b[2]), float(b[3]), float(b[4])};
    const std::vector<n60_headroom_stage> st = {stage(N60_HEADROOM_STAGE_BIQUAD, raw)};
    CHECK(std::fabs(run(fs, {path(st)}).peak_gain_db - 12.0) < 0.02, "fs %.0f raw section reads %.4f", fs, run(fs, {path(st)}).peak_gain_db);
    for (double low : {20.0, 45.0}) {
        CHECK(n60::designEqSection(0, fs, offGrid(low), 12.0, 20.0, b), "design");
        // b0 = n0 + n1 + n2, b1 = -n1 - 2 n2, b2 = n2, a1 = d1 + 2 d0 - 2, a2 = 1 - d0 - d1, solved for the deviations.
        const double d0 = 1.0 + b[3] + b[4], d1 = -b[3] - 2.0 * b[4];
        const std::vector<float> dev = {float(b[0] + b[1] + b[2]), float(-b[1] - 2.0 * b[2]), float(b[2]), float(d0), float(d1)};
        const std::vector<n60_headroom_stage> ds = {stage(N60_HEADROOM_STAGE_DEVIATION, dev)};
        const auto r = run(fs, {path(ds)});
        CHECK(std::fabs(r.peak_gain_db - 12.0) < 0.02 && std::fabs(r.peak_hz / offGrid(low) - 1.0) < 0.002,
              "fs %.0f deviation section at %.0f Hz reads %.4f at %.2f", fs, low, r.peak_gain_db, r.peak_hz);
        int rc = 0;
        const std::vector<float> four(dev.begin(), dev.end() - 1);
        const std::vector<n60_headroom_stage> bad = {stage(N60_HEADROOM_STAGE_DEVIATION, four)};
        run(fs, {path(bad)}, false, {}, 0.0, &rc);
        CHECK(rc == N60_HEADROOM_ERR_STAGE, "short deviation section %d", rc);
    }
}

// A FIR has no centre to add: the peak of a sharp resonance is closed in on.
static void testNarrowFirPeak(double fs) {
    const double w0 = 2.0 * M_PI * offGrid(1000.0) / fs, decay = w0 / 40.0;  // about Q 20
    std::vector<float> h(size_t(14.0 / decay));
    for (size_t i = 0; i < h.size(); ++i) h[i] = float(2.0 * decay * std::exp(-decay * double(i)) * std::cos(w0 * double(i)));
    n60_headroom_stage f{};
    f.kind = N60_HEADROOM_STAGE_FIR;
    f.tap_count = uint32_t(h.size());
    f.taps = h.data();
    double top = 0;
    for (double k = -0.01; k <= 0.01; k += 0.0004) {
        double re = 0, im = 0;
        for (size_t i = 0; i < h.size(); ++i) {
            re += h[i] * std::cos(w0 * (1.0 + k) * double(i));
            im += h[i] * std::sin(w0 * (1.0 + k) * double(i));
        }
        top = std::max(top, std::hypot(re, im));
    }
    const auto r = run(fs, {path({f})});
    CHECK(r.peak_gain_db >= toDb(top) - 1e-3 && r.peak_gain_db < toDb(top) + 0.01, "fs %.0f FIR reads %.4f, dense scan %.4f", fs, r.peak_gain_db, toDb(top));
}

// E33 G119: the first-order types 11..14 are bounded as the graph plays them; 9, 10 and 15 stay refused.
static void testFirstOrderTypes(double fs) {
    const double expect[4] = {9.0, 9.0, 0.0, 0.0};
    for (int i = 0; i < 4; ++i) {
        std::vector<float> peq = {static_cast<float>(11 + i), 1000.0f, 9.0f, 0.7071f};
        std::vector<n60_headroom_stage> st = {stage(N60_HEADROOM_STAGE_PEQ, peq)};
        const n60_headroom_result r = run(fs, {path(st)});
        CHECK(std::fabs(r.peak_gain_db - expect[i]) < 0.1, "type %d at %.0f: %.4f", 11 + i, fs, r.peak_gain_db);
    }
    for (float type : {9.0f, 10.0f, 15.0f}) {
        std::vector<float> peq = {type, 1000.0f, 0.0f, 0.7071f};
        std::vector<n60_headroom_stage> st = {stage(N60_HEADROOM_STAGE_PEQ, peq)};
        int code = 0;
        run(fs, {path(st)}, false, {}, 0.0, &code);
        CHECK(code != 0, "type %.0f accepted", type);
    }
}

int main() {
    CHECK(n60_headroom_abi_version() == N60_HEADROOM_ABI_VERSION, "abi");
    for (double fs : kRates) {
        testConstantInjection(fs);
        testTreatmentInjection(fs);
        testWeightsKeepTheHighestGain(fs);
        testSilentSidePeakAboveOneKilohertz(fs);
        testNarrowBandsReadTheirFullGain(fs);
        testMatchedAndResonantTypes(fs);
        testFirstOrderTypes(fs);
        testOverlappingBands(fs);
        testCoefficientSections(fs);
        testNarrowFirPeak(fs);
        // A +6 dB peaking filter reads +6.0 dB at its centre (640 Hz is on the 1/48-octave grid).
        for (double hz : {640.0, 1000.0}) {
            std::vector<float> peq = {0, static_cast<float>(hz), 6.0f, 1.0f};
            std::vector<n60_headroom_stage> st = {stage(N60_HEADROOM_STAGE_PEQ, peq)};
            const n60_headroom_result r = run(fs, {path(st)});
            CHECK(std::fabs(r.peak_gain_db - 6.0) < 0.05, "%.0f Hz peq at %.0f: %.4f", hz, fs, r.peak_gain_db);
            CHECK(std::fabs(r.peak_hz / hz - 1.0) < 0.02, "peak freq %.1f vs %.0f", r.peak_hz, hz);
            CHECK(std::fabs(r.required_trim_db - 6.5) < 0.05, "required %.3f", r.required_trim_db);
        }
        // A cut-only EQ peaks at about 0 dB (its flat region); the need is just the true-peak margin.
        {
            std::vector<float> peq = {0, 1000.0f, -6.0f, 1.0f};
            std::vector<n60_headroom_stage> st = {stage(N60_HEADROOM_STAGE_PEQ, peq)};
            const n60_headroom_result r = run(fs, {path(st)});
            CHECK(r.peak_gain_db < 0.01 && r.peak_gain_db > -0.1 && std::fabs(r.required_trim_db - std::max(0.0, r.peak_gain_db + 0.5)) < 1e-12, "cut %.3f", r.peak_gain_db);
        }
        // A FIR with a known peak: unit impulse delayed by 5 samples, x 2.0 (+6.02 dB, flat).
        {
            std::vector<float> taps(64, 0.0f);
            taps[5] = 2.0f;
            n60_headroom_stage f{};
            f.kind = N60_HEADROOM_STAGE_FIR;
            f.tap_count = 64;
            f.taps = taps.data();
            const n60_headroom_result r = run(fs, {path({f})});
            CHECK(std::fabs(r.peak_gain_db - 6.0206) < 0.01, "fir flat %.4f", r.peak_gain_db);
            // Two taps 0.5/0.5 is a low pass with unity gain at DC: peak 0 dB at the lowest grid point.
            std::vector<float> lp = {0.5f, 0.5f};
            f.tap_count = 2;
            f.taps = lp.data();
            const n60_headroom_result r2 = run(fs, {path({f})});
            CHECK(std::fabs(r2.peak_gain_db) < 0.01 && r2.peak_hz < 11.0, "fir lowpass %.4f at %.1f", r2.peak_gain_db, r2.peak_hz);
        }
        // Stereo bass into one sub: two identical lanes, Strict and the default model for the coherent front pair.
        {
            std::vector<float> g = {1.0f};
            std::vector<n60_headroom_stage> a = {stage(N60_HEADROOM_STAGE_GAIN, g)};
            const n60_headroom_result strict = run(fs, {path(a), path(a)}, true);
            CHECK(std::fabs(strict.peak_gain_db - 6.0206) < 0.01, "strict %.4f", strict.peak_gain_db);
            const n60_headroom_result front = run(fs, {path(a), path(a)}, false);
            CHECK(std::fabs(front.peak_gain_db - 6.0206) < 0.01, "front pair coherent %.4f", front.peak_gain_db);
            // Two uncorrelated surround lanes add as power: +3.01 dB; Strict makes them +6.02.
            const n60_headroom_result surr = run(fs, {path(a, N60_HEADROOM_COMBINE_POWER), path(a, N60_HEADROOM_COMBINE_POWER)}, false);
            CHECK(std::fabs(surr.peak_gain_db - 3.0103) < 0.01, "surround power %.4f", surr.peak_gain_db);
            const n60_headroom_result surrStrict = run(fs, {path(a, N60_HEADROOM_COMBINE_POWER), path(a, N60_HEADROOM_COMBINE_POWER)}, true);
            CHECK(std::fabs(surrStrict.peak_gain_db - 6.0206) < 0.01, "surround strict %.4f", surrStrict.peak_gain_db);
            // Front pair plus one surround lane: sqrt(2^2 + 1) = sqrt(5), 6.99 dB.
            const n60_headroom_result mix = run(fs, {path(a), path(a), path(a, N60_HEADROOM_COMBINE_POWER)}, false);
            CHECK(std::fabs(mix.peak_gain_db - 20.0 * std::log10(std::sqrt(5.0))) < 0.01, "mixed %.4f", mix.peak_gain_db);
        }
        // Polarity: opposite-polarity lanes cancel when coherent (floor), add as power when uncorrelated.
        {
            std::vector<float> pos = {1.0f}, neg = {-1.0f};
            std::vector<n60_headroom_stage> a = {stage(N60_HEADROOM_STAGE_GAIN, pos)}, b = {stage(N60_HEADROOM_STAGE_GAIN, neg)};
            const n60_headroom_result cancel = run(fs, {path(a), path(b)}, false);
            CHECK(cancel.peak_gain_db < -100.0, "cancel %.2f", cancel.peak_gain_db);
            const n60_headroom_result power = run(fs, {path(a, N60_HEADROOM_COMBINE_POWER), path(b, N60_HEADROOM_COMBINE_POWER)}, false);
            CHECK(std::fabs(power.peak_gain_db - 3.0103) < 0.01, "power ignores polarity %.4f", power.peak_gain_db);
        }
        // Delay: a half-period delay on one of two coherent lanes cancels at that frequency; the peak elsewhere is below +6.02.
        {
            std::vector<float> g = {1.0f};
            const float d = static_cast<float>(fs / 1000.0 / 2.0);  // half a period at 1 kHz
            std::vector<float> dl = {d};
            std::vector<n60_headroom_stage> a = {stage(N60_HEADROOM_STAGE_GAIN, g)};
            std::vector<n60_headroom_stage> b = {stage(N60_HEADROOM_STAGE_DELAY, dl)};
            const n60_headroom_result r = run(fs, {path(a), path(b)}, false);
            CHECK(r.peak_gain_db <= 6.0207 && r.peak_gain_db > 5.9, "delay peak %.4f", r.peak_gain_db);
            // A delay of exactly half a period of a 100 Hz grid-ish tone: a sub-sample-period delay does not change the DC-side peak.
            std::vector<float> one = {1.0f};
            n60_headroom_stage dz = stage(N60_HEADROOM_STAGE_DELAY, one);
            const n60_headroom_result r2 = run(fs, {path({dz})});
            CHECK(std::fabs(r2.peak_gain_db) < 0.001, "pure delay is flat %.5f", r2.peak_gain_db);
        }
        // Dynamic EQ counts its maximum boost: static +2, boost direction, max boost +6 -> +8 dB.
        {
            std::vector<float> dq = {0.0f, 0, 640.0f, 1.0f, 2.0f, -30.0f, 2.0f, -12.0f, 10.0f, 100.0f, 1.0f, -40.0f, 2.0f, 6.0f, 0.0f, 20.0f};
            std::vector<n60_headroom_stage> st = {stage(N60_HEADROOM_STAGE_DYN_EQ, dq)};
            const n60_headroom_result r = run(fs, {path(st)});
            CHECK(std::fabs(r.peak_gain_db - 8.0) < 0.05, "dyn eq max boost %.4f", r.peak_gain_db);
            // Direction cut: only the static gain counts.
            dq[1 + 9] = 0.0f;
            const n60_headroom_result r2 = run(fs, {path(st)});
            CHECK(std::fabs(r2.peak_gain_db - 2.0) < 0.05, "dyn eq cut direction %.4f", r2.peak_gain_db);
        }
        // Compressor make-up counts; a tail chain (output gain) subtracts; the ceiling moves the need.
        {
            std::vector<float> comp = {-20.0f, 4.0f, 6.0f, 10.0f, 100.0f, 3.0f, 0.0f, 0.0f, 0.0f, 0.0f};
            std::vector<n60_headroom_stage> st = {stage(N60_HEADROOM_STAGE_COMPRESSOR, comp)};
            std::vector<float> trim = {static_cast<float>(std::pow(10.0, -2.0 / 20.0))};
            std::vector<n60_headroom_stage> tail = {stage(N60_HEADROOM_STAGE_GAIN, trim)};
            const n60_headroom_result r = run(fs, {path(st)}, false, tail, -1.0);
            CHECK(std::fabs(r.peak_gain_db - 1.0) < 0.01, "makeup +3 then -2: %.4f", r.peak_gain_db);
            CHECK(std::fabs(r.required_trim_db - 2.5) < 0.01, "need = 1 + 0.5 + 1 = %.4f", r.required_trim_db);
        }
        // A BIQUAD cascade (a unity gain 2nd-order section: b = a) is flat.
        {
            std::vector<float> bq = {1.0f, 0.5f, 0.25f, 0.5f, 0.25f};
            std::vector<n60_headroom_stage> st = {stage(N60_HEADROOM_STAGE_BIQUAD, bq)};
            const n60_headroom_result r = run(fs, {path(st)});
            CHECK(std::fabs(r.peak_gain_db) < 1e-6, "biquad flat %.9f", r.peak_gain_db);
        }
        // LINKWITZ: f0 30 Hz Q 0.9 to fp 20 Hz Q 0.5; the low-frequency gain is (f0/fp)^2 = 7.04 dB at DC and the peak is
        // read at the grid's lowest frequency (10 Hz) at every rate, including 384 kHz where float biquad coefficients fail.
        {
            std::vector<float> lt = {30.0f, 0.9f, 20.0f, 0.5f};
            std::vector<n60_headroom_stage> st = {stage(N60_HEADROOM_STAGE_LINKWITZ, lt)};
            const n60_headroom_result r = run(fs, {path(st)});
            CHECK(r.peak_gain_db > 4.0 && r.peak_gain_db < 8.5 && r.peak_hz < 12.0, "linkwitz peak %.3f at %.2f Hz", r.peak_gain_db, r.peak_hz);
        }
        // A high shelf whose corner is near the top keeps rising above 0.45 fs; its plateau at fs / 2 is the whole boost.
        for (const float corner : {0.41f, 0.45f}) {
            std::vector<float> shelf = {2, static_cast<float>(corner * fs), 12.0f, 0.7f};
            std::vector<n60_headroom_stage> st = {stage(N60_HEADROOM_STAGE_PEQ, shelf)};
            const n60_headroom_result r = run(fs, {path(st)});
            CHECK(std::fabs(r.peak_gain_db - 12.0) < 0.05, "high shelf at %.2f fs reads %.3f", corner, r.peak_gain_db);
        }
        // Grid: 10 Hz to 0.45 fs at 48 steps per octave, and one point just below fs / 2.
        {
            std::vector<float> g = {1.0f};
            std::vector<n60_headroom_stage> a = {stage(N60_HEADROOM_STAGE_GAIN, g)};
            const n60_headroom_result r = run(fs, {path(a)});
            const double expect = std::floor(48.0 * std::log2(0.45 * fs / 10.0)) + 1.0;
            CHECK(std::fabs(r.grid_points - expect) <= 1.0, "grid %u vs %.0f", r.grid_points, expect);
            CHECK(std::fabs(r.true_peak_margin_db - 0.5) < 1e-12, "margin");
        }
    }
    // A long FIR (262,144 taps, an exponentially decaying random filter): the peak equals the maximum of a direct DFT.
    {
        const uint32_t n = N60_HEADROOM_MAX_FIR_TAPS;
        std::vector<float> h(n);
        uint32_t seed = 12345;
        for (uint32_t i = 0; i < n; ++i) {
            seed = seed * 1664525u + 1013904223u;
            const double u = (static_cast<double>(seed >> 8) / 16777216.0) * 2.0 - 1.0;
            h[i] = static_cast<float>(u * std::exp(-static_cast<double>(i) / 20000.0));
        }
        n60_headroom_stage f{};
        f.kind = N60_HEADROOM_STAGE_FIR;
        f.tap_count = n;
        f.taps = h.data();
        const n60_headroom_result r = run(48000.0, {path({f})});
        // Independent check at the reported peak frequency with a long-double DFT.
        long double re = 0, im = 0;
        const long double w = 2.0L * 3.14159265358979323846L * r.peak_hz / 48000.0L;
        for (uint32_t i = 0; i < n; ++i) {
            re += h[i] * cosl(w * i);
            im -= h[i] * sinl(w * i);
        }
        const double ref = 20.0 * std::log10(std::sqrt(static_cast<double>(re * re + im * im)));
        CHECK(std::fabs(ref - r.peak_gain_db) < 0.01, "long fir %.4f vs %.4f", r.peak_gain_db, ref);
    }
    // Refusals.
    {
        int rc = 0;
        std::vector<float> bad = {9.0f, 1000.0f, 6.0f, 1.0f};
        std::vector<n60_headroom_stage> st = {stage(N60_HEADROOM_STAGE_PEQ, bad)};
        run(48000.0, {path(st)}, false, {}, 0.0, &rc);
        CHECK(rc == N60_HEADROOM_ERR_STAGE, "bad peq type %d", rc);
        std::vector<n60_headroom_stage> unknown = {stage(99u, {})};
        run(48000.0, {path(unknown)}, false, {}, 0.0, &rc);
        CHECK(rc == N60_HEADROOM_ERR_STAGE, "unknown kind %d", rc);
        run(1000.0, {path({})}, false, {}, 0.0, &rc);
        CHECK(rc == N60_HEADROOM_ERR_ARGUMENT, "bad rate %d", rc);
        n60_headroom_result r{};
        CHECK(n60_headroom_evaluate(nullptr, &r) == N60_HEADROOM_ERR_ARGUMENT, "null");
    }
    if (failures == 0) std::printf("headroom: all checks passed\n");
    return failures == 0 ? 0 : 1;
}
