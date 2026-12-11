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

int main() {
    testBinomial();
    testImpulseSNR();
    testGridAndBandLevel();
    testSOFABake();
    if (failures != 0) {
        std::fprintf(stderr, "%d failure(s)\n", failures);
        return 1;
    }
    std::printf("n60core_measure_shell_stats: ok\n");
    return 0;
}
