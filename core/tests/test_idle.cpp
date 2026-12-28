// E23 S5a (graph ABI v53): the idle render path, at the eight standard rates. Checks, against a twin graph that never
// idles (policy off) fed the same input:
//   1. R1 production chain (every audited stage), a burst then silence: the graph enters idle no sooner than the twin's
//      output last exceeds 2^-24 and within the hold plus two blocks of the last non-zero input; refusedTail is 0; idle
//      blocks are exact zeros; the output matches the twin within the resume bound for the whole run, including the block
//      that wakes it and the burst after it; meters and the input-over count match.
//   2. A light chain: a parameter record and a published rebuild each wake the graph in the same call, and it idles again.
//   3. Each blocker keeps the graph rendering: active generator, authorised ANC injection. Every stage kind is audited
//      (E23 S5d): the class table has no Unaudited entry for a real kind.
//   3b. E14 S4 (G8): UPMIX keeps running while idle (class Keep), with its frame grid, statistics and pass-through state in
//      step with the twin, a downstream PEQ skipped, and idle blocks exact zeros; stereo-only and multichannel input.
//   4. NaN is not silence (SANITISE still counts it); the policy off never idles; process allocates nothing while idle.
//   5. E23 S6b (G64): the R1 chain with two worker threads (lane-parallel FIR phases) idles and resumes as the
//      single-threaded never-idle twin renders, within the resume bound; idle blocks wake no worker and are exact zeros;
//      the workers ran phases before and after idle. The worker host is lock-free (the wake only bumps an atomic), so
//      the case also runs under RealtimeSanitizer.
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <functional>
#include <new>
#include "graph_debug.hpp"
#include "platform/fpenv.hpp"
#include <thread>
#include <vector>

#include "idle.hpp"
#include "n60/graph.h"

// Under ThreadSanitizer the runtime already defines operator new/delete (replacing them is a link error with the static
// Linux runtime), so the allocation counter is compiled out there and the allocation checks pass vacuously: the plain
// harness (ctest) and core-rtsan cover them, and the two-worker thread-safety checks still run (E1, nightly core-tsan).
#if defined(__SANITIZE_THREAD__)
#define N60_TEST_TSAN 1
#elif defined(__has_feature)
#if __has_feature(thread_sanitizer)
#define N60_TEST_TSAN 1
#endif
#endif

static std::atomic<bool> armed{false};
static std::atomic<long> allocs{0};
#ifndef N60_TEST_TSAN
void *operator new(std::size_t n) { if (armed.load()) allocs.fetch_add(1); return std::malloc(n ? n : 1); }
void *operator new[](std::size_t n) { if (armed.load()) allocs.fetch_add(1); return std::malloc(n ? n : 1); }
void operator delete(void *p) noexcept { if (p != nullptr && armed.load()) allocs.fetch_add(1); std::free(p); }
void operator delete[](void *p) noexcept { if (p != nullptr && armed.load()) allocs.fetch_add(1); std::free(p); }
void operator delete(void *p, std::size_t) noexcept { if (p != nullptr && armed.load()) allocs.fetch_add(1); std::free(p); }
void operator delete[](void *p, std::size_t) noexcept { if (p != nullptr && armed.load()) allocs.fetch_add(1); std::free(p); }
#endif

namespace {
int failures = 0;
const char *gCase = "";
void check(bool ok, const char *what, double rate, double a = 0, double b = 0) {
    if (!ok) { std::fprintf(stderr, "FAIL %s%s%s at %.0f (%g, %g)\n", gCase, *gCase != 0 ? ": " : "", what, rate, a, b); ++failures; }
}
constexpr double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
constexpr uint32_t kBlock = 512;
constexpr float kBound = 5.9604645e-8f;  // 2^-24
constexpr float kResume = 4.0f * kBound;   // resume bound: residual state of a stage at entry, summed over the chain

uint64_t mix(uint64_t x) {
    x += 0x9E3779B97F4A7C15ull;
    x = (x ^ (x >> 30)) * 0xBF58476D1CE4E5B9ull;
    x = (x ^ (x >> 27)) * 0x94D049BB133111EBull;
    return x ^ (x >> 31);
}
float noise(uint64_t pos, uint64_t seed) {
    return static_cast<float>(static_cast<int64_t>(mix(pos * 64 + seed * 0x1000193ull)) >> 40) / 8388608.0f * 0.25f;
}
std::vector<float> decaying(uint32_t taps, uint64_t seed, float scale) {
    std::vector<float> h(taps);
    for (uint32_t n = 0; n < taps; ++n) h[n] = noise(n, seed) * scale * static_cast<float>(std::exp(-6.0 * n / taps));
    return h;
}

struct Built {
    std::deque<std::vector<float>> store;
    std::vector<n60_stage_desc> stages;
    n60_graph_desc desc{};
    uint32_t lanes = 0;
    void add(uint32_t kind, uint32_t id, std::vector<float> p, uint64_t mask = 0, uint32_t laneA = N60_LANE_ALL, uint32_t laneB = 0, uint32_t capacity = 0) {
        n60_stage_desc s;
        std::memset(&s, 0, sizeof s);
        s.structSize = sizeof s;
        s.kind = kind;
        s.stageId = id;
        s.laneA = mask != 0 ? 0 : laneA;
        s.laneB = laneB;
        s.laneMask = mask;
        s.capacityFrames = capacity;
        s.paramCount = static_cast<uint32_t>(p.size());
        store.push_back(std::move(p));
        s.params = s.paramCount == 0 ? nullptr : store.back().data();
        stages.push_back(s);
    }
    void begin(double rate, uint32_t laneCount) {
        lanes = laneCount;
        std::memset(&desc, 0, sizeof desc);
        desc.structSize = sizeof desc;
        desc.abiVersion = N60_GRAPH_ABI_VERSION;
        desc.sampleRate = rate;
        desc.maxBlockFrames = kBlock;
        desc.inputChannels = desc.outputChannels = laneCount;
        desc.firScheme = N60_FIR_SCHEME_NONUNIFORM;
    }
    const n60_graph_desc *finish() {
        desc.stages = stages.data();
        desc.stageCount = static_cast<uint32_t>(stages.size());
        return &desc;
    }
};

uint64_t maskOf(uint32_t first, uint32_t count) {
    uint64_t m = 0;
    for (uint32_t i = 0; i < count; ++i) m |= 1ull << (first + i);
    return m;
}

// The R1 production chain of core/bench: every stage the idle table audits, 2 mains and 2 subs.
void fullChain(Built &b, double rate, uint32_t roomTaps) {
    const uint32_t mains = 2, subs = 2;
    const uint64_t mainMask = maskOf(0, mains);
    b.begin(rate, mains + subs);
    std::vector<float> cleanup(26, 0.0f);
    cleanup[0] = 1; cleanup[1] = 1; cleanup[2] = 20; cleanup[3] = 1; cleanup[5] = 50; cleanup[6] = 3; cleanup[7] = 20; cleanup[9] = 50;
    for (int i = 10; i < 26; ++i) cleanup[i] = -30;
    b.add(N60_STAGE_SANITISE, 1, {});
    b.add(N60_STAGE_METER_IN, 2, {1, 0});
    b.add(N60_STAGE_GAIN, 3, {0.8f});
    b.add(N60_STAGE_CLEANUP, 4, cleanup, 0, 0, 1);
    b.add(N60_STAGE_PEQ, 5, {0, 60, 9, 2, 2, 6000, -6, 0.7f, 0, 250, -3, 1.2f, 0, 1500, 2, 1.5f});
    b.add(N60_STAGE_DYN_EQ, 6, {1, 0, 1000, 1, 0, -40, 3, -12, 10, 100, 0, -40, 3, 6, 0, 20});
    b.add(N60_STAGE_FIR, 7, decaying(2048, 5, 0.02f), mainMask);
    b.add(N60_STAGE_COMPRESSOR, 8, {-30, 4, 6, 5, 80, 2, 0, 1, 100, 1});
    b.add(N60_STAGE_EXPANDER, 9, {-50, 2, -20, 5, 80, 1});
    b.add(N60_STAGE_METER_OUT, 10, {});
    std::vector<float> bm = {80, 0, static_cast<float>(mains), -1, 120, 0, 0, 0, 0};
    bm.push_back(static_cast<float>(subs - 1));
    for (uint32_t s = 1; s < subs; ++s) { bm.push_back(static_cast<float>(mains + s)); bm.push_back(0); bm.push_back(0); bm.push_back(0); }
    b.add(N60_STAGE_BASS_MGMT, 11, bm, mainMask);
    b.add(N60_STAGE_ROOM_FIR, 12, decaying(roomTaps, 6, 0.02f), mainMask);
    b.add(N60_STAGE_AMBIENT, 13, {3, 100, 0, 1, 1000, 1, 1, 8000, 0, 1});
    b.add(N60_STAGE_CORE_DYNAMICS, 14, {-30, 4, 6, 5, 80, 2, 0, 1, 100, 1});
    b.add(N60_STAGE_OUTPUT_GAIN, 15, {0.9f});
    b.add(N60_STAGE_PROTECTION, 16, {1, -1, 1, 50, 5, 1, 2});
    b.add(N60_STAGE_FINAL_SANITISE, 17, {});
    b.add(N60_STAGE_FINAL_METER, 18, {});
}

// A short-tail chain on 2 lanes for the wake and blocker tests.
void lightChain(Built &b, double rate, bool generator = false) {
    b.begin(rate, 2);
    b.add(N60_STAGE_SANITISE, 1, {});
    b.add(N60_STAGE_GAIN, 3, {0.8f});
    if (generator) b.add(N60_STAGE_GENERATOR, 20, {3, -20, -6, 1000, 0, 0, 0, 0, 0, 1, 60});
    b.add(N60_STAGE_PEQ, 5, {0, 1000, 6, 1});
    b.add(N60_STAGE_FIR, 7, decaying(512, 5, 0.05f));
    b.add(N60_STAGE_EXPANDER, 9, {-50, 2, -20, 5, 10, 1});
    b.add(N60_STAGE_FINAL_METER, 18, {});
}

// A graph plus its input: `burst` frames of noise (per-lane seed), then silence.
struct Rig {
    n60_graph *g = nullptr;
    uint32_t lanes = 0;
    uint64_t frame = 0;
    uint64_t loudLanes = ~0ull;  // lanes that carry the noise of a loud block (E14 S4: stereo on the front pair of a wider layout)
    std::vector<std::vector<float>> in, out;
    bool build(const n60_graph_desc *d, bool policy) {
        lanes = d->outputChannels;
        in.assign(lanes, std::vector<float>(kBlock));
        out.assign(lanes, std::vector<float>(kBlock));
        if (n60_graph_build(d, &g) != N60_STATUS_OK) return false;
        n60_graph_set_idle_policy(g, policy ? 1 : 0);
        return true;
    }
    ~Rig() { if (g != nullptr) n60_graph_retire(g); }
    // One block. loud: noise at the given gain on every lane; spike: one sample of 1.5 at the first frame (an input over).
    n60_idle_status step(float gain, bool spike = false, float firstSample = 0.0f) {
        const float *ip[N60_GRAPH_MAX_CHANNELS];
        float *op[N60_GRAPH_MAX_CHANNELS];
        for (uint32_t c = 0; c < lanes; ++c) {
            const bool on = gain != 0.0f && ((loudLanes >> c) & 1u) != 0;
            for (uint32_t i = 0; i < kBlock; ++i) in[c][i] = on ? gain * noise(frame + i, c + 1) * 4.0f : 0.0f;
            if (spike) in[c][0] = 1.5f;
            if (firstSample != 0.0f) in[c][0] = firstSample;
            ip[c] = in[c].data();
            op[c] = out[c].data();
        }
        n60_graph_process(g, ip, op, kBlock);
        frame += kBlock;
        n60_idle_status st{};
        st.structSize = sizeof st;
        n60_graph_get_idle_status(g, &st);
        return st;
    }
    float peak() const {
        float p = 0;
        for (const auto &l : out) for (float v : l) p = std::max(p, std::fabs(v));
        return p;
    }
};

// ---- 1. the production chain ---------------------------------------------------------------------------------

void fullChainAt(double rate) {
    Built ba, bb;
    fullChain(ba, rate, 1024);
    fullChain(bb, rate, 1024);
    Rig a, b;
    check(a.build(ba.finish(), true) && b.build(bb.finish(), false), "build full chain", rate);
    if (a.g == nullptr || b.g == nullptr) return;
    const uint32_t burstBlocks = static_cast<uint32_t>(0.4 * rate / kBlock) + 1;
    n60_idle_status st = a.step(0.5f, true);
    b.step(0.5f, true);
    const uint32_t hold = st.holdFrames;
    check(hold >= static_cast<uint32_t>(0.1 * rate), "hold is at least 100 ms", rate, hold);
    check(hold >= 2048 + 1024, "hold covers the FIR taps", rate, hold);
    const uint32_t silenceBlocks = hold / kBlock + static_cast<uint32_t>(2.0 * rate / kBlock) + 4;
    const uint32_t resumeBlocks = static_cast<uint32_t>(0.2 * rate / kBlock) + 1;
    const uint32_t tailBlocks = 40;
    const uint32_t total = burstBlocks + silenceBlocks + resumeBlocks + tailBlocks;
    float worst = 0, lastLoudB = 0;
    int64_t lastLoudBlock = -1, firstIdleBlock = -1, wakeBlock = -1;
    bool wasIdle = false;
    int64_t lastNonZeroInputBlock = burstBlocks - 1;
    for (uint32_t k = 1; k < total; ++k) {
        const bool burst1 = k < burstBlocks;
        const bool burst2 = k >= burstBlocks + silenceBlocks && k < burstBlocks + silenceBlocks + resumeBlocks;
        const float gain = burst1 || burst2 ? 0.5f : 0.0f;
        const n60_idle_status sa = a.step(gain);
        b.step(gain);
        for (uint32_t c = 0; c < a.lanes; ++c) {
            for (uint32_t i = 0; i < kBlock; ++i) {
                const float d = std::fabs(a.out[c][i] - b.out[c][i]);
                worst = std::max(worst, d);
                if (k >= burstBlocks && k < burstBlocks + silenceBlocks && std::fabs(b.out[c][i]) > kBound) lastLoudBlock = k;
            }
        }
        if (sa.idle != 0 && firstIdleBlock < 0) {
            firstIdleBlock = k;
            lastLoudB = lastLoudBlock >= 0 ? 1.0f : 0.0f;
        }
        if (sa.idle != 0 && wasIdle) check(a.peak() == 0.0f, "idle blocks are exact zeros", rate, a.peak());
        wasIdle = sa.idle != 0;
        if (sa.idle == 0 && firstIdleBlock >= 0 && wakeBlock < 0) wakeBlock = k;
    }
    (void)lastLoudB;
    st = a.step(0.0f);
    check(firstIdleBlock > 0, "the graph entered idle", rate, static_cast<double>(firstIdleBlock));
    // Entry is after the last block in which the twin was above 2^-24, and within the hold of the last non-zero input.
    check(firstIdleBlock > lastLoudBlock, "entry no earlier than the last output above 2^-24", rate, static_cast<double>(firstIdleBlock), static_cast<double>(lastLoudBlock));
    check(firstIdleBlock <= lastNonZeroInputBlock + static_cast<int64_t>(hold / kBlock) + 3, "entry within hold plus two blocks", rate,
          static_cast<double>(firstIdleBlock), static_cast<double>(lastNonZeroInputBlock + hold / kBlock + 3));
    check(wakeBlock == static_cast<int64_t>(burstBlocks + silenceBlocks), "the first non-zero block wakes in the same call", rate, static_cast<double>(wakeBlock));
    check(st.refusedTail == 0, "refusedTail is 0", rate, static_cast<double>(st.refusedTail));
    check(st.entries == 1, "one entry", rate, static_cast<double>(st.entries));
    check(st.idleBlocks > 10, "blocks were skipped", rate, static_cast<double>(st.idleBlocks));
    std::fprintf(stderr, "  full chain %.0f: hold %u frames (%.2f s), entry block %lld, worst diff %g (bound %g), idle blocks %llu\n", rate, hold,
                 hold / rate, static_cast<long long>(firstIdleBlock), worst, kBound, static_cast<unsigned long long>(st.idleBlocks));
    check(worst <= kResume, "output matches the never-idle twin within the resume bound", rate, worst, kResume);
    // Meters and the input-over detector keep running: readbacks equal the twin's.
    float pa = 0, ra = 0, pb = 0, rb = 0;
    for (uint32_t id : {2u, 10u, 18u}) {
        check(n60_graph_read_meter(a.g, id, 0, &pa, &ra) == N60_STATUS_OK && n60_graph_read_meter(b.g, id, 0, &pb, &rb) == N60_STATUS_OK, "meter read", rate, id);
        check(std::fabs(pa - pb) <= 1e-6f && std::fabs(ra - rb) <= 1e-6f, "meter equals the twin's", rate, std::fabs(pa - pb), std::fabs(ra - rb));
    }
    uint64_t oa = 0, ob = 0;
    check(n60_graph_read_input_overs(a.g, 2, 0, &oa) == N60_STATUS_OK && n60_graph_read_input_overs(b.g, 2, 0, &ob) == N60_STATUS_OK && oa == ob && oa > 0,
          "input overs equal the twin's", rate, static_cast<double>(oa), static_cast<double>(ob));
}

// ---- 2. wake on a record and on a publish ---------------------------------------------------------------------

void wakeAt(double rate) {
    Built ba, bb;
    lightChain(ba, rate);
    lightChain(bb, rate);
    Rig a, b;
    check(a.build(ba.finish(), true) && b.build(bb.finish(), false), "build light chain", rate);
    if (a.g == nullptr || b.g == nullptr) return;
    n60_idle_status st = a.step(0.5f);
    b.step(0.5f);
    float worst = 0;
    const auto both = [&](float gain) {
        st = a.step(gain);
        b.step(gain);
        for (uint32_t c = 0; c < a.lanes; ++c) for (uint32_t i = 0; i < kBlock; ++i) worst = std::max(worst, std::fabs(a.out[c][i] - b.out[c][i]));
    };
    for (int k = 0; k < 4; ++k) both(0.5f);
    const uint32_t hold = st.holdFrames;
    const uint32_t settle = hold / kBlock + 6;
    for (uint32_t k = 0; k < settle; ++k) both(0.0f);
    check(st.idle == 1, "light chain idles", rate, st.idle);
    // A record applied during idle wakes the graph and restarts the count.
    n60_param_record rec = {3, 0, 0.5f, 0};
    check(n60_graph_post_params(a.g, &rec, 1) == N60_STATUS_OK && n60_graph_post_params(b.g, &rec, 1) == N60_STATUS_OK, "post", rate);
    both(0.0f);
    check(st.idle == 0 && st.silentFrames == kBlock, "a record wakes the graph", rate, st.idle, st.silentFrames);
    for (uint32_t k = 0; k < settle; ++k) both(0.0f);
    check(st.idle == 1, "it idles again after the hold", rate, st.idle);
    // A publish during idle: the rebuild is not skipped, and the graph idles again afterwards.
    const uint64_t entriesBefore = st.entries;
    check(n60_graph_publish(a.g, bb.finish()) == N60_STATUS_OK && n60_graph_publish(b.g, bb.finish()) == N60_STATUS_OK, "publish", rate);
    bool sawRebuild = false;
    for (uint32_t k = 0; k < settle * 2 + 400; ++k) {
        both(0.0f);
        if ((st.blockers & N60_IDLE_BLOCK_REBUILD) != 0) { sawRebuild = true; check(st.idle == 0, "no idle during a rebuild", rate); }
        n60_graph_collect(a.g);
        n60_graph_collect(b.g);
    }
    check(sawRebuild, "the publish rebuilt from rendering", rate);
    check(st.idle == 1 && st.entries == entriesBefore + 1, "idle again after the rebuild", rate, st.idle, static_cast<double>(st.entries));
    both(0.5f);
    check(st.idle == 0, "music wakes it", rate);
    check(worst <= kResume, "light chain matches the twin through wake, record and publish", rate, worst, kResume);
}

// ---- 3. blockers -----------------------------------------------------------------------------------------------

n60_idle_status runSilence(Rig &r, uint32_t blocks) {
    n60_idle_status st{};
    for (uint32_t k = 0; k < blocks; ++k) st = r.step(0.0f);
    return st;
}

void blockersAt(double rate) {
    // Active generator: renders, never idles; stopping it lets the graph idle after the hold.
    {
        Built b;
        lightChain(b, rate, true);
        Rig r;
        check(r.build(b.finish(), true), "build generator graph", rate);
        if (r.g == nullptr) return;
        n60_idle_status st = runSilence(r, static_cast<uint32_t>(1.5 * rate / kBlock) + 40);
        check(st.idle == 0 && (st.blockers & N60_IDLE_BLOCK_GENERATOR) != 0 && st.idleBlocks == 0, "an active generator blocks idle", rate, st.idle, st.blockers);
        check(r.peak() > 0.0f, "the generator is heard", rate, r.peak());
        n60_param_record rec = {20, 9, 0.0f, 0};
        check(n60_graph_post_params(r.g, &rec, 1) == N60_STATUS_OK, "stop generator", rate);
        st = runSilence(r, static_cast<uint32_t>(2.5 * rate / kBlock) + st.holdFrames / kBlock + 20);
        check(st.idle == 1 && st.blockers == 0, "a stopped generator no longer blocks", rate, st.idle, st.blockers);
    }
    // Policy off never idles, and a graph that was idle returns to rendering when it is switched off.
    {
        Built b;
        lightChain(b, rate);
        Rig r;
        check(r.build(b.finish(), false), "build policy off", rate);
        if (r.g == nullptr) return;
        n60_idle_status st = runSilence(r, static_cast<uint32_t>(1.5 * rate / kBlock) + 40);
        check(st.idle == 0 && st.idleBlocks == 0 && st.entries == 0 && st.policy == 0, "policy off never idles", rate, st.idle);
        n60_graph_set_idle_policy(r.g, 1);
        st = runSilence(r, static_cast<uint32_t>(1.5 * rate / kBlock) + 40);
        check(st.idle == 1, "policy on idles", rate, st.idle);
        n60_graph_set_idle_policy(r.g, 0);
        st = r.step(0.0f);
        check(st.idle == 0 && st.policy == 0, "policy off wakes the graph", rate, st.idle);
    }
}

// ---- 5. per-kind twins (E23 S5c) --------------------------------------------------------------------------------
//
// A stage kind is audited when a graph with it, idling, matches a never-idle twin through a burst, a silence long enough to
// idle and a second burst, enters idle no sooner than the twin's last output above 2^-24, and holds exact zeros while idle.
//
// Frame-grid stages (fftSize > 0, the denoiser): idle blocks skip the stage, so its frame grid (hop position, input and
// overlap ring indices) does not advance, and after resume the burst falls on frames shifted by (skipped frames mod hop)
// against the twin. The state is exact zeros on both sides, so the difference is only the rounding of a radix-2 FFT round trip
// on differently framed data: no more than log2(fftSize) roundings of 2^-24 relative to the signal, so the bound adds
// twinPeak * log2(fftSize) * 2^-24 to kResume. It is 0 when the skip is a whole number of hops (96 kHz here). A state
// residue (gain smoothing, held profile) would show as a difference of the order of the signal, far above this term.

struct TwinResult {
    bool idled = false;
    float worst = 0;
    uint32_t hold = 0;
};

TwinResult twinCase(const char *name, double rate, const std::function<void(Built &)> &make, double silenceSeconds = 0.5, double burstSeconds = 0.3,
                    uint32_t fftSize = 0) {
    gCase = name;
    TwinResult res;
    Built ba, bb;
    for (Built *b : {&ba, &bb}) {
        b->begin(rate, 2);
        b->add(N60_STAGE_SANITISE, 1, {});
        make(*b);
        b->add(N60_STAGE_FINAL_METER, 99, {});
    }
    Rig a, b;
    check(a.build(ba.finish(), true) && b.build(bb.finish(), false), "build", rate);
    if (a.g == nullptr || b.g == nullptr) { gCase = ""; return res; }
    const uint32_t burstBlocks = static_cast<uint32_t>(burstSeconds * rate / kBlock) + 1;
    n60_idle_status st = a.step(0.5f);
    b.step(0.5f);
    res.hold = st.holdFrames;
    const uint32_t silenceBlocks = res.hold / kBlock + static_cast<uint32_t>(silenceSeconds * rate / kBlock) + 4;
    const uint32_t resumeBlocks = static_cast<uint32_t>(0.2 * rate / kBlock) + 1;
    const uint32_t total = burstBlocks + silenceBlocks + resumeBlocks + 40;
    int64_t lastLoud = -1, firstIdle = -1;
    bool wasIdle = false;
    float twinPeak = 0;
    for (uint32_t k = 1; k < total; ++k) {
        const bool loud = k < burstBlocks || (k >= burstBlocks + silenceBlocks && k < burstBlocks + silenceBlocks + resumeBlocks);
        const float gain = loud ? 0.5f : 0.0f;
        st = a.step(gain);
        b.step(gain);
        for (uint32_t c = 0; c < 2; ++c) {
            for (uint32_t i = 0; i < kBlock; ++i) {
                res.worst = std::max(res.worst, std::fabs(a.out[c][i] - b.out[c][i]));
                twinPeak = std::max(twinPeak, std::fabs(b.out[c][i]));
                if (k >= burstBlocks && k < burstBlocks + silenceBlocks && std::fabs(b.out[c][i]) > kBound) lastLoud = k;
            }
        }
        if (st.idle != 0 && firstIdle < 0) firstIdle = k;
        if (st.idle != 0 && wasIdle) check(a.peak() == 0.0f, "idle blocks are exact zeros", rate, a.peak());
        wasIdle = st.idle != 0;
    }
    res.idled = firstIdle > 0;
    check(res.idled, "the graph entered idle", rate, static_cast<double>(firstIdle));
    check(firstIdle > lastLoud, "entry no earlier than the twin's last output above 2^-24", rate, static_cast<double>(firstIdle), static_cast<double>(lastLoud));
    check(st.refusedTail == 0, "refusedTail is 0", rate, static_cast<double>(st.refusedTail));
    const float bound = kResume + (fftSize > 0 ? twinPeak * std::log2(static_cast<float>(fftSize)) * kBound : 0.0f);
    check(res.worst <= bound, "output matches the never-idle twin within the resume bound", rate, res.worst, bound);
    std::fprintf(stderr, "  %-22s %.0f: hold %.2f s, entry block %lld, worst diff %g\n", name, rate, res.hold / rate, static_cast<long long>(firstIdle), res.worst);
    gCase = "";
    return res;
}

std::vector<float> cleanupParams(bool dc, bool infra, float infraHz, float slope, bool notch, float fundamental, float q) {
    std::vector<float> c(26, 0.0f);
    c[0] = dc ? 1.0f : 0.0f; c[1] = infra ? 1.0f : 0.0f; c[2] = infraHz; c[3] = slope; c[4] = notch ? 1.0f : 0.0f; c[5] = fundamental;
    c[6] = 3; c[7] = q; c[9] = 50;
    for (int i = 10; i < 26; ++i) c[i] = -30;
    return c;
}

std::vector<float> routeParams() {
    std::vector<float> p(32, 0.0f);
    for (uint32_t d = 0; d < 2; ++d) {
        for (uint32_t e = 0; e < 8; ++e) p[16 * d + 2 * e] = -1.0f;
        p[16 * d] = static_cast<float>(1 - d);  // swap the lanes
        p[16 * d + 1] = 0.7f;
    }
    return p;
}

void kindsAt(double rate) {
    const uint64_t both = maskOf(0, 2);
    twinCase("crossfeed", rate, [&](Built &b) { b.add(N60_STAGE_CROSSFEED, 20, {0.3f}, 0, 0, 1); });
    twinCase("crosstalk", rate, [&](Built &b) { b.add(N60_STAGE_CROSSTALK, 20, {8, 2, 0.7f, 6, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, -0.3f, 0, 0, 0, 0, 0, 0, 0, -0.3f, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0}, 0, 0, 1); });
    twinCase("headphone", rate, [&](Built &b) {
        b.add(N60_STAGE_HEADPHONE, 20, {-6, 0.5f, 30, 0.09f, 400, 1, -1, 0, 1, 1, 1, 0, 150, 3, 0.7f, 2, 6000, -3, 1.0f}, 0, 0, 1);
    });
    twinCase("pause gate", rate, [&](Built &b) { b.add(N60_STAGE_PAUSE_GATE, 20, {-60, 6, 300, 100, 50}, both); });
    twinCase("frac delay", rate, [&](Built &b) { b.add(N60_STAGE_FRAC_DELAY, 20, {37, 0.3f}, both); });
    twinCase("route", rate, [&](Built &b) { b.add(N60_STAGE_ROUTE, 20, routeParams(), both); });
    twinCase("xover", rate, [&](Built &b) {
        b.add(N60_STAGE_XOVER, 20, {2, 4, 30, 2, 4, 2000, 0, 0, 1, 40, 0.7f, 25, 0.5f, 1, 0, 100, 4, 1.0f}, both);
    });
    twinCase("image", rate, [&](Built &b) { b.add(N60_STAGE_IMAGE, 20, {0, 1, 1, 80, 3000, 0.5f, 1.5f, 1.5f}, 0, 0, 1); });
    twinCase("deess", rate, [&](Built &b) { b.add(N60_STAGE_DEESS, 20, {1, 1500, -3, 1, 2000, -40, 4, -12, 0.5f, 1, 1000, 0}, 0, 0, 1); });
    // Quality 2 is a 4096-point frame (denoiseFft); see the frame-grid note above twinCase.
    twinCase("denoiser", rate, [&](Built &b) { b.add(N60_STAGE_DENOISER, 20, {1, 2, 0, -60, 0, 0, 0, 0, 0}, both); }, 0.5, 0.3, 4096);
    twinCase("two band fir", rate, [&](Built &b) {
        std::vector<float> p = {4, 64, 32, 10};
        const std::vector<float> full = decaying(64, 3, 0.05f), low = decaying(32, 4, 0.05f);
        p.insert(p.end(), full.begin(), full.end());
        p.insert(p.end(), low.begin(), low.end());
        b.add(N60_STAGE_ROOM_FIR_TWO_BAND, 20, p, both);
    });
    twinCase("bass mgmt", rate, [&](Built &b) {
        b.add(N60_STAGE_BASS_MGMT, 20, {20, 0, 1, -1, 20, 0, 0, 0, 1, 0, 20, 6, 0.5f}, maskOf(0, 1));
    });
    twinCase("cleanup", rate, [&](Built &b) { b.add(N60_STAGE_CLEANUP, 20, cleanupParams(true, true, 10, 2, true, 40, 60), 0, 0, 1); });
    twinCase("protection", rate, [&](Built &b) { b.add(N60_STAGE_PROTECTION, 20, {1, -6, 1, 500, 20, 1, 2}, both); });
    twinCase("protection rider", rate, [&](Built &b) {
        b.add(N60_STAGE_PROTECTION, 20, {1, -6, 1, 100, 5, 1, 2, 0, 0, 0, 0, 0, 0, 0, 1, 3, 6, 0, 4}, both);
    });
    twinCase("dyn eq upward", rate, [&](Built &b) {
        b.add(N60_STAGE_DYN_EQ, 20, {1, 0, 40, 0.4f, 6, -40, 3, -12, 100, 1000, 2, -40, 3, 6, 0, 200}, both);
    });
    twinCase("compressor program", rate, [&](Built &b) {
        b.add(N60_STAGE_COMPRESSOR, 20, {-60, 100, 24, 1, 500, 0, 0, 1, 300, 1, 0, 0, 1, 200, 0}, both);
    });
    twinCase("expander", rate, [&](Built &b) {
        b.add(N60_STAGE_EXPANDER, 20, {-50, 2, -20, 5, 500, 1, 100, 0, 1, 200, 300, 0, 0}, both);
    });
}

// E23 S5d: every stage kind a snapshot can hold is audited. The raw kinds below run as another kind (the snapshot maps them),
// so the table is asked only about the kinds a StageRec keeps.
void auditedKinds() {
    gCase = "kind table";
    for (uint32_t k = 1; k <= N60_STAGE_UPMIX; ++k) {  // E14 S4: the last kind (was DITHER, which left UPMIX out)
        switch (k) {
            case N60_STAGE_ROOM_FIR: case N60_STAGE_SPEAKER_IR: case N60_STAGE_CORE_DYNAMICS: case N60_STAGE_OUTPUT_GAIN:
            case N60_STAGE_FINAL_SANITISE: case N60_STAGE_FINAL_METER: case N60_STAGE_DRIVER_FIR: case N60_STAGE_DRIVER_FIR_TWO_BAND:
            case N60_STAGE_LANE_DELAY: case N60_STAGE_PROBE_FEED: continue;
            default: break;
        }
        // ABI v55 (E23 S9): SYMMETRY (20) and the DELTA pair (50, 51) are retired, and in v65 (E38 S20) DYN_RESTORE (58);
        // G113: they are checked below, not skipped.
        if (n60::isRetiredStageKind(k)) continue;
        check(n60::idleClassOf(k) != n60::IdleClass::Unaudited, "a real stage kind is audited", static_cast<double>(k));
    }
    check(n60::idleClassOf(0) == n60::IdleClass::Unaudited, "an unknown kind refuses idle", 0);
    gCase = "";
}

// E23 S9 (G113): a retired kind number is never reused. Each one refuses idle, and a description naming it is refused by
// validate and build at the current ABI (N60_GRAPH_ABI_VERSION) at every standard rate, whatever its parameters, so a new
// kind put on one of these numbers fails here and cannot hide behind the audited-kinds skip above.
void retiredKindsNeverReused() {
    gCase = "retired kinds";
    const uint32_t expected[] = {20u, 50u, 51u, 58u};  // E38 S20 (ABI v65): 58, the dynamics restore's gain engine
    uint32_t listed = 0;
    for (uint32_t k = 0; k <= N60_STAGE_DITHER + 8u; ++k) listed += n60::isRetiredStageKind(k) ? 1u : 0u;
    check(listed == 4u, "exactly the four retired kinds are listed", listed);
    for (uint32_t kind : expected) {
        check(n60::isRetiredStageKind(kind), "listed as retired", kind);
        check(n60::idleClassOf(kind) == n60::IdleClass::Unaudited, "a retired kind refuses idle", kind);
        for (double rate : kRates) {
            // 14: shaped like a real v64 DYN_RESTORE description (the gain engine's parameter count).
            for (uint32_t paramCount : {0u, 1u, 4u, 14u}) {
                float params[14] = {1.0f, 1.0f, 1.0f, 1.0f, 1.0f, 1.0f, 1.0f, 1.0f, 1.0f, 1.0f, 1.0f, 1.0f, 1.0f, 1.0f};
                n60_stage_desc st[2] = {};
                st[0].structSize = sizeof(n60_stage_desc);
                st[0].kind = kind;
                st[0].stageId = 1;
                st[0].laneA = N60_LANE_ALL;
                st[0].paramCount = paramCount;
                st[0].params = paramCount ? params : nullptr;
                st[1].structSize = sizeof(n60_stage_desc);
                st[1].kind = N60_STAGE_GAIN;
                st[1].stageId = 2;
                st[1].laneA = N60_LANE_ALL;
                st[1].paramCount = 1;
                st[1].params = params;
                n60_graph_desc d{};
                d.structSize = sizeof(n60_graph_desc);
                d.abiVersion = N60_GRAPH_ABI_VERSION;
                d.sampleRate = rate;
                d.maxBlockFrames = 256;
                d.inputChannels = 2;
                d.outputChannels = 2;
                d.stageCount = 2;
                d.stages = st;
                check(n60_graph_validate(&d) == N60_STATUS_BAD_ARGUMENT, "validate refuses a retired kind", kind);
                n60_graph *g = nullptr;
                check(n60_graph_build(&d, &g) == N60_STATUS_BAD_ARGUMENT && g == nullptr, "build refuses a retired kind", kind);
                if (g) n60_graph_retire(g);
                // The same description without the retired stage builds, so the refusal is the kind's alone.
                d.stages = &st[1];
                d.stageCount = 1;
                check(n60_graph_validate(&d) == N60_STATUS_OK, "the description is otherwise valid", rate);
            }
        }
    }
    gCase = "";
}

// ---- 6. the last four kinds (E23 S5d) ---------------------------------------------------------------------------

// LOUDNESS: 32 live values. Parts are chosen by the three flags; the rest are mid-range valid values.
std::vector<float> loudnessParams(bool match, bool gate, bool contour, bool perBand, bool integrated, bool leveler, bool voiceGate) {
    return {match ? 1.0f : 0.0f, gate ? 1.0f : 0.0f, -16, 10, 0.3f, 1, contour ? 1.0f : 0.0f, 1, perBand ? 1.0f : 0.0f,
            integrated ? 1.0f : 0.0f, 80, 10, 3, 0.5f, leveler ? 1.0f : 0.0f, voiceGate ? 1.0f : 0.0f, 200, 4000, 10, 2, 6, 100, 100,
            500, -50, 1, 6, 10, 800, 0.2f, 0.8f, 0.5f};
}

// MULTIBAND: the 29-value block (three bands, kernel layout) with the given make-up and auto-release flags.
std::vector<float> multibandParams(bool on, float makeup, bool autoRelease) {
    return {on ? 1.0f : 0.0f, 120, 3000, 0, 0,                                // on, corners, slopes
            -40, -40, -40, 4, 4, 4, 5, 5, 5, 300, 300, 300, 6, 6, 6,         // threshold, ratio, attack, release, knee
            80, 0, 0, makeup, 0, -makeup, autoRelease ? 1.0f : 0.0f, 0, autoRelease ? 1.0f : 0.0f};
}

// The 44-value block: RMS detection on band 0, a lookahead of 128 frames and the band-pass tree.
std::vector<float> multibandTree() {
    std::vector<float> p = multibandParams(true, 1.5f, false);
    // bypass 3, solo 3, listen 3, detector 3 (band 0 on RMS), then the window ms, the lookahead frames and the split mode
    const float tail[] = {0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 100, 128, 1};
    p.insert(p.end(), tail, tail + 15);
    return p;
}

// BINAURAL for two sources on two ear lanes: `taps` early taps, an optional late tail and optional elevation set.
std::vector<float> binauralParams(uint32_t taps, uint32_t tailTaps, bool elevation) {
    const uint32_t n = 2;
    std::vector<float> p = {0, 0, 0, static_cast<float>(taps), 1, 0, 0, 0, -1, 0, static_cast<float>(tailTaps), elevation ? 1.0f : 0.0f};
    const std::vector<float> early = decaying(n * 2 * taps, 41, 0.3f);
    p.insert(p.end(), early.begin(), early.end());
    if (tailTaps != 0) {
        const std::vector<float> tail = decaying(n * 2 * tailTaps, 42, 0.05f);
        p.insert(p.end(), tail.begin(), tail.end());
    }
    if (elevation) {
        p.insert(p.end(), {0.0f, 0.0f, 3.5f, 7.25f, 0.0f, 10.0f});  // pitch of set 0, step, one delay per (source, ear)
    }
    return p;
}

void lastKindsAt(double rate) {
    const uint64_t both = maskOf(0, 2);
    twinCase("stereo crossover LR24", rate, [&](Built &b) { b.add(N60_STAGE_STEREO_CROSSOVER, 20, {900, 0, 0, 1, 0, 1, 80, 0.7f}, 0, 0, 1); });
    twinCase("stereo crossover 12 values", rate, [&](Built &b) {
        b.add(N60_STAGE_STEREO_CROSSOVER, 20, {70, 0, 0, 0.8f, 1, 0, 80, 0.7f, N60_GRAPH_FILTER_LINKWITZ_RILEY, 8, N60_GRAPH_FILTER_BUTTERWORTH, 6}, 0, 0, 1);
    });
    twinCase("multiband", rate, [&](Built &b) { b.add(N60_STAGE_MULTIBAND, 20, multibandParams(true, 3.0f, false), 0, 0, 1); });
    twinCase("multiband auto release", rate, [&](Built &b) { b.add(N60_STAGE_MULTIBAND, 20, multibandParams(true, -2.0f, true), 0, 0, 1); });
    twinCase("multiband tree, rms, lookahead", rate, [&](Built &b) { b.add(N60_STAGE_MULTIBAND, 20, multibandTree(), 0, 0, 1); });
    twinCase("multiband off", rate, [&](Built &b) { b.add(N60_STAGE_MULTIBAND, 20, multibandParams(false, 0.0f, false), 0, 0, 1); });
    twinCase("binaural early", rate, [&](Built &b) { b.add(N60_STAGE_BINAURAL, 20, binauralParams(64, 0, false), both, 0, 1); });
    twinCase("binaural tail", rate, [&](Built &b) { b.add(N60_STAGE_BINAURAL, 20, binauralParams(1200, 2000, false), both, 0, 1); });
    twinCase("binaural elevation", rate, [&](Built &b) { b.add(N60_STAGE_BINAURAL, 20, binauralParams(128, 0, true), both, 0, 1); });
    twinCase("loudness off", rate, [&](Built &b) { b.add(N60_STAGE_LOUDNESS, 20, loudnessParams(false, false, false, false, false, false, false), 0, 0, 1); });
    twinCase("loudness leveler", rate, [&](Built &b) { b.add(N60_STAGE_LOUDNESS, 20, loudnessParams(false, false, false, false, false, true, true), 0, 0, 1); });
}

// The long ones: the match measurement alone needs 90 s of silence, so these run on the two ends of the rate range only (a full run at all eight rates took over ten minutes).
void loudnessAt(double rate) {
    twinCase("loudness match, gate off, contour per band integrated, leveler", rate, [&](Built &b) {
        b.add(N60_STAGE_LOUDNESS, 20, loudnessParams(true, false, true, true, true, true, false), 0, 0, 1);
    }, 0.5, 0.5);
    twinCase("loudness contour per band, calibrated seat level", rate, [&](Built &b) {  // E30 S4
        auto p = loudnessParams(false, false, true, true, false, false, false);
        p[9] = 2;
        p.push_back(0);
        p.push_back(60);
        b.add(N60_STAGE_LOUDNESS, 20, p, 0, 0, 1);
    });
    twinCase("loudness match gated, simple contour", rate, [&](Built &b) {
        b.add(N60_STAGE_LOUDNESS, 20, loudnessParams(true, true, true, false, false, false, false), 0, 0, 1);
    }, 0.5, 0.5);
}

// G65: how long idle entry waits with the loudness match on. Measured at every rate from the graph's own hold (no rendering):
// the measurement alone is 30 time constants of 3 s, so entry waits minutes at every rate, not the 90 s first estimated.
void loudnessHoldAt(double rate) {
    struct Case { const char *name; bool match, gate, contour, perBand, integrated, leveler; };
    const Case cases[] = {{"match only", true, false, false, false, false, false},
                          {"match gated, simple contour", true, true, true, false, false, false},
                          {"match, per band integrated, leveler", true, false, true, true, true, true}};
    for (const Case &c : cases) {
        gCase = c.name;
        Built b;
        b.begin(rate, 2);
        b.add(N60_STAGE_SANITISE, 1, {});
        b.add(N60_STAGE_LOUDNESS, 20, loudnessParams(c.match, c.gate, c.contour, c.perBand, c.integrated, c.leveler, false), 0, 0, 1);
        Rig r;
        check(r.build(b.finish(), true), "build loudness hold", rate);
        if (r.g == nullptr) continue;
        const n60_idle_status st = r.step(0.5f);
        const double seconds = st.holdFrames / rate;
        std::fprintf(stderr, "  loudness hold %-36s %.0f: %.1f s\n", c.name, rate, seconds);
        const double settle = n60_graph_debug_idle_settle_frames(r.g) / rate;
        check(seconds < 5.0, "the match measurement no longer holds up the rest (S5e)", rate, seconds);
        check(settle > 60.0 && settle < 400.0, "the match settle wait is minutes (G65), bounded", rate, settle);
    }
    gCase = "";
}

// The worst-case cascade (G63): the slowest members of several kinds in series. The graph tail is structural + 2 x the
// slowest, and the cascade of recursive stages must still be at rest when it idles.
void cascadeAt(double rate) {
    const uint64_t both = maskOf(0, 2);
    twinCase("cascade", rate, [&](Built &b) {
        b.add(N60_STAGE_CLEANUP, 20, cleanupParams(true, true, 10, 2, true, 40, 30), 0, 0, 1);
        b.add(N60_STAGE_PEQ, 21, {0, 20, 12, 0.5f, 1, 60, 6, 0.4f});
        b.add(N60_STAGE_DYN_EQ, 22, {1, 0, 40, 0.4f, 6, -40, 3, -12, 100, 1000, 2, -40, 3, 6, 0, 200}, both);
        b.add(N60_STAGE_COMPRESSOR, 23, {-60, 100, 24, 1, 500, 0, 0, 1, 300, 1, 0, 0, 1, 200, 0}, both);
        b.add(N60_STAGE_EXPANDER, 24, {-50, 2, -20, 5, 500, 1, 100, 0, 1, 200, 300, 0, 0}, both);
        b.add(N60_STAGE_PROTECTION, 25, {1, -6, 1, 500, 20, 1, 2}, both);
    }, 0.5, 0.5);
}

// 1 s and 60 s of silence on the light chain: resume stays within the bound however long the stages were skipped.
void longResumeAt(double rate, double seconds) {
    char name[48];
    std::snprintf(name, sizeof name, "light chain, %.0f s silence", seconds);
    gCase = name;
    Built ba, bb;
    lightChain(ba, rate);
    lightChain(bb, rate);
    Rig a, b;
    check(a.build(ba.finish(), true) && b.build(bb.finish(), false), "build", rate);
    if (a.g == nullptr || b.g == nullptr) { gCase = ""; return; }
    float worst = 0;
    n60_idle_status st{};
    const auto both = [&](float gain) {
        st = a.step(gain);
        b.step(gain);
        for (uint32_t c = 0; c < 2; ++c) for (uint32_t i = 0; i < kBlock; ++i) worst = std::max(worst, std::fabs(a.out[c][i] - b.out[c][i]));
    };
    for (uint32_t k = 0; k < 40; ++k) both(0.5f);
    const uint32_t silence = static_cast<uint32_t>(seconds * rate / kBlock);
    for (uint32_t k = 0; k < silence; ++k) both(0.0f);
    check(st.idle == 1 && st.entries == 1, "idle through the silence", rate, st.idle, static_cast<double>(st.entries));
    for (uint32_t k = 0; k < 60; ++k) both(0.5f);
    for (uint32_t k = 0; k < 60; ++k) both(0.0f);
    check(worst <= kResume, "resume within the bound", rate, worst, kResume);
    gCase = "";
}

// The tail follows a live parameter edit, one stage at a time (G63): a longer release lengthens the graph tail and putting
// it back restores it.
void incrementalAt(double rate) {
    gCase = "incremental tails";
    Built b;
    lightChain(b, rate);
    Rig r;
    check(r.build(b.finish(), true), "build", rate);
    if (r.g == nullptr) { gCase = ""; return; }
    const uint32_t t0 = r.step(0.0f).tailFrames;
    const uint32_t s0 = n60_graph_debug_idle_settle_frames(r.g);
    n60_param_record rec = {9, 4, 2000.0f, 0};
    check(n60_graph_post_params(r.g, &rec, 1) == N60_STATUS_OK, "post", rate);
    const uint32_t t1 = r.step(0.0f).tailFrames;
    const uint32_t s1 = n60_graph_debug_idle_settle_frames(r.g);
    check(t1 == t0, "a release is not in the audible wait (S5e)", rate, t0, t1);
    check(s1 > s0, "a longer release lengthens the settle wait", rate, s0, s1);
    rec.value = 10.0f;
    check(n60_graph_post_params(r.g, &rec, 1) == N60_STATUS_OK, "post back", rate);
    const uint32_t t2 = r.step(0.0f).tailFrames;
    check(t2 == t0 && n60_graph_debug_idle_settle_frames(r.g) == s0, "putting it back restores the waits", rate, t0, t2);
    gCase = "";
}

// ---- 5. two worker threads (G64) -------------------------------------------------------------------------------

// Lock-free worker host: the wake (render thread) bumps an epoch; each worker yields until it changes, then joins the
// callback's jobs. No mutex or condition variable, so the render thread stays nonblocking under RealtimeSanitizer.
struct SpinWorkers {
    n60_graph *g = nullptr;
    std::atomic<uint64_t> epoch{0};
    std::atomic<bool> quit{false};
    std::vector<std::thread> threads;
    static void wake(void *ctx, uint32_t) { static_cast<SpinWorkers *>(ctx)->epoch.fetch_add(1, std::memory_order_release); }
    void start(n60_graph *graph, uint32_t workers) {
        g = graph;
        n60_graph_set_wake(g, &SpinWorkers::wake, this);
        n60_graph_set_workers(g, workers);
        for (uint32_t w = 1; w <= workers; ++w) {
            threads.emplace_back([this, w] {
                n60::ScopedFlushToZero ftz;  // host duty (graph.h): workers run with flush-to-zero, as the render thread does
                uint64_t seen = 0;
                while (!quit.load(std::memory_order_acquire)) {
                    const uint64_t now = epoch.load(std::memory_order_acquire);
                    if (now == seen) { std::this_thread::yield(); continue; }
                    seen = now;
                    n60_graph_worker_run(g, w);
                }
            });
        }
    }
    void stop() {
        n60_graph_set_workers(g, 0);
        quit.store(true, std::memory_order_release);
        for (auto &t : threads) t.join();
        threads.clear();
        n60_graph_set_wake(g, nullptr, nullptr);
    }
};

n60_graph_parallel_stats parallelStats(n60_graph *g) {
    n60_graph_parallel_stats s;
    std::memset(&s, 0, sizeof s);
    s.structSize = sizeof s;
    n60_graph_read_parallel(g, &s);
    return s;
}

void twoWorkersAt(double rate) {
    gCase = "two workers";
    Built ba, bb;
    fullChain(ba, rate, 1024);
    fullChain(bb, rate, 1024);
    Rig a, b;
    check(a.build(ba.finish(), true) && b.build(bb.finish(), false), "build", rate);
    if (a.g == nullptr || b.g == nullptr) { gCase = ""; return; }
    SpinWorkers host;
    host.start(a.g, 2);
    const uint32_t burstBlocks = static_cast<uint32_t>(0.3 * rate / kBlock) + 1;
    n60_idle_status st = a.step(0.5f, true);
    b.step(0.5f, true);
    const uint32_t settle = std::max(n60_graph_debug_idle_settle_frames(a.g), st.holdFrames);  // workers may run while settling
    const uint32_t silenceBlocks = settle / kBlock + static_cast<uint32_t>(1.0 * rate / kBlock) + 4;
    const uint32_t resumeBlocks = burstBlocks;
    const uint32_t total = burstBlocks + silenceBlocks + resumeBlocks + 20;
    float worst = 0;
    bool enteredIdle = false, zerosWhileIdle = true, wokeWhileIdle = false, resumed = false;
    uint64_t phasesBeforeIdle = 0;
    for (uint32_t k = 1; k < total; ++k) {
        const bool loud = k < burstBlocks || (k >= burstBlocks + silenceBlocks && k < burstBlocks + silenceBlocks + resumeBlocks);
        const n60_graph_parallel_stats before = parallelStats(a.g);
        const n60_idle_status sa = a.step(loud ? 0.5f : 0.0f);
        b.step(loud ? 0.5f : 0.0f);
        const n60_graph_parallel_stats after = parallelStats(a.g);
        for (uint32_t c = 0; c < a.lanes; ++c)
            for (uint32_t i = 0; i < kBlock; ++i) worst = std::max(worst, std::fabs(a.out[c][i] - b.out[c][i]));
        if (sa.idle != 0) {
            if (!enteredIdle) phasesBeforeIdle = before.parallelPhases;
            enteredIdle = true;
            if (st.idle != 0 && a.peak() != 0.0f) zerosWhileIdle = false;  // the entry block is a render (<= 2^-24)
            // A settled block that stays idle must not wake the workers (S5e: settling stages keep their job schedule).
            if (after.wakes != before.wakes && st.idle != 0 && sa.silentFrames > settle + kBlock) wokeWhileIdle = true;
        } else if (enteredIdle) {
            resumed = true;
        }
        st = sa;
    }
    const n60_graph_parallel_stats end = parallelStats(a.g);
    host.stop();
    check(enteredIdle, "the two-worker graph entered idle", rate);
    check(zerosWhileIdle, "idle blocks are exact zeros with workers", rate);
    check(!wokeWhileIdle, "an idle block wakes no worker", rate);
    check(resumed, "the two-worker graph resumed", rate);
    check(phasesBeforeIdle > 0 && end.parallelPhases > phasesBeforeIdle, "parallel phases ran before and after idle", rate,
          static_cast<double>(phasesBeforeIdle), static_cast<double>(end.parallelPhases));
    check(worst <= kResume, "two workers match the single-threaded never-idle twin within the resume bound", rate, worst, kResume);
    std::fprintf(stderr, "  two workers %.0f: phases %llu, on workers %llu, late joins %llu, worst diff %g\n", rate,
                 static_cast<unsigned long long>(end.parallelPhases), static_cast<unsigned long long>(end.jobsOnWorkers),
                 static_cast<unsigned long long>(end.lateJoins), worst);
    gCase = "";
}

// ---- 4. NaN, allocation, status ---------------------------------------------------------------------------------

void nanAndAllocAt(double rate) {
    Built ba, bb;
    lightChain(ba, rate);
    lightChain(bb, rate);
    Rig a, b;
    check(a.build(ba.finish(), true) && b.build(bb.finish(), false), "build", rate);
    if (a.g == nullptr || b.g == nullptr) return;
    n60_idle_status st = runSilence(a, static_cast<uint32_t>(1.5 * rate / kBlock) + 40);
    runSilence(b, static_cast<uint32_t>(1.5 * rate / kBlock) + 40);
    check(st.idle == 1, "idle before NaN", rate, st.idle);
    armed.store(true);
    allocs.store(0);
    for (int k = 0; k < 8; ++k) a.step(0.0f);
    armed.store(false);
    check(allocs.load() == 0, "no allocation in idle blocks", rate, static_cast<double>(allocs.load()));
    st = a.step(0.0f, false, std::nanf(""));
    b.step(0.0f, false, std::nanf(""));
    check(st.idle == 0, "NaN is not silence", rate, st.idle);
    check(!std::isnan(a.out[0][0]) && !std::isnan(a.out[1][3]), "NaN is sanitised", rate);
    check(n60_graph_get_idle_status(a.g, nullptr) == N60_STATUS_BAD_ARGUMENT, "null status", rate);
    n60_idle_status small{};
    small.structSize = 4;
    check(n60_graph_get_idle_status(a.g, &small) == N60_STATUS_BAD_ARGUMENT, "short struct", rate);
    // -0.0 is silence.
    st = runSilence(a, static_cast<uint32_t>(1.5 * rate / kBlock) + 40);
    check(st.idle == 1, "idles again", rate, st.idle);
    const float negZero = -0.0f;
    st = a.step(0.0f, false, negZero);  // firstSample 0 means "no override"; -0.0 == 0.0, so this block is all +0
    check(st.idle == 1, "silent block keeps idle", rate, st.idle);
}

// ---- 4b. a bound host processor and the howl guard (E23 G126, ABI v76) --------------------------------------

struct Host {
    int quiet = 1;
    uint32_t calls = 0;
};
int passProcessor(void *context, const float *const *in, float *const *out, uint32_t channels, uint32_t frames) {
    ++static_cast<Host *>(context)->calls;
    for (uint32_t c = 0; c < channels; ++c) {
        if (out[c] != in[c]) std::memmove(out[c], in[c], frames * sizeof(float));
    }
    return 1;
}
int hostQuiet(void *context) { return static_cast<Host *>(context)->quiet; }

std::vector<float> guardParams(float errorLane, float referenceLane) {
    std::vector<float> g(28, -100.0f);
    const float head[12] = {errorLane, referenceLane, 6, 3, 6, 6, 3, 0.9f, -60, 0.005f, 0, 0};
    std::copy(head, head + 12, g.begin());
    return g;
}

void hostedAt(double rate) {
    const uint32_t blocks = static_cast<uint32_t>(1.5 * rate / kBlock) + 40;
    // The guard over an anti-noise lane alone does not block; one that listens to a microphone or reference lane does.
    const float inputs[3][2] = {{-1, -1}, {0, -1}, {-1, 0}};
    for (const auto &in : inputs) {
        Built b;
        b.begin(rate, 2);
        b.add(N60_STAGE_SANITISE, 1, {});
        b.add(N60_STAGE_ANC_GUARD, 700, guardParams(in[0], in[1]), 0, 1);
        Rig r;
        check(r.build(b.finish(), true), "build guard graph", rate);
        if (r.g == nullptr) return;
        const n60_idle_status st = runSilence(r, blocks);
        if (in[0] < 0 && in[1] < 0) {
            check(st.idle == 1 && st.blockers == 0, "a guard on the anti-noise lane alone idles", rate, st.idle, st.blockers);
        } else {
            check(st.idle == 0 && (st.blockers & N60_IDLE_BLOCK_ANC) != 0, "a listening guard blocks idle", rate, st.idle, st.blockers);
        }
    }
    const TwinResult guard = twinCase("howl guard", rate, [](Built &b) { b.add(N60_STAGE_ANC_GUARD, 700, guardParams(-1, -1), 0, 1); });
    check(guard.idled && guard.worst <= kResume, "the guard resumes like a twin that never idled", rate, guard.idled, guard.worst);

    // A bound processor blocks unless it registered a quiescence query that says yes.
    Built b;
    b.begin(rate, 2);
    b.add(N60_STAGE_SANITISE, 1, {});
    b.add(N60_STAGE_EXTERNAL, 730, {1}, 0x3);
    Rig r;
    check(r.build(b.finish(), true), "build external graph", rate);
    if (r.g == nullptr) return;
    Host host;
    check(n60_graph_set_external_quiescence(r.g, hostQuiet) != N60_STATUS_OK, "a query needs a processor", rate);
    check(n60_graph_set_external_processor(r.g, passProcessor, &host, 2) == N60_STATUS_OK, "register", rate);
    n60_idle_status st = runSilence(r, blocks);
    check(st.idle == 0 && (st.blockers & N60_IDLE_BLOCK_EXTERNAL) != 0, "no query: blocked", rate, st.idle, st.blockers);
    check(n60_graph_set_external_quiescence(r.g, hostQuiet) == N60_STATUS_OK, "register query", rate);
    st = runSilence(r, blocks);
    check(st.idle == 1 && st.blockers == 0, "a quiescent processor idles", rate, st.idle, st.blockers);
    const uint32_t calls = host.calls;
    st = runSilence(r, 8);
    check(host.calls == calls, "idle blocks do not call the processor", rate, host.calls, calls);
    host.quiet = 0;
    st = r.step(0.0f);
    check(st.idle == 0 && (st.blockers & N60_IDLE_BLOCK_EXTERNAL) != 0 && host.calls == calls + 1,
          "work to do wakes the graph and is called in the same block", rate, st.idle, host.calls - calls);
    host.quiet = 1;
    st = runSilence(r, blocks);
    check(st.idle == 1, "idle again", rate, st.idle);
    check(n60_graph_set_external_processor(r.g, passProcessor, &host, 2) == N60_STATUS_OK, "register again", rate);
    st = r.step(0.0f);
    check(st.idle == 0 && (st.blockers & N60_IDLE_BLOCK_EXTERNAL) != 0, "a new registration drops the old query", rate, st.idle, st.blockers);
    n60_graph_set_external_processor(r.g, nullptr, nullptr, 0);
}

}  // namespace

// ---- E14 S4 (G8): the upmix keeps running while idle ----------------------------------------------------------
//
// UPMIX is class Keep: on the idle path it runs on the zero lanes, so its STFT frame grid, smoothed statistics, strength
// ramp and pass-through counters advance exactly as in the never-idle twin, while the PEQ after it is skipped. Its tail
// (STFT flush and decorrelator decay) holds entry until its output is exact zero. Checked with stereo on the front pair
// (upmixing) and with noise on every lane (passing through, which returns to the upmix during the silence): idle blocks are
// exact zeros, the output matches the twin within the resume bound, and the upmix readback equals the twin's at the end.
void upmixIdleAt(double rate) {
    const float roles[6] = {N60_ROLE_FRONT_LEFT, N60_ROLE_FRONT_RIGHT, N60_ROLE_FRONT_CENTER,
                            N60_ROLE_LFE,        N60_ROLE_SIDE_LEFT,   N60_ROLE_SIDE_RIGHT};
    for (int multichannel = 0; multichannel < 2; ++multichannel) {
        gCase = multichannel ? "upmix passing through" : "upmix stereo";
        Built ba, bb;
        for (Built *b : {&ba, &bb}) {
            b->begin(rate, 6);
            b->add(N60_STAGE_SANITISE, 1, {});
            b->add(N60_STAGE_METER_IN, 2, {1, 0});
            std::vector<float> p = {1.0f, 7.0f};
            p.insert(p.end(), roles, roles + 6);
            b->add(N60_STAGE_UPMIX, 20, p, maskOf(0, 6));
            b->add(N60_STAGE_PEQ, 21, {0, 120, 6, 1.5f});
            b->add(N60_STAGE_FINAL_METER, 99, {});
        }
        Rig a, b;
        check(a.build(ba.finish(), true) && b.build(bb.finish(), false), "build", rate);
        if (a.g == nullptr || b.g == nullptr) { gCase = ""; return; }
        a.loudLanes = b.loudLanes = multichannel ? ~0ull : 0x3ull;
        const uint32_t burstBlocks = static_cast<uint32_t>(0.6 * rate / kBlock) + 1;
        n60_idle_status st = a.step(0.5f);
        b.step(0.5f);
        const uint32_t hold = st.holdFrames;
        const uint32_t silenceBlocks = hold / kBlock + static_cast<uint32_t>(0.5 * rate / kBlock) + 4;
        const uint32_t resumeBlocks = static_cast<uint32_t>(0.4 * rate / kBlock) + 1;
        const uint32_t total = burstBlocks + silenceBlocks + resumeBlocks + 40;
        int64_t lastLoud = -1, firstIdle = -1;
        bool wasIdle = false;
        float worst = 0;
        double surround = 0;
        for (uint32_t k = 1; k < total; ++k) {
            const bool loud = k < burstBlocks || (k >= burstBlocks + silenceBlocks && k < burstBlocks + silenceBlocks + resumeBlocks);
            st = a.step(loud ? 0.5f : 0.0f);
            b.step(loud ? 0.5f : 0.0f);
            for (uint32_t c = 0; c < 6; ++c) {
                for (uint32_t i = 0; i < kBlock; ++i) {
                    worst = std::max(worst, std::fabs(a.out[c][i] - b.out[c][i]));
                    if (k >= burstBlocks && k < burstBlocks + silenceBlocks && std::fabs(b.out[c][i]) > kBound) lastLoud = k;
                    if (c == 4 && k + 40 >= total) surround += static_cast<double>(a.out[c][i]) * a.out[c][i];
                }
            }
            if (st.idle != 0 && firstIdle < 0) firstIdle = k;
            // The tail's claim: from entry to the end of the silence the never-idle twin's output is already exact zero.
            if (firstIdle >= 0 && k < burstBlocks + silenceBlocks) {
                float twin = 0;
                for (uint32_t c = 0; c < 6; ++c) for (uint32_t i = 0; i < kBlock; ++i) twin = std::max(twin, std::fabs(b.out[c][i]));
                check(twin == 0.0f, "the never-idle twin is exact zero once the graph is idle", rate, twin);
            }
            if (st.idle != 0 && wasIdle) check(a.peak() == 0.0f, "idle blocks are exact zeros", rate, a.peak());
            wasIdle = st.idle != 0;
        }
        check(firstIdle > 0, "the graph entered idle", rate, static_cast<double>(firstIdle));
        check(firstIdle > lastLoud, "entry no earlier than the twin's last output above 2^-24", rate, static_cast<double>(firstIdle),
              static_cast<double>(lastLoud));
        check(st.refusedTail == 0 && st.entries == 1, "one entry, nothing refused", rate, static_cast<double>(st.entries));
        check(worst <= kResume, "output matches the never-idle twin within the resume bound", rate, worst, kResume);
        check(surround > 0.0, "the side lane carries signal after the resume", rate);
        n60_upmix_readback ra{}, rb{};
        ra.structSize = rb.structSize = sizeof ra;
        check(n60_graph_read_upmix(a.g, 20, &ra) == N60_STATUS_OK && n60_graph_read_upmix(b.g, 20, &rb) == N60_STATUS_OK, "read upmix", rate);
        check(ra.state == rb.state && ra.passMix == rb.passMix && ra.strength == rb.strength && ra.passEngagements == rb.passEngagements,
              "upmix readback equals the twin's", rate, ra.state, rb.state);
        check(ra.passEngagements == (multichannel ? 2u : 0u), "pass-through engagements", rate, static_cast<double>(ra.passEngagements));
        std::fprintf(stderr, "  %-22s %.0f: hold %.2f s, entry block %lld, worst diff %g\n", gCase, rate, hold / rate,
                     static_cast<long long>(firstIdle), worst);
        gCase = "";
    }
}

// ---- E38 S18: the HPR dynamics restore keeps running while idle -----------------------------------------------------
//
// DYN_RESTORE_HPR is class Keep (its STFT grids are not shift-invariant): on the idle path it runs on the zero lanes so its
// grids, loudness history and ceiling advance exactly as in the never-idle twin, while the stage after it (a PEQ) is
// skipped. Its tail (latency, look-ahead and two stage-A frames) holds entry until the twin's output is exact zero.
void restoreHprIdleAt(double rate) {
    gCase = "dynamics restore hpr";
    n60_restore_hpr_settings hs{};
    hs.structSize = sizeof hs;
    n60_restore_hpr_default_settings(&hs);
    hs.attacks = 1.0f;
    hs.contrast = 1.0f;
    std::vector<float> hp(N60_RESTORE_HPR_PARAM_COUNT);
    n60_restore_hpr_build_params(&hs, rate, hp.data(), N60_RESTORE_HPR_PARAM_COUNT, nullptr);
    Built ba, bb;
    for (Built *b : {&ba, &bb}) {
        b->begin(rate, 2);
        b->add(N60_STAGE_SANITISE, 1, {});
        b->add(N60_STAGE_DYN_RESTORE_HPR, 20, hp, maskOf(0, 2));  // alone: a biquad's unflushed tail would not reach exact zero in 0.6 s
        b->add(N60_STAGE_FINAL_METER, 99, {});
    }
    Rig a, b;
    check(a.build(ba.finish(), true) && b.build(bb.finish(), false), "build", rate);
    if (a.g == nullptr || b.g == nullptr) { gCase = ""; return; }
    const uint32_t burstBlocks = static_cast<uint32_t>(0.6 * rate / kBlock) + 1;
    n60_idle_status st = a.step(0.5f);
    b.step(0.5f);
    const uint32_t hold = st.holdFrames;
    const uint32_t silenceBlocks = hold / kBlock + static_cast<uint32_t>(0.5 * rate / kBlock) + 4;
    const uint32_t resumeBlocks = static_cast<uint32_t>(0.4 * rate / kBlock) + 1;
    const uint32_t total = burstBlocks + silenceBlocks + resumeBlocks;  // ends loud: a second silence would re-enter idle
    int64_t lastLoud = -1, firstIdle = -1;
    bool wasIdle = false;
    float worst = 0;
    for (uint32_t k = 1; k < total; ++k) {
        const bool loud = k < burstBlocks || (k >= burstBlocks + silenceBlocks && k < burstBlocks + silenceBlocks + resumeBlocks);
        st = a.step(loud ? 0.5f : 0.0f);
        b.step(loud ? 0.5f : 0.0f);
        for (uint32_t c = 0; c < 2; ++c) {
            for (uint32_t i = 0; i < kBlock; ++i) {
                worst = std::max(worst, std::fabs(a.out[c][i] - b.out[c][i]));
                if (k >= burstBlocks && k < burstBlocks + silenceBlocks && std::fabs(b.out[c][i]) > kBound) lastLoud = k;
            }
        }
        if (st.idle != 0 && firstIdle < 0) firstIdle = k;
        if (firstIdle >= 0 && k < burstBlocks + silenceBlocks) {
            float twin = 0;
            for (uint32_t c = 0; c < 2; ++c) for (uint32_t i = 0; i < kBlock; ++i) twin = std::max(twin, std::fabs(b.out[c][i]));
            check(twin == 0.0f, "the never-idle twin is exact zero once the graph is idle", rate, twin);
        }
        if (st.idle != 0 && wasIdle) check(a.peak() == 0.0f, "idle blocks are exact zeros", rate, a.peak());
        wasIdle = st.idle != 0;
    }
    check(firstIdle > 0, "the graph entered idle", rate, static_cast<double>(firstIdle));
    check(firstIdle > lastLoud, "entry no earlier than the twin's last output above 2^-24", rate, static_cast<double>(firstIdle),
          static_cast<double>(lastLoud));
    check(st.refusedTail == 0 && st.entries == 1, "one entry, nothing refused", rate, static_cast<double>(st.entries));
    check(worst <= kResume, "output matches the never-idle twin within the resume bound", rate, worst, kResume);
    std::fprintf(stderr, "  %-22s %.0f: hold %.2f s, entry block %lld, worst diff %g\n", gCase, rate, hold / rate,
                 static_cast<long long>(firstIdle), worst);
    gCase = "";
}

int main() {
    // E23 G102: N60_IDLE_TWO_WORKERS_ONLY=1 runs only the two-worker cases (the macos-full ThreadSanitizer step).
    const char *twoOnly = std::getenv("N60_IDLE_TWO_WORKERS_ONLY");
    if (twoOnly != nullptr && twoOnly[0] == '1') {
        for (double rate : kRates) twoWorkersAt(rate);
        if (failures != 0) {
            std::fprintf(stderr, "%d failure(s)\n", failures);
            return 1;
        }
        std::puts("n60core idle (two workers): ok");
        return 0;
    }
    auditedKinds();
    retiredKindsNeverReused();
    // E38 G62 (owner, 9 Dec 2026): PR CI runs the per-rate cases at four rates (44.1, 96, 192 and 384 kHz); the nightly
    // (ci/run_core_linux.sh sets N60_IDLE_FULL under "macOS full") runs all eight. The ThreadSanitizer two-worker step
    // above and the file-level checks are unchanged. Run time is dominated by the high-rate holds, not by one case.
    const char *fullEnv = std::getenv("N60_IDLE_FULL");
    const bool allRates = fullEnv != nullptr && fullEnv[0] == '1';
    for (double rate : kRates) {
        if (!allRates && rate != 44100 && rate != 96000 && rate != 192000 && rate != 384000) continue;
        fullChainAt(rate);
        wakeAt(rate);
        blockersAt(rate);
        hostedAt(rate);
        nanAndAllocAt(rate);
        kindsAt(rate);
        cascadeAt(rate);
        longResumeAt(rate, 1.0);
        longResumeAt(rate, 60.0);
        incrementalAt(rate);
        lastKindsAt(rate);
        upmixIdleAt(rate);
        restoreHprIdleAt(rate);
        loudnessHoldAt(rate);
        twoWorkersAt(rate);
        if (rate == 44100 || rate == 384000) loudnessAt(rate);
        std::fprintf(stderr, "rate %.0f done\n", rate);
    }
    if (failures != 0) {
        std::fprintf(stderr, "%d failure(s)\n", failures);
        return 1;
    }
    std::puts("n60core idle: ok");
    return 0;
}
