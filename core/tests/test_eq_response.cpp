// E21 S15 part 3b (G95): the Equalizer page's response and headroom maths in the core, at the eight standard rates.
// Each function is checked against an independent std::complex evaluation of the same rational H(z).
#include <algorithm>
#include <cmath>
#include <complex>
#include <cstdint>
#include <cstdio>
#include <vector>

#include "n60/graph.h"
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
using cx = std::complex<double>;

static std::vector<double> design(double rate, std::initializer_list<double> bands /* hz, gain, q triples */) {
    std::vector<double> out;
    const double *b = bands.begin();
    for (size_t i = 0; i + 2 < bands.size(); i += 3) {
        double c[5];
        CHECK(n60_eq_design_section(0, rate, b[i], b[i + 1], b[i + 2], c) == 1, "design %g Hz", b[i]);
        out.insert(out.end(), c, c + 5);
    }
    return out;
}

static cx reference(const std::vector<double> &s, double rate, double f) {
    const cx z1 = std::polar(1.0, -2 * kPi * f / rate);
    cx h = 1;
    for (size_t i = 0; i + 4 < s.size(); i += 5)
        h *= (s[i] + s[i + 1] * z1 + s[i + 2] * z1 * z1) / (1.0 + s[i + 3] * z1 + s[i + 4] * z1 * z1);
    return h;
}

static std::vector<double> logGrid(double lo, double hi, int n) {
    std::vector<double> f(n);
    for (int i = 0; i < n; ++i) f[i] = lo * std::pow(hi / lo, double(i) / (n - 1));
    return f;
}

static void testMagnitudeAndComplex() {
    for (double rate : kRates) {
        const auto s = design(rate, {1000, 6, 1, 100, -4, 2, 8000, 3, 0.7});
        const uint32_t n = uint32_t(s.size() / 5);
        const auto f = logGrid(10, rate * 0.49, 300);
        std::vector<double> db(f.size()), re(f.size()), im(f.size());
        CHECK(n60_eq_response_magnitude_db(s.data(), n, rate, f.data(), uint32_t(f.size()), db.data()) == 1, "mag");
        CHECK(n60_eq_response_complex(s.data(), n, rate, f.data(), uint32_t(f.size()), re.data(), im.data()) == 1, "cx");
        for (size_t i = 0; i < f.size(); ++i) {
            const cx h = reference(s, rate, f[i]);
            CHECK(std::fabs(db[i] - 20 * std::log10(std::abs(h))) < 1e-9, "%g: dB at %g", rate, f[i]);
            CHECK(std::abs(cx(re[i], im[i]) - h) < 1e-9, "%g: complex at %g (%g)", rate, f[i], std::abs(cx(re[i], im[i]) - h));
        }
        // Outside (0, fs / 2) reads 0 dB; a stack of boosts clamps.
        const double out[3] = {0, rate * 0.5, rate};
        double outDb[3] = {1, 1, 1};
        n60_eq_response_magnitude_db(s.data(), n, rate, out, 3, outDb);
        CHECK(outDb[0] == 0 && outDb[1] == 0 && outDb[2] == 0, "%g: outside the band", rate);
        const auto stack = design(rate, {1000, 12, 1, 1000, 12, 1, 1000, 12, 1, 1000, 12, 1, 1000, 12, 1});
        const double k = 1000;
        double clamped = 0;
        n60_eq_response_magnitude_db(stack.data(), 5, rate, &k, 1, &clamped);
        CHECK(clamped == N60_EQ_RESPONSE_CLAMP_DB, "%g: clamp %g", rate, clamped);
    }
}

static void testPhaseAndGroupDelay() {
    for (double rate : kRates) {
        const auto s = design(rate, {1000, 9, 4, 60, -6, 3, 12000, 6, 2});
        const uint32_t n = uint32_t(s.size() / 5);
        const auto f = logGrid(10, rate * 0.45, 4000);
        std::vector<double> phase(f.size()), delay(f.size());
        CHECK(n60_eq_response_phase(s.data(), n, rate, f.data(), uint32_t(f.size()), phase.data()) == 1, "phase");
        CHECK(n60_eq_response_group_delay(s.data(), n, rate, f.data(), uint32_t(f.size()), delay.data()) == 1, "gd");
        for (size_t i = 0; i < f.size(); ++i) {
            // Same angle as the reference, up to whole turns.
            const double d = phase[i] - std::arg(reference(s, rate, f[i]));
            const double turns = d / (2 * kPi);
            CHECK(std::fabs(turns - std::round(turns)) < 1e-9, "%g: phase at %g", rate, f[i]);
            if (i > 0) CHECK(std::fabs(phase[i] - phase[i - 1]) < kPi, "%g: phase jump at %g", rate, f[i]);
            // Group delay is -dphi/dw: a five-point (fourth-order) difference of the reference phase.
            const double w = 2 * kPi * f[i] / rate, h = 1e-6;
            const cx h0 = reference(s, rate, w * rate / (2 * kPi));
            auto at = [&](double dw) { return std::arg(reference(s, rate, (w + dw) * rate / (2 * kPi)) / h0); };
            const double slope = (8 * (at(h) - at(-h)) - (at(2 * h) - at(-2 * h))) / (12 * h);
            CHECK(std::fabs(delay[i] + slope) < 1e-4 * std::fmax(1.0, std::fabs(delay[i])),
                  "%g: group delay %g vs %g at %g", rate, delay[i], -slope, f[i]);
        }
    }
}

static void testTimeDomain() {
    for (double rate : kRates) {
        const auto s = design(rate, {1000, 6, 1, 200, -3, 1});
        const uint32_t len = uint32_t(rate * 0.5);
        std::vector<double> impulse(len), step(len);
        CHECK(n60_eq_response_impulse(s.data(), 2, len, 0, impulse.data()) == 1, "impulse");
        CHECK(n60_eq_response_impulse(s.data(), 2, len, 1, step.data()) == 1, "step");
        // The impulse's transform at a frequency is the response there.
        for (double f : {100.0, 1000.0, 5000.0}) {
            cx sum = 0;
            for (uint32_t k = 0; k < len; ++k) sum += impulse[k] * std::polar(1.0, -2 * kPi * f * k / rate);
            CHECK(std::abs(sum - reference(s, rate, f)) < 1e-6, "%g: impulse DFT at %g", rate, f);
        }
        double running = 0;
        for (uint32_t k = 0; k < len; ++k) running += impulse[k];
        CHECK(std::fabs(step[len - 1] - running) < 1e-12, "%g: step is the running sum", rate);
        const double dc = n60_eq_response_dc_gain(s.data(), 2);
        CHECK(std::fabs(dc - std::abs(reference(s, rate, 1e-9))) < 1e-9, "%g: DC gain %g", rate, dc);
        CHECK(std::fabs(step[len - 1] - dc) < 1e-6, "%g: step settles at the DC gain", rate);
    }
}

static void testFIR() {
    for (double rate : kRates) {
        // A symmetric (linear-phase) low-pass: windowed sinc at fs / 8.
        const int taps = 63;
        std::vector<float> h(taps);
        for (int n = 0; n < taps; ++n) {
            const double t = n - (taps - 1) / 2.0;
            const double sinc = t == 0 ? 0.25 : std::sin(kPi * 0.25 * t) / (kPi * t);
            h[n] = float(sinc * (0.54 - 0.46 * std::cos(2 * kPi * n / (taps - 1))));
        }
        const auto f = logGrid(20, rate * 0.1, 200);
        std::vector<double> residual(f.size());
        CHECK(n60_eq_fir_residual_phase(h.data(), taps, rate, f.data(), uint32_t(f.size()), residual.data()) == 1, "fir");
        for (size_t i = 0; i < f.size(); ++i) CHECK(std::fabs(residual[i]) < 1e-6, "%g: residual %g at %g", rate, residual[i], f[i]);
        double sum = 0;
        for (float v : h) sum += v;
        CHECK(std::fabs(n60_eq_fir_dc_gain(h.data(), taps) - sum) < 1e-12, "fir dc");
        std::vector<double> imp(100), stp(100);
        n60_eq_fir_response(h.data(), taps, 100, 0, imp.data());
        n60_eq_fir_response(h.data(), taps, 100, 1, stp.data());
        CHECK(imp[0] == double(h[0]) && imp[62] == double(h[62]) && imp[63] == 0 && imp[99] == 0, "fir impulse padding");
        CHECK(std::fabs(stp[99] - sum) < 1e-12, "fir step");
    }
}

static double peakOver(const std::vector<double> &grid, const std::vector<double> &s, double rate, double *at) {
    double best = -1;
    for (double f : grid) {
        const double g = std::abs(reference(s, rate, f));
        if (g > best) { best = g; *at = f; }
    }
    return best;
}

static void testHeadroom() {
    for (double rate : kRates) {
        const double centres[2] = {1000, 50};
        const uint32_t total = n60_eq_headroom_grid(rate, centres, 2, nullptr, 0);
        const double upper = rate * 0.49;
        const uint32_t expected =
            uint32_t(std::ceil(std::log2(upper / N60_EQ_HEADROOM_LOWEST_HZ) * N60_EQ_HEADROOM_POINTS_PER_OCTAVE)) + 1 + 2;
        CHECK(total == expected, "%g: grid %u vs %u", rate, total, expected);
        std::vector<double> grid(total);
        CHECK(n60_eq_headroom_grid(rate, centres, 2, grid.data(), total) == total, "grid fill");
        CHECK(grid[0] == N60_EQ_HEADROOM_LOWEST_HZ && grid[total - 3] == upper && grid[total - 1] == 50, "%g: grid ends", rate);

        const auto mid = design(rate, {1000, 6, 1, 50, 3, 2});
        const auto side = design(rate, {1000, -6, 1});
        const auto group = design(rate, {5000, 4, 1});
        n60_eq_headroom_problem p{};
        p.structSize = sizeof p;
        p.sampleRate = rate;
        p.lanes[0] = {mid.data(), 2, 0};
        p.lanes[1] = {side.data(), 1, 0};
        p.bandCentreCount = 2;
        p.bandCentres = centres;
        n60_eq_headroom_result r{};
        r.structSize = sizeof r;

        p.channelMode = N60_EQ_HEADROOM_LINKED;
        CHECK(n60_eq_headroom_predict(&p, &r) == 1, "predict");
        double at = 0;
        const double linked = peakOver(grid, mid, rate, &at);
        CHECK(std::fabs(r.peakGainDb - 20 * std::log10(linked)) < 1e-9 && r.frequencyHz == at, "%g: linked %g at %g", rate,
              r.peakGainDb, r.frequencyHz);

        p.channelMode = N60_EQ_HEADROOM_INDEPENDENT;
        n60_eq_headroom_predict(&p, &r);
        CHECK(std::fabs(r.peakGainDb - 20 * std::log10(linked)) < 1e-9, "%g: independent takes the larger lane", rate);

        p.channelMode = N60_EQ_HEADROOM_MID_SIDE;
        n60_eq_headroom_predict(&p, &r);
        double best = -1;
        for (double f : grid) {
            const cx m = reference(mid, rate, f), s = reference(side, rate, f);
            best = std::fmax(best, (std::abs(m + s) + std::abs(m - s)) / 2);
        }
        CHECK(std::fabs(r.peakGainDb - 20 * std::log10(best)) < 1e-9, "%g: mid/side %g", rate, r.peakGainDb);

        // A group multiplies the session gain.
        const n60_eq_headroom_lane g{group.data(), 1, 0};
        p.channelMode = N60_EQ_HEADROOM_LINKED;
        p.groups = &g;
        p.groupCount = 1;
        n60_eq_headroom_predict(&p, &r);
        best = -1;
        for (double f : grid) {
            const double gain = std::abs(reference(mid, rate, f));
            best = std::fmax(best, std::fmax(gain, gain * std::abs(reference(group, rate, f))));
        }
        CHECK(std::fabs(r.peakGainDb - 20 * std::log10(best)) < 1e-9, "%g: group %g", rate, r.peakGainDb);

        // A cut-only EQ reads its (negative) largest gain; arguments.
        p.groupCount = 0;
        p.groups = nullptr;
        const auto cut = design(rate, {1000, -6, 1});
        p.lanes[0] = {cut.data(), 1, 0};
        n60_eq_headroom_predict(&p, &r);
        CHECK(r.peakGainDb < 0 && r.peakGainDb > -0.01, "%g: cut-only %g", rate, r.peakGainDb);
        p.structSize = 8;
        CHECK(n60_eq_headroom_predict(&p, &r) == 0, "short structSize");
    }
    n60_eq_headroom_problem p{};
    p.structSize = sizeof p;
    p.sampleRate = 30;
    n60_eq_headroom_result r{};
    r.structSize = sizeof r;
    CHECK(n60_eq_headroom_predict(&p, &r) == 1 && r.peakGainDb == 0 && r.frequencyHz == 0, "no grid");
    CHECK(n60_eq_headroom_grid(30, nullptr, 0, nullptr, 0) == 0, "no grid points");
}

static void testArguments() {
    double v = 0, f = 1000;
    CHECK(n60_eq_response_phase(nullptr, 1, 48000, &f, 1, &v) == 0, "null sections");
    CHECK(n60_eq_response_group_delay(nullptr, 0, 0, &f, 1, &v) == 0, "bad rate");
    CHECK(n60_eq_response_magnitude_db(nullptr, 0, 48000, &f, 1, &v) == 1 && v == 0, "empty cascade is flat");
    CHECK(n60_eq_response_dc_gain(nullptr, 0) == 1, "empty DC");
    CHECK(n60_eq_fir_dc_gain(nullptr, 0) == 0, "null taps");
    CHECK(n60_eq_headroom_predict(nullptr, nullptr) == 0, "null problem");
}

// ---- E21 S15 part 3c (G102): loudness match, group peak, display helpers ----

// Independent reference: the K-weighting from n60_measure_kweighting_design (the loudness meter's filter) and the EQ
// lanes evaluated with std::complex over the 1/24-octave pink grid.
static double referenceMatchPower(const std::vector<std::vector<double>> &lanes, double rate) {
    double shelf[5], hp[5];
    n60_measure_kweighting_design(rate, shelf, hp);
    const std::vector<double> k = {shelf[0], shelf[1], shelf[2], shelf[3], shelf[4], hp[0], hp[1], hp[2], hp[3], hp[4]};
    const double upper = std::fmin(20000, rate * 0.49);
    const int steps = int(std::ceil(std::log2(upper / 20) * 24));
    double total = 0;
    for (int i = 0; i <= steps; ++i) {
        const double f = std::fmin(upper, 20 * std::pow(2.0, i / 24.0));
        double eq = 0;
        for (const auto &l : lanes) eq += std::norm(reference(l, rate, f));
        total += std::norm(reference(k, rate, f)) * eq / double(lanes.size());
    }
    return total;
}

static void testLoudnessMatch() {
    for (double rate : kRates) {
        const std::vector<double> peak = design(rate, {1000, 6, 1, 120, -4, 0.7});
        const std::vector<double> gain2 = {2, 0, 0, 0, 0};  // a flat x2: +6.02 dB of loudness
        const n60_eq_headroom_lane flat{nullptr, 0, 0};
        const n60_eq_headroom_lane linked{peak.data(), uint32_t(peak.size() / 5), 0};
        const n60_eq_headroom_lane two[2] = {linked, {gain2.data(), 1, 0}};
        const double pFlat = n60_eq_loudness_match_power(&flat, 1, rate);
        const double pPeak = n60_eq_loudness_match_power(&linked, 1, rate);
        const double pTwo = n60_eq_loudness_match_power(two, 2, rate);
        const double rFlat = referenceMatchPower({{}}, rate), rPeak = referenceMatchPower({peak}, rate),
                     rTwo = referenceMatchPower({peak, gain2}, rate);
        CHECK(std::fabs(pFlat / rFlat - 1) < 1e-10 && std::fabs(pPeak / rPeak - 1) < 1e-10 && std::fabs(pTwo / rTwo - 1) < 1e-10,
              "%g: match power parity %.15g/%.15g %.15g/%.15g %.15g/%.15g", rate, pFlat, rFlat, pPeak, rPeak, pTwo, rTwo);
        const n60_eq_headroom_lane doubled{gain2.data(), 1, 0};
        const double d = n60_eq_loudness_match_difference_db(n60_eq_loudness_match_power(&doubled, 1, rate), pFlat);
        CHECK(std::fabs(d - 20 * std::log10(2.0)) < 1e-9, "%g: x2 reads %g dB", rate, d);
        CHECK(std::fabs(n60_eq_loudness_match_difference_db(pFlat, pPeak) + n60_eq_loudness_match_difference_db(pPeak, pFlat)) < 1e-12,
              "%g: antisymmetric", rate);
        // The K-weighting itself: about +0.69 dB at 997 Hz (the BS.1770 offset it cancels; the high-rate redesign lands
        // within 0.05 dB) and a deep cut at 10 Hz.
        const double k1k = 10 * std::log10(n60_eq_kweighting_power(rate, 997));
        CHECK(std::fabs(k1k - 0.691) < 0.05, "%g: K at 997 Hz %g dB", rate, k1k);
        CHECK(10 * std::log10(n60_eq_kweighting_power(rate, 10)) < -10, "%g: K at 10 Hz", rate);
    }
    const n60_eq_headroom_lane flat{nullptr, 0, 0};
    CHECK(n60_eq_loudness_match_power(&flat, 1, 0) == 0, "rate 0");
    CHECK(n60_eq_loudness_match_power(&flat, 1, 40) == 0, "upper edge under 20 Hz");
    CHECK(n60_eq_loudness_match_power(nullptr, 1, 48000) == 0 && n60_eq_loudness_match_power(&flat, 0, 48000) == 0, "no lanes");
    const n60_eq_headroom_lane broken{nullptr, 2, 0};
    CHECK(n60_eq_loudness_match_power(&broken, 1, 48000) == 0, "null sections");
    CHECK(n60_eq_loudness_match_difference_db(0, 1) == 0 && n60_eq_loudness_match_difference_db(1, NAN) == 0, "invalid powers");
    CHECK(n60_eq_kweighting_power(NAN, 1000) == 0, "K invalid rate");
}

static void testGroupPeakThroughHeadroom() {
    // The Equalizer group readout asks n60_eq_headroom_predict (LINKED, one lane) for the peak: a +9 dB bell at 2 kHz
    // reads +9 dB at 2 kHz (its centre is on the grid), a cut-only list reads below 0.
    for (double rate : kRates) {
        const std::vector<double> bell = design(rate, {2000, 9, 2});
        const double centre = 2000;
        n60_eq_headroom_problem p{};
        p.structSize = sizeof p;
        p.channelMode = N60_EQ_HEADROOM_LINKED;
        p.sampleRate = rate;
        p.lanes[0] = {bell.data(), 1, 0};
        p.bandCentres = &centre;
        p.bandCentreCount = 1;
        n60_eq_headroom_result r{};
        r.structSize = sizeof r;
        CHECK(n60_eq_headroom_predict(&p, &r) == 1 && std::fabs(r.peakGainDb - 9) < 1e-9 && r.frequencyHz == 2000,
              "%g: group peak %g at %g", rate, r.peakGainDb, r.frequencyHz);
        const std::vector<double> cut = design(rate, {2000, -9, 2});
        p.lanes[0] = {cut.data(), 1, 0};
        CHECK(n60_eq_headroom_predict(&p, &r) == 1 && r.peakGainDb <= 0, "%g: cut-only peak %g", rate, r.peakGainDb);
    }
}

static void testDisplayHelpers() {
    double grid[5];
    CHECK(n60_eq_display_log_grid(20, 20000, 5, grid) == 5, "grid count");
    const double expected[5] = {20, 20 * std::pow(1000.0, 0.25), 20 * std::pow(1000.0, 0.5), 20 * std::pow(1000.0, 0.75), 20000};
    for (int i = 0; i < 5; ++i) CHECK(std::fabs(grid[i] / expected[i] - 1) < 1e-12, "grid[%d] %g", i, grid[i]);
    CHECK(n60_eq_display_log_grid(20, 10, 5, grid) == 1 && grid[0] == 20, "inverted range: lower alone");
    CHECK(n60_eq_display_log_grid(20, 20000, 1, grid) == 1 && grid[0] == 20, "one point");
    CHECK(n60_eq_display_log_grid(20, 20000, 0, grid) == 0 && n60_eq_display_log_grid(20, 20000, 3, nullptr) == 0, "nothing");

    // Peak decimation: 10 samples to 4 points, groups [0,2) [2,5) [5,7) [7,10); keeps the first largest |x| (sign kept).
    const double x[10] = {0.1, -0.5, 0.2, 0.3, -0.3, 0.0, 0.0, 1.0, -1.0, 0.4};
    double v[4];
    uint64_t at[4];
    CHECK(n60_eq_display_peak_decimate(x, 10, 4, v, at) == 4, "decimate count");
    const double ev[4] = {-0.5, 0.3, 0.0, 1.0};
    const uint64_t ea[4] = {0, 2, 5, 7};
    for (int i = 0; i < 4; ++i) CHECK(v[i] == ev[i] && at[i] == ea[i], "point %d: %g at %llu", i, v[i], (unsigned long long)at[i]);
    // Fewer samples than points: one point a sample; points under 2 become 2.
    double w[3];
    CHECK(n60_eq_display_peak_decimate(x, 3, 400, w, nullptr) == 3 && w[0] == 0.1 && w[1] == -0.5 && w[2] == 0.2, "short");
    CHECK(n60_eq_display_peak_decimate(x, 10, 0, v, at) == 2 && at[1] == 5 && v[1] == 1.0, "points clamp to 2");
    CHECK(n60_eq_display_peak_decimate(nullptr, 10, 4, v, at) == 0 && n60_eq_display_peak_decimate(x, 0, 4, v, at) == 0,
          "null or empty");
    // The overflow-safe edge rule (p*q + p*r/count) matches the naive p*length/count edges over many lengths.
    for (uint64_t length = 1; length < 3000; length += 7) {
        std::vector<double> y(length);
        for (uint64_t n = 0; n < length; ++n) y[n] = double((n * 2654435761u) % 1000) - 500;
        const uint32_t points = 37;
        std::vector<double> out(points);
        std::vector<uint64_t> first(points);
        const uint32_t got = n60_eq_display_peak_decimate(y.data(), length, points, out.data(), first.data());
        const uint64_t count = std::min<uint64_t>(points, length);
        CHECK(got == count, "length %llu count", (unsigned long long)length);
        for (uint64_t p = 0; p < count; ++p) {
            const uint64_t lo = p * length / count;
            uint64_t hi = std::max(lo + 1, (p + 1) * length / count);
            hi = std::min(hi, length);
            double best = y[lo];
            for (uint64_t n = lo; n < hi; ++n)
                if (std::fabs(y[n]) > std::fabs(best)) best = y[n];
            CHECK(first[p] == lo && out[p] == best, "length %llu point %llu", (unsigned long long)length, (unsigned long long)p);
        }
    }
}

int main() {
    testArguments();
    testMagnitudeAndComplex();
    testPhaseAndGroupDelay();
    testTimeDomain();
    testFIR();
    testHeadroom();
    testLoudnessMatch();
    testGroupPeakThroughHeadroom();
    testDisplayHelpers();
    if (failures) {
        std::fprintf(stderr, "%d failure(s)\n", failures);
        return 1;
    }
    std::printf("eq response: ok\n");
    return 0;
}
