// E38 I15 S34: behavioural harness for two-tone IMD and DFD (n60/measure.h v29) at the eight standard rates.
//
// References written here, not taken from the code under test. For a memoryless speaker y = x + a2 x^2 + a3 x^3 and
// x = A1 sin(w1 t) + A2 sin(w2 t) (trigonometric expansion):
//   - second order: 2 a2 A1 A2 sin sin = a2 A1 A2 [cos(w2 - w1) - cos(w2 + w1)], so each of f2 - f1 and f2 + f1 has
//     amplitude a2 A1 A2;
//   - third order: x^3 gives 3 A1^2 A2 sin^2(w1) sin(w2) = -(3/4) A1^2 A2 [sin(w2 + 2 w1) + sin(w2 - 2 w1)] + ..., so
//     each of f2 +- 2 f1 has amplitude (3/4) a3 A1^2 A2; the CCIF products 2 f1 - f2 and 2 f2 - f1 have (3/4) a3 A1^2 A2
//     and (3/4) a3 A1 A2^2 (A1 = A2: (3/4) a3 A^3 each);
//   - the tone itself grows to A2 + a3 (3/4 A2^3 + 3/2 A2 A1^2) (and symmetrically for A1), which is the reference.
// SMPTE d1 = (sum of the two f2 +- f1 amplitudes) / ref(f2); DFD d2 = a2 A1 A2 / (ref1 + ref2).
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <vector>

#include "n60/measure.h"

static int failures = 0;
#define CHECK(cond, ...) do { if (!(cond)) { std::fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
    std::fprintf(stderr, __VA_ARGS__); std::fputc('\n', stderr); failures++; } } while (0)

static const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
static const double kPi = 3.14159265358979323846;

static double db(double ratio) { return 20.0 * std::log10(ratio); }

struct Poly {
    double a2, a3;
    double operator()(double x) const { return x + a2 * x * x + a3 * x * x * x; }
};

// Tone amplitudes of the generated period, by correlation with the exact bin sines (test-side reference).
static void toneAmplitudes(const n60_measure_twotone_plan &t, const std::vector<float> &x, double &A1, double &A2) {
    const uint32_t n = t.period_frames;
    double s1 = 0.0, s2 = 0.0;
    for (uint32_t i = 0; i < n; ++i) {
        s1 += x[i] * std::sin(2.0 * kPi * static_cast<double>((static_cast<uint64_t>(t.f1_bin) * i) % n) / n);
        s2 += x[i] * std::sin(2.0 * kPi * static_cast<double>((static_cast<uint64_t>(t.f2_bin) * i) % n) / n);
    }
    A1 = 2.0 * s1 / n;
    A2 = 2.0 * s2 / n;
}

// `periods` periods of the stimulus through y = poly(x), clock error `ppm` (the microphone's own clock), noise rms.
static std::vector<float> capture(const n60_measure_twotone_params &p, const n60_measure_twotone_plan &t, double A1,
                                  double A2, const Poly &poly, uint32_t periods, double ppm, double noiseRms) {
    const uint32_t n = p.period_frames;
    std::vector<float> y(static_cast<size_t>(n) * periods);
    const double df = p.sample_rate / n;
    const double w1 = 2.0 * kPi * t.f1_bin * df, w2 = 2.0 * kPi * t.f2_bin * df;
    uint64_t lcg = 12345;
    for (size_t i = 0; i < y.size(); ++i) {
        const double time = static_cast<double>(i) / p.sample_rate * (1.0 + ppm * 1e-6);
        double v = poly(A1 * std::sin(w1 * time) + A2 * std::sin(w2 * time));
        if (noiseRms > 0.0) {
            double u = 0.0;  // sum of 12 uniforms: approximately Gaussian, deterministic
            for (int k = 0; k < 12; ++k) {
                lcg = lcg * 6364136223846793005ULL + 1442695040888963407ULL;
                u += static_cast<double>(lcg >> 11) / 9007199254740992.0;
            }
            v += noiseRms * (u - 6.0);
        }
        y[i] = static_cast<float>(v);
    }
    return y;
}

static void testGenerate() {
    for (uint32_t kind : {N60_MEASURE_TWOTONE_SMPTE, N60_MEASURE_TWOTONE_DFD}) {
        for (double fs : kRates) {
            n60_measure_twotone_params p;
            n60_measure_twotone_defaults(kind, fs, -12.0, &p);
            n60_measure_twotone_plan t;
            CHECK(n60_measure_twotone_tones(&p, &t) == N60_MEASURE_OK, "tones %u %g", kind, fs);
            const double df = fs / p.period_frames;
            CHECK(p.period_frames == n60_measure_multitone_period(fs) && p.period_frames >= fs, "period %g", fs);
            if (kind == N60_MEASURE_TWOTONE_SMPTE) {
                CHECK(std::fabs(t.f1_hz - 60.0) <= df && std::fabs(t.f2_hz - 7000.0) <= df, "smpte tones %g: %g %g", fs, t.f1_hz, t.f2_hz);
                CHECK(t.f1_amplitude == 4.0 && t.f2_amplitude == 1.0 && t.product_count == 8u, "smpte layout");
            } else {
                const double top = std::min(20000.0, 0.45 * fs);
                CHECK(std::fabs(t.f2_hz - top) <= df, "dfd f2 %g: %g", fs, t.f2_hz);
                CHECK(std::fabs((t.f2_hz - t.f1_hz) - std::max(80.0, top / 20.0)) <= 2.0 * df, "dfd spacing %g", fs);
                if (fs >= 48000) CHECK(std::fabs(t.f2_hz - 20000.0) <= df && std::fabs(t.f1_hz - 19000.0) <= df, "19 + 20 kHz at %g", fs);
                CHECK(t.product_count == 3u, "dfd products");
            }
            // Products on exact bins: integer combinations of the two tone bins.
            for (uint32_t i = 0; i < t.product_count; ++i) {
                const auto &pr = t.products[i];
                const int64_t b = static_cast<int64_t>(pr.bin);
                bool ok = false;
                if (kind == N60_MEASURE_TWOTONE_SMPTE)
                    ok = b == static_cast<int64_t>(t.f2_bin) + pr.side * pr.order_index * static_cast<int64_t>(t.f1_bin);
                else if (pr.order_index == 2)
                    ok = b == static_cast<int64_t>(t.f2_bin) - static_cast<int64_t>(t.f1_bin);
                else if (pr.side < 0)
                    ok = b == 2 * static_cast<int64_t>(t.f1_bin) - static_cast<int64_t>(t.f2_bin);
                else
                    ok = b == 2 * static_cast<int64_t>(t.f2_bin) - static_cast<int64_t>(t.f1_bin);
                CHECK(ok, "product bin %g kind %u idx %u", fs, kind, i);
            }
            std::vector<float> x(p.period_frames);
            CHECK(n60_measure_twotone_generate(&p, x.data(), x.size()) == N60_MEASURE_OK, "generate");
            float peak = 0.f;
            for (float v : x) peak = std::max(peak, std::fabs(v));
            CHECK(std::fabs(db(peak) - (-12.0)) < 0.001, "peak %g dB at %g", db(peak), fs);
            double A1, A2;
            toneAmplitudes(t, x, A1, A2);
            CHECK(std::fabs(A1 / A2 - t.f1_amplitude / t.f2_amplitude) < 1e-4, "amplitude ratio %g", A1 / A2);
            std::vector<float> x2(p.period_frames);
            n60_measure_twotone_generate(&p, x2.data(), x2.size());
            CHECK(x == x2, "generate deterministic");
            CHECK(n60_measure_twotone_generate(&p, x.data(), 10) == N60_MEASURE_ERR_CAPACITY, "capacity");
        }
    }
}

static void testPolynomial() {
    const Poly poly{0.2, 0.8};
    for (uint32_t kind : {N60_MEASURE_TWOTONE_SMPTE, N60_MEASURE_TWOTONE_DFD}) {
        for (double fs : kRates) {
            n60_measure_twotone_params p;
            n60_measure_twotone_defaults(kind, fs, -12.0, &p);
            n60_measure_twotone_plan t;
            n60_measure_twotone_tones(&p, &t);
            std::vector<float> x(p.period_frames);
            n60_measure_twotone_generate(&p, x.data(), x.size());
            double A1, A2;
            toneAmplitudes(t, x, A1, A2);
            const auto y = capture(p, t, A1, A2, poly, 3, 0.0, 0.0);
            n60_measure_twotone_result r;
            CHECK(n60_measure_twotone_analyze(&p, y.data(), y.size(), p.period_frames, 2, &r) == N60_MEASURE_OK, "analyse");
            const double r1 = A1 + poly.a3 * (0.75 * A1 * A1 * A1 + 1.5 * A1 * A2 * A2);
            const double r2 = A2 + poly.a3 * (0.75 * A2 * A2 * A2 + 1.5 * A2 * A1 * A1);
            double d2, d3;
            if (kind == N60_MEASURE_TWOTONE_SMPTE) {
                d2 = 2.0 * poly.a2 * A1 * A2 / r2;
                d3 = 2.0 * 0.75 * poly.a3 * A1 * A1 * A2 / r2;
            } else {
                d2 = poly.a2 * A1 * A2 / (r1 + r2);
                d3 = 0.75 * poly.a3 * A1 * A2 * (A1 + A2) / (r1 + r2);
                // At 44.1 kHz the upper product (2 f2 - f1, above 0.45 fs) is left out of d3.
                if (fs == 44100) d3 = 0.75 * poly.a3 * A1 * A1 * A2 / (r1 + r2);
            }
            CHECK(std::fabs(db(r.d2_percent / 100.0) - db(d2)) < 0.2, "kind %u fs %g d2 %g%% want %g%%", kind, fs, r.d2_percent, 100 * d2);
            CHECK(std::fabs(db(r.d3_percent / 100.0) - db(d3)) < 0.2, "kind %u fs %g d3 %g%% want %g%%", kind, fs, r.d3_percent, 100 * d3);
            CHECK(r.d2_upper_bound == 0u && r.d3_upper_bound == 0u, "no upper bound for a clear signal");
            if (kind == N60_MEASURE_TWOTONE_SMPTE) {
                // d4 and d5 sidebands are zero for a cubic: total is d2 and d3 only.
                const double want = std::sqrt(d2 * d2 + d3 * d3);
                CHECK(std::fabs(db(r.total_percent / 100.0) - db(want)) < 0.2, "smpte total %g want %g", r.total_percent, 100 * want);
            } else {
                CHECK(r.upper_unmeasured == (fs == 44100 ? 1u : 0u), "upper product flag at %g: %u", fs, r.upper_unmeasured);
            }
        }
    }
}

static void testLinear() {
    for (uint32_t kind : {N60_MEASURE_TWOTONE_SMPTE, N60_MEASURE_TWOTONE_DFD}) {
        for (double fs : kRates) {
            n60_measure_twotone_params p;
            n60_measure_twotone_defaults(kind, fs, -6.0, &p);
            std::vector<float> x(p.period_frames * 3u);
            n60_measure_twotone_generate(&p, x.data(), p.period_frames);
            for (uint32_t i = p.period_frames; i < x.size(); ++i) x[i] = x[i - p.period_frames];
            n60_measure_twotone_result r;
            CHECK(n60_measure_twotone_analyze(&p, x.data(), x.size(), p.period_frames, 2, &r) == N60_MEASURE_OK, "analyse");
            CHECK(r.total_db < -100.0, "linear total %g dB kind %u fs %g", r.total_db, kind, fs);
        }
    }
}

static void testDrift() {
    const Poly poly{0.2, 0.8};
    for (double ppm : {100.0, -100.0}) {
        for (uint32_t kind : {N60_MEASURE_TWOTONE_SMPTE, N60_MEASURE_TWOTONE_DFD}) {
            for (double fs : {48000.0, 384000.0}) {
                n60_measure_twotone_params p;
                n60_measure_twotone_defaults(kind, fs, -12.0, &p);
                n60_measure_twotone_plan t;
                n60_measure_twotone_tones(&p, &t);
                std::vector<float> x(p.period_frames);
                n60_measure_twotone_generate(&p, x.data(), x.size());
                double A1, A2;
                toneAmplitudes(t, x, A1, A2);
                const auto ref = capture(p, t, A1, A2, poly, 3, 0.0, 0.0);
                const auto drifted = capture(p, t, A1, A2, poly, 3, ppm, 0.0);
                n60_measure_twotone_result a, b;
                n60_measure_twotone_analyze(&p, ref.data(), ref.size(), p.period_frames, 2, &a);
                n60_measure_twotone_analyze(&p, drifted.data(), drifted.size(), p.period_frames, 2, &b);
                CHECK(std::fabs(db(b.d2_percent) - db(a.d2_percent)) <= 0.5, "drift %g d2 %g vs %g", ppm, b.d2_percent, a.d2_percent);
                CHECK(std::fabs(db(b.d3_percent) - db(a.d3_percent)) <= 0.5, "drift %g d3 %g vs %g", ppm, b.d3_percent, a.d3_percent);
            }
        }
    }
}

static void testNoise() {
    for (uint32_t kind : {N60_MEASURE_TWOTONE_SMPTE, N60_MEASURE_TWOTONE_DFD}) {
        for (double fs : kRates) {
            n60_measure_twotone_params p;
            n60_measure_twotone_defaults(kind, fs, -12.0, &p);
            n60_measure_twotone_plan t;
            n60_measure_twotone_tones(&p, &t);
            std::vector<float> x(p.period_frames);
            n60_measure_twotone_generate(&p, x.data(), x.size());
            double A1, A2;
            toneAmplitudes(t, x, A1, A2);
            // Linear speaker plus noise at -60 dBFS rms: every product is the noise and none is a value.
            auto y = capture(p, t, A1, A2, Poly{0.0, 0.0}, 3, 0.0, 0.001);
            n60_measure_twotone_result r;
            CHECK(n60_measure_twotone_analyze(&p, y.data(), y.size(), p.period_frames, 2, &r) == N60_MEASURE_OK, "analyse");
            // The products are pure noise, so each sits within a few dB of its floor (chi-square scatter of a nine-bin sum
            // of two periods); the 3 dB rule flags most, and any it misses lie under 6 dB above the floor.
            uint32_t flagged = 0, measured = 0;
            for (uint32_t i = 0; i < r.product_count; ++i) {
                if (r.products[i].measured == 0u) continue;
                ++measured;
                flagged += r.products[i].below_noise;
                CHECK(std::fabs(r.products[i].level_db - r.products[i].noise_db) < 6.0, "product %g vs floor %g (kind %u fs %g)", r.products[i].level_db, r.products[i].noise_db, kind, fs);
            }
            CHECK(measured > 0u && 4u * flagged >= 3u * measured, "noise flags %u of %u kind %u fs %g", flagged, measured, kind, fs);
            CHECK(r.d2_upper_bound == 1u || r.d3_upper_bound == 1u, "upper bound set");
            // A real distortion product well above that noise is not flagged and has a floor below it.
            auto z = capture(p, t, A1, A2, Poly{0.2, 0.8}, 3, 0.0, 0.0001);
            n60_measure_twotone_analyze(&p, z.data(), z.size(), p.period_frames, 2, &r);
            for (uint32_t i = 0; i < r.product_count; ++i) {
                const auto &pr = r.products[i];
                if (pr.measured == 0u || pr.level_db < -60.0) continue;
                CHECK(pr.below_noise == 0u && pr.noise_db < pr.level_db - 10.0, "strong product flagged %g dB floor %g (kind %u fs %g)", pr.level_db, pr.noise_db, kind, fs);
            }
        }
    }
}

static void testBand() {
    for (double fs : kRates) {
        n60_measure_twotone_params p;
        n60_measure_twotone_plan t;
        // Too narrow for SMPTE: f2 = fH / 2 = 100 Hz is not above 4 f1 = 240 Hz.
        n60_measure_twotone_defaults(N60_MEASURE_TWOTONE_SMPTE, fs, -12.0, &p);
        p.band_low_hz = 20.0;
        p.band_high_hz = 200.0;
        CHECK(n60_measure_twotone_tones(&p, &t) == N60_MEASURE_ERR_BAND_TOO_NARROW, "narrow smpte refused");
        std::vector<float> x(p.period_frames);
        CHECK(n60_measure_twotone_generate(&p, x.data(), x.size()) == N60_MEASURE_ERR_BAND_TOO_NARROW, "generate refused");
        // A high-pass way (4 kHz up) cannot hold an SMPTE pair either (f1 = 8 kHz); DFD still fits.
        p.band_low_hz = 4000.0;
        p.band_high_hz = 20000.0;
        CHECK(n60_measure_twotone_tones(&p, &t) == N60_MEASURE_ERR_BAND_TOO_NARROW, "tweeter smpte refused");
        n60_measure_twotone_defaults(N60_MEASURE_TWOTONE_DFD, fs, -12.0, &p);
        p.band_low_hz = 4000.0;
        CHECK(n60_measure_twotone_tones(&p, &t) == N60_MEASURE_OK && t.f1_hz >= 4000.0 && t.f2_hz >= 4000.0, "tweeter dfd tones at %g", fs);
        // Woofer band 20 Hz .. 2 kHz: SMPTE f1 = 60 Hz, f2 = 1 kHz; DFD f2 = 0.7 fH = 1.4 kHz.
        n60_measure_twotone_defaults(N60_MEASURE_TWOTONE_SMPTE, fs, -12.0, &p);
        p.band_high_hz = 2000.0;
        CHECK(n60_measure_twotone_tones(&p, &t) == N60_MEASURE_OK, "woofer smpte");
        const double df = fs / p.period_frames;
        CHECK(std::fabs(t.f1_hz - 60.0) <= df && std::fabs(t.f2_hz - 1000.0) <= df, "woofer smpte tones %g %g", t.f1_hz, t.f2_hz);
        n60_measure_twotone_defaults(N60_MEASURE_TWOTONE_DFD, fs, -12.0, &p);
        p.band_high_hz = 2000.0;
        CHECK(n60_measure_twotone_tones(&p, &t) == N60_MEASURE_OK && std::fabs(t.f2_hz - 1400.0) <= df && t.f2_hz - t.f1_hz >= 79.0, "woofer dfd %g %g", t.f1_hz, t.f2_hz);
        // Bad arguments.
        p.struct_size = 4;
        CHECK(n60_measure_twotone_tones(&p, &t) == N60_MEASURE_ERR_ARGUMENT, "bad struct size");
    }
}

static void testAnalyseArguments() {
    n60_measure_twotone_params p;
    n60_measure_twotone_defaults(N60_MEASURE_TWOTONE_SMPTE, 48000.0, -12.0, &p);
    std::vector<float> x(p.period_frames * 2u, 0.f);
    n60_measure_twotone_result r;
    CHECK(n60_measure_twotone_analyze(&p, x.data(), x.size(), 0, 3, &r) == N60_MEASURE_ERR_SIZE, "short capture");
    CHECK(n60_measure_twotone_analyze(&p, x.data(), x.size(), 0, 0, &r) == N60_MEASURE_ERR_ARGUMENT, "zero periods");
    CHECK(n60_measure_twotone_analyze(&p, x.data(), x.size(), 0, 2, &r) == N60_MEASURE_ERR_UNUSABLE_EXCITATION, "silence");
    CHECK(n60_measure_twotone_analyze(&p, x.data(), x.size(), 0, 2, nullptr) == N60_MEASURE_ERR_ARGUMENT, "null result");
}

static void testDeterministic() {
    n60_measure_twotone_params p;
    n60_measure_twotone_defaults(N60_MEASURE_TWOTONE_DFD, 96000.0, -12.0, &p);
    n60_measure_twotone_plan t;
    n60_measure_twotone_tones(&p, &t);
    std::vector<float> x(p.period_frames);
    n60_measure_twotone_generate(&p, x.data(), x.size());
    double A1, A2;
    toneAmplitudes(t, x, A1, A2);
    const auto y = capture(p, t, A1, A2, Poly{0.2, 0.8}, 3, 30.0, 0.0005);
    n60_measure_twotone_result a, b;
    n60_measure_twotone_analyze(&p, y.data(), y.size(), p.period_frames, 2, &a);
    n60_measure_twotone_analyze(&p, y.data(), y.size(), p.period_frames, 2, &b);
    CHECK(a.d2_percent == b.d2_percent && a.d3_percent == b.d3_percent && a.total_percent == b.total_percent, "analysis deterministic");
    for (uint32_t i = 0; i < a.product_count; ++i)
        CHECK(a.products[i].ratio == b.products[i].ratio && a.products[i].noise_db == b.products[i].noise_db, "product %u deterministic", i);
}

int main() {
    CHECK(N60_MEASURE_ABI_VERSION >= 29, "abi");
    testGenerate();
    testPolynomial();
    testLinear();
    testDrift();
    testNoise();
    testBand();
    testAnalyseArguments();
    testDeterministic();
    if (failures == 0) std::printf("measure twotone: ok\n");
    return failures == 0 ? 0 : 1;
}
