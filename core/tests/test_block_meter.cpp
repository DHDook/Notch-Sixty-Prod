// E21 S14 part 5 (G87): the block meter, rate match and safety limiter kernels moved out of the Core Audio bridges
// (n60/block_meter.h), at the eight standard rates.
#include <cmath>
#include <cstdint>
#include <cstdio>

#include "n60/block_meter.h"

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

// A 1 kHz sine of amplitude 1.2 over 50 ms: peak 1.2, RMS 1.2 / sqrt(2), and the over-range count equals the samples
// whose magnitude exceeds 1 (counted independently).
static void testMeterAtEveryRate() {
    for (double rate : kRates) {
        const uint32_t frames = static_cast<uint32_t>(0.05 * rate);
        float peak = 0.0f;
        double sq = 0.0;
        uint64_t over = 0, expectedOver = 0;
        for (uint32_t i = 0; i < frames; ++i) {
            const float v = static_cast<float>(1.2 * std::sin(2.0 * kPi * 1000.0 * i / rate));
            n60_block_meter_add(&peak, &sq, &over, v);
            if (std::fabs(v) > 1.0f) ++expectedOver;
        }
        CHECK(std::fabs(peak - 1.2f) < 2e-3f, "peak at %.0f: %g", rate, peak);
        const float rms = n60_block_meter_rms(sq, frames);
        CHECK(std::fabs(rms - 1.2 / std::sqrt(2.0)) < 5e-3, "rms at %.0f: %g", rate, rms);
        CHECK(over == expectedOver && over > 0, "over range at %.0f: %llu vs %llu", rate,
              static_cast<unsigned long long>(over), static_cast<unsigned long long>(expectedOver));
    }
    CHECK(n60_block_meter_rms(4.0, 0u) == 0.0f, "rms of zero frames");
    CHECK(n60_block_meter_rms(4.0, 1u) == 2.0f, "rms of one frame");
}

static void testRatesMatch() {
    for (double a : kRates) {
        for (double b : kRates) CHECK(n60_rates_match(a, b) == (a == b), "match %.1f %.1f", a, b);
    }
    CHECK(n60_rates_match(48000.0, 48000.4), "within half a hertz");
    CHECK(!n60_rates_match(48000.0, 48000.5), "half a hertz is a different rate");
}

// The release time constant holds at every rate: starting from gain 0, after tau seconds the gain has recovered to
// 1 - 1/e (the one-pole step response), within the per-sample discretisation.
static void testReleaseAlphaAtEveryRate() {
    const double tau = 0.05;
    for (double rate : kRates) {
        const float alpha = n60_release_alpha(tau, rate);
        double g = 0.0;
        const uint32_t n = static_cast<uint32_t>(tau * rate);
        for (uint32_t i = 0; i < n; ++i) g += (1.0 - g) * alpha;
        CHECK(std::fabs(g - (1.0 - std::exp(-1.0))) < 2e-3, "release at %.0f: %g", rate, g);
    }
    CHECK(n60_release_alpha(0.0, 48000.0) == 0.0f && n60_release_alpha(0.05, 0.0) == 0.0f, "degenerate alpha");
}

// The limiter never lets a sample past the ceiling, passes quiet samples unchanged, releases back to unity, turns a
// non-finite sample into silence, and reports each clamp.
static void testLimiterAtEveryRate() {
    const float ceiling = 0.9f;
    for (double rate : kRates) {
        const float alpha = n60_release_alpha(0.1, rate);
        float gain = 1.0f;
        bool engaged = false;
        float out = n60_safety_limiter_step(&gain, alpha, ceiling, 0.5f, &engaged);
        CHECK(out == 0.5f && !engaged, "quiet sample passes at %.0f", rate);
        out = n60_safety_limiter_step(&gain, alpha, ceiling, 3.0f, &engaged);
        CHECK(engaged && std::fabs(out) <= ceiling * 1.0001f, "clamp at %.0f: %g", rate, out);
        out = n60_safety_limiter_step(&gain, alpha, ceiling, NAN, &engaged);
        CHECK(out == 0.0f && !engaged, "NaN becomes silence at %.0f", rate);
        float worst = 0.0f;
        for (uint32_t i = 0; i < static_cast<uint32_t>(rate); ++i) {
            const float v = static_cast<float>(2.0 * std::sin(2.0 * kPi * 100.0 * i / rate));
            out = n60_safety_limiter_step(&gain, alpha, ceiling, v, &engaged);
            worst = std::fmax(worst, std::fabs(out));
        }
        CHECK(worst <= ceiling * 1.0001f, "ceiling held at %.0f: %g", rate, worst);
        for (uint32_t i = 0; i < static_cast<uint32_t>(2.0 * rate); ++i) {
            (void)n60_safety_limiter_step(&gain, alpha, ceiling, 0.0f, &engaged);
        }
        // The float gain stalls just under unity at the highest rates (the per-sample step falls below the float spacing):
        // 0.9989 at 384 kHz, 0.01 dB, unchanged from the bridge it was moved from.
        CHECK(gain > 0.998f, "released to unity at %.0f: %g", rate, gain);
    }
}

// A 20 ms fade split into odd blocks reaches exactly 1 on its last frame, rises monotonically, and equal inputs pass.
static void testCrossfadeAtEveryRate() {
    for (double rate : kRates) {
        const uint32_t total = static_cast<uint32_t>(0.02 * rate);
        uint32_t position = 0;
        float previous = 0.0f;
        while (position < total) {
            const uint32_t block = position + 333u <= total ? 333u : total - position;
            for (uint32_t f = 0; f < block; ++f) {
                const float a = n60_linear_crossfade_alpha(position, f, total);
                CHECK(a >= previous && a > 0.0f && a <= 1.0f, "alpha monotonic at %.0f", rate);
                CHECK(std::fabs((0.7f * (1.0f - a) + 0.7f * a) - 0.7f) < 1e-6f, "equal inputs pass at %.0f", rate);
                previous = a;
            }
            position += block;
        }
        CHECK(previous == 1.0f, "fade ends at 1 (%.0f): %g", rate, previous);
        CHECK(n60_linear_crossfade_alpha(total, 0, total) == 1.0f, "stays at 1 (%.0f)", rate);
    }
}

int main() {
    testCrossfadeAtEveryRate();
    testMeterAtEveryRate();
    testRatesMatch();
    testReleaseAlphaAtEveryRate();
    testLimiterAtEveryRate();
    if (failures) {
        std::fprintf(stderr, "%d failure(s)\n", failures);
        return 1;
    }
    std::printf("block meter: ok\n");
    return 0;
}
