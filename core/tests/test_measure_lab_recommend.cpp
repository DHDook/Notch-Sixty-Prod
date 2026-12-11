// E21 S15 part 3h (G111, G112): protected-driver PEQ cuts, music at the seat, the headphone target shaping and the small
// dB helpers, moved from the shell (measure ABI v18). Rate-dependent cases (the grids the shell builds from the device
// rate) run at the eight standard rates.
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <limits>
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

static double bump(double f, double centre, double octaves) {
    const double d = std::log2(f / centre) / octaves;
    return std::exp(-0.5 * d * d);
}

static void testProtectedCuts() {
    const n60_measure_peq_cut_rules rules = {1.0, 1.5, 6.0, 3, 0};
    for (double rate : kRates) {
        // The lab's 1/48-octave grid from 20 Hz to 0.45 fs (capped at 20 kHz), three repeats.
        std::vector<double> grid;
        for (int i = 0;; ++i) {
            const double f = 20.0 * std::pow(2.0, i / 48.0);
            if (f > std::min(20000.0, 0.45 * rate)) break;
            grid.push_back(f);
        }
        const uint32_t n = static_cast<uint32_t>(grid.size()), captures = 3;
        std::vector<double> mags(captures * n);
        for (uint32_t c = 0; c < captures; ++c)
            for (uint32_t i = 0; i < n; ++i)
                mags[c * n + i] = 0.8 * std::log2(grid[i] / 1000) + 5.0 * bump(grid[i], 1000, 0.08) +
                                  2.5 * bump(grid[i], 2600, 0.08) + 0.6 * bump(grid[i], 1250, 0.05) +
                                  0.05 * (static_cast<int>((c * 7 + i) % 5) - 2);
        n60_measure_peq_cut cuts[4];
        uint32_t found = 99;
        CHECK(n60_measure_protected_peq_cuts(grid.data(), n, mags.data(), captures, 300, 6000, &rules, cuts, 4, &found) ==
                  N60_MEASURE_OK,
              "cuts at %.0f", rate);
        // The 1 kHz bump first, the 2.6 kHz one second; the 1.25 kHz shoulder is within 0.55 octave of 1 kHz and dropped.
        CHECK(found == 2, "two cuts at %.0f, got %u", rate, found);
        if (found == 2) {
            CHECK(std::fabs(std::log2(cuts[0].frequency_hz / 1000)) < 1.0 / 48 + 1e-9, "first near 1 kHz: %.1f",
                  cuts[0].frequency_hz);
            CHECK(std::fabs(std::log2(cuts[1].frequency_hz / 2600)) < 1.0 / 48 + 1e-9, "second near 2.6 kHz: %.1f",
                  cuts[1].frequency_hz);
            CHECK(cuts[0].deviation_db > cuts[1].deviation_db && cuts[1].deviation_db >= rules.min_peak_deviation_db,
                  "ordered by deviation");
            for (uint32_t k = 0; k < found; ++k)
                CHECK(cuts[k].gain_db == -std::min(rules.max_cut_db, cuts[k].deviation_db * N60_MEASURE_PEQ_CUTS_CUT_FRACTION),
                      "cut rule");
        }
        // max_bands 1 keeps only the largest.
        n60_measure_peq_cut_rules one = rules;
        one.max_bands = 1;
        CHECK(n60_measure_protected_peq_cuts(grid.data(), n, mags.data(), captures, 300, 6000, &one, cuts, 4, &found) ==
                      N60_MEASURE_OK &&
                  found == 1 && std::fabs(std::log2(cuts[0].frequency_hz / 1000)) < 0.03,
              "one band");
        // Too narrow a passband, and one with too few points.
        CHECK(n60_measure_protected_peq_cuts(grid.data(), n, mags.data(), captures, 1000, 1600, &rules, cuts, 4, &found) ==
                  N60_MEASURE_ERR_NO_PASSBAND,
              "ratio under 1.7");
        // A 1/12-octave grid holds only 12 points between 1 and 2 kHz.
        std::vector<double> coarse, coarseMags;
        for (int i = 0; i <= 60; ++i) coarse.push_back(250.0 * std::pow(2.0, i / 12.0));
        for (uint32_t c = 0; c < captures; ++c)
            for (size_t i = 0; i < coarse.size(); ++i) coarseMags.push_back(0.0);
        CHECK(n60_measure_protected_peq_cuts(coarse.data(), static_cast<uint32_t>(coarse.size()), coarseMags.data(), captures,
                                             1000, 2000, &rules, cuts, 4, &found) == N60_MEASURE_ERR_NO_PASSBAND,
              "fewer than 24 points");
        // Repeats that disagree are not evidence.
        std::vector<double> noisy(mags);
        for (uint32_t i = 0; i < n; ++i) noisy[2 * n + i] += (i % 3 == 0) ? 2.0 : 0.0;
        CHECK(n60_measure_protected_peq_cuts(grid.data(), n, noisy.data(), captures, 300, 6000, &rules, cuts, 4, &found) ==
                  N60_MEASURE_ERR_UNSTABLE,
              "unstable repeats");
        std::vector<double> nanMags(mags);
        nanMags[n + 7] = std::numeric_limits<double>::quiet_NaN();
        CHECK(n60_measure_protected_peq_cuts(grid.data(), n, nanMags.data(), captures, 300, 6000, &rules, cuts, 4, &found) ==
                  N60_MEASURE_ERR_ARGUMENT,
              "a NaN magnitude is refused");
        // A broadband tilt alone is never cut.
        std::vector<double> tilt(captures * n);
        for (uint32_t c = 0; c < captures; ++c)
            for (uint32_t i = 0; i < n; ++i) tilt[c * n + i] = 3.0 * std::log2(grid[i] / 1000);
        CHECK(n60_measure_protected_peq_cuts(grid.data(), n, tilt.data(), captures, 300, 6000, &rules, cuts, 4, &found) ==
                      N60_MEASURE_OK &&
                  found == 0,
              "tilt is not a bump");
    }
    uint32_t found = 0;
    CHECK(n60_measure_protected_peq_cuts(nullptr, 0, nullptr, 0, 1, 2, nullptr, nullptr, 0, &found) == N60_MEASURE_ERR_ARGUMENT,
          "null arguments");
}

static void testMusicAtSeat() {
    double programme[17], seat[17], reference[17], sc[17], rc[17], levels[17], importance[17];
    n60_measure_sii_importance(importance);
    for (int i = 0; i < 17; ++i) {
        programme[i] = -30 - i;
        seat[i] = 2.0 + 0.1 * i;
        reference[i] = 1.0;
        sc[i] = 0.9;
        rc[i] = (i == 5) ? 0.4 : 1.0;
    }
    double mean = 0, minimum = 0;
    CHECK(n60_measure_music_at_seat(programme, seat, reference, sc, rc, -6, -3, levels, &mean, &minimum) == N60_MEASURE_OK,
          "music at seat");
    for (int i = 0; i < 17; ++i)
        CHECK(std::fabs(levels[i] - (programme[i] + (seat[i] - 1.0) + 3.0)) < 1e-12, "band %d level", i);
    double w = 0, ws = 0;
    for (int i = 0; i < 17; ++i) {
        w += importance[i] * (i == 5 ? 0.4 : 0.9);
        ws += importance[i];
    }
    CHECK(std::fabs(mean - w / ws) < 1e-12 && minimum == 0.4, "confidence %.6f %.3f", mean, minimum);
    const double nan = std::numeric_limits<double>::quiet_NaN();
    CHECK(n60_measure_music_at_seat(programme, seat, reference, sc, rc, nan, -3, levels, &mean, &minimum) == N60_MEASURE_OK &&
              std::fabs(levels[0] - (programme[0] + 1.0)) < 1e-12,
          "a missing gain stamp counts as no change");
    seat[3] = nan;
    CHECK(n60_measure_music_at_seat(programme, seat, reference, sc, rc, 0, 0, levels, &mean, &minimum) ==
              N60_MEASURE_ERR_ARGUMENT,
          "a non-finite seat level is refused");
}

static void testShapingAndHelpers() {
    const double f[] = {0.5, 20, 105, 1000, 3162.2776601683795, 10000, 20000};
    double out[7];
    n60_measure_target_shaping_db(4, -3, f, 7, out);
    for (int i = 0; i < 7; ++i) {
        const double hz = std::max(f[i], 1.0);
        const double shelf = 4 / (1 + (hz / 105) * (hz / 105));
        const double pos = std::min(1.0, std::max(0.0, std::log2(hz / 1000) / std::log2(10.0)));
        CHECK(std::fabs(out[i] - (shelf - 3 * pos)) < 1e-12, "shaping at %.1f", f[i]);
    }
    CHECK(std::fabs(out[2] - 2.0) < 1e-12, "half the shelf at the corner");
    CHECK(std::fabs(out[4] - (4 / (1 + std::pow(3162.2776601683795 / 105, 2)) - 1.5)) < 1e-9, "half the tilt mid-way");

    CHECK(n60_measure_gain_to_db(1) == 0 && std::fabs(n60_measure_gain_to_db(0.5) + 6.020599913279624) < 1e-12 &&
              std::isinf(n60_measure_gain_to_db(0)) && std::isnan(n60_measure_gain_to_db(-1)),
          "gain to dB");
    const double hz[] = {100, 250, 1000, 2500, 3000};
    const double a[] = {9, 1, 2, 3, 9}, b[] = {9, 3, 4, 5, 9};
    CHECK(n60_measure_band_mean_db(hz, a, b, 5, 250, 2500) == 3.0, "two-ear band mean");
    CHECK(n60_measure_band_mean_db(hz, a, nullptr, 5, 250, 2500) == 2.0, "one-array band mean");
    CHECK(n60_measure_band_mean_db(hz, a, b, 5, 4000, 5000) == 0.0, "empty band");
    double s[5];
    CHECK(n60_measure_sum_db(a, b, 1.5, 0.5, 5, s) == 1 && s[1] == 5.0 && s[4] == 19.0, "sum with offset");
    CHECK(n60_measure_sum_db(a, nullptr, 0, 2, 5, s) == 1 && s[0] == 7.0, "offset alone");
    const double inf[] = {std::numeric_limits<double>::infinity()};
    CHECK(n60_measure_sum_db(inf, nullptr, 0, 0, 1, s) == 0, "non-finite output reported");
}

// The headphone fitting grid (24 an octave to min(20 kHz, 0.45 fs)) and the shaping grid (12 an octave to 20 kHz) the
// shell now takes from n60_measure_octave_grid hold the same points the Swift loops made (20 * 2^(i / n)).
static void testGrids() {
    for (double rate : kRates) {
        for (const double perOctave : {24.0, 12.0}) {
            const double top = perOctave == 24.0 ? std::min(20000.0, rate * 0.45) : 20000.0;
            std::vector<double> swift;
            for (int i = 0;; ++i) {
                const double f = 20.0 * std::pow(2.0, i / perOctave);
                if (f > top * (1 + 1e-9)) break;
                swift.push_back(f);
            }
            const uint64_t count = n60_measure_octave_grid(20, top, perOctave, nullptr, 0);
            std::vector<double> core(count);
            n60_measure_octave_grid(20, top, perOctave, core.data(), count);
            CHECK(count == swift.size(), "grid count at %.0f (%g an octave): %llu vs %zu", rate, perOctave,
                  static_cast<unsigned long long>(count), swift.size());
            double worst = 0;
            for (size_t i = 0; i < std::min<size_t>(count, swift.size()); ++i)
                worst = std::max(worst, std::fabs(core[i] / swift[i] - 1));
            CHECK(worst < 1e-12, "grid values at %.0f: %.3g", rate, worst);
        }
    }
}

int main() {
    CHECK(n60_measure_abi_version() == N60_MEASURE_ABI_VERSION && N60_MEASURE_ABI_VERSION >= 18, "measure ABI");
    testProtectedCuts();
    testMusicAtSeat();
    testShapingAndHelpers();
    testGrids();
    if (failures == 0) std::printf("measure lab recommend ok\n");
    return failures == 0 ? 0 : 1;
}
