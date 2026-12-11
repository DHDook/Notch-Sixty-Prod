// E21 S15 part 2 (G92): the analysis meters (true peak and crest, balance, per-band correlation, third-octave RTA)
// and the view, mix and peak kernels, at the eight standard rates. Mirrors the Swift meter tests the maths moved from.
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <vector>

#include "n60/measure.h"

static int failures = 0;
#define CHECK(cond, ...)                                  \
    do {                                                  \
        if (!(cond)) {                                    \
            std::fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
            std::fprintf(stderr, __VA_ARGS__);            \
            std::fprintf(stderr, "\n");                   \
            ++failures;                                   \
        }                                                 \
    } while (0)

static const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
static const double kPi = 3.14159265358979323846;

static std::vector<float> sine(double f, double a, double rate, double seconds, double phase = 0) {
    std::vector<float> x(static_cast<size_t>(seconds * rate));
    for (size_t i = 0; i < x.size(); ++i) x[i] = static_cast<float>(a * std::sin(2 * kPi * f * double(i) / rate + phase));
    return x;
}

static std::vector<float> noise(size_t n, uint64_t s) {
    std::vector<float> x(n);
    for (auto &v : x) {
        s ^= s << 13; s ^= s >> 7; s ^= s << 17;
        v = static_cast<float>(double(s >> 11) / double(uint64_t(1) << 53) * 2 - 1);
    }
    return x;
}

struct Meter {
    n60_measure_meter *m = nullptr;
    std::vector<double> v;
    Meter(uint32_t kind, double rate) : v(n60_measure_meter_value_count(kind)) {
        CHECK(n60_measure_meter_create(kind, rate, &m) == N60_MEASURE_OK && m != nullptr, "create kind %u", kind);
    }
    ~Meter() { n60_measure_meter_destroy(m); }
    void process(const std::vector<float> &l, const std::vector<float> &r) {
        CHECK(n60_measure_meter_process(m, l.data(), r.data(), l.size()) == N60_MEASURE_OK, "process");
    }
    const std::vector<double> &read() {
        CHECK(n60_measure_meter_read(m, v.data(), uint32_t(v.size())) == N60_MEASURE_OK, "read");
        return v;
    }
};

static bool near(double a, double b, double tol) { return std::isfinite(a) && std::fabs(a - b) <= tol; }

static void testArguments() {
    CHECK(n60_measure_meter_value_count(N60_MEASURE_METER_PEAK_CREST) == 3, "peak/crest count");
    CHECK(n60_measure_meter_value_count(N60_MEASURE_METER_BALANCE) == 1, "balance count");
    CHECK(n60_measure_meter_value_count(N60_MEASURE_METER_BAND_CORRELATION) == 3, "correlation count");
    CHECK(n60_measure_meter_value_count(N60_MEASURE_METER_THIRD_OCTAVE) == N60_MEASURE_THIRD_OCTAVE_BANDS, "rta count");
    CHECK(n60_measure_meter_value_count(99) == 0, "unknown kind");
    n60_measure_meter *m = nullptr;
    CHECK(n60_measure_meter_create(99, 48000, &m) == N60_MEASURE_ERR_ARGUMENT && m == nullptr, "unknown kind create");
    CHECK(n60_measure_meter_create(N60_MEASURE_METER_BALANCE, 0, &m) == N60_MEASURE_ERR_ARGUMENT, "zero rate");
    CHECK(n60_measure_meter_create(N60_MEASURE_METER_BALANCE, NAN, &m) == N60_MEASURE_ERR_ARGUMENT, "NaN rate");
    CHECK(n60_measure_meter_create(N60_MEASURE_METER_BALANCE, 800000, &m) == N60_MEASURE_ERR_ARGUMENT, "rate too high");
    CHECK(n60_measure_meter_create(N60_MEASURE_METER_BALANCE, 48000, nullptr) == N60_MEASURE_ERR_ARGUMENT, "null out");
    CHECK(n60_measure_meter_process(nullptr, nullptr, nullptr, 0) == N60_MEASURE_ERR_ARGUMENT, "null meter");
    Meter peak(N60_MEASURE_METER_PEAK_CREST, 48000);
    double two[2];
    CHECK(n60_measure_meter_read(peak.m, two, 2) == N60_MEASURE_ERR_CAPACITY, "capacity");
    CHECK(n60_measure_meter_process(peak.m, nullptr, nullptr, 4) == N60_MEASURE_ERR_ARGUMENT, "null buffers");
    CHECK(n60_measure_meter_process(peak.m, nullptr, nullptr, 0) == N60_MEASURE_OK, "empty block");
    n60_measure_meter_destroy(nullptr);
    n60_measure_meter_reset(nullptr);
}

static void testPeakCrest() {
    for (double rate : kRates) {
        Meter m(N60_MEASURE_METER_PEAK_CREST, rate);
        const auto &empty = m.read();
        CHECK(std::isnan(empty[0]) && std::isnan(empty[1]) && std::isnan(empty[2]), "no reading at %.0f", rate);
        const auto tone = sine(997, 0.5, rate, 1.0);
        m.process(tone, tone);
        const auto &v = m.read();
        CHECK(near(v[0], -6.02, 0.1), "true peak %.3f at %.0f", v[0], rate);
        CHECK(near(v[1], -6.02, 0.1), "recent true peak %.3f at %.0f", v[1], rate);
        CHECK(near(v[2], 3.01, 0.1), "crest %.3f at %.0f", v[2], rate);

        // Samples at +/-0.707 while the waveform peaks at 0 dBTP (BS.1770-4 Annex 2).
        Meter q(N60_MEASURE_METER_PEAK_CREST, rate);
        const auto quarter = sine(rate / 4, 1, rate, 0.5, kPi / 4);
        q.process(quarter, quarter);
        CHECK(near(q.read()[0], 0, 0.3), "inter-sample peak %.3f at %.0f", q.read()[0], rate);
        n60_measure_meter_reset(q.m);
        CHECK(std::isnan(q.read()[0]), "reset clears the maximum at %.0f", rate);
    }
}

static void testBalance() {
    for (double rate : kRates) {
        Meter m(N60_MEASURE_METER_BALANCE, rate);
        const auto l = sine(1000, 0.5, rate, 0.5), r = sine(1000, 0.25, rate, 0.5);
        m.process(l, r);
        CHECK(std::isnan(m.read()[0]), "no reading before 1 s at %.0f", rate);
        m.process(l, r);
        m.process(l, r);
        CHECK(near(m.read()[0], 6.02, 0.1), "balance %.3f at %.0f", m.read()[0], rate);
    }
    Meter silent(N60_MEASURE_METER_BALANCE, 48000);
    const std::vector<float> zeros(96000, 0.0f);
    silent.process(zeros, zeros);
    CHECK(std::isnan(silent.read()[0]), "silence has no balance");
    Meter oneSided(N60_MEASURE_METER_BALANCE, 48000);
    oneSided.process(sine(1000, 0.5, 48000, 2), zeros);
    CHECK(oneSided.read()[0] == N60_MEASURE_BALANCE_CLAMP_DB, "one side clamps: %.3f", oneSided.read()[0]);
}

static void testCorrelation() {
    for (double rate : kRates) {
        const size_t n = static_cast<size_t>(rate);
        const auto a = noise(n, 0x9E3779B97F4A7C15ull), b = noise(n, 0xD1B54A32D192ED03ull);
        std::vector<float> inv(a);
        for (auto &v : inv) v = -v;
        Meter same(N60_MEASURE_METER_BAND_CORRELATION, rate), opposite(N60_MEASURE_METER_BAND_CORRELATION, rate),
            independent(N60_MEASURE_METER_BAND_CORRELATION, rate);
        same.process(a, a);
        opposite.process(a, inv);
        independent.process(a, b);
        for (int band = 0; band < 3; ++band) {
            CHECK(near(same.read()[band], 1, 0.001), "in phase band %d at %.0f", band, rate);
            CHECK(near(opposite.read()[band], -1, 0.001), "inverted band %d at %.0f", band, rate);
            CHECK(near(independent.read()[band], 0, 0.35), "independent band %d at %.0f", band, rate);
        }
        // 100 Hz in phase and 5 kHz inverted: the low band reads +1, the high band -1.
        const auto low = sine(100, 0.3, rate, 1), high = sine(5000, 0.3, rate, 1);
        std::vector<float> l(low.size()), r(low.size());
        for (size_t i = 0; i < low.size(); ++i) { l[i] = low[i] + high[i]; r[i] = low[i] - high[i]; }
        Meter split(N60_MEASURE_METER_BAND_CORRELATION, rate);
        split.process(l, r);
        CHECK(near(split.read()[0], 1, 0.05), "low band %.3f at %.0f", split.read()[0], rate);
        CHECK(near(split.read()[2], -1, 0.05), "high band %.3f at %.0f", split.read()[2], rate);
    }
}

static void testThirdOctave() {
    CHECK(std::fabs(n60_measure_third_octave_centre(17) - 1000) < 1e-9, "1 kHz centre");
    CHECK(std::fabs(n60_measure_third_octave_centre(0) / 20 - 1) < 0.03, "20 Hz centre");
    CHECK(std::fabs(n60_measure_third_octave_centre(30) / 20000 - 1) < 0.03, "20 kHz centre");
    for (double rate : kRates) {
        const uint32_t d = n60_measure_third_octave_decimation(rate);
        CHECK(rate / d <= 50000 && rate / d > 25000, "decimation %u at %.0f", d, rate);
        const uint32_t h = n60_measure_third_octave_high_size(rate);
        CHECK(h >= rate / 50 && (h & (h - 1)) == 0, "high size %u at %.0f", h, rate);
        const double seconds = double(N60_MEASURE_THIRD_OCTAVE_LOW_SIZE) * d / rate + 0.1;
        Meter m(N60_MEASURE_METER_THIRD_OCTAVE, rate);
        m.process(sine(1000, 0.5, rate, 0.1), sine(1000, 0.5, rate, 0.1));
        CHECK(std::isnan(m.read()[0]), "no reading until both windows fill at %.0f", rate);
        // Every band whose upper edge is below Nyquist reads a centre tone at its level and rejects it three bands up.
        for (uint32_t band = 0; band < N60_MEASURE_THIRD_OCTAVE_BANDS; ++band) {
            const double f = n60_measure_third_octave_centre(band);
            if (f * std::pow(10, 0.05) >= rate / 2) continue;
            n60_measure_meter_reset(m.m);
            const auto tone = sine(f, 0.5, rate, seconds);
            m.process(tone, tone);
            const auto &v = m.read();
            CHECK(near(v[band], -6.02, 0.2), "band %u (%.1f Hz) reads %.3f at %.0f", band, f, v[band], rate);
            if (band + 3 < N60_MEASURE_THIRD_OCTAVE_BANDS)
                CHECK(v[band + 3] < v[band] - 25, "selectivity band %u at %.0f", band, rate);
        }
        n60_measure_meter_reset(m.m);
        CHECK(std::isnan(m.read()[0]), "reset empties the windows at %.0f", rate);
    }
}

static void testKernels() {
    const float l[] = {0.2f, 0.6f, -0.4f}, r[] = {0.4f, 0.2f, 0.4f};
    float ol[3], orr[3];
    CHECK(n60_measure_stereo_view(N60_MEASURE_VIEW_MID, l, r, 3, ol, orr) == N60_MEASURE_OK, "mid");
    CHECK(std::fabs(ol[0] - 0.3f) < 1e-7f && std::fabs(ol[1] - 0.4f) < 1e-7f && ol[2] == 0 && orr[1] == ol[1], "mid values");
    n60_measure_stereo_view(N60_MEASURE_VIEW_SIDE, l, r, 3, ol, orr);
    CHECK(std::fabs(ol[0] + 0.1f) < 1e-7f && std::fabs(ol[2] + 0.4f) < 1e-7f && orr[0] == ol[0], "side values");
    n60_measure_stereo_view(N60_MEASURE_VIEW_LEFT, l, r, 3, ol, orr);
    CHECK(ol[1] == 0.6f && orr[1] == 0.6f, "left");
    n60_measure_stereo_view(N60_MEASURE_VIEW_RIGHT, l, r, 3, ol, orr);
    CHECK(ol[0] == 0.4f && orr[0] == 0.4f, "right");
    n60_measure_stereo_view(N60_MEASURE_VIEW_STEREO, l, r, 3, ol, orr);
    CHECK(ol[1] == 0.6f && orr[1] == 0.2f, "stereo");
    float il[] = {0.2f, 0.6f}, ir[] = {0.4f, 0.2f};
    n60_measure_stereo_view(N60_MEASURE_VIEW_MID, il, ir, 2, il, ir);
    CHECK(std::fabs(il[0] - 0.3f) < 1e-7f && ir[1] == il[1], "in place");
    CHECK(n60_measure_stereo_view(9, l, r, 3, ol, orr) == N60_MEASURE_ERR_ARGUMENT, "unknown view");

    const float inter[] = {1, 3, 5, 2, 2, 5, 3, 1, 5};
    const uint32_t chans[] = {0, 1, 7};
    float out[3] = {-1, -1, -1};
    n60_measure_mix_channels(inter, 3, chans, 3, 3, out);
    const float s = 1.0f / std::sqrt(2.0f);
    CHECK(out[0] == 4 * s && out[1] == 4 * s && out[2] == 4 * s, "mix skips index 7 and scales 1/sqrt(2)");
    const uint32_t one[] = {2};
    n60_measure_mix_channels(inter, 3, one, 1, 3, out);
    CHECK(out[0] == 5 && out[2] == 5, "one channel unchanged");
    n60_measure_mix_channels(inter, 3, chans, 0, 3, out);
    CHECK(out[0] == 0 && out[2] == 0, "no channel gives zeros");

    const float p[] = {0.1f, -0.8f, 0.5f};
    CHECK(n60_measure_peak_abs(p, 3) == 0.8f, "peak abs");
    CHECK(n60_measure_peak_abs(p, 0) == 0 && n60_measure_peak_abs(nullptr, 3) == 0, "empty peak");
}

// The same signal in one block and in uneven chunks reads bit-identically, and twice gives the same readings.
static void testDeterministicAcrossChunks() {
    const double rate = 96000;
    const auto a = noise(size_t(rate * 1.2), 0x1234567ull), b = noise(size_t(rate * 1.2), 0x7654321ull);
    const uint32_t kinds[] = {N60_MEASURE_METER_PEAK_CREST, N60_MEASURE_METER_BALANCE, N60_MEASURE_METER_BAND_CORRELATION,
                              N60_MEASURE_METER_THIRD_OCTAVE};
    for (uint32_t kind : kinds) {
        Meter whole(kind, rate), chunked(kind, rate);
        whole.process(a, b);
        const size_t sizes[] = {1, 7, 480, 4096, 333};
        size_t at = 0, i = 0;
        while (at < a.size()) {
            const size_t n = std::min(sizes[i++ % 5], a.size() - at);
            CHECK(n60_measure_meter_process(chunked.m, a.data() + at, b.data() + at, n) == N60_MEASURE_OK, "chunk");
            at += n;
        }
        const auto w = whole.read();
        const auto c = chunked.read();
        for (size_t k = 0; k < w.size(); ++k)
            CHECK((std::isnan(w[k]) && std::isnan(c[k])) || w[k] == c[k], "kind %u value %zu differs across chunks", kind, k);
        const auto again = whole.read();
        for (size_t k = 0; k < w.size(); ++k)
            CHECK((std::isnan(w[k]) && std::isnan(again[k])) || w[k] == again[k], "kind %u read %zu not repeatable", kind, k);
    }
}

static void testMixEdges() {
    const float inter[] = {1, 2, 3, 4};
    const uint32_t chans[] = {0};
    float out[2] = {-1, -1};
    n60_measure_mix_channels(inter, 0, chans, 1, 2, out);
    CHECK(out[0] == 0 && out[1] == 0, "stride 0 gives zeros");
    n60_measure_mix_channels(nullptr, 2, chans, 1, 2, out);
    CHECK(out[0] == 0, "null input gives zeros");
    n60_measure_mix_channels(inter, 2, chans, 1, 0, nullptr);
}

// G100: the documented NaN contract. A NaN sample leaves the true peak alone, poisons the balance (K-weighted filter
// state) until reset, and a reset with clean input reads again.
static void testNaNInput() {
    for (double rate : kRates) {
        auto l = sine(1000, 0.5, rate, 4);
        auto r = sine(1000, 0.5, rate, 4);
        l[l.size() / 2] = NAN;
        Meter peak(N60_MEASURE_METER_PEAK_CREST, rate);
        peak.process(l, r);
        const double tp = peak.read()[0];
        CHECK(near(tp, 20 * std::log10(0.5), 0.1), "%g: true peak ignores NaN (%g)", rate, tp);
        Meter balance(N60_MEASURE_METER_BALANCE, rate);
        balance.process(l, r);
        CHECK(std::isnan(balance.read()[0]), "%g: balance poisoned", rate);
        n60_measure_meter_reset(balance.m);
        const auto clean = sine(1000, 0.5, rate, 4);
        balance.process(clean, clean);
        CHECK(near(balance.read()[0], 0, 0.01), "%g: balance reads after reset", rate);
    }
}

int main() {
    testNaNInput();
    testArguments();
    testDeterministicAcrossChunks();
    testMixEdges();
    testPeakCrest();
    testBalance();
    testCorrelation();
    testThirdOctave();
    testKernels();
    if (failures) {
        std::fprintf(stderr, "%d failure(s)\n", failures);
        return 1;
    }
    std::printf("measure meters: ok\n");
    return 0;
}
