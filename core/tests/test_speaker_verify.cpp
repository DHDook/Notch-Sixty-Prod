// E21 S15 part 3h (G111): the Speaker Optimizer's post-apply verification statistics (n60/speaker.h section 8), moved
// from SpeakerOptimizerPostApplyVerifier and SpeakerOptimizerFIRPostApplyVerifier. The statistics are checked against an
// independent straight port of the Swift loops on deterministic data, and the filter magnitudes against the EQ core and
// closed forms, at the eight standard rates.
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <limits>
#include <vector>

#include "n60/graph.h"
#include "n60/speaker.h"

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

// 1/12-octave grid from 40 Hz to min(16 kHz, 0.45 fs).
static std::vector<double> grid(double rate) {
    std::vector<double> g;
    const double top = std::min(16000.0, 0.45 * rate);
    for (int i = 0;; ++i) {
        const double f = 40.0 * std::pow(2.0, i / 12.0);
        if (f > top) break;
        g.push_back(f);
    }
    return g;
}

// A deterministic pseudo-random value in [-1, 1).
static double noise(uint32_t &state) {
    state = state * 1664525u + 1013904223u;
    return static_cast<double>(state >> 8) / static_cast<double>(1u << 23) - 1.0;
}

// The Swift verifier's loops, written out independently.
struct Reference {
    static std::vector<double> residual(const std::vector<double> &f, const double *m, double octaves) {
        const size_t n = f.size();
        std::vector<double> out(n);
        for (size_t i = 0; i < n; ++i) {
            double w = 0, ws = 0;
            for (size_t k = 0; k < n; ++k) {
                const double d = (std::log2(f[k]) - std::log2(f[i])) / octaves;
                if (std::fabs(d) > 4) continue;
                const double e = std::exp(-0.5 * d * d);
                w += m[k] * e;
                ws += e;
            }
            out[i] = m[i] - (ws > 0 ? w / ws : m[i]);
        }
        return out;
    }
    static double rms(const std::vector<double> &v) {
        if (v.empty()) return 0;  // indexedRMS's empty guard
        double s = 0;
        for (double x : v) {
            if (!std::isfinite(x)) return std::numeric_limits<double>::infinity();
            s += x * x;
        }
        return std::sqrt(s / v.size());
    }
};

static void testMagnitudes() {
    for (double rate : kRates) {
        const std::vector<double> g = grid(rate);
        const uint32_t n = static_cast<uint32_t>(g.size());
        // PEQ: the summed peaking bands against the EQ core's double-precision peaking design.
        const n60_speaker_peak_spec bands[] = {{1000, 1.4, -4.5}, {180, 0.8, 3.0}, {6000, 3.0, -2.0}};
        std::vector<double> mine(n), eq(n);
        CHECK(n60_speaker_peq_magnitude_db(bands, 3, rate, g.data(), n, mine.data()) == N60_SPEAKER_OK, "peq %.0f", rate);
        n60_eq_band_spec spec[3];
        for (int b = 0; b < 3; ++b) spec[b] = {0u, 0u, bands[b].frequency_hz, bands[b].gain_db, bands[b].q};
        CHECK(n60_eq_bands_response(spec, 3, rate, 0, g.data(), n, nullptr, nullptr, eq.data()) == 1, "eq core %.0f", rate);
        double worst = 0;
        for (uint32_t i = 0; i < n; ++i) worst = std::max(worst, std::fabs(mine[i] - eq[i]));
        CHECK(worst < 1e-6, "peq vs eq core at %.0f: %.3g dB", rate, worst);
        const double at1k = 1000;
        double one = 0;
        CHECK(n60_speaker_peq_magnitude_db(bands, 1, rate, &at1k, 1, &one) == N60_SPEAKER_OK && std::fabs(one + 4.5) < 1e-9,
              "peak gain at the centre %.0f: %.6f", rate, one);
        const n60_speaker_peak_spec high = {rate * 0.49, 1, 3};
        CHECK(n60_speaker_peq_magnitude_db(&high, 1, rate, g.data(), n, mine.data()) == N60_SPEAKER_ERR_ARGUMENT,
              "a centre at 0.49 fs is refused");
        const n60_speaker_peak_spec badQ = {1000, 0, 3};
        CHECK(n60_speaker_peq_magnitude_db(&badQ, 1, rate, g.data(), n, mine.data()) == N60_SPEAKER_ERR_ARGUMENT, "q 0");

        // FIR: a two-tap average is |cos(pi f / fs)|; a delayed impulse is flat; the EQ core's delayed response agrees.
        const float average[] = {0.5f, 0.5f};
        CHECK(n60_speaker_fir_magnitude_db(average, 2, rate, g.data(), n, mine.data()) == N60_SPEAKER_OK, "fir %.0f", rate);
        worst = 0;
        for (uint32_t i = 0; i < n; ++i)
            worst = std::max(worst, std::fabs(mine[i] - 20 * std::log10(std::fabs(std::cos(kPi * g[i] / rate)))));
        CHECK(worst < 1e-9, "two-tap average at %.0f: %.3g dB", rate, worst);
        std::vector<float> taps(64, 0.0f);
        taps[17] = 0.25f;
        taps[3] = -0.1f;
        taps[40] = 0.6f;
        CHECK(n60_speaker_fir_magnitude_db(taps.data(), 64, rate, g.data(), n, mine.data()) == N60_SPEAKER_OK, "fir 64");
        std::vector<double> re(n), im(n);
        CHECK(n60_eq_fir_delayed_response(taps.data(), 64, rate, 0, g.data(), n, re.data(), im.data()) == 1, "eq fir");
        worst = 0;
        for (uint32_t i = 0; i < n; ++i) worst = std::max(worst, std::fabs(mine[i] - 20 * std::log10(std::hypot(re[i], im[i]))));
        CHECK(worst < 1e-6, "fir vs eq core at %.0f: %.3g dB", rate, worst);
        const double nyquist = rate / 2;
        CHECK(n60_speaker_fir_magnitude_db(average, 2, rate, &nyquist, 1, mine.data()) == N60_SPEAKER_ERR_ARGUMENT,
              "fs / 2 refused");
        const float zero[] = {0.0f};
        CHECK(n60_speaker_fir_magnitude_db(zero, 1, rate, g.data(), 1, mine.data()) == N60_SPEAKER_OK &&
                  std::fabs(mine[0] + 240) < 1e-9,
              "silent FIR floors at -240 dB");
    }
}

static void testRaggedMean() {
    // Two captures on different grids: a line in log frequency on each, so the interpolation is exact.
    const double fa[] = {100, 1000, 10000}, ma[] = {0, 10, 20};
    const double fb[] = {50, 200, 800, 3200, 12800}, mb[] = {1, 1, 1, 1, 1};
    std::vector<double> f(fa, fa + 3), m(ma, ma + 3);
    f.insert(f.end(), fb, fb + 5);
    m.insert(m.end(), mb, mb + 5);
    const uint32_t counts[] = {3, 5};
    const double at[] = {100, 316.2277660168379, 10000};
    double out[3];
    CHECK(n60_speaker_mean_interpolated_ragged(f.data(), m.data(), counts, 2, at, 3, out) == N60_SPEAKER_OK, "ragged");
    CHECK(std::fabs(out[0] - 0.5) < 1e-12 && std::fabs(out[1] - 3.0) < 1e-9 && std::fabs(out[2] - 10.5) < 1e-12,
          "ragged means %.12f %.12f %.12f", out[0], out[1], out[2]);
    const double outside = 60;  // inside b, below a
    CHECK(n60_speaker_mean_interpolated_ragged(f.data(), m.data(), counts, 2, &outside, 1, out) == N60_SPEAKER_ERR_ARGUMENT,
          "a frequency outside one capture's grid is refused");
    std::vector<double> unsorted(f);
    std::swap(unsorted[0], unsorted[1]);
    CHECK(n60_speaker_mean_interpolated_ragged(unsorted.data(), m.data(), counts, 2, at, 1, out) == N60_SPEAKER_ERR_ARGUMENT,
          "a descending grid is refused");
    std::vector<double> nan(m);
    nan[4] = std::numeric_limits<double>::quiet_NaN();
    CHECK(n60_speaker_mean_interpolated_ragged(f.data(), nan.data(), counts, 2, at, 1, out) == N60_SPEAKER_ERR_ARGUMENT,
          "a NaN magnitude is refused");
    const uint32_t short1[] = {1, 7};
    CHECK(n60_speaker_mean_interpolated_ragged(f.data(), m.data(), short1, 2, at, 1, out) == N60_SPEAKER_ERR_ARGUMENT,
          "a one-point capture is refused");
}

static void testVerifySource() {
    for (double rate : kRates) {
        const std::vector<double> f = grid(rate);
        const uint32_t n = static_cast<uint32_t>(f.size()), seats = 3;
        uint32_t state = static_cast<uint32_t>(rate);
        std::vector<uint8_t> persistent(n);
        std::vector<double> expected(n), before(seats * n), after(seats * n);
        for (uint32_t i = 0; i < n; ++i) {
            persistent[i] = (f[i] > 120 && f[i] < 4000) ? 1 : 0;
            expected[i] = -3.0 * std::exp(-0.5 * std::pow(std::log2(f[i] / 900) / 0.3, 2));
        }
        for (uint32_t s = 0; s < seats; ++s) {
            for (uint32_t i = 0; i < n; ++i) {
                const double room = 2.0 * std::sin(std::log2(f[i]) * (2.0 + s)) + 0.4 * noise(state);
                before[s * n + i] = room + 3.0 * std::exp(-0.5 * std::pow(std::log2(f[i] / 900) / 0.3, 2));
                after[s * n + i] = before[s * n + i] + expected[i] + 1.25 + 0.3 * noise(state) * (s == 2 ? 3 : 1);
            }
        }
        n60_speaker_verify_stats stats{};
        CHECK(n60_speaker_verify_source(f.data(), n, expected.data(), before.data(), after.data(), seats, persistent.data(),
                                        1.0 / 3.0, &stats) == N60_SPEAKER_OK,
              "verify %.0f", rate);

        // Reference: the Swift loop order.
        std::vector<double> tracking, rb, ra;
        std::vector<std::vector<double>> resB, resA;
        for (uint32_t s = 0; s < seats; ++s) {
            std::vector<double> diff(n);
            for (uint32_t i = 0; i < n; ++i) diff[i] = (after[s * n + i] - before[s * n + i]) - expected[i];
            std::vector<double> sorted(diff);
            std::sort(sorted.begin(), sorted.end());
            const double med = n % 2 == 0 ? (sorted[n / 2 - 1] + sorted[n / 2]) / 2 : sorted[n / 2];
            for (uint32_t i = 0; i < n; ++i) tracking.push_back((after[s * n + i] - before[s * n + i]) - med - expected[i]);
            resB.push_back(Reference::residual(f, &before[s * n], 1.0 / 3.0));
            resA.push_back(Reference::residual(f, &after[s * n], 1.0 / 3.0));
        }
        auto gather = [&](const std::vector<std::vector<double>> &r, bool want, int only) {
            std::vector<double> v;
            for (uint32_t s = 0; s < seats; ++s)
                if (only < 0 || static_cast<uint32_t>(only) == s)
                    for (uint32_t i = 0; i < n; ++i)
                        if ((persistent[i] != 0) == want) v.push_back(r[s][i]);
            return v;
        };
        const double pb = Reference::rms(gather(resB, true, -1)), pa = Reference::rms(gather(resA, true, -1));
        double worst = -std::numeric_limits<double>::infinity();
        for (uint32_t s = 0; s < seats; ++s)
            worst = std::max(worst, Reference::rms(gather(resA, true, int(s))) - Reference::rms(gather(resB, true, int(s))));
        const double qb = Reference::rms(gather(resB, false, -1)), qa = Reference::rms(gather(resA, false, -1));
        const double tol = 1e-12;
        CHECK(std::fabs(stats.tracking_rms_db - Reference::rms(tracking)) < tol, "tracking %.0f", rate);
        CHECK(std::fabs(stats.persistent_before_db - pb) < tol && std::fabs(stats.persistent_after_db - pa) < tol,
              "persistent %.0f", rate);
        CHECK(std::fabs(stats.improvement_db - (pb - pa)) < tol, "improvement %.0f", rate);
        CHECK(std::fabs(stats.worst_seat_regression_db - worst) < tol, "worst seat %.0f", rate);
        CHECK(std::fabs(stats.protected_before_db - qb) < tol && std::fabs(stats.protected_after_db - qa) < tol &&
                  std::fabs(stats.protected_regression_db - (qa - qb)) < tol,
              "protected %.0f", rate);
        // The constant 1.25 dB level offset is fitted out: tracking sees only the added noise.
        CHECK(stats.tracking_rms_db < 0.6, "level offset removed at %.0f: %.3f", rate, stats.tracking_rms_db);

        // Every point persistent: the protected statistics are 0.
        std::vector<uint8_t> all(n, 1);
        CHECK(n60_speaker_verify_source(f.data(), n, expected.data(), before.data(), after.data(), seats, all.data(),
                                        1.0 / 3.0, &stats) == N60_SPEAKER_OK &&
                  stats.protected_before_db == 0 && stats.protected_after_db == 0 && stats.protected_regression_db == 0,
              "no protected point");
        // A NaN after the deployment: the RMS figures are +inf, as the Swift guard made them.
        std::vector<double> broken(after);
        broken[n + 5] = std::numeric_limits<double>::quiet_NaN();
        CHECK(n60_speaker_verify_source(f.data(), n, expected.data(), before.data(), broken.data(), seats,
                                        persistent.data(), 1.0 / 3.0, &stats) == N60_SPEAKER_OK &&
                  std::isinf(stats.tracking_rms_db) && std::isinf(stats.persistent_after_db) &&
                  std::isinf(stats.worst_seat_regression_db),
              "non-finite evidence reads +inf");
        CHECK(n60_speaker_verify_source(f.data(), n, expected.data(), nullptr, nullptr, 0, persistent.data(), 1.0 / 3.0,
                                        &stats) == N60_SPEAKER_OK &&
                  std::isinf(stats.tracking_rms_db) && stats.persistent_before_db == 0 && stats.improvement_db == 0 &&
                  std::isinf(stats.worst_seat_regression_db) && stats.protected_regression_db == 0,
              "no seat: tracking and worst seat read +inf, the rest 0");
        std::vector<uint8_t> none(n, 0);
        CHECK(n60_speaker_verify_source(f.data(), n, expected.data(), before.data(), after.data(), seats, none.data(),
                                        1.0 / 3.0, &stats) == N60_SPEAKER_ERR_ARGUMENT,
              "no persistent point is refused");
        CHECK(n60_speaker_verify_source(f.data(), n, expected.data(), before.data(), after.data(), seats,
                                        persistent.data(), 1.5, &stats) == N60_SPEAKER_ERR_ARGUMENT,
              "smoothing outside 0.15 .. 1 is refused");
    }
}

int main() {
    CHECK(n60_speaker_abi_version() == N60_SPEAKER_ABI_VERSION && N60_SPEAKER_ABI_VERSION >= 3u, "speaker ABI");
    testMagnitudes();
    testRaggedMean();
    testVerifySource();
    if (failures == 0) std::printf("speaker verify ok\n");
    return failures == 0 ? 0 : 1;
}
