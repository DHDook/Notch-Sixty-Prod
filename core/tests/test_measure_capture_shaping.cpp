// E21 S15 part 3g (G108): BRIR capture shaping, the headphone-inverse gain curve, level matching and delayed trimmed
// taps, moved from the shell's routing files. Rate-dependent cases run at the eight standard rates.
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <vector>

#include "n60/measure.h"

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

static void testEdgeFade() {
    std::vector<float> x(400, 1.0f);
    n60_measure_edge_fade(x.data(), 400, 120);  // fade-in 60, fade-out 100
    CHECK(std::fabs(x[0] - float(0.5 - 0.5 * std::cos(kPi * 0.5 / 60))) < 1e-7, "first fade-in sample");
    CHECK(x[60] == 1.0f && x[299] == 1.0f, "untouched middle");
    CHECK(std::fabs(x[300] - float(0.5 + 0.5 * std::cos(kPi * 0.5 / 100))) < 1e-7, "first fade-out sample");
    CHECK(x[399] < 1e-3f && x[399] > 0, "last sample near zero");
    for (int i = 1; i < 60; ++i) CHECK(x[i] >= x[i - 1], "fade-in rises");
    std::vector<float> y(400, 1.0f);
    n60_measure_edge_fade(y.data(), 400, 4000);  // fade-in capped at count / 4
    CHECK(std::fabs(y[0] - float(0.5 - 0.5 * std::cos(kPi * 0.5 / 100))) < 1e-7, "capped fade-in");
    n60_measure_edge_fade(nullptr, 10, 4);
    CHECK(std::fabs(n60_measure_l2_norm(x.data(), 0)) == 0 && n60_measure_l2_norm(nullptr, 4) == 0, "norm edges");
    const float v[] = {3, 4};
    CHECK(n60_measure_l2_norm(v, 2) == 5, "3-4-5");
}

static void testBandInverse() {
    for (double rate : kRates) {
        const uint64_t fft = 1u << 15;
        const uint64_t half = fft / 2;
        const double bin = rate / double(fft);
        // Two captures whose mean power is flat except 6 dB down above 4 kHz and 30 dB down at 50 Hz.
        std::vector<double> a(half), b(half);
        for (uint64_t k = 0; k < half; ++k) {
            const double hz = k * bin;
            double p = hz > 4000 ? std::pow(10.0, -0.6) : 1.0;
            if (hz > 45 && hz < 56) p = 1e-3;
            a[k] = 0.5 * p;
            b[k] = 1.5 * p;
        }
        const double *spectra[] = {a.data(), b.data()};
        double hz[N60_MEASURE_BAND_INVERSE_MAX_POINTS], gain[N60_MEASURE_BAND_INVERSE_MAX_POINTS];
        uint64_t n = 0;
        CHECK(n60_measure_band_inverse_db(spectra, 2, fft, rate, 12, 24, hz, gain, N60_MEASURE_BAND_INVERSE_MAX_POINTS,
                                          &n) == 1,
              "inverse %g", rate);
        const double top = std::fmin(20000, 0.45 * rate);
        CHECK(n > 100 && hz[0] == 20 && hz[n - 1] <= top, "grid %llu", (unsigned long long)n);
        CHECK(std::fabs(gain[0]) < 1e-9, "20 Hz faded to 0 dB: %g", gain[0]);
        for (uint64_t i = 0; i < n; ++i) {
            CHECK(gain[i] <= 12 + 1e-12 && gain[i] >= -24 - 1e-12, "clamp");
            if (hz[i] >= 300 && hz[i] <= 3500) CHECK(std::fabs(gain[i]) < 1e-6, "flat band 0 dB at %g: %g", hz[i], gain[i]);
            if (hz[i] >= 5000 && hz[i] <= 12000)
                CHECK(std::fabs(gain[i] - 6) < 1e-6, "6 dB boost at %g: %g", hz[i], gain[i]);
            if (hz[i] >= 48 && hz[i] <= 53) CHECK(gain[i] > 8 && gain[i] <= 12, "50 Hz boost faded/clamped %g", gain[i]);
        }
        CHECK(n60_measure_band_inverse_db(spectra, 2, fft, rate, 12, 24, hz, gain, 10, &n) == 0, "capacity");
        // A NaN or negative limit would remove the clamp: refused.
        CHECK(n60_measure_band_inverse_db(spectra, 2, fft, rate, NAN, 24, hz, gain, 128, &n) == 0, "nan boost");
        CHECK(n60_measure_band_inverse_db(spectra, 2, fft, rate, 12, NAN, hz, gain, 128, &n) == 0, "nan cut");
        CHECK(n60_measure_band_inverse_db(spectra, 2, fft, rate, -1, 24, hz, gain, 128, &n) == 0, "negative boost");
        CHECK(n60_measure_band_inverse_db(spectra, 2, fft, rate, INFINITY, 24, hz, gain, 128, &n) == 0, "inf boost");
    }
    std::vector<double> zero(64, 0);
    const double *spectra[] = {zero.data()};
    double hz[128], gain[128];
    uint64_t n;
    CHECK(n60_measure_band_inverse_db(spectra, 1, 128, 48000, 12, 24, hz, gain, 128, &n) == 0, "no reference power");
}

static void testLevelMatch() {
    const double pa[] = {1.0, 2.0, 4.0};
    const double pb[] = {0.5, 1.0, 2.0};
    n60_measure_level_match m = {};
    m.struct_size = sizeof m;
    CHECK(n60_measure_level_match_lanes(pa, pb, 3, &m) == 1, "match");
    CHECK(std::fabs(m.level_a_db - 10 * std::log10(7.0 / 3)) < 1e-12 && std::fabs(m.level_b_db - 10 * std::log10(3.5 / 3)) < 1e-12,
          "levels");
    CHECK(m.gain_b == 1 && std::fabs(m.gain_a - std::sqrt(0.5)) < 1e-12, "louder side trimmed: %g", m.gain_a);
    CHECK(m.remaining_difference_db < 1e-9, "uniform offset matches exactly: %g", m.remaining_difference_db);
    const double pc[] = {1.0, 1.0, 1.0};
    CHECK(n60_measure_level_match_lanes(pa, pc, 3, &m) == 1 && m.remaining_difference_db > 1, "residual");
    const double bad[] = {1.0, 0.0, 1.0};
    CHECK(n60_measure_level_match_lanes(pa, bad, 3, &m) == 0, "zero power");
    m.struct_size = 4;
    CHECK(n60_measure_level_match_lanes(pa, pb, 3, &m) == 0, "short struct");
    double ga, gb;
    CHECK(n60_measure_trim_pair(-10, -16, &ga, &gb) == 1 && gb == 1 && std::fabs(ga - std::pow(10.0, -0.3)) < 1e-15, "trim");
    CHECK(n60_measure_trim_pair(NAN, 0, &ga, &gb) == 0, "nan trim");
    CHECK(std::fabs(n60_measure_trimmed_difference_db(-10, ga, -16, gb)) < 1e-12, "trimmed levels meet");
    CHECK(std::fabs(n60_measure_trimmed_difference_db(-10, 1, -16, 1) - 6) < 1e-12, "untrimmed difference");
    CHECK(std::isnan(n60_measure_trimmed_difference_db(0, 0, 0, 1)), "zero gain");
}

static void testTaps() {
    const float taps[] = {1.0f, -0.5f, 0.25f};
    float out[8];
    CHECK(n60_measure_gain_delay_taps(taps, 3, 0.5, 4, out, 8) == 7, "frames");
    CHECK(out[0] == 0 && out[3] == 0 && out[4] == 0.5f && out[5] == -0.25f && out[6] == 0.125f, "values");
    CHECK(n60_measure_gain_delay_taps(taps, 3, 0.5, 6, out, 8) == 0, "capacity");
    CHECK(n60_measure_gain_delay_taps(taps, 3, 1, 0, nullptr, 8) == 0, "null out");
    CHECK(n60_measure_gain_delay_taps(taps, 3, NAN, 0, out, 8) == 0, "nan gain");
    // Power-mean level in dB.
    const double db[] = {6, 6, 6};
    CHECK(std::fabs(n60_measure_power_mean_db(db, 3) - 6) < 1e-12, "power mean dB");
    const double pair[] = {0, -300};
    CHECK(std::fabs(n60_measure_power_mean_db(pair, 2) - 10 * std::log10(0.5)) < 1e-9, "power mean of 0 and -300 dB");
    CHECK(std::isinf(n60_measure_power_mean_db(nullptr, 0)) && n60_measure_power_mean_db(nullptr, 0) < 0, "empty");
}

int main() {
    testEdgeFade();
    testBandInverse();
    testLevelMatch();
    testTaps();
    if (failures) {
        std::fprintf(stderr, "%d failure(s)\n", failures);
        return 1;
    }
    std::printf("measure capture shaping: ok\n");
    return 0;
}
