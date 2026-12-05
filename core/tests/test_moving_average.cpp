// E38 S1: behavioural harness for the moving-microphone average (n60/measure.h v7) and the band generators
// (n60/graph.h v56: N60_GENERATOR_PERIODIC_BAND_PINK, N60_GENERATOR_BAND_WHITE) at the eight standard rates.
//
// References written here, not taken from the code under test: the grid cells are recomputed from the sweep grid's
// formula; the truth for a still microphone is the cell power mean of |H_k|^2 from a plain FFT of the room IR folded to
// the period (a periodic excitation through h is a circular convolution with the folded IR); the moving-mic truth is the
// power mean of the seats' truths; the SNR truth is |X_k|^2 / (P sigma^2) for white noise of variance sigma^2; type 4
// is checked against an independent rebuild of its table (E11 S7 algorithm). Allocation is counted with a replaced
// operator new here, as test_generator.cpp does (test_alloc.cpp is left alone while E23's #868 edits it).
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <new>
#include <vector>

#include "measure/offline_fft.hpp"
#include "n60/graph.h"
#include "n60/measure.h"
#include "sim_clocks.hpp"

static std::atomic<bool> armed{false};
static std::atomic<long> allocs{0};
static void *countedAlloc(std::size_t n) {
    if (armed.load()) allocs.fetch_add(1);
    return std::malloc(n ? n : 1);
}
void *operator new(std::size_t n) { return countedAlloc(n); }
void *operator new[](std::size_t n) { return countedAlloc(n); }
void *operator new(std::size_t n, const std::nothrow_t &) noexcept { return countedAlloc(n); }
void *operator new[](std::size_t n, const std::nothrow_t &) noexcept { return countedAlloc(n); }
void operator delete(void *p) noexcept { std::free(p); }
void operator delete[](void *p) noexcept { std::free(p); }
void operator delete(void *p, std::size_t) noexcept { std::free(p); }
void operator delete[](void *p, std::size_t) noexcept { std::free(p); }

static int failures = 0;
#define CHECK(cond, ...) do { if (!(cond)) { std::fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
    std::fprintf(stderr, __VA_ARGS__); std::fputc('\n', stderr); failures++; } } while (0)

using n60::fft::offline::Cplx;

static const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
static const double kPi = 3.14159265358979323846;
constexpr uint32_t kBlock = 512;

// ---- helpers ----

static n60_measure_movavg_params paramsFor(double rate) {
    n60_measure_movavg_params p{};
    n60_measure_movavg_defaults(rate, &p);
    return p;
}

static std::vector<float> excitationOf(const n60_measure_movavg_params &p, uint32_t seed = 1) {
    std::vector<float> x(p.period_frames);
    CHECK(n60_measure_movavg_excitation(&p, seed, x.data(), x.size()) == N60_MEASURE_OK, "excitation");
    return x;
}

static std::vector<Cplx> fftOf(const std::vector<double> &x) {
    std::vector<Cplx> s;
    n60::fft::offline::realForward(x.data(), x.size(), s);
    return s;
}

static double norm2(const Cplx &c) { return c.re * c.re + c.im * c.im; }

// The sweep grid (room_analysis.cpp formula, rewritten): frequencies and inclusive bin cells for an n-point frame.
struct Grid {
    std::vector<double> hz;
    std::vector<long> lo, hi;
};

static Grid gridOf(const n60_measure_movavg_params &p) {
    Grid g;
    const double fs = p.sample_rate, n = p.period_frames;
    const double minHz = std::max(p.grid_start_hz, fs / n), maxHz = std::min(p.grid_end_hz, 0.49 * fs);
    const double step = std::pow(maxHz / minHz, 1.0 / (p.grid_points - 1));
    for (uint32_t i = 0; i < p.grid_points; ++i) {
        const double f = minHz * std::pow(maxHz / minHz, double(i) / (p.grid_points - 1));
        g.hz.push_back(f);
        g.lo.push_back(std::max(1L, long(std::ceil(f / std::sqrt(step) * n / fs))));
        g.hi.push_back(std::min(long(n / 2), long(std::floor(f * std::sqrt(step) * n / fs))));
    }
    return g;
}

// Cell mean of a per-bin power, interpolated between the neighbouring bins when the cell is empty.
static double cell(const Grid &g, const n60_measure_movavg_params &p, uint32_t i, const std::vector<double> &power) {
    if (g.hi[i] >= g.lo[i]) {
        double s = 0;
        for (long k = g.lo[i]; k <= g.hi[i]; ++k) s += power[size_t(k)];
        return s / double(g.hi[i] - g.lo[i] + 1);
    }
    const double fb = g.hz[i] * p.period_frames / p.sample_rate;
    const long b = std::clamp(long(std::floor(fb)), 1L, long(p.period_frames / 2) - 1);
    const double t = fb - double(b);
    return (1 - t) * power[size_t(b)] + t * power[size_t(b + 1)];
}

// One period of the steady-state capture through h: circular convolution with h folded to the period.
static std::vector<double> foldedResponsePower(const std::vector<float> &ir, uint32_t n) {
    std::vector<double> h(n, 0.0);
    for (size_t i = 0; i < ir.size(); ++i) h[i % n] += ir[i];
    const auto H = fftOf(h);
    std::vector<double> pw(n / 2 + 1);
    for (uint32_t k = 0; k <= n / 2; ++k) pw[k] = norm2(H[k]);
    return pw;
}

static std::vector<double> circularCapture(const std::vector<float> &x, const std::vector<float> &ir) {
    const uint32_t n = uint32_t(x.size());
    std::vector<double> xd(x.begin(), x.end()), h(n, 0.0);
    for (size_t i = 0; i < ir.size(); ++i) h[i % n] += ir[i];
    const auto X = fftOf(xd), H = fftOf(h);
    std::vector<Cplx> Y(n / 2 + 1);
    for (uint32_t k = 0; k <= n / 2; ++k) Y[k] = {X[k].re * H[k].re - X[k].im * H[k].im, X[k].re * H[k].im + X[k].im * H[k].re};
    std::vector<double> y;
    n60::fft::offline::realInverse(Y, n, y);
    return y;
}

static std::vector<float> multiroomIr(double rate, uint32_t seat, uint32_t seats) {
    n60_measure_multiroom_params m{};
    n60_measure_multiroom_defaults(rate, &m);
    m.seat_count = seats;
    for (uint32_t s = 0; s < seats; ++s) m.seat_delay_seconds[s] = 0.0007 * s;
    uint64_t len = 0;
    n60_measure_multiroom_ir_length(&m, &len);
    std::vector<float> ir(len);
    uint64_t got = 0;
    CHECK(n60_measure_multiroom_ir(&m, 0, seat, ir.data(), ir.size(), &got) == N60_MEASURE_OK, "multiroom ir");
    ir.resize(got);
    return ir;
}

struct Result {
    int32_t status = 0;
    std::vector<double> hz, db, snr;
    n60_measure_movavg_status st{};
};

static Result finish(n60_measure_movavg *a, const n60_measure_movavg_params &p) {
    Result r;
    r.hz.resize(p.grid_points);
    r.db.resize(p.grid_points);
    r.snr.resize(p.grid_points);
    r.status = n60_measure_movavg_finish(a, r.hz.data(), r.db.data(), r.snr.data(), p.grid_points, &r.st);
    return r;
}

static void pushPeriods(n60_measure_movavg *a, const std::vector<float> &x, uint32_t periods, uint32_t kind = N60_MEASURE_MOVAVG_SIGNAL) {
    // Odd-sized blocks so frame edges fall inside blocks.
    for (uint32_t r = 0; r < periods; ++r)
        for (size_t at = 0; at < x.size(); at += 1000) {
            const size_t n = std::min<size_t>(1000, x.size() - at);
            n60_measure_movavg_push(a, x.data() + at, n, kind, 0);
        }
}

static bool inRange(const n60_measure_movavg_params &p, double f) { return f >= 30.0 && f <= 0.9 * p.high_hz; }

// ---- tests ----

static void testPeriodRule() {
    const uint32_t want[] = {65536, 65536, 131072, 131072, 262144, 262144, 524288, 524288};
    for (int i = 0; i < 8; ++i)
        CHECK(n60_measure_movavg_period(kRates[i]) == want[i], "%.0f period %u", kRates[i], n60_measure_movavg_period(kRates[i]));
    CHECK(n60_measure_movavg_period(8000.0) == N60_MEASURE_MOVAVG_PERIOD_MIN, "floor");
    CHECK(n60_measure_movavg_period(2.0e6) == N60_MEASURE_MOVAVG_PERIOD_MAX, "ceiling");
    CHECK(n60_measure_movavg_period(0.0) == 0 && n60_measure_movavg_period(NAN) == 0, "bad rate");
}

// A still microphone through a multiroom seat: the grid equals the cell power mean of the folded |H_k|^2.
static void testStillMic(double rate) {
    const auto p = paramsFor(rate);
    const auto x = excitationOf(p);
    const auto ir = multiroomIr(rate, 0, 1);
    const auto y = circularCapture(x, ir);
    std::vector<float> yf(y.begin(), y.end());
    n60_measure_movavg *a = nullptr;
    CHECK(n60_measure_movavg_create(&p, &a) == N60_MEASURE_OK && a, "create");
    std::vector<float> settle(5000, 0.25f);
    n60_measure_movavg_push(a, settle.data(), settle.size(), N60_MEASURE_MOVAVG_DISCARD, 0);
    pushPeriods(a, yf, 9);
    const Result r = finish(a, p);
    CHECK(r.status == N60_MEASURE_OK && r.st.accepted_frames == 9 && r.st.rejected_frames == 0, "%.0f still status %d acc %u",
          rate, r.status, r.st.accepted_frames);
    const Grid g = gridOf(p);
    const auto truth = foldedResponsePower(ir, p.period_frames);
    double worst = 0;
    for (uint32_t i = 0; i < p.grid_points; ++i) {
        CHECK(std::fabs(r.hz[i] - g.hz[i]) <= 1e-9 * g.hz[i], "%.0f grid frequency %u", rate, i);
        if (!inRange(p, g.hz[i])) continue;
        worst = std::max(worst, std::fabs(r.db[i] - 10.0 * std::log10(cell(g, p, i, truth))));
    }
    CHECK(worst < 0.1, "%.0f still mic within %.4f dB (want < 0.1)", rate, worst);
    n60_measure_movavg_destroy(a);
}

// 1/6-octave power smoothing on the log grid (both sides use it).
static std::vector<double> sixth(const std::vector<double> &hz, const std::vector<double> &power) {
    std::vector<double> out(power.size());
    for (size_t i = 0; i < power.size(); ++i) {
        double s = 0;
        int n = 0;
        for (size_t j = 0; j < power.size(); ++j)
            if (std::fabs(std::log2(hz[j] / hz[i])) <= 1.0 / 12.0) s += power[j], ++n;
        out[i] = s / n;
    }
    return out;
}

// A microphone moved over K seats (equal dwell, 50 ms raised-cosine crossfades, frames not aligned to the moves).
static void testMovingMic(double rate) {
    constexpr uint32_t K = 4, dwell = 3;
    const auto p = paramsFor(rate);
    const uint32_t n = p.period_frames;
    const auto x = excitationOf(p);
    std::vector<std::vector<double>> ys(K), truths(K);
    for (uint32_t s = 0; s < K; ++s) {
        const auto ir = multiroomIr(rate, s, K);
        ys[s] = circularCapture(x, ir);
        truths[s] = foldedResponsePower(ir, n);
    }
    const uint64_t total = uint64_t(K) * dwell * n;
    const uint64_t offset = n / 3;  // the take starts mid-period: frames straddle the moves
    const double fade = 0.05 * rate;
    std::vector<float> cap(total + offset);
    for (uint64_t t = 0; t < cap.size(); ++t) {
        double w[K] = {};
        const double pos = double(t);
        for (uint32_t s = 0; s < K; ++s) {
            const double a = s == 0 ? -1e18 : double(s) * dwell * n - 0.5 * fade;
            const double b = s + 1 == K ? 1e18 : double(s + 1) * dwell * n - 0.5 * fade;
            auto ramp = [&](double u) { return u <= 0 ? 0.0 : u >= 1 ? 1.0 : 0.5 - 0.5 * std::cos(kPi * u); };
            w[s] = ramp((pos - a) / fade) * (1.0 - ramp((pos - b) / fade));
        }
        double v = 0;
        for (uint32_t s = 0; s < K; ++s) v += w[s] * ys[s][t % n];
        cap[t] = float(v);
    }
    n60_measure_movavg *a = nullptr;
    n60_measure_movavg_create(&p, &a);
    for (uint64_t at = offset; at < cap.size(); at += 4096)
        n60_measure_movavg_push(a, cap.data() + at, std::min<uint64_t>(4096, cap.size() - at), N60_MEASURE_MOVAVG_SIGNAL, 0);
    const Result r = finish(a, p);
    CHECK(r.status == N60_MEASURE_OK && r.st.accepted_frames == K * dwell, "%.0f moving status %d acc %u", rate, r.status,
          r.st.accepted_frames);
    const Grid g = gridOf(p);
    std::vector<double> got(p.grid_points), want(p.grid_points);
    for (uint32_t i = 0; i < p.grid_points; ++i) {
        got[i] = std::pow(10.0, r.db[i] / 10.0);
        double m = 0;
        for (uint32_t s = 0; s < K; ++s) m += cell(g, p, i, truths[s]);
        want[i] = m / K;
    }
    const auto gs = sixth(g.hz, got), ws = sixth(g.hz, want);
    double worst = 0;
    for (uint32_t i = 0; i < p.grid_points; ++i)
        if (inRange(p, g.hz[i])) worst = std::max(worst, std::fabs(10.0 * std::log10(gs[i] / ws[i])));
    CHECK(worst < 0.5, "%.0f moving mic within %.3f dB of the seats' power mean (want < 0.5)", rate, worst);
    n60_measure_movavg_destroy(a);
}

static void testUnityLoop(double rate) {
    const auto p = paramsFor(rate);
    const auto x = excitationOf(p);
    n60_measure_movavg *a = nullptr;
    n60_measure_movavg_create(&p, &a);
    pushPeriods(a, x, 8);
    const Result r = finish(a, p);
    double worst = 0;
    for (double d : r.db) worst = std::max(worst, std::fabs(d));
    CHECK(r.status == N60_MEASURE_OK && worst < 0.05, "%.0f unity loop %.4f dB status %d", rate, worst, r.status);
    CHECK(r.st.usable_low_hz == r.hz.front() && r.st.usable_high_hz == r.hz.back(), "%.0f no noise frames: whole grid", rate);
    n60_measure_movavg_destroy(a);
}

// A mic clock 100 ppm fast or slow: the capture is the periodic excitation read at t (1 + ppm 1e-6), evaluated with a
// Kaiser-windowed sinc (64 taps, beta 9).
static double besselI0(double x) {
    double s = 1, t = 1;
    for (int k = 1; k < 40; ++k) {
        t *= (x / (2 * k)) * (x / (2 * k));
        s += t;
    }
    return s;
}

static void testClockOffset(double rate) {
    const auto p = paramsFor(rate);
    const uint32_t n = p.period_frames;
    const auto x = excitationOf(p);
    constexpr int kHalf = 32, kPhases = 1024;
    // Kernel table: kernel[ph][j] for d = j - kHalf + 1 - ph / kPhases, linear interpolation between phases.
    static std::vector<double> kernel;
    if (kernel.empty()) {
        const double beta = 9.0, i0b = besselI0(beta);
        kernel.resize(size_t(kPhases + 1) * 2 * kHalf);
        for (int ph = 0; ph <= kPhases; ++ph)
            for (int j = 0; j < 2 * kHalf; ++j) {
                const double d = double(j - kHalf + 1) - double(ph) / kPhases;
                const double u = d / kHalf;
                const double win = std::fabs(u) >= 1 ? 0.0 : besselI0(beta * std::sqrt(1 - u * u)) / i0b;
                const double sinc = std::fabs(d) < 1e-12 ? 1.0 : std::sin(kPi * d) / (kPi * d);
                kernel[size_t(ph) * 2 * kHalf + size_t(j)] = sinc * win;
            }
    }
    for (double ppm : {100.0, -100.0}) {
        // The mic runs at fs (1 + ppm 1e-6): one second of mic frames spans mic.time() seconds of playback.
        n60::SimClock mic(rate, ppm, 0.0);
        mic.advance(uint32_t(rate));
        const double ratio = mic.time();  // playback frames per capture frame
        const uint32_t frames = 8;
        std::vector<float> cap(size_t(frames) * n);
        for (size_t t = 0; t < cap.size(); ++t) {
            const double pos = double(t) * ratio + 7.25;
            const long base = long(std::floor(pos));
            const double fph = (pos - double(base)) * kPhases;
            const int ph = std::min(kPhases - 1, int(fph));
            const double w = fph - ph;
            const double *k0 = &kernel[size_t(ph) * 2 * kHalf];
            const double *k1 = k0 + 2 * kHalf;
            double v = 0;
            for (int j = 0; j < 2 * kHalf; ++j) {
                const long idx = ((base + j - kHalf + 1) % long(n) + long(n)) % long(n);
                v += x[size_t(idx)] * ((1 - w) * k0[j] + w * k1[j]);
            }
            cap[t] = float(v);
        }
        n60_measure_movavg *a = nullptr;
        n60_measure_movavg_create(&p, &a);
        n60_measure_movavg_push(a, cap.data(), cap.size(), N60_MEASURE_MOVAVG_SIGNAL, 0);
        const Result r = finish(a, p);
        // Compared at 1/6 octave, as the moving-mic case: a drifting clock moves each partial off its bin, and the
        // rectangular frame's leakage between neighbouring random-phase partials does not average out over 8 frames
        // (about +-0.5 dB on the raw 512-point grid at 100 ppm; see E38 G3).
        std::vector<double> pw(p.grid_points);
        for (uint32_t i = 0; i < p.grid_points; ++i) pw[i] = std::pow(10.0, r.db[i] / 10.0);
        const auto sm = sixth(r.hz, pw);
        double worst = 0, at = 0;
        for (uint32_t i = 0; i < p.grid_points; ++i) {
            const double d = std::fabs(10.0 * std::log10(sm[i]));
            if (inRange(p, r.hz[i]) && d > worst) worst = d, at = r.hz[i];
        }
        CHECK(r.status == N60_MEASURE_OK && worst < 0.3, "%.0f %+.0f ppm within %.3f dB at %.1f Hz status %d", rate, ppm, worst, at,
              r.status);
        n60_measure_movavg_destroy(a);
    }
}

// Rejection: a knock 15 dB over the median, a clipped frame and a dropout are each refused and counted.
static void testRejection(double rate) {
    auto p = paramsFor(rate);
    p.level_dbfs = -30.0;  // the knock (+15 dB) stays clear of the clip level
    const auto x = excitationOf(p);
    std::vector<float> loud(x), clipped(x);
    for (float &v : loud) v *= float(std::pow(10.0, 15.0 / 20.0));
    clipped[p.period_frames / 2] = 1.0f;
    n60_measure_movavg *a = nullptr;
    n60_measure_movavg_create(&p, &a);
    for (int f = 0; f < 12; ++f) {
        const std::vector<float> &src = f == 4 ? loud : f == 6 ? clipped : x;
        n60_measure_movavg_push(a, src.data(), src.size(), N60_MEASURE_MOVAVG_SIGNAL, f == 9 ? N60_MEASURE_MOVAVG_DROPOUT : 0);
        if (f == 4) {
            n60_measure_movavg_status s{};
            n60_measure_movavg_snapshot(a, nullptr, nullptr, 0, &s);
            CHECK(std::fabs(s.last_frame_level_db - 15.0) < 0.1, "%.0f knock level %.2f", rate, s.last_frame_level_db);
        }
    }
    Result r = finish(a, p);
    CHECK(r.st.accepted_frames == 9 && r.st.rejected_level == 1 && r.st.rejected_clipped == 1 && r.st.rejected_dropout == 1 &&
              r.st.rejected_frames == 3,
          "%.0f rejection counts %u/%u/%u/%u", rate, r.st.accepted_frames, r.st.rejected_level, r.st.rejected_clipped,
          r.st.rejected_dropout);
    double worst = 0;
    for (double d : r.db) worst = std::max(worst, std::fabs(d));
    CHECK(r.status == N60_MEASURE_OK && worst < 0.05, "%.0f 3 of 12 rejected is allowed (%d, %.3f dB)", rate, r.status, worst);
    CHECK(std::fabs(r.st.frame_spread_db) < 1e-6, "%.0f accepted spread %.6f", rate, r.st.frame_spread_db);
    // One more rejected frame: 4 of 13 > 25%.
    n60_measure_movavg_push(a, clipped.data(), clipped.size(), N60_MEASURE_MOVAVG_SIGNAL, 0);
    r = finish(a, p);
    CHECK(r.status == N60_MEASURE_ERR_MOVAVG_REJECTED, "%.0f 4 of 13 rejected: %d", rate, r.status);
    n60_measure_movavg_destroy(a);

    // Seven accepted frames are too few; the eighth passes.
    n60_measure_movavg_create(&p, &a);
    pushPeriods(a, x, 7);
    r = finish(a, p);
    CHECK(r.status == N60_MEASURE_ERR_MOVAVG_TOO_FEW && r.st.accepted_frames == 7, "%.0f seven frames: %d", rate, r.status);
    pushPeriods(a, x, 1);
    CHECK(finish(a, p).status == N60_MEASURE_OK, "%.0f eight frames", rate);
    n60_measure_movavg_destroy(a);

    // A change of kind drops the partial frame: half a period, a discard block, then whole periods.
    n60_measure_movavg_create(&p, &a);
    n60_measure_movavg_push(a, loud.data(), p.period_frames / 2, N60_MEASURE_MOVAVG_SIGNAL, 0);
    n60_measure_movavg_push(a, x.data(), 100, N60_MEASURE_MOVAVG_DISCARD, 0);
    pushPeriods(a, x, 8);
    r = finish(a, p);
    CHECK(r.status == N60_MEASURE_OK && r.st.accepted_frames == 8 && r.st.rejected_frames == 0, "%.0f partial dropped", rate);
    n60_measure_movavg_destroy(a);
}

// Noise floor: white noise of known variance before and under the excitation. The cell SNR follows
// sum |X_k|^2 / (bins P sigma^2) and the usable range ends where that crosses 10 dB.
static void testNoiseFloor(double rate) {
    const auto p = paramsFor(rate);
    const uint32_t n = p.period_frames;
    const auto x = excitationOf(p);
    const auto X = fftOf(std::vector<double>(x.begin(), x.end()));
    std::vector<double> xp(n / 2 + 1);
    for (uint32_t k = 0; k <= n / 2; ++k) xp[k] = norm2(X[k]);
    const Grid g = gridOf(p);
    // sigma so that the analytic SNR is 10 dB at 5 kHz.
    uint32_t i5 = 0;
    while (g.hz[i5] < 5000.0) ++i5;
    const double sigma2 = cell(g, p, i5, xp) / (double(n) * 10.0);
    const double amp = std::sqrt(3.0 * sigma2);  // uniform in [-amp, amp]
    uint64_t state = 0x9E3779B97F4A7C15ull;
    auto noise = [&]() {
        state ^= state << 13;
        state ^= state >> 7;
        state ^= state << 17;
        return float(amp * (double(state >> 11) / 4503599627370496.0 - 1.0));
    };
    n60_measure_movavg *a = nullptr;
    n60_measure_movavg_create(&p, &a);
    std::vector<float> buf(n);
    for (int f = 0; f < 2; ++f) {
        for (float &v : buf) v = noise();
        n60_measure_movavg_push(a, buf.data(), n, N60_MEASURE_MOVAVG_NOISE, 0);
    }
    for (int f = 0; f < 10; ++f) {
        for (uint32_t i = 0; i < n; ++i) buf[i] = x[i] + noise();
        n60_measure_movavg_push(a, buf.data(), n, N60_MEASURE_MOVAVG_SIGNAL, 0);
    }
    const Result r = finish(a, p);
    CHECK(r.status == N60_MEASURE_OK && r.st.noise_frames == 2, "%.0f noise status %d", rate, r.status);
    double worst = 0;
    double crossing = 0;
    for (uint32_t i = 0; i < p.grid_points; ++i) {
        const double snr = 10.0 * std::log10(cell(g, p, i, xp) / (double(n) * sigma2));
        if (crossing == 0 && g.hz[i] > 1000.0 && snr < 10.0) crossing = g.hz[i];
        if (g.hi[i] - g.lo[i] + 1 < 150 || snr < -5.0 || snr > 30.0) continue;
        worst = std::max(worst, std::fabs(r.snr[i] - snr));
    }
    CHECK(worst < 1.5, "%.0f cell SNR within %.2f dB of the analytic value", rate, worst);
    CHECK(r.st.usable_low_hz == g.hz.front(), "%.0f usable range starts at the grid start (%.1f)", rate, r.st.usable_low_hz);
    // The pink SNR falls only 3 dB per octave, so the top is checked in SNR: the analytic SNR is about 10 dB at the
    // reported top and just past it (within the 1.5 dB estimate tolerance).
    uint32_t top = 0;
    while (top + 1 < p.grid_points && g.hz[top] < r.st.usable_high_hz) ++top;
    auto analytic = [&](uint32_t i) { return 10.0 * std::log10(cell(g, p, i, xp) / (double(n) * sigma2)); };
    CHECK(crossing > 0 && top + 1 < p.grid_points && analytic(top) >= 8.5 && analytic(top + 1) <= 11.5,
          "%.0f usable top %.0f Hz: analytic SNR %.2f / %.2f dB (crossing %.0f Hz)", rate, r.st.usable_high_hz, analytic(top),
          analytic(top + 1), crossing);

    // Noise only: no signal at 1 kHz.
    n60_measure_movavg *b = nullptr;
    n60_measure_movavg_create(&p, &b);
    for (int f = 0; f < 10; ++f) {
        for (float &v : buf) v = noise();
        n60_measure_movavg_push(b, buf.data(), n, f < 2 ? N60_MEASURE_MOVAVG_NOISE : N60_MEASURE_MOVAVG_SIGNAL, 0);
    }
    const Result q = finish(b, p);
    CHECK(q.status == N60_MEASURE_ERR_MOVAVG_NO_SIGNAL && q.st.usable_high_hz == 0.0, "%.0f noise only: %d", rate, q.status);
    n60_measure_movavg_destroy(a);
    n60_measure_movavg_destroy(b);
}

// Push, snapshot and finish allocate nothing; reruns are bit-identical.
static void testAllocationAndDeterminism(double rate) {
    const auto p = paramsFor(rate);
    const auto x = excitationOf(p);
    std::vector<double> hz(p.grid_points), db(p.grid_points), snr(p.grid_points), db2(p.grid_points);
    n60_measure_movavg_status st{};
    n60_measure_movavg *a = nullptr, *b = nullptr;
    n60_measure_movavg_create(&p, &a);
    n60_measure_movavg_create(&p, &b);
    allocs = 0;
    armed = true;
    for (int f = 0; f < 3; ++f) {
        n60_measure_movavg_push(a, x.data(), x.size(), f == 0 ? N60_MEASURE_MOVAVG_NOISE : N60_MEASURE_MOVAVG_SIGNAL, 0);
        n60_measure_movavg_snapshot(a, hz.data(), db.data(), hz.size(), &st);
    }
    n60_measure_movavg_finish(a, hz.data(), db.data(), snr.data(), hz.size(), &st);
    armed = false;
    CHECK(allocs.load() == 0, "%.0f push/snapshot/finish allocated %ld times", rate, allocs.load());
    for (int f = 0; f < 3; ++f)
        n60_measure_movavg_push(b, x.data(), x.size(), f == 0 ? N60_MEASURE_MOVAVG_NOISE : N60_MEASURE_MOVAVG_SIGNAL, 0);
    n60_measure_movavg_finish(b, nullptr, db2.data(), nullptr, db2.size(), nullptr);
    CHECK(std::memcmp(db.data(), db2.data(), db.size() * sizeof(double)) == 0, "%.0f rerun bit-identical", rate);
    n60_measure_movavg_destroy(a);
    n60_measure_movavg_destroy(b);
}

static void testArguments() {
    n60_measure_movavg_params p = paramsFor(48000.0);
    n60_measure_movavg *a = nullptr;
    n60_measure_movavg_params bad = p;
    bad.period_frames = 65535;
    CHECK(n60_measure_movavg_create(&bad, &a) == N60_MEASURE_ERR_ARGUMENT && !a, "non power of two period");
    bad = p;
    bad.high_hz = 0.46 * 48000.0;
    CHECK(n60_measure_movavg_create(&bad, &a) == N60_MEASURE_ERR_ARGUMENT, "high edge over 0.45 fs");
    bad = p;
    bad.struct_size = 8;
    CHECK(n60_measure_movavg_create(&bad, &a) == N60_MEASURE_ERR_ARGUMENT, "short struct");
    CHECK(n60_measure_movavg_create(&p, &a) == N60_MEASURE_OK, "create");
    float s = 0;
    CHECK(n60_measure_movavg_push(a, &s, 1, 3, 0) == N60_MEASURE_ERR_ARGUMENT, "bad kind");
    CHECK(n60_measure_movavg_push(a, &s, 1, N60_MEASURE_MOVAVG_SIGNAL, 2) == N60_MEASURE_ERR_ARGUMENT, "bad flag");
    double d[4];
    CHECK(n60_measure_movavg_snapshot(a, d, nullptr, 4, nullptr) == N60_MEASURE_ERR_CAPACITY, "capacity");
    std::vector<double> db(p.grid_points);
    CHECK(n60_measure_movavg_snapshot(a, nullptr, db.data(), db.size(), nullptr) == N60_MEASURE_OK && db[0] == -240.0, "empty");
    std::vector<float> small(10);
    CHECK(n60_measure_movavg_excitation(&p, 1, small.data(), small.size()) == N60_MEASURE_ERR_CAPACITY, "excitation capacity");
    std::vector<float> full(p.period_frames);
    CHECK(n60_measure_movavg_excitation(&p, 16777217u, full.data(), full.size()) == N60_MEASURE_ERR_ARGUMENT,
          "seed above the generator's range");
    CHECK(n60_measure_movavg_excitation(&p, 16777216u, full.data(), full.size()) == N60_MEASURE_OK, "largest seed");
    n60_measure_movavg_destroy(a);
}

// Frames past max_frames and disturbed noise frames are counted in the status, never silently lost.
static void testRefusedAndSkippedCounts() {
    n60_measure_movavg_params p = paramsFor(44100.0);
    p.period_frames = 4096;
    p.max_frames = 8;
    std::vector<float> x(p.period_frames);
    CHECK(n60_measure_movavg_excitation(&p, 1, x.data(), x.size()) == N60_MEASURE_OK, "excitation");
    n60_measure_movavg *a = nullptr;
    CHECK(n60_measure_movavg_create(&p, &a) == N60_MEASURE_OK, "create");
    std::vector<float> quiet(p.period_frames, 0.0f);
    n60_measure_movavg_push(a, quiet.data(), quiet.size(), N60_MEASURE_MOVAVG_NOISE, 0);
    n60_measure_movavg_push(a, quiet.data(), quiet.size(), N60_MEASURE_MOVAVG_NOISE, N60_MEASURE_MOVAVG_DROPOUT);
    quiet[7] = 1.0f;
    n60_measure_movavg_push(a, quiet.data(), quiet.size(), N60_MEASURE_MOVAVG_NOISE, 0);
    for (int i = 0; i < 11; ++i) n60_measure_movavg_push(a, x.data(), x.size(), N60_MEASURE_MOVAVG_SIGNAL, 0);
    n60_measure_movavg_status st{};
    n60_measure_movavg_snapshot(a, nullptr, nullptr, 0, &st);
    CHECK(st.noise_frames == 1 && st.noise_frames_skipped == 2, "noise %u skipped %u", st.noise_frames, st.noise_frames_skipped);
    CHECK(st.accepted_frames == 8 && st.refused_frames == 3, "accepted %u refused %u", st.accepted_frames, st.refused_frames);
    n60_measure_movavg_destroy(a);
}

// ---- generators ----

enum { TYPE, LEVEL, CEIL, FREQ, LOW, HIGH, PERIOD, SEED, MUTE, ACTIVE, STOP, NP };

static n60_graph *generatorGraph(double rate, const float *p) {
    n60_stage_desc s;
    std::memset(&s, 0, sizeof s);
    s.structSize = sizeof s;
    s.kind = N60_STAGE_GENERATOR;
    s.stageId = 1;
    s.laneA = N60_LANE_ALL;
    s.params = p;
    s.paramCount = NP;
    n60_graph_desc d;
    std::memset(&d, 0, sizeof d);
    d.structSize = sizeof d;
    d.abiVersion = N60_GRAPH_ABI_VERSION;
    d.sampleRate = rate;
    d.maxBlockFrames = kBlock;
    d.inputChannels = d.outputChannels = 1;
    d.stages = &s;
    d.stageCount = 1;
    n60_graph *g = nullptr;
    const n60_status st = n60_graph_build(&d, &g);
    CHECK(st == N60_STATUS_OK, "%.0f generator build %d (type %.0f)", rate, int(st), double(p[TYPE]));
    return g;
}

static std::vector<float> renderMono(n60_graph *g, uint64_t frames) {
    std::vector<float> out(frames), in(kBlock, 0.0f), ob(kBlock);
    for (uint64_t pos = 0; pos < frames; pos += kBlock) {
        const uint32_t n = uint32_t(std::min<uint64_t>(kBlock, frames - pos));
        const float *ip[1] = {in.data()};
        float *op[1] = {ob.data()};
        n60_graph_process(g, ip, op, n);
        std::memcpy(&out[pos], ob.data(), n * sizeof(float));
    }
    return out;
}

static uint32_t rampOf(double rate) { return uint32_t(std::lround(0.1 * rate)); }
static uint32_t pinkTableLen(double rate) {
    uint32_t n = 1024;
    while (n < 2.0 * rate) n <<= 1;
    return n;
}

// Spectral density re its value at 1 kHz: |X_k|^2 averaged over the bins within +-1% of f.
static double densityDb(const std::vector<Cplx> &s, uint32_t n, double rate, double f, double ref) {
    const long lo = long(std::floor(0.99 * f * n / rate)), hi = long(std::ceil(1.01 * f * n / rate));
    double e = 0;
    for (long k = lo; k <= hi; ++k) e += norm2(s[size_t(k)]);
    return 10.0 * std::log10(e / double(hi - lo + 1)) - ref;
}

// Types 6 and 7 with the card's edges (10 Hz, min(20 kHz, 0.45 fs)): exactly periodic, type 6 equal to the averager's
// excitation, -3 dB at the edges against the unfiltered shape, at least 40 dB down one octave above 20 kHz for the pink
// (density re 1 kHz), bit-identical on rebuild.
static void testBandGenerators(double rate) {
    const float high = float(std::min(20000.0, std::floor(0.45 * rate)));
    for (uint32_t type : {N60_GENERATOR_PERIODIC_BAND_PINK, N60_GENERATOR_BAND_WHITE}) {
        const bool pink = type == N60_GENERATOR_PERIODIC_BAND_PINK;
        const uint32_t n = pink ? n60_measure_movavg_period(rate) : pinkTableLen(rate);
        float p[NP] = {float(type), -20, -6, 1000, 10, high, float(n), 3, 1, 1, 600};
        n60_graph *g = generatorGraph(rate, p);
        const uint32_t start = (rampOf(rate) / kBlock + 1) * kBlock;
        const auto o = renderMono(g, start + 2ull * n);
        uint32_t diff = 0;
        for (uint32_t i = 0; i < n; ++i) diff += o[start + i] != o[start + n + i];
        CHECK(diff == 0, "%.0f type %u not periodic (%u)", rate, type, diff);
        n60_graph *g2 = generatorGraph(rate, p);
        const auto o2 = renderMono(g2, start + n);
        CHECK(std::memcmp(o.data(), o2.data(), (start + n) * sizeof(float)) == 0, "%.0f type %u rerun differs", rate, type);
        n60_graph_retire(g2);
        if (pink) {
            n60_measure_movavg_params mp = paramsFor(rate);
            mp.low_hz = 10.0;
            mp.high_hz = high;
            const auto ex = excitationOf(mp, 3);
            uint32_t bad = 0;
            for (uint32_t i = 0; i < n; ++i) bad += o[start + i] != ex[(start + i) % n];
            CHECK(bad == 0, "%.0f type 6 differs from the averager's excitation in %u samples", rate, bad);
        }
        // Table position = output index (lane 0 starts at 0), so one period from a multiple of n is the table.
        const uint32_t at = ((start + n - 1) / n) * n;
        const std::vector<double> seg(o.begin() + at, o.begin() + at + n);
        double e = 0;
        for (double v : seg) e += v * v;
        CHECK(std::fabs(10.0 * std::log10(e / n) + 20.0) < 0.05, "%.0f type %u RMS %.3f", rate, type, 10.0 * std::log10(e / n));
        const auto s = fftOf(seg);
        // Bin magnitudes are exact (random phases only): the bin nearest each edge matches the edge formula at its own
        // frequency, and that formula is -3.01 dB at the edge itself.
        auto shapeDb = [&](uint32_t k) {
            const double fk = rate * k / n;
            double pw = norm2(s[k]);
            if (pink) pw *= fk * (1.0 + std::pow(10.0 / fk, 4));  // undo the 1/f slope and the 10 Hz high-pass
            return 10.0 * std::log10(pw);
        };
        auto edgeDb = [&](uint32_t k) {
            const double fk = rate * k / n;
            const double highOrder2 = pink ? 8.0 : 16.0;  // white's high edge is 8th order (E38 G2)
            return -10.0 * std::log10((1.0 + std::pow(10.0 / fk, 8)) * (1.0 + std::pow(fk / double(high), highOrder2)));
        };
        auto binOf = [&](double f) { return uint32_t(std::lround(f * n / rate)); };
        const double mid = shapeDb(binOf(1000.0)) - edgeDb(binOf(1000.0));
        const uint32_t kh = binOf(high), kl = binOf(10.0);
        CHECK(std::fabs(shapeDb(kh) - mid - edgeDb(kh)) < 0.05, "%.0f type %u high edge %.3f dB (formula %.3f)", rate, type,
              shapeDb(kh) - mid, edgeDb(kh));
        if (!pink)
            CHECK(std::fabs(shapeDb(kl) - mid - edgeDb(kl)) < 0.05, "%.0f white low edge %.3f dB (formula %.3f)", rate,
                  shapeDb(kl) - mid, edgeDb(kl));
        if (rate >= 88200.0) {
            const double ref = densityDb(s, n, rate, 1000.0, 0.0);
            const double above = densityDb(s, n, rate, 40000.0, ref);
            // Pink: 1/f (-16 dB) and the 4th-order edge (-24.1 dB). White: the 8th-order edge (-48.2 dB; E38 G2).
            const double want = -40.0;
            CHECK(above <= want, "%.0f type %u one octave above 20 kHz %.1f dB (want <= %.0f)", rate, type, above, want);
        }
        n60_graph_retire(g);
    }
}

// Type 4 is unchanged by the table refactor: the graph output equals an independent rebuild of the E11 S7 table.
static void testType4Unchanged(double rate) {
    for (uint32_t n : {4096u, 65536u}) {
        float p[NP] = {4, -20, -6, 1000, 1000, 4000, float(n), 7, 1, 1, 600};
        n60_graph *g = generatorGraph(rate, p);
        const uint32_t start = (rampOf(rate) / kBlock + 1) * kBlock;
        const auto o = renderMono(g, start + n);
        // Rebuild: PCG32 (O'Neill), stream 0x7F4A7C15, seed 7; 1/sqrt(f) with a 2nd-order 10 Hz high-pass; Nyquist real
        // with a random sign; inverse real FFT; unit RMS; times the -20 dBFS gain.
        uint64_t state = 0, inc = (uint64_t(0x7F4A7C15u) << 1u) | 1u;
        auto next = [&]() {
            const uint64_t old = state;
            state = old * 6364136223846793005ULL + inc;
            const uint32_t xs = uint32_t(((old >> 18u) ^ old) >> 27u);
            const uint32_t rot = uint32_t(old >> 59u);
            return (xs >> rot) | (xs << ((-rot) & 31u));
        };
        next();
        state += 7;
        next();
        std::vector<Cplx> spec(n / 2 + 1, Cplx{0, 0});
        for (uint32_t k = 1; k <= n / 2; ++k) {
            const double f = rate * k / n;
            const double hp = 10.0 / f;
            const double mag = 1.0 / std::sqrt(f) / std::sqrt(1.0 + hp * hp * hp * hp);
            if (k == n / 2) {
                spec[k] = {mag * ((next() & 1u) ? 1.0 : -1.0), 0.0};
            } else {
                const double ph = 2.0 * kPi * (double(next()) / 4294967296.0);
                spec[k] = {mag * std::cos(ph), mag * std::sin(ph)};
            }
        }
        std::vector<double> t;
        n60::fft::offline::realInverse(spec, n, t);
        double e = 0;
        for (double v : t) e += v * v;
        const double scale = 1.0 / std::sqrt(e / n);
        const float gain = float(std::pow(10.0, double(-20.0f) / 20.0));
        uint32_t bad = 0;
        for (uint32_t i = 0; i < n; ++i) bad += o[start + i] != std::clamp(float(t[(start + i) % n] * scale) * gain, -1.0f, 1.0f);
        CHECK(bad == 0, "%.0f type 4 period %u differs from the E11 table in %u samples", rate, n, bad);
        n60_graph_retire(g);
    }
}

static void testGeneratorRejects() {
    const double rate = 48000.0;
    auto builds = [&](const float *p) {
        n60_stage_desc s;
        std::memset(&s, 0, sizeof s);
        s.structSize = sizeof s;
        s.kind = N60_STAGE_GENERATOR;
        s.stageId = 1;
        s.laneA = N60_LANE_ALL;
        s.params = p;
        s.paramCount = NP;
        n60_graph_desc d;
        std::memset(&d, 0, sizeof d);
        d.structSize = sizeof d;
        d.abiVersion = N60_GRAPH_ABI_VERSION;
        d.sampleRate = rate;
        d.maxBlockFrames = kBlock;
        d.inputChannels = d.outputChannels = 1;
        d.stages = &s;
        d.stageCount = 1;
        n60_graph *g = nullptr;
        const n60_status st = n60_graph_build(&d, &g);
        if (g) n60_graph_retire(g);
        return st == N60_STATUS_OK;
    };
    float ok6[NP] = {6, -20, -6, 1000, 20, 20000, 65536, 1, 1, 1, 600};
    float ok7[NP] = {7, -20, -6, 1000, 20, 20000, 65536, 1, 1, 1, 600};
    CHECK(builds(ok6) && builds(ok7), "types 6 and 7 build");
    float b[NP];
    std::memcpy(b, ok6, sizeof b);
    b[PERIOD] = 65535;
    CHECK(!builds(b), "type 6 period not a power of two");
    std::memcpy(b, ok6, sizeof b);
    b[HIGH] = 0.46f * 48000.0f;
    CHECK(!builds(b), "type 6 high edge over 0.45 fs");
    std::memcpy(b, ok7, sizeof b);
    b[LOW] = 5;
    CHECK(!builds(b), "type 7 low edge under 10 Hz");
    std::memcpy(b, ok7, sizeof b);
    b[TYPE] = 8;
    CHECK(!builds(b), "type 8 unknown");
}

int main() {
    testPeriodRule();
    testArguments();
    testRefusedAndSkippedCounts();
    testGeneratorRejects();
    for (double rate : kRates) {
        testBandGenerators(rate);
        testType4Unchanged(rate);
        testStillMic(rate);
        testMovingMic(rate);
        testUnityLoop(rate);
        testClockOffset(rate);
        testRejection(rate);
        testNoiseFloor(rate);
        testAllocationAndDeterminism(rate);
    }
    if (failures) {
        std::fprintf(stderr, "%d failure(s)\n", failures);
        return 1;
    }
    std::printf("moving average: all checks passed\n");
    return 0;
}
