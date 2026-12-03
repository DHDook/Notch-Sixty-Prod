// E37 S4a: offset measurement. The probe player (n60/clock.h v4), the offset estimate (n60/measure.h v6) and the anchored
// satellite delay, the last against the simulated devices of offset_sim.hpp (S2's two fake clocks at +-100 ppm plus a
// hidden converter latency per device and a fake loopback input). Deterministic: no wall clock, no threads, seeded noise.
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <new>
#include <vector>

#include "n60/clock.h"
#include "n60/measure.h"
#include "offset_sim.hpp"

// Allocation counter armed around the realtime calls only.
static std::atomic<bool> gArmed{false};
static std::atomic<long> gAllocs{0};
void *operator new(std::size_t n) {
    if (gArmed.load()) gAllocs.fetch_add(1);
    return std::malloc(n ? n : 1);
}
void *operator new[](std::size_t n) {
    if (gArmed.load()) gAllocs.fetch_add(1);
    return std::malloc(n ? n : 1);
}
void *operator new(std::size_t n, const std::nothrow_t &) noexcept {
    if (gArmed.load()) gAllocs.fetch_add(1);
    return std::malloc(n ? n : 1);
}
void *operator new[](std::size_t n, const std::nothrow_t &) noexcept {
    if (gArmed.load()) gAllocs.fetch_add(1);
    return std::malloc(n ? n : 1);
}
void operator delete(void *p) noexcept { std::free(p); }
void operator delete[](void *p) noexcept { std::free(p); }
void operator delete(void *p, std::size_t) noexcept { std::free(p); }
void operator delete[](void *p, std::size_t) noexcept { std::free(p); }
void operator delete(void *p, const std::nothrow_t &) noexcept { std::free(p); }
void operator delete[](void *p, const std::nothrow_t &) noexcept { std::free(p); }

static int failures = 0;
#define CHECK(cond, ...)                                                                                              \
    do {                                                                                                              \
        if (!(cond)) {                                                                                                \
            ++failures;                                                                                               \
            std::printf("FAIL %s:%d: ", __FILE__, __LINE__);                                                          \
            std::printf(__VA_ARGS__);                                                                                 \
            std::printf("\n");                                                                                        \
        }                                                                                                             \
    } while (0)

namespace {

const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
constexpr double kPi = 3.14159265358979323846;

// ---- Probe player ------------------------------------------------------------------------------------------------

void testProbe() {
    CHECK(n60_clock_abi_version() == N60_CLOCK_ABI_VERSION, "clock version");
    CHECK(n60_clock_probe_create(nullptr, 10) == nullptr, "null signal");
    float one = 1.0f;
    CHECK(n60_clock_probe_create(&one, 0) == nullptr, "zero frames");
    CHECK(n60_clock_probe_create(&one, N60_CLOCK_PROBE_MAX_FRAMES + 1) == nullptr, "too long");
    for (double rate : kRates) {
        const std::vector<float> sig = offsetsim::chirp(rate);
        CHECK(sig.size() == static_cast<size_t>(std::llround(0.05 * rate)), "%.0f: 50 ms probe (%zu frames)", rate, sig.size());
        n60_clock_probe *p = n60_clock_probe_create(sig.data(), static_cast<uint32_t>(sig.size()));
        CHECK(p != nullptr, "%.0f: create", rate);
        if (p == nullptr) continue;
        const uint32_t ch = 6, block = 512;
        n60_clock_probe_set_targets(p, 1, 4);
        // A block of "music" on every channel: the probe replaces its two channels while it plays, nothing else.
        std::vector<float> music(static_cast<size_t>(ch) * block), buf;
        for (size_t i = 0; i < music.size(); ++i) music[i] = static_cast<float>(std::sin(0.013 * static_cast<double>(i)));
        std::vector<float> chA, chB;
        long otherDiffs = 0, idleDiffs = 0;
        uint64_t startBlockA = UINT64_MAX;
        const uint32_t blocks = static_cast<uint32_t>(3 * sig.size() / block + 8);
        for (uint32_t k = 0; k < blocks; ++k) {
            if (k == 2) n60_clock_probe_cue(p);
            if (k == 3) n60_clock_probe_cue(p);  // posted while the first plays: held to its end, then the next block
            buf = music;
            gArmed = true;
            n60_clock_probe_render(p, buf.data(), ch, block);
            gArmed = false;
            for (uint32_t f = 0; f < block; ++f) {
                for (uint32_t c = 0; c < ch; ++c) {
                    const size_t i = static_cast<size_t>(f) * ch + c;
                    if (c != 1 && c != 4 && buf[i] != music[i]) ++otherDiffs;
                }
                chA.push_back(buf[static_cast<size_t>(f) * ch + 1]);
                chB.push_back(buf[static_cast<size_t>(f) * ch + 4]);
            }
            if (k < 2) {
                for (size_t i = 0; i < buf.size(); ++i) idleDiffs += buf[i] != music[i];
            }
            if (k == 2) startBlockA = static_cast<uint64_t>(k) * block;
        }
        CHECK(otherDiffs == 0 && idleDiffs == 0, "%.0f: other channels touched (%ld) or idle output changed (%ld)", rate, otherDiffs, idleDiffs);
        // First playback: bit-exact from the cued block's first frame on both channels.
        long exact = 0;
        for (size_t i = 0; i < sig.size(); ++i) exact += chA[startBlockA + i] == sig[i] && chB[startBlockA + i] == sig[i];
        CHECK(exact == static_cast<long>(sig.size()), "%.0f: first playback bit-exact on both channels (%ld of %zu)", rate, exact, sig.size());
        // Second playback: starts at the first block boundary after the first ends.
        const uint64_t endFirst = startBlockA + sig.size();
        const uint64_t startSecond = (endFirst + block - 1) / block * block;
        long exact2 = 0;
        for (size_t i = 0; i < sig.size() && startSecond + i < chA.size(); ++i) exact2 += chA[startSecond + i] == sig[i];
        CHECK(exact2 == static_cast<long>(sig.size()), "%.0f: the held cue plays at the next block start (%ld)", rate, exact2);
        // Between the two playbacks (the tail of the first's last block) the music is untouched.
        for (uint64_t i = endFirst; i < startSecond; ++i) {
            if (chA[i] != music[(i % block) * ch + 1]) {
                CHECK(false, "%.0f: frame %llu between playbacks touched", rate, static_cast<unsigned long long>(i));
                break;
            }
        }
        n60_clock_probe_status st;
        n60_clock_probe_status_get(p, &st);
        CHECK(st.cues == 2 && st.played == 2 && st.playing == 0, "%.0f: once per cue (cues %llu played %llu)", rate,
              static_cast<unsigned long long>(st.cues), static_cast<unsigned long long>(st.played));
        // Clear: drops a playing probe and the queued cues; nothing plays after it.
        n60_clock_probe_cue(p);
        n60_clock_probe_cue(p);
        buf = music;
        n60_clock_probe_render(p, buf.data(), ch, block);
        n60_clock_probe_clear(p);
        long afterClear = 0;
        for (int k = 0; k < 4; ++k) {
            buf = music;
            gArmed = true;
            n60_clock_probe_render(p, buf.data(), ch, block);
            gArmed = false;
            for (size_t i = 0; i < buf.size(); ++i) afterClear += buf[i] != music[i];
        }
        n60_clock_probe_status_get(p, &st);
        CHECK(afterClear == 0 && st.playing == 0, "%.0f: clear stops the probe (%ld samples changed)", rate, afterClear);
        // Targets out of range or NONE are ignored; a single target works.
        n60_clock_probe_set_targets(p, N60_CLOCK_PROBE_NONE, 99);
        n60_clock_probe_cue(p);
        buf = music;
        n60_clock_probe_render(p, buf.data(), ch, block);
        long touched = 0;
        for (size_t i = 0; i < buf.size(); ++i) touched += buf[i] != music[i];
        CHECK(touched == 0, "%.0f: no valid target writes nothing (%ld)", rate, touched);
        n60_clock_probe_destroy(p);
    }
    CHECK(gAllocs.load() == 0, "probe render allocated %ld times", gAllocs.load());
}

// ---- Estimate ----------------------------------------------------------------------------------------------------

// The offset chirp as a continuous signal (log sweep, Hann fades: the n60_measure_chirp_* model), evaluated at any time.
// The generator places the fade-out's end on its last sample, (round(T rate) - 1) / rate.
double chirpAt(double t, double rate) {
    const double f1 = 2000.0, f2 = 18000.0, fade = 0.005, amp = std::pow(10.0, -30.0 / 20.0);
    const double T = (std::round(0.05 * rate) - 1.0) / rate;
    if (t < 0.0 || t > T) return 0.0;
    const double L = 0.05 / std::log(f2 / f1);
    double v = std::sin(2.0 * kPi * f1 * L * (std::exp(t / L) - 1.0));
    if (t < fade) v *= 0.5 * (1.0 - std::cos(kPi * t / fade));
    if (T - t < fade) v *= 0.5 * (1.0 - std::cos(kPi * (T - t) / fade));
    return amp * v;
}

struct Capture {
    std::vector<float> a, b;
    uint64_t frames = 0;
};

// `repeats` windows of 0.3 s at `rate`: the chirp at `startA` seconds on input A and startA + offset on B, a per-repeat
// jitter added to B, noise at `snrDb` under the chirp's RMS, and optional crosstalk.
Capture synth(double rate, double offset, uint32_t repeats, double snrDb, uint32_t seed, double jitter = 0.0,
              double gainA = 1.0, double gainB = 1.0) {
    Capture c;
    c.frames = static_cast<uint64_t>(std::llround(0.3 * rate));
    c.a.resize(c.frames * repeats);
    c.b.resize(c.frames * repeats);
    const double chirpRms = std::pow(10.0, -30.0 / 20.0) / std::sqrt(2.0);
    const double noise = chirpRms * std::pow(10.0, -snrDb / 20.0);
    offsetsim::Rng rng(seed);
    for (uint32_t r = 0; r < repeats; ++r) {
        const double startA = 0.06 + 0.0013 * r + 0.37 / rate * r;  // a different sub-sample phase each repeat
        const double startB = startA + offset + (r % 2 ? jitter : -jitter);
        for (uint64_t k = 0; k < c.frames; ++k) {
            const double t = static_cast<double>(k) / rate;
            c.a[r * c.frames + k] = static_cast<float>(gainA * chirpAt(t - startA, rate) + noise * rng.gauss());
            c.b[r * c.frames + k] = static_cast<float>(gainB * chirpAt(t - startB, rate) + noise * rng.gauss());
        }
    }
    return c;
}

void testEstimate() {
    CHECK(n60_measure_abi_version() == N60_MEASURE_ABI_VERSION, "measure version");
    // The generated chirp is the continuous model sampled (so the template and the analytic captures agree).
    {
        const std::vector<float> g = offsetsim::chirp(96000);
        double worst = 0.0;
        for (size_t i = 0; i < g.size(); ++i) worst = std::max(worst, std::fabs(g[i] - chirpAt(static_cast<double>(i) / 96000, 96000)));
        CHECK(worst < 1e-6, "generated chirp matches the model (%.3g)", worst);
    }
    const double offsets[] = {0.0001, -0.0001, 0.00123457, -0.0071234, 0.02, -0.05};
    // Outputs (master) at each rate, the input at 48 kHz; then the input at each rate, outputs at 48 kHz.
    for (int pass = 0; pass < 2; ++pass) {
        for (double rate : kRates) {
            const double captureRate = pass == 0 ? 48000.0 : rate, masterRate = pass == 0 ? rate : 48000.0;
            const std::vector<float> tmpl = offsetsim::chirp(captureRate);
            n60_measure_offset_params p;
            n60_measure_offset_defaults(captureRate, masterRate, &p);
            for (size_t i = 0; i < sizeof offsets / sizeof offsets[0]; ++i) {
                const double want = offsets[i];
                const uint32_t repeats = i == 0 ? 8 : 3;
                const Capture c = synth(captureRate, want, repeats, 30.0, static_cast<uint32_t>(rate) + i);
                n60_measure_offset_result r;
                const int32_t st = n60_measure_offset_estimate(&p, tmpl.data(), tmpl.size(), c.a.data(), c.b.data(), c.frames, repeats, &r);
                const double err = (r.offset_seconds - want) * masterRate;
                CHECK(st == N60_MEASURE_OK && std::fabs(err) <= 0.25,
                      "capture %.0f master %.0f offset %.7f s: status %d, error %.4f master frames, spread %.4f", captureRate,
                      masterRate, want, st, err, r.spread_master_frames);
                CHECK(std::fabs(r.offset_master_frames - r.offset_seconds * masterRate) < 1e-9, "frames field");
            }
        }
    }
    // Refusals, by name.
    const double rate = 48000;
    const std::vector<float> tmpl = offsetsim::chirp(rate);
    n60_measure_offset_params p;
    n60_measure_offset_defaults(rate, 96000, &p);
    n60_measure_offset_result r;
    {
        const Capture c = synth(rate, 0.002, 4, 30.0, 5, 0.0, 1.0, 0.0);  // nothing arrives on B
        CHECK(n60_measure_offset_estimate(&p, tmpl.data(), tmpl.size(), c.a.data(), c.b.data(), c.frames, 4, &r) ==
                  N60_MEASURE_ERR_OFFSET_WEAK, "weak arrival refused");
    }
    {
        const Capture c = synth(rate, 0.002, 4, 30.0, 6, 2.0 / 96000);  // repeats disagree by 4 master frames
        CHECK(n60_measure_offset_estimate(&p, tmpl.data(), tmpl.size(), c.a.data(), c.b.data(), c.frames, 4, &r) ==
                  N60_MEASURE_ERR_OFFSET_SPREAD && r.spread_master_frames > 3.5, "spread refused (%.3f)", r.spread_master_frames);
    }
    {
        n60_measure_offset_params small = p;
        small.max_offset_master_frames = 100;  // 1.04 ms at 96 kHz
        const Capture c = synth(rate, 0.002, 4, 30.0, 7);
        CHECK(n60_measure_offset_estimate(&small, tmpl.data(), tmpl.size(), c.a.data(), c.b.data(), c.frames, 4, &r) ==
                  N60_MEASURE_ERR_OFFSET_LIMIT, "over-limit refused");
        CHECK(p.max_offset_master_frames == 4194304.0, "default limit is the graph delay limit");
    }
    CHECK(n60_measure_offset_estimate(&p, tmpl.data(), tmpl.size(), nullptr, nullptr, 100, 1, &r) == N60_MEASURE_ERR_ARGUMENT,
          "null captures");
    CHECK(n60_measure_offset_estimate(&p, tmpl.data(), tmpl.size(), tmpl.data(), tmpl.data(), tmpl.size(),
                                      N60_MEASURE_OFFSET_MAX_REPEATS + 1, &r) == N60_MEASURE_ERR_ARGUMENT, "too many repeats");
    // Cable check: one probe at a time must arrive on its own input only.
    n60_measure_offset_cable cable;
    {
        const Capture c = synth(rate, 0.0, 1, 30.0, 8, 0.0, 1.0, 0.0);  // master probe only: on A
        CHECK(n60_measure_offset_check_cable(&p, tmpl.data(), tmpl.size(), c.a.data(), c.b.data(), c.frames, 0, &cable) ==
                  N60_MEASURE_OK && cable.arrived_on == 0, "master cable on A");
        CHECK(n60_measure_offset_check_cable(&p, tmpl.data(), tmpl.size(), c.b.data(), c.a.data(), c.frames, 0, &cable) ==
                  N60_MEASURE_ERR_OFFSET_WRONG_INPUT && cable.arrived_on == 1, "swapped cable refused");
        CHECK(n60_measure_offset_check_cable(&p, tmpl.data(), tmpl.size(), c.b.data(), c.a.data(), c.frames, 1, &cable) ==
                  N60_MEASURE_OK, "satellite cable on B");
    }
    {
        const Capture c = synth(rate, 0.0, 1, 30.0, 9, 0.0, 1.0, 0.01);  // -40 dB crosstalk on B is not a cable
        CHECK(n60_measure_offset_check_cable(&p, tmpl.data(), tmpl.size(), c.a.data(), c.b.data(), c.frames, 0, &cable) ==
                  N60_MEASURE_OK && cable.arrived_on == 0, "crosstalk ignored (on %u)", cable.arrived_on);
        const Capture both = synth(rate, 0.0, 1, 30.0, 10, 0.0, 1.0, 0.5);  // both inputs carry it: crossed cables
        CHECK(n60_measure_offset_check_cable(&p, tmpl.data(), tmpl.size(), both.a.data(), both.b.data(), both.frames, 0, &cable) ==
                  N60_MEASURE_ERR_OFFSET_WRONG_INPUT && cable.arrived_on == 2, "arrival on both refused");
        const Capture none = synth(rate, 0.0, 1, 30.0, 11, 0.0, 0.0, 0.0);
        CHECK(n60_measure_offset_check_cable(&p, tmpl.data(), tmpl.size(), none.a.data(), none.b.data(), none.frames, 0, &cable) ==
                  N60_MEASURE_ERR_OFFSET_WEAK && cable.arrived_on == 3, "no arrival refused");
    }
}

// ---- Simulated devices -------------------------------------------------------------------------------------------

double residualError(const offsetsim::Config &c, const offsetsim::Result &r) {
    return (r.residualSeconds - (c.hiddenSat - c.hiddenMaster)) * c.masterRate;
}

void testSimulated() {
    // Outputs at each rate (the satellite at +100 ppm, the input at 48 kHz, -60 ppm), then the input at each rate.
    for (int pass = 0; pass < 2; ++pass) {
        for (double rate : kRates) {
            offsetsim::Config c;
            c.masterRate = pass == 0 ? rate : 48000;
            c.satRate = c.masterRate;
            c.inputRate = pass == 0 ? 48000 : rate;
            c.hiddenSat = 0.0004 + 0.0011 * (rate / 384000.0);  // a different hidden difference per rate
            c.seed = static_cast<uint32_t>(rate) + pass;
            const offsetsim::Result r = offsetsim::run(c);
            const double e = residualError(c, r);
            CHECK(r.ok && r.status == N60_MEASURE_OK && std::fabs(e) < 1.0,
                  "outputs %.0f input %.0f: status %d lock %.2f s, residual error %.4f master frames", c.masterRate, c.inputRate,
                  r.status, r.lockSeconds, e);
        }
    }
    // Mixed device rates: the satellite at another rate than the master (resampling, not only drift).
    const double pairs[][2] = {{48000, 44100}, {96000, 48000}, {44100, 192000}};
    for (const auto &pr : pairs) {
        offsetsim::Config c;
        c.masterRate = pr[0];
        c.satRate = pr[1];
        c.satPpm = -100;
        const offsetsim::Result r = offsetsim::run(c);
        const double e = residualError(c, r);
        CHECK(r.ok && r.status == N60_MEASURE_OK && std::fabs(e) < 1.0, "master %.0f satellite %.0f: residual error %.4f", pr[0], pr[1], e);
    }
    // Ten restarts with random start phases and leads agree within one sample.
    {
        offsetsim::Rng rng(42);
        double lo = 1e9, hi = -1e9;
        for (uint32_t k = 0; k < 10; ++k) {
            offsetsim::Config c;
            c.satRate = 44100;
            c.satStart = 0.001 + 0.02 * rng.uniform();
            c.inputStart = 0.01 * rng.uniform();
            c.masterSafety = 0.002 * rng.uniform();
            c.satSafety = 0.002 * rng.uniform();
            c.seed = 100 + k;
            const offsetsim::Result r = offsetsim::run(c);
            CHECK(r.ok && r.status == N60_MEASURE_OK, "restart %u: status %d", k, r.status);
            lo = std::min(lo, r.residualSeconds);
            hi = std::max(hi, r.residualSeconds);
        }
        CHECK((hi - lo) * 48000 < 1.0, "10 restarts agree within one sample (range %.4f master frames)", (hi - lo) * 48000);
    }
    // A re-lock inside one run (unplug and replug, wake) returns to the same delay.
    {
        offsetsim::Config c;
        c.masterRate = c.satRate = 96000;
        const offsetsim::Result before = offsetsim::run(c);
        c.relockAt = 1.0;
        const offsetsim::Result after = offsetsim::run(c);
        CHECK(before.ok && after.ok && after.status == N60_MEASURE_OK &&
                  std::fabs(after.residualSeconds - before.residualSeconds) * 96000 < 1.0,
              "re-lock keeps the delay (%.4f master frames)", (after.residualSeconds - before.residualSeconds) * 96000);
    }
    // After compensation (the master's channels delayed by the measured offset in the graph), a probe on both devices
    // arrives together within one sample.
    for (double rate : {44100.0, 96000.0, 192000.0}) {
        offsetsim::Config c;
        c.masterRate = c.satRate = rate;
        c.inputRate = std::min(rate, 96000.0);
        const offsetsim::Result first = offsetsim::run(c);
        c.compensationSeconds = first.offset.offset_seconds;  // what the compiler's alignment applies (reported + residual)
        const offsetsim::Result second = offsetsim::run(c);
        CHECK(first.ok && second.ok && second.status == N60_MEASURE_OK && std::fabs(second.offset.offset_seconds) * rate < 1.0,
              "%.0f: after compensation the two arrive within %.4f samples", rate, second.offset.offset_seconds * rate);
    }
    // The v3 prime is kept for flags 0: no anchor fields read, path still plays.
    {
        offsetsim::Config c;
        c.anchored = false;
        const offsetsim::Result r = offsetsim::run(c);
        CHECK(r.ok && r.status == N60_MEASURE_OK, "unanchored path still measures (status %d)", r.status);
    }
    // A v3-sized config is accepted (the two v4 fields read as 0).
    {
        n60_satellite_config sc{};
        sc.structSize = static_cast<uint32_t>(offsetof(n60_satellite_config, anchorLeadFrames));
        sc.channels = 1;
        sc.masterRate = sc.satelliteRate = 48000;
        sc.masterBufferFrames = sc.satelliteBufferFrames = 512;
        n60_satellite *s = n60_satellite_create(&sc);
        CHECK(s != nullptr, "v3-sized config accepted");
        n60_satellite_destroy(s);
        sc.structSize = 8;
        CHECK(n60_satellite_create(&sc) == nullptr, "a truncated config is refused");
    }
}

// Anchored push and render allocate nothing.
void testAnchoredAlloc() {
    n60_satellite_config sc{};
    sc.structSize = sizeof sc;
    sc.channels = 2;
    sc.masterRate = sc.satelliteRate = 192000;
    sc.masterBufferFrames = sc.satelliteBufferFrames = 512;
    sc.flags = N60_CLOCK_SATELLITE_ANCHORED;
    sc.anchorLeadFrames = 1024;
    sc.anchorHistoryFrames = 2048;
    n60_satellite *s = n60_satellite_create(&sc);
    CHECK(s != nullptr, "anchored create");
    if (s == nullptr) return;
    std::vector<float> in(1024, 0.1f), out(1024);
    double t = 10.0;
    gArmed = true;
    for (int k = 0; k < 4000; ++k) {
        n60_satellite_push(s, in.data(), 512, t);
        n60_satellite_render(s, out.data(), 512, t + 0.001);
        t += 512.0 / 192000.0;
    }
    gArmed = false;
    CHECK(gAllocs.load() == 0, "anchored path allocated %ld times", gAllocs.load());
    n60_satellite_destroy(s);
}

}  // namespace

int main() {
    testProbe();
    testEstimate();
    testAnchoredAlloc();
    testSimulated();
    if (failures == 0) std::printf("clock offset: all passed\n");
    return failures == 0 ? 0 : 1;
}
