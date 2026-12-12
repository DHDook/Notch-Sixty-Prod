// E30 S1: the guided quiet-baseline steadiness check (n60_measure_baseline_steadiness, measure ABI v22).
// The check is rate-free (it takes analysis windows), but the window length is the shell's 250 ms poll counted in whole
// frames, so the "3 s is 12 windows" case runs at the eight standard rates.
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
            ++failures;                                               \
            std::fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
            std::fprintf(stderr, __VA_ARGS__);                        \
            std::fprintf(stderr, "\n");                               \
        }                                                             \
    } while (0)

static const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
static const double kInf = std::numeric_limits<double>::infinity();
static const double kNaN = std::numeric_limits<double>::quiet_NaN();

struct Run {
    std::vector<double> level, playback, bands;
    uint64_t bandCount = 0;
};

// A steady room: broadband level alternating +-0.5 dB around `level`, bands alternating +-1 dB, playback silent.
static Run steady(uint64_t windows, uint64_t bandCount, double level = -62) {
    Run r;
    r.bandCount = bandCount;
    for (uint64_t w = 0; w < windows; ++w) {
        const double sign = (w % 2 == 0) ? 1.0 : -1.0;
        r.level.push_back(level + 0.5 * sign);
        r.playback.push_back(-kInf);
        for (uint64_t b = 0; b < bandCount; ++b) r.bands.push_back(level - 10 - static_cast<double>(b) + sign);
    }
    return r;
}

static int32_t check(const Run &r, double windowSeconds, double *level = nullptr, double *bands = nullptr,
                     double *stats = nullptr) {
    return n60_measure_baseline_steadiness(r.level.data(), r.playback.data(), r.level.size(), windowSeconds,
                                           r.bandCount ? r.bands.data() : nullptr, r.bandCount, level, bands, stats);
}

int main() {
    // A steady quiet room over 12 polls of 250 ms (in whole frames) is accepted at every rate; 11 is too short.
    for (double rate : kRates) {
        const double window = std::round(rate * 0.25) / rate;
        CHECK(check(steady(12, 8), window) == N60_MEASURE_BASELINE_STEADY, "12 windows steady at %g", rate);
        CHECK(check(steady(11, 8), window) == N60_MEASURE_BASELINE_TOO_SHORT, "11 windows too short at %g", rate);
    }

    // Outputs: power mean of +-0.5 dB around -62 (just above -62), per-band power means, and the measured spread.
    {
        Run r = steady(12, 3);
        double level = 0, bands[3] = {0, 0, 0}, stats[3] = {0, 0, 0};
        CHECK(check(r, 0.25, &level, bands, stats) == N60_MEASURE_BASELINE_STEADY, "steady");
        const double expected = 10 * std::log10(0.5 * (std::pow(10.0, -61.5 / 10) + std::pow(10.0, -62.5 / 10)));
        CHECK(std::fabs(level - expected) < 1e-9, "power mean level %g vs %g", level, expected);
        CHECK(level > -62 && level < -61.9, "power mean sits just above the arithmetic mean: %g", level);
        for (int b = 0; b < 3; ++b) {
            const double centre = -72 - b;
            const double want = 10 * std::log10(0.5 * (std::pow(10.0, (centre + 1) / 10) + std::pow(10.0, (centre - 1) / 10)));
            CHECK(std::fabs(bands[b] - want) < 1e-9, "band %d power mean %g vs %g", b, bands[b], want);
        }
        CHECK(std::fabs(stats[0] - 1.0) < 1e-12, "range %g", stats[0]);
        CHECK(std::fabs(stats[1] - 0.5) < 1e-12, "deviation %g", stats[1]);
        CHECK(std::fabs(stats[2] - 1.0) < 1e-12, "median band deviation %g", stats[2]);
    }

    // Playback: any window above -70 dBFS, or one whose playback cannot be confirmed (NaN), refuses; -inf and -80 pass.
    {
        Run r = steady(12, 4);
        r.playback[5] = -80;
        CHECK(check(r, 0.25) == N60_MEASURE_BASELINE_STEADY, "-80 dBFS playback counts as paused");
        r.playback[5] = -40;
        CHECK(check(r, 0.25) == N60_MEASURE_BASELINE_PLAYING, "music playing refuses");
        r.playback[5] = kNaN;
        CHECK(check(r, 0.25) == N60_MEASURE_BASELINE_PLAYING, "unknown playback refuses");
        // Playing beats too short: the user is told to pause first.
        Run shortPlaying = steady(4, 4);
        shortPlaying.playback[0] = -20;
        CHECK(check(shortPlaying, 0.25) == N60_MEASURE_BASELINE_PLAYING, "playing reported before too short");
    }

    // Level: a door slam (one window 8 dB up) breaks the range rule; a slow 4 dB ramp breaks the deviation rule.
    {
        Run slam = steady(12, 4);
        slam.level[6] += 8;
        double stats[3];
        CHECK(check(slam, 0.25, nullptr, nullptr, stats) == N60_MEASURE_BASELINE_LEVEL_UNSTEADY, "slam");
        CHECK(stats[0] > 6, "slam range %g", stats[0]);
        Run ramp = steady(12, 4);
        for (size_t w = 0; w < ramp.level.size(); ++w) ramp.level[w] = -62 + 5.5 * static_cast<double>(w) / 11;
        CHECK(check(ramp, 0.25, nullptr, nullptr, stats) == N60_MEASURE_BASELINE_LEVEL_UNSTEADY, "ramp");
        CHECK(stats[0] <= 6 && stats[1] > 1.5, "ramp is inside the range but spreads: %g %g", stats[0], stats[1]);
    }

    // Spectrum: most bands swinging +-4 dB is unsteady even with a steady broadband level; a few wild bands are not.
    {
        Run r = steady(12, 8);
        for (uint64_t w = 0; w < 12; ++w)
            for (uint64_t b = 0; b < 5; ++b) r.bands[w * 8 + b] += (w % 2 == 0) ? 3 : -3;
        CHECK(check(r, 0.25) == N60_MEASURE_BASELINE_SPECTRUM_UNSTEADY, "most bands swing");
        Run few = steady(12, 8);
        for (uint64_t w = 0; w < 12; ++w)
            for (uint64_t b = 0; b < 3; ++b) few.bands[w * 8 + b] += (w % 2 == 0) ? 6 : -6;
        CHECK(check(few, 0.25) == N60_MEASURE_BASELINE_STEADY, "three wild bands of eight: median still steady");
    }

    // A silent microphone (-inf everywhere) is floored, not unsteady; levels with no bands are allowed.
    {
        Run r = steady(12, 0);
        for (double &v : r.level) v = -kInf;
        double level = 0;
        CHECK(check(r, 0.25, &level) == N60_MEASURE_BASELINE_STEADY, "silent microphone");
        CHECK(std::fabs(level - N60_MEASURE_BASELINE_FLOOR_DBFS) < 1e-9, "floored level %g", level);
    }

    // Arguments.
    {
        Run r = steady(12, 4);
        CHECK(n60_measure_baseline_steadiness(nullptr, r.playback.data(), 12, 0.25, r.bands.data(), 4, nullptr, nullptr,
                                              nullptr) == N60_MEASURE_ERR_ARGUMENT, "null level");
        CHECK(n60_measure_baseline_steadiness(r.level.data(), r.playback.data(), 12, 0.25, nullptr, 4, nullptr, nullptr,
                                              nullptr) == N60_MEASURE_ERR_ARGUMENT, "null bands");
        CHECK(n60_measure_baseline_steadiness(r.level.data(), r.playback.data(), 0, 0.25, r.bands.data(), 4, nullptr,
                                              nullptr, nullptr) == N60_MEASURE_ERR_ARGUMENT, "no windows");
        CHECK(check(r, 0) == N60_MEASURE_ERR_ARGUMENT, "zero window length");
        CHECK(check(r, kNaN) == N60_MEASURE_ERR_ARGUMENT, "NaN window length");
        Run bad = r;
        bad.level[2] = kNaN;
        CHECK(check(bad, 0.25) == N60_MEASURE_ERR_ARGUMENT, "NaN level");
        bad = r;
        bad.bands[3] = kInf;
        CHECK(check(bad, 0.25) == N60_MEASURE_ERR_ARGUMENT, "+inf band");
        Run wide = steady(12, N60_MEASURE_BASELINE_MAX_BANDS + 1);
        CHECK(check(wide, 0.25) == N60_MEASURE_ERR_SIZE, "too many bands");
        Run widest = steady(12, N60_MEASURE_BASELINE_MAX_BANDS);
        CHECK(check(widest, 0.25) == N60_MEASURE_BASELINE_STEADY, "256 bands allowed");
    }

    if (failures != 0) {
        std::fprintf(stderr, "n60core_measure_ambient_baseline: %d failure(s)\n", failures);
        return 1;
    }
    std::printf("n60core_measure_ambient_baseline: ok\n");
    return 0;
}
