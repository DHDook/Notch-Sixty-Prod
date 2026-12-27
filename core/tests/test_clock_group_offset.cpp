// E39 S6a: the group start offset estimate (n60/clock.h section 7). Synthetic leader and member stamp streams at +-100 ppm
// with seeded host-time jitter, then two simulated clocks through an anchored satellite with the stamp windows armed.
// Deterministic: no wall clock, no threads, seeded noise.
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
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

struct Lcg {
    uint64_t s;
    explicit Lcg(uint64_t seed) : s(seed * 2862933555777941757ull + 3037000493ull) {}
    double uniform() {  // [-1, 1)
        s = s * 6364136223846793005ull + 1442695040888963407ull;
        return static_cast<double>(s >> 11) * (2.0 / 9007199254740992.0) - 1.0;
    }
};

struct Streams {
    std::vector<n60_clock_stamp> leader, member;
    double truth = 0.0;  // the noise-free offset at the frame the estimate compares at
};

// A window of about one second (at least 64 blocks, at most the capacity) from a leader at +ppmL and a member at +ppmM that
// presents every frame `offset` seconds later than a leader on its own clock would; both stamped every `decim` blocks.
Streams synth(double rate, uint32_t block, double ppmL, double ppmM, double offset, double jitter, uint64_t seed, double start = 100.0) {
    Streams out;
    const double perL = 1.0 / (rate * (1.0 + ppmL * 1e-6)), perM = 1.0 / (rate * (1.0 + ppmM * 1e-6));
    const uint32_t decim = std::max<uint32_t>(1, static_cast<uint32_t>(std::ceil(rate / block / N60_CLOCK_STAMP_CAPACITY)));
    const uint32_t blocks = std::max<uint32_t>(64, static_cast<uint32_t>(rate / block));
    const uint32_t count = std::min<uint32_t>(N60_CLOCK_STAMP_CAPACITY, std::max<uint32_t>(blocks / decim, 64));
    Lcg rng(seed);
    double sumFrame = 0.0;
    for (uint32_t k = 0; k < count; ++k) {
        const double frame = static_cast<double>(k) * decim * block;
        sumFrame += frame;
        out.leader.push_back({start + frame * perL + jitter * rng.uniform(), frame});
        out.member.push_back({start + 0.0017 + frame * perM + offset + jitter * rng.uniform(), frame});
    }
    const double g0 = sumFrame / count;
    out.truth = (start + 0.0017 + g0 * perM + offset) - (start + g0 * perL);
    return out;
}

uint32_t estimate(const Streams &s, double rate, uint32_t block, n60_clock_offset_result *r, double latL = 0.0, double latM = 0.0) {
    return n60_clock_offset_estimate(s.leader.data(), static_cast<uint32_t>(s.leader.size()), s.member.data(),
                                     static_cast<uint32_t>(s.member.size()), rate, latL, latM, block / rate, r);
}

void testJudge() {
    n60_clock_offset_judgement j;
    // Member 3 ms behind the leader in its device, 1 ms satellite path: 4.5 ms measured leaves 0.5 ms unexplained.
    CHECK(n60_clock_offset_judge(0.0045, 0.001, 0.004, 0.001, 0, 99.0, &j) == N60_CLOCK_OFFSET_JUDGE_NO_BASELINE, "no baseline");
    CHECK(std::fabs(j.unexplainedSeconds - 0.0005) < 1e-12 && j.movedSeconds == 0.0, "unexplained %.9f", j.unexplainedSeconds);
    const struct {
        double moved;
        uint32_t verdict;
    } cases[] = {{0.0, N60_CLOCK_OFFSET_JUDGE_OK},       {0.00009, N60_CLOCK_OFFSET_JUDGE_OK},
                 {0.00011, N60_CLOCK_OFFSET_JUDGE_WARN}, {0.00099, N60_CLOCK_OFFSET_JUDGE_WARN},
                 {0.00101, N60_CLOCK_OFFSET_JUDGE_STOP}};
    for (const auto &c : cases) {
        for (const double sign : {1.0, -1.0}) {
            n60_clock_offset_judge(0.0005 + sign * c.moved, 0.0, 0.0, 0.0, 1, 0.0005, &j);
            CHECK(j.verdict == c.verdict && std::fabs(j.movedSeconds - c.moved) < 1e-12, "moved %.6f: verdict %u", sign * c.moved,
                  j.verdict);
        }
    }
    CHECK(n60_clock_offset_judge(std::nan(""), 0, 0, 0, 0, 0, &j) == N60_CLOCK_OFFSET_JUDGE_BAD_ARGUMENT, "NaN estimate");
    CHECK(n60_clock_offset_judge(0, 0, 0, 0, 1, std::nan(""), &j) == N60_CLOCK_OFFSET_JUDGE_BAD_ARGUMENT, "NaN baseline");
    CHECK(n60_clock_offset_judge(0, 0, 0, 0, 0, std::nan(""), &j) == N60_CLOCK_OFFSET_JUDGE_NO_BASELINE, "baseline unread");
    CHECK(n60_clock_offset_judge(0, 0, 0, 0, 0, 0, nullptr) == N60_CLOCK_OFFSET_JUDGE_BAD_ARGUMENT, "null out");
}

void testSynthetic() {
    CHECK(n60_clock_abi_version() == N60_CLOCK_ABI_VERSION, "clock version");
    const uint32_t blocks[] = {32, 256, 1024, 4096};
    const double offsets[] = {0.0, 0.0003, -0.0003, 0.005, -0.005};
    double worstOverTol = 0.0;
    for (double rate : kRates) {
        for (uint32_t block : blocks) {
            for (double offset : offsets) {
                const Streams s = synth(rate, block, -100.0, 100.0, offset, 50e-6, 7 + block);
                n60_clock_offset_result r;
                const uint32_t st = estimate(s, rate, block, &r);
                CHECK(st == N60_CLOCK_OFFSET_OK && r.status == st, "%.0f/%u/%g: status %u", rate, block, offset, st);
                if (st != N60_CLOCK_OFFSET_OK) continue;
                const double err = std::fabs(r.offsetSeconds - s.truth);
                // One leader sample, or the jitter's own limit on the mean of this many stamps (three sigma of a uniform
                // +-50 us over n stamps on both sides) when a long buffer leaves only a few dozen stamps.
                const double sigma = 50e-6 / std::sqrt(3.0) / std::sqrt(static_cast<double>(s.leader.size()));
                const double tol = std::max(1.0 / rate, 3.0 * std::sqrt(2.0) * sigma);
                worstOverTol = std::max(worstOverTol, err / tol);
                CHECK(err <= tol, "%.0f/%u/%g: error %.3g s over %.3g (n=%zu)", rate, block, offset, err, tol, s.leader.size());
                // Without jitter the estimate is within a tenth of a sample.
                const Streams q = synth(rate, block, -100.0, 100.0, offset, 0.0, 1);
                n60_clock_offset_result rq;
                estimate(q, rate, block, &rq);
                CHECK(std::fabs(rq.offsetSeconds - q.truth) < 0.1 / rate, "%.0f/%u/%g: clean error %.3g", rate, block, offset,
                      rq.offsetSeconds - q.truth);
            }
        }
    }
    std::printf("worst error against its tolerance: %.2f\n", worstOverTol);
}

void testGuards() {
    const double rate = 48000;
    Streams s = synth(rate, 256, 30.0, -30.0, 0.0004, 20e-6, 3);
    n60_clock_offset_result base;
    CHECK(estimate(s, rate, 256, &base) == N60_CLOCK_OFFSET_OK, "base ok");
    // Stamps with host time 0 or not finite are ignored (the estimate does not move).
    Streams z = s;
    for (size_t i = 0; i < z.leader.size(); i += 5) z.leader[i].hostSeconds = 0.0;
    z.member[3].hostSeconds = std::nan("");
    n60_clock_offset_result rz;
    const uint32_t st = estimate(z, rate, 256, &rz);
    CHECK(st == N60_CLOCK_OFFSET_OK && std::fabs(rz.offsetSeconds - base.offsetSeconds) < 2e-6, "zero host times ignored (%u, %.3g)", st,
          rz.offsetSeconds - base.offsetSeconds);
    // A few wild stamps are dropped, not averaged in.
    Streams w = s;
    w.member[10].hostSeconds += 0.01;
    w.leader[20].hostSeconds -= 0.02;
    n60_clock_offset_result rw;
    CHECK(estimate(w, rate, 256, &rw) == N60_CLOCK_OFFSET_OK && std::fabs(rw.offsetSeconds - base.offsetSeconds) < 2e-6 &&
              rw.leaderDropped == 1 && rw.memberDropped == 1,
          "outliers dropped (%.3g, %u, %u)", rw.offsetSeconds - base.offsetSeconds, rw.leaderDropped, rw.memberDropped);
    // Too few valid stamps: INSUFFICIENT and no value, never a guess.
    Streams few = s;
    few.leader.resize(N60_CLOCK_OFFSET_MIN_STAMPS - 1);
    n60_clock_offset_result rf;
    CHECK(estimate(few, rate, 256, &rf) == N60_CLOCK_OFFSET_INSUFFICIENT && rf.offsetSeconds == 0.0 && rf.leaderUsed == 0,
          "few stamps");
    Streams zeros = s;
    for (auto &m : zeros.member) m.hostSeconds = 0.0;
    CHECK(estimate(zeros, rate, 256, &rf) == N60_CLOCK_OFFSET_INSUFFICIENT, "all zero host times");
    // Scatter beyond a block, and a slope that is not the rate's, are UNSTABLE.
    Streams noisy = synth(rate, 256, 0.0, 0.0, 0.0, 0.02, 5);
    CHECK(estimate(noisy, rate, 256, &rf) == N60_CLOCK_OFFSET_UNSTABLE, "scatter of several blocks");
    Streams slope = synth(rate, 256, 0.0, 0.0, 0.0, 0.0, 5);
    for (auto &m : slope.member) m.hostSeconds = 100.0 + (m.hostSeconds - 100.0) * 1.01;
    CHECK(estimate(slope, rate, 256, &rf) == N60_CLOCK_OFFSET_UNSTABLE, "wrong slope");
    // Bad arguments.
    CHECK(n60_clock_offset_estimate(nullptr, 0, nullptr, 0, rate, 0, 0, 0.005, &rf) == N60_CLOCK_OFFSET_BAD_ARGUMENT, "null stamps");
    CHECK(n60_clock_offset_estimate(s.leader.data(), 20, s.member.data(), 20, 0.0, 0, 0, 0.005, &rf) == N60_CLOCK_OFFSET_BAD_ARGUMENT,
          "zero rate");
    // The block form gates at one leader block, the same as passing its seconds.
    n60_clock_offset_result rb;
    CHECK(n60_clock_offset_estimate_blocks(s.leader.data(), static_cast<uint32_t>(s.leader.size()), s.member.data(),
                                           static_cast<uint32_t>(s.member.size()), rate, 0.0, 0.0, 256, &rb)
                  == N60_CLOCK_OFFSET_OK
              && std::memcmp(&base, &rb, sizeof base) == 0,
          "block form");
    CHECK(n60_clock_offset_estimate_blocks(s.leader.data(), 20, s.member.data(), 20, rate, 0, 0, 0, &rb)
              == N60_CLOCK_OFFSET_BAD_ARGUMENT,
          "zero block");
    testJudge();
    // Reported latencies add to the offset: a member 2 ms slower in the device than the leader.
    n60_clock_offset_result rl;
    estimate(s, rate, 256, &rl, 0.001, 0.003);
    CHECK(std::fabs(rl.offsetSeconds - base.offsetSeconds - 0.002) < 1e-12, "latency difference added");
    // Bit-identical across runs.
    n60_clock_offset_result r2;
    estimate(s, rate, 256, &r2);
    CHECK(std::memcmp(&base, &r2, sizeof base) == 0, "bit-identical across runs");
}

// Two simulated clocks through an anchored satellite: the estimate equals the path's reported latency within one sample.
void testSatellite(double rate, uint32_t masterBuf, uint32_t satBuf, bool sameRate) {
    n60_satellite_config c{};
    c.structSize = sizeof c;
    c.channels = 1;
    c.masterRate = rate;
    c.satelliteRate = rate;
    c.masterBufferFrames = masterBuf;
    c.satelliteBufferFrames = satBuf;
    c.flags = N60_CLOCK_SATELLITE_ANCHORED;
    c.anchorLeadFrames = satBuf;
    c.anchorHistoryFrames = masterBuf;
    n60_satellite *s = n60_satellite_create(&c);
    CHECK(s != nullptr, "%.0f: create", rate);
    if (s == nullptr) return;
    n60::SimClock master(rate, 0.0, 10.0), sat(rate, sameRate ? 0.0 : 100.0, 10.003);
    std::vector<float> in(masterBuf, 0.2f), out(satBuf);
    n60_satellite_status st{};
    double armedAt = -1.0;
    bool armed = false;
    uint32_t readyAt = 0;
    for (long step = 0; step < 4000000; ++step) {
        if (master.time() <= sat.time()) {
            n60_satellite_push(s, in.data(), masterBuf, master.time());
            master.advance(masterBuf);
        } else {
            n60_satellite_render(s, out.data(), satBuf, sat.time());
            sat.advance(satBuf);
            n60_satellite_status_get(s, &st);
            if (!armed && (st.state == N60_CLOCK_STATE_LOCKED || st.state == N60_CLOCK_STATE_BYPASS) && st.primed) {
                n60_satellite_stamps_arm(s, 1);
                armed = true;
                armedAt = sat.time();
            }
            if (armed && sat.time() - armedAt > 1.5) {
                readyAt = 1;
                break;
            }
        }
    }
    CHECK(readyAt == 1, "%.0f: never locked", rate);
    if (readyAt == 0) {
        n60_satellite_destroy(s);
        return;
    }
    std::vector<n60_clock_stamp> a(N60_CLOCK_STAMP_CAPACITY), b(N60_CLOCK_STAMP_CAPACITY);
    uint32_t na = 0, nb = 0;
    CHECK(n60_satellite_stamps_read(s, a.data(), N60_CLOCK_STAMP_CAPACITY, &na, b.data(), N60_CLOCK_STAMP_CAPACITY, &nb) == 1,
          "%.0f: window filled (%u, %u)", rate, na, nb);
    n60_clock_offset_result r;
    const uint32_t status = n60_clock_offset_estimate(a.data(), na, b.data(), nb, rate, 0.0, 0.0, masterBuf / rate, &r);
    const double expected = n60_satellite_latency_frames(s) / rate;
    CHECK(status == N60_CLOCK_OFFSET_OK, "%.0f/%u/%u: status %u (%u, %u stamps)", rate, masterBuf, satBuf, status, na, nb);
    if (status == N60_CLOCK_OFFSET_OK) {
        CHECK(std::fabs(r.offsetSeconds - expected) <= 1.0 / rate,
              "%.0f/%u/%u: estimate %.6f against reported %.6f (%.2f samples)", rate, masterBuf, satBuf, r.offsetSeconds, expected,
              (r.offsetSeconds - expected) * rate);
    }
    // A disarm keeps the window; a re-arm clears it.
    n60_satellite_stamps_arm(s, 0);
    n60_satellite_push(s, in.data(), masterBuf, master.time());
    master.advance(masterBuf);
    uint32_t na2 = 0, nb2 = 0;
    n60_satellite_stamps_read(s, nullptr, 0, &na2, nullptr, 0, &nb2);
    CHECK(na2 == 0 && nb2 == 0, "null arrays with zero capacity copy nothing");
    n60_satellite_stamps_read(s, a.data(), N60_CLOCK_STAMP_CAPACITY, &na2, b.data(), N60_CLOCK_STAMP_CAPACITY, &nb2);
    CHECK(na2 == na && nb2 == nb, "a disarm keeps the window (%u vs %u)", na2, na);
    n60_satellite_stamps_arm(s, 1);
    n60_satellite_push(s, in.data(), masterBuf, master.time());
    n60_satellite_render(s, out.data(), satBuf, sat.time());
    n60_satellite_stamps_read(s, a.data(), N60_CLOCK_STAMP_CAPACITY, &na2, b.data(), N60_CLOCK_STAMP_CAPACITY, &nb2);
    CHECK(na2 <= 1 && nb2 <= 1, "a re-arm restarts both windows (%u, %u)", na2, nb2);
    n60_satellite_destroy(s);
}

// Push and render allocate nothing with the windows armed.
void testAlloc() {
    n60_satellite_config c{};
    c.structSize = sizeof c;
    c.channels = 2;
    c.masterRate = c.satelliteRate = 192000;
    c.masterBufferFrames = c.satelliteBufferFrames = 512;
    c.flags = N60_CLOCK_SATELLITE_ANCHORED;
    c.anchorLeadFrames = 1024;
    c.anchorHistoryFrames = 2048;
    n60_satellite *s = n60_satellite_create(&c);
    CHECK(s != nullptr, "create");
    if (s == nullptr) return;
    n60_satellite_stamps_arm(s, 1);
    std::vector<float> in(1024, 0.1f), out(1024);
    double t = 10.0;
    gArmed = true;
    for (int k = 0; k < 4000; ++k) {
        n60_satellite_push(s, in.data(), 512, t);
        n60_satellite_render(s, out.data(), 512, t + 0.001);
        t += 512.0 / 192000.0;
        if (k == 2000) n60_satellite_stamps_arm(s, 1);
    }
    gArmed = false;
    CHECK(gAllocs.load() == 0, "armed push and render allocated %ld times", gAllocs.load());
    n60_satellite_destroy(s);
}
}  // namespace

int main() {
    testSynthetic();
    testGuards();
    for (double rate : kRates) {
        testSatellite(rate, 512, 480, false);
        testSatellite(rate, 256, 256, true);
    }
    testAlloc();
    if (failures == 0) std::printf("clock group offset: all passed\n");
    return failures == 0 ? 0 : 1;
}
