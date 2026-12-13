// E21 S5: arrival search, analysis window, log-grid response and stereo band spectrum, at the
// eight standard rates, against closed-form answers.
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

static void testRoom(double fs) {
    uint64_t size = 0;
    CHECK(n60_measure_transform_size(static_cast<uint64_t>(fs * 1.5), &size) == 0, "size");
    const uint64_t delay = static_cast<uint64_t>(fs * 0.0123);
    std::vector<float> ir(size, 0.0f);
    ir[delay] = 0.5f;
    ir[delay + static_cast<uint64_t>(fs * 0.02)] = 0.1f;   // a later reflection, not the arrival
    ir[size - 40] = 0.4f;                                    // a wrapped harmonic impulse: outside the search half
    uint64_t arrival = 0;
    CHECK(n60_measure_direct_arrival(ir.data(), size, fs, 0, &arrival) == 0, "arrival");
    CHECK(arrival == delay, "fs %.0f arrival %llu want %llu", fs, (unsigned long long)arrival, (unsigned long long)delay);

    std::vector<float> win(size);
    CHECK(n60_measure_window_impulse(ir.data(), size, arrival, fs, win.data(), win.size()) == 0, "window");
    CHECK(win[delay] == 0.5f, "arrival tap kept");
    CHECK(win[size - 40] == 0.0f, "wrapped harmonic removed");
    CHECK(win[delay + static_cast<uint64_t>(fs * 0.02)] == 0.1f, "reflection inside the flat part");

    // Delta only: flat 20 log10(0.5) dB and zero phase once the arrival delay is removed.
    std::fill(ir.begin(), ir.end(), 0.0f);
    ir[delay] = 0.5f;
    CHECK(n60_measure_window_impulse(ir.data(), size, delay, fs, win.data(), win.size()) == 0, "window2");
    n60_measure_response_params rp{};
    rp.sample_rate = fs; rp.start_hz = 20; rp.end_hz = 20000; rp.point_count = 512; rp.arrival_frames = static_cast<double>(delay);
    std::vector<double> f(512), m(512), ph(512);
    CHECK(n60_measure_response_grid(&rp, win.data(), size, f.data(), m.data(), ph.data()) == 0, "grid");
    double worstMag = 0, worstPhase = 0;
    for (int i = 0; i < 512; ++i) {
        worstMag = std::max(worstMag, std::fabs(m[i] - 20.0 * std::log10(0.5)));
        worstPhase = std::max(worstPhase, std::fabs(ph[i]));
    }
    CHECK(worstMag < 1e-6, "fs %.0f flat magnitude error %g dB", fs, worstMag);
    CHECK(worstPhase < 1e-6, "fs %.0f phase error %g rad", fs, worstPhase);
    CHECK(f[0] >= 20.0 - 1e-9 && f[511] <= fs * 0.5 * 0.98 + 1e-9, "grid range");
    for (int i = 1; i < 512; ++i) CHECK(f[i] > f[i - 1], "grid monotonic");
}

static void testBands(double fs) {
    const uint32_t n = fs > 288000 ? 32768 : fs > 144000 ? 16384 : fs > 72000 ? 8192 : 4096;
    // A bin-centred 1 kHz-ish tone (exact bin), peak 0.5, identical on both channels.
    const uint32_t bin = static_cast<uint32_t>(std::lround(1000.0 * n / fs));
    const double tone = bin * fs / n;
    std::vector<float> l(n), r(n);
    for (uint32_t i = 0; i < n; ++i) l[i] = r[i] = static_cast<float>(0.5 * std::cos(2.0 * M_PI * tone * i / fs));
    n60_measure_stereo_bands_params p{fs, n, 288, 20.0, std::min(20000.0, fs * 0.5 * 0.98)};
    std::vector<double> f(288), a(288);
    CHECK(n60_measure_stereo_band_amplitude(&p, l.data(), r.data(), f.data(), a.data()) == 0, "bands");
    size_t top = std::max_element(a.begin(), a.end()) - a.begin();
    CHECK(std::fabs(f[top] - tone) / tone < 0.05, "fs %.0f peak band %.1f Hz vs tone %.1f", fs, f[top], tone);
    // Hann main lobe reads amplitude within ~1.5 dB (a symmetric N-1 window leaves tiny leakage).
    CHECK(std::fabs(20.0 * std::log10(a[top] / 0.5)) < 0.1, "fs %.0f amplitude %g", fs, a[top]);
    // Anti-phase stereo does not cancel (energy combination).
    std::vector<float> rn(n);
    for (uint32_t i = 0; i < n; ++i) rn[i] = -l[i];
    std::vector<double> a2(288);
    CHECK(n60_measure_stereo_band_amplitude(&p, l.data(), rn.data(), f.data(), a2.data()) == 0, "bands2");
    CHECK(std::fabs(a2[top] - a[top]) < 1e-9, "anti-phase equal");
}

// E21 S15: analyser display maths at the eight standard rates.
static void testAnalyser(double fs) {
    const uint32_t size = n60_measure_analyser_fft_size(fs);
    const uint32_t want = fs > 288000 ? 32768 : fs > 144000 ? 16384 : fs > 72000 ? 8192 : 4096;
    CHECK(size == want, "fft size at %.0f", fs);

    const uint64_t n = 4800;
    std::vector<float> l(n), r(n), neg(n), x(n), y(n);
    for (uint64_t i = 0; i < n; ++i) {
        l[i] = static_cast<float>(0.5 * std::sin(2.0 * M_PI * 1000.0 * static_cast<double>(i) / fs));
        r[i] = 0.5f * l[i];
        neg[i] = -l[i];
    }
    float c = 0;
    CHECK(n60_measure_analyser_phase_correlation(l.data(), r.data(), n, &c) == 1 && std::fabs(c - 1.0f) < 1e-6f, "in phase");
    CHECK(n60_measure_analyser_phase_correlation(l.data(), neg.data(), n, &c) == 1 && std::fabs(c + 1.0f) < 1e-6f, "anti phase");
    std::vector<float> zero(n, 0.0f);
    c = 7;
    CHECK(n60_measure_analyser_phase_correlation(l.data(), zero.data(), n, &c) == 0 && c == 7, "silent channel invalid");
    CHECK(n60_measure_analyser_phase_correlation(l.data(), r.data(), 0, &c) == 0, "empty invalid");

    n60_measure_analyser_goniometer(l.data(), l.data(), n, x.data(), y.data());
    CHECK(std::fabs(x[10]) < 1e-7f && std::fabs(y[10] - l[10] * 1.4142135f) < 1e-5f, "mono is vertical");
    n60_measure_analyser_goniometer(l.data(), neg.data(), n, x.data(), y.data());
    CHECK(std::fabs(y[10]) < 1e-7f && std::fabs(x[10] - l[10] * 1.4142135f) < 1e-5f, "anti-phase is horizontal");
}

static void testScopeGain() {
    const int n = 64;
    std::vector<float> l(n), r(n), x(n), y(n);
    // A -40 dBFS mono tone: the trace is enlarged to a visible size (at the 30 dB cap).
    for (int i = 0; i < n; ++i) l[i] = r[i] = 0.01f * std::sin(0.3f * float(i + 1));
    n60_measure_analyser_goniometer(l.data(), r.data(), n, x.data(), y.data());
    float follower = 0.0f;
    float gain = n60_measure_scope_gain(&follower, x.data(), y.data(), n, 0.05f);
    float peak = 0.0f;
    for (int i = 0; i < n; ++i) peak = std::fmax(peak, std::fabs(y[i]) * gain);
    CHECK(gain > 20.0f && gain <= N60_MEASURE_SCOPE_MAX_GAIN + 1e-3f, "quiet input is enlarged within the cap");
    CHECK(peak > 0.3f, "a -40 dBFS trace reaches a visible size");
    // Loud input is not shrunk.
    std::vector<float> lx(n, 0.9f), ly(n, 0.9f);
    float loud = 0.0f;
    CHECK(n60_measure_scope_gain(&loud, lx.data(), ly.data(), n, 0.05f) == 1.0f, "loud input keeps unity gain");
    // Silence: the follower falls slowly, the gain stays at the cap and the trace stays dark (zero points stay zero).
    std::vector<float> zero(n, 0.0f);
    float held = 1.0f;
    float g1 = n60_measure_scope_gain(&held, zero.data(), zero.data(), n, 0.05f);
    CHECK(held < 1.0f && held > 0.9f, "release is slow");
    CHECK(g1 == 1.0f, "a loud follower holds unity");
    float quiet = 0.0f;
    float gs = n60_measure_scope_gain(&quiet, zero.data(), zero.data(), n, 0.05f);
    CHECK(gs <= N60_MEASURE_SCOPE_MAX_GAIN + 1e-3f && quiet == 0.0f, "silence stays at the floor, capped");
    // Attack is instant: a loud burst after quiet jumps the follower.
    float f2 = 0.001f;
    n60_measure_scope_gain(&f2, lx.data(), ly.data(), n, 0.05f);
    CHECK(f2 > 1.0f, "instant attack");
    CHECK(n60_measure_scope_gain(nullptr, x.data(), y.data(), n, 0.05f) == 1.0f, "null follower");
}

static void testAnalyserDbAndHold() {
    const double amp[] = {1.0, 0.1, 1e-9, 0.0, 4.0, std::nan(""), -1.0};
    float db[7];
    n60_measure_analyser_amplitude_to_db(amp, 7, db);
    CHECK(db[0] == 0.0f && std::fabs(db[1] + 20.0f) < 1e-4f, "db values");
    CHECK(db[2] == N60_MEASURE_ANALYSER_FLOOR_DB && db[3] == N60_MEASURE_ANALYSER_FLOOR_DB, "floor");
    CHECK(db[4] == N60_MEASURE_ANALYSER_CEILING_DB, "ceiling clamp");
    CHECK(db[5] == N60_MEASURE_ANALYSER_FLOOR_DB && db[6] == N60_MEASURE_ANALYSER_FLOOR_DB, "non-finite and negative");

    float hold[2] = {-80.0f, -80.0f};
    uint32_t age[2] = {9, 9};
    float cur[2] = {-10.0f, -20.0f};
    n60_measure_analyser_peak_hold(cur, hold, age, 2, 1, 3, 0.75f);
    CHECK(hold[0] == -10.0f && age[0] == 0, "reset copies");
    cur[0] = -30.0f; cur[1] = -5.0f;
    for (int step = 0; step < 3; ++step) n60_measure_analyser_peak_hold(cur, hold, age, 2, 0, 3, 0.75f);
    CHECK(hold[0] == -10.0f && age[0] == 3, "held for hold_updates steps");
    CHECK(hold[1] == -5.0f && age[1] == 0, "a rise takes over");
    n60_measure_analyser_peak_hold(cur, hold, age, 2, 0, 3, 0.75f);
    CHECK(std::fabs(hold[0] + 10.75f) < 1e-6f, "decays after hold");
    for (int step = 0; step < 100; ++step) n60_measure_analyser_peak_hold(cur, hold, age, 2, 0, 3, 0.75f);
    CHECK(hold[0] == -30.0f, "never below current");
}

int main() {
    CHECK(n60_measure_abi_version() == N60_MEASURE_ABI_VERSION, "abi");
    for (double fs : kRates) { testRoom(fs); testBands(fs); testAnalyser(fs); }
    testAnalyserDbAndHold();
    testScopeGain();

    // Errors and edge cases.
    std::vector<float> silent(8192, 0.0f);
    uint64_t arrival = 0;
    CHECK(n60_measure_direct_arrival(silent.data(), silent.size(), 48000, 0, &arrival) == N60_MEASURE_ERR_NO_ARRIVAL, "silent");
    CHECK(n60_measure_direct_arrival(nullptr, 8192, 48000, 0, &arrival) == N60_MEASURE_ERR_ARGUMENT, "null");
    CHECK(n60_measure_direct_arrival(silent.data(), silent.size(), 1.0, 0, &arrival) == N60_MEASURE_ERR_ARGUMENT, "rate");
    float out[4];
    CHECK(n60_measure_window_impulse(silent.data(), silent.size(), 0, 48000, out, 4) == N60_MEASURE_ERR_CAPACITY, "capacity");
    n60_measure_response_params rp{48000, 20, 20000, 512, 0};
    std::vector<double> f(512), m(512), ph(512);
    CHECK(n60_measure_response_grid(&rp, silent.data(), 8190, f.data(), m.data(), ph.data()) == N60_MEASURE_ERR_SIZE, "non pow2");
    rp.start_hz = 30000;
    CHECK(n60_measure_response_grid(&rp, silent.data(), 8192, f.data(), m.data(), ph.data()) == N60_MEASURE_ERR_ARGUMENT, "band");
    rp.start_hz = 20;
    CHECK(n60_measure_response_grid(&rp, silent.data(), 8192, f.data(), m.data(), ph.data()) == 0, "silent ok");
    CHECK(m[0] == -240.0 && m[511] == -240.0, "floor");

    if (failures == 0) std::printf("measure room analysis OK\n");
    return failures == 0 ? 0 : 1;
}
