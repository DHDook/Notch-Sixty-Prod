// E21 S15 part 3d (G98): listening-test and capture statistics and the SOFA delay bake, moved from the shell's routing
// and SOFA files. Rate-dependent cases run at the eight standard rates.
#include <cmath>
#include <cstdint>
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

int main() {
    testBinomial();
    testImpulseSNR();
    testGridAndBandLevel();
    testSOFABake();
    testImportedResponseGrids();
    if (failures != 0) {
        std::fprintf(stderr, "%d failure(s)\n", failures);
        return 1;
    }
    std::printf("n60core_measure_shell_stats: ok\n");
    return 0;
}
