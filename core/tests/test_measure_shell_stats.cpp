// E21 S15 part 3d (G98): listening-test and capture statistics and the SOFA delay bake, moved from the shell's routing
// and SOFA files. Rate-dependent cases run at the eight standard rates.
#include <cmath>
#include <cstdint>
#include <algorithm>
#include <cstdio>
#include <vector>

#include "n60/measure.h"
#include "n60/sofa.h"

static int failures = 0;
#define CHECK(cond, ...)                                              \
    do {                                                              \
        if (!(cond)) {                                                \
            std::fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
            std::fprintf(stderr, __VA_ARGS__);                        \
            std::fprintf(stderr, "\n");                               \
            ++failures;                                               \
        }                                                             \
    } while (0)

static const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
static const double kPi = 3.14159265358979323846;

static double choose(int n, int k) {
    double c = 1;
    for (int i = 1; i <= k; ++i) c = c * (n - k + i) / i;
    return c;
}

static void testBinomial() {
    CHECK(std::isnan(n60_measure_binomial_tail_p(0, 0)), "total 0");
    CHECK(std::isnan(n60_measure_binomial_tail_p(0, 129)), "total 129");
    CHECK(std::isnan(n60_measure_binomial_tail_p(11, 10)), "correct > total");
    CHECK(n60_measure_binomial_tail_p(0, 16) == 1.0, "zero correct is certain");
    CHECK(std::fabs(n60_measure_binomial_tail_p(16, 16) - std::pow(0.5, 16)) < 1e-18, "all correct");
    // 12 of 16: sum_{k=12}^{16} C(16,k) / 2^16 = (1820 + 560 + 120 + 16 + 1) / 65536.
    CHECK(std::fabs(n60_measure_binomial_tail_p(12, 16) - 2517.0 / 65536.0) < 1e-15, "12 of 16");
    for (int n = 1; n <= 40; ++n)
        for (int c = 0; c <= n; ++c) {
            double want = 0;
            for (int k = c; k <= n; ++k) want += choose(n, k);
            want /= std::pow(2.0, n);
            const double got = n60_measure_binomial_tail_p(uint32_t(c), uint32_t(n));
            CHECK(std::fabs(got - want) <= 1e-12 * std::fmax(1.0, want), "n %d c %d got %g want %g", n, c, got, want);
        }
    CHECK(n60_measure_binomial_tail_p(64, 128) > 0.5 && n60_measure_binomial_tail_p(64, 128) < 0.6, "half of 128");
}

static void testImpulseSNR() {
    CHECK(n60_measure_impulse_snr_db(nullptr, 1024) == 0, "null");
    std::vector<float> shortIR(127, 0.0f);
    shortIR[0] = 1;
    CHECK(n60_measure_impulse_snr_db(shortIR.data(), shortIR.size()) == 0, "half under 64");
    std::vector<float> clean(1024, 0.0f);
    clean[10] = 0.5f;
    CHECK(std::isinf(n60_measure_impulse_snr_db(clean.data(), clean.size())), "silent tail is infinite");
    std::vector<float> silent(1024, 0.0f);
    CHECK(n60_measure_impulse_snr_db(silent.data(), silent.size()) == 0, "silent response");
    // Peak 1 and a tail of constant 0.001 magnitude: 60 dB. The tail sits in [384, 512) of a 1024-sample response.
    std::vector<float> noisy(1024, 0.0f);
    noisy[3] = -1.0f;
    for (size_t i = 384; i < 512; ++i) noisy[i] = (i % 2) ? 0.001f : -0.001f;
    CHECK(std::fabs(n60_measure_impulse_snr_db(noisy.data(), noisy.size()) - 60.0) < 1e-3, "60 dB");
    std::vector<float> corrupt = noisy;
    corrupt[400] = NAN;
    CHECK(n60_measure_impulse_snr_db(corrupt.data(), corrupt.size()) == 0, "non-finite tail is not a perfect tail");
    // Samples past the first half are ignored.
    for (size_t i = 512; i < 1024; ++i) noisy[i] = 10.0f;
    CHECK(std::fabs(n60_measure_impulse_snr_db(noisy.data(), noisy.size()) - 60.0) < 1e-3, "second half ignored");
}

static void testGridAndBandLevel() {
    CHECK(n60_measure_octave_grid(0, 2000, 12, nullptr, 0) == 0, "zero low");
    CHECK(n60_measure_octave_grid(500, 2000, 0, nullptr, 0) == 0, "zero per octave");
    const uint64_t n = n60_measure_octave_grid(500, 2000, 12, nullptr, 0);
    CHECK(n == 25, "two octaves at 1/12 gives 25 points, got %llu", (unsigned long long)n);
    std::vector<double> grid(n);
    CHECK(n60_measure_octave_grid(500, 2000, 12, grid.data(), n) == n, "fill");
    CHECK(grid[0] == 500 && std::fabs(grid[n - 1] - 2000) < 1e-6 && std::fabs(grid[12] - 1000) < 1e-9, "grid ends");
    double tiny[3] = {0, 0, 0};
    CHECK(n60_measure_octave_grid(500, 2000, 12, tiny, 3) == 25 && tiny[2] > tiny[1], "capacity limits writes");

    for (double rate : kRates) {
        const float unit = 1.0f;
        CHECK(std::fabs(n60_measure_fir_band_level_db(&unit, 1, rate, 500, 2000, 12)) < 1e-12, "unit impulse 0 dB @%g", rate);
        const float half = 0.5f;
        CHECK(std::fabs(n60_measure_fir_band_level_db(&half, 1, rate, 500, 2000, 12) + 20 * std::log10(2.0)) < 1e-9,
              "half gain -6 dB @%g", rate);
        // A pure delay keeps the level.
        std::vector<float> delayed(64, 0.0f);
        delayed[37] = 0.25f;
        CHECK(std::fabs(n60_measure_fir_band_level_db(delayed.data(), delayed.size(), rate, 500, 2000, 12) -
                        20 * std::log10(0.25)) < 1e-9, "delay @%g", rate);
        // Two-tap average: |H|^2 = cos^2(pi f / rate); the mean over the grid.
        const float avg[2] = {0.5f, 0.5f};
        double want = 0;
        for (double f : grid) want += std::pow(std::cos(kPi * f / rate), 2);
        want = 10 * std::log10(want / double(grid.size()));
        CHECK(std::fabs(n60_measure_fir_band_level_db(avg, 2, rate, 500, 2000, 12) - want) < 1e-9, "average @%g", rate);
    }
    const float zero = 0;
    CHECK(std::isinf(n60_measure_fir_band_level_db(&zero, 1, 48000, 500, 2000, 12)), "silent FIR");
    CHECK(std::isinf(n60_measure_fir_band_level_db(nullptr, 0, 48000, 500, 2000, 12)), "no taps");

    const double db[3] = {0, 10, -10};
    CHECK(std::fabs(n60_measure_power_mean_from_db(db, 3) - (1 + 10 + 0.1) / 3) < 1e-12, "power mean");
    CHECK(n60_measure_power_mean_from_db(nullptr, 0) == 0, "power mean empty");
}

// Reference: the scatter loop NativeSOFAImporter ran before the move, accumulated in double.
static std::vector<double> scatterBake(const std::vector<float> &in, double delay, int radius, int lead, size_t outCount) {
    std::vector<double> out(outCount, 0.0);
    const double rounded = std::round(delay);
    if (std::fabs(delay - rounded) <= 1e-9) {
        for (size_t i = 0; i < in.size(); ++i) out[size_t(rounded) + lead + i] = in[i];
        return out;
    }
    auto sinc = [](double x) { return std::fabs(x) < 1e-12 ? 1.0 : std::sin(kPi * x) / (kPi * x); };
    auto lanczos = [&](double x) {
        if (std::fabs(x) < 1e-12) return 1.0;
        if (std::fabs(x) >= radius) return 0.0;
        return sinc(x) * sinc(x / radius);
    };
    const int integer = int(std::floor(delay));
    const double fraction = delay - integer;
    std::vector<double> w;
    for (int o = -(radius - 1); o <= radius; ++o) w.push_back(lanczos(o - fraction));
    double sum = 0;
    for (double v : w) sum += v;
    for (double &v : w) v /= sum;
    for (size_t i = 0; i < in.size(); ++i)
        for (int t = 0; t < int(w.size()); ++t) {
            const long j = long(i) + integer + (t - (radius - 1)) + lead;
            if (j < 0 || j >= long(outCount)) continue;
            out[size_t(j)] += double(in[i]) * w[size_t(t)];
        }
    return out;
}

static void testSOFABake() {
    std::vector<float> in(48);
    for (size_t i = 0; i < in.size(); ++i) in[i] = float(std::sin(0.37 * double(i)) * std::exp(-0.05 * double(i)));
    const size_t outCount = in.size() + 40;
    std::vector<float> out(outCount, 9.0f);

    // Integer delay: an exact shift by delay + lead.
    CHECK(N60SOFABakeDelay(in.data(), in.size(), 5.0, 0, 0, 1e-9, out.data(), out.size()) == N60_SOFA_BAKE_OK, "shift");
    for (size_t j = 0; j < outCount; ++j)
        CHECK(out[j] == ((j >= 5 && j < 5 + in.size()) ? in[j - 5] : 0.0f), "shift sample %zu", j);
    CHECK(N60SOFABakeDelay(in.data(), in.size(), 3.0, 8, 7, 1e-9, out.data(), out.size()) == N60_SOFA_BAKE_OK, "lead");
    CHECK(out[10] == in[0] && out[9] == 0, "integer delay with lead");
    CHECK(N60SOFABakeDelay(in.data(), in.size(), 41.0, 0, 0, 1e-9, out.data(), out.size()) == N60_SOFA_BAKE_TOO_LONG,
          "shift past the end");

    // Fractional delays match the former scatter loop bit for bit after the cast to float.
    const double delays[] = {0.25, 1.5, 3.999, 7.123456, 12.75};
    for (double d : delays) {
        const auto want = scatterBake(in, d, 8, 7, outCount);
        CHECK(N60SOFABakeDelay(in.data(), in.size(), d, 8, 7, 1e-9, out.data(), out.size()) == N60_SOFA_BAKE_OK,
              "bake %g", d);
        for (size_t j = 0; j < outCount; ++j)
            CHECK(out[j] == float(want[j]), "delay %g sample %zu got %.9g want %.9g", d, j, out[j], float(want[j]));
    }
    // Unit DC gain: a constant input keeps its level in the fully covered middle.
    std::vector<float> dc(64, 1.0f);
    std::vector<float> dcOut(64 + 32);
    CHECK(N60SOFABakeDelay(dc.data(), dc.size(), 2.3, 8, 7, 1e-9, dcOut.data(), dcOut.size()) == N60_SOFA_BAKE_OK, "dc");
    for (size_t j = 30; j < 60; ++j) CHECK(std::fabs(dcOut[j] - 1.0f) < 1e-6f, "dc gain at %zu: %g", j, dcOut[j]);

    CHECK(N60SOFABakeDelay(in.data(), in.size(), -1.0, 8, 7, 1e-9, out.data(), out.size()) == N60_SOFA_BAKE_INVALID_DELAY,
          "negative");
    CHECK(N60SOFABakeDelay(in.data(), in.size(), NAN, 8, 7, 1e-9, out.data(), out.size()) == N60_SOFA_BAKE_INVALID_DELAY,
          "nan");
    CHECK(N60SOFABakeDelay(in.data(), in.size(), 1.5, 0, 0, 1e-9, out.data(), out.size()) == N60_SOFA_BAKE_INVALID_DELAY,
          "fractional with zero radius");
    std::vector<float> bad = in;
    bad[4] = INFINITY;
    CHECK(N60SOFABakeDelay(bad.data(), bad.size(), 2.0, 0, 0, 1e-9, out.data(), out.size()) == N60_SOFA_BAKE_NON_FINITE,
          "non-finite shift");
    CHECK(N60SOFABakeDelay(bad.data(), bad.size(), 2.5, 8, 7, 1e-9, out.data(), out.size()) == N60_SOFA_BAKE_NON_FINITE,
          "non-finite bake");
}


// Reference: FrequencyResponseImporter's Swift interpolation and box reduction before the move (E21 S15 part 3i,
// G113), written out independently here.
static double refInterp(const std::vector<double> &f, const std::vector<double> &v, double hz) {
    if (hz <= f[0]) return v[0];
    if (hz >= f.back()) return v.back();
    size_t lo = 0, hi = f.size() - 1;
    while (hi - lo > 1) {
        const size_t mid = (lo + hi) / 2;
        if (f[mid] <= hz) lo = mid; else hi = mid;
    }
    return v[lo] + std::log(hz / f[lo]) / std::log(f[hi] / f[lo]) * (v[hi] - v[lo]);
}

static void testImportedResponseGrids() {
    // The 1/48-octave 20 Hz to 20 kHz reference grid: 479 points, ends within half a step of 20 kHz.
    const uint64_t n = n60_measure_log_grid(20, 20000, 48, nullptr, 0);
    CHECK(n == 479, "1/48 octave grid has 479 points, got %llu", (unsigned long long)n);
    std::vector<double> grid(n);
    CHECK(n60_measure_log_grid(20, 20000, 48, grid.data(), n) == n, "fill");
    CHECK(grid[0] == 20 && std::fabs(std::log2(grid[n - 1] / 20000)) <= 0.5 / 48 && std::fabs(grid[48] - 40) < 1e-12, "grid ends");
    for (uint64_t i = 0; i < n; ++i) CHECK(grid[i] == 20 * std::pow(2.0, double(i) / 48), "grid point %llu", (unsigned long long)i);
    CHECK(n60_measure_log_grid(0, 20000, 48, nullptr, 0) == 0, "zero low");
    CHECK(n60_measure_log_grid(20, 10, 48, nullptr, 0) == 0, "inverted range");
    CHECK(n60_measure_log_grid(20, 20000, 0, nullptr, 0) == 0, "zero per octave");
    CHECK(n60_measure_log_grid(20, NAN, 48, nullptr, 0) == 0, "NaN high");
    CHECK(n60_measure_log_grid(100, 100, 12, nullptr, 0) == 1, "one point");
    double two[2] = {0, 0};
    CHECK(n60_measure_log_grid(20, 20000, 48, two, 2) == 479 && two[1] > two[0], "capacity limits writes");

    // Clamped interpolation: ends, exact log-linear midpoint, repeated frequency, NaN, one point.
    const std::vector<double> f = {100, 1000, 1000, 10000}, v = {0, 10, 12, -8};
    const double at[] = {10, 100, std::sqrt(100.0 * 1000.0), 1000, 3000, 10000, 50000, NAN};
    double out[8];
    CHECK(n60_measure_log_interp_clamped(f.data(), v.data(), 4, at, 8, out) == N60_MEASURE_OK, "interp ok");
    CHECK(out[0] == 0 && out[1] == 0 && std::fabs(out[2] - 5) < 1e-12, "low clamp and log midpoint %g", out[2]);
    CHECK(out[3] == 12 && out[5] == -8 && out[6] == -8 && std::isnan(out[7]), "repeat reads last copy, high clamp, NaN");
    CHECK(std::fabs(out[4] - (12 + std::log(3.0) / std::log(10.0) * -20)) < 1e-12, "upper segment %g", out[4]);
    const double one = 4;
    double o1 = 0;
    CHECK(n60_measure_log_interp_clamped(f.data(), &one, 1, &at[3], 1, &o1) == N60_MEASURE_OK && o1 == 4, "one point");
    CHECK(n60_measure_log_interp_clamped(nullptr, v.data(), 4, at, 1, out) == N60_MEASURE_ERR_ARGUMENT, "null");
    CHECK(n60_measure_log_interp_clamped(f.data(), v.data(), 0, at, 1, out) == N60_MEASURE_ERR_ARGUMENT, "empty");
    CHECK(n60_measure_log_interp_clamped(f.data(), v.data(), 4, nullptr, 0, nullptr) == N60_MEASURE_OK, "no points");

    // Normalisation to 0 dB at 1 kHz, in place.
    std::vector<double> nf = {20, 500, 2000, 20000}, nv = {6, 3, 1, -6};
    std::vector<double> want(4);
    const double off = refInterp(nf, nv, 1000);
    for (int i = 0; i < 4; ++i) want[i] = nv[i] - off;
    CHECK(n60_measure_normalise_at(nf.data(), nv.data(), 4, 1000, nv.data()) == N60_MEASURE_OK, "normalise");
    for (int i = 0; i < 4; ++i) CHECK(std::fabs(nv[i] - want[i]) < 1e-12, "normalised %d", i);
    CHECK(std::fabs(refInterp(nf, nv, 1000)) < 1e-12, "0 dB at 1 kHz");
    CHECK(n60_measure_normalise_at(nf.data(), nullptr, 4, 1000, nv.data()) == N60_MEASURE_ERR_ARGUMENT, "null db");

    // Reduction of an FFT-bin response at each standard rate matches the box-average reference exactly, and a
    // log-linear ramp survives it to rounding.
    for (double rate : kRates) {
        const size_t bins = 16384;
        std::vector<double> rf, rv, ramp;
        for (size_t k = 1; k < bins; ++k) {
            const double hz = rate * double(k) / double(2 * bins);
            rf.push_back(hz);
            rv.push_back(3 * std::sin(0.002 * double(k)) + 0.5 * std::cos(0.37 * double(k)));
            ramp.push_back(6 * std::log2(hz / 1000));
        }
        std::vector<double> of(n), ov(n), rampF(n), rampV(n);
        const uint64_t m = n60_measure_reduce_to_grid(rf.data(), rv.data(), rf.size(), grid.data(), n, 48, of.data(), ov.data());
        const double half = std::pow(2.0, 0.5 / 48);
        std::vector<double> wf, wv;
        for (double g : grid) {
            if (g < rf[0] / half || g > rf.back() * half) continue;
            double sum = 0;
            int c = 0;
            for (size_t j = 0; j < rf.size(); ++j)
                if (rf[j] >= g / half && rf[j] <= g * half) { sum += rv[j]; ++c; }
            wf.push_back(g);
            wv.push_back(c > 0 ? sum / c : refInterp(rf, rv, g));
        }
        CHECK(m == wf.size(), "reduced count @%g: %llu vs %zu", rate, (unsigned long long)m, wf.size());
        for (size_t i = 0; i < wf.size() && i < m; ++i)
            CHECK(of[i] == wf[i] && std::fabs(ov[i] - wv[i]) < 1e-12, "reduced point %zu @%g", i, rate);
        const uint64_t mr = n60_measure_reduce_to_grid(rf.data(), ramp.data(), rf.size(), grid.data(), n, 48,
                                                       rampF.data(), rampV.data());
        CHECK(mr == m, "ramp count @%g", rate);
        // Low grid points between sparse bins take the interpolation (exact on a ramp); a box holds points at most half
        // a grid step (1/96 octave, 6/96 dB on this ramp) from its centre, so its mean is that close to the ramp.
        for (uint64_t i = 0; i < mr; ++i)
            CHECK(std::fabs(rampV[i] - 6 * std::log2(rampF[i] / 1000)) <= 6.0 / 96 + 1e-9, "ramp %llu @%g: %g", (unsigned long long)i, rate, rampV[i]);
    }
    // A narrow response (100 Hz to 5 kHz, 2000 points) skips the grid points outside it: the first reduced point is
    // the first grid point within half a step of 100 Hz and the last the last within half a step of 5 kHz.
    {
        std::vector<double> nf, nv;
        for (int k = 0; k < 2000; ++k) {
            nf.push_back(100 * std::pow(50.0, double(k) / 1999));
            nv.push_back(std::sin(0.01 * k));
        }
        std::vector<double> of(n), ov(n);
        const uint64_t m = n60_measure_reduce_to_grid(nf.data(), nv.data(), nf.size(), grid.data(), n, 48, of.data(), ov.data());
        const double half = std::pow(2.0, 0.5 / 48);
        std::vector<double> wf, wv;
        for (double g : grid) {
            if (g < nf[0] / half || g > nf.back() * half) continue;
            double sum = 0;
            int c = 0;
            for (size_t j = 0; j < nf.size(); ++j)
                if (nf[j] >= g / half && nf[j] <= g * half) { sum += nv[j]; ++c; }
            wf.push_back(g);
            wv.push_back(c > 0 ? sum / c : refInterp(nf, nv, g));
        }
        CHECK(m == wf.size() && m > 2 && m < n, "narrow count %llu vs %zu", (unsigned long long)m, wf.size());
        CHECK(m > 0 && of[0] >= 100 / half && of[0] / std::pow(2.0, 1.0 / 48) < 100 / half, "narrow first %g", of[0]);
        CHECK(m > 0 && of[m - 1] <= 5000 * half && of[m - 1] * std::pow(2.0, 1.0 / 48) > 5000 * half, "narrow last");
        for (size_t i = 0; i < wf.size() && i < m; ++i)
            CHECK(of[i] == wf[i] && std::fabs(ov[i] - wv[i]) < 1e-12, "narrow point %zu", i);
    }
    std::vector<double> of(n), ov(n);
    CHECK(n60_measure_reduce_to_grid(nullptr, nullptr, 0, grid.data(), n, 48, of.data(), ov.data()) == 0, "empty reduce");

    CHECK(n60_measure_db_to_gain(0) == 1 && std::fabs(n60_measure_db_to_gain(-20) - 0.1) < 1e-15 &&
          std::fabs(n60_measure_db_to_gain(6) - std::pow(10.0, 0.3)) < 1e-15, "dB to gain");
}

// ---- E21 S15 part 3j (G115): room correction post-apply verifier ----
// Reference: the Swift loops of RoomCorrectionPostApply(Multi).swift before the move, transcribed line for line.
static std::vector<double> refCentres(double low, double high, int per, double rate) {
    const double top = std::fmin(high, 0.4 * rate);
    std::vector<double> out;
    int k = int(std::ceil(std::log2(low / 1000) * per));
    while (true) {
        const double f = 1000 * std::pow(2.0, double(k) / per);
        if (f > top) break;
        out.push_back(f);
        ++k;
    }
    return out;
}

static bool refBanded(const std::vector<float> &x, double origin, int pre, double seconds, double rate, int per,
                      const std::vector<double> &centres, std::vector<double> &mag, std::vector<double> &gdOut) {
    const int start = std::max(0, int(std::floor(origin)) - pre);
    const int end = std::min(int(x.size()), int(origin) + int(seconds * rate));
    if (end - start <= 16) return false;
    const int sub = 4;
    const double halfBand = std::pow(2.0, 1.0 / double(2 * per));
    const int count = end - start;
    std::vector<double> times(count);
    for (int i = 0; i < count; ++i) times[i] = double(start + i) - origin;
    mag.clear();
    gdOut.clear();
    for (double centre : centres) {
        double power = 0, gd = 0;
        for (int j = 0; j < sub; ++j) {
            const double f = centre / halfBand * std::pow(halfBand * halfBand, (double(j) + 0.5) / double(sub));
            const double w = 2 * kPi * f / rate;
            const double stepRe = std::cos(w), stepIm = -std::sin(w);
            double re = 0, im = 0, nRe = 0, nIm = 0;
            double phRe = std::cos(w * times[0]), phIm = -std::sin(w * times[0]);
            for (int i = 0; i < count; ++i) {
                const double v = double(x[start + i]);
                re += v * phRe;
                im += v * phIm;
                nRe += v * times[i] * phRe;
                nIm += v * times[i] * phIm;
                const double r = phRe * stepRe - phIm * stepIm;
                phIm = phRe * stepIm + phIm * stepRe;
                phRe = r;
            }
            const double p = re * re + im * im;
            power += p;
            if (p > 0) gd += (nRe * re + nIm * im) / p;
        }
        mag.push_back(10 * std::log10(std::fmax(power / double(sub), 1e-30)));
        gdOut.push_back(gd / double(sub) / rate);
    }
    return true;
}

// A decaying two-reflection impulse with its direct arrival at `arrival` frames (sub-sample by a linear split).
static std::vector<float> roomImpulse(double rate, double arrival, double seconds) {
    std::vector<float> h(size_t(seconds * rate), 0.0f);
    const int a = int(arrival);
    const double frac = arrival - a;
    h[a] = float(1 - frac);
    h[a + 1] += float(frac);
    const int r1 = a + int(0.0031 * rate), r2 = a + int(0.0117 * rate);
    if (r1 < int(h.size())) h[r1] += -0.45f;
    if (r2 < int(h.size())) h[r2] += 0.3f;
    uint32_t seed = 12345;
    for (size_t i = size_t(a) + 2; i < h.size(); ++i) {
        seed = seed * 1664525u + 1013904223u;
        const double noise = (double(seed >> 8) / double(1u << 24) - 0.5) * 0.02;
        h[i] += float(noise * std::exp(-double(i - a) / (0.05 * rate)));
    }
    return h;
}

static void testPostApply() {
    for (double rate : kRates) {
        // Other band densities and the shared top.
        for (int per : {1, 3, 12, 24}) {
            const auto w = refCentres(25, 16000, per, rate);
            std::vector<double> got(w.size());
            bool close = n60_measure_postapply_centres(25, 16000, uint32_t(per), rate, got.data(), got.size()) == w.size();
            for (size_t i = 0; close && i < w.size(); ++i) close = std::fabs(got[i] - w[i]) <= 1e-14 * w[i];
            CHECK(close, "centres at %d per octave, %g", per, rate);
        }
        CHECK(n60_measure_postapply_top_hz(20000, rate) == std::fmin(20000, 0.4 * rate), "top at %g", rate);
        // Centres.
        const auto want = refCentres(20, 20000, 6, rate);
        const uint64_t n = n60_measure_postapply_centres(20, 20000, 6, rate, nullptr, 0);
        CHECK(n == want.size(), "centre count at %g: %llu vs %zu", rate, (unsigned long long)n, want.size());
        std::vector<double> centres(n);
        CHECK(n60_measure_postapply_centres(20, 20000, 6, rate, centres.data(), n) == n, "centres write");
        bool same = true;
        // Not bit-exact: the reference here has constant arguments, so clang-cl folds its pow() at compile time with the
        // host libm while the core calls UCRT pow() at run time; the two may differ by an ulp or two. 1e-14 relative is
        // ~45 ulp, far below any band edge that matters, and the core itself is deterministic per toolchain.
        for (uint64_t i = 0; i < n && i < want.size(); ++i)
            same = same && std::fabs(centres[i] - want[i]) <= 1e-14 * want[i];
        CHECK(same, "centres match the reference to 1e-14 relative at %g", rate);
        CHECK(centres.back() <= 0.4 * rate + 1e-9, "top under 0.4 rate at %g", rate);

        // Banded response: bit-exact against the old loop, and a pure delay of 3 frames reads 3 / rate.
        const double origin = 0.01 * rate + 0.37;
        const auto h = roomImpulse(rate, origin, 0.4);
        std::vector<double> wantMag, wantGD;
        CHECK(refBanded(h, origin, int(0.005 * rate), 0.3, rate, 6, centres, wantMag, wantGD), "reference ran");
        std::vector<double> mag(n), gd(n);
        CHECK(n60_measure_postapply_banded(h.data(), h.size(), origin, int64_t(0.005 * rate), 0.3, rate, 6, centres.data(),
                                           n, mag.data(), gd.data()) == N60_MEASURE_OK,
              "banded ok");
        double worstMag = 0, worstGD = 0;
        for (uint64_t i = 0; i < n; ++i) {
            worstMag = std::fmax(worstMag, std::fabs(mag[i] - wantMag[i]));
            worstGD = std::fmax(worstGD, std::fabs(gd[i] - wantGD[i]));
        }
        CHECK(worstMag <= 1e-12 && worstGD <= 1e-15, "banded parity at %g: %g dB %g s", rate, worstMag, worstGD);

        std::vector<float> delta(size_t(0.4 * rate), 0.0f);
        const int at = int(0.01 * rate);
        delta[size_t(at + 3)] = 1.0f;
        CHECK(n60_measure_postapply_banded(delta.data(), delta.size(), double(at), 64, 0.3, rate, 6, centres.data(), n,
                                           mag.data(), gd.data()) == N60_MEASURE_OK,
              "delta ok");
        double magErr = 0, gdErr = 0;
        for (uint64_t i = 0; i < n; ++i) {
            magErr = std::fmax(magErr, std::fabs(mag[i]));
            gdErr = std::fmax(gdErr, std::fabs(gd[i] - 3.0 / rate));
        }
        CHECK(magErr < 1e-9 && gdErr < 1e-12, "delta reads 0 dB and 3 frames at %g: %g %g", rate, magErr, gdErr);

        // Too short a window and a non-finite sample are refused.
        CHECK(n60_measure_postapply_banded(delta.data(), delta.size(), double(at), 0, 10.0 / rate, rate, 6,
                                           centres.data(), n, mag.data(), gd.data()) ==
                  N60_MEASURE_ERR_UNUSABLE_EXCITATION,
              "short window");
        auto bad = delta;
        bad[5] = NAN;
        CHECK(n60_measure_postapply_banded(bad.data(), bad.size(), double(at), 64, 0.3, rate, 6, centres.data(), n,
                                           mag.data(), gd.data()) == N60_MEASURE_ERR_UNUSABLE_EXCITATION,
              "non-finite");

        // add_path refuses a short window (an arrival at frame 0 leaves no 64-frame lead-in) or a non-finite sample and leaves the totals untouched.
        {
            std::vector<double> fr(n * 12), tr(n * 12, 7.0), ti(n * 12, -7.0);
            n60_measure_postapply_frequencies(centres.data(), n, 6, fr.data());
            CHECK(n60_measure_postapply_add_path(delta.data(), delta.size(), 0.0, double(at), 10.0 / rate, rate,
                                                 fr.data(), fr.size(), nullptr, nullptr, 0, 0, 0, tr.data(), ti.data()) ==
                          N60_MEASURE_ERR_UNUSABLE_EXCITATION &&
                      n60_measure_postapply_add_path(bad.data(), bad.size(), double(at), double(at), 0.3, rate, fr.data(),
                                                     fr.size(), nullptr, nullptr, 0, 0, 0, tr.data(), ti.data()) ==
                          N60_MEASURE_ERR_UNUSABLE_EXCITATION &&
                      n60_measure_postapply_add_path(delta.data(), delta.size(), 1e300, 0, 0.3, rate, fr.data(),
                                                     fr.size(), nullptr, nullptr, 0, 0, 0, tr.data(), ti.data()) ==
                          N60_MEASURE_ERR_UNUSABLE_EXCITATION,
                  "add_path refusals at %g", rate);
            bool untouched = true;
            for (size_t i = 0; i < tr.size(); ++i) untouched = untouched && tr[i] == 7.0 && ti[i] == -7.0;
            CHECK(untouched, "totals untouched at %g", rate);
        }

        // Summed prediction: one unit path with no stage equals the banded single-path response (magnitude), a gain of
        // -6 dB lowers it by 6 dB, and the same path inverted cancels.
        std::vector<double> freqs(n * 12);
        CHECK(n60_measure_postapply_frequencies(centres.data(), n, 6, freqs.data()) == N60_MEASURE_OK, "frequencies");
        const double halfBand = std::pow(2.0, 1.0 / 12.0);
        const double f0 = centres[0] / halfBand * std::pow(halfBand * halfBand, 0.5 / 4.0);
        CHECK(freqs[0] == f0 && freqs[1] == f0 * (1 - 0.002) && freqs[2] == f0 * (1 + 0.002), "triple layout");
        std::vector<double> re(freqs.size(), 0), im(freqs.size(), 0), m(n), g(n);
        CHECK(n60_measure_postapply_add_path(delta.data(), delta.size(), double(at), double(at), 0.3, rate, freqs.data(),
                                             freqs.size(), nullptr, nullptr, -6.0, 0, 0.0, re.data(), im.data()) ==
                  N60_MEASURE_OK,
              "add path");
        CHECK(n60_measure_postapply_reduce(re.data(), im.data(), freqs.data(), n, m.data(), g.data()) == N60_MEASURE_OK,
              "reduce");
        double sixErr = 0, gdSum = 0;
        for (uint64_t i = 0; i < n; ++i) {
            sixErr = std::fmax(sixErr, std::fabs(m[i] - 20 * std::log10(std::pow(10.0, -6.0 / 20))));
            gdSum = std::fmax(gdSum, std::fabs(g[i] - 3.0 / rate));
        }
        CHECK(sixErr < 1e-9, "-6 dB path at %g: %g", rate, sixErr);
        CHECK(gdSum < 2e-9, "phase-difference delay at %g: %g", rate, gdSum);
        // A 1 ms extra delay adds 1 ms of group delay.
        std::fill(re.begin(), re.end(), 0);
        std::fill(im.begin(), im.end(), 0);
        n60_measure_postapply_add_path(delta.data(), delta.size(), double(at), double(at), 0.3, rate, freqs.data(),
                                       freqs.size(), nullptr, nullptr, 0.0, 0, 0.001, re.data(), im.data());
        n60_measure_postapply_reduce(re.data(), im.data(), freqs.data(), n, m.data(), g.data());
        double delayErr = 0;
        for (uint64_t i = 0; i < n; ++i)
            if (centres[i] < 400) delayErr = std::fmax(delayErr, std::fabs(g[i] - (0.001 + 3.0 / rate)));
        CHECK(delayErr < 1e-8, "extra delay at %g: %g", rate, delayErr);
        // Stage response: a flat +3 dB stage with zero phase adds 3 dB.
        std::vector<double> stageDB(freqs.size(), 3.0), stagePhase(freqs.size(), 0.0);
        std::fill(re.begin(), re.end(), 0);
        std::fill(im.begin(), im.end(), 0);
        n60_measure_postapply_add_path(delta.data(), delta.size(), double(at), double(at), 0.3, rate, freqs.data(),
                                       freqs.size(), stageDB.data(), stagePhase.data(), 0.0, 0, 0.0, re.data(), im.data());
        n60_measure_postapply_reduce(re.data(), im.data(), freqs.data(), n, m.data(), g.data());
        double stageErr = 0;
        for (uint64_t i = 0; i < n; ++i) stageErr = std::fmax(stageErr, std::fabs(m[i] - 3.0));
        CHECK(stageErr < 1e-9, "stage gain at %g: %g", rate, stageErr);
        std::fill(re.begin(), re.end(), 0);
        std::fill(im.begin(), im.end(), 0);
        n60_measure_postapply_add_path(h.data(), h.size(), origin, origin, 0.3, rate, freqs.data(), freqs.size(), nullptr,
                                       nullptr, 0.0, 0, 0.0, re.data(), im.data());
        n60_measure_postapply_add_path(h.data(), h.size(), origin, origin, 0.3, rate, freqs.data(), freqs.size(), nullptr,
                                       nullptr, 0.0, 1, 0.0, re.data(), im.data());
        n60_measure_postapply_reduce(re.data(), im.data(), freqs.data(), n, m.data(), g.data());
        double loudest = -400;
        for (uint64_t i = 0; i < n; ++i) loudest = std::fmax(loudest, m[i]);
        CHECK(loudest <= -299, "inverted copy cancels at %g: %g", rate, loudest);

        // Combine: the filter's phase difference over f (1 +- eps) becomes its group delay (a 2 ms pure delay).
        std::vector<double> roomDB(n, 1.0), roomGD(n, 0.004), filterDB(n, -2.0), phase(3 * n), outDB(n), outGD(n);
        for (uint64_t i = 0; i < n; ++i) {
            phase[i] = -2 * kPi * centres[i] * 0.002;
            phase[n + i] = -2 * kPi * centres[i] * (1 - 0.002) * 0.002;
            phase[2 * n + i] = -2 * kPi * centres[i] * (1 + 0.002) * 0.002;
        }
        CHECK(n60_measure_postapply_combine(roomDB.data(), roomGD.data(), filterDB.data(), phase.data(), centres.data(), n,
                                            outDB.data(), outGD.data()) == N60_MEASURE_OK,
              "combine");
        double combineErr = 0;
        // The wrapped difference is exact while 2 pi c (2 eps) (2 ms) < pi.
        for (uint64_t i = 0; i < n; ++i)
            if (2 * kPi * centres[i] * 0.004 * 0.002 < kPi) combineErr = std::fmax(combineErr, std::fabs(outGD[i] - 0.006));
        CHECK(combineErr < 1e-9 && outDB[0] == -1.0, "combine at %g: %g", rate, combineErr);
    }
    CHECK(n60_measure_postapply_centres(0, 1000, 6, 48000, nullptr, 0) == 0, "zero low");
    CHECK(n60_measure_postapply_centres(20, 1000, 0, 48000, nullptr, 0) == 0, "zero per octave");
    CHECK(n60_measure_postapply_banded(nullptr, 0, 0, 0, 0.3, 48000, 6, nullptr, 0, nullptr, nullptr) ==
              N60_MEASURE_ERR_ARGUMENT,
          "null impulse");

    // Statistics.
    const double gd[] = {0.004, 0.001, 0.010, 0.002};
    CHECK(n60_measure_excess_group_delay(gd, 4) == 0.006, "excess about upper middle (0.004)");
    const double ties[] = {0.002, 0.001, 0.002, 0.002, 0.009};
    CHECK(std::fabs(n60_measure_excess_group_delay(ties, 5) - 0.007) < 1e-15, "excess with ties");
    const double withNaN[] = {0.001, NAN, 0.002};
    CHECK(std::isnan(n60_measure_excess_group_delay(withNaN, 3)), "non-finite group delay reads NaN");
    CHECK(n60_measure_postapply_banded(nullptr, 0, 0, 0, 0.3, INFINITY, 6, nullptr, 0, nullptr, nullptr) ==
              N60_MEASURE_ERR_ARGUMENT,
          "infinite rate");
    CHECK(n60_measure_excess_group_delay(nullptr, 3) == 0 && n60_measure_excess_group_delay(gd, 0) == 0, "excess empty");
    const double pred[] = {0, 1, 2, 3}, meas[] = {5, 6, 7.5, 8};
    double offset = 0, worst = 0;
    CHECK(n60_measure_postapply_shape_error(pred, meas, 4, &offset, &worst) == N60_MEASURE_OK, "shape");
    CHECK(std::fabs(offset - 5.125) < 1e-15 && std::fabs(worst - 0.375) < 1e-15, "shape %g %g", offset, worst);
    CHECK(n60_measure_postapply_shape_error(pred, meas, 0, &offset, &worst) == N60_MEASURE_ERR_ARGUMENT, "shape empty");
    const double a[] = {1, 2, 3}, b[] = {1, 0, 7};
    CHECK(std::fabs(n60_measure_rms_difference(a, b, 3) - std::sqrt(20.0 / 3)) < 1e-15, "rms difference");
    CHECK(n60_measure_rms_difference(a, b, 0) == 0, "rms of nothing");
    const float x[] = {0.1f, -0.9f, 0.9f, 0.3f};
    CHECK(n60_measure_abs_argmax(x, 4) == 1 && n60_measure_abs_argmax(x, 0) == 0 && n60_measure_abs_argmax(nullptr, 4) == 0,
          "first largest magnitude");
    // G121 (E21 S15 part 3k): review notes of part 3j.
    {
        std::vector<float> real(4800, 0.0f);
        real[100] = 1.0f;
        real[101] = -0.4f;
        const double c1[] = {1000.0};
        double m1 = 0, g1 = 0;
        CHECK(n60_measure_postapply_banded(real.data(), real.size(), 100, 64, 0.05, INFINITY, 6, c1, 1, &m1, &g1) ==
                  N60_MEASURE_ERR_ARGUMENT,
              "real impulse at an infinite rate");
        CHECK(n60_measure_postapply_banded(real.data(), real.size(), 100, 64, 0.05, NAN, 6, c1, 1, &m1, &g1) ==
                  N60_MEASURE_ERR_ARGUMENT,
              "real impulse at a NaN rate");
        CHECK(n60_measure_postapply_banded(real.data(), real.size(), 100, 64, 0.05, 48000, 6, c1, 1, &m1, &g1) ==
                  N60_MEASURE_OK,
              "real impulse at 48 kHz");
        // pre_frames is bounded before floor(origin) - pre: INT64_MIN and INT64_MAX are refused, never overflow.
        CHECK(n60_measure_postapply_banded(real.data(), real.size(), 100, INT64_MIN, 0.05, 48000, 6, c1, 1, &m1, &g1) ==
                  N60_MEASURE_ERR_UNUSABLE_EXCITATION,
              "pre INT64_MIN refused");
        CHECK(n60_measure_postapply_banded(real.data(), real.size(), 100, INT64_MAX, 0.05, 48000, 6, c1, 1, &m1, &g1) ==
                  N60_MEASURE_ERR_UNUSABLE_EXCITATION,
              "pre INT64_MAX refused");
        CHECK(n60_measure_postapply_window_ok(real.data(), real.size(), 100, 64, 0.05, 48000) == 1, "window ok");
        CHECK(n60_measure_postapply_window_ok(real.data(), real.size(), 100, 64, 0.05, INFINITY) == 0, "window inf rate");
        CHECK(n60_measure_postapply_window_ok(real.data(), 50, 100, 64, 0.05, 48000) == 0, "window past the end");
        CHECK(n60_measure_postapply_window_ok(nullptr, 0, 0, 64, 0.05, 48000) == 0, "window null");
        real[200] = NAN;
        CHECK(n60_measure_postapply_window_ok(real.data(), real.size(), 100, 64, 0.05, 48000) == 0, "window NaN sample");
        // The 65536 centres cap: 1 Hz to 1e300 at 4096 bands per octave would be far more.
        const uint64_t capped = n60_measure_postapply_centres(1.0, 1e300, 4096, 1e300, nullptr, 0);
        CHECK(capped == 65536, "centres capped at 65536 (%llu)", static_cast<unsigned long long>(capped));
        // A NaN band fails the shape check (old Swift let it pass).
        const double predN[] = {0, NAN, 2}, measN[] = {1, 2, 3}, predI[] = {0, INFINITY, 2};
        CHECK(n60_measure_postapply_shape_error(predN, measN, 3, &offset, &worst) == N60_MEASURE_ERR_ARGUMENT,
              "NaN predicted fails");
        CHECK(n60_measure_postapply_shape_error(measN, predN, 3, &offset, &worst) == N60_MEASURE_ERR_ARGUMENT,
              "NaN measured fails");
        CHECK(n60_measure_postapply_shape_error(predI, measN, 3, &offset, &worst) == N60_MEASURE_ERR_ARGUMENT,
              "infinite band fails");
        // Decision: a NaN high_hz gives NaN (as the old Swift min), and no centres.
        CHECK(std::isnan(n60_measure_postapply_top_hz(NAN, 48000)), "NaN high gives NaN top");
        CHECK(n60_measure_postapply_centres(30, NAN, 6, 48000, nullptr, 0) == 0, "NaN high gives no centres");
    }
    CHECK(N60_MEASURE_ABI_VERSION >= 21 && n60_measure_abi_version() == N60_MEASURE_ABI_VERSION, "measure ABI");
}

int main() {
    testBinomial();
    testImpulseSNR();
    testGridAndBandLevel();
    testSOFABake();
    testImportedResponseGrids();
    testPostApply();
    if (failures != 0) {
        std::fprintf(stderr, "%d failure(s)\n", failures);
        return 1;
    }
    std::printf("n60core_measure_shell_stats: ok\n");
    return 0;
}
