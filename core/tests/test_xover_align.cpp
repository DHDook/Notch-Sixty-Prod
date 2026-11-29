// E8 S15: measured alignment (n60_xover_align_*) on synthetic two-way and three-way speakers at the eight standard rates.
#include <cmath>
#include <complex>
#include <cstdint>
#include <cstdio>
#include <vector>

#include "n60/xover.h"

static int failures = 0;
#define CHECK(cond, ...) do { if (!(cond)) { std::fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
    std::fprintf(stderr, __VA_ARGS__); std::fputc('\n', stderr); failures++; } } while (0)

static const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
static const double kPi = 3.14159265358979323846;
using Cx = std::complex<double>;

static n60_xover_spec spec(uint32_t family, uint32_t order, double hz) {
    n60_xover_spec s{};
    s.struct_size = sizeof(s);
    s.family = family;
    s.order = order;
    s.corner_hz = hz;
    return s;
}

struct Resp {
    std::vector<double> hz, db, ph;
    double arrival = 0.0;
    n60_xover_align_response view() const {
        n60_xover_align_response r{};
        r.count = static_cast<uint32_t>(hz.size());
        r.freq_hz = hz.data();
        r.mag_db = db.data();
        r.phase_rad = ph.data();
        r.arrival_seconds = arrival;
        return r;
    }
};

// One way: optional LR4 high-pass and low-pass corners, a level offset, a polarity flip and a bulk delay (the arrival).
static Resp makeWay(double fs, double hpHz, double lpHz, double levelDb, bool flip, double delay) {
    Resp r;
    r.arrival = delay;
    n60_xover_cascade hp{}, lp{};
    const n60_xover_spec hs = spec(N60_XOVER_FAMILY_LINKWITZ_RILEY, 4, hpHz > 0 ? hpHz : 100.0);
    const n60_xover_spec ls = spec(N60_XOVER_FAMILY_LINKWITZ_RILEY, 4, lpHz > 0 ? lpHz : 10000.0);
    n60_xover_design(&hs, 1, fs, &hp);
    n60_xover_design(&ls, 0, fs, &lp);
    double prev = 0.0;
    const double offset = flip ? kPi : 0.0;
    const double top = std::fmin(16000.0, 0.45 * fs);
    for (double f = 60.0; f <= top; f *= std::pow(2.0, 1.0 / 24.0)) {
        Cx h(1.0, 0.0);
        double re = 0, im = 0;
        if (hpHz > 0) { n60_xover_response(&hp, fs, f, &re, &im); h *= Cx(re, im); }
        if (lpHz > 0) { n60_xover_response(&lp, fs, f, &re, &im); h *= Cx(re, im); }
        double ph = std::arg(h);
        if (!r.hz.empty()) {
            while (ph - prev > kPi) ph -= 2 * kPi;
            while (ph - prev < -kPi) ph += 2 * kPi;
        }
        prev = ph;
        r.hz.push_back(f);
        r.db.push_back(20.0 * std::log10(std::abs(h)) + levelDb);
        r.ph.push_back(ph + offset);
    }
    return r;
}

static n60_xover_align_params params(double corner) {
    n60_xover_align_params p{};
    p.struct_size = sizeof(p);
    p.corner_hz = corner;
    return p;
}

// A way after a correction has been applied to it: arrival, level and polarity folded in.
static void apply(Resp &r, double delay, double trimDb, bool invert) {
    r.arrival += delay;
    for (double &d : r.db) d += trimDb;
    if (invert) for (double &p : r.ph) p += kPi;
}

static void twoWay(double fs) {
    struct Case { double delay, level; bool flip; };
    const Case cases[] = {{0.00035, 2.0, false}, {-0.0006, -3.0, true}, {0.0, 0.0, false}, {0.0012, 1.0, true}, {-0.0002, -1.5, false}};
    for (const Case &c : cases) {
        const double fc = 2000.0;
        Resp a = makeWay(fs, 0, fc, 0.0, false, 0.0);
        Resp b = makeWay(fs, fc, 0, c.level, c.flip, c.delay + 0.0003);
        const n60_xover_align_response ra = a.view(), rb = b.view();
        const n60_xover_align_params p = params(fc);
        n60_xover_align_result res{};
        const int status = n60_xover_align_design(&ra, &rb, &p, &res);
        CHECK(status == N60_XOVER_OK, "fs %.0f design status %d", fs, status);
        if (status != N60_XOVER_OK) continue;
        // After the correction the two ways must arrive together: the whole arrival difference is removed.
        const double relative = (b.arrival + res.delay_b_seconds) - (a.arrival + res.delay_a_seconds);
        CHECK(std::fabs(relative) <= 2.0e-5, "fs %.0f relative delay after %.6f (case %.5f)", fs, relative, c.delay);
        CHECK((res.invert_b != 0) == c.flip, "fs %.0f polarity %u want %d", fs, res.invert_b, c.flip ? 1 : 0);
        CHECK(std::fabs(res.trim_b_db + c.level) <= 0.2, "fs %.0f trim %.3f want %.3f", fs, res.trim_b_db, -c.level);
        CHECK(res.coherence_after > 0.95, "fs %.0f coherence after %.3f", fs, res.coherence_after);
        CHECK(res.notch_after_db <= res.notch_before_db + 1.0e-9, "fs %.0f notch grew %.2f to %.2f", fs, res.notch_before_db,
              res.notch_after_db);
        CHECK(res.notch_after_db < 1.0, "fs %.0f residual notch %.2f dB", fs, res.notch_after_db);
        double depth = 0;
        n60_xover_align_notch_db(&ra, &rb, res.delay_a_seconds, res.delay_b_seconds, res.invert_b, res.trim_b_db, fc, 0, &depth);
        CHECK(std::fabs(depth - res.notch_after_db) < 1.0e-9, "notch function disagrees");
    }
}

struct Chain { double lowToMid, midToHigh, trimMid, trimHigh; uint32_t invertMid, invertHigh; int status; };

// Aligns woofer, mid and tweeter in turn; the mid way's own low-pass puts a small phase lag on it at the first corner,
// so the reference chain (no offsets) gives the arrival differences that count as aligned.
static Chain alignThree(double fs, double midDelay, double midLevel, bool midFlip, double highDelay, double highLevel) {
    const double f1 = 450.0, f2 = 3200.0;
    Resp lo = makeWay(fs, 0, f1, 0.0, false, 0.0);
    Resp mid = makeWay(fs, f1, f2, midLevel, midFlip, midDelay);
    Resp hi = makeWay(fs, f2, 0, highLevel, false, highDelay);
    const n60_xover_align_response rl = lo.view();
    n60_xover_align_response rm = mid.view(), rh = hi.view();
    const n60_xover_align_params p1 = params(f1), p2 = params(f2);
    n60_xover_align_result r1{}, r2{};
    Chain c{};
    c.status = n60_xover_align_design(&rl, &rm, &p1, &r1);
    if (c.status != N60_XOVER_OK) return c;
    apply(mid, r1.delay_b_seconds, r1.trim_b_db, r1.invert_b != 0);
    rm = mid.view();
    c.status = n60_xover_align_design(&rm, &rh, &p2, &r2);
    if (c.status != N60_XOVER_OK) return c;
    c.lowToMid = mid.arrival - (lo.arrival + r1.delay_a_seconds);
    c.midToHigh = (hi.arrival + r2.delay_b_seconds) - (mid.arrival + r2.delay_a_seconds);
    c.trimMid = r1.trim_b_db;
    c.trimHigh = r2.trim_b_db;
    c.invertMid = r1.invert_b;
    c.invertHigh = r2.invert_b;
    return c;
}

static void threeWay(double fs) {
    const Chain ref = alignThree(fs, 0.0, 0.0, false, 0.0, 0.0);
    const Chain c = alignThree(fs, 0.0004, -2.5, true, 0.0007, 1.5);
    CHECK(ref.status == N60_XOVER_OK && c.status == N60_XOVER_OK, "fs %.0f chain status %d %d", fs, ref.status, c.status);
    if (ref.status != N60_XOVER_OK || c.status != N60_XOVER_OK) return;
    CHECK(std::fabs(c.lowToMid - ref.lowToMid) <= 2.0e-5, "fs %.0f woofer to mid %.6f ref %.6f", fs, c.lowToMid, ref.lowToMid);
    CHECK(std::fabs(c.midToHigh - ref.midToHigh) <= 2.0e-5, "fs %.0f mid to tweeter %.6f ref %.6f", fs, c.midToHigh, ref.midToHigh);
    CHECK(c.invertMid == 1 && ref.invertMid == 0, "fs %.0f mid polarity flip recovered", fs);
    CHECK(c.invertHigh == 0, "fs %.0f tweeter polarity kept", fs);
    CHECK(std::fabs(c.trimMid - 2.5) <= 0.2, "fs %.0f mid trim %.3f", fs, c.trimMid);
    CHECK(std::fabs(c.trimHigh + 1.5) <= 0.2, "fs %.0f tweeter trim %.3f", fs, c.trimHigh);
}

// A flipped pair on one axis nulls at the corner; the suggestion flips it back and the notch goes away.
static void flippedPairNotches(double fs) {
    const double fc = 2000.0;
    Resp a = makeWay(fs, 0, fc, 0.0, false, 0.0), b = makeWay(fs, fc, 0, 0.0, true, 0.0);
    const n60_xover_align_response ra = a.view(), rb = b.view();
    const n60_xover_align_params p = params(fc);
    n60_xover_align_result res{};
    CHECK(n60_xover_align_design(&ra, &rb, &p, &res) == N60_XOVER_OK, "fs %.0f flipped pair", fs);
    CHECK(res.notch_before_db > 10.0, "fs %.0f flipped pair notch before %.2f dB", fs, res.notch_before_db);
    CHECK(res.notch_after_db < 1.0 && res.invert_b == 1, "fs %.0f flipped pair after %.2f dB, invert %u", fs, res.notch_after_db,
          res.invert_b);
}

// Prediction against a time-domain render: the same biquad cascades run on an impulse, delayed and summed.
static std::vector<double> runCascade(const n60_xover_cascade &c, const std::vector<double> &in) {
    std::vector<double> x = in;
    for (uint32_t s = 0; s < c.count; s++) {
        const n60_xover_biquad &q = c.sections[s];
        double x1 = 0, x2 = 0, y1 = 0, y2 = 0;
        for (double &v : x) {
            const double y = q.b0 * v + q.b1 * x1 + q.b2 * x2 - q.a1 * y1 - q.a2 * y2;
            x2 = x1; x1 = v; y2 = y1; y1 = y;
            v = y;
        }
    }
    return x;
}

static Cx dft(const std::vector<double> &x, double fs, double hz) {
    Cx sum(0, 0);
    for (size_t n = 0; n < x.size(); n++) sum += x[n] * std::polar(1.0, -2.0 * kPi * hz * static_cast<double>(n) / fs);
    return sum;
}

static void predictionMatchesRender(double fs) {
    const double fc = 2000.0;
    const size_t delaySamples = static_cast<size_t>(std::lround(0.0008 * fs));
    const double delay = static_cast<double>(delaySamples) / fs;
    const double trim = -2.0;
    n60_xover_cascade lp{}, hp{};
    const n60_xover_spec ls = spec(N60_XOVER_FAMILY_LINKWITZ_RILEY, 4, fc);
    n60_xover_design(&ls, 0, fs, &lp);
    n60_xover_design(&ls, 1, fs, &hp);
    const size_t length = 1u << 14;
    std::vector<double> impulse(length, 0.0);
    impulse[0] = 1.0;
    const std::vector<double> a = runCascade(lp, impulse), b = runCascade(hp, impulse);
    std::vector<double> sum(length, 0.0);
    const double g = std::pow(10.0, trim / 20.0);
    for (size_t n = 0; n < length; n++) {
        sum[n] += a[n];
        if (n + delaySamples < length) sum[n + delaySamples] -= g * b[n];
    }
    // The measured ways are the unmodified cascades; the suggestion delays B, inverts it and trims it.
    Resp ra = makeWay(fs, 0, fc, 0.0, false, 0.0), rb = makeWay(fs, fc, 0, 0.0, false, 0.0);
    const n60_xover_align_response va = ra.view(), vb = rb.view();
    std::vector<double> hz;
    for (double f = fc / 2.5; f <= fc * 2.5; f *= 1.07) hz.push_back(f);
    std::vector<double> mag(hz.size()), ph(hz.size());
    CHECK(n60_xover_align_sum(&va, &vb, 0.0, delay, 1, trim, hz.data(), static_cast<uint32_t>(hz.size()), mag.data(), ph.data()) ==
              N60_XOVER_OK, "sum status");
    double worst = 0.0;
    for (size_t i = 0; i < hz.size(); i++) {
        const double rendered = 20.0 * std::log10(std::abs(dft(sum, fs, hz[i])));
        if (rendered < -30.0) continue; // deep nulls are sensitive to the interpolation
        worst = std::fmax(worst, std::fabs(rendered - mag[i]));
    }
    CHECK(worst <= 0.1, "fs %.0f prediction vs render %.4f dB", fs, worst);
}

static void refusals() {
    const double fs = 48000.0, fc = 2000.0;
    Resp a = makeWay(fs, 0, fc, 0.0, false, 0.0), b = makeWay(fs, fc, 0, 0.0, false, 0.0);
    const n60_xover_align_params p = params(fc);
    n60_xover_align_result res{};
    // Low coherence: the upper way's phase is replaced by a fixed pseudo-random sequence.
    Resp noisy = b;
    uint32_t state = 12345u;
    for (double &ph : noisy.ph) {
        state = state * 1664525u + 1013904223u;
        ph = (static_cast<double>(state >> 8) / 16777216.0) * 40.0;
    }
    const n60_xover_align_response ra = a.view(), rn = noisy.view(), rb = b.view();
    CHECK(n60_xover_align_design(&ra, &rn, &p, &res) == N60_XOVER_ERR_ALIGN_COHERENCE, "noisy capture refused as low coherence");
    // The lower way's data stops below the corner band.
    Resp narrow = a;
    while (!narrow.hz.empty() && narrow.hz.back() > 1200.0) { narrow.hz.pop_back(); narrow.db.pop_back(); narrow.ph.pop_back(); }
    const n60_xover_align_response rw = narrow.view();
    CHECK(n60_xover_align_design(&rw, &rb, &p, &res) == N60_XOVER_ERR_ALIGN_BAND, "band not covered");
    // One tone: every period fits equally well.
    Resp tonea, toneb;
    for (double f = 100.0; f <= 16000.0; f *= std::pow(2.0, 1.0 / 24.0)) {
        const double level = (std::fabs(std::log2(f / fc)) < 0.03) ? 0.0 : -200.0;
        tonea.hz.push_back(f); tonea.db.push_back(level); tonea.ph.push_back(0.0);
        toneb.hz.push_back(f); toneb.db.push_back(level); toneb.ph.push_back(0.0);
    }
    const n60_xover_align_response rta = tonea.view(), rtb = toneb.view();
    CHECK(n60_xover_align_design(&rta, &rtb, &p, &res) == N60_XOVER_ERR_ALIGN_AMBIGUOUS, "single tone is ambiguous");
    n60_xover_align_params bad = p;
    bad.struct_size = 4;
    CHECK(n60_xover_align_design(&ra, &rb, &bad, &res) == N60_XOVER_ERR_ARGUMENT, "struct size checked");
}

static void verify() {
    std::vector<double> hz, pred, meas;
    for (double f = 200.0; f <= 8000.0; f *= std::pow(2.0, 1.0 / 12.0)) {
        hz.push_back(f);
        pred.push_back(-3.0);
        meas.push_back(-3.0 + (f > 1500.0 && f < 2700.0 ? 1.0 : 0.0));
    }
    const double corners[2] = {2000.0, 500.0};
    n60_xover_align_corner_verdict v[2]{};
    const uint32_t n = static_cast<uint32_t>(hz.size());
    CHECK(n60_xover_align_verify(hz.data(), pred.data(), meas.data(), n, corners, 2, 0, 0, v) == N60_XOVER_OK, "verify status");
    CHECK(v[0].pass == 1 && std::fabs(v[0].max_abs_deviation_db - 1.0) < 1e-9, "1 dB inside 1.5 dB passes");
    CHECK(v[1].pass == 1 && v[1].max_abs_deviation_db == 0.0, "second corner clean");
    for (size_t i = 0; i < meas.size(); i++) if (hz[i] > 1500.0 && hz[i] < 2700.0) meas[i] -= 3.5;
    CHECK(n60_xover_align_verify(hz.data(), pred.data(), meas.data(), n, corners, 2, 0, 0, v) == N60_XOVER_OK, "verify status 2");
    CHECK(v[0].pass == 0 && v[0].mean_deviation_db < 0.0, "a 1.5 dB dip fails and reports a negative bias");
    const double far[1] = {50000.0};
    CHECK(n60_xover_align_verify(hz.data(), pred.data(), meas.data(), n, far, 1, 0, 0, v) == N60_XOVER_ERR_ALIGN_BAND,
          "corner outside the data");
}

int main() {
    CHECK(n60_xover_abi_version() == N60_XOVER_ABI_VERSION, "abi");
    for (double fs : kRates) {
        twoWay(fs);
        threeWay(fs);
        flippedPairNotches(fs);
        predictionMatchesRender(fs);
    }
    refusals();
    verify();
    if (failures) { std::fprintf(stderr, "%d failures\n", failures); return 1; }
    std::puts("xover align ok");
    return 0;
}
