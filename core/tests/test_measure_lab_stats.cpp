// E21 S15 part 3k (G116, G120): Speaker Lab, System Setup, measurement and listening-test statistics moved from the
// shell. Rate-dependent cases run at the eight standard rates; the Swift parity cases are in
// NotchSixtyTests/LabStatsCoreParityTests.swift.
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
static const double kPi = 3.14159265358979323846;

static void testScalars() {
    CHECK(n60_measure_abi_version() == N60_MEASURE_ABI_VERSION, "abi");
    CHECK(std::fabs(n60_measure_db_to_power(10) - 10) < 1e-12, "10 dB is 10x power");
    CHECK(std::fabs(n60_measure_power_to_db(100) - 20) < 1e-12, "100x power is 20 dB");
    CHECK(std::isinf(n60_measure_power_to_db(0)) && n60_measure_power_to_db(0) < 0, "0 power is -inf");
    CHECK(std::isnan(n60_measure_power_to_db(-1)), "negative power is NaN");
    for (double db = -120; db <= 40; db += 7.5)
        CHECK(std::fabs(n60_measure_power_to_db(n60_measure_db_to_power(db)) - db) < 1e-9, "round trip %g", db);
    CHECK(n60_measure_raised_cosine(0) == 0 && std::fabs(n60_measure_raised_cosine(1) - 1) < 1e-15, "raised cosine ends");
    CHECK(std::fabs(n60_measure_raised_cosine(0.5) - 0.5) < 1e-15, "raised cosine middle");
    // One octave: Q = sqrt(2) = 1.4142.
    CHECK(std::fabs(n60_measure_bandwidth_to_q(1) - std::sqrt(2.0)) < 1e-12, "1 octave Q");
    CHECK(std::isnan(n60_measure_bandwidth_to_q(0)) && std::isnan(n60_measure_bandwidth_to_q(-1)), "non-positive bandwidth");
    CHECK(std::isnan(n60_measure_bandwidth_to_q(NAN)) && std::isnan(n60_measure_bandwidth_to_q(INFINITY)), "non-finite");
    for (double n = 0.1; n < 8; n += 0.37) {
        const double alt = std::pow(2, n / 2) / (std::pow(2, n) - 1);
        CHECK(std::fabs(n60_measure_bandwidth_to_q(n) - alt) <= 1e-13 * alt, "both Q forms agree at %g", n);
    }
}

static void testStatistics() {
    const double v[] = {3, 4};
    CHECK(std::fabs(n60_measure_rms(v, 2) - std::sqrt(12.5)) < 1e-15, "rms");
    CHECK(std::isnan(n60_measure_rms(v, 0)) && std::isnan(n60_measure_rms(nullptr, 2)), "rms of none");
    // 3 repeats x 4 columns.
    const double m[] = {1, 2, 3, 4, 3, 4, NAN, 6, 5, 6, 7, 8};
    double out[4];
    CHECK(n60_measure_column_mean(m, 3, 4, 0, out) == N60_MEASURE_OK, "column mean");
    CHECK(out[0] == 3 && out[1] == 4 && std::isnan(out[2]) && out[3] == 6, "column mean values");
    CHECK(n60_measure_column_mean(m, 3, 4, 1, out) == N60_MEASURE_OK && out[2] == 5, "finite-only skips NaN");
    const double allNaN[] = {NAN, NAN};
    CHECK(n60_measure_column_mean(allNaN, 2, 1, 1, out) == N60_MEASURE_OK && std::isnan(out[0]), "no finite value");
    CHECK(n60_measure_column_mean(m, 0, 4, 0, out) == N60_MEASURE_ERR_ARGUMENT, "rows 0");
    const double r[] = {1, 10, 3, 10};  // 2 repeats x 2 columns: residuals +-1 and 0.
    CHECK(std::fabs(n60_measure_repeat_rms(r, 2, 2) - std::sqrt(0.5)) < 1e-15, "repeat rms");
    CHECK(std::isnan(n60_measure_repeat_rms(r, 0, 2)), "repeat rms empty");
    const double p[] = {0, -100, 0, -400};  // 2 rows x 2 columns.
    CHECK(n60_measure_column_power_sum_db(p, 2, 2, 1e-30, out) == N60_MEASURE_OK, "power sum");
    CHECK(std::fabs(out[0] - 10 * std::log10(2.0)) < 1e-12 && std::fabs(out[1] - (-100 + 10 * std::log10(1 + 1e-30))) < 1e-9,
          "power sum values %g %g", out[0], out[1]);
    CHECK(n60_measure_column_power_sum_db(p, 0, 2, 1e-30, out) == N60_MEASURE_OK && std::fabs(out[0] + 300) < 1e-9, "floor");

    n60_measure_signal_level level;
    n60_measure_signal_level_reset(&level);
    const float a[] = {0.5f, -1.0f, 0.25f};
    CHECK(n60_measure_signal_level_push(&level, a, 3) == N60_MEASURE_OK, "push");
    CHECK(level.samples == 3 && level.peak == 1.0 && level.sum_squares == 1.3125, "accumulated");
    CHECK(std::fabs(n60_measure_signal_level_rms(&level) - std::sqrt(1.3125 / 3)) < 1e-15, "level rms");
    const float bad[] = {0.1f, NAN, 0.2f};
    CHECK(n60_measure_signal_level_push(&level, bad, 3) == N60_MEASURE_ERR_ARGUMENT && level.non_finite == 1 &&
              level.samples == 4,
          "stops at a non-finite sample");

    // Block RMS across calls: a constant 0.5 gives 0.5 per block whatever the split.
    std::vector<float> x(1000, 0.5f);
    double partial = 0, blocks[16];
    uint64_t partialCount = 0;
    uint64_t done = n60_measure_block_rms_push(x.data(), 333, 100, &partial, &partialCount, blocks, 16);
    done += n60_measure_block_rms_push(x.data(), 667, 100, &partial, &partialCount, blocks + done, 16 - done);
    CHECK(done == 10 && partialCount == 0, "ten blocks (%llu)", (unsigned long long)done);
    for (uint64_t i = 0; i < done; ++i) CHECK(std::fabs(blocks[i] - 0.5) < 1e-12, "block value");
    CHECK(n60_measure_block_rms_push(x.data(), 10, 0, &partial, &partialCount, blocks, 16) == 0, "block 0");
}

static void testGatedDFT() {
    for (double rate : kRates) {
        // A unit impulse at the arrival reads 0 dB at every frequency (the window is 1 there).
        const uint64_t count = static_cast<uint64_t>(rate * 0.05);
        std::vector<float> ir(count, 0.0f);
        const uint64_t arrival = static_cast<uint64_t>(rate * 0.005);
        ir[arrival] = 1.0f;
        const double f[] = {100, 1000, 10000, 0.4 * rate};
        double out[4];
        const uint64_t pre = static_cast<uint64_t>(rate * 0.001), post = static_cast<uint64_t>(rate * 0.004);
        CHECK(n60_measure_gated_dft_db(ir.data(), count, rate, arrival, pre, post, post / 4, f, 4, out) == N60_MEASURE_OK,
              "dft at %g", rate);
        for (double v : out) CHECK(std::fabs(v) < 1e-9, "impulse is flat at %g: %g", rate, v);
        // A delayed half-amplitude echo outside the window is ignored; inside it shows as ripple.
        ir[arrival + post + 10] = 0.5f;
        n60_measure_gated_dft_db(ir.data(), count, rate, arrival, pre, post, post / 4, f, 4, out);
        for (double v : out) CHECK(std::fabs(v) < 1e-9, "echo past the window is gated at %g", rate);
        CHECK(n60_measure_gated_dft_db(ir.data(), count, rate, arrival, pre, count, 1, f, 4, out) == N60_MEASURE_ERR_ARGUMENT,
              "window past the end");
        CHECK(n60_measure_gated_dft_db(ir.data(), count, rate, arrival, pre, 1, 1, f, 4, out) == N60_MEASURE_ERR_ARGUMENT,
              "post < 2");
        CHECK(n60_measure_gated_dft_db(ir.data(), count, NAN, arrival, pre, post, 1, f, 4, out) == N60_MEASURE_ERR_ARGUMENT,
              "NaN rate");
    }
}

static void testRotorAndExtension() {
    for (double rate : kRates) {
        const uint64_t count = static_cast<uint64_t>(rate * 0.3);
        std::vector<float> ir(count, 0.0f);
        const double arrival = 0.01;
        ir[static_cast<uint64_t>(arrival * rate)] = 1.0f;
        const double f[] = {20, 63, 250, 1000};
        double out[4];
        CHECK(n60_measure_windowed_rotor_power(ir.data(), count, arrival, rate, 0.2, f, 4, out) == N60_MEASURE_OK, "rotor");
        for (double v : out) CHECK(std::fabs(v - 1) < 1e-9, "impulse power 1 at %g: %g", rate, v);
        // A pure tone at 63 Hz peaks there.
        for (uint64_t n = 0; n < count; ++n) ir[n] = static_cast<float>(std::sin(2 * kPi * 63 * n / rate));
        n60_measure_windowed_rotor_power(ir.data(), count, arrival, rate, 0.2, f, 4, out);
        CHECK(out[1] > 100 * out[0] && out[1] > 100 * out[3], "tone found at %g", rate);
        // Too short a window gives zeros.
        n60_measure_windowed_rotor_power(ir.data(), 10, arrival, rate, 0.2, f, 4, out);
        CHECK(out[0] == 0 && out[3] == 0, "short window");
    }
    // A flat response never falls 6 dB: 20 Hz. A response 20 dB down below 60 Hz: the first point below 60 Hz.
    std::vector<double> low(37), power(37 + 5, 1.0);
    n60_measure_octave_steps(20, 12, 37, low.data());
    CHECK(std::fabs(low[12] - 40) < 1e-9 && std::fabs(low[36] - 160) < 1e-9, "octave steps");
    CHECK(n60_measure_extension_point(power.data(), power.size(), low.data(), 37, -6) == 20, "flat");
    for (size_t i = 0; i < 37; ++i)
        if (low[i] < 60) power[i] = 0.01;
    const double e = n60_measure_extension_point(power.data(), power.size(), low.data(), 37, -6);
    CHECK(e > 50 && e < 65, "extension near 60 Hz (%g)", e);
    std::vector<double> zero(42, 0.0);
    CHECK(n60_measure_extension_point(zero.data(), 42, low.data(), 37, -6) == low[36], "no reference");
}

static void testBands() {
    for (double rate : kRates) {
        double centres[256];
        const uint64_t n = n60_measure_setup_centres(rate, 20, 20000, 3, centres, 256);
        CHECK(n == 30, "30 third-octave centres at %g (%llu)", rate, (unsigned long long)n);
        CHECK(std::fabs(centres[29] - 20 * std::pow(2, 29.0 / 3)) < 1e-6, "top centre");
    }
    CHECK(n60_measure_setup_centres(48000, 20, 20000, 0, nullptr, 0) == 0, "per octave 0");
    CHECK(n60_measure_setup_centres(48000, 20, 20000, -3, nullptr, 0) == 0, "negative per octave");
    CHECK(n60_measure_setup_centres(48000, 20, 20000, 1e-9, nullptr, 0) <= N60_MEASURE_CENTRES_MAX, "tiny per octave");
    CHECK(n60_measure_setup_centres(48000, 20, 20000, 1e6, nullptr, 0) == N60_MEASURE_CENTRES_MAX, "cap");
    // A flat 0 dB response bands to 0 dB; a centre beyond the data is NaN.
    std::vector<double> f, db;
    for (double x = 20; x <= 2000; x *= 1.01) {
        f.push_back(x);
        db.push_back(0);
    }
    const double c[] = {100, 1000, 10000};
    double out[3];
    CHECK(n60_measure_setup_bands(f.data(), db.data(), f.size(), c, 3, 3, out) == N60_MEASURE_OK, "bands");
    CHECK(std::fabs(out[0]) < 1e-12 && std::fabs(out[1]) < 1e-12 && std::isnan(out[2]), "band values");
    // A gap between two points interpolates in log frequency.
    const double f2[] = {100, 400}, d2[] = {0, 12};
    const double c2[] = {200};
    n60_measure_setup_bands(f2, d2, 2, c2, 1, 24, out);
    CHECK(std::fabs(out[0] - 6) < 1e-12, "interpolated (%g)", out[0]);
    // Smoothing: a flat curve stays flat; a single +10 dB point is spread.
    std::vector<double> sm(f.size());
    CHECK(n60_measure_band_power_smooth(f.data(), db.data(), f.size(), 1.0 / 3, sm.data()) == N60_MEASURE_OK, "smooth");
    for (double v : sm) CHECK(std::fabs(v) < 1e-12, "flat smooth");
    db[200] = 10;
    n60_measure_band_power_smooth(f.data(), db.data(), f.size(), 1.0 / 3, sm.data());
    CHECK(sm[200] > 0 && sm[200] < 10 && sm[199] > 0, "spread");
}

static void testCrossfadeTaperGroupDelay() {
    CHECK(n60_measure_log_crossfade_weight(50, 100) == 0 && n60_measure_log_crossfade_weight(200, 100) == 1, "ends");
    CHECK(std::fabs(n60_measure_log_crossfade_weight(100, 100) - 0.5) < 1e-15, "centre");
    const double f[] = {50, 100, 200}, pair[] = {0, 0, 0}, sweep[] = {-10, -10, -10};
    double out[3];
    n60_measure_log_crossfade_db(pair, sweep, f, 3, 100, out);
    CHECK(std::fabs(out[0] + 10) < 1e-12 && std::fabs(out[2]) < 1e-12, "crossfade ends");
    CHECK(std::fabs(out[1] - 10 * std::log10(0.5 + 0.05)) < 1e-12, "crossfade middle");
    CHECK(std::fabs(n60_measure_log_crossfade_difference(pair, sweep, f, 3, 100) - 10) < 1e-12, "difference");
    CHECK(std::isnan(n60_measure_log_crossfade_difference(pair, sweep, f, 3, 1000)), "difference none");
    const double tf[] = {100, 250, 353.5533905932738, 500, 1000};
    n60_measure_high_taper_weights(tf, 5, 500, 1, out);
    double w[5];
    n60_measure_high_taper_weights(tf, 5, 500, 1, w);
    CHECK(w[0] == 1 && w[1] == 1 && std::fabs(w[2] - 0.5) < 1e-12 && w[3] == 0 && w[4] == 0, "taper");
    for (double rate : kRates) {
        // A pure delay of 2 ms: phase -2 pi f tau reads 2 ms everywhere.
        std::vector<double> gf, ph;
        for (double x = 20; x < 0.45 * rate; x *= 1.05) {
            gf.push_back(x);
            ph.push_back(-2 * kPi * x * 0.002);
        }
        std::vector<double> gd(gf.size());
        n60_measure_group_delay_ms(gf.data(), ph.data(), gf.size(), gd.data());
        for (double v : gd) CHECK(std::fabs(v - 2) < 1e-9, "2 ms at %g", rate);
    }
    const double one = 5;
    double g = 1;
    n60_measure_group_delay_ms(&one, &one, 1, &g);
    CHECK(g == 0, "one point");
}

static void testSweep() {
    for (double rate : kRates) {
        const uint64_t frames = static_cast<uint64_t>(rate * 0.5);
        std::vector<float> s(frames), inv(frames);
        CHECK(n60_measure_log_sweep_pair(rate, 20, 20000, 0.5, -12, frames / 50, frames, s.data(), inv.data()) ==
                  N60_MEASURE_OK,
              "sweep at %g", rate);
        float peak = 0, ipeak = 0;
        for (uint64_t i = 0; i < frames; ++i) {
            peak = std::max(peak, std::fabs(s[i]));
            ipeak = std::max(ipeak, std::fabs(inv[i]));
        }
        CHECK(std::fabs(peak - std::pow(10, -12.0 / 20)) < 1e-3, "sweep level at %g", rate);
        CHECK(std::fabs(ipeak - 1) < 1e-6, "inverse normalised at %g", rate);
        CHECK(s[0] == 0 && s[frames - 1] == 0, "faded ends");
        CHECK(n60_measure_log_sweep_pair(rate, 20, 10, 0.5, -12, 0, frames, s.data(), inv.data()) == N60_MEASURE_ERR_ARGUMENT,
              "band");
        CHECK(n60_measure_log_sweep_pair(INFINITY, 20, 10000, 0.5, -12, 0, frames, s.data(), inv.data()) ==
                  N60_MEASURE_ERR_ARGUMENT, "infinite rate");
        CHECK(n60_measure_log_sweep_pair(rate, 20, INFINITY, 0.5, -12, 0, frames, s.data(), inv.data()) ==
                  N60_MEASURE_ERR_ARGUMENT, "infinite end");
        CHECK(n60_measure_log_sweep_pair(rate, 20, 10000, INFINITY, -12, 0, frames, s.data(), inv.data()) ==
                  N60_MEASURE_ERR_ARGUMENT, "infinite duration");
    }
}

static void testEnvelopeDynamicsBlend() {
    std::vector<float> ir(1000, 0.0f);
    ir[0] = 1;
    ir[999] = 0.1f;
    double env[10];
    n60_measure_peak_envelope_db(ir.data(), 1000, 10, env);
    CHECK(env[0] == 0 && std::fabs(env[9] + 20) < 1e-5 && env[5] == -60, "envelope %g %g %g", env[0], env[9], env[5]);

    // Compressor 4:1 at -20 dB, no knee: -10 dB in gives -7.5 dB of gain; the inverse finds -10 dB.
    const double g = n60_measure_dynamics_gain_db(N60_MEASURE_DYNAMICS_COMPRESSOR, -20, 4, 0, 0, -INFINITY, -10);
    CHECK(std::fabs(g + 7.5) < 1e-12, "compressor gain %g", g);
    double in = 0;
    CHECK(n60_measure_dynamics_input_for_reduction(N60_MEASURE_DYNAMICS_COMPRESSOR, -20, 4, 0, -INFINITY, 7.5, &in) == 1 &&
              std::fabs(in + 10) < 1e-12,
          "compressor inverse");
    // Soft knee round trip for each kind.
    for (int kind = 0; kind < 3; ++kind)
        for (double x = -40; x < 0; x += 0.7) {
            const double gain = n60_measure_dynamics_gain_db(kind, -20, 3, 6, 0, -INFINITY, x);
            const double red = -gain;
            if (red <= 1e-9) continue;
            CHECK(n60_measure_dynamics_input_for_reduction(kind, -20, 3, 6, -INFINITY, red, &in) == 1 &&
                      std::fabs(in - x) < 1e-9,
                  "round trip kind %d at %g (%g)", kind, x, in);
        }
    CHECK(n60_measure_dynamics_input_for_reduction(N60_MEASURE_DYNAMICS_EXPANDER, -20, 3, 0, -10, 20, &in) == 0, "floor");
    CHECK(n60_measure_dynamics_input_for_reduction(N60_MEASURE_DYNAMICS_COMPRESSOR, -20, 1, 0, -INFINITY, 2, &in) == 0,
          "ratio 1");
    CHECK(n60_measure_dynamics_gain_db(N60_MEASURE_DYNAMICS_COMPRESSOR, -20, 4, 0, 3, -INFINITY, NAN) == 3, "NaN input");
    CHECK(std::isnan(n60_measure_dynamics_gain_db(7, -20, 4, 0, 0, -INFINITY, 0)), "unknown kind");

    CHECK(std::fabs(n60_measure_angular_distance_deg(0, 0, 90, 0) - 90) < 1e-9, "90 degrees");
    CHECK(std::fabs(n60_measure_angular_distance_deg(30, 0, 30, 0)) < 1e-6, "same direction");
    CHECK(std::fabs(n60_measure_angular_distance_deg(0, 90, 123, 90)) < 1e-6, "pole");
    // Two impulses at taps 10 and 20 with equal distance blend to one at 15, each half.
    std::vector<float> a(64, 0.0f), b(64, 0.0f), out(64);
    a[10] = 1;
    b[20] = 1;
    const float *irs[] = {a.data(), b.data()};
    const uint64_t lens[] = {64, 64};
    const double dist[] = {4, 4};
    CHECK(n60_measure_onset_blend(irs, lens, dist, 2, out.data(), 64) == N60_MEASURE_OK, "blend");
    CHECK(out[15] == 1.0f, "aligned at the mean onset (%g)", out[15]);
    CHECK(n60_measure_onset_blend(irs, lens, dist, 0, out.data(), 64) == N60_MEASURE_ERR_ARGUMENT, "count 0");
}

// E21 S15 part 3o (G122): the remaining shell statistics.
static void testRemainder() {
    const float taps[] = {0.5f, -0.25f, 0.125f};
    CHECK(n60_measure_l1_norm(taps, 3) == 0.875, "l1");
    CHECK(n60_measure_l1_norm(nullptr, 3) == 0, "l1 null");
    const double f[] = {100, 500, 1000, 2000, 4000}, a[] = {1, 2, 3, 4, 5}, b[] = {0, 0, 1, 1, 0};
    CHECK(std::fabs(n60_measure_band_offset_db(f, a, b, 5, 500, 2000) - (2.0 + 2.0 + 3.0) / 3.0) < 1e-15, "band offset");
    CHECK(n60_measure_band_offset_db(f, a, b, 5, 10, 20) == 0, "band offset none");
    double out[5];
    CHECK(n60_measure_relative_to_band_mean(f, a, 5, 500, 2000, out) == N60_MEASURE_OK, "relative ok");
    CHECK(std::fabs(out[2]) < 1e-15 && std::fabs(out[0] + 2) < 1e-15, "relative to band mean");
    CHECK(n60_measure_relative_to_band_mean(f, a, 5, 10, 20, out) == N60_MEASURE_OK && std::fabs(out[2]) < 1e-15, "whole mean");
    CHECK(n60_measure_relative_to_band_mean(f, a, 0, 10, 20, out) == N60_MEASURE_ERR_ARGUMENT, "relative empty");
    // Curtains: unity inside, 0 a transition beyond, half-way at half the transition.
    const double third = 1.0 / 3.0;
    CHECK(n60_measure_curtain_weight(1000, NAN, 2000, third) == 1, "inside high curtain");
    CHECK(std::fabs(n60_measure_curtain_weight(2000 * std::cbrt(2.0), NAN, 2000, third)) < 1e-15, "one third octave above");
    CHECK(std::fabs(n60_measure_curtain_weight(2000 * std::pow(2.0, third / 2), NAN, 2000, third) - 0.5) < 1e-12, "half way");
    CHECK(std::fabs(n60_measure_curtain_weight(100 / std::cbrt(2.0), 100, NAN, third)) < 1e-15, "below low curtain");
    CHECK(n60_measure_curtain_weight(0, 100, 200, third) == 0 && n60_measure_curtain_weight(150, NAN, NAN, third) == 1, "edges");
    CHECK(std::fabs(n60_measure_tilt_offset_db(1, 3, 2000, 1000) - 4) < 1e-12, "tilt one octave");
    CHECK(std::fabs(n60_measure_tilt_offset_db(0, 3, 0, 1000) - 3 * std::log2(1e-9 / 1000)) < 1e-9, "tilt at zero hz is floored");
    // Unsorted log interpolation: any order, held at the ends.
    const double uf[] = {1000, 100, 10000}, uv[] = {10, 0, 20};
    CHECK(n60_measure_log_interp_unsorted(uf, uv, 3, 10) == 0 && n60_measure_log_interp_unsorted(uf, uv, 3, 1e6) == 20, "held");
    CHECK(std::fabs(n60_measure_log_interp_unsorted(uf, uv, 3, std::sqrt(1000.0 * 100.0)) - 5) < 1e-9, "midpoint");
    CHECK(n60_measure_log_interp_unsorted(uf, uv, 0, 5) == 0, "none");
    // Test tone at the eight rates, over two blocks (absolute frame phase) with an impulse at frame 3.
    for (double rate : kRates) {
        std::vector<float> whole(256), first(100), second(156);
        n60_measure_test_tone(79, rate, 0, 256, 0.05, 3, 0.125, whole.data());
        n60_measure_test_tone(79, rate, 0, 100, 0.05, 3, 0.125, first.data());
        n60_measure_test_tone(79, rate, 100, 156, 0.05, 3, 0.125, second.data());
        for (int i = 0; i < 100; ++i) CHECK(whole[i] == first[i], "block 1 %g", rate);
        for (int i = 0; i < 156; ++i) CHECK(whole[100 + i] == second[i], "block 2 %g", rate);
        const double expect = 0.05 * std::sin(2.0 * kPi * 79.0 * 3.0 / rate) + 0.125;
        CHECK(std::fabs(whole[3] - expect) < 1e-6, "impulse %g", rate);
        CHECK(std::fabs(whole[10] - 0.05 * std::sin(2.0 * kPi * 79.0 * 10.0 / rate)) < 1e-6, "tone %g", rate);
    }
}

int main() {
    testScalars();
    testStatistics();
    testGatedDFT();
    testRotorAndExtension();
    testBands();
    testCrossfadeTaperGroupDelay();
    testSweep();
    testEnvelopeDynamicsBlend();
    testRemainder();
    if (failures != 0) {
        std::fprintf(stderr, "%d failure(s)\n", failures);
        return 1;
    }
    std::printf("measure lab stats: ok\n");
    return 0;
}
