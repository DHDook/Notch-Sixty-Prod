// E21 S15 part 3n (G119): the output headroom model's two-band equivalent FIR and deviation biquad (headroom v5), the
// filter-file section Qs and scaled-copy test (export v3) and the master volume taper (measure v23). Hand-worked
// values, structural properties and refusals; the Swift parity tests (ShellMathsCoreParityTests) compare with the old
// Swift at the eight standard rates.
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <vector>

#include "n60/export.h"
#include "n60/graph.h"
#include "n60/headroom.h"
#include "n60/measure.h"

static int failures = 0;
#define CHECK(cond, ...) do { if (!(cond)) { std::fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
    std::fprintf(stderr, __VA_ARGS__); std::fputc('\n', stderr); failures++; } } while (0)

static const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};

static std::vector<float> twoBand(int d, int n, int m, int e) {
    std::vector<float> p = {static_cast<float>(d), static_cast<float>(n), static_cast<float>(m), static_cast<float>(e)};
    for (int i = 0; i < n; ++i) p.push_back(static_cast<float>(0.9 * std::pow(0.6, i) * (i % 2 == 0 ? 1 : -0.5)));
    for (int j = 0; j < m; ++j) p.push_back(static_cast<float>(0.5 * std::pow(0.7, j)));
    return p;
}

static void testTwoBand() {
    CHECK(n60_headroom_abi_version() == N60_HEADROOM_ABI_VERSION, "headroom version");
    std::vector<float> out(N60_HEADROOM_MAX_FIR_TAPS);
    uint32_t count = 0;
    // D = 1: no kernel; the full-rate taps after E plus the low taps from 0.
    auto p1 = twoBand(1, 3, 2, 2);
    CHECK(n60_headroom_two_band_taps(p1.data(), static_cast<uint32_t>(p1.size()), out.data(),
                                     static_cast<uint32_t>(out.size()), &count) == N60_HEADROOM_OK, "D 1");
    CHECK(count == 5, "D 1 length %u", count);
    CHECK(out[0] == p1[7] && out[1] == p1[8] && out[2] == p1[4], "D 1 taps");
    // Every legal D: unity DC gain of the kernel, so the sum of the equivalent is the sum of both tap sets. The design is
    // the same at every rate (it is in samples, with no rate input), so one pass covers all eight standard rates.
    for (int d : {2, 4, 8, 16, 32}) {
        auto p = twoBand(d, 48, 24, 5);
        CHECK(n60_headroom_two_band_taps(p.data(), static_cast<uint32_t>(p.size()), out.data(),
                                         static_cast<uint32_t>(out.size()), &count) == N60_HEADROOM_OK, "D %d", d);
        const uint32_t h = 32u * static_cast<uint32_t>(d);
        const uint32_t expected = std::max<uint32_t>(h + 5 + 48, static_cast<uint32_t>(d) * 23 + 2 * h + 1);
        CHECK(count == expected, "D %d length %u vs %u", d, count, expected);
        double sum = 0, want = 0;
        for (uint32_t i = 0; i < count; ++i) sum += out[i];
        for (size_t i = 4; i < p.size(); ++i) want += p[i];
        CHECK(std::fabs(sum - want) < 1e-5, "D %d DC %g vs %g", d, sum, want);
    }
    // Header of three (no E) is accepted.
    std::vector<float> p3 = {4, 2, 2, 1, 0.5f, 0.25f, 0.125f};
    CHECK(n60_headroom_two_band_taps(p3.data(), 7, out.data(), static_cast<uint32_t>(out.size()), &count) == N60_HEADROOM_OK
              && count == 2 * 128 + 4 + 1, "three-word header");
    // Refusals.
    auto bad = twoBand(3, 4, 4, 0);
    CHECK(n60_headroom_two_band_taps(bad.data(), static_cast<uint32_t>(bad.size()), out.data(), 1u << 18, &count)
              == N60_HEADROOM_ERR_STAGE, "D 3 refused");
    auto shortP = twoBand(2, 4, 4, 0);
    CHECK(n60_headroom_two_band_taps(shortP.data(), static_cast<uint32_t>(shortP.size()) - 2, out.data(), 1u << 18, &count)
              == N60_HEADROOM_ERR_STAGE, "count mismatch refused");
    std::vector<float> nanP = {NAN, 1, 1, 0, 1};
    CHECK(n60_headroom_two_band_taps(nanP.data(), 5, out.data(), 1u << 18, &count) == N60_HEADROOM_ERR_STAGE, "NaN refused");
    std::vector<float> longE = {2, 1, 1, static_cast<float>(N60_HEADROOM_MAX_FIR_TAPS), 1, 1};
    CHECK(n60_headroom_two_band_taps(longE.data(), 6, out.data(), 1u << 18, &count) == N60_HEADROOM_ERR_STAGE, "too long");
    auto p = twoBand(2, 4, 4, 0);
    count = 0;
    CHECK(n60_headroom_two_band_taps(p.data(), static_cast<uint32_t>(p.size()), out.data(), 3, &count)
              == N60_HEADROOM_ERR_ARGUMENT && count == 2 * 64 + 3 * 2 + 1, "small capacity reports the length");
    CHECK(n60_headroom_two_band_taps(nullptr, 4, out.data(), 3, &count) == N60_HEADROOM_ERR_ARGUMENT, "null params");
}

static void testDeviation() {
    const float dev[5] = {0.5f, 0.25f, 0.125f, 0.0625f, 0.03125f};
    float d[5];
    CHECK(n60_headroom_deviation_biquad(dev, d) == N60_HEADROOM_OK, "deviation");
    CHECK(d[0] == 0.875f && d[1] == -0.5f && d[2] == 0.125f && d[3] == 0.03125f + 0.125f - 2.0f && d[4] == 1.0f - 0.09375f,
          "deviation values");
    CHECK(n60_headroom_deviation_biquad(nullptr, d) == N60_HEADROOM_ERR_ARGUMENT, "null");
}

static void testSections() {
    CHECK(n60_export_abi_version() == N60_EXPORT_ABI_VERSION, "export version");
    double q[N60_EXPORT_MAX_SECTIONS];
    CHECK(n60_export_section_qs(N60_GRAPH_FILTER_BUTTERWORTH, 2, q, 8) == 1 && std::fabs(q[0] - std::sqrt(0.5)) < 1e-15, "BW2");
    CHECK(n60_export_section_qs(N60_GRAPH_FILTER_BUTTERWORTH, 4, q, 8) == 2 && std::fabs(q[0] - 0.5411961001461970) < 1e-13
              && std::fabs(q[1] - 1.3065629648763766) < 1e-13, "BW4 %g %g", q[0], q[1]);
    CHECK(n60_export_section_qs(N60_GRAPH_FILTER_LINKWITZ_RILEY, 4, q, 8) == 2 && q[0] == q[1]
              && std::fabs(q[0] - std::sqrt(0.5)) < 1e-15, "LR4");
    CHECK(n60_export_section_qs(N60_GRAPH_FILTER_LINKWITZ_RILEY, 16, q, 8) == 8, "LR16");
    // Products of the Butterworth-n Qs: prod 2 cos(...) of the pole angles; for n = 8 each Q is above 0.5.
    CHECK(n60_export_section_qs(N60_GRAPH_FILTER_BUTTERWORTH, 8, q, 8) == 4 && q[0] > 0.5 && q[3] > q[2], "BW8");
    CHECK(n60_export_section_qs(N60_GRAPH_FILTER_BUTTERWORTH, 3, q, 8) == 0, "odd order refused");
    CHECK(n60_export_section_qs(N60_GRAPH_FILTER_BUTTERWORTH, 10, q, 8) == 0, "order 10 refused");
    CHECK(n60_export_section_qs(N60_GRAPH_FILTER_LINKWITZ_RILEY, 2, q, 8) == 0, "LR2 refused (first-order halves)");
    CHECK(n60_export_section_qs(N60_GRAPH_FILTER_LINKWITZ_RILEY, 6, q, 8) == 0, "LR6 refused");
    CHECK(n60_export_section_qs(N60_GRAPH_FILTER_OFF, 4, q, 8) == 0, "other family refused");
    CHECK(n60_export_section_qs(N60_GRAPH_FILTER_BUTTERWORTH, 8, q, 3) == 0, "small capacity");
    CHECK(n60_export_section_qs(N60_GRAPH_FILTER_BUTTERWORTH, 4, nullptr, 8) == 0, "null");
}

static void testScaledCopy() {
    for (double rate : kRates) {
        const int n = static_cast<int>(rate / 100);
        std::vector<float> ref(n), copy(n), other(n), silent(n, 0.0f);
        for (int i = 0; i < n; ++i) {
            const double t = i / rate;
            ref[i] = static_cast<float>(std::exp(-t * 300) * std::sin(2 * M_PI * 1000 * t));
            copy[i] = -0.5f * ref[i];
            other[i] = static_cast<float>(std::exp(-t * 300) * std::cos(2 * M_PI * 700 * t));
        }
        double k = 0;
        CHECK(n60_export_scaled_copy(ref.data(), copy.data(), n, &k) == 1 && std::fabs(k + 0.5) < 1e-12, "copy %g: %g", rate, k);
        CHECK(n60_export_scaled_copy(ref.data(), other.data(), n, &k) == 0, "other %g", rate);
        CHECK(n60_export_scaled_copy(ref.data(), silent.data(), n, &k) == 1 && k == 0, "silent path matches at weight 0");
        CHECK(n60_export_scaled_copy(silent.data(), ref.data(), n, &k) == 0 && k == 0, "silent reference");
    }
    CHECK(n60_export_scaled_copy(nullptr, nullptr, 4, nullptr) == 0, "null");
}

static void testTaper() {
    CHECK(n60_measure_abi_version() == N60_MEASURE_ABI_VERSION, "measure version");
    const double e = n60_measure_volume_taper_exponent();
    CHECK(std::fabs(e - 1.6609640474436813) < 1e-15, "exponent %.17g", e);
    CHECK(n60_measure_volume_taper_gain(1.0) == 1.0 && n60_measure_volume_taper_gain(2.0) == 1.0, "full scale");
    CHECK(n60_measure_volume_taper_gain(0.0) == 0.0 && n60_measure_volume_taper_gain(NAN) == 0.0
              && n60_measure_volume_taper_gain(-1.0) == 0.0 && n60_measure_volume_taper_gain(INFINITY) == 0.0, "silence");
    CHECK(std::fabs(20 * std::log10(n60_measure_volume_taper_gain(0.5)) + 10.0) < 1e-12, "half level is -10 dB");
    CHECK(std::fabs(n60_measure_volume_taper_level(-10.0) - 0.5) < 1e-12, "inverse");
    CHECK(n60_measure_volume_taper_level(6.0) == 1.0 && n60_measure_volume_taper_level(INFINITY) == 1.0
              && n60_measure_volume_taper_level(-INFINITY) == 0.0 && n60_measure_volume_taper_level(NAN) == 0.0, "ends");
    for (double level = 0.01; level <= 1.0; level += 0.0137) {
        const double db = 20 * std::log10(n60_measure_volume_taper_gain(level));
        CHECK(std::fabs(n60_measure_volume_taper_level(db) - level) < 1e-12, "round trip %g", level);
    }
    CHECK(std::fabs(n60_measure_power_law_db(0.5, 3.0) - 60 * std::log10(0.5)) < 1e-12, "cubic");
    CHECK(std::isinf(n60_measure_power_law_db(0.0, 3.0)), "-inf at 0");
    CHECK(n60_measure_power_law_db(2.0, 3.0) == 0.0, "clamped above 1");
}

int main() {
    testTwoBand();
    testDeviation();
    testSections();
    testScaledCopy();
    testTaper();
    if (failures == 0) std::printf("n60core_shell_maths_3n: ok\n");
    return failures == 0 ? 0 : 1;
}
