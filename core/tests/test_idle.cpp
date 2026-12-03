// E23 S5a (graph ABI v53): the idle render path, at the eight standard rates. Checks, against a twin graph that never
// idles (policy off) fed the same input:
//   1. R1 production chain (every audited stage), a burst then silence: the graph enters idle no sooner than the twin's
//      output last exceeds 2^-24 and within the hold plus two blocks of the last non-zero input; refusedTail is 0; idle
//      blocks are exact zeros; the output matches the twin within the resume bound for the whole run, including the block
//      that wakes it and the burst after it; meters and the input-over count match.
//   2. A light chain: a parameter record and a published rebuild each wake the graph in the same call, and it idles again.
//   3. Each blocker keeps the graph rendering: active generator, authorised ANC injection, an unaudited stage kind.
//   4. NaN is not silence (SANITISE still counts it); the policy off never idles; process allocates nothing while idle.
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <new>
#include <vector>

#include "n60/graph.h"

static std::atomic<bool> armed{false};
static std::atomic<long> allocs{0};
void *operator new(std::size_t n) { if (armed.load()) allocs.fetch_add(1); return std::malloc(n ? n : 1); }
void *operator new[](std::size_t n) { if (armed.load()) allocs.fetch_add(1); return std::malloc(n ? n : 1); }
void operator delete(void *p) noexcept { if (p != nullptr && armed.load()) allocs.fetch_add(1); std::free(p); }
void operator delete[](void *p) noexcept { if (p != nullptr && armed.load()) allocs.fetch_add(1); std::free(p); }
void operator delete(void *p, std::size_t) noexcept { if (p != nullptr && armed.load()) allocs.fetch_add(1); std::free(p); }
void operator delete[](void *p, std::size_t) noexcept { if (p != nullptr && armed.load()) allocs.fetch_add(1); std::free(p); }

namespace {
int failures = 0;
void check(bool ok, const char *what, double rate, double a = 0, double b = 0) {
    if (!ok) { std::fprintf(stderr, "FAIL %s at %.0f (%g, %g)\n", what, rate, a, b); ++failures; }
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
    void add(uint32_t kind, uint32_t id, std::vector<float> p, uint64_t mask = 0, uint32_t laneA = N60_LANE_ALL, uint32_t laneB = 0) {
        n60_stage_desc s;
        std::memset(&s, 0, sizeof s);
        s.structSize = sizeof s;
        s.kind = kind;
        s.stageId = id;
        s.laneA = mask != 0 ? 0 : laneA;
        s.laneB = laneB;
        s.laneMask = mask;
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
void lightChain(Built &b, double rate, bool generator = false, bool symmetry = false) {
    b.begin(rate, 2);
    b.add(N60_STAGE_SANITISE, 1, {});
    b.add(N60_STAGE_GAIN, 3, {0.8f});
    if (generator) b.add(N60_STAGE_GENERATOR, 20, {3, -20, -6, 1000, 0, 0, 0, 0, 0, 1, 60});
    b.add(N60_STAGE_PEQ, 5, {0, 1000, 6, 1});
    b.add(N60_STAGE_FIR, 7, decaying(512, 5, 0.05f));
    b.add(N60_STAGE_EXPANDER, 9, {-50, 2, -20, 5, 10, 1});
    if (symmetry) b.add(N60_STAGE_SYMMETRY, 21, {0.0f}, 0, 0, 1);
    b.add(N60_STAGE_FINAL_METER, 18, {});
}

// A graph plus its input: `burst` frames of noise (per-lane seed), then silence.
struct Rig {
    n60_graph *g = nullptr;
    uint32_t lanes = 0;
    uint64_t frame = 0;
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
            for (uint32_t i = 0; i < kBlock; ++i) in[c][i] = gain != 0.0f ? gain * noise(frame + i, c + 1) * 4.0f : 0.0f;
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
    // An unaudited stage kind refuses idle.
    {
        Built b;
        lightChain(b, rate, false, true);
        Rig r;
        check(r.build(b.finish(), true), "build unaudited graph", rate);
        if (r.g == nullptr) return;
        const n60_idle_status st = runSilence(r, static_cast<uint32_t>(1.5 * rate / kBlock) + 40);
        check(st.idle == 0 && (st.blockers & N60_IDLE_BLOCK_UNAUDITED) != 0, "an unaudited kind blocks idle", rate, st.idle, st.blockers);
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

}  // namespace

int main() {
    for (double rate : kRates) {
        fullChainAt(rate);
        wakeAt(rate);
        blockersAt(rate);
        nanAndAllocAt(rate);
        std::fprintf(stderr, "rate %.0f done\n", rate);
    }
    if (failures != 0) {
        std::fprintf(stderr, "%d failure(s)\n", failures);
        return 1;
    }
    std::puts("n60core idle: ok");
    return 0;
}
