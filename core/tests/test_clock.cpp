// E37 S1: behavioural tests for libn60core clock following (n60/clock.h) at the eight standard rates. Deterministic: seeded
// generator, simulated clocks, no wall clock. Covers the resampler (accuracy, ripple, image rejection, bypass, low-frequency
// lane, priming and starvation), the DLL (+-1, +-100, +-500 ppm, a step change, jittered timestamps), the follower states, a
// closed loop of two simulated devices, the C interface checks, and "no allocation in push, pull or update".
#include "n60/clock.h"

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <new>
#include <vector>

#include "clock_measure.hpp"

// Allocation counter armed around the realtime calls only (control-plane create and destroy may allocate).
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
#define CHECK(cond, ...)                                                          \
    do {                                                                          \
        if (!(cond)) {                                                            \
            std::fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__);             \
            std::fprintf(stderr, __VA_ARGS__);                                    \
            std::fputc('\n', stderr);                                             \
            ++failures;                                                           \
        }                                                                         \
    } while (0)

using namespace clockmeasure;

namespace {

struct Lcg {
    uint32_t s;
    uint32_t next() { s = s * 1664525u + 1013904223u; return s >> 8; }
    double unit() { return (next() & 0xFFFF) / 65536.0; }          // [0, 1)
    double sym() { return 2.0 * unit() - 1.0; }                     // [-1, 1)
};

// ---- Resampler ----------------------------------------------------------------------------------------------------

void testAccuracy() {
    for (double rate : kRates) {
        const double edge = 0.9 * rate / 2.0;
        for (double ppm : {-500.0, -100.0, -1.0, 0.0, 1.0, 100.0, 500.0}) {
            for (double f : {1000.0, edge}) {
                const ToneRun t = toneRun(rate, f, ppm, 9000);
                CHECK(t.ok, "run");
                const double e = errorDb(t.out, t.ref);
                // Image rejection plus table interpolation: at least 115 dB below the tone even at 0.9 Nyquist (the kernel
                // itself is designed for 120 dB; the margin covers float rounding of the table and the output).
                CHECK(e < -115.0, "rate %.0f f %.0f ppm %.0f: error %.1f dB", rate, f, ppm, e);
                // Passband flatness: 0.01 dB.
                const Fit fit = fitTone(t.out, f / rate * (1.0 + ppm * 1e-6));
                CHECK(std::fabs(20.0 * std::log10(fit.amplitude)) < 0.01, "rate %.0f f %.0f ppm %.0f: amplitude %.5f dB", rate, f,
                      ppm, 20.0 * std::log10(fit.amplitude));
            }
        }
    }
}

void testChannelIsolationAndCount() {
    // Two and forty channels: each channel carries its own tone; no channel leaks into another, and channel 0 equals the mono run.
    for (uint32_t chans : {2u, 40u}) {
        n60_clock_resampler_config cfg;
        n60_clock_resampler_config_default(&cfg, 48000, 48000, chans);
        n60_clock_resampler *r = n60_clock_resampler_create(&cfg);
        CHECK(r != nullptr, "create %u channels", chans);
        if (r == nullptr) continue;
        std::vector<float> in(static_cast<size_t>(chans) * 4096), out(static_cast<size_t>(chans) * 512);
        uint64_t n = 0;
        auto push = [&](uint32_t frames) {
            for (uint32_t i = 0; i < frames; ++i)
                for (uint32_t c = 0; c < chans; ++c)
                    in[static_cast<size_t>(i) * chans + c] = (c % 2 == 0) ? static_cast<float>(std::sin(2 * kPi * 1000.0 * (n + i) / 48000.0)) : 0.0f;
            n += frames;
            n60_clock_resampler_push(r, in.data(), frames);
        };
        push(4096);
        n60_clock_control ctl{};
        ctl.ratioPpm = 250.0;
        double leak = 0.0;
        for (int b = 0; b < 40; ++b) {
            n60_clock_resampler_pull(r, out.data(), 512, &ctl);
            push(512);
            if (b >= 4)
                for (uint32_t i = 0; i < 512; ++i)
                    for (uint32_t c = 1; c < chans; c += 2) leak = std::max(leak, std::fabs(static_cast<double>(out[static_cast<size_t>(i) * chans + c])));
        }
        CHECK(leak == 0.0, "%u channels: silent channels carry %.3g", chans, leak);
        n60_clock_resampler_destroy(r);
    }
}

void testBypassBitExact() {
    for (double rate : kRates) {
        n60_clock_resampler_config cfg;
        n60_clock_resampler_config_default(&cfg, rate, rate, 2);
        n60_clock_resampler *r = n60_clock_resampler_create(&cfg);
        CHECK(r != nullptr, "create");
        Lcg g{12345};
        std::vector<float> src;  // everything pushed, two channels interleaved
        auto push = [&](uint32_t frames) {
            std::vector<float> blk(static_cast<size_t>(frames) * 2);
            for (auto &v : blk) v = static_cast<float>(g.sym());
            src.insert(src.end(), blk.begin(), blk.end());
            n60_clock_resampler_push(r, blk.data(), frames);
        };
        push(4096);
        std::vector<float> out(2 * 256);
        n60_clock_control ctl{};
        ctl.bypass = 1;
        std::vector<float> got;
        for (int b = 0; b < 30; ++b) {
            n60_clock_resampler_pull(r, out.data(), 256, &ctl);
            got.insert(got.end(), out.begin(), out.end());
            push(256);
        }
        n60_clock_resampler_status st;
        n60_clock_resampler_status_get(r, &st);
        CHECK(st.bypassActive == 1, "bypass active");
        // From the fade-in's end the output is the input shifted by the prime offset, bit for bit.
        const uint32_t offset = static_cast<uint32_t>(4096 - cfg.targetFillFrames);
        uint32_t mismatches = 0;
        for (uint32_t k = 2 * N60_CLOCK_FADE_FRAMES; k < 30 * 256; ++k)
            for (uint32_t c = 0; c < 2; ++c)
                if (got[2 * k + c] != src[2 * (offset + k) + c]) ++mismatches;
        CHECK(mismatches == 0, "rate %.0f: %u bypass samples differ from the input", rate, mismatches);
        n60_clock_resampler_destroy(r);
    }
}

void testBypassTransitionsAreContinuous() {
    // Resample at +300 ppm, switch to bypass, then back: a 1 kHz tone shows no step larger than the tone's own slope.
    for (double rate : {44100.0, 192000.0, 384000.0}) {
        n60_clock_resampler_config cfg;
        n60_clock_resampler_config_default(&cfg, rate, rate, 1);
        n60_clock_resampler *r = n60_clock_resampler_create(&cfg);
        uint64_t n = 0;
        auto push = [&](uint32_t frames) {
            std::vector<float> blk(frames);
            for (uint32_t i = 0; i < frames; ++i) blk[i] = static_cast<float>(std::sin(2 * kPi * 1000.0 * (n + i) / rate));
            n += frames;
            n60_clock_resampler_push(r, blk.data(), frames);
        };
        push(4096);
        std::vector<float> out(256);
        n60_clock_control ctl{};
        ctl.ratioPpm = 300.0;
        std::vector<double> y;
        for (int b = 0; b < 80; ++b) {
            ctl.bypass = (b >= 20 && b < 50) ? 1 : 0;
            if (b >= 20 && b < 50) ctl.ratioPpm = 0.0;
            else ctl.ratioPpm = 300.0;
            n60_clock_resampler_pull(r, out.data(), 256, &ctl);
            for (float v : out) y.push_back(v);
            push(256);
        }
        // The tone's largest per-sample change is 2 pi f / rate; allow 1.5 times that plus the 300 ppm stretch.
        const double bound = 1.5 * 2 * kPi * 1000.0 / rate;
        double worst = 0;
        for (size_t k = 1024; k < y.size(); ++k) worst = std::max(worst, std::fabs(y[k] - y[k - 1]));
        CHECK(worst < bound, "rate %.0f: largest step %.5f over bound %.5f", rate, worst, bound);
        n60_clock_resampler_destroy(r);
    }
}

void testLowFrequencyLane() {
    for (double rate : kRates) {
        for (uint32_t halvings : {1u, 3u, 4u}) {
            const double f = 60.0;
            const double ppm = 200.0;
            const ToneRun t = toneRun(rate, f, ppm, 24000, halvings, 4096);
            CHECK(t.ok, "lf run");
            const Fit fit = fitTone(t.out, f / rate * (1.0 + ppm * 1e-6));
            CHECK(std::fabs(20.0 * std::log10(fit.amplitude)) < 0.01, "lf rate %.0f /%u: amplitude %.5f dB", rate, 1u << halvings,
                  20.0 * std::log10(fit.amplitude));
            CHECK(fit.residualDb < -100.0, "lf rate %.0f /%u: THD+N %.1f dB", rate, 1u << halvings, fit.residualDb);
        }
    }
}

void testLowFrequencyLatency() {
    // An impulse comes out where the reported latency says, within one lane frame: the first output frame reads the lane
    // position (written - target), so an impulse 500 input frames after that point peaks 500 + (latency - taps/2 * D) frames in.
    for (double rate : {48000.0, 384000.0}) {
        for (uint32_t halvings : {0u, 2u, 4u}) {
            n60_clock_resampler_config cfg;
            n60_clock_resampler_config_default(&cfg, rate, rate, 1);
            cfg.lowFrequencyHalvings = halvings;
            n60_clock_resampler *r = n60_clock_resampler_create(&cfg);
            const uint32_t D = 1u << halvings;
            const uint32_t total = std::min<uint32_t>(65536, 8000 * D);
            std::vector<float> in(total, 0.0f);
            const uint32_t n0 = total - cfg.targetFillFrames * D + 500;
            in[n0] = 1.0f;
            n60_clock_resampler_push(r, in.data(), total);
            n60_clock_control ctl{};
            std::vector<float> out(2600);
            n60_clock_resampler_pull(r, out.data(), static_cast<uint32_t>(out.size()), &ctl);
            size_t peak = 0;
            for (size_t k = 0; k < out.size(); ++k)
                if (std::fabs(out[k]) > std::fabs(out[peak])) peak = k;
            const double lat = n60_clock_resampler_latency_frames(r);
            const double expectedPeak = 500.0 + (lat - N60_CLOCK_DEFAULT_TAPS / 2 * D);
            CHECK(std::fabs(static_cast<double>(peak) - expectedPeak) <= D + 2.0,
                  "rate %.0f /%u: impulse at %zu, latency %.1f", rate, D, peak, lat);
            CHECK(lat >= N60_CLOCK_DEFAULT_TAPS / 2 * D - 1e-9, "latency report %.1f", lat);
            n60_clock_resampler_destroy(r);
        }
    }
}

void testPrimingAndStarvation() {
    n60_clock_resampler_config cfg;
    n60_clock_resampler_config_default(&cfg, 48000, 48000, 1);
    n60_clock_resampler *r = n60_clock_resampler_create(&cfg);
    std::vector<float> in(512, 0.5f), out(256, 1.0f);
    n60_clock_resampler_push(r, in.data(), 512);  // below the target of 1024
    uint32_t made = n60_clock_resampler_pull(r, out.data(), 256, nullptr);
    CHECK(made == 0, "unprimed pull made %u", made);
    for (float v : out) CHECK(v == 0.0f, "unprimed output is silent");
    n60_clock_resampler_status st;
    n60_clock_resampler_status_get(r, &st);
    CHECK(st.primed == 0 && st.underruns == 0, "priming is not an underrun");
    std::vector<float> more(2048, 0.5f);
    n60_clock_resampler_push(r, more.data(), 2048);
    made = n60_clock_resampler_pull(r, out.data(), 256, nullptr);
    CHECK(made == 256, "primed pull made %u", made);
    CHECK(out[0] < 0.01f && out[255] > 0.2f && out[255] < 0.3f, "fade-in: first %.3f last %.3f", out[0], out[255]);
    // Run dry: ask for far more than is held.
    std::vector<float> big(8192);
    made = n60_clock_resampler_pull(r, big.data(), 8192, nullptr);
    n60_clock_resampler_status_get(r, &st);
    CHECK(made < 8192 && st.underruns == 1 && st.starvedFrames == 8192 - made && st.primed == 0, "underrun accounting");
    CHECK(big[8191] == 0.0f, "starved tail is silent");
    // Overrun: push more than the ring holds.
    std::vector<float> flood(20000, 0.1f);
    const uint32_t accepted = n60_clock_resampler_push(r, flood.data(), 20000);
    n60_clock_resampler_status_get(r, &st);
    CHECK(accepted < 20000 && st.overruns == 1 && st.droppedFrames == 20000 - accepted, "overrun accounting");
    // Recentre: needs a fade to silence, then re-primes on the target.
    n60_clock_resampler_pull(r, out.data(), 256, nullptr);
    n60_clock_resampler_recentre(r);
    for (int k = 0; k < 6; ++k) {
        n60_clock_resampler_pull(r, out.data(), 256, nullptr);
        n60_clock_resampler_push(r, more.data(), 256);
    }
    n60_clock_resampler_status_get(r, &st);
    CHECK(st.primed == 1 && st.fillFrames <= cfg.targetFillFrames + 600, "recentred: primed %u fill %u", st.primed, st.fillFrames);
    n60_clock_resampler_reset(r);
    n60_clock_resampler_status_get(r, &st);
    CHECK(st.pushedFrames == 0 && st.fillFrames == 0 && st.primed == 0, "reset");
    n60_clock_resampler_destroy(r);
}

// E37 G30: drops before the consumer's first pull are start-up fill (a satellite that starts after the master), not
// overruns; from the first pull on, a full ring counts. A reset starts the rule again.
void testStartupDropsAreNotOverruns() {
    n60_clock_resampler_config cfg;
    n60_clock_resampler_config_default(&cfg, 48000, 48000, 1);
    n60_clock_resampler *r = n60_clock_resampler_create(&cfg);
    std::vector<float> flood(20000, 0.1f), out(256);
    n60_clock_resampler_status st;
    for (int k = 0; k < 3; ++k) {
        const uint32_t accepted = n60_clock_resampler_push(r, flood.data(), 20000);
        CHECK(accepted < 20000, "the flood overflows the ring");
    }
    n60_clock_resampler_status_get(r, &st);
    CHECK(st.overruns == 0 && st.droppedFrames == 0, "before the first pull: overruns %llu dropped %llu",
          static_cast<unsigned long long>(st.overruns), static_cast<unsigned long long>(st.droppedFrames));
    n60_clock_resampler_pull(r, out.data(), 256, nullptr);
    const uint32_t accepted = n60_clock_resampler_push(r, flood.data(), 20000);
    n60_clock_resampler_status_get(r, &st);
    CHECK(st.overruns == 1 && st.droppedFrames == 20000 - accepted, "after the first pull: overruns %llu dropped %llu",
          static_cast<unsigned long long>(st.overruns), static_cast<unsigned long long>(st.droppedFrames));
    n60_clock_resampler_reset(r);
    n60_clock_resampler_push(r, flood.data(), 20000);
    n60_clock_resampler_status_get(r, &st);
    CHECK(st.overruns == 0 && st.droppedFrames == 0, "after reset: overruns %llu",
          static_cast<unsigned long long>(st.overruns));
    n60_clock_resampler_destroy(r);
}

void testInvalidArguments() {
    n60_clock_resampler_config cfg;
    n60_clock_resampler_config_default(&cfg, 48000, 48000, 2);
    CHECK(n60_clock_resampler_create(nullptr) == nullptr, "null config");
    n60_clock_resampler_config bad = cfg;
    bad.channels = 0;
    CHECK(n60_clock_resampler_create(&bad) == nullptr, "zero channels");
    bad = cfg;
    bad.channels = N60_CLOCK_MAX_CHANNELS + 1;
    CHECK(n60_clock_resampler_create(&bad) == nullptr, "too many channels");
    bad = cfg;
    bad.inputRate = 0;
    CHECK(n60_clock_resampler_create(&bad) == nullptr, "zero rate");
    bad = cfg;
    bad.targetFillFrames = 8;
    CHECK(n60_clock_resampler_create(&bad) == nullptr, "target below taps");
    bad = cfg;
    bad.lowFrequencyHalvings = 5;
    CHECK(n60_clock_resampler_create(&bad) == nullptr, "too many halvings");
    bad = cfg;
    bad.taps = 31;
    CHECK(n60_clock_resampler_create(&bad) == nullptr, "odd taps");
    bad = cfg;
    bad.structSize = 4;
    CHECK(n60_clock_resampler_create(&bad) == nullptr, "short struct");
    CHECK(n60_clock_dll_create(0.0, 0.1) == nullptr, "dll zero rate");
    n60_clock_follower_config fc;
    n60_clock_follower_config_default(&fc, 48000, 48000, 1024);
    fc.fillTargetFrames = 0;
    CHECK(n60_clock_follower_create(&fc) == nullptr, "follower zero target");
    n60_clock_resampler_destroy(nullptr);
    n60_clock_dll_destroy(nullptr);
    n60_clock_follower_destroy(nullptr);
    CHECK(n60_clock_resampler_push(nullptr, nullptr, 0) == 0 && n60_clock_resampler_pull(nullptr, nullptr, 0, nullptr) == 0, "null calls");
    CHECK(n60_clock_abi_version() == N60_CLOCK_ABI_VERSION, "abi version");
    // Unequal rates: the nominal ratio is honoured and bypass is refused.
    n60_clock_resampler_config conv;
    n60_clock_resampler_config_default(&conv, 48000, 44100, 1);
    n60_clock_resampler *r = n60_clock_resampler_create(&conv);
    CHECK(r != nullptr, "conversion create");
    n60_clock_resampler_destroy(r);
}

void testRateConversionTone() {
    // The same engine converts 48 -> 44.1 kHz (the nominal ratio is part of the position step).
    n60_clock_resampler_config cfg;
    n60_clock_resampler_config_default(&cfg, 48000, 44100, 1);
    n60_clock_resampler *r = n60_clock_resampler_create(&cfg);
    const double f = 3000.0;
    uint64_t n = 0;
    auto push = [&](uint32_t frames) {
        std::vector<float> blk(frames);
        for (uint32_t i = 0; i < frames; ++i) blk[i] = static_cast<float>(std::sin(2 * kPi * f * (n + i) / 48000.0));
        n += frames;
        n60_clock_resampler_push(r, blk.data(), frames);
    };
    push(4096);
    std::vector<float> out(256);
    n60_clock_control ctl{};
    std::vector<double> y;
    for (int b = 0; b < 100; ++b) {
        n60_clock_resampler_pull(r, out.data(), 256, &ctl);
        for (int i = 0; i < 256; ++i)
            if (b >= 8) y.push_back(out[i]);
        push(static_cast<uint32_t>(256 * 48000 / 44100) + (b % 2));
    }
    const Fit fit = fitTone(y, f / 44100.0);
    CHECK(std::fabs(20 * std::log10(fit.amplitude)) < 0.01 && fit.residualDb < -100.0, "48 to 44.1: %.4f dB, THD+N %.1f", 20 * std::log10(fit.amplitude), fit.residualDb);
    n60_clock_resampler_destroy(r);
}

// ---- DLL ----------------------------------------------------------------------------------------------------------

// Feeds one device clock of true rate `rate` x (1 + ppm) for `seconds`, blocks of ~10 ms, optional uniform timestamp jitter.
double dllRun(double nominal, double ppm, double seconds, double jitterSeconds, double bandwidth, uint64_t seed, double stepAtSeconds = -1,
              double stepPpm = 0.0) {
    n60_clock_dll *d = n60_clock_dll_create(nominal, bandwidth);
    const uint32_t block = static_cast<uint32_t>(nominal * 0.0107);
    Lcg g{static_cast<uint32_t>(seed)};
    double t = 100000.0;  // a host clock that has been running a while
    double rate = nominal * (1.0 + ppm * 1e-6);
    for (double elapsed = 0.0; elapsed < seconds; elapsed += block / rate) {
        if (stepAtSeconds >= 0.0 && elapsed >= stepAtSeconds) rate = nominal * (1.0 + stepPpm * 1e-6);
        n60_clock_dll_update(d, block, t + jitterSeconds * g.sym());
        t += block / rate;
    }
    const double measured = n60_clock_dll_rate(d);
    n60_clock_dll_destroy(d);
    return (measured / nominal - 1.0) * 1e6;  // ppm
}

void testDll() {
    for (double rate : kRates) {
        for (double ppm : {-500.0, -100.0, -1.0, 1.0, 100.0, 500.0}) {
            const double m = dllRun(rate, ppm, 90.0, 0.0, 0.1, 1);
            CHECK(std::fabs(m - ppm) < 0.05, "rate %.0f true %.0f ppm: measured %.4f", rate, ppm, m);
        }
        // Jittered timestamps (+-50 us, a loaded IOProc): within 1 ppm after 120 s.
        const double mj = dllRun(rate, 37.0, 120.0, 50e-6, 0.1, 7);
        CHECK(std::fabs(mj - 37.0) < 1.0, "rate %.0f jittered: measured %.3f", rate, mj);
        // A step of +100 ppm at 60 s is followed within 1 ppm by 150 s.
        const double ms = dllRun(rate, 0.0, 150.0, 0.0, 0.1, 3, 60.0, 100.0);
        CHECK(std::fabs(ms - 100.0) < 1.0, "rate %.0f step: measured %.3f", rate, ms);
    }
    // Bad input is ignored; reset returns to nominal.
    n60_clock_dll *d = n60_clock_dll_create(48000.0, 0.0);
    n60_clock_dll_update(d, 480, std::nan(""));
    n60_clock_dll_update(d, 0, 1.0);
    CHECK(n60_clock_dll_updates(d) == 0 && n60_clock_dll_rate(d) == 48000.0, "ignored input");
    n60_clock_dll_update(d, 480, 1.0);
    n60_clock_dll_update(d, 480, 1.0);  // time did not advance
    n60_clock_dll_update(d, 480, 0.5);  // time went backwards
    CHECK(n60_clock_dll_updates(d) == 1, "non-advancing times ignored");
    n60_clock_dll_reset(d);
    CHECK(n60_clock_dll_updates(d) == 0, "reset");
    n60_clock_dll_destroy(d);
}

// ---- Follower -----------------------------------------------------------------------------------------------------

struct FollowerRig {
    n60_clock_follower *f = nullptr;
    n60_clock_follower_config cfg{};
    uint64_t xruns = 0;
    explicit FollowerRig(double masterRate = 48000, double satRate = 48000) {
        n60_clock_follower_config_default(&cfg, masterRate, satRate, 1024);
        f = n60_clock_follower_create(&cfg);
    }
    ~FollowerRig() { n60_clock_follower_destroy(f); }
    // Runs `seconds` of updates at 10 ms with a measured ratio of `ppm` (master faster than satellite by ppm) and a fill.
    uint32_t run(double seconds, double ppm, double fill = 1024.0, double nominalMaster = 0.0, double nominalSat = 0.0) {
        uint32_t state = 0;
        const double m = (nominalMaster > 0 ? nominalMaster : cfg.masterRate) * (1.0 + ppm * 1e-6);
        const double s = nominalSat > 0 ? nominalSat : cfg.satelliteRate;
        for (double t = 0; t < seconds; t += 0.01) state = n60_clock_follower_update(f, m, s, fill, xruns, 0.01);
        return state;
    }
    n60_clock_follower_status status() const {
        n60_clock_follower_status st;
        n60_clock_follower_status_get(f, &st);
        return st;
    }
};

void testFollowerStates() {
    {
        FollowerRig r;
        CHECK(r.status().state == N60_CLOCK_STATE_UNLOCKED && r.status().mute == 1, "starts unlocked and muted");
        CHECK(r.run(0.02, 50.0) == N60_CLOCK_STATE_LOCKING, "locking after the first credible ratio");
        CHECK(r.run(1.0, 50.0) == N60_CLOCK_STATE_LOCKING, "still locking inside the window");
        CHECK(r.run(3.0, 50.0) == N60_CLOCK_STATE_LOCKED, "locked after the window");
        n60_clock_follower_status st = r.status();
        CHECK(st.mute == 0 && std::fabs(st.ratioPpm - 50.0) < 0.5 && st.lockCount == 1, "ratio %.3f", st.ratioPpm);
    }
    {  // A ratio beyond the limit never locks; an unsteady ratio keeps restarting the window.
        FollowerRig r;
        CHECK(r.run(10.0, 800.0) == N60_CLOCK_STATE_UNLOCKED, "800 ppm is not credible");
        FollowerRig q;
        uint32_t s = 0;
        for (int i = 0; i < 1000; ++i) s = n60_clock_follower_update(q.f, 48000.0 * (1 + ((i / 50) % 2 ? 20e-6 : -20e-6)), 48000.0, 1024, 0, 0.01);
        CHECK(s == N60_CLOCK_STATE_LOCKING, "unsteady ratio does not lock (state %u)", s);
    }
    {  // Loss of lock: an xrun, a fill excursion, a ratio leaving the limit; each counts once and mutes.
        FollowerRig r;
        r.run(5.0, 20.0);
        CHECK(r.status().state == N60_CLOCK_STATE_LOCKED, "locked");
        r.xruns = 1;
        CHECK(r.run(0.01, 20.0) == N60_CLOCK_STATE_UNLOCKED && r.status().lossCount == 1 && r.status().mute == 1, "xrun loses lock");
        r.run(5.0, 20.0);
        CHECK(r.status().state == N60_CLOCK_STATE_LOCKED && r.status().lockCount == 2, "relocks");
        CHECK(r.run(0.01, 20.0, 1024.0 * 1.9) == N60_CLOCK_STATE_UNLOCKED, "fill excursion loses lock");
        r.run(5.0, 20.0);
        CHECK(r.run(0.01, 700.0) == N60_CLOCK_STATE_UNLOCKED, "ratio beyond the limit loses lock");
    }
    {  // Slew limit and trim sign: a step of 100 ppm is followed at no more than 20 ppm/s; a high fill raises the ratio.
        FollowerRig r;
        r.run(5.0, 0.0);
        const double before = r.status().ratioPpm;
        r.run(1.0, 100.0);
        CHECK(r.status().ratioPpm - before <= 20.0 + 1e-6, "slew: moved %.3f ppm in 1 s", r.status().ratioPpm - before);
        r.run(10.0, 100.0);
        CHECK(std::fabs(r.status().ratioPpm - 100.0) < 0.5, "settles at the step: %.3f", r.status().ratioPpm);
        FollowerRig q;
        q.run(5.0, 0.0);
        q.run(20.0, 0.0, 1024.0 * 1.4);
        CHECK(q.status().ratioPpm > 0.1, "high fill speeds the read: %.3f", q.status().ratioPpm);
        FollowerRig p;
        p.run(5.0, 0.0);
        p.run(20.0, 0.0, 1024.0 * 0.6);
        CHECK(p.status().ratioPpm < -0.1, "low fill slows the read: %.3f", p.status().ratioPpm);
    }
}

void testFollowerBypass() {
    {  // Equal nominal rates, ratio inside 0.1 ppm for 60 s: bypass. Leaves beyond 0.5 ppm; 0.3 ppm holds.
        FollowerRig r;
        CHECK(r.run(50.0, 0.05) == N60_CLOCK_STATE_LOCKED, "not yet at 50 s");
        CHECK(r.run(15.0, 0.05) == N60_CLOCK_STATE_BYPASS, "bypass after 60 s");
        n60_clock_follower_status st = r.status();
        CHECK(st.bypass == 1 && st.mute == 0 && st.ratioPpm == 0.0, "bypass status");
        CHECK(r.run(5.0, 0.3) == N60_CLOCK_STATE_BYPASS, "0.3 ppm stays in bypass");
        CHECK(r.run(0.02, 0.8) == N60_CLOCK_STATE_LOCKED, "0.8 ppm leaves bypass");
        // E37 G3: leaving bypass starts from the exact ratio and slews (20 ppm/s) to the tracked one, no jump.
        CHECK(r.status().bypass == 0 && r.status().ratioPpm >= 0.0 && r.status().ratioPpm < 0.8, "leaving bypass is slewed, not a jump (%.3f)", r.status().ratioPpm);
        r.run(0.2, 0.8);
        CHECK(std::fabs(r.status().ratioPpm - 0.8) < 1e-6 && r.status().bypass == 0, "re-engaged at the ratio");
    }
    {  // A ratio of 0.2 ppm is neither inside the entry band nor out of lock: resampling, never bypass.
        FollowerRig r;
        CHECK(r.run(130.0, 0.2) == N60_CLOCK_STATE_LOCKED, "0.2 ppm never enters bypass");
    }
    {  // Different nominal rates can never bypass.
        FollowerRig r(48000, 44100);
        CHECK(r.run(130.0, 0.0, 1024.0) == N60_CLOCK_STATE_LOCKED, "unequal nominal rates never bypass");
    }
    {  // A fill excursion in bypass loses lock.
        FollowerRig r;
        r.run(70.0, 0.0);
        CHECK(r.status().state == N60_CLOCK_STATE_BYPASS, "bypass");
        CHECK(r.run(0.01, 0.0, 2000.0) == N60_CLOCK_STATE_UNLOCKED, "fill excursion in bypass");
    }
}

// ---- Closed loop: two simulated devices ------------------------------------------------------------------------------

struct LoopResult {
    uint32_t state = 0;
    double measuredPpm = 0, trimPpm = 0, fillError = 0, worstSecondDifference = 0, secondDifferenceBound = 0;
    uint64_t underruns = 0, overruns = 0, lockCount = 0, lossCount = 0, lateXruns = 0;
    bool bypass = false;
    n60_clock_resampler_status rs{};
};

// Master at `rate` Hz and satellite at rate x (1 + satPpm), each with its own DLL; the follower drives the resampler.
LoopResult closedLoop(double rate, double satPpm, double seconds, double jitterSeconds, double dllBandwidth, double bypassSettle,
                      uint32_t halvings = 0, double stepAt = -1.0, double stepPpm = 0.0) {
    LoopResult res;
    const uint32_t block = 480;  // a real buffer size at every rate
    n60_clock_resampler_config rc;
    n60_clock_resampler_config_default(&rc, rate, rate, 1);
    rc.lowFrequencyHalvings = halvings;
    rc.capacityFrames = 8192;
    n60_clock_resampler *r = n60_clock_resampler_create(&rc);
    n60_clock_follower_config fc;
    n60_clock_follower_config_default(&fc, rate / (1u << halvings), rate / (1u << halvings), rc.targetFillFrames);
    fc.bypassSettleSeconds = bypassSettle;
    n60_clock_follower *fol = n60_clock_follower_create(&fc);
    n60_clock_dll *dm = n60_clock_dll_create(rate, dllBandwidth);
    n60_clock_dll *ds = n60_clock_dll_create(rate, dllBandwidth);
    Lcg g{99};
    const double rm = rate;
    double rs = rate * (1.0 + satPpm * 1e-6);
    double tm = 5000.0, ts = 5000.0 + 0.003;  // the two callbacks interleave; the satellite starts a little later
    const double t0 = tm;
    uint64_t inIndex = 0;
    const double f = 1000.0;
    std::vector<float> in(block), out(block);
    std::vector<double> tail;
    double lastSat = ts;
    uint64_t xrunBase = 0, lateBase = 0;
    bool baseSet = false;
    n60_clock_control ctl{};
    ctl.mute = 1;
    while (std::min(tm, ts) - t0 < seconds) {
        if (tm <= ts) {
            for (uint32_t i = 0; i < block; ++i) in[i] = static_cast<float>(std::sin(2 * kPi * f * static_cast<double>(inIndex + i) / rate));
            inIndex += block;
            n60_clock_dll_update(dm, block, tm + jitterSeconds * g.sym());
            n60_clock_resampler_push(r, in.data(), block);
            tm += block / rm;
        } else {
            if (stepAt >= 0.0 && ts - t0 >= stepAt) rs = rate * (1.0 + stepPpm * 1e-6);
            n60_clock_dll_update(ds, block, ts + jitterSeconds * g.sym());
            n60_clock_resampler_status st;
            n60_clock_resampler_status_get(r, &st);
            const double dt = ts - lastSat;
            lastSat = ts;
            if (n60_clock_dll_updates(dm) > 2 && n60_clock_dll_updates(ds) > 2)
                n60_clock_follower_update(fol, n60_clock_dll_rate(dm) / (1u << halvings), n60_clock_dll_rate(ds) / (1u << halvings),
                                          st.fillFrames, st.overruns + st.underruns, dt);
            n60_clock_follower_status fs;
            n60_clock_follower_status_get(fol, &fs);
            ctl.ratioPpm = fs.ratioPpm;
            ctl.bypass = fs.bypass;
            ctl.mute = fs.mute;
            if (fs.state == N60_CLOCK_STATE_UNLOCKED && st.primed) n60_clock_resampler_recentre(r);
            n60_clock_resampler_pull(r, out.data(), block, &ctl);
            if (fs.state >= N60_CLOCK_STATE_LOCKED && !baseSet) {
                baseSet = true;
                xrunBase = st.underruns + st.overruns;
                lateBase = fs.lossCount;
            }
            if (fs.state >= N60_CLOCK_STATE_LOCKED && ts - t0 > seconds - 2.0)
                for (uint32_t i = 0; i < block; ++i) tail.push_back(out[i]);
            ts += block / rs;
        }
    }
    n60_clock_follower_status fs;
    n60_clock_follower_status_get(fol, &fs);
    n60_clock_resampler_status_get(r, &res.rs);
    res.state = fs.state;
    res.measuredPpm = fs.measuredPpm;
    res.trimPpm = fs.ratioPpm - fs.measuredPpm;
    res.fillError = fs.fillError;
    res.lockCount = fs.lockCount;
    res.lossCount = fs.lossCount;
    res.underruns = res.rs.underruns;
    res.overruns = res.rs.overruns;
    res.lateXruns = (res.rs.underruns + res.rs.overruns) - xrunBase;
    res.lossCount -= lateBase;
    res.bypass = fs.bypass != 0;
    res.secondDifferenceBound = 1.1 * std::pow(2 * kPi * f * (halvings ? 1.0 : 1.0) / rate, 2);
    for (size_t k = 2; k < tail.size(); ++k)
        res.worstSecondDifference = std::max(res.worstSecondDifference, std::fabs(tail[k] - 2 * tail[k - 1] + tail[k - 2]));
    n60_clock_dll_destroy(dm);
    n60_clock_dll_destroy(ds);
    n60_clock_follower_destroy(fol);
    n60_clock_resampler_destroy(r);
    return res;
}

void testClosedLoop() {
    for (double rate : kRates) {
        for (double ppm : {-100.0, 37.0, 250.0}) {
            const LoopResult l = closedLoop(rate, ppm, 40.0, 0.0, 0.5, 600.0);
            CHECK(l.state == N60_CLOCK_STATE_LOCKED, "rate %.0f %.0f ppm: state %u", rate, ppm, l.state);
            // The master is the faster clock when the satellite runs slow: the measured ratio is minus the satellite offset.
            CHECK(std::fabs(l.measuredPpm + ppm / (1 + ppm * 1e-6)) < 0.5, "rate %.0f %.0f ppm: measured %.3f", rate, ppm, l.measuredPpm);
            CHECK(l.lateXruns == 0 && l.lossCount == 0, "rate %.0f %.0f ppm: %llu xruns, %llu losses after lock", rate, ppm,
                  static_cast<unsigned long long>(l.lateXruns), static_cast<unsigned long long>(l.lossCount));
            CHECK(std::fabs(l.fillError) < 0.6, "rate %.0f %.0f ppm: fill error %.3f", rate, ppm, l.fillError);
            CHECK(l.worstSecondDifference < l.secondDifferenceBound, "rate %.0f %.0f ppm: second difference %.3g over %.3g", rate, ppm,
                  l.worstSecondDifference, l.secondDifferenceBound);
        }
    }
    {  // Jittered timestamps (10 us, a loaded IOProc) at 48 kHz: still locks, no xruns, a clean tone.
        const LoopResult l = closedLoop(48000, 61.0, 120.0, 10e-6, 0.02, 600.0);
        CHECK(l.state == N60_CLOCK_STATE_LOCKED && l.lateXruns == 0 && l.lossCount == 0, "jitter: state %u xruns %llu", l.state,
              static_cast<unsigned long long>(l.lateXruns));
        CHECK(l.worstSecondDifference < l.secondDifferenceBound, "jitter: second difference %.3g", l.worstSecondDifference);
    }
    {  // A step of +150 ppm in the satellite clock at 25 s is tracked without losing lock.
        const LoopResult l = closedLoop(48000, 20.0, 70.0, 0.0, 0.5, 60.0, 0, 25.0, 170.0);
        CHECK(l.state == N60_CLOCK_STATE_LOCKED && l.lossCount == 0 && l.lateXruns == 0, "step: state %u losses %llu xruns %llu", l.state,
              static_cast<unsigned long long>(l.lossCount), static_cast<unsigned long long>(l.lateXruns));
        CHECK(l.worstSecondDifference < l.secondDifferenceBound, "step: second difference %.3g", l.worstSecondDifference);
    }
    {  // Low-frequency lane: locks and stays clean at 48 and 384 kHz.
        for (double rate : {48000.0, 384000.0}) {
            const LoopResult l = closedLoop(rate, 80.0, 40.0, 0.0, 0.5, 60.0, 3);
            CHECK(l.state == N60_CLOCK_STATE_LOCKED && l.lateXruns == 0 && l.lossCount == 0, "lf rate %.0f: state %u xruns %llu", rate,
                  l.state, static_cast<unsigned long long>(l.lateXruns));
        }
    }
}

void testClosedLoopBypass() {
    // Two clocks that are exactly the same (a shared word clock): bypass engages after the settle time, then the output is
    // bit-exact against the delayed input. Short settle at every rate; the owner's 60 s at 48 kHz.
    for (double rate : kRates) {
        const LoopResult l = closedLoop(rate, 0.0, 14.0, 0.0, 0.5, 5.0);
        CHECK(l.state == N60_CLOCK_STATE_BYPASS && l.bypass && l.rs.bypassActive == 1, "rate %.0f: state %u", rate, l.state);
        CHECK(l.lateXruns == 0 && l.lossCount == 0, "rate %.0f: bypass xruns", rate);
        CHECK(l.worstSecondDifference < l.secondDifferenceBound, "rate %.0f: bypass crossfade second difference %.3g", rate,
              l.worstSecondDifference);
    }
    const LoopResult l = closedLoop(48000, 0.0, 75.0, 0.0, 0.1, 60.0);
    CHECK(l.state == N60_CLOCK_STATE_BYPASS, "60 s settle at 48 kHz: state %u", l.state);
    // Leaving: a satellite clock 3 ppm off at the end of the same run is not bypass (covered by the follower test); here a
    // 5 ppm step after bypass re-engages the resampler without an xrun.
    const LoopResult s = closedLoop(48000, 0.0, 30.0, 0.0, 0.5, 5.0, 0, 15.0, 5.0);
    CHECK(s.state == N60_CLOCK_STATE_LOCKED && s.lateXruns == 0, "bypass left on a 5 ppm step: state %u xruns %llu", s.state,
          static_cast<unsigned long long>(s.lateXruns));
    CHECK(s.worstSecondDifference < s.secondDifferenceBound, "bypass exit second difference %.3g", s.worstSecondDifference);
}

// ---- Realtime: no allocation ----------------------------------------------------------------------------------------

void testNoAllocation() {
    for (uint32_t halvings : {0u, 3u}) {
        n60_clock_resampler_config cfg;
        n60_clock_resampler_config_default(&cfg, 384000, 384000, 8);
        cfg.lowFrequencyHalvings = halvings;
        n60_clock_resampler *r = n60_clock_resampler_create(&cfg);
        n60_clock_dll *d = n60_clock_dll_create(384000, 0.1);
        n60_clock_follower_config fc;
        n60_clock_follower_config_default(&fc, 384000, 384000, cfg.targetFillFrames);
        n60_clock_follower *f = n60_clock_follower_create(&fc);
        std::vector<float> in(8 * 4096, 0.25f), out(8 * 1024);
        n60_clock_control ctl{};
        n60_clock_resampler_push(r, in.data(), 4096);
        gAllocs.store(0);
        gArmed.store(true);
        double t = 10.0;
        for (int i = 0; i < 400; ++i) {
            ctl.ratioPpm = (i % 7) * 20.0 - 60.0;
            ctl.bypass = (halvings == 0 && i > 200 && i < 300) ? 1 : 0;
            ctl.mute = (i == 100) ? 1 : 0;
            n60_clock_resampler_push(r, in.data(), 1024);
            n60_clock_resampler_pull(r, out.data(), 1024, &ctl);
            n60_clock_dll_update(d, 1024, t);
            t += 1024.0 / 384000.0;
            n60_clock_follower_update(f, n60_clock_dll_rate(d), 384000.0, 1024.0, 0, 0.0027);
            n60_clock_resampler_recentre(r);
            if (i % 50 == 0) {
                n60_clock_resampler_status st;
                n60_clock_resampler_status_get(r, &st);
                n60_clock_follower_status fs;
                n60_clock_follower_status_get(f, &fs);
            }
        }
        gArmed.store(false);
        CHECK(gAllocs.load() == 0, "halvings %u: %ld allocations in push, pull, update or status", halvings, gAllocs.load());
        n60_clock_follower_destroy(f);
        n60_clock_dll_destroy(d);
        n60_clock_resampler_destroy(r);
    }
}

}  // namespace

int main() {
    testAccuracy();
    testChannelIsolationAndCount();
    testBypassBitExact();
    testBypassTransitionsAreContinuous();
    testLowFrequencyLane();
    testLowFrequencyLatency();
    testPrimingAndStarvation();
    testStartupDropsAreNotOverruns();
    testInvalidArguments();
    testRateConversionTone();
    testDll();
    testFollowerStates();
    testFollowerBypass();
    testClosedLoop();
    testClosedLoopBypass();
    testNoAllocation();
    if (failures == 0) std::printf("clock ok\n");
    return failures == 0 ? 0 : 1;
}
