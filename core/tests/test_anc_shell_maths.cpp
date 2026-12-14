// E21 S15 part 3l (G117, G123): behavioural harness for the Quiet Zone, feed-forward and protection shell maths
// (n60/anc_design.h v4) through the C ABI at the eight standard rates. References are closed forms written here (known
// impulses, delays, tones, gains and lines). Bit-exact parity with the old Swift is the XCTest AncShellMathsCoreParityTests.
// Nothing here produces audio, arms anything or touches a live ANC path.
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <vector>

#include "n60/anc_design.h"

static int failures = 0;
#define CHECK(cond, ...) do { if (!(cond)) { std::fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
    std::fprintf(stderr, __VA_ARGS__); std::fputc('\n', stderr); failures++; } } while (0)

static const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
static const double kPi = 3.14159265358979323846;

static void testScalars() {
    CHECK(n60_anc_design_abi_version() == N60_ANC_DESIGN_ABI_VERSION, "version");
    CHECK(std::fabs(n60_anc_amplitude_db_floor(0.1, 1e-12) + 20) < 1e-12, "amp db");
    CHECK(std::fabs(n60_anc_amplitude_db_floor(0, 1e-12) + 240) < 1e-9, "amp floor");
    CHECK(std::fabs(n60_anc_power_db_floor(0.01, 1e-30) + 20) < 1e-12, "power db");
    CHECK(std::fabs(n60_anc_power_ratio_db(100, 1) - 20) < 1e-12, "ratio");
    CHECK(std::fabs(n60_anc_reduction_db(1, 0.1) - 20) < 1e-12, "reduction");
    CHECK(std::fabs(n60_anc_reduction_db(1, 0) - 300) < 1e-9, "reduction floor");
    CHECK(std::fabs(n60_anc_phase_degrees(0, 1) - 90) < 1e-12, "phase");
    CHECK(n60_anc_phase_step_degrees(170, -170) == 20, "wrap");
    CHECK(n60_anc_mean_power_db(0) == -INFINITY, "mean power zero");
    CHECK(std::fabs(n60_anc_smoothing_alpha(1, 1) - (1 - std::exp(-1.0))) < 1e-15, "alpha");
    const n60_anc_complex a{1, 0}, b{std::pow(10.0, 0.4 / 20), 0}, c{std::cos(0.2), std::sin(0.2)};
    CHECK(n60_anc_phasors_close(a, b, 0.5, 5) == 1, "close in dB");
    CHECK(n60_anc_phasors_close(a, c, 0.5, 5) == 0, "11.5 degrees apart");
    CHECK(n60_anc_phasors_close(n60_anc_complex{0, 0}, n60_anc_complex{1e-10, 0}, 0.5, 5) == 1, "both tiny");
}

// A delayed, scaled impulse per repeat at fd: onset, bulk, taps, bound, coherence.
static void testEchoSide() {
    for (double rate : kRates) {
        const double fd = 2000.0;
        const uint32_t length = 256, repeats = 3;
        const int delay = 40 + int(rate / 48000);
        std::vector<float> data(length * repeats, 0.0f);
        std::vector<uint32_t> lengths(repeats, length);
        for (uint32_t r = 0; r < repeats; ++r) {
            data[r * length + delay] = 0.5f;
            data[r * length + delay + 1] = 0.25f;
        }
        std::vector<float> taps(512), bound(512);
        n60_anc_echo_side_result out{};
        const int margin = int(std::round(0.001 * fd));
        CHECK(n60_anc_echo_side(data.data(), lengths.data(), repeats, 0.1f, 0.0316f, margin, 512, 512, 3.0, taps.data(),
                                bound.data(), &out) == N60_ANC_DESIGN_OK, "side %g", rate);
        CHECK(out.bulkDelay == delay - margin, "bulk %d", out.bulkDelay);
        CHECK(out.tapCount == uint32_t(margin + 2), "taps %u", out.tapCount);
        CHECK(taps[margin] == 0.5f && taps[margin + 1] == 0.25f, "mean");
        CHECK(out.deviation == 0 && bound[margin] == 0, "identical repeats");
        std::vector<double> grid;
        for (int k = 0; k < 16; ++k) grid.push_back(25 * std::pow(2.0, k / 6.0));
        const double coherence = n60_anc_repeat_coherence(data.data(), lengths.data(), repeats, grid.data(),
                                                          uint32_t(grid.size()), fd);
        CHECK(std::fabs(coherence - 1) < 1e-12, "coherence %g", coherence);
        // A path too late for the bulk limit.
        CHECK(n60_anc_echo_side(data.data(), lengths.data(), repeats, 0.1f, 0.0316f, 0, 512, 10, 3.0, taps.data(),
                                bound.data(), &out) == N60_ANC_ERR_DELAY, "delay");
        std::vector<float> silent(length * repeats, 0.0f);
        CHECK(n60_anc_echo_side(silent.data(), lengths.data(), repeats, 0.1f, 0.0316f, 0, 512, 512, 3.0, taps.data(),
                                bound.data(), &out) == N60_ANC_ERR_SILENT, "silent");
    }
}

static void testResponsesAndResample() {
    for (double rate : kRates) {
        // A pure delay of d samples: H(f) = e^{-j 2 pi f d / rate}, also past the 4,096-sample re-anchor.
        const uint32_t d = 5000;
        std::vector<float> h(d + 1, 0.0f);
        h[d] = 1;
        const double f = 100;
        const n60_anc_complex r = n60_anc_impulse_response_at(h.data(), uint32_t(h.size()), f, rate);
        const double phase = -2 * kPi * f * d / rate;
        CHECK(std::fabs(r.re - std::cos(phase)) < 1e-9 && std::fabs(r.im - std::sin(phase)) < 1e-9, "delay %g", rate);
        std::vector<double> taps(d + 1, 0.0);
        taps[d] = 1;
        const n60_anc_complex q = n60_anc_fir_response_direct(taps.data(), uint32_t(taps.size()), f, rate);
        CHECK(std::fabs(q.re - std::cos(phase)) < 1e-9 && std::fabs(q.im - std::sin(phase)) < 1e-9, "direct");
        const n60_anc_complex s = n60_anc_advance_phasor(r, f, int32_t(d), rate);
        CHECK(std::fabs(s.re - 1) < 1e-9 && std::fabs(s.im) < 1e-9, "advance undoes the delay");
    }
    // Ratio 1 resample is the identity scaled by 1 at integer positions.
    std::vector<float> taps = {0, 1, 0.5f, 0.25f, 0};
    CHECK(n60_anc_echo_resample_count(5, 1, 512) == 5, "count");
    CHECK(n60_anc_echo_resample_count(100, 0.5, 64) == 64, "count capped");
    std::vector<float> out(5);
    n60_anc_echo_resample(taps.data(), 5, 1.0, out.data(), 5);
    for (int i = 0; i < 5; ++i) CHECK(std::fabs(out[i] - taps[i]) < 1e-7, "identity %d", i);
    const float b[] = {0, 1, 0.5f, 0, 0};
    CHECK(n60_anc_change_energy(taps.data(), 5, b, 5) == 0.0625f, "energy");
    CHECK(std::isnan(n60_anc_change_energy(taps.data(), 5, b, 4)), "energy refuses a short b");
    CHECK(n60_anc_l1(taps.data(), 5) == 1.75, "l1");
}

static void testLineAndClock() {
    for (double rate : kRates) {
        std::vector<double> x, y;
        for (int k = 0; k < 20; ++k) {
            x.push_back(1000 + k * 512.0);
            y.push_back(10 + (k * 512.0) / rate);
        }
        double slope = 0, intercept = 0, worst = 0;
        CHECK(n60_anc_line_fit(x.data(), y.data(), 20, &slope, &intercept, &worst) == N60_ANC_DESIGN_OK, "fit");
        CHECK(std::fabs(slope * rate - 1) < 1e-9 && std::fabs(intercept) < 1e-12 && worst < 1e-12, "line %g", rate);
        CHECK(std::fabs(n60_anc_clock_drift_ppm(1 / rate, 1 / rate, rate, rate)) < 1e-6, "no drift");
        CHECK(std::fabs(n60_anc_clock_drift_ppm(1 / (rate * 1.0001), 1 / rate, rate, rate) - 100) < 1e-6, "100 ppm");
    }
    const double flatX[] = {1, 1, 1}, flatY[] = {0, 1, 2};
    double s, c, w;
    CHECK(n60_anc_line_fit(flatX, flatY, 3, &s, &c, &w) == N60_ANC_ERR_SILENT, "degenerate");
}

static void testProbeAndLoopback() {
    for (double rate : kRates) {
        // A noise-like probe placed at a known offset over a faint floor.
        uint32_t seed = 12345;
        auto next = [&] { seed = seed * 1664525u + 1013904223u; return float(int32_t(seed >> 8) % 2000 - 1000) / 1000.0f; };
        const uint32_t n = 256, offset = 300 + uint32_t(rate / 44100);
        std::vector<float> probe(n), recorded(offset + n + 200);
        for (auto &v : probe) v = 0.5f * next();
        for (auto &v : recorded) v = 0.001f * next();
        for (uint32_t i = 0; i < n; ++i) recorded[offset + i] += probe[i];
        n60_anc_probe_result p{};
        CHECK(n60_anc_probe_onset(probe.data(), n, recorded.data(), uint32_t(recorded.size()), 0.8, &p) ==
              N60_ANC_DESIGN_OK, "probe %g", rate);
        CHECK(p.onset == int32_t(offset) && p.bestScore > 0.99 && p.snrDB > 40, "onset %d %g", p.onset, p.snrDB);
        n60_anc_loopback_result l{};
        CHECK(n60_anc_loopback_correlate(probe.data(), n, recorded.data(), uint32_t(recorded.size()), &l) ==
              N60_ANC_DESIGN_OK, "loopback");
        CHECK(l.bestIndex == int32_t(offset) && l.secondScore < 0.5 && l.snrDB > 40, "loopback %d", l.bestIndex);
    }
    double values[] = {3, 1, 2, 10};
    double spread = 0;
    CHECK(n60_anc_upper_median_spread(values, 4, &spread) == 3 && spread == 7, "upper median");
}

static void testPathBands() {
    for (double rate : kRates) {
        // A pure delay of 2 ms at unit gain: every band reads gain 1 and delay 2 ms.
        const uint32_t d = uint32_t(std::lround(0.002 * rate));
        std::vector<float> h(d + 1, 0.0f);
        h[d] = 1;
        n60_anc_path_band bands[N60_ANC_PATH_BAND_CAPACITY];
        const uint32_t count = n60_anc_combined_path_bands(h.data(), uint32_t(h.size()), rate, bands,
                                                           N60_ANC_PATH_BAND_CAPACITY);
        CHECK(count == 15, "bands %u", count);
        for (uint32_t i = 0; i < count; ++i) {
            CHECK(std::fabs(bands[i].gain - 1) < 1e-9, "gain");
            CHECK(std::fabs(bands[i].delaySeconds - double(d) / rate) < 1e-9, "delay %g", bands[i].delaySeconds);
        }
        // Rendered = dry delayed by k samples at gain 0.5: band transfer reads both.
        const uint32_t n = uint32_t(rate / 4), k = 8;
        std::vector<float> dry(n), wet(n, 0.0f);
        for (uint32_t i = 0; i < n; ++i) dry[i] = float(std::sin(2 * kPi * (40 + 200.0 * i / n) * i / rate));
        for (uint32_t i = k; i < n; ++i) wet[i] = 0.5f * dry[i - k];
        double gain = 0, delay = 0;
        CHECK(n60_anc_band_transfer(dry.data(), wet.data(), n, 80, 120, rate, &gain, &delay) == N60_ANC_DESIGN_OK, "xfer");
        CHECK(std::fabs(gain - 0.5) < 0.02 && std::fabs(delay - k / rate) < 2e-5, "xfer %g %g", gain, delay);
        CHECK(n60_anc_hann_power(dry.data(), n, 100, rate) > 0, "hann power");
    }
    const float x[] = {1, 3, 5, 7, 9};
    float y[2];
    CHECK(n60_anc_boxcar_decimate(x, 5, 2, y) == 2 && y[0] == 2 && y[1] == 6, "boxcar");
}

static void testSweepAndRecords() {
    for (double rate : kRates) {
        const uint32_t n = n60_anc_log_sweep_length(rate, 0.5, 0.1);
        CHECK(n == uint32_t(0.5 * rate) + uint32_t(0.1 * rate), "length");
        std::vector<float> s(n);
        n60_anc_log_sweep(rate, 15, 640, 0.5, 0.01, 0.5, s.data(), n);
        float peak = 0;
        for (float v : s) peak = std::fmax(peak, std::fabs(v));
        CHECK(peak <= 0.5f && peak > 0.49f && s[0] == 0 && s[n - 1] == 0, "sweep %g", rate);
    }
    const float data[] = {1, 2, 3, 3, 2};
    const uint32_t lengths[] = {3, 2};
    float mean[3];
    CHECK(n60_anc_ragged_mean(data, lengths, 2, mean) == 3 && mean[0] == 2 && mean[1] == 2 && mean[2] == 1.5f, "mean");
    float sum[3];
    CHECK(n60_anc_padded_sum(data, 3, data + 3, 2, sum) == 3 && sum[0] == 4 && sum[2] == 3, "padded");
}

static void testPlantAndStatistics() {
    const n60_anc_complex l[] = {{1, 0}, {0, 0}}, r[] = {{0, 0}, {1, 0}};
    CHECK(n60_anc_bass_condition_gram_db(l, r, 2) == 0, "identity plant");
    const n60_anc_complex same[] = {{1, 0}, {1, 0}};
    CHECK(std::isinf(n60_anc_bass_condition_gram_db(same, same, 2)), "rank one");
    CHECK(std::isinf(n60_anc_bass_condition_gram_db(l, r, 1)), "one row");
    const n60_anc_complex v[] = {{1, 0}, {1, 0}};
    n60_anc_complex m{};
    double scatter = 1;
    CHECK(n60_anc_complex_mean_scatter(v, 2, &m, &scatter) == N60_ANC_DESIGN_OK && m.re == 1 && scatter == 0, "scatter");
    const n60_anc_complex quiet[] = {{1, 0}, {-1, 0}};
    CHECK(n60_anc_complex_mean_scatter(quiet, 2, &m, &scatter) == N60_ANC_ERR_SILENT, "too quiet");
    const double values[] = {1, 3};
    double mean = 0, spread = 0;
    n60_anc_mean_spread(values, 2, &mean, &spread);
    CHECK(mean == 2 && spread == 1, "mean spread");
    // Upper median of the neighbours within an octave, never above the band itself.
    const double f[] = {40, 50, 63, 200}, means[] = {-40, -10, -42, -50};
    double floors[4];
    CHECK(n60_anc_noise_floors(f, means, 4, floors) == N60_ANC_DESIGN_OK, "floors");
    n60_anc_design_test_fail_alloc(1);
    CHECK(n60_anc_noise_floors(f, means, 4, floors) == N60_ANC_DESIGN_ERR_ALLOC, "floors report allocation failure");
    CHECK(n60_anc_noise_floors(f, means, 4, floors) == N60_ANC_DESIGN_OK, "hook is one-shot");
    CHECK(floors[1] == -40 && floors[0] == -40 && floors[3] == -50, "floor %g %g", floors[0], floors[1]);
    const double positions[] = {0, 0, 0, 0.2, 0, 0, 1, 0, 0};
    uint32_t idx[3];
    double w[3];
    CHECK(n60_anc_head_weights(positions, 3, 0.1, 0, 0, 0.5, 3, idx, w) == 2 && w[0] == 0.5 && w[1] == 0.5, "weights");
    CHECK(n60_anc_head_weights(positions, 3, 0, 0, 0, 0.5, 3, idx, w) == 1 && idx[0] == 0, "on a point");
    CHECK(n60_anc_head_weights(positions, 3, 5, 0, 0, 0.5, 3, idx, w) == 0, "out of range");
    double room[3];
    n60_anc_head_room_position(1, 2, 0, 0, 0, 0.1, -1, room);
    CHECK(room[0] == 2 && room[1] == 2 && room[2] == 0.1, "room position");
    const double lat[] = {1, 2}, up[] = {1.5, 2}, jit[] = {0.1, 0.1}, sig[] = {0.01, 0.02};
    double sums[5];
    n60_anc_latency_sums(lat, up, jit, sig, 2, sums);
    CHECK(sums[0] == 3 && sums[1] == 0.5 && std::fabs(sums[4] - (3 + 0.5 + 0.2 + 3 * 0.03)) < 1e-12, "latency");
}

static void testProtection() {
    std::vector<double> f, db;
    for (int k = 0; k < 40; ++k) {
        const double hz = 20 * std::pow(2.0, k / 6.0);
        f.push_back(hz);
        db.push_back(hz >= 80 ? 0.0 : -12 * std::log2(80 / hz)); // 12 dB/octave below 80 Hz
    }
    double hz = 0;
    CHECK(n60_anc_excursion_lower_limit_hz(f.data(), db.data(), uint32_t(f.size()), &hz) == 1, "limit");
    n60_anc_design_test_fail_alloc(1);
    CHECK(n60_anc_excursion_lower_limit_hz(f.data(), db.data(), uint32_t(f.size()), &hz) == -1, "limit reports allocation failure");
    CHECK(std::fabs(hz - 80 * std::pow(2.0, -10.0 / 12)) < 0.5, "limit %g", hz);
    CHECK(n60_anc_excursion_cap_dbfs(160, 80, NAN, -12, 12, -80) == -12, "passband");
    CHECK(std::fabs(n60_anc_excursion_cap_dbfs(40, 80, NAN, -12, 12, -80) + 24) < 1e-12, "one octave down");
    CHECK(std::fabs(n60_anc_excursion_cap_dbfs(40, 80, 80, -12, 12, -80) + 12) < 1e-12, "sub carries it");
    CHECK(n60_anc_excursion_cap_dbfs(-1, 80, NAN, -12, 12, -80) == -80, "invalid");
    CHECK(n60_anc_excursion_tracked_cap_dbfs(80, 80, NAN, -12, 12, -80, 0.1) < -12, "tracked lower");
    CHECK(std::fabs(n60_anc_thermal_mean(0, 1e9, 60, 1) - 0.5) < 1e-12, "thermal settles at peak^2 / 2");
    float re = 3, im = 4;
    n60_anc_limit_gain(&re, &im, 1);
    CHECK(std::fabs(std::hypot(re, im) - 1) < 1e-6, "limit gain");
    re = 0.3f; im = 0.4f;
    n60_anc_limit_gain(&re, &im, 1);
    CHECK(re == 0.3f && im == 0.4f, "only lowers");
    std::vector<float> block(128, 0.0f);
    CHECK(n60_anc_microphone_check(block.data(), 128, 0.999f, 0.01, 0.1) == N60_ANC_MIC_OK, "silence");
    std::fill(block.begin(), block.end(), 0.05f);
    CHECK(n60_anc_microphone_check(block.data(), 128, 0.999f, 0.01, 0.1) == N60_ANC_MIC_FROZEN, "frozen");
    for (size_t i = 0; i < block.size(); ++i) block[i] = (i % 2) ? 0.2f : 0.1f;
    CHECK(n60_anc_microphone_check(block.data(), 128, 0.999f, 0.01, 0.1) == N60_ANC_MIC_DC_OFFSET, "offset");
    block[3] = 1; block[5] = -1;
    CHECK(n60_anc_microphone_check(block.data(), 128, 0.999f, 0.01, 0.1) == N60_ANC_MIC_CLIPPED, "clipped");
    block[7] = NAN;
    CHECK(n60_anc_microphone_check(block.data(), 128, 0.999f, 0.01, 0.1) == N60_ANC_MIC_NON_FINITE, "non-finite");
}

static void testTonal() {
    for (double rate : kRates) {
        const float w[] = {0.5f, 0.0f};
        const double hz[] = {50};
        double phase[] = {0};
        std::vector<float> out(64);
        n60_anc_tonal_synth(w, hz, 1, rate, phase, out.data(), 64);
        for (int n = 0; n < 64; ++n)
            CHECK(std::fabs(out[n] - 0.5 * std::cos(2 * kPi * 50 * n / rate)) < 1e-6, "synth %g", rate);
    }
    const float weight[] = {1, 1}, reference[] = {2, 0}, path[] = {0, 2};
    float out[2] = {9, 9};
    CHECK(n60_anc_reseed_weight(weight, reference, path, out) == 1 && out[0] == 1 && out[1] == -1, "reseed");
    const float zero[] = {0, 0};
    CHECK(n60_anc_reseed_weight(weight, reference, zero, out) == 0, "silent path kept");
}

// E21 S15 part 3p (G117 and the part 3l review notes): version 5 additions.
static void testPart3p() {
    // dB ratio with both sides floored, the QuietZoneZones and QuietZoneVirtualDesign readout.
    CHECK(std::fabs(n60_anc_amplitude_ratio_db(0.1, 1, 1e-15) + 20) < 1e-12, "ratio down");
    CHECK(std::fabs(n60_anc_amplitude_ratio_db(2, 0.2, 1e-15) - 20) < 1e-12, "ratio up");
    CHECK(std::fabs(n60_anc_amplitude_ratio_db(0, 1, 1e-15) + 300) < 1e-9, "numerator floored");
    CHECK(std::fabs(n60_anc_amplitude_ratio_db(1, 0, 1e-15) - 300) < 1e-9, "denominator floored");
    CHECK(n60_anc_amplitude_ratio_db(0, 0, 1e-15) == 0, "both floored");
    CHECK(std::isnan(n60_anc_amplitude_ratio_db(NAN, 1, 1e-15)), "NaN propagates");
    // Thresholds passed in: the defaults reproduce n60_anc_bass_mode exactly.
    for (double db = -1; db <= 25; db += 0.25) {
        double a = 0, b = 0;
        const int32_t ma = n60_anc_bass_mode(db, &a);
        const int32_t mb = n60_anc_bass_mode_thresholds(db, N60_ANC_BASS_TIKHONOV_START_DB,
                                                        N60_ANC_BASS_COMMON_START_DB, N60_ANC_BASS_MAX_LAMBDA_SCALE, &b);
        CHECK(ma == mb && a == b, "defaults %g", db);
    }
    double scale = 0;
    CHECK(n60_anc_bass_mode_thresholds(7, 6, 12, 4, &scale) == N60_ANC_BASS_TIKHONOV, "moved edge");
    CHECK(std::fabs(scale - 1.5) < 1e-12, "scale %g", scale);
    CHECK(n60_anc_bass_mode_thresholds(13, 6, 12, 4, &scale) == N60_ANC_BASS_COMMON && scale == 1, "moved common");
    CHECK(n60_anc_bass_mode_thresholds(5, 6, 12, 4, &scale) == N60_ANC_BASS_FREE, "moved free");
    CHECK(n60_anc_bass_mode_thresholds(1, 20, 10, 10, &scale) == N60_ANC_BASS_COMMON, "edges out of order");
    CHECK(n60_anc_bass_mode_thresholds(1, 10, 20, 0.5, &scale) == N60_ANC_BASS_COMMON, "scale under 1");
    CHECK(n60_anc_bass_mode_thresholds(1, NAN, 20, 10, &scale) == N60_ANC_BASS_COMMON, "NaN edge");
    // The path-band grid is the one the analysis walks.
    double centres[N60_ANC_PATH_BAND_CAPACITY + 4];
    const uint32_t n = n60_anc_path_band_centres(centres, N60_ANC_PATH_BAND_CAPACITY + 4);
    CHECK(n == 15 && n60_anc_path_band_centres(nullptr, 0) == 15, "grid count %u", n);
    CHECK(centres[0] == 20 && centres[n - 1] <= 505 && centres[n - 1] > 500, "grid ends");
    for (double rate : kRates) {
        std::vector<float> h(256, 0.0f);
        h[3] = 1;
        n60_anc_path_band bands[N60_ANC_PATH_BAND_CAPACITY];
        const uint32_t m = n60_anc_combined_path_bands(h.data(), 256, rate, bands, N60_ANC_PATH_BAND_CAPACITY);
        CHECK(m == n, "bands %u at %g", m, rate);
        for (uint32_t i = 0; i < m; ++i) CHECK(bands[i].centerHz == centres[i], "centre %u at %g", i, rate);
    }
    // The head weights use at most N60_ANC_HEAD_MAX_NEIGHBOURS points, whatever is asked.
    std::vector<double> positions;
    for (int i = 0; i < 12; ++i) {
        positions.push_back(0.01 * (i + 1));
        positions.push_back(0);
        positions.push_back(0);
    }
    uint32_t indices[N60_ANC_HEAD_MAX_NEIGHBOURS];
    double weights[N60_ANC_HEAD_MAX_NEIGHBOURS];
    const uint32_t used = n60_anc_head_weights(positions.data(), 12, 0, 0, 0, 1, 12, indices, weights);
    CHECK(used == N60_ANC_HEAD_MAX_NEIGHBOURS, "cap %u", used);
    for (uint32_t j = 0; j < used; ++j) CHECK(indices[j] == j, "nearest first %u", j);
    // Probe onset: either scratch allocation failing is reported, never read as a quality verdict or a result.
    uint32_t seed = 99;
    auto next = [&] { seed = seed * 1664525u + 1013904223u; return float(int32_t(seed >> 8) % 2000 - 1000) / 1000.0f; };
    std::vector<float> probe(128), recorded(600);
    for (auto &v : probe) v = 0.5f * next();
    for (auto &v : recorded) v = 0.001f * next();
    for (uint32_t i = 0; i < 128; ++i) recorded[200 + i] += probe[i];
    for (uint32_t nth = 1; nth <= 2; ++nth) {
        n60_anc_probe_result p{-7, -7, -7};
        n60_anc_design_test_fail_alloc(nth);
        CHECK(n60_anc_probe_onset(probe.data(), 128, recorded.data(), 600, 0.8, &p) == N60_ANC_DESIGN_ERR_ALLOC,
              "probe allocation %u", nth);
        CHECK(p.onset == -7 && p.bestScore == -7 && p.snrDB == -7, "no result written on failure %u", nth);
    }
    n60_anc_design_test_fail_alloc(0);
    n60_anc_probe_result ok{};
    CHECK(n60_anc_probe_onset(probe.data(), 128, recorded.data(), 600, 0.8, &ok) == N60_ANC_DESIGN_OK && ok.onset == 200,
          "probe recovers after the hook, onset %d", ok.onset);
}

int main() {
    testScalars();
    testPart3p();
    testEchoSide();
    testResponsesAndResample();
    testLineAndClock();
    testProbeAndLoopback();
    testPathBands();
    testSweepAndRecords();
    testPlantAndStatistics();
    testProtection();
    testTonal();
    if (failures) {
        std::fprintf(stderr, "%d failure(s)\n", failures);
        return 1;
    }
    std::puts("anc shell maths: ok");
    return 0;
}
