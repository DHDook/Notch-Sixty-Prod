// E21 S15 part 3m (G118): behavioural harness for the MIMO shell maths (n60/mimo.h v5) through the C ABI at the eight
// standard rates (and their MIMO low rates). References are closed forms written here (impulses, delays, tones, known
// medians and weighted means). Bit-exact parity with the old Swift is the XCTest MIMOShellMathsCoreParityTests.
// Nothing here designs, stages or arms a treatment.
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <vector>

#include "n60/mimo.h"

static int failures = 0;
#define CHECK(cond, ...) do { if (!(cond)) { std::fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
    std::fprintf(stderr, __VA_ARGS__); std::fputc('\n', stderr); failures++; } } while (0)

static const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
static const double kPi = 3.14159265358979323846;
static const double kCentres[] = {25, 31.5, 40, 50, 63, 80, 100, 125, 160};

static double lowRateOf(double rate) {
    uint32_t d = 0;
    double low = 0;
    return n60_mimo_low_rate(rate, &d, &low) == N60_MIMO_OK ? low : 0;
}

static void testScalars() {
    CHECK(n60_mimo_abi_version() == N60_MIMO_ABI_VERSION, "version");
    CHECK(std::fabs(n60_mimo_probe_sweep_level_db(-10, 0) - (-10 - 20 * std::log10(std::sqrt(2.0)))) < 1e-12, "level");
    CHECK(n60_mimo_probe_sweep_level_db(10, -3) == -3, "ceiling");
    CHECK(std::fabs(n60_mimo_probe_peak_gain(-20) - static_cast<float>(0.1 * std::sqrt(2.0))) < 1e-7f, "gain");
    CHECK(n60_mimo_analysis_factor(2756.25) == 3, "factor 44.1");
    CHECK(n60_mimo_analysis_factor(3000) == 3, "factor 48");
    CHECK(n60_mimo_analysis_factor(9000) == 1, "factor high");
    const double v[] = {5, 1, 4, 2};
    CHECK(n60_mimo_upper_median(v, 4) == 4, "upper median");
    CHECK(std::isnan(n60_mimo_upper_median(v, 0)), "empty median");
    const double withNaN[] = {NAN, 3, 1};
    CHECK(n60_mimo_upper_median(withNaN, 3) == 3, "finite only");
    double grid[64];
    CHECK(n60_mimo_planner_grid(80, 150, 6, grid, 64) == 7, "grid count");
    CHECK(std::fabs(grid[6] - 150) < 1e-9 && grid[0] == 80, "grid ends");
    CHECK(n60_mimo_planner_grid(100, 50, 6, grid, 64) == 1 && grid[0] == 100, "degenerate grid");
    CHECK(n60_mimo_log_frequency_grid(20, 150, 1, grid) == N60_MIMO_ERR_ARGUMENT, "one-point grid");
}

static void testResponses() {
    for (double rate : kRates) {
        // A unit impulse delayed by 7 samples reads 0 dB everywhere; a half-amplitude one -6.02 dB.
        std::vector<float> ir(64, 0.0f);
        ir[7] = 1.0f;
        CHECK(std::fabs(n60_mimo_magnitude_db(ir.data(), ir.size(), 63, rate)) < 1e-9, "unit %g", rate);
        CHECK(std::fabs(n60_mimo_max_gain_db(ir.data(), ir.size(), 20, 150, rate)) < 1e-9, "max %g", rate);
        ir[7] = 0.5f;
        double f[96], db[96];
        CHECK(n60_mimo_transfer_function(ir.data(), ir.size(), rate, 96, f, db) == N60_MIMO_OK, "tf");
        CHECK(std::fabs(f[0] - 10) < 1e-12 && std::fabs(f[95] - 200) < 1e-9, "tf grid");
        CHECK(std::fabs(db[40] + 20 * std::log10(2.0)) < 1e-9, "tf level %g", rate);
        CHECK(n60_mimo_magnitude_db(nullptr, 0, 50, rate) == N60_MIMO_SILENT_DB, "empty");
        // Interpolation is linear in log frequency and clamps outside.
        const double fr[] = {10, 100, 1000}, lv[] = {0, 10, 30};
        const double at[] = {5, std::sqrt(10.0 * 100.0), 2000};
        double out[3];
        CHECK(n60_mimo_interp_log_db(fr, lv, 3, at, 3, out) == N60_MIMO_OK, "interp");
        CHECK(out[0] == 0 && std::fabs(out[1] - 5) < 1e-12 && out[2] == 30, "interp values");
    }
}

static void testLowRateAnalysis() {
    for (double rate : kRates) {
        const double low = lowRateOf(rate);
        CHECK(low > 0, "low rate %g", rate);
        // An exponentially decaying 63 Hz tone over one second plus a small seeded noise: high SNR at 63 Hz.
        const uint64_t n = static_cast<uint64_t>(low);
        std::vector<float> x(n);
        uint32_t seed = 1;
        for (uint64_t i = 0; i < n; ++i) {
            seed = seed * 1664525u + 1013904223u;
            const double noise = (static_cast<double>(seed >> 8) / 16777216.0 - 0.5) * 1e-4;
            x[i] = static_cast<float>(std::exp(-static_cast<double>(i) / (0.05 * low)) *
                                      std::sin(2 * kPi * 63 * static_cast<double>(i) / low) + noise);
        }
        double snr[9];
        CHECK(n60_mimo_band_snr_db(x.data(), n, low, kCentres, 9, snr) == N60_MIMO_OK, "snr %g", rate);
        CHECK(snr[4] > 40, "snr 63 Hz %g: %g", rate, snr[4]);
        // Too short a response (tail under 80 ms) is unanalysable.
        CHECK(n60_mimo_band_snr_db(x.data(), static_cast<uint64_t>(0.2 * low), low, kCentres, 9, snr) ==
                  N60_MIMO_ERR_UNANALYSABLE, "short %g", rate);
        // A unit impulse has a flat spectrum: every third-octave band reads 0 dB (|H| = 1, Goertzel power 1).
        std::vector<float> impulse(n, 0.0f);
        impulse[0] = 1.0f;
        double levels[9];
        CHECK(n60_mimo_third_octave_levels_db(impulse.data(), n, low, kCentres, 9, levels) == N60_MIMO_OK, "levels");
        for (double l : levels) CHECK(std::fabs(l) < 1e-6, "flat %g: %g", rate, l);
        std::vector<float> silent(n, 0.0f);
        CHECK(n60_mimo_third_octave_levels_db(silent.data(), n, low, kCentres, 9, levels) == N60_MIMO_ERR_UNANALYSABLE,
              "silent");
        // Upsampling by the analysis factor keeps the end points and interpolates linearly.
        const uint32_t factor = n60_mimo_analysis_factor(low);
        const float in[] = {0, 1, -1};
        std::vector<float> up(2 * factor + 1);
        CHECK(n60_mimo_upsample_linear(in, 3, factor, up.data(), up.size()) == up.size(), "upsample");
        CHECK(up[0] == 0 && up[factor] == 1 && up[2 * factor] == -1, "upsample ends");
        if (factor > 1) CHECK(std::fabs(up[1] - 1.0f / static_cast<float>(factor)) < 1e-7f, "upsample slope");
    }
}

static void testEffortAndBounds() {
    // Two sources, 64 taps. Source 0's delta row is one tap of 0.5 in each feed: flat effort (slope 0), bound 0.5 sqrt 2.
    const uint32_t S = 2, T = 64;
    std::vector<float> delta(S * S * T, 0.0f);
    delta[(0 * S + 0) * T + 3] = 0.5f;
    delta[(0 * S + 1) * T + 5] = 0.5f;
    for (double rate : kRates) {
        const double low = lowRateOf(rate);
        CHECK(std::fabs(n60_mimo_effort_slope_db_per_octave(delta.data(), S, T, low, 0, 120)) < 1e-9, "flat %g", rate);
        CHECK(n60_mimo_effort_slope_db_per_octave(delta.data(), S, T, low, 1, 120) == 120, "silent row");
        CHECK(n60_mimo_effort_slope_db_per_octave(delta.data(), S, T, low, 0, NAN) == 0, "no limit");
    }
    float bounds[2];
    CHECK(n60_mimo_row_gain_bounds(delta.data(), S, T, bounds) == N60_MIMO_OK, "bounds");
    CHECK(std::fabs(bounds[0] - 0.5f * std::sqrt(2.0f)) < 1e-6f, "row 0: %g", bounds[0]);
    CHECK(bounds[1] == 1e-4f, "row 1 floor");
    CHECK(n60_mimo_row_gain_bounds(delta.data(), S, 0, bounds) == N60_MIMO_ERR_ARGUMENT, "no taps");
}

static void testProbeCapture() {
    for (double rate : kRates) {
        // A deconvolution with an arrival of 0.25 at 0.1 s and a floor of 1e-3: kept from 5 ms before, scaled by 1 / gain.
        const uint64_t n = static_cast<uint64_t>(3 * rate);
        std::vector<float> circular(n, 0.0f);
        const uint64_t arrival = static_cast<uint64_t>(0.1 * rate);
        circular[arrival] = 0.25f;
        for (uint64_t i = arrival + 1; i < n; ++i) circular[i] = (i % 2 ? 1e-3f : -1e-3f);
        std::vector<float> recording(n, 0.0f);
        recording[10] = 0.5f;
        std::vector<float> out(n);
        n60_mimo_probe_capture info{};
        CHECK(n60_mimo_probe_capture_response(circular.data(), n, recording.data(), n, n / 2, 0.5f, rate, 0.005, 1.0,
                                              out.data(), n, &info) == N60_MIMO_OK, "capture %g", rate);
        const uint64_t lead = static_cast<uint64_t>(std::round(0.005 * rate));
        CHECK(info.peak_index == arrival && info.start == arrival - lead, "arrival %g", rate);
        CHECK(info.count == lead + static_cast<uint64_t>(std::round(rate)), "length %g", rate);
        CHECK(out[lead] == 0.5f, "scaled");
        CHECK(std::fabs(info.estimated_snr_db - 20 * std::log10(250.0)) < 1e-3, "snr %g", info.estimated_snr_db);
        CHECK(std::fabs(info.capture_peak_dbfs + 20 * std::log10(2.0)) < 1e-6 && info.clipped == 0, "peak");
        std::fill(circular.begin(), circular.end(), 0.0f);
        CHECK(n60_mimo_probe_capture_response(circular.data(), n, recording.data(), n, n / 2, 0.5f, rate, 0.005, 1.0,
                                              out.data(), n, &info) == N60_MIMO_ERR_UNANALYSABLE, "silent %g", rate);
    }
}

static void testDecayAndSpatial() {
    // Seat 0: 0.4 -> 0.2 and 0.5 -> 0.25; seat 1: 0.4 -> NaN and 0.3 -> 0.45. Improvements 0.5, 0.5, -0.5: median 0.5.
    const double before[] = {0.4, 0.5, 0.4, 0.3}, after[] = {0.2, 0.25, NAN, 0.45};
    const uint32_t pairs[] = {2, 2};
    double ratio[4];
    uint32_t comparable[2];
    double median = 0;
    CHECK(n60_mimo_decay_judge(before, after, pairs, 2, ratio, comparable, &median) == N60_MIMO_OK, "judge");
    CHECK(comparable[0] == 2 && comparable[1] == 1 && std::isnan(ratio[2]), "comparable");
    CHECK(std::fabs(median - 0.5) < 1e-12 && std::fabs(ratio[3] - 1.5) < 1e-12, "median");
    CHECK(std::fabs(n60_mimo_decay_disagreement(before, after, 4) - 0.5) < 1e-12, "disagreement");
    CHECK(std::isnan(n60_mimo_decay_disagreement(before, after, 0)), "no pairs");

    // One source, one frequency, two seats weighted 1 and 3: baseline 0 and 4 dB (mean 3), treated 2 and 2 (mean 2).
    const double base[] = {0, 4}, treated[] = {2, 2}, weights[] = {1, 3};
    n60_mimo_spatial_stats per{}, all{};
    CHECK(n60_mimo_spatial_stats_compute(base, treated, weights, 1, 1, 2, &per, &all) == N60_MIMO_OK, "spatial");
    CHECK(std::fabs(per.baseline_rms_db - std::sqrt(0.25 * 9 + 0.75 * 1)) < 1e-12, "baseline rms");
    CHECK(per.treated_rms_db == 0 && std::fabs(per.max_mean_shift_db - 1) < 1e-12, "treated");
    CHECK(std::fabs(per.worst_seat_increase_db - 0) < 1e-12, "worst");  // |2-3| - |0-3| = -2, |2-3| - |4-3| = 0
    CHECK(all.baseline_rms_db == per.baseline_rms_db, "aggregate");
    const double badWeights[] = {1, 0};
    CHECK(n60_mimo_spatial_stats_compute(base, treated, badWeights, 1, 1, 2, &per, &all) == N60_MIMO_ERR_ARGUMENT, "w");
}

static void testFiltersAndPlants() {
    for (double rate : kRates) {
        const double low = lowRateOf(rate);
        // Two sources, 8 taps, tau 2 ms. E(0, 1) is one tap of 0.5 at 3; feeds are unit impulses.
        const uint32_t S = 2, T = 8;
        std::vector<float> delta(S * S * T, 0.0f);
        delta[(0 * S + 1) * T + 3] = 0.5f;
        const float feeds[] = {1, 1};
        const uint32_t lengths[] = {1, 1};
        const uint64_t L = n60_mimo_source_filter_length(T, 0.002, low);
        const uint64_t tau = static_cast<uint64_t>(std::round(0.002 * low));
        CHECK(L == std::max<uint64_t>(T, tau + 1) + 256, "length %g", rate);
        std::vector<float> out(S * L);
        CHECK(n60_mimo_source_filters(delta.data(), S, T, 0.002, low, feeds, lengths, -1, 1, out.data(), out.size()) ==
                  N60_MIMO_OK, "all");
        CHECK(out[tau] == 1 && out[3] == (tau == 3 ? 1.5f : 0.5f) && out[L + tau] == 1, "all values %g", rate);
        CHECK(n60_mimo_source_filters(delta.data(), S, T, 0.002, low, feeds, lengths, 1, 1, out.data(), out.size()) ==
                  N60_MIMO_OK, "solo");
        CHECK(out[tau] == (tau == 3 ? 0.5f : 0.0f) && out[3] == 0.5f && out[L + tau] == 1, "solo values %g", rate);
        CHECK(n60_mimo_source_filters(delta.data(), S, T, 0.002, low, feeds, lengths, 2, 1, out.data(), out.size()) ==
                  N60_MIMO_ERR_ARGUMENT, "solo out of range");

        // Arrival and trimming of a plant: onset at 10 % of the peak, tail below 1e-6 dropped.
        std::vector<float> plant(100, 0.0f);
        plant[20] = 0.05f;
        plant[22] = 1.0f;
        plant[30] = 1e-7f;
        uint64_t index = 0;
        CHECK(n60_mimo_arrival_index(plant.data(), plant.size(), 0.1f, &index) == 1 && index == 22, "arrival");
        CHECK(n60_mimo_trimmed_length(plant.data(), plant.size(), 1e-6f) == 23, "trim");
        std::fill(plant.begin(), plant.end(), 0.0f);
        CHECK(n60_mimo_arrival_index(plant.data(), plant.size(), 0.1f, &index) == 0, "silent arrival");
        CHECK(n60_mimo_trimmed_length(plant.data(), plant.size(), 1e-6f) == 0, "silent trim");

        // A first-order high-pass at 40 Hz (device rate) falls 10 dB under its 80-150 Hz level near 13 Hz.
        const uint64_t n = static_cast<uint64_t>(rate);
        std::vector<float> hp(n);
        const double a = std::exp(-2 * kPi * 40 / rate);
        double y = 0, xPrev = 0;
        for (uint64_t i = 0; i < n; ++i) {
            const double x = i == 0 ? 1.0 : 0.0;
            y = a * (y + x - xPrev);
            xPrev = x;
            hp[i] = static_cast<float>(y);
        }
        const double point = n60_mimo_minus_ten_db_point(hp.data(), n, rate);
        CHECK(point > 11 && point < 15, "-10 dB point %g: %g", rate, point);
        std::vector<float> flat(16, 0.0f);
        flat[0] = 1;
        CHECK(n60_mimo_minus_ten_db_point(flat.data(), flat.size(), rate) == 0, "flat never falls");
    }
}

// E21 S15 part 3q (G124): plant-model delay taps and impulse scaling (mimo v5, append-only).
static void testPart3q() {
    CHECK(n60_mimo_fractional_delay_taps(0, 1, nullptr, 0) == 1, "zero delay");
    CHECK(n60_mimo_fractional_delay_taps(-3, 1, nullptr, 0) == 1, "negative clamps");
    CHECK(n60_mimo_fractional_delay_taps(NAN, 1, nullptr, 0) == 1, "NaN clamps");
    CHECK(n60_mimo_fractional_delay_taps(INFINITY, 1, nullptr, 0) == 1, "infinity clamps");
    CHECK(n60_mimo_fractional_delay_taps(1e19, 1, nullptr, 0) == 0, "too long");
    float taps[8];
    for (float &t : taps) t = 9;
    CHECK(n60_mimo_fractional_delay_taps(5, -0.5f, taps, 8) == 6, "whole delay");
    CHECK(taps[5] == -0.5f && taps[0] == 0 && taps[4] == 0 && taps[6] == 9, "whole taps");
    CHECK(n60_mimo_fractional_delay_taps(2.25, 2, taps, 2) == 4 && taps[0] == 0, "short buffer is sized, not written");
    CHECK(n60_mimo_fractional_delay_taps(2.25, 2, taps, 8) == 4, "fraction count");
    CHECK(taps[2] == 1.5f && taps[3] == 0.5f && taps[1] == 0, "fraction taps %g %g", taps[2], taps[3]);
    // A lane delay in milliseconds at every standard rate lands on the right samples.
    for (double rate : kRates) {
        const double frames = 0.0123 * rate;
        const uint64_t n = n60_mimo_fractional_delay_taps(frames, 1, nullptr, 0);
        std::vector<float> d(n);
        CHECK(n60_mimo_fractional_delay_taps(frames, 1, d.data(), n) == n, "count at %g", rate);
        double sum = 0, centroid = 0;
        for (uint64_t i = 0; i < n; ++i) {
            sum += d[i];
            centroid += double(i) * d[i];
        }
        CHECK(std::fabs(sum - 1) < 1e-6 && std::fabs(centroid / sum - frames) < 1e-4, "centroid %g at %g", centroid, rate);
    }
    const float in[] = {0.05f, -0.1f, 0.0125f};
    float out[3];
    n60_mimo_divide(in, 3, 0.05f, out);
    for (int i = 0; i < 3; ++i) CHECK(out[i] == in[i] / 0.05f, "divide %d", i);
    float inPlace[] = {0.05f, -0.1f, 0.0125f};
    n60_mimo_divide(inPlace, 3, 0.05f, inPlace);
    for (int i = 0; i < 3; ++i) CHECK(inPlace[i] == out[i], "in place %d", i);
}

int main() {
    testScalars();
    testPart3q();
    testResponses();
    testLowRateAnalysis();
    testEffortAndBounds();
    testProbeCapture();
    testDecayAndSpatial();
    testFiltersAndPlants();
    if (failures == 0) std::printf("mimo shell maths: ok\n");
    return failures == 0 ? 0 : 1;
}
