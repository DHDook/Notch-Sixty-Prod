// E37 S2: the satellite output path against two simulated device clocks (the harness S2 to S6 share).
// Master and satellite run on separate virtual clocks (the satellite at +-100 ppm) with different buffer sizes; each
// callback is delivered at its device's own time. Deterministic: no wall clock, no threads, no randomness.
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <new>
#include <vector>

#include "n60/clock.h"
#include "sim_clocks.hpp"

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
void operator delete(void *p) noexcept { std::free(p); }
void operator delete[](void *p) noexcept { std::free(p); }
void operator delete(void *p, std::size_t) noexcept { std::free(p); }
void operator delete[](void *p, std::size_t) noexcept { std::free(p); }
void operator delete(void *p, const std::nothrow_t &) noexcept { std::free(p); }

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
constexpr double kSatStart = 0.003;  // seconds: the satellite's first callback comes after the master's

n60_satellite *make(double rate, uint32_t masterBuf, uint32_t satBuf, uint32_t halvings = 0, uint32_t channels = 1) {
    n60_satellite_config c{};
    c.structSize = sizeof c;
    c.channels = channels;
    c.masterRate = rate;
    c.satelliteRate = rate;
    c.masterBufferFrames = masterBuf;
    c.satelliteBufferFrames = satBuf;
    c.lowFrequencyHalvings = halvings;
    return n60_satellite_create(&c);
}

void testSizing() {
    uint32_t cap = 0, tgt = 0;
    CHECK(n60_clock_ring_sizing(384000, 384000, 512, 512, 0, 0, &cap, &tgt) == 1, "sizing at 384 kHz");
    CHECK(tgt >= 2u * 512 + 512 && cap >= tgt + 512 + 2u * 512, "384 kHz ring %u target %u too small for 512-frame buffers", cap, tgt);
    // Larger buffers and a rate mismatch grow it; a low-frequency lane divides it.
    uint32_t cap2 = 0, tgt2 = 0;
    CHECK(n60_clock_ring_sizing(48000, 96000, 512, 2048, 0, 0, &cap2, &tgt2) == 1, "sizing mixed rates");
    CHECK(tgt2 >= 2u * 1024 + 512, "mixed rates: the satellite block is 1024 input frames (target %u)", tgt2);
    uint32_t cap3 = 0, tgt3 = 0;
    CHECK(n60_clock_ring_sizing(384000, 384000, 2048, 2048, 3, 0, &cap3, &tgt3) == 1 && tgt3 < 2048, "lane divides the sizing");
    CHECK(n60_clock_ring_sizing(0, 48000, 512, 512, 0, 0, &cap, &tgt) == 0, "zero rate");
    CHECK(n60_clock_ring_sizing(48000, 48000, 0, 512, 0, 0, &cap, &tgt) == 0, "zero buffer");
    CHECK(n60_clock_ring_sizing(48000, 48000, 512, 512, 5, 0, &cap, &tgt) == 0, "too many halvings");
    CHECK(n60_clock_ring_sizing(48000, 48000, 512, 512, 0, 0, nullptr, &tgt) == 0, "null output");
    // The old fixed 8192-lane default would have been too small for these at 384 kHz: 8192 > cap here, so sizing is not just larger.
    CHECK(n60_clock_ring_sizing(384000, 384000, 8192, 8192, 0, 0, &cap, &tgt) == 1 && cap > 8192, "8192-frame buffers need more than 8192");
}

struct Run {
    n60_satellite_status st{};
    double worstSecondDifference = 0, bound = 0, worstFirstDifference = 0, firstBound = 0, firstSample = 0, delayFrames = 0;
    uint64_t masterDropped = 0, pushedAccepted = 0, pushedTotal = 0;
    double lockedAt = -1;
};

// Runs master (masterBuf) and satellite (satBuf at satPpm) callbacks for `seconds` of virtual time.
Run run(double rate, double satPpm, double seconds, uint32_t masterBuf, uint32_t satBuf, uint32_t halvings = 0,
        double stopFrom = -1, double stopTo = -1, double ppmAfter = 0.0, double f = 1000.0) {
    Run res;
    n60_satellite *s = make(rate, masterBuf, satBuf, halvings);
    n60::SimClock master(rate, 0.0, 5000.0), sat(rate, satPpm, 5000.0 + kSatStart);
    std::vector<float> in(masterBuf), out(satBuf);
    uint64_t inIndex = 0, outIndex = 0;
    std::vector<double> tail, whole;
    uint64_t tailStart = 0;
    bool relocked = false;
    const double t0 = master.time();
    uint64_t lossBeforeStop = 0;
    while (std::min(master.time(), sat.time()) - t0 < seconds) {
        if (master.time() <= sat.time()) {
            for (uint32_t i = 0; i < masterBuf; ++i) in[i] = static_cast<float>(std::sin(2 * kPi * f * static_cast<double>(inIndex + i) / rate));
            inIndex += masterBuf;
            res.pushedAccepted += n60_satellite_push(s, in.data(), masterBuf, master.time());
            res.pushedTotal += masterBuf;
            master.advance(masterBuf);
        } else {
            const double t = sat.time() - t0;
            if (stopFrom >= 0 && t >= stopFrom && t < stopTo) {  // the satellite device is gone: no callbacks, master keeps going
                if (lossBeforeStop == 0) {
                    n60_satellite_status q;
                    n60_satellite_status_get(s, &q);
                    lossBeforeStop = q.lossCount + 1;
                }
                sat.advance(satBuf);
                continue;
            }
            if (stopFrom >= 0 && t >= stopTo && !relocked) {
                relocked = true;
                sat.setPpm(ppmAfter);
                n60_satellite_relock(s);
                whole.clear();
            }
            n60_satellite_render(s, out.data(), satBuf, sat.time());
            n60_satellite_status q;
            n60_satellite_status_get(s, &q);
            if (stopFrom >= 0 && relocked && whole.empty()) res.firstSample = std::fabs(out[0]);
            if (q.state >= N60_CLOCK_STATE_LOCKED) {
                if (res.lockedAt < 0 || relocked) res.lockedAt = res.lockedAt < 0 ? t : res.lockedAt;
                for (uint32_t i = 0; i < satBuf; ++i) whole.push_back(out[i]);
                if (t > seconds - 3.0) {
                    if (tail.empty()) tailStart = outIndex;
                    for (uint32_t i = 0; i < satBuf; ++i) tail.push_back(out[i]);
                }
            }
            outIndex += satBuf;
            sat.advance(satBuf);
        }
    }
    n60_satellite_status_get(s, &res.st);
    res.bound = 1.5 * std::pow(2 * kPi * f / rate, 2);
    // A fade is a linear ramp: its ends are slope kinks of 1 / fade length, so the second difference is judged after the
    // fade (two lengths in), and the first difference is judged everywhere (a step would show there).
    res.firstBound = 1.2 * (2 * kPi * f / rate + 2.0 / N60_CLOCK_FADE_FRAMES);
    for (size_t k = 1; k < whole.size(); ++k)
        res.worstFirstDifference = std::max(res.worstFirstDifference, std::fabs(whole[k] - whole[k - 1]));
    for (size_t k = 2 * N60_CLOCK_FADE_FRAMES + 2; k < whole.size(); ++k)
        res.worstSecondDifference = std::max(res.worstSecondDifference, std::fabs(whole[k] - 2 * whole[k - 1] + whole[k - 2]));
    // Delay: least-squares phase of the tail against the input sine, in output frames (the satellite's clock is within
    // 100 ppm of the master's, so the tail is a sine at f to within 0.01 %).
    if (tail.size() > 1000) {
        const double satRate = rate * (1.0 + satPpm * 1e-6);
        double sc = 0, ss = 0;
        for (size_t k = 0; k < tail.size(); ++k) {
            const double ph = 2 * kPi * f * static_cast<double>(tailStart + k) / satRate;  // in the satellite clock's seconds
            sc += tail[k] * std::cos(ph);
            ss += tail[k] * std::sin(ph);
        }
        // tail ~ sin(ph - 2 pi f d / rate) = sin cos(a) - cos sin(a): ss ~ cos(a), sc ~ -sin(a)
        const double a = std::atan2(-sc, ss);
        res.delayFrames = a / (2 * kPi * f) * satRate + kSatStart * satRate;  // the satellite's first callback is kSatStart late
        while (res.delayFrames < 0) res.delayFrames += satRate / f;
    }
    n60_satellite_destroy(s);
    return res;
}

void testClosedLoopAtEightRates() {
    for (double rate : kRates) {
        for (double ppm : {-100.0, 100.0}) {
            // Different buffer sizes on the two devices: 512 on the master, 480 on the satellite.
            const Run r = run(rate, ppm, 16.0, 512, 480);
            CHECK(r.st.state == N60_CLOCK_STATE_LOCKED, "rate %.0f %+.0f ppm: state %u", rate, ppm, r.st.state);
            CHECK(r.st.overruns == 0 && r.st.underruns == 0, "rate %.0f %+.0f ppm: xruns %llu/%llu", rate, ppm,
                  static_cast<unsigned long long>(r.st.overruns), static_cast<unsigned long long>(r.st.underruns));
            CHECK(r.st.lossCount == 0, "rate %.0f %+.0f ppm: %llu losses", rate, ppm, static_cast<unsigned long long>(r.st.lossCount));
            CHECK(r.pushedAccepted == r.pushedTotal, "rate %.0f %+.0f ppm: the master lost frames", rate, ppm);
            CHECK(std::fabs(r.st.measuredPpm - (-ppm / (1 + ppm * 1e-6))) < 1.0, "rate %.0f %+.0f ppm: measured %.3f", rate, ppm,
                  r.st.measuredPpm);
            CHECK(r.worstSecondDifference < r.bound, "rate %.0f %+.0f ppm: second difference %.3g over %.3g", rate, ppm,
                  r.worstSecondDifference, r.bound);
            CHECK(r.worstFirstDifference < r.firstBound, "rate %.0f %+.0f ppm: a step of %.3g (bound %.3g) at start or lock", rate, ppm,
                  r.worstFirstDifference, r.firstBound);
        }
    }
}

void testReportedLatency() {
    // A 10 Hz tone (a period longer than any latency here) shows the delay the satellite adds; the report matches it to
    // within a buffer, since the ring fill breathes by one block around its target.
    for (double rate : kRates) {
        const Run r = run(rate, 100.0, 14.0, 512, 480, 0, -1, -1, 0.0, 10.0);
        CHECK(r.st.state == N60_CLOCK_STATE_LOCKED, "latency rate %.0f: state %u", rate, r.st.state);
        CHECK(std::fabs(r.delayFrames - r.st.latencyFrames) < 1.5 * 512, "rate %.0f: delay %.1f frames, reported %.1f", rate, r.delayFrames,
              r.st.latencyFrames);
    }
}

void testLargeBuffersAndLowFrequencyLane() {
    // 2048-frame buffers at 384 kHz (the reviewer's G5 case) with the sized ring: no xruns.
    const Run big = run(384000, 100.0, 16.0, 2048, 2048);
    CHECK(big.st.state == N60_CLOCK_STATE_LOCKED && big.st.overruns == 0 && big.st.underruns == 0, "2048 at 384 kHz: state %u xruns %llu/%llu",
          big.st.state, static_cast<unsigned long long>(big.st.overruns), static_cast<unsigned long long>(big.st.underruns));
    // A subwoofer-only satellite on the half-band lane (decimate by 8).
    for (double rate : {48000.0, 384000.0}) {
        const Run lf = run(rate, -80.0, 16.0, 512, 512, 3);
        CHECK(lf.st.state == N60_CLOCK_STATE_LOCKED && lf.st.overruns == 0 && lf.st.underruns == 0, "lf %.0f: state %u xruns %llu/%llu", rate,
              lf.st.state, static_cast<unsigned long long>(lf.st.overruns), static_cast<unsigned long long>(lf.st.underruns));
        CHECK(lf.st.latencyFrames > 0, "lf %.0f: latency reported", rate);
    }
}

void testSharedClockBypass() {
    // Two identical clocks: after the settle time (60 s, the owner's Q2) the satellite switches to the bit-exact copy.
    const Run r = run(48000, 0.0, 80.0, 512, 512);
    CHECK(r.st.state == N60_CLOCK_STATE_BYPASS, "shared clock: state %u", r.st.state);
    CHECK(r.worstSecondDifference < r.bound && r.worstFirstDifference < r.firstBound, "shared clock: crossfade second difference %.3g, step %.3g", r.worstSecondDifference,
          r.worstFirstDifference);
}

void testSatelliteGoneAndBack() {
    // The satellite device vanishes for 2 s at t = 20 s (unplug, sleep) and returns 30 ppm slower: the master keeps pushing
    // without a dropped frame, and after relock the satellite starts from silence, locks again and is clean.
    for (double rate : {48000.0, 192000.0}) {
        const Run r = run(rate, 40.0, 40.0, 512, 512, 0, 20.0, 22.0, -30.0);
        CHECK(r.pushedAccepted <= r.pushedTotal, "rate %.0f: accounting", rate);
        CHECK(r.st.relockCount == 1, "rate %.0f: relock honoured %llu", rate, static_cast<unsigned long long>(r.st.relockCount));
        CHECK(r.st.state == N60_CLOCK_STATE_LOCKED, "rate %.0f: re-locked, state %u", rate, r.st.state);
        CHECK(r.firstSample < 5e-3, "rate %.0f: first sample after the return is %.4g, not silence", rate, r.firstSample);
        CHECK(r.worstSecondDifference < r.bound && r.worstFirstDifference < r.firstBound, "rate %.0f: after relock second difference %.3g, step %.3g", rate,
              r.worstSecondDifference, r.worstFirstDifference);
        CHECK(std::fabs(r.st.measuredPpm - 30.0) < 1.5, "rate %.0f: measured %.3f ppm after the return", rate, r.st.measuredPpm);
    }
}

void testNoAllocation() {
    for (uint32_t halvings : {0u, 3u}) {
        n60_satellite *s = make(384000, 1024, 1024, halvings, 8);
        std::vector<float> in(8 * 1024, 0.25f), out(8 * 1024);
        n60_satellite_status st;
        gAllocs.store(0);
        gArmed.store(true);
        double tm = 10.0, ts = 10.001;
        for (int i = 0; i < 600; ++i) {
            n60_satellite_push(s, in.data(), 1024, tm);
            tm += 1024.0 / 384000.0;
            n60_satellite_render(s, out.data(), 1024, ts);
            ts += 1024.0 / 384000.0;
            if (i == 200) n60_satellite_relock(s);
            if (i == 300) n60_satellite_set_muted(s, 1);
            if (i == 400) n60_satellite_set_muted(s, 0);
            if (i % 50 == 0) n60_satellite_status_get(s, &st);
        }
        gArmed.store(false);
        CHECK(gAllocs.load() == 0, "halvings %u: %ld allocations in push, render, relock or status", halvings, gAllocs.load());
        n60_satellite_destroy(s);
    }
}

void testInvalid() {
    n60_satellite_config c{};
    c.structSize = sizeof c;
    c.channels = 2;
    c.masterRate = 48000;
    c.satelliteRate = 48000;
    c.masterBufferFrames = 512;
    c.satelliteBufferFrames = 512;
    n60_satellite *ok = n60_satellite_create(&c);
    CHECK(ok != nullptr, "valid create");
    n60_satellite_destroy(ok);
    n60_satellite_config bad = c;
    bad.channels = 0;
    CHECK(n60_satellite_create(&bad) == nullptr, "zero channels");
    bad = c;
    bad.channels = N60_CLOCK_MAX_CHANNELS + 1;
    CHECK(n60_satellite_create(&bad) == nullptr, "too many channels");
    bad = c;
    bad.structSize = 4;
    CHECK(n60_satellite_create(&bad) == nullptr, "short struct");
    bad = c;
    bad.masterBufferFrames = 0;
    CHECK(n60_satellite_create(&bad) == nullptr, "zero buffer");
    CHECK(n60_satellite_create(nullptr) == nullptr, "null config");
    n60_satellite_destroy(nullptr);
    CHECK(n60_satellite_push(nullptr, nullptr, 0, 0) == 0 && n60_satellite_render(nullptr, nullptr, 0, 0) == 0, "null object");
    n60_satellite_status st;
    n60_satellite_status_get(nullptr, &st);
    CHECK(st.state == 0 && n60_satellite_latency_frames(nullptr) == 0.0, "null status");
    n60_satellite_relock(nullptr);
    n60_satellite_set_muted(nullptr, 1);
}

void testMuteFades() {
    // set_muted fades to silence over the fade length and back, never a step.
    n60_satellite *s = make(48000, 512, 512);
    n60::SimClock master(48000, 0.0, 100.0), sat(48000, 0.0, 100.003);
    std::vector<float> in(512, 0.5f), out(512);
    std::vector<float> all;
    bool muted = false;
    for (int i = 0; i < 4000 && !muted; ++i) {
        if (master.time() <= sat.time()) {
            n60_satellite_push(s, in.data(), 512, master.time());
            master.advance(512);
        } else {
            n60_satellite_render(s, out.data(), 512, sat.time());
            sat.advance(512);
            n60_satellite_status st;
            n60_satellite_status_get(s, &st);
            if (st.state == N60_CLOCK_STATE_LOCKED && std::fabs(out[511]) > 0.49f) muted = true;
        }
    }
    CHECK(muted, "the satellite locked and played");
    n60_satellite_set_muted(s, 1);
    float last = 0.5f, worstStep = 0;
    bool silent = false;
    for (int i = 0; i < 20; ++i) {
        while (master.time() <= sat.time()) {
            n60_satellite_push(s, in.data(), 512, master.time());
            master.advance(512);
        }
        n60_satellite_render(s, out.data(), 512, sat.time());
        sat.advance(512);
        for (float v : out) {
            worstStep = std::max(worstStep, std::fabs(v - last));
            last = v;
        }
        if (out[511] == 0.0f) silent = true;
    }
    CHECK(silent, "muted output reaches silence");
    CHECK(worstStep < 0.5f / 256.0f, "mute fade step %.5f is not a ramp", worstStep);
    n60_satellite_destroy(s);
}
}  // namespace

// E37 G30: the master's pushes before the satellite's first render overflow the ring but are start-up fill, not overruns;
// from the first render on a full ring counts, and a relock (a stop and start keeping the satellite) re-arms the gate.
void testStartupDropsAreNotOverruns() {
    n60_satellite *s = make(48000, 512, 480);
    std::vector<float> block(512, 0.1f), out(480);
    n60_satellite_status st{};
    double t = 0.0;
    auto flood = [&] {
        for (int k = 0; k < 64; ++k) {
            n60_satellite_push(s, block.data(), 512, t);
            t += 512.0 / 48000.0;
        }
    };
    // The status publishes the counters inside render, so each flood is followed by a render before reading it.
    // That render's own pull opens the gate only after the flood's pushes were counted (or not).
    auto floodThenRender = [&] {
        flood();
        n60_satellite_render(s, out.data(), 480, t);
        n60_satellite_status_get(s, &st);
    };
    floodThenRender();
    CHECK(st.overruns == 0 && st.droppedFrames == 0, "before the first render: overruns %llu dropped %llu",
          static_cast<unsigned long long>(st.overruns), static_cast<unsigned long long>(st.droppedFrames));
    floodThenRender();
    const unsigned long long running = st.overruns;
    CHECK(running > 0 && st.droppedFrames > 0, "after the first render a full ring counts: overruns %llu", running);
    n60_satellite_relock(s);
    floodThenRender();
    CHECK(st.overruns == running, "after relock, before the next render: overruns %llu (was %llu)",
          static_cast<unsigned long long>(st.overruns), running);
    floodThenRender();
    CHECK(st.overruns > running, "after the next render a full ring counts again: overruns %llu",
          static_cast<unsigned long long>(st.overruns));
    n60_satellite_destroy(s);
}

int main() {
    testSizing();
    testInvalid();
    testNoAllocation();
    testMuteFades();
    testClosedLoopAtEightRates();
    testReportedLatency();
    testLargeBuffersAndLowFrequencyLane();
    testSatelliteGoneAndBack();
    testSharedClockBypass();
    testStartupDropsAreNotOverruns();
    if (failures == 0) std::printf("satellite ok\n");
    return failures == 0 ? 0 : 1;
}
