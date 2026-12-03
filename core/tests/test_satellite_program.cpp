// E37 S2b: the satellite path in program mode (N60_CLOCK_FOLLOW_PROGRAM), the way the capture-to-output bridges use it.
// The master is the tap's capture callback, the satellite is the output callback; rates differ. Deterministic: virtual
// clocks, no wall clock, no threads, no randomness.
//   - audio from the first primed block (no lock-window silence), at every rate pair and +-1, +-100, +-500 ppm
//   - hand-over to LOCKED with no step in the applied ratio above the slew limit
//   - an xrun re-primes behind a fade only (audio back within a fraction of a second, not the lock window)
//   - host time 0 throughout plays on the fill trim alone with a bounded fill
//   - flags 0 still mutes for lock (v2 behaviour); the sizing cap; no allocation
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <new>
#include <vector>

#include "n60/clock.h"
#include "sim_clocks.hpp"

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
constexpr double kTone = 1000.0;
constexpr double kSlewPpmPerSecond = 120.0;  // the program-mode slew (n60_clock_follower_config_program)

n60_satellite *make(double tapRate, double outRate, uint32_t tapBuf, uint32_t outBuf, uint32_t flags) {
    n60_satellite_config c{};
    c.structSize = sizeof c;
    c.channels = 1;
    c.masterRate = tapRate;
    c.satelliteRate = outRate;
    c.masterBufferFrames = tapBuf;
    c.satelliteBufferFrames = outBuf;
    c.flags = flags;
    return n60_satellite_create(&c);
}

struct Result {
    double firstAudibleSeconds = -1;   // since the satellite's first callback
    uint32_t silentBlocksAfterStart = 0;
    double worstFirstDifference = 0, firstBound = 0, worstSecondDifference = 0, secondBound = 0;
    double worstRatioStepPerSecond = 0;
    double worstFillError = 0;
    double stallRecoverySeconds = -1;  // from the end of the master's stall to the first audible block
    uint64_t lossBefore = 0;
    n60_satellite_status st{};
    uint64_t pushes = 0, renders = 0;
};

struct Options {
    double seconds = 16.0;
    double outPpm = 0.0;
    bool hostTimes = true;
    uint32_t flags = N60_CLOCK_FOLLOW_PROGRAM;
    double stallAt = -1, stallFor = 0.0;  // the master stops delivering (seconds since the start)
};

Result run(double tapRate, double outRate, const Options &o) {
    Result r;
    const uint32_t tapBuf = static_cast<uint32_t>(tapRate * 0.010);  // 10 ms capture blocks
    const uint32_t outBuf = static_cast<uint32_t>(outRate * 0.005);  // 5 ms output blocks
    n60_satellite *s = make(tapRate, outRate, tapBuf, outBuf, o.flags);
    if (s == nullptr) {
        CHECK(false, "create %.0f -> %.0f", tapRate, outRate);
        return r;
    }
    n60::SimClock master(tapRate, 0.0, 5000.0), sat(outRate, o.outPpm, 5000.0 + 0.0031);
    std::vector<float> in(tapBuf), out(outBuf);
    uint64_t inIndex = 0;
    bool started = false;
    double startT = 0, lastRatio = 0, lastT = 0, stallEnd = -1;
    float last = 0.0f;
    uint64_t firstBlockIndex = 0, blockIndex = 0;
    double fillTarget = 0;
    const double t0 = master.time();
    uint64_t outFrames = 0;
    // The lane is one channel at full band, so the fill is in input frames; the target is the satellite's sizing.
    uint32_t cap = 0, tgt = 0;
    n60_clock_ring_sizing(tapRate, outRate, tapBuf, outBuf, 0, 0, &cap, &tgt);
    fillTarget = tgt;
    bool stalled = false;
    while (std::min(master.time(), sat.time()) - t0 < o.seconds) {
        if (master.time() <= sat.time()) {
            const double t = master.time() - t0;
            if (o.stallAt >= 0 && t >= o.stallAt && t < o.stallAt + o.stallFor) {
                master.advance(tapBuf);  // the capture callback did not run
                stalled = true;
                stallEnd = master.time() - t0;
                continue;
            }
            for (uint32_t i = 0; i < tapBuf; ++i)
                in[i] = static_cast<float>(0.5 * std::sin(2 * kPi * kTone * static_cast<double>(inIndex + i) / tapRate));
            inIndex += tapBuf;
            n60_satellite_push(s, in.data(), tapBuf, o.hostTimes ? master.time() : 0.0);
            ++r.pushes;
            master.advance(tapBuf);
        } else {
            const double t = sat.time() - t0;
            const uint32_t made = n60_satellite_render(s, out.data(), outBuf, o.hostTimes ? sat.time() : 0.0);
            ++r.renders;
            ++blockIndex;
            float peak = 0.0f;
            for (float v : out) peak = std::max(peak, std::fabs(v));
            n60_satellite_status q;
            n60_satellite_status_get(s, &q);
            if (!started && made > 0 && peak > 0.05f) {
                started = true;
                startT = t;
                r.firstAudibleSeconds = t;
                firstBlockIndex = blockIndex;
                last = out[0];
            }
            if (started) {
                // A block that is silent after audio began (outside a stall) is a hole.
                const bool inStall = stalled && stallEnd >= 0 && t < stallEnd + 0.25;
                if (peak < 0.05f && !inStall) ++r.silentBlocksAfterStart;
                if (stalled && stallEnd >= 0 && t >= stallEnd && r.stallRecoverySeconds < 0 && peak > 0.2f)
                    r.stallRecoverySeconds = t - stallEnd;
                if (!inStall) {
                    for (uint32_t i = 0; i < outBuf; ++i) {
                        r.worstFirstDifference = std::max<double>(r.worstFirstDifference, std::fabs(out[i] - last));
                        last = out[i];
                    }
                } else {
                    last = out[outBuf - 1];
                }
                const double dtc = t - lastT;
                if (dtc > 0 && blockIndex > firstBlockIndex)
                    r.worstRatioStepPerSecond = std::max(r.worstRatioStepPerSecond, std::fabs(q.ratioPpm - lastRatio) / dtc);
                r.worstFillError = std::max(r.worstFillError, std::fabs(static_cast<double>(q.fillFrames) - fillTarget) / fillTarget);
            }
            lastRatio = q.ratioPpm;
            lastT = t;
            outFrames += outBuf;
            sat.advance(outBuf);
        }
    }
    (void)startT;
    (void)outFrames;
    n60_satellite_status_get(s, &r.st);
    r.firstBound = 0.6 * (2 * kPi * kTone / std::min(tapRate, outRate) + 2.0 / N60_CLOCK_FADE_FRAMES);
    n60_satellite_destroy(s);
    return r;
}

void testRatePairs() {
    struct Pair { double tap, out; };
    std::vector<Pair> pairs;
    for (double r : kRates) pairs.push_back({r, 48000.0});  // tap at each rate against a 48 kHz output
    for (double r : kRates)
        if (r != 48000.0) pairs.push_back({48000.0, r});  // a 48 kHz tap against each output rate
    for (const Pair &p : pairs) {
        for (double ppm : {-500.0, -100.0, -1.0, 1.0, 100.0, 500.0}) {
            Options o;
            o.outPpm = ppm;
            const Result r = run(p.tap, p.out, o);
            CHECK(r.firstAudibleSeconds >= 0 && r.firstAudibleSeconds < 0.15, "%.0f -> %.0f %+.0f ppm: first audio at %.3f s (the lock window is silence in v2)",
                  p.tap, p.out, ppm, r.firstAudibleSeconds);
            CHECK(r.silentBlocksAfterStart == 0, "%.0f -> %.0f %+.0f ppm: %u silent blocks after audio began", p.tap, p.out, ppm,
                  r.silentBlocksAfterStart);
            CHECK(r.worstFirstDifference < r.firstBound, "%.0f -> %.0f %+.0f ppm: step %.3g over %.3g (start, lock or ratio change)", p.tap, p.out, ppm,
                  r.worstFirstDifference, r.firstBound);
            CHECK(r.worstRatioStepPerSecond <= kSlewPpmPerSecond * 1.001 + 1e-6, "%.0f -> %.0f %+.0f ppm: the ratio moved %.2f ppm/s (limit %.0f)", p.tap, p.out, ppm,
                  r.worstRatioStepPerSecond, kSlewPpmPerSecond);
            CHECK(r.st.state == N60_CLOCK_STATE_LOCKED, "%.0f -> %.0f %+.0f ppm: state %u after 16 s", p.tap, p.out, ppm, r.st.state);
            CHECK(r.st.lockCount >= 1, "%.0f -> %.0f %+.0f ppm: never locked", p.tap, p.out, ppm);
            CHECK(r.st.overruns == 0 && r.st.underruns == 0, "%.0f -> %.0f %+.0f ppm: xruns %llu/%llu", p.tap, p.out, ppm,
                  static_cast<unsigned long long>(r.st.overruns), static_cast<unsigned long long>(r.st.underruns));
            CHECK(r.st.hostTimeInvalidBlocks == 0, "%.0f -> %.0f %+.0f ppm: %llu invalid host times", p.tap, p.out, ppm,
                  static_cast<unsigned long long>(r.st.hostTimeInvalidBlocks));
        }
    }
}

void testXrunReprimesBehindAFade() {
    for (double out : {48000.0, 96000.0}) {
        Options o;
        o.seconds = 14.0;
        o.outPpm = 100.0;
        o.stallAt = 8.0;
        o.stallFor = 0.040;  // four capture blocks missing: the ring runs dry
        const Result r = run(48000.0, out, o);
        CHECK(r.stallRecoverySeconds >= 0 && r.stallRecoverySeconds < 0.2, "48000 -> %.0f: audio back %.3f s after the stall (not the 3 s lock window)", out,
              r.stallRecoverySeconds);
        CHECK(r.st.underruns >= 1, "48000 -> %.0f: the stall was not counted as an underrun", out);
        CHECK(r.worstFirstDifference < r.firstBound, "48000 -> %.0f: step %.3g over %.3g across the re-prime", out, r.worstFirstDifference, r.firstBound);
        CHECK(r.worstRatioStepPerSecond <= kSlewPpmPerSecond * 1.001 + 1e-6, "48000 -> %.0f: ratio moved %.2f ppm/s across the re-prime", out,
              r.worstRatioStepPerSecond);
    }
}

void testHostTimeZeroPlaysOnFillTrim() {
    Options o;
    o.seconds = 60.0;
    o.outPpm = 100.0;
    o.hostTimes = false;
    const Result r = run(48000.0, 96000.0, o);
    CHECK(r.firstAudibleSeconds >= 0 && r.firstAudibleSeconds < 0.15, "no host time: first audio %.3f s", r.firstAudibleSeconds);
    CHECK(r.silentBlocksAfterStart == 0, "no host time: %u silent blocks", r.silentBlocksAfterStart);
    CHECK(r.st.overruns == 0 && r.st.underruns == 0, "no host time: xruns %llu/%llu", static_cast<unsigned long long>(r.st.overruns),
          static_cast<unsigned long long>(r.st.underruns));
    CHECK(r.worstFillError < 0.6, "no host time: the fill strayed %.2f of its target over 60 s", r.worstFillError);
    CHECK(r.st.hostTimeInvalidBlocks == r.pushes + r.renders, "no host time: counted %llu of %llu blocks",
          static_cast<unsigned long long>(r.st.hostTimeInvalidBlocks), static_cast<unsigned long long>(r.pushes + r.renders));
    // The fill loop is the legacy PI controller (lightly damped, period about two minutes): it finds the right sign and
    // keeps the fill inside its band, which is all the fallback promises.
    CHECK(r.st.ratioPpm < -50.0 && r.st.ratioPpm > -400.0, "no host time: the trim is at %.2f ppm (want about -100)", r.st.ratioPpm);
    CHECK(r.worstFirstDifference < r.firstBound, "no host time: step %.3g over %.3g", r.worstFirstDifference, r.firstBound);
}

void testFlagsZeroStillMutesForLock() {
    Options o;
    o.flags = 0;
    o.seconds = 2.0;  // inside the lock window: v2 plays nothing
    const Result r = run(48000.0, 96000.0, o);
    CHECK(r.firstAudibleSeconds < 0, "flags 0: audio at %.3f s, the v2 satellite is silent until it locks", r.firstAudibleSeconds);
    CHECK(r.st.state != N60_CLOCK_STATE_LOCKED, "flags 0: locked within 2 s (state %u)", r.st.state);
}

void testSizingCap() {
    uint32_t cap = 0, tgt = 0;
    // The worst real case: an 8,192-frame 44.1 kHz output block against a 384 kHz tap, and the reverse.
    for (double a : kRates)
        for (double b : kRates) {
            const uint32_t ok = n60_clock_ring_sizing(a, b, 8192, 8192, 0, 0, &cap, &tgt);
            CHECK(ok == 1 && cap <= N60_CLOCK_MAX_RING_FRAMES, "%.0f -> %.0f at 8192: sizing %u cap %u", a, b, ok, cap);
        }
    cap = tgt = 7;
    CHECK(n60_clock_ring_sizing(384000, 44100, 1u << 20, 1u << 20, 0, 0, &cap, &tgt) == 0, "an absurd buffer is refused");
    CHECK(n60_clock_ring_sizing(384000, 44100, 500000, 500000, 0, 0, &cap, &tgt) == 0 && cap == 7 && tgt == 7, "above the cap: 0, outputs untouched");
    n60_clock_resampler_config rc;
    n60_clock_resampler_config_default(&rc, 48000, 48000, 1);
    rc.capacityFrames = N60_CLOCK_MAX_RING_FRAMES * 2u;
    CHECK(n60_clock_resampler_create(&rc) == nullptr, "a resampler ring above the cap is refused");
}

void testProgramNoAllocation() {
    n60_satellite *s = make(48000, 384000, 480, 1920, N60_CLOCK_FOLLOW_PROGRAM);
    std::vector<float> in(480, 0.25f), out(1920);
    n60_satellite_status st;
    gAllocs.store(0);
    gArmed.store(true);
    double tm = 10.0, ts = 10.001;
    for (int i = 0; i < 800; ++i) {
        n60_satellite_push(s, in.data(), 480, (i % 7 == 0) ? 0.0 : tm);
        tm += 0.010;
        n60_satellite_render(s, out.data(), 1920, ts);
        ts += 0.005;
        n60_satellite_render(s, out.data(), 1920, ts);
        ts += 0.005;
        if (i == 300) n60_satellite_relock(s);
        if (i % 50 == 0) n60_satellite_status_get(s, &st);
    }
    gArmed.store(false);
    CHECK(gAllocs.load() == 0, "%ld allocations in program-mode push, render, relock or status", gAllocs.load());
    n60_satellite_destroy(s);
}
}  // namespace

int main() {
    testSizingCap();
    testFlagsZeroStillMutesForLock();
    testProgramNoAllocation();
    testXrunReprimesBehindAFade();
    testHostTimeZeroPlaysOnFillTrim();
    testRatePairs();
    if (failures == 0) std::printf("satellite program ok\n");
    return failures == 0 ? 0 : 1;
}
