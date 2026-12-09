// E23 S7a (graph ABI v54): late-block counting and the overload shed, at the eight standard rates, with reference and stress
// blocks and with 0 and 2 render workers. Linked with a graph.cpp built with -DN60_GRAPH_PROFILE for the render-cost hook
// (graph_debug.hpp); everything else is the product library.
//   1. Late blocks: the count is exact at injected render costs of 0.5, 0.89, 0.91 and 1.2 of the block period against the
//      default fraction 0.9, follows a changed fraction, refuses fractions outside 0.5..1.0, and counts blocks rendered while a
//      rebuild warms or fades separately, with the block that adopts a fade-less snapshot (G68).
//   2. Each sheddable kind (and a fade reversed midway): after the shed record and its fade the output is the input delayed by the stage latency, bit for
//      bit, and n60_graph_latency_frames never changes; no output step exceeds the linear 10 ms crossfade bound on shed or
//      restore; after restore the output matches a freshly built stage fed from the restore frame within 2^-24 (the denoiser
//      keeps its profile). Observers (METER_OUT, the analyser taps) never touch audio and stop while shed.
//   3. Every kind outside the table refuses the record and the build flag; the table is exactly the documented set.
//   4. A build-flagged stage starts shed; a rebuild that keeps it shed (instant swap or linear fade) has no fade-in.
//   5. A shed or restore record wakes an idle graph; nothing allocates in n60_graph_process on the shed paths.
//   6. Reference lab: the every-stage stereo chain and an R2-style 5.1 + 2 sub chain with steps 1-3 built shed match the same
//      chains built without those stages, fed the input delayed by the shed latency, within 2^-24.
//   7. Republish (G68): each stage takes its outgoing twin's shed state. A shed stage republished without the flag restores
//      with the delayed input heard (no silence) and its copy spread over callbacks (an 8-lane FFT 4096 denoiser restarts
//      at least one block after the swap); restore, shed again mid-copy, republish keeps the denoiser profile; a republish
//      mid-copy or mid-warm restarts the restore; each matches a freshly built stage within 2^-24 with no step beyond the
//      crossfade bound. A running stage republished with the flag sheds through its warm and fade. Nothing allocates.
//      The 8-lane denoiser and the deferred-swap cases (a 65536-tap FIR) run at 44.1, 96 and 384 kHz; the rest at all eight.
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
#include <thread>
#include <vector>

#include "graph_debug.hpp"
#include "platform/fpenv.hpp"
#include "n60/graph.h"

static std::atomic<bool> armed{false};
static std::atomic<long> allocs{0};
void *operator new(std::size_t n) { if (armed.load()) allocs.fetch_add(1); return std::malloc(n ? n : 1); }
void *operator new[](std::size_t n) { if (armed.load()) allocs.fetch_add(1); return std::malloc(n ? n : 1); }
void *operator new(std::size_t n, const std::nothrow_t &) noexcept { if (armed.load()) allocs.fetch_add(1); return std::malloc(n ? n : 1); }
void *operator new[](std::size_t n, const std::nothrow_t &) noexcept { if (armed.load()) allocs.fetch_add(1); return std::malloc(n ? n : 1); }
void operator delete(void *p) noexcept { if (p != nullptr && armed.load()) allocs.fetch_add(1); std::free(p); }
void operator delete[](void *p) noexcept { if (p != nullptr && armed.load()) allocs.fetch_add(1); std::free(p); }
void operator delete(void *p, std::size_t) noexcept { if (p != nullptr && armed.load()) allocs.fetch_add(1); std::free(p); }
void operator delete[](void *p, std::size_t) noexcept { if (p != nullptr && armed.load()) allocs.fetch_add(1); std::free(p); }

namespace {

int failures = 0;
const char *gCase = "";
void check(bool ok, const char *what, double rate, double a = 0, double b = 0) {
    if (!ok) {
        std::fprintf(stderr, "FAIL %s%s%s at %.0f (%g, %g)\n", gCase, *gCase != 0 ? ": " : "", what, rate, a, b);
        ++failures;
    }
}

constexpr double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
constexpr float kBound = 5.9604645e-8f;  // 2^-24
constexpr uint32_t kTapRing = 16384;
constexpr uint64_t kShedMinChunkBytes = 4096;  // shed.hpp kShedMinChunk (the progress minimum of the ring copy)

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
// Program-like input: noise plus a swept-level tone, so the dynamics stages move.
float program(uint64_t n, uint32_t lane, double rate) {
    const double env = 0.5 + 0.45 * std::sin(6.283185307179586 * 1.7 * static_cast<double>(n) / rate);
    const double tone = 0.4 * std::sin(6.283185307179586 * (220.0 + 110.0 * lane) * static_cast<double>(n) / rate);
    return static_cast<float>(env * (tone + 2.0 * noise(n, lane + 1)));
}

// Block lengths: reference is 128 frames scaled by the rate's octave above 48 kHz (core/bench), stress is a quarter of it.
uint32_t refFrames(double rate) {
    uint32_t f = 128;
    for (double r = 88000; r <= rate; r *= 2) f *= 2;
    return f;
}

struct Built {
    std::deque<std::vector<float>> store;
    std::vector<n60_stage_desc> stages;
    n60_graph_desc desc{};
    void add(uint32_t kind, uint32_t id, std::vector<float> p, uint64_t mask = 0, uint32_t laneA = N60_LANE_ALL, uint32_t laneB = 0,
             uint32_t capacity = 0, uint32_t flags = 0) {
        n60_stage_desc s;
        std::memset(&s, 0, sizeof s);
        s.structSize = sizeof s;
        s.kind = kind;
        s.stageId = id;
        s.laneA = mask != 0 ? 0 : laneA;
        s.laneB = laneB;
        s.laneMask = mask;
        s.capacityFrames = capacity;
        s.flags = flags;
        s.paramCount = static_cast<uint32_t>(p.size());
        store.push_back(std::move(p));
        s.params = s.paramCount == 0 ? nullptr : store.back().data();
        stages.push_back(s);
    }
    void begin(double rate, uint32_t lanes, uint32_t maxBlock) {
        std::memset(&desc, 0, sizeof desc);
        desc.structSize = sizeof desc;
        desc.abiVersion = N60_GRAPH_ABI_VERSION;
        desc.sampleRate = rate;
        desc.maxBlockFrames = maxBlock;
        desc.inputChannels = desc.outputChannels = lanes;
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

// ---- stage parameter blocks (the same values test_idle audits) --------------------------------------------------------

std::vector<float> denoiserParams() { return {1, 1, 0, -60, 0, 0, 0, 0, 0}; }  // on, quality 1 (FFT 2048: latency 2048)
// MULTIBAND: three bands, RMS on band 0, the band-pass tree and a look-ahead of `lookahead` frames (the 44-value block).
std::vector<float> multibandParams(uint32_t lookahead) {
    std::vector<float> p = {1, 120, 3000, 0, 0, -40, -40, -40, 4, 4, 4, 5, 5, 5, 300, 300, 300, 6, 6, 6, 80, 0, 0, 1.5f, 0, -1.5f, 0, 0, 0};
    const float tail[] = {0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 100, static_cast<float>(lookahead), 1};
    p.insert(p.end(), tail, tail + 15);
    return p;
}
std::vector<float> imageParams() { return {0, 1, 1, 80, 3000, 0.5f, 1.5f, 1.5f}; }
std::vector<float> deessParams() { return {1, 1500, -3, 1, 2000, -40, 4, -12, 0.5f, 1, 1000, 0}; }

// The every-stage production chain (core/bench R1 / R2) on `mains` main lanes and `subs` sub lanes.
void fullChain(Built &b, uint32_t mains, uint32_t subs, uint32_t roomTaps) {
    const uint64_t mainMask = maskOf(0, mains);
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

// ---- workers (the E20 S5 host protocol: the wake only signals) -------------------------------------------------------------
// E23 S9 (G69): a lock-free spin host, like test_idle's two-worker cases, so the render thread stays nonblocking under
// RealtimeSanitizer (the nightly core-rtsan job runs this test): the wake only bumps an atomic, the workers poll it.

struct Workers {
    n60_graph *g = nullptr;
    std::atomic<uint64_t> epoch{0};
    std::atomic<bool> quit{false};
    std::vector<std::thread> threads;
    static void wake(void *ctx, uint32_t) { static_cast<Workers *>(ctx)->epoch.fetch_add(1, std::memory_order_release); }
    void start(n60_graph *graph, uint32_t count) {
        if (count == 0) return;
        g = graph;
        quit.store(false, std::memory_order_release);
        n60_graph_set_wake(g, &Workers::wake, this);
        n60_graph_set_workers(g, count);
        for (uint32_t w = 1; w <= count; ++w) {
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
        if (g == nullptr) return;
        n60_graph_set_workers(g, 0);
        quit.store(true, std::memory_order_release);
        for (auto &t : threads) t.join();
        threads.clear();
        n60_graph_set_wake(g, nullptr, nullptr);
        g = nullptr;
    }
    ~Workers() { stop(); }
};

// A graph fed a deterministic stream; keeps the whole input and output so delays can be checked against the absolute frame.
struct Rig {
    n60_graph *g = nullptr;
    uint32_t lanes = 0;
    double rate = 0;
    uint64_t frame = 0;  // frames processed
    uint64_t offset = 0; // input frame index of this rig's frame 0 (a twin built later reads the same stream)
    bool zeros = false;
    uint64_t silentBefore = 0;  // input frames that are silence (start-up fades of the stages settle on them)
    std::vector<std::vector<float>> in, out;
    std::vector<float> ib, ob;
    Workers workers;
    bool build(const n60_graph_desc *d, uint32_t workerCount = 0) {
        lanes = d->outputChannels;
        rate = d->sampleRate;
        in.assign(lanes, {});
        out.assign(lanes, {});
        ib.assign(static_cast<size_t>(lanes) * d->maxBlockFrames, 0.0f);
        ob.assign(ib.size(), 0.0f);
        if (n60_graph_build(d, &g) != N60_STATUS_OK) return false;
        workers.start(g, workerCount);
        return true;
    }
    ~Rig() {
        workers.stop();
        if (g != nullptr) n60_graph_retire(g);
    }
    float sample(uint64_t n, uint32_t c) const { return (zeros || n + offset < silentBefore) ? 0.0f : program(n + offset, c, rate); }
    void step(uint32_t frames) {
        const float *ip[N60_GRAPH_MAX_CHANNELS];
        float *op[N60_GRAPH_MAX_CHANNELS];
        for (uint32_t c = 0; c < lanes; ++c) {
            float *x = ib.data() + static_cast<size_t>(c) * frames;
            for (uint32_t i = 0; i < frames; ++i) x[i] = sample(frame + i, c);
            ip[c] = x;
            op[c] = ob.data() + static_cast<size_t>(c) * frames;
        }
        n60_graph_process(g, ip, op, frames);
        for (uint32_t c = 0; c < lanes; ++c) {
            in[c].insert(in[c].end(), ip[c], ip[c] + frames);
            out[c].insert(out[c].end(), op[c], op[c] + frames);
        }
        frame += frames;
    }
    uint32_t shed(uint32_t id) const {
        uint32_t s = 99;
        return n60_graph_read_shed(g, id, &s) == N60_STATUS_OK ? s : 99u;
    }
};

n60_status post(n60_graph *g, uint32_t id, float v) {
    const n60_param_record r = {id, N60_PARAM_SHED, v, 0};
    return n60_graph_post_params(g, &r, 1);
}

n60_graph_load readLoad(n60_graph *g) {
    n60_graph_load ld{};
    ld.structSize = sizeof ld;
    n60_graph_read_load(g, &ld);
    return ld;
}

// ---- 1. late blocks -----------------------------------------------------------------------------------------------------

void lateBlocksAt(double rate, uint32_t block, uint32_t workers) {
    gCase = "late blocks";
    Built b;
    b.begin(rate, 2, block);
    b.add(N60_STAGE_GAIN, 3, {0.8f});
    b.add(N60_STAGE_PEQ, 5, {0, 1000, 6, 1});
    Rig r;
    check(r.build(b.finish(), workers), "build", rate);
    if (r.g == nullptr) return;
    n60_graph_load ld = readLoad(r.g);
    check(ld.deadlineFraction == N60_GRAPH_DEADLINE_FRACTION_DEFAULT && ld.lateBlocks == 0 && ld.lateBlocksInRebuild == 0,
          "defaults", rate, ld.deadlineFraction, static_cast<double>(ld.lateBlocks));
    const uint32_t n = 20;
    uint64_t expect = 0;
    for (double ratio : {0.5, 0.89, 0.91, 1.2}) {
        n60_graph_debug_set_render_cost(r.g, ratio);
        for (uint32_t i = 0; i < n; ++i) r.step(block);
        if (ratio > 0.9) expect += n;
        ld = readLoad(r.g);
        check(ld.lateBlocks == expect && ld.lateBlocksInRebuild == 0, "late count exact", rate, ratio, static_cast<double>(ld.lateBlocks));
    }
    check(n60_graph_set_deadline_fraction(r.g, 0.5f) == N60_STATUS_OK, "fraction 0.5 accepted", rate);
    n60_graph_debug_set_render_cost(r.g, 0.89);
    for (uint32_t i = 0; i < n; ++i) r.step(block);
    expect += n;
    ld = readLoad(r.g);
    check(ld.lateBlocks == expect && ld.deadlineFraction == 0.5f, "a lower fraction counts 0.89 as late", rate, static_cast<double>(ld.lateBlocks));
    for (float bad : {0.49f, 1.01f, NAN, -1.0f}) {
        check(n60_graph_set_deadline_fraction(r.g, bad) == N60_STATUS_BAD_ARGUMENT, "fraction outside 0.5..1 refused", rate, bad);
    }
    check(n60_graph_set_deadline_fraction(nullptr, 0.9f) == N60_STATUS_BAD_ARGUMENT, "null graph refused", rate);
    check(n60_graph_set_deadline_fraction(r.g, 0.9f) == N60_STATUS_OK && readLoad(r.g).deadlineFraction == 0.9f, "fraction 0.9 back", rate);

    // A rebuild: blocks rendered while it warms or fades count apart.
    n60_graph_debug_set_render_cost(r.g, 1.2);
    Built b2;
    b2.begin(rate, 2, block);
    b2.add(N60_STAGE_GAIN, 3, {0.7f});
    b2.add(N60_STAGE_PEQ, 5, {0, 2000, 3, 1});
    check(n60_graph_publish(r.g, b2.finish()) == N60_STATUS_OK, "publish", rate);
    uint64_t inRebuild = 0, outside = 0;
    for (uint32_t i = 0; i < 400; ++i) {
        n60_rebuild_status before{};
        before.structSize = sizeof before;
        n60_graph_get_rebuild_status(r.g, &before);
        r.step(block);
        n60_rebuild_status after{};
        after.structSize = sizeof after;
        n60_graph_get_rebuild_status(r.g, &after);
        if (after.state != 0 || after.completed != before.completed) ++inRebuild; else ++outside;
        n60_graph_collect(r.g);
    }
    ld = readLoad(r.g);
    check(inRebuild > 0, "the rebuild ran", rate);
    check(ld.lateBlocksInRebuild == inRebuild, "rebuild blocks counted apart", rate, static_cast<double>(ld.lateBlocksInRebuild), static_cast<double>(inRebuild));
    check(ld.lateBlocks == expect + outside, "other blocks counted as late", rate, static_cast<double>(ld.lateBlocks), static_cast<double>(expect + outside));

    // G68: the block that adopts a fade-less snapshot ran the adopt and its carries, so it counts with the rebuild too.
    n60_rebuild_options o{};
    o.structSize = sizeof o;
    o.fadeMs = 0.0f;
    n60_graph_set_rebuild_options(r.g, &o);
    for (uint32_t i = 0; i < 2; ++i) {
        Built b3;
        b3.begin(rate, 2, block);
        b3.add(N60_STAGE_GAIN, 3, {i == 0 ? 0.6f : 0.5f});
        b3.add(N60_STAGE_PEQ, 5, {0, 1500, 2, 1});
        const n60_graph_load l0 = readLoad(r.g);
        check(n60_graph_publish(r.g, b3.finish()) == N60_STATUS_OK, "publish (fade-less)", rate);
        r.step(block);
        const n60_graph_load l1 = readLoad(r.g);
        check(l1.lateBlocksInRebuild == l0.lateBlocksInRebuild + 1 && l1.lateBlocks == l0.lateBlocks, "a fade-less adopt counts with the rebuild",
              rate, static_cast<double>(l1.lateBlocksInRebuild - l0.lateBlocksInRebuild), static_cast<double>(l1.lateBlocks - l0.lateBlocks));
        r.step(block);
        const n60_graph_load l2 = readLoad(r.g);
        check(l2.lateBlocks == l1.lateBlocks + 1 && l2.lateBlocksInRebuild == l1.lateBlocksInRebuild, "the block after it counts as late", rate);
        n60_graph_collect(r.g);
    }
    n60_graph_debug_set_render_cost(r.g, 0.0);
}

// ---- 2. each sheddable kind -------------------------------------------------------------------------------------------------

struct KindCase {
    const char *name;
    std::function<void(Built &, uint32_t flags)> add;
    uint32_t id;
};

const std::vector<KindCase> &audioKinds() {
    static const std::vector<KindCase> k = {
        {"denoiser", [](Built &b, uint32_t f) { b.add(N60_STAGE_DENOISER, 20, denoiserParams(), maskOf(0, 2), 0, 0, 0, f); }, 20},
        {"multiband", [](Built &b, uint32_t f) { b.add(N60_STAGE_MULTIBAND, 21, multibandParams(128), 0, 0, 1, 0, f); }, 21},
        {"deess", [](Built &b, uint32_t f) { b.add(N60_STAGE_DEESS, 22, deessParams(), 0, 0, 1, 0, f); }, 22},
        {"image", [](Built &b, uint32_t f) { b.add(N60_STAGE_IMAGE, 23, imageParams(), 0, 0, 1, 0, f); }, 23},
        {"crossfeed", [](Built &b, uint32_t f) { b.add(N60_STAGE_CROSSFEED, 24, {0.3f}, 0, 0, 1, 0, f); }, 24},
        {"crosstalk", [](Built &b, uint32_t f) { b.add(N60_STAGE_CROSSTALK, 25, {8, 2, 0.7f, 6, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, -0.3f, 0, 0, 0, 0, 0, 0, 0, -0.3f, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0}, 0, 0, 1, 0, f); }, 25},
    };
    return k;
}

void singleStage(Built &b, double rate, uint32_t block, const KindCase &k, uint32_t flags) {
    b.begin(rate, 2, block);
    b.add(N60_STAGE_SANITISE, 1, {});
    k.add(b, flags);
    b.add(N60_STAGE_FINAL_METER, 18, {});
}

// Largest |out[n] - out[n-1]| beyond the linear crossfade bound between `from` and `to` over [a, e): the bound is
// max(|d from|, |d to|) + max|to - from| / F (the derivative of from + t (to - from) with t stepping 1/F).
double stepExcess(const std::vector<float> &out, const std::vector<float> &from, const std::vector<float> &to, uint64_t a, uint64_t e,
                  uint32_t fade) {
    double maxDiff = 0;
    for (uint64_t n = a; n < e; ++n) maxDiff = std::max(maxDiff, std::fabs(static_cast<double>(to[n]) - from[n]));
    double worst = 0;
    for (uint64_t n = std::max<uint64_t>(a, 1); n < e; ++n) {
        const double step = std::fabs(static_cast<double>(out[n]) - out[n - 1]);
        const double own = std::max(std::fabs(static_cast<double>(from[n]) - from[n - 1]), std::fabs(static_cast<double>(to[n]) - to[n - 1]));
        worst = std::max(worst, step - (own + maxDiff / fade + 1e-6));
    }
    return worst;
}

void kindAt(double rate, uint32_t block, const KindCase &k, uint32_t workers) {
    gCase = k.name;
    const uint32_t fade = static_cast<uint32_t>(std::lround(0.010 * rate));
    Built bs, bt;
    singleStage(bs, rate, block, k, 0);
    singleStage(bt, rate, block, k, 0);
    Rig g, twin;
    check(g.build(bs.finish(), workers) && twin.build(bt.finish(), 0), "build", rate);
    if (g.g == nullptr || twin.g == nullptr) return;
    const uint32_t L = n60_graph_latency_frames(g.g);
    check(L == n60_graph_latency_frames(twin.g), "latency", rate, L);
    check(g.shed(k.id) == N60_SHED_RUNNING, "starts running", rate, g.shed(k.id));
    const uint32_t lead = static_cast<uint32_t>(0.03 * rate / block) + 1;
    for (uint32_t i = 0; i < lead; ++i) { g.step(block); twin.step(block); }
    // Shed.
    check(post(g.g, k.id, 1.0f) == N60_STATUS_OK, "shed record accepted", rate);
    const uint64_t a = g.frame;
    uint64_t e = 0;
    for (uint32_t i = 0; i < 20000 && e == 0; ++i) {
        g.step(block);
        twin.step(block);
        check(n60_graph_latency_frames(g.g) == L, "latency never moves while shedding", rate, n60_graph_latency_frames(g.g));
        const uint32_t s = g.shed(k.id);
        if (s == N60_SHED_SHED) e = g.frame;
        else check(s == N60_SHED_SHEDDING, "shedding while it fades", rate, s);
    }
    check(e != 0 && e - a <= static_cast<uint64_t>(L) + fade + 2u * block, "shed within latency + 10 ms", rate, static_cast<double>(e - a));
    if (e == 0) return;
    auto delayed = [&](uint32_t c) {
        std::vector<float> d(g.in[c].size(), 0.0f);
        for (size_t n = L; n < d.size(); ++n) d[n] = g.in[c][n - L];
        return d;
    };
    double worst = 0;
    for (uint32_t c = 0; c < 2; ++c) worst = std::max(worst, stepExcess(g.out[c], twin.out[c], delayed(c), a, e, fade));
    check(worst <= 0, "shed step within the linear crossfade bound", rate, worst);
    const uint32_t hold = static_cast<uint32_t>(0.05 * rate / block) + 1;
    for (uint32_t i = 0; i < hold; ++i) {
        g.step(block);
        check(g.shed(k.id) == N60_SHED_SHED && n60_graph_latency_frames(g.g) == L, "stays shed, latency unchanged", rate);
    }
    {
        bool exact = true;
        for (uint32_t c = 0; c < 2; ++c) {
            const std::vector<float> d = delayed(c);
            for (uint64_t n = e; n < g.frame; ++n) exact = exact && std::memcmp(&g.out[c][n], &d[n], sizeof(float)) == 0;
        }
        check(exact, "shed output is the input delayed by the latency, bit for bit", rate, L);
    }
    // Restore. The stage restarts once the copy back to its state at build is done: in the record's block when it fits the
    // callback's bulk allowance, a few blocks later for a large denoiser. The reference is a freshly built stage (holding the
    // same denoiser profile) fed from that frame; the restart block is the candidate the output matches.
    n60_denoiser_state *held = new n60_denoiser_state;
    n60_denoiser_state *after = new n60_denoiser_state;
    const bool hasProfile = n60_graph_denoiser_export(g.g, held) != 0;
    constexpr uint32_t kCandidates = 6;
    std::deque<Built> fb(kCandidates);
    std::deque<Rig> fresh(kCandidates);
    for (uint32_t c = 0; c < kCandidates; ++c) {
        singleStage(fb[c], rate, block, k, 0);
        check(fresh[c].build(fb[c].finish(), 0), "build fresh", rate);
        fresh[c].offset = g.frame + static_cast<uint64_t>(c) * block;
        if (hasProfile) n60_graph_denoiser_import(fresh[c].g, held);
    }
    check(post(g.g, k.id, 0.0f) == N60_STATUS_OK, "restore record accepted", rate);
    const uint64_t r = g.frame;
    uint64_t e2 = 0;
    auto stepAll = [&] {
        for (uint32_t c = 0; c < kCandidates; ++c) {
            if (g.frame >= r + static_cast<uint64_t>(c) * block) fresh[c].step(block);
        }
        g.step(block);
    };
    for (uint32_t i = 0; i < 20000 && e2 == 0; ++i) {
        stepAll();
        check(n60_graph_latency_frames(g.g) == L, "latency never moves while restoring", rate);
        const uint32_t s = g.shed(k.id);
        if (s == N60_SHED_RUNNING) e2 = g.frame;
        else check(s == N60_SHED_RESTORING, "restoring while it fades in", rate, s);
    }
    // The copy is spread over callbacks within the bulk allowance (1 KiB per frame of block, so about stateBytes / 1024 frames:
    // under 300 frames for these stages) plus up to two partial blocks.
    check(e2 != 0 && e2 - r <= static_cast<uint64_t>(L) + fade + 4u * block + 300u, "restored within latency + 10 ms + the copy", rate,
          static_cast<double>(e2 - r));
    if (hasProfile) {
        const bool exp = n60_graph_denoiser_export(g.g, after) != 0;
        const size_t bins = held->fftSize / 2 + 1;
        check(exp && after->fftSize == held->fftSize && after->flags == held->flags &&
                  std::memcmp(after->noise, held->noise, sizeof(float) * bins) == 0,
              "the denoiser profile is held across the restore", rate);
    }
    delete held;
    delete after;
    if (e2 == 0) return;
    for (uint32_t i = 0; i < hold; ++i) stepAll();
    double restoreWorst = 1e30, diff = 1e30;
    for (uint32_t cand = 0; cand < kCandidates; ++cand) {
        const uint64_t start = r + static_cast<uint64_t>(cand) * block;
        double w = 0, dd = 0;
        for (uint32_t c = 0; c < 2; ++c) {
            std::vector<float> y(g.out[c].size(), 0.0f);  // the fresh stage's output on the absolute frame axis
            for (uint64_t n = 0; n < fresh[cand].frame; ++n) y[start + n] = fresh[cand].out[c][n];
            w = std::max(w, stepExcess(g.out[c], delayed(c), y, std::max(start, r), e2, fade));
            for (uint64_t n = e2; n < g.frame; ++n) dd = std::max(dd, std::fabs(static_cast<double>(g.out[c][n]) - y[n]));
        }
        if (dd < diff) { diff = dd; restoreWorst = w; }
    }
    check(restoreWorst <= 0, "restore step within the linear crossfade bound", rate, restoreWorst);
    check(diff <= kBound, "after restore the output matches a freshly built stage", rate, diff);
    if (std::getenv("SHED_VERBOSE")) std::printf("%s %.0f L=%u shed %llu restore %llu worst %g %g diff %g\n", k.name, rate, L, (unsigned long long)(e - a), (unsigned long long)(e2 - r), worst, restoreWorst, diff);
}

// A restore that arrives mid-fade reverses the fade from the same mix point: no step beyond the crossfade bound, and since the
// stage never stopped, its output afterwards is the never-shed twin's, bit for bit.
void reversalAt(double rate, uint32_t block, const KindCase &k) {
    gCase = k.name;
    const uint32_t fade = static_cast<uint32_t>(std::lround(0.010 * rate));
    Built bs, bt;
    singleStage(bs, rate, block, k, 0);
    singleStage(bt, rate, block, k, 0);
    Rig g, twin;
    check(g.build(bs.finish()) && twin.build(bt.finish()), "build", rate);
    if (g.g == nullptr || twin.g == nullptr) return;
    const uint32_t L = n60_graph_latency_frames(g.g);
    for (uint32_t i = 0; i < static_cast<uint32_t>(0.02 * rate / block) + 1; ++i) { g.step(block); twin.step(block); }
    post(g.g, k.id, 1.0f);
    const uint64_t a = g.frame;
    bool fading = false;
    for (uint32_t i = 0; i < 20000 && !fading; ++i) {
        g.step(block);
        twin.step(block);
        for (uint64_t n = g.frame - block; n < g.frame && !fading; ++n) fading = g.out[0][n] != twin.out[0][n] || g.out[1][n] != twin.out[1][n];
    }
    check(fading && g.shed(k.id) == N60_SHED_SHEDDING && fade > block, "caught mid-fade", rate);
    post(g.g, k.id, 0.0f);
    uint64_t e = 0;
    for (uint32_t i = 0; i < 20000 && e == 0; ++i) {
        g.step(block);
        twin.step(block);
        if (g.shed(k.id) == N60_SHED_RUNNING) e = g.frame;
    }
    check(e != 0 && e - a <= static_cast<uint64_t>(L) + 2u * fade + 4u * block, "back to running", rate);
    for (uint32_t i = 0; i < 8; ++i) { g.step(block); twin.step(block); }
    double worst = 0;
    bool same = true;
    for (uint32_t c = 0; c < 2; ++c) {
        std::vector<float> d(g.in[c].size(), 0.0f);
        for (size_t n = L; n < d.size(); ++n) d[n] = g.in[c][n - L];
        worst = std::max(worst, stepExcess(g.out[c], twin.out[c], d, a, e, fade));
        for (uint64_t n = e; n < g.frame; ++n) same = same && std::memcmp(&g.out[c][n], &twin.out[c][n], sizeof(float)) == 0;
    }
    check(worst <= 0, "a reversed fade stays within the crossfade bound", rate, worst);
    check(same, "after a reversed fade the stage is the never-shed twin, bit for bit", rate);
}

// Observers: audio untouched in every state; while shed they stop (meter peak and tap capture frozen).
void observersAt(double rate, uint32_t block) {
    gCase = "observers";
    Built b;
    b.begin(rate, 2, block);
    b.add(N60_STAGE_SANITISE, 1, {});
    b.add(N60_STAGE_ANALYSER_TAP_EQ, 30, {1}, maskOf(0, 2), 0, 0, kTapRing);
    b.add(N60_STAGE_ANALYSER_TAP_DYN, 31, {1}, maskOf(0, 2), 0, 0, kTapRing);
    b.add(N60_STAGE_METER_OUT, 32, {});
    b.add(N60_STAGE_FINAL_METER, 18, {});
    Rig g;
    check(g.build(b.finish()), "build", rate);
    if (g.g == nullptr) return;
    for (uint32_t i = 0; i < 8; ++i) g.step(block);
    const n60_param_record shedAll[3] = {{30, N60_PARAM_SHED, 1, 0}, {31, N60_PARAM_SHED, 1, 0}, {32, N60_PARAM_SHED, 1, 0}};
    check(n60_graph_post_params(g.g, shedAll, 3) == N60_STATUS_OK, "shed records", rate);
    g.step(block);
    float pk = 0, rms = 0;
    n60_graph_read_meter(g.g, 32, 0, &pk, &rms);  // clears the peak
    uint64_t w0 = 0, w1 = 0;
    n60_graph_read_capture(g.g, 30, 0, 0, nullptr, 0, &w0);
    for (uint32_t i = 0; i < 8; ++i) g.step(block);
    check(g.shed(30) == N60_SHED_SHED && g.shed(31) == N60_SHED_SHED && g.shed(32) == N60_SHED_SHED, "observers shed at once", rate);
    n60_graph_read_meter(g.g, 32, 0, &pk, &rms);
    n60_graph_read_capture(g.g, 30, 0, 0, nullptr, 0, &w1);
    check(pk == 0.0f && w1 == w0, "a shed meter and tap stop", rate, pk, static_cast<double>(w1 - w0));
    const n60_param_record back[3] = {{30, N60_PARAM_SHED, 0, 0}, {31, N60_PARAM_SHED, 0, 0}, {32, N60_PARAM_SHED, 0, 0}};
    check(n60_graph_post_params(g.g, back, 3) == N60_STATUS_OK, "restore records", rate);
    for (uint32_t i = 0; i < 8; ++i) g.step(block);
    n60_graph_read_meter(g.g, 32, 0, &pk, &rms);
    n60_graph_read_capture(g.g, 30, 0, 0, nullptr, 0, &w1);
    check(g.shed(32) == N60_SHED_RUNNING && pk > 0.0f && w1 > w0, "restored observers run again", rate, pk);
    bool same = n60_graph_latency_frames(g.g) == 0;
    for (uint32_t c = 0; c < 2; ++c) same = same && std::memcmp(g.out[c].data(), g.in[c].data(), sizeof(float) * g.out[c].size()) == 0;
    check(same, "observers never touch the audio", rate);
}

// ---- 3. refusals and the table ------------------------------------------------------------------------------------------------

void refusals() {
    gCase = "refusals";
    const double rate = 48000;
    Built c;
    c.begin(rate, 4, 256);
    fullChain(c, 2, 2, 1024);
    n60_graph *g = nullptr;
    check(n60_graph_build(c.finish(), &g) == N60_STATUS_OK, "build the production chain", rate);
    if (g == nullptr) return;
    for (const n60_stage_desc &s : c.stages) {
        uint32_t st = 0;
        const bool expectSheddable = s.kind == N60_STAGE_METER_OUT;
        check((n60_graph_read_shed(g, s.stageId, &st) == N60_STATUS_OK) == expectSheddable, "read_shed only for sheddable stages", rate, s.kind);
        if (expectSheddable) continue;
        const n60_param_record r = {s.stageId, N60_PARAM_SHED, 1, 0};
        check(n60_graph_post_params(g, &r, 1) == N60_STATUS_BAD_ARGUMENT, "a kind outside the table refuses the record", rate, s.kind);
        Built f;
        f.begin(rate, 4, 256);
        fullChain(f, 2, 2, 1024);
        for (n60_stage_desc &x : f.stages) {
            if (x.stageId == s.stageId) x.flags = N60_STAGE_FLAG_SHED;
        }
        n60_graph *h = nullptr;
        check(n60_graph_build(f.finish(), &h) == N60_STATUS_BAD_ARGUMENT, "a kind outside the table refuses the build flag", rate, s.kind);
        if (h != nullptr) n60_graph_retire(h);
    }
    // METER_OUT is sheddable; FINAL_METER (runs as a meter) is not.
    const n60_param_record ok = {10, N60_PARAM_SHED, 1, 0};
    check(n60_graph_post_params(g, &ok, 1) == N60_STATUS_OK, "METER_OUT takes the record", rate);
    const n60_param_record half = {10, N60_PARAM_SHED, 0.5f, 0};
    check(n60_graph_post_params(g, &half, 1) == N60_STATUS_BAD_ARGUMENT, "a value other than 0 or 1 is refused", rate);
    uint32_t st = 0;
    check(n60_graph_read_shed(g, 999, &st) == N60_STATUS_BAD_ARGUMENT && n60_graph_read_shed(g, 10, nullptr) == N60_STATUS_BAD_ARGUMENT,
          "read_shed argument checks", rate);
    n60_graph_retire(g);
    // The table is exactly the documented set.
    const uint32_t sheddable[] = {N60_STAGE_ANALYSER_TAP_EQ, N60_STAGE_ANALYSER_TAP_DYN, N60_STAGE_METER_OUT, N60_STAGE_DENOISER,
                                  N60_STAGE_MULTIBAND, N60_STAGE_DEESS, N60_STAGE_IMAGE, N60_STAGE_CROSSTALK, N60_STAGE_CROSSFEED};
    for (uint32_t kind = 0; kind < 128; ++kind) {
        bool want = false;
        for (uint32_t s : sheddable) want = want || s == kind;
        check(n60_graph_stage_sheddable(kind) == (want ? 1u : 0u), "sheddable table", rate, kind);
    }
    // Two more kinds outside the production chain through the build flag: a pair stage and DELAY.
    {
        Built d;
        d.begin(rate, 2, 256);
        d.add(N60_STAGE_HEADPHONE, 40, {-1, 0.5f, 45, 0.09f, 700, 0, 0, 0, 0, 0, 0}, 0, 0, 1, 0, N60_STAGE_FLAG_SHED);
        n60_graph *h = nullptr;
        check(n60_graph_build(d.finish(), &h) == N60_STATUS_BAD_ARGUMENT, "HEADPHONE refuses the build flag", rate);
        if (h != nullptr) n60_graph_retire(h);
        Built e;
        e.begin(rate, 2, 256);
        e.add(N60_STAGE_DELAY, 41, {0}, 0, N60_LANE_ALL, 0, 64, N60_STAGE_FLAG_SHED);
        check(n60_graph_build(e.finish(), &h) == N60_STATUS_BAD_ARGUMENT, "DELAY refuses the build flag", rate);
        if (h != nullptr) n60_graph_retire(h);
    }
}

// ---- 4. built shed, and a rebuild that keeps it shed ----------------------------------------------------------------------

void builtShedAt(double rate, uint32_t block) {
    for (const KindCase &k : audioKinds()) {
        gCase = k.name;
        Built b;
        singleStage(b, rate, block, k, N60_STAGE_FLAG_SHED);
        Rig g;
        check(g.build(b.finish()), "build flagged", rate);
        if (g.g == nullptr) continue;
        const uint32_t L = n60_graph_latency_frames(g.g);
        check(g.shed(k.id) == N60_SHED_SHED, "a build-flagged stage starts shed", rate, g.shed(k.id));
        const uint32_t blocks = static_cast<uint32_t>(0.02 * rate / block) + 1;
        for (uint32_t i = 0; i < blocks; ++i) g.step(block);
        // Republish the same flagged description: an instant swap, then a linear 20 ms fade.
        n60_rebuild_options o{};
        o.structSize = sizeof o;
        o.fadeMs = 0.0f;
        n60_graph_set_rebuild_options(g.g, &o);
        Built b2;
        singleStage(b2, rate, block, k, N60_STAGE_FLAG_SHED);
        check(n60_graph_publish(g.g, b2.finish()) == N60_STATUS_OK, "publish (instant)", rate);
        for (uint32_t i = 0; i < blocks; ++i) { g.step(block); n60_graph_collect(g.g); }
        const uint64_t instantEnd = g.frame;
        o.fadeMs = 20.0f;
        o.reserved = 1;  // linear law
        n60_graph_set_rebuild_options(g.g, &o);
        Built b3;
        singleStage(b3, rate, block, k, N60_STAGE_FLAG_SHED);
        check(n60_graph_publish(g.g, b3.finish()) == N60_STATUS_OK, "publish (fade)", rate);
        for (uint32_t i = 0; i < 4 * blocks + static_cast<uint32_t>(rate * 0.1 / block); ++i) {
            g.step(block);
            n60_graph_collect(g.g);
            check(g.shed(k.id) == N60_SHED_SHED && n60_graph_latency_frames(g.g) == L, "stays shed across the rebuild", rate);
        }
        bool exact = true;
        double diff = 0;
        for (uint32_t c = 0; c < 2; ++c) {
            for (uint64_t n = 0; n < g.frame; ++n) {
                const float d = n >= L ? g.in[c][n - L] : 0.0f;
                if (n < instantEnd) exact = exact && std::memcmp(&g.out[c][n], &d, sizeof d) == 0;
                else diff = std::max(diff, std::fabs(static_cast<double>(g.out[c][n]) - d));
            }
        }
        check(exact, "built shed and an instant republish: the delayed input, bit for bit", rate, L);
        check(diff <= kBound, "a faded republish keeps it shed with no fade-in", rate, diff);
    }
}

// ---- 5. idle wake and allocation ------------------------------------------------------------------------------------------

void idleWakeAt(double rate) {
    gCase = "idle wake";
    const uint32_t block = 512;
    Built b;
    b.begin(rate, 2, block);
    b.add(N60_STAGE_SANITISE, 1, {});
    b.add(N60_STAGE_GAIN, 3, {0.8f});
    b.add(N60_STAGE_CROSSFEED, 24, {0.3f}, 0, 0, 1);
    b.add(N60_STAGE_FINAL_METER, 18, {});
    Rig g;
    check(g.build(b.finish()), "build", rate);
    if (g.g == nullptr) return;
    n60_graph_set_idle_policy(g.g, 1);
    g.zeros = true;
    auto status = [&] {
        n60_idle_status s{};
        s.structSize = sizeof s;
        n60_graph_get_idle_status(g.g, &s);
        return s;
    };
    auto idleWithin = [&](double seconds) {
        for (uint32_t i = 0; i < static_cast<uint32_t>(seconds * rate / block) + 2; ++i) {
            g.step(block);
            if (status().idle != 0) return true;
        }
        return false;
    };
    check(idleWithin(2.0), "idles on silence", rate);
    for (float v : {1.0f, 0.0f}) {
        check(post(g.g, 24, v) == N60_STATUS_OK, "record", rate, v);
        const uint64_t before = status().idleBlocks;
        g.step(block);
        check(status().idle == 0 && status().idleBlocks == before, "a shed or restore record wakes the graph in the same call", rate, v);
        check(idleWithin(2.0), "idles again", rate, v);
    }
}

void allocationAt(double rate) {
    gCase = "allocation";
    const uint32_t block = refFrames(rate);
    auto chain = [&](Built &b, uint32_t f) {
        b.begin(rate, 2, block);
        b.add(N60_STAGE_SANITISE, 1, {});
        b.add(N60_STAGE_DENOISER, 20, denoiserParams(), maskOf(0, 2), 0, 0, 0, f);
        b.add(N60_STAGE_IMAGE, 23, imageParams(), 0, 0, 1, 0, f);
        b.add(N60_STAGE_DEESS, 22, deessParams(), 0, 0, 1, 0, f);
        b.add(N60_STAGE_MULTIBAND, 21, multibandParams(256), 0, 0, 1, 0, f);
        b.add(N60_STAGE_METER_OUT, 32, {}, 0, N60_LANE_ALL, 0, 0, f);
        b.add(N60_STAGE_CROSSFEED, 24, {0.3f}, 0, 0, 1, 0, f);
        b.add(N60_STAGE_CROSSTALK, 25, {8, 2, 0.7f, 6, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, -0.3f, 0, 0, 0, 0, 0, 0, 0, -0.3f, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0}, 0, 0, 1, 0, f);
        b.add(N60_STAGE_FINAL_METER, 18, {});
    };
    Built b;
    chain(b, 0);
    Rig g;
    check(g.build(b.finish()), "build", rate);
    if (g.g == nullptr) return;
    g.in.clear();  // the rig's history vectors would allocate: drop them for this case
    const uint32_t ids[] = {20, 21, 22, 23, 24, 25, 32};
    const uint32_t steps = static_cast<uint32_t>(0.08 * rate / block) + 2;
    const float *ip[2];
    float *op[2];
    std::vector<float> x(2 * block), y(2 * block);
    for (uint32_t c = 0; c < 2; ++c) { ip[c] = x.data() + c * block; op[c] = y.data() + c * block; }
    uint64_t frame = 0;
    long seen = 0;
    for (float v : {1.0f, 0.0f, 1.0f, 0.0f}) {
        for (uint32_t id : ids) post(g.g, id, v);
        for (uint32_t s = 0; s < steps; ++s) {
            for (uint32_t c = 0; c < 2; ++c) for (uint32_t i = 0; i < block; ++i) x[c * block + i] = program(frame + i, c, rate);
            allocs = 0;
            armed = true;
            n60_graph_process(g.g, ip, op, block);
            armed = false;
            seen += allocs.load();
            frame += block;
            if (s == steps / 3) {  // reversals mid-fade
                for (uint32_t id : ids) {
                    post(g.g, id, v == 0.0f ? 1.0f : 0.0f);
                    post(g.g, id, v);
                }
            }
        }
    }
    check(seen == 0, "process allocates nothing while shedding, shed, restoring and reversing", rate, static_cast<double>(seen));
    // G68: fade-less republishes with and without the build flag, caught shed, mid-copy, mid-warm and mid-fade.
    n60_rebuild_options o{};
    o.structSize = sizeof o;
    o.fadeMs = 0.0f;
    n60_graph_set_rebuild_options(g.g, &o);
    seen = 0;
    const uint32_t flagSeq[] = {N60_STAGE_FLAG_SHED, 0u, N60_STAGE_FLAG_SHED, 0u, 0u, N60_STAGE_FLAG_SHED};
    for (uint32_t round = 0; round < 6; ++round) {
        Built bp;
        chain(bp, flagSeq[round]);
        check(n60_graph_publish(g.g, bp.finish()) == N60_STATUS_OK, "publish", rate);
        const uint32_t blocks = 1u + round * 2u;  // land the next publish at different points of the transitions
        for (uint32_t s = 0; s < blocks; ++s) {
            for (uint32_t c = 0; c < 2; ++c) for (uint32_t i = 0; i < block; ++i) x[c * block + i] = program(frame + i, c, rate);
            allocs = 0;
            armed = true;
            n60_graph_process(g.g, ip, op, block);
            armed = false;
            seen += allocs.load();
            frame += block;
            if (s == 0 && round == 4) for (uint32_t id : ids) post(g.g, id, 1.0f);
        }
        n60_graph_collect(g.g);
    }
    check(seen == 0, "process allocates nothing on fade-less republishes of shed and restoring stages", rate, static_cast<double>(seen));
    g.out.clear();
    g.lanes = 0;
}

// ---- 6. reference lab ---------------------------------------------------------------------------------------------------

// The step 1-3 stages: the denoiser on every lane (FFT 2048) and a multiband pair with a 2048-frame look-ahead on every lane pair,
// so every lane is delayed by the same 4096 frames; image, de-ess and crossfeed on the first pair (0 latency); the analyser
// taps and METER_OUT. The crosstalk canceller (512 frames) is on every pair in both chains.
// Builds the chain with (shed = true) or without the step 1-3 stages, in rank order.
// A unit first tap and a decaying tail, so the chain keeps program level and 2^-24 is a tight bound.
std::vector<float> unitLed(uint32_t taps, uint64_t seed) {
    std::vector<float> h = decaying(taps, seed, 0.1f);
    h[0] = 1.0f;
    return h;
}

// A 512-tap canceller with m = 256: direct paths a delayed unit, cross paths -0.3 one frame later.
std::vector<float> labCrosstalk(float strength) {
    constexpr uint32_t T = 512, m = 256;
    std::vector<float> p(4 + 4 * T, 0.0f);
    p[0] = T;
    p[1] = m;
    p[2] = strength;
    p[3] = 6.0f;
    p[4 + m] = 1.0f;
    p[4 + T + m + 1] = -0.3f;
    p[4 + 2 * T + m + 1] = -0.3f;
    p[4 + 3 * T + m] = 1.0f;
    return p;
}

void labChain(Built &b, double rate, uint32_t block, uint32_t mains, uint32_t subs, uint32_t roomTaps, bool withShed) {
    const uint32_t lanes = mains + subs;
    const uint32_t F = N60_STAGE_FLAG_SHED;
    const uint64_t mainMask = maskOf(0, mains);
    b.begin(rate, lanes, block);
    std::vector<float> cleanup(26, 0.0f);
    cleanup[0] = 1; cleanup[1] = 1; cleanup[2] = 20; cleanup[3] = 1; cleanup[5] = 50; cleanup[6] = 3; cleanup[7] = 20; cleanup[9] = 50;
    for (int i = 10; i < 26; ++i) cleanup[i] = -30;
    b.add(N60_STAGE_SANITISE, 1, {});
    b.add(N60_STAGE_METER_IN, 2, {1, 0});
    b.add(N60_STAGE_GAIN, 3, {0.8f});
    b.add(N60_STAGE_CLEANUP, 4, cleanup, 0, 0, 1);
    if (withShed) b.add(N60_STAGE_DENOISER, 20, denoiserParams(), maskOf(0, lanes), 0, 0, 0, F);
    b.add(N60_STAGE_PEQ, 5, {0, 60, 9, 2, 2, 6000, -6, 0.7f, 0, 250, -3, 1.2f, 0, 1500, 2, 1.5f});
    b.add(N60_STAGE_DYN_EQ, 6, {1, 0, 1000, 1, 0, -40, 3, -12, 10, 100, 0, -40, 3, 6, 0, 20});
    b.add(N60_STAGE_FIR, 7, unitLed(2048, 5), mainMask);
    if (withShed) {
        b.add(N60_STAGE_ANALYSER_TAP_EQ, 30, {1}, maskOf(0, 2), 0, 0, kTapRing, F);
        b.add(N60_STAGE_IMAGE, 23, imageParams(), 0, 0, 1, 0, F);
        b.add(N60_STAGE_DEESS, 22, deessParams(), 0, 0, 1, 0, F);
        for (uint32_t p = 0; p + 1 < lanes; p += 2) b.add(N60_STAGE_MULTIBAND, 50 + p, multibandParams(2048), 0, p, p + 1, 0, F);
    }
    b.add(N60_STAGE_COMPRESSOR, 8, {-30, 4, 6, 5, 80, 2, 0, 1, 100, 1});
    b.add(N60_STAGE_EXPANDER, 9, {-50, 2, -20, 5, 80, 1});
    if (withShed) b.add(N60_STAGE_ANALYSER_TAP_DYN, 31, {1}, maskOf(0, 2), 0, 0, kTapRing, F);
    if (withShed) b.add(N60_STAGE_METER_OUT, 10, {}, 0, N60_LANE_ALL, 0, 0, F);
    std::vector<float> bm = {80, 0, static_cast<float>(mains), -1, 120, 0, 0, 0, 0};
    bm.push_back(static_cast<float>(subs - 1));
    for (uint32_t s = 1; s < subs; ++s) { bm.push_back(static_cast<float>(mains + s)); bm.push_back(0); bm.push_back(0); bm.push_back(0); }
    b.add(N60_STAGE_BASS_MGMT, 11, bm, mainMask);
    b.add(N60_STAGE_ROOM_FIR, 12, unitLed(roomTaps, 6), mainMask);
    b.add(N60_STAGE_AMBIENT, 13, {3, 100, 0, 1, 1000, 1, 1, 8000, 0, 1});
    b.add(N60_STAGE_CORE_DYNAMICS, 14, {-30, 4, 6, 5, 80, 2, 0, 1, 100, 1});
    if (withShed) {
        b.add(N60_STAGE_CROSSFEED, 24, {0.3f}, 0, 0, 1, 0, F);
    }
    // E35 S2: the canceller has a latency (256 + m = 512 here), so both chains have it on every lane pair at the same place: shed
    // in the one under test, at strength 0 (a bit-exact delay of the same 512 frames) in the reference.
    for (uint32_t p = 0; p + 1 < lanes; p += 2) {
        b.add(N60_STAGE_CROSSTALK, 70 + p, labCrosstalk(withShed ? 0.7f : 0.0f), 0, p, p + 1, 0, withShed ? F : 0u);
    }
    b.add(N60_STAGE_OUTPUT_GAIN, 15, {0.9f});
    b.add(N60_STAGE_PROTECTION, 16, {1, -1, 1, 50, 5, 1, 2});
    b.add(N60_STAGE_FINAL_SANITISE, 17, {});
    b.add(N60_STAGE_FINAL_METER, 18, {});
}

void labAt(double rate, const char *name, uint32_t mains, uint32_t subs, uint32_t roomTaps, uint32_t block, uint32_t workers) {
    gCase = name;
    constexpr uint32_t kShift = 2048 + 2048;  // denoiser FFT + multiband look-ahead
    Built bs, br;
    labChain(bs, rate, block, mains, subs, roomTaps, true);
    labChain(br, rate, block, mains, subs, roomTaps, false);
    Rig shed, ref;
    check(shed.build(bs.finish(), workers) && ref.build(br.finish(), workers), "build", rate);
    if (shed.g == nullptr || ref.g == nullptr) return;
    check(n60_graph_latency_frames(shed.g) == n60_graph_latency_frames(ref.g) + kShift, "latency is the reference plus the shed delay", rate,
          n60_graph_latency_frames(shed.g), n60_graph_latency_frames(ref.g));
    // Both start with 0.2 s of silence, so the stages' start-up fades (the cleanup sections fade in from build) are over before
    // the program starts; the reference then hears the same stream delayed by the shed latency.
    shed.silentBefore = static_cast<uint64_t>(0.2 * rate);
    const uint32_t blocks = static_cast<uint32_t>(0.45 * rate / block) + kShift / block + 1;
    for (uint32_t i = 0; i < blocks; ++i) shed.step(block);
    // Rebuild the reference input by hand: a delayed copy, block by block.
    {
        const uint32_t lanes = ref.lanes;
        std::vector<float> x(static_cast<size_t>(lanes) * block), y(x.size());
        const float *ip[N60_GRAPH_MAX_CHANNELS];
        float *op[N60_GRAPH_MAX_CHANNELS];
        for (uint32_t i = 0; i < blocks; ++i) {
            for (uint32_t c = 0; c < lanes; ++c) {
                for (uint32_t k = 0; k < block; ++k) {
                    const uint64_t n = static_cast<uint64_t>(i) * block + k;
                    x[c * block + k] = n >= kShift ? shed.in[c][n - kShift] : 0.0f;
                }
                ip[c] = x.data() + static_cast<size_t>(c) * block;
                op[c] = y.data() + static_cast<size_t>(c) * block;
            }
            n60_graph_process(ref.g, ip, op, block);
            for (uint32_t c = 0; c < lanes; ++c) ref.out[c].insert(ref.out[c].end(), op[c], op[c] + block);
        }
    }
    double diff = 0, peak = 0;
    for (uint32_t c = 0; c < shed.lanes; ++c) {
        for (size_t n = 0; n < shed.out[c].size(); ++n) {
            diff = std::max(diff, std::fabs(static_cast<double>(shed.out[c][n]) - ref.out[c][n]));
            peak = std::max(peak, std::fabs(static_cast<double>(ref.out[c][n])));
        }
    }
    check(peak > 0.02, "the chain carries signal", rate, peak);
    check(diff <= kBound, "steps 1-3 shed match the chain without them plus an equal delay", rate, diff);
}


// ---- 7. republish (G68) ---------------------------------------------------------------------------------------------------

// The stages of the republish cases: every audio kind of audioKinds() on a pair, and the largest denoiser (8 lanes, FFT 4096:
// about 770 KB of state, more than any callback's bulk allowance, so its restore copy must spread over callbacks).
struct Shape {
    const char *name;
    uint32_t lanes;
    uint32_t id;
    std::function<void(Built &, uint32_t flags)> add;
    bool streamCarried;  // a republish carries the running stream (multiband, de-ess, image); the others start fresh
};

const std::vector<Shape> &republishShapes() {
    static const std::vector<Shape> s = [] {
        std::vector<Shape> v;
        for (const KindCase &k : audioKinds()) {
            const bool carried = k.id == 21 || k.id == 22 || k.id == 23;
            v.push_back({k.name, 2, k.id, k.add, carried});
        }
        v.push_back({"denoiser 8 lanes FFT 4096", 8, 20, [](Built &b, uint32_t f) {
                         b.add(N60_STAGE_DENOISER, 20, {1, 2, 0, -60, 0, 0, 0, 0, 0}, maskOf(0, 8), 0, 0, 0, f);
                     }, false});
        return v;
    }();
    return s;
}

void shapeBuild(Built &b, double rate, uint32_t block, const Shape &s, uint32_t flags) {
    b.begin(rate, s.lanes, block);
    b.add(N60_STAGE_SANITISE, 1, {});
    s.add(b, flags);
    b.add(N60_STAGE_FINAL_METER, 18, {});
}

// A fade-less republish of the same stage, with or without the build flag (what the S7b host does on every publish).
bool republish(Rig &g, const Shape &s, uint32_t block, uint32_t flags) {
    n60_rebuild_options o{};
    o.structSize = sizeof o;
    o.fadeMs = 0.0f;
    n60_graph_set_rebuild_options(g.g, &o);
    Built b;
    shapeBuild(b, g.rate, block, s, flags);
    return n60_graph_publish(g.g, b.finish()) == N60_STATUS_OK;
}

// Freshly built twins of the stage, twin c fed from frame r + c blocks with the given denoiser profile: a restored stage
// restarts from its state at build in the block its copy finishes, so its output matches one of them.
struct Fresh {
    std::deque<Built> b;
    std::deque<Rig> rig;
    uint64_t r = 0;
    uint32_t block = 0;
    void start(const Shape &s, double rate, uint32_t blk, uint64_t from, uint32_t count, const n60_denoiser_state *profile) {
        r = from;
        block = blk;
        b.resize(count);
        rig.resize(count);
        for (uint32_t c = 0; c < count; ++c) {
            shapeBuild(b[c], rate, blk, s, 0);
            check(rig[c].build(b[c].finish()), "build fresh", rate);
            rig[c].offset = from + static_cast<uint64_t>(c) * blk;
            if (profile != nullptr && rig[c].g != nullptr) n60_graph_denoiser_import(rig[c].g, profile);
        }
    }
    void step(uint64_t frame) {
        for (uint32_t c = 0; c < rig.size(); ++c) {
            if (rig[c].g != nullptr && frame >= r + static_cast<uint64_t>(c) * block) rig[c].step(block);
        }
    }
};

std::vector<float> delayedLane(const Rig &g, uint32_t c, uint32_t L) {
    std::vector<float> d(g.in[c].size(), 0.0f);
    for (size_t n = L; n < d.size(); ++n) d[n] = g.in[c][n - L];
    return d;
}

// Steps the graph (and the fresh twins) until the stage reads `state`; the frame, or 0 after `maxBlocks`.
uint64_t runUntil(Rig &g, Fresh *f, uint32_t id, uint32_t state, uint32_t block, uint32_t maxBlocks, uint32_t L) {
    for (uint32_t i = 0; i < maxBlocks; ++i) {
        if (f != nullptr) f->step(g.frame);
        g.step(block);
        check(n60_graph_latency_frames(g.g) == L, "latency never moves", g.rate, n60_graph_latency_frames(g.g));
        if (g.shed(id) == state) return g.frame;
    }
    return 0;
}

void stepBoth(Rig &g, Fresh *f, uint32_t block, uint32_t blocks) {
    for (uint32_t i = 0; i < blocks; ++i) {
        if (f != nullptr) f->step(g.frame);
        g.step(block);
    }
}

struct Match {
    uint32_t cand = 0;
    double diff = 1e30;
    double worst = 1e30;
};

// The fresh twin the output matches from `e2` (running again) on, and its restore step beyond the linear crossfade bound.
// Before that twin is heard (its start + L) the output must be the delayed input, bit for bit: checked from `r`.
Match matchFresh(const Rig &g, const Fresh &f, uint32_t L, uint32_t fade, uint64_t e2, const char *what) {
    Match m;
    for (uint32_t cand = 0; cand < f.rig.size(); ++cand) {
        const uint64_t start = f.r + static_cast<uint64_t>(cand) * f.block;
        if (start >= e2) break;
        double w = 0, dd = 0;
        for (uint32_t c = 0; c < g.lanes; ++c) {
            std::vector<float> y(g.out[c].size(), 0.0f);
            for (uint64_t n = 0; n < f.rig[cand].frame && start + n < y.size(); ++n) y[start + n] = f.rig[cand].out[c][n];
            w = std::max(w, stepExcess(g.out[c], delayedLane(g, c, L), y, start, e2, fade));
            for (uint64_t n = e2; n < g.frame; ++n) dd = std::max(dd, std::fabs(static_cast<double>(g.out[c][n]) - y[n]));
        }
        if (dd < m.diff) {
            m = Match{cand, dd, w};
        }
    }
    check(m.diff <= kBound, what, g.rate, m.diff, m.cand);
    check(m.worst <= 0, "restore step within the linear crossfade bound", g.rate, m.worst, m.cand);
    bool exact = true;
    const uint64_t heard = std::min<uint64_t>(f.r + static_cast<uint64_t>(m.cand) * f.block + L, e2);
    for (uint32_t c = 0; c < g.lanes; ++c) {
        const std::vector<float> d = delayedLane(g, c, L);
        for (uint64_t n = f.r; n < heard; ++n) exact = exact && std::memcmp(&g.out[c][n], &d[n], sizeof(float)) == 0;
    }
    check(exact, "the delayed input is heard, bit for bit, until the restarted stage fades in (no silence)", g.rate, L);
    return m;
}

// `frozen`: the stage has not run since `held` was taken, so the whole profile matches; once it runs again only the learned
// noise profile is compared (the adaptive minimum tracking moves on, as in kindAt).
bool sameProfile(n60_graph *g, const n60_denoiser_state &held, bool frozen) {
    n60_denoiser_state *now = new n60_denoiser_state;
    const size_t bins = held.fftSize / 2 + 1;
    const bool ok = n60_graph_denoiser_export(g, now) != 0 && now->fftSize == held.fftSize && now->flags == held.flags &&
                    std::memcmp(now->noise, held.noise, sizeof(float) * bins) == 0 &&
                    (!frozen || (std::memcmp(now->adaptiveMin, held.adaptiveMin, sizeof(float) * bins) == 0 &&
                                 std::memcmp(now->captureSum, held.captureSum, sizeof(float) * bins) == 0 &&
                                 now->adaptiveFrames == held.adaptiveFrames && now->adaptiveBlocks == held.adaptiveBlocks));
    delete now;
    return ok;
}

// G68 items 1, 2 and 4: a republish carries the shed state. (A) a shed stage republished without the flag restores through
// the spread copy (no reset at adopt) with the delayed input heard meanwhile; (B) the sequence restore, shed again before
// the copy is done, republish keeps the denoiser profile; (C) a republish mid-copy and (D) mid-warm restart the restore
// from the state at build; (E) a running stage republished with the flag sheds through its warm and fade (no silence).
void republishAt(double rate, uint32_t block, const Shape &s) {
    gCase = s.name;
    const uint32_t fade = static_cast<uint32_t>(std::lround(0.010 * rate));
    const uint64_t allowance = n60_graph_debug_rt_budget(block);
    const bool profile = s.id == 20;
    const bool big = s.lanes == 8;
    // G121: the heard ring (lanes x latency floats, 128 KiB here) is copied over callbacks too, at most the allowance each.
    const uint32_t ringSpread = big ? static_cast<uint32_t>((8ull * 4096 * sizeof(float) + 4095) / 4096) * 2 + 6 : 0u;  // worst case: the restore copy takes the allowance, the ring gets the 4 KiB minimum
    const uint32_t count = static_cast<uint32_t>((1u << 20) / allowance) + 4 + ringSpread;  // copy blocks for up to 1 MiB of state
    const uint32_t maxBlocks = 20000;
    Built b;
    shapeBuild(b, rate, block, s, 0);
    Rig g;
    check(g.build(b.finish()), "build", rate);
    if (g.g == nullptr) return;
    const uint32_t L = n60_graph_latency_frames(g.g);
    const uint32_t lead = static_cast<uint32_t>(0.05 * rate / block) + 1;
    const uint32_t hold = static_cast<uint32_t>(0.02 * rate / block) + 1;
    n60_denoiser_state *held = new n60_denoiser_state;
    auto shedFully = [&] {
        check(post(g.g, s.id, 1.0f) == N60_STATUS_OK, "shed record", rate);
        check(runUntil(g, nullptr, s.id, N60_SHED_SHED, block, maxBlocks, L) != 0, "shed", rate);
        stepBoth(g, nullptr, block, hold);
        if (profile) check(n60_graph_denoiser_export(g.g, held) != 0, "export", rate);
    };
    auto settle = [&](Fresh &f, const char *what) -> Match {
        const uint64_t e2 = runUntil(g, &f, s.id, N60_SHED_RUNNING, block, maxBlocks, L);
        check(e2 != 0 && e2 - f.r <= static_cast<uint64_t>(L) + fade + (count + 4ull) * block, "running again within latency + 10 ms + the copy",
              rate, static_cast<double>(e2 - f.r));
        if (e2 == 0) return Match{};
        if (profile) check(sameProfile(g.g, *held, false), "the denoiser profile is held", rate);
        stepBoth(g, &f, block, hold);
        return matchFresh(g, f, L, fade, e2, what);
    };
    stepBoth(g, nullptr, block, lead);

    // (A) Shed, then republish without the flag: the new stage restores; the copy never runs at once at adopt.
    shedFully();
    uint32_t copyBlocks = 0;
    {
        Fresh f;
        f.start(s, rate, block, g.frame, count, profile ? held : nullptr);
        check(republish(g, s, block, 0), "publish without the flag", rate);
        f.step(g.frame);
        g.step(block);
        n60_graph_collect(g.g);
        // The ring copy may defer the swap (G121): the live snapshot reads shed until it is done, then restoring.
        for (uint32_t i = 0; i < ringSpread && g.shed(s.id) == N60_SHED_SHED; ++i) {
            f.step(g.frame);
            g.step(block);
        }
        check(g.shed(s.id) == N60_SHED_RESTORING, "(A) published without the flag: restoring, not reset at adopt", rate, g.shed(s.id));
        // The adopt copied only the ring (and, for a denoiser, nothing else: its restore export is charged separately).
        const uint64_t adoptBytes = n60_graph_debug_small_carry_bytes(g.g);
        const uint64_t ringOnly = static_cast<uint64_t>(L) * s.lanes * sizeof(float);
        if (!s.streamCarried) check(adoptBytes <= ringOnly, "(A) the adopt copies the ring, not the stage state", rate, static_cast<double>(adoptBytes),
                                    static_cast<double>(ringOnly));
        const Match m = settle(f, "(A) after the republish the output matches a freshly built stage");
        copyBlocks = m.cand;
        if (big) check(m.cand >= 1, "(A) the large restore copy is spread over callbacks", rate, m.cand);
    }
    if (std::getenv("SHED_VERBOSE")) std::printf("%s %.0f block %u L=%u copy blocks %u\n", s.name, rate, block, L, copyBlocks);

    // Blocks of a record's restore that leave its copy unfinished: the adopt's copy took copyBlocks with the ring copy charged
    // first; a record's copy has that much more room.
    const uint64_t ringBytes = static_cast<uint64_t>(L) * s.lanes * sizeof(float);
    const uint32_t ringBlocks = static_cast<uint32_t>((ringBytes + allowance - 1) / allowance);
    const uint32_t midCopy = copyBlocks > ringBlocks + 1 ? copyBlocks - 1 - ringBlocks : 1u;
    if (copyBlocks >= 2) {
        // (B) Restore, shed again before the copy is done, republish with the flag: the profile is kept throughout, and the
        // later restore starts from the state at build with that profile.
        shedFully();
        check(post(g.g, s.id, 0.0f) == N60_STATUS_OK, "restore record", rate);
        stepBoth(g, nullptr, block, copyBlocks - 1);
        check(g.shed(s.id) == N60_SHED_RESTORING, "(B) mid-copy", rate, g.shed(s.id));
        check(post(g.g, s.id, 1.0f) == N60_STATUS_OK, "shed record", rate);
        stepBoth(g, nullptr, block, 1);
        check(g.shed(s.id) == N60_SHED_SHED, "(B) shed again", rate, g.shed(s.id));
        if (profile) check(sameProfile(g.g, *held, true), "(B) shed again mid-copy: the profile is kept", rate);
        check(republish(g, s, block, N60_STAGE_FLAG_SHED), "publish with the flag", rate);
        stepBoth(g, nullptr, block, hold);
        n60_graph_collect(g.g);
        check(g.shed(s.id) == N60_SHED_SHED, "(B) republished with the flag: still shed", rate, g.shed(s.id));
        if (profile) check(sameProfile(g.g, *held, true), "(B) ... and the republish keeps the profile", rate);
        Fresh f;
        f.start(s, rate, block, g.frame, count, profile ? held : nullptr);
        check(post(g.g, s.id, 0.0f) == N60_STATUS_OK, "restore record", rate);
        settle(f, "(B) restore after the republish matches a freshly built stage");

        // (C) Republish without the flag mid-copy: the new stage restarts the copy (never runs half reset).
        shedFully();
        check(post(g.g, s.id, 0.0f) == N60_STATUS_OK, "restore record", rate);
        stepBoth(g, nullptr, block, copyBlocks - 1);
        check(g.shed(s.id) == N60_SHED_RESTORING, "(C) mid-copy", rate, g.shed(s.id));
        Fresh f2;
        f2.start(s, rate, block, g.frame, count, profile ? held : nullptr);
        check(republish(g, s, block, 0), "publish without the flag", rate);
        const Match m = settle(f2, "(C) a republish mid-copy restarts the copy: the output matches a freshly built stage");
        check(m.cand >= 1, "(C) the restarted copy is spread over callbacks", rate, m.cand);
        n60_graph_collect(g.g);

        // (F) A flood of alternating restore and shed records mid-copy (one block's mailbox) ends shed with the profile kept,
        // and the next restore still matches a freshly built stage (the hold is exported once and imported once, G68).
        shedFully();
        check(post(g.g, s.id, 0.0f) == N60_STATUS_OK, "restore record", rate);
        stepBoth(g, nullptr, block, midCopy);
        check(g.shed(s.id) == N60_SHED_RESTORING, "(F) mid-copy", rate, g.shed(s.id));
        bool posted = true;
        for (uint32_t i = 0; i < 100; ++i) posted = posted && post(g.g, s.id, (i & 1u) != 0 ? 0.0f : 1.0f) == N60_STATUS_OK;
        posted = posted && post(g.g, s.id, 1.0f) == N60_STATUS_OK;
        check(posted, "(F) records", rate);
        stepBoth(g, nullptr, block, hold);
        check(g.shed(s.id) == N60_SHED_SHED, "(F) shed after the flood", rate, g.shed(s.id));
        if (profile) check(sameProfile(g.g, *held, true), "(F) the flood keeps the profile", rate);
        Fresh f3;
        f3.start(s, rate, block, g.frame, count, profile ? held : nullptr);
        check(post(g.g, s.id, 0.0f) == N60_STATUS_OK, "restore record", rate);
        settle(f3, "(F) restore after the flood matches a freshly built stage");
    }

    if (L > (copyBlocks + 2u) * block) {
        // (D) Republish without the flag while the restored stage warms silently: the warm restarts from the state at build.
        shedFully();
        check(post(g.g, s.id, 0.0f) == N60_STATUS_OK, "restore record", rate);
        stepBoth(g, nullptr, block, copyBlocks + 1);
        check(g.shed(s.id) == N60_SHED_RESTORING, "(D) warming", rate, g.shed(s.id));
        Fresh f;
        f.start(s, rate, block, g.frame, count, profile ? held : nullptr);
        check(republish(g, s, block, 0), "publish without the flag", rate);
        settle(f, "(D) a republish mid-warm restarts the warm: the output matches a freshly built stage");
        n60_graph_collect(g.g);
    }
    delete held;

    // (E) A running stage republished with the flag sheds through its warm and fade: never silent, then the delayed input.
    {
        Rig h;
        Built bh;
        shapeBuild(bh, rate, block, s, 0);
        check(h.build(bh.finish()), "build", rate);
        if (h.g == nullptr) return;
        stepBoth(h, nullptr, block, lead);
        const uint64_t a = h.frame;
        check(republish(h, s, block, N60_STAGE_FLAG_SHED), "publish with the flag", rate);
        h.step(block);
        n60_graph_collect(h.g);
        const uint32_t first = h.shed(s.id);
        check(first == N60_SHED_SHEDDING || (L == 0 && first == N60_SHED_SHED), "(E) published with the flag: shedding, not shed at once", rate, first);
        const uint64_t e = first == N60_SHED_SHED ? h.frame : runUntil(h, nullptr, s.id, N60_SHED_SHED, block, maxBlocks, L);
        check(e != 0 && e - a <= static_cast<uint64_t>(L) + fade + 2u * block, "(E) shed within latency + 10 ms", rate, static_cast<double>(e - a));
        stepBoth(h, nullptr, block, hold);
        double level = 0;
        bool exact = true;
        for (uint32_t c = 0; c < h.lanes; ++c) {
            const std::vector<float> d = delayedLane(h, c, L);
            for (uint64_t n = a; n < a + L && n < h.frame; ++n) level = std::max(level, std::fabs(static_cast<double>(h.out[c][n])));
            for (uint64_t n = e; n < h.frame; ++n) exact = exact && std::memcmp(&h.out[c][n], &d[n], sizeof(float)) == 0;
        }
        // A stage whose stream a republish does not carry starts fresh, as any fade-less republish of it would; the others
        // are heard through the warm.
        if (L != 0 && s.streamCarried) check(level > 0.01, "(E) not silent for the latency after the republish", rate, level);
        check(exact, "(E) then the input delayed by the latency, bit for bit", rate, L);
    }
}

// G68 (review round 2): the republish target survives a second carry. With a 65536-tap program FIR the fade-less swap is
// deferred (the FIR copies over callbacks) and the shed state is carried again at the swap, while a multiband with the
// 16384-frame maximum look-ahead is still warming, so the target must not be read from its phase. A republish with a fade
// carries it once and both instances render. In each case the stage ends at the published target, or the last record's.
void republishDeferredAt(double rate, uint32_t block) {
    gCase = "deferred and faded republish";
    auto chain = [&](Built &b, uint32_t f) {
        b.begin(rate, 2, block);
        b.add(N60_STAGE_SANITISE, 1, {});
        b.add(N60_STAGE_FIR, 7, decaying(65536, 5, 0.02f), maskOf(0, 2));
        b.add(N60_STAGE_MULTIBAND, 21, multibandParams(16384), 0, 0, 1, 0, f);
        b.add(N60_STAGE_FINAL_METER, 18, {});
    };
    const uint32_t maxBlocks = static_cast<uint32_t>(2.0 * rate / block) + 64;  // the 65536-tap carry plus warm and fade
    auto publishAs = [&](Rig &g, uint32_t flags, float fadeMs) {
        n60_rebuild_options o{};
        o.structSize = sizeof o;
        o.fadeMs = fadeMs;
        n60_graph_set_rebuild_options(g.g, &o);
        Built b;
        chain(b, flags);
        return n60_graph_publish(g.g, b.finish()) == N60_STATUS_OK;
    };
    auto settled = [&](Rig &g) {  // steps until the published snapshot is live; false if it never is
        for (uint32_t i = 0; i < maxBlocks; ++i) {
            n60_graph_stats st{};
            n60_graph_get_stats(g.g, &st);
            if (st.liveEpoch == st.publishedEpoch) {
                n60_graph_collect(g.g);
                return true;
            }
            g.step(block);
        }
        return false;
    };
    struct Case {
        const char *what;
        bool shedFirst;   // shed by a record before the republish
        uint32_t flags;   // the republish's build flag
        int record;       // a record posted while the swap is deferred (-1: none)
        float fadeMs;
        uint32_t expect;  // the final state
    };
    const Case cases[] = {
        {"running, republished with the flag (deferred): ends shed", false, N60_STAGE_FLAG_SHED, -1, 0.0f, N60_SHED_SHED},
        {"shed, republished without the flag (deferred): ends running", true, 0, -1, 0.0f, N60_SHED_RUNNING},
        {"shed, republished with the flag, restore record while deferred: ends running", true, N60_STAGE_FLAG_SHED, 0, 0.0f, N60_SHED_RUNNING},
        {"running, republished without the flag, shed record while deferred: ends shed", false, 0, 1, 0.0f, N60_SHED_SHED},
        {"running, republished with the flag (20 ms fade): ends shed", false, N60_STAGE_FLAG_SHED, -1, 20.0f, N60_SHED_SHED},
        {"shed, republished without the flag (20 ms fade): ends running", true, 0, -1, 20.0f, N60_SHED_RUNNING},
    };
    for (const Case &c : cases) {
        Built b;
        chain(b, 0);
        Rig g;
        check(g.build(b.finish()), "build", rate);
        if (g.g == nullptr) return;
        stepBoth(g, nullptr, block, 8);
        if (c.shedFirst) {
            check(post(g.g, 21, 1.0f) == N60_STATUS_OK, "shed record", rate);
            check(runUntil(g, nullptr, 21, N60_SHED_SHED, block, maxBlocks, n60_graph_latency_frames(g.g)) != 0, c.what, rate);
        }
        check(publishAs(g, c.flags, c.fadeMs), "publish", rate);
        g.step(block);
        n60_graph_stats st{};
        n60_graph_get_stats(g.g, &st);
        check(st.liveEpoch != st.publishedEpoch, "the swap is deferred or fading", rate);
        if (c.record >= 0) {
            g.step(block);
            check(post(g.g, 21, static_cast<float>(c.record)) == N60_STATUS_OK, "record while deferred", rate);
            g.step(block);
        }
        check(settled(g), "the republish goes live", rate);
        uint32_t state = g.shed(21);
        for (uint32_t i = 0; i < maxBlocks && state != c.expect; ++i) {
            g.step(block);
            state = g.shed(21);
        }
        check(state == c.expect, c.what, rate, state);
        stepBoth(g, nullptr, block, 16);
        check(g.shed(21) == c.expect, c.what, rate, g.shed(21));
    }
}

// G121: an adopt with several shed stages copies their rings over callbacks. Three shed multibands (64 KiB of ring per stage at
// an 8192-frame look-ahead) in series: 192 KiB of ring against a 64 KiB allowance at block 64. The adopt itself stays within
// the allowance (the ring copy is not in it), the swap waits for the copy (the outgoing snapshot stays live), the delayed
// input is heard bit for bit across it (no silence from a half-copied ring), and a republish during the copy waits for it and
// carries from the finished snapshot.
void ringSpreadAt(double rate) {
    gCase = "ring carry spread";
    const uint32_t block = 64;
    const uint32_t look = 8192;
    const uint64_t allowance = n60_graph_debug_rt_budget(block);
    auto chain = [&](Built &b, uint32_t flags) {
        b.begin(rate, 2, block);
        b.add(N60_STAGE_SANITISE, 1, {});
        for (uint32_t i = 0; i < 3; ++i) b.add(N60_STAGE_MULTIBAND, 31 + i, multibandParams(look), 0, 0, 1, 0, flags);
        b.add(N60_STAGE_FINAL_METER, 18, {});
    };
    auto publish = [&](Rig &g, uint32_t flags) {
        n60_rebuild_options o{};
        o.structSize = sizeof o;
        o.fadeMs = 0.0f;
        n60_graph_set_rebuild_options(g.g, &o);
        Built b;
        chain(b, flags);
        return n60_graph_publish(g.g, b.finish()) == N60_STATUS_OK;
    };
    auto live = [&](Rig &g) {
        n60_graph_stats st{};
        n60_graph_get_stats(g.g, &st);
        return st.liveEpoch == st.publishedEpoch;
    };
    Built b;
    chain(b, N60_STAGE_FLAG_SHED);
    Rig g;
    check(g.build(b.finish()), "build", rate);
    if (g.g == nullptr) return;
    const uint32_t L = n60_graph_latency_frames(g.g);
    check(L == 3 * look, "latency is the three look-aheads", rate, L);
    check(3ull * 2 * look * sizeof(float) > allowance, "the rings exceed one callback's allowance", rate);
    const uint32_t lead = L / block + 40;
    for (uint32_t i = 0; i < lead; ++i) g.step(block);
    const uint64_t from = g.frame;  // the output is the delayed input from here on
    check(g.shed(31) == N60_SHED_SHED && g.shed(33) == N60_SHED_SHED, "built shed", rate);

    // 1. A plain republish: the swap needs several callbacks, the ring copy is not done at adopt.
    check(publish(g, N60_STAGE_FLAG_SHED), "publish", rate);
    uint32_t blocks = 0;
    do {
        g.step(block);
        ++blocks;
    } while (!live(g) && blocks < 400);
    n60_graph_collect(g.g);
    check(live(g), "the republish goes live", rate);
    check(blocks >= 3, "the swap waited for the ring copy over several callbacks", rate, blocks);

    // 2. A republish during the copy: the second waits, then carries from the finished first.
    check(publish(g, N60_STAGE_FLAG_SHED), "publish (first of two)", rate);
    g.step(block);
    check(!live(g), "mid-carry: the outgoing snapshot is still live", rate);
    check(publish(g, N60_STAGE_FLAG_SHED), "publish (second, mid-carry)", rate);
    blocks = 0;
    while (!live(g) && blocks < 800) {
        g.step(block);
        ++blocks;
    }
    for (uint32_t i = 0; i < 40; ++i) g.step(block);
    n60_graph_collect(g.g);
    check(live(g), "the second republish goes live", rate);

    bool exact = true;
    for (uint32_t c = 0; c < 2; ++c) {
        const std::vector<float> d = delayedLane(g, c, L);
        for (uint64_t n = from; n < g.frame; ++n) exact = exact && std::memcmp(&g.out[c][n], &d[n], sizeof(float)) == 0;
    }
    check(exact, "the delayed input is heard bit for bit through both swaps", rate, L);
    check(g.shed(31) == N60_SHED_SHED && g.shed(32) == N60_SHED_SHED && g.shed(33) == N60_SHED_SHED, "still shed", rate);
}

// G121 (review): a shed multiband downstream of a 65536-tap FIR that is carried lazily. The fade-less republish defers its
// swap; the shed stage's ring, written meanwhile from the not-yet-warm FIR output, is copied again at the swap, so after it
// the output equals a graph that was never republished.
void ringSpreadFirAt(double rate, uint32_t block) {
    gCase = "ring carry spread (FIR upstream)";
    auto chain = [&](Built &b) {
        b.begin(rate, 2, block);
        b.add(N60_STAGE_SANITISE, 1, {});
        b.add(N60_STAGE_FIR, 7, decaying(65536, 5, 0.02f), maskOf(0, 2));
        b.add(N60_STAGE_MULTIBAND, 21, multibandParams(4096), 0, 0, 1, 0, N60_STAGE_FLAG_SHED);
        b.add(N60_STAGE_FINAL_METER, 18, {});
    };
    Built ba, bb;
    chain(ba);
    chain(bb);
    Rig ref, g;
    check(ref.build(ba.finish()) && g.build(bb.finish()), "build", rate);
    if (ref.g == nullptr || g.g == nullptr) return;
    const uint32_t lead = 3 * 4096 / block + 8;
    for (uint32_t i = 0; i < lead; ++i) {
        ref.step(block);
        g.step(block);
    }
    n60_rebuild_options o{};
    o.structSize = sizeof o;
    o.fadeMs = 0.0f;
    n60_graph_set_rebuild_options(g.g, &o);
    check(n60_graph_publish(g.g, bb.finish()) == N60_STATUS_OK, "publish", rate);
    const uint32_t maxBlocks = static_cast<uint32_t>(2.0 * rate / block) + 64;
    uint64_t swapped = 0;
    for (uint32_t i = 0; i < maxBlocks && swapped == 0; ++i) {
        ref.step(block);
        g.step(block);
        n60_graph_stats st{};
        n60_graph_get_stats(g.g, &st);
        if (st.liveEpoch == st.publishedEpoch) swapped = g.frame;
    }
    check(swapped != 0, "the deferred republish goes live", rate);
    for (uint32_t i = 0; i < 4096 / block + 16; ++i) {
        ref.step(block);
        g.step(block);
    }
    n60_graph_collect(g.g);
    double diff = 0;
    for (uint32_t c = 0; c < 2; ++c)
        for (uint64_t n = swapped; n < g.frame; ++n) diff = std::max(diff, std::fabs(static_cast<double>(g.out[c][n]) - ref.out[c][n]));
    check(diff <= 1e-5, "after the swap the output equals a graph never republished (the ring was copied again)", rate, diff);
}

// G123: the ring copy never splices the two instances' inputs. A shed multiband (a 16384-frame look-ahead: a 128 KiB heard ring
// against a 64 KiB allowance at block 64) sits after a gain; a fade-less publish changes the gain, so the incoming stage's ring
// is written from a different input than the outgoing one's while the copy is still running. Reference: the same chain without
// the multiband, published the same way, hears the new gain at once; the shed graph must output that, delayed by the look-ahead,
// bit for bit, from the publish to the end of the window (a spliced slot would carry the old gain). The uncapped copy counter
// pins the progress bound: no callback copies more than its allowance plus one 4 KiB chunk.
void ringUpstreamAt(double rate, bool wrapped = false) {  // wrapped: block 16, so a lane (64 KiB) takes four callbacks to copy
    gCase = wrapped ? "ring carry (upstream change, wrapped arc)" : "ring carry (upstream change)";
    const uint32_t block = wrapped ? 16 : 64, look = 16384;
    auto chain = [&](Built &b, float gain, bool shedStage) {
        b.begin(rate, 2, block);
        b.add(N60_STAGE_SANITISE, 1, {});
        b.add(N60_STAGE_GAIN, 5, {gain});
        if (shedStage) b.add(N60_STAGE_MULTIBAND, 31, multibandParams(look), 0, 0, 1, 0, N60_STAGE_FLAG_SHED);
        b.add(N60_STAGE_FINAL_METER, 18, {});
    };
    Built a0, a1, p0, p1;
    chain(a0, 1.0f, true);
    chain(a1, 0.5f, true);
    chain(p0, 1.0f, false);
    chain(p1, 0.5f, false);
    Rig g, plain;
    check(g.build(a0.finish()) && plain.build(p0.finish()), "build", rate);
    if (g.g == nullptr || plain.g == nullptr) return;
    check(2ull * look * sizeof(float) > n60_graph_debug_rt_budget(block), "the ring exceeds one callback's allowance", rate);
    const uint32_t L = n60_graph_latency_frames(g.g);
    check(L == look, "latency is the look-ahead", rate, L);
    // G125: wrapped, the publish lands one block before the ring position wraps, so the slots the incoming stage writes during
    // the copy (the "written arc") run past the end of the ring and wrap to its start, before lane 1's low slots are copied. (The arc cannot saturate: the copy
    // spends at least 1 KiB per frame of the allowance, so it ends within about len/32 frames of a ring of len frames.)
    const uint32_t lead = wrapped ? 2 * look / block - 1 : L / block + 8;
    for (uint32_t i = 0; i < lead; ++i) {
        g.step(block);
        plain.step(block);
    }
    const uint64_t publishAt = g.frame;
    n60_rebuild_options o{};
    o.structSize = sizeof o;
    o.fadeMs = 0.0f;
    n60_graph_set_rebuild_options(g.g, &o);
    n60_graph_set_rebuild_options(plain.g, &o);
    check(n60_graph_publish(g.g, a1.finish()) == N60_STATUS_OK && n60_graph_publish(plain.g, p1.finish()) == N60_STATUS_OK, "publish", rate);
    auto live = [&](Rig &r) {
        n60_graph_stats st{};
        n60_graph_get_stats(r.g, &st);
        return st.liveEpoch == st.publishedEpoch;
    };
    uint32_t blocks = 0;
    do {
        g.step(block);
        plain.step(block);
        ++blocks;
    } while (!live(g) && blocks < 400);
    check(live(g) && blocks >= 2, "the swap waited for the ring copy", rate, blocks);
    const uint64_t until = publishAt + L + 4096;
    while (g.frame < until) {
        g.step(block);
        plain.step(block);
    }
    n60_graph_collect(g.g);
    n60_graph_collect(plain.g);
    // The reference really changed: its output over the last frames is about half its output just before the publish.
    double before = 0, after = 0;
    for (uint64_t n = publishAt - 2048; n < publishAt; ++n) before += std::fabs(plain.out[0][n]);
    for (uint64_t n = publishAt + 2048; n < publishAt + 4096; ++n) after += std::fabs(plain.out[0][n]);
    check(before > 0.0 && after < 0.9 * before, "the publish changed the upstream level", rate, before, after);
    double diff = 0;
    for (uint32_t c = 0; c < 2; ++c)
        for (uint64_t n = publishAt + L - 8 * block; n < until; ++n)
            diff = std::max(diff, std::fabs(static_cast<double>(g.out[c][n]) - plain.out[c][n - L]));
    check(diff <= 1e-6, "the delayed post-publish input is not spliced by the ring copy", rate, diff);
    const uint64_t peak = n60_graph_debug_peak_ring_copy_bytes(g.g);
    check(peak > n60_graph_debug_rt_budget(block) / 2, "the ring copy ran in the render step", rate, static_cast<double>(peak));
    check(peak <= n60_graph_debug_rt_budget(block) + kShedMinChunkBytes, "the ring copy stays within allowance plus one chunk", rate,
          static_cast<double>(peak), static_cast<double>(n60_graph_debug_rt_budget(block)));
}

// G124 (accepted limit, pinned): a shed multiband downstream of a stereo-image stage and a lazily carried 65536-tap FIR. The fade-less
// publish changes the image mode (stereo to true mono: a static change of what the stage hears), so the swap's second carry (planned again because the FIR was not warm) copies the outgoing rings over the
// incoming ones while the two instances see different inputs upstream. The documented limit (shed.hpp): the heard delayed input
// carries the old input until at most the stage's latency after the swap and the new one from then on; every heard sample is
// exactly the old or the new input (never garbage).
void ringFirUpstreamAt(double rate, uint32_t block) {
    gCase = "ring carry (lazy FIR + upstream change)";
    const uint32_t look = 4096;
    auto chain = [&](Built &b, float mode, bool shedStage) {
        b.begin(rate, 2, block);
        b.add(N60_STAGE_SANITISE, 1, {});
        b.add(N60_STAGE_FIR, 7, decaying(65536, 5, 0.02f), maskOf(0, 2));
        std::vector<float> image = imageParams();
        image[0] = mode;
        image[1] = 0;  // widener and mono low band off: the mode is a static matrix, with no filter memory to blur the changeover
        image[2] = 0;
        b.add(N60_STAGE_IMAGE, 8, image, 0, 0, 1);
        if (shedStage) b.add(N60_STAGE_MULTIBAND, 21, multibandParams(look), 0, 0, 1, 0, N60_STAGE_FLAG_SHED);
        b.add(N60_STAGE_FINAL_METER, 18, {});
    };
    Built s0, s1, p0, p1;
    chain(s0, 0.0f, true);
    chain(s1, 2.0f, true);
    chain(p0, 0.0f, false);
    chain(p1, 2.0f, false);
    Rig g, old, fresh;  // old: stereo throughout; fresh: true mono throughout (same FIR and input)
    check(g.build(s0.finish()), "build", rate);
    check(old.build(p0.finish()), "build old", rate);
    check(fresh.build(p1.finish()), "build fresh", rate);
    if (g.g == nullptr || old.g == nullptr || fresh.g == nullptr) return;
    const uint32_t L = n60_graph_latency_frames(g.g) - n60_graph_latency_frames(old.g);
    check(L == look, "the shed stage adds its look-ahead", rate, L);
    for (uint32_t i = 0; i < 3 * look / block + 8; ++i) {
        g.step(block);
        old.step(block);
        fresh.step(block);
    }
    n60_rebuild_options o{};
    o.structSize = sizeof o;
    o.fadeMs = 0.0f;
    n60_graph_set_rebuild_options(g.g, &o);
    check(n60_graph_publish(g.g, s1.finish()) == N60_STATUS_OK, "publish", rate);
    const uint32_t maxBlocks = static_cast<uint32_t>(2.0 * rate / block) + 64;
    uint64_t swapped = 0;
    for (uint32_t i = 0; i < maxBlocks && swapped == 0; ++i) {
        g.step(block);
        old.step(block);
        fresh.step(block);
        n60_graph_stats st{};
        n60_graph_get_stats(g.g, &st);
        if (st.liveEpoch == st.publishedEpoch) swapped = g.frame;
    }
    check(swapped != 0, "the deferred republish goes live", rate);
    const uint64_t until = swapped + static_cast<uint64_t>(0.3 * rate);
    while (g.frame < until) {
        g.step(block);
        old.step(block);
        fresh.step(block);
    }
    n60_graph_collect(g.g);
    // The shed output at n is the plain chain's output at n - L. The ring heard at the swap holds the L frames the live instance
    // heard before it, which carry the old input: so for L frames after the swap (less the swap block, which the live instance
    // still renders, and one more) the output is the old input, exactly, because the second carry copies the outgoing ring over
    // the incoming one. The slots the incoming stage wrote after that plan keep the new input: that is the limit, a changeover
    // spread over at most the stage latency. Not pinned sample by sample after it: the stereo-image stage smooths its matrix, so
    // the plain references settle over tens of milliseconds. A quarter second after the swap the output is the new input only.
    const double tol = 1e-4;
    double oldDiff = 0, newDiff = 0;
    for (uint32_t c = 0; c < 2; ++c) {
        for (uint64_t n = swapped; n + 2 * block < swapped + L; ++n)
            oldDiff = std::max(oldDiff, std::fabs(static_cast<double>(g.out[c][n]) - old.out[c][n - L]));
        for (uint64_t n = swapped + static_cast<uint64_t>(0.25 * rate); n < until; ++n)
            newDiff = std::max(newDiff, std::fabs(static_cast<double>(g.out[c][n]) - fresh.out[c][n - L]));
    }
    check(oldDiff <= tol, "for the latency after the swap the heard input is the old one (the outgoing ring)", rate, oldDiff);
    check(newDiff <= tol, "a quarter second after the swap the heard input is the new one only (no persistent splice)", rate, newDiff);
}

// G125: a stage that becomes heard during a copy-only deferral. Stage 31 (look 16384, shed) has a heard ring that takes several
// callbacks to copy; stage 33 (look 512) is warming for a shed when the republish is adopted (a warming ring is not heard, so
// the first carry plans nothing) and its warm ends during the wait, so the swap's second carry finds it fading: heard, with
// ringSrcOff still 0, which is when the second carry plans its ring. The reference rig is never republished and gets the same
// record at the same callback. From the swap on the republished graph must match it bit for bit; that needs the ring copy,
// because the incoming stage has written only the callbacks since the adopt (checked: without the plan it differs by up to
// 0.66 at 44.1 kHz).
void ringHeardMidCopyAt(double rate) {
    gCase = "ring carry (stage heard mid-copy)";
    const uint32_t block = 16, bigLook = 16384, smallLook = 512;
    auto chain = [&](Built &b) {
        b.begin(rate, 2, block);
        b.add(N60_STAGE_SANITISE, 1, {});
        b.add(N60_STAGE_MULTIBAND, 31, multibandParams(bigLook), 0, 0, 1, 0, N60_STAGE_FLAG_SHED);
        b.add(N60_STAGE_MULTIBAND, 33, multibandParams(smallLook), 0, 0, 1, 0, N60_STAGE_FLAG_SHED);
        b.add(N60_STAGE_FINAL_METER, 18, {});
    };
    Built b0, b1, r0;
    chain(b0);
    chain(b1);
    chain(r0);
    Rig g, ref;
    check(g.build(b0.finish()), "build", rate);
    check(ref.build(r0.finish()), "build reference", rate);
    if (g.g == nullptr || ref.g == nullptr) return;
    const uint32_t L = n60_graph_latency_frames(g.g);
    check(L == bigLook + smallLook, "latency is the two look-aheads", rate, L);
    auto both = [&]() {
        g.step(block);
        ref.step(block);
    };
    for (uint32_t i = 0; i < L / block + 40; ++i) both();
    // Both are built shed; restore the small one so it is running (not heard) at the adopt.
    check(post(g.g, 33, 0.0f) == N60_STATUS_OK && post(ref.g, 33, 0.0f) == N60_STATUS_OK, "restore record accepted", rate);
    uint32_t guard = 0;
    while ((g.shed(33) != N60_SHED_RUNNING || ref.shed(33) != N60_SHED_RUNNING) && guard++ < 4000) both();
    check(g.shed(33) == N60_SHED_RUNNING && g.shed(31) == N60_SHED_SHED, "stage 33 running, stage 31 shed", rate);
    check(g.frame == ref.frame, "rigs aligned", rate);
    n60_rebuild_options o{};
    o.structSize = sizeof o;
    o.fadeMs = 0.0f;
    n60_graph_set_rebuild_options(g.g, &o);
    check(post(g.g, 33, 1.0f) == N60_STATUS_OK && post(ref.g, 33, 1.0f) == N60_STATUS_OK, "shed record accepted", rate);
    for (uint32_t i = 0; i < smallLook / block - 6; ++i) both();  // warming, with the warm ending during the copy
    check(g.shed(33) == N60_SHED_SHEDDING, "stage 33 is warming at the adopt", rate);
    check(n60_graph_publish(g.g, b1.finish()) == N60_STATUS_OK, "publish", rate);
    both();
    auto live = [&]() {
        n60_graph_stats st{};
        n60_graph_get_stats(g.g, &st);
        return st.liveEpoch == st.publishedEpoch;
    };
    check(!live(), "mid-copy: the outgoing snapshot is still live", rate);
    uint32_t blocks = 0;
    while (!live() && blocks < 800) {
        both();
        ++blocks;
    }
    check(live() && blocks >= 1, "the republish goes live after the copy", rate, blocks);
    const uint64_t liveAt = g.frame;
    for (uint32_t i = 0; i < L / block + 80; ++i) both();
    check(g.shed(33) == N60_SHED_SHED && g.shed(31) == N60_SHED_SHED, "both stages reach shed", rate);
    n60_graph_collect(g.g);
    double worst = 0.0;
    for (uint32_t c = 0; c < 2; ++c)
        for (uint64_t n = liveAt; n < g.frame; ++n) worst = std::max(worst, static_cast<double>(std::fabs(g.out[c][n] - ref.out[c][n])));
    check(worst == 0.0, "the republished graph matches the never-republished one from the swap on", rate, worst);
}

}  // namespace

int main(int argc, char **argv) {
    const bool quick = argc > 1 && std::strcmp(argv[1], "quick") == 0;
    refusals();
    for (double rate : kRates) {
        const uint32_t ref = refFrames(rate), stress = ref / 4;
        for (uint32_t workers : {0u, 2u}) lateBlocksAt(rate, ref, workers);
        lateBlocksAt(rate, stress, 0);
        for (const KindCase &k : audioKinds()) {
            kindAt(rate, ref, k, 0);
            if (!quick) kindAt(rate, stress, k, 2);
        }
        reversalAt(rate, ref, audioKinds()[1]);  // multiband: a ring
        reversalAt(rate, ref, audioKinds()[3]);  // image: none
        observersAt(rate, ref);
        builtShedAt(rate, ref);
        if (!quick) builtShedAt(rate, stress);
        idleWakeAt(rate);
        allocationAt(rate);
        // The republish cases of the 8-lane FFT 4096 denoiser (dozens of fresh twins) and the 65536-tap deferred swap are the
        // costly ones and depend on the block's bulk allowance, not the rate: they run at the lowest, a middle and the highest
        // rate (keeps core-linux, with the portable FFT, inside its timeout). Every other republish case runs at all eight.
        const bool heavy = rate == 44100.0 || rate == 96000.0 || rate == 384000.0;
        for (const Shape &s : republishShapes()) {
            if (s.lanes == 8 && !heavy) continue;
            republishAt(rate, s.lanes == 8 ? stress : ref, s);  // the large denoiser at the smallest allowance
            if (!quick && s.lanes == 8 && rate == 384000.0) republishAt(rate, ref, s);
        }
        if (heavy) republishDeferredAt(rate, ref);
        ringSpreadAt(rate);
        ringUpstreamAt(rate);
        ringUpstreamAt(rate, true);
        ringHeardMidCopyAt(rate);
        if (heavy) ringSpreadFirAt(rate, ref);
        if (heavy) ringFirUpstreamAt(rate, ref);
        for (uint32_t workers : {0u, 2u}) {
            labAt(rate, "lab: every-stage stereo", 2, 2, 8192, ref, workers);
            labAt(rate, "lab: R2 5.1 + 2 subs", 6, 2, 4096, ref, workers);
        }
        if (!quick) labAt(rate, "lab: every-stage stereo (stress blocks)", 2, 2, 8192, stress, 2);
        std::printf("rate %.0f done\n", rate);
    }
    if (failures != 0) {
        std::fprintf(stderr, "%d shed check(s) failed\n", failures);
        return 1;
    }
    std::puts("shed tests passed");
    return 0;
}
