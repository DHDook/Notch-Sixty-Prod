// E19 S12c-sub: behavioural harness for N60_STAGE_PROBE_FEED (libn60core ABI v51) through the C ABI at the eight standard
// rates. The feed puts the cued sweep of ABI v48 on the lanes of one group at the input of the MIMO stage that follows it,
// after bass management and routing. References are written here: the E11 ESS generator for the stimulus, the closed-form
// delay L of the unarmed stage, and the public decimate / interpolate calls for the armed stage.
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <new>
#include <vector>

#include "n60/graph.h"
#include "n60/measure.h"
#include "n60/mimo.h"

static std::atomic<bool> armedAlloc{false};
static std::atomic<long> allocs{0};
static void *countedAlloc(std::size_t n) {
    if (armedAlloc.load()) allocs.fetch_add(1);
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

static const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
constexpr uint32_t kBlock = 512;
constexpr uint32_t SOLO = 11, CUE = 12;
typedef std::vector<std::vector<float>> Lanes;

static n60_stage_desc stg(uint32_t kind, uint32_t id, const float *p, uint32_t np, uint64_t mask) {
    n60_stage_desc s;
    std::memset(&s, 0, sizeof s);
    s.structSize = sizeof s;
    s.kind = kind;
    s.stageId = id;
    s.laneMask = mask;
    s.params = p;
    s.paramCount = np;
    return s;
}

static n60_graph_desc descOf(double rate, uint32_t ch, const n60_stage_desc *st, uint32_t n) {
    n60_graph_desc d;
    std::memset(&d, 0, sizeof d);
    d.structSize = sizeof d;
    d.abiVersion = N60_GRAPH_ABI_VERSION;
    d.sampleRate = rate;
    d.maxBlockFrames = kBlock;
    d.inputChannels = d.outputChannels = ch;
    d.stages = st;
    d.stageCount = n;
    return d;
}

static n60_status tryBuild(double rate, uint32_t ch, const n60_stage_desc *st, uint32_t n, n60_graph **g) {
    const n60_graph_desc d = descOf(rate, ch, st, n);
    *g = nullptr;
    return n60_graph_build(&d, g);
}

static n60_graph *build(double rate, uint32_t ch, const n60_stage_desc *st, uint32_t n) {
    n60_graph *g = nullptr;
    const n60_status s = tryBuild(rate, ch, st, n, &g);
    CHECK(s == N60_STATUS_OK, "build status %d at %.0f", int(s), rate);
    return g;
}

// Renders `frames` frames in blocks of kBlock; input lane c is the constant dc[c] (programme), or zeros.
static Lanes render(n60_graph *g, uint32_t ch, uint32_t frames, const float *dc = nullptr, bool countAllocs = false) {
    Lanes out(ch, std::vector<float>(frames));
    std::vector<float> in(size_t(kBlock) * ch), ob(size_t(kBlock) * ch);
    for (uint32_t c = 0; c < ch; ++c)
        for (uint32_t i = 0; i < kBlock; ++i) in[size_t(c) * kBlock + i] = dc ? dc[c] : 0.0f;
    for (uint32_t pos = 0; pos < frames; pos += kBlock) {
        const uint32_t n = std::min(kBlock, frames - pos);
        const float *ip[64];
        float *op[64];
        for (uint32_t c = 0; c < ch; ++c) {
            ip[c] = &in[size_t(c) * kBlock];
            op[c] = &ob[size_t(c) * kBlock];
        }
        if (countAllocs) armedAlloc = true;
        n60_graph_process(g, ip, op, n);
        armedAlloc = false;
        for (uint32_t c = 0; c < ch; ++c) std::memcpy(&out[c][pos], op[c], n * sizeof(float));
    }
    return out;
}

// Renders an arbitrary input.
static Lanes renderIn(n60_graph *g, const Lanes &x) {
    const uint32_t ch = uint32_t(x.size()), frames = uint32_t(x[0].size());
    Lanes out(ch, std::vector<float>(frames));
    std::vector<float> ib(size_t(kBlock) * ch), ob(size_t(kBlock) * ch);
    for (uint32_t pos = 0; pos < frames; pos += kBlock) {
        const uint32_t n = std::min(kBlock, frames - pos);
        const float *ip[64];
        float *op[64];
        for (uint32_t c = 0; c < ch; ++c) {
            std::memcpy(&ib[size_t(c) * kBlock], &x[c][pos], n * sizeof(float));
            ip[c] = &ib[size_t(c) * kBlock];
            op[c] = &ob[size_t(c) * kBlock];
        }
        n60_graph_process(g, ip, op, n);
        for (uint32_t c = 0; c < ch; ++c) std::memcpy(&out[c][pos], op[c], n * sizeof(float));
    }
    return out;
}

static n60_status post(n60_graph *g, uint32_t stage, uint32_t idx, float v) {
    const n60_param_record r = {stage, idx, v, 0};
    return n60_graph_post_params(g, &r, 1);
}

static uint32_t latencyOf(double rate, uint32_t tau) {
    uint32_t D;
    double lr;
    n60_mimo_low_rate(rate, &D, &lr);
    return 10 * D + tau;
}

// The sweep exactly as the feed plays it: ESS 20 Hz to 18 kHz over one second, level -20 dBFS RMS (peak +3 dB).
struct Sweep {
    std::vector<float> ref;
    uint32_t len = 0;
    float gain = 0.0f;
    explicit Sweep(double rate) {
        n60_measure_ess_params e{};
        e.sample_rate = rate; e.start_hz = 20; e.end_hz = 18000; e.duration_seconds = 1.0; e.level_dbfs = 0;
        e.fade_seconds = 0.05; e.synchronised = 1;
        n60_measure_ess_info info{};
        CHECK(n60_measure_ess_describe(&e, &info) == N60_MEASURE_OK, "describe");
        ref.resize(info.frame_count);
        n60_measure_ess_generate(&e, ref.data(), ref.size(), &info);
        len = uint32_t(info.frame_count);
        gain = float(std::pow(10.0, -20.0 / 20.0) * std::sqrt(2.0));
    }
    float at(uint32_t i) const { return std::clamp(ref[i] * gain, -1.0f, 1.0f); }
};

// Feed parameters: the 13-value sweep block, then one group word per mask lane.
static std::vector<float> feedParams(double rate, const std::vector<float> &groups, float solo = 0, float cue = 0, float active = 1) {
    std::vector<float> p = {5, -20, -6, 1000, 20, 18000, float(uint32_t(rate)), 1, 1, active, 30, solo, cue};
    p.insert(p.end(), groups.begin(), groups.end());
    return p;
}

// A MIMO (unrouted) parameter block: S sources, T taps, no treatment unless taps are given.
static std::vector<float> mimoParams(double rate, uint32_t S, uint32_t T, uint32_t tau, float arm, const std::vector<float> &taps = {}) {
    uint32_t D;
    double lr;
    n60_mimo_low_rate(rate, &D, &lr);
    std::vector<float> p(8 + S + size_t(S) * S * T, 0.0f);
    p[0] = float(D); p[1] = float(T); p[2] = float(S); p[3] = float(tau); p[4] = arm;
    for (uint32_t s = 0; s < S; ++s) p[8 + s] = 20.0f;
    if (!taps.empty()) std::memcpy(&p[8 + S], taps.data(), taps.size() * sizeof(float));
    return p;
}

static std::vector<float> routedParams(double rate, uint32_t S, uint32_t T, uint32_t tau, const std::vector<std::vector<int>> &inj,
                                        const std::vector<uint32_t> &in) {
    std::vector<float> p = mimoParams(rate, S, T, tau, 0.0f);
    for (uint32_t s = 0; s < S; ++s) {
        p.push_back(float(in[s]));
        for (uint32_t k = 0; k < 4; ++k) p.push_back(k < inj[s].size() ? float(inj[s][k]) : -1.0f);
    }
    return p;
}

static uint64_t maskOf(uint32_t first, uint32_t count) {
    uint64_t m = 0;
    for (uint32_t i = 0; i < count; ++i) m |= uint64_t(1) << (first + i);
    return m;
}

// ---- refusals ------------------------------------------------------------------------------------------------------

static void testRefusals() {
    const double rate = 48000;
    const std::vector<float> mp = mimoParams(rate, 2, 1, 0, 0.0f);
    std::vector<float> fp = feedParams(rate, {1, 2});
    n60_graph *g = nullptr;
    // The baseline builds, and the feed is accepted only directly before the MIMO stage.
    {
        n60_stage_desc st[2] = {stg(N60_STAGE_PROBE_FEED, 1, fp.data(), uint32_t(fp.size()), 0x3), stg(N60_STAGE_MIMO, 2, mp.data(), uint32_t(mp.size()), 0x3)};
        CHECK(tryBuild(rate, 2, st, 2, &g) == N60_STATUS_OK, "baseline feed + MIMO");
        n60_graph_retire(g);
        n60_stage_desc alone[1] = {stg(N60_STAGE_PROBE_FEED, 1, fp.data(), uint32_t(fp.size()), 0x3)};
        CHECK(tryBuild(rate, 2, alone, 1, &g) == N60_STATUS_BAD_ARGUMENT, "feed with no stage after it");
        n60_stage_desc after[2] = {stg(N60_STAGE_MIMO, 2, mp.data(), uint32_t(mp.size()), 0x3), stg(N60_STAGE_PROBE_FEED, 1, fp.data(), uint32_t(fp.size()), 0x3)};
        CHECK(tryBuild(rate, 2, after, 2, &g) == N60_STATUS_BAD_ARGUMENT, "feed after the MIMO stage");
        const float gainP[1] = {0.0f};
        n60_stage_desc other[2] = {stg(N60_STAGE_PROBE_FEED, 1, fp.data(), uint32_t(fp.size()), 0x3), stg(N60_STAGE_GAIN, 2, gainP, 1, 0)};
        other[1].laneA = N60_LANE_ALL;
        CHECK(tryBuild(rate, 2, other, 2, &g) == N60_STATUS_BAD_ARGUMENT, "feed before a stage that is not MIMO");
        n60_stage_desc mask[2] = {stg(N60_STAGE_PROBE_FEED, 1, fp.data(), uint32_t(fp.size()), 0x3), stg(N60_STAGE_MIMO, 2, mp.data(), uint32_t(mp.size()), 0x5)};
        CHECK(tryBuild(rate, 3, mask, 2, &g) == N60_STATUS_BAD_ARGUMENT, "feed mask differs from the MIMO mask");
        n60_stage_desc two[3] = {stg(N60_STAGE_PROBE_FEED, 1, fp.data(), uint32_t(fp.size()), 0x3), stg(N60_STAGE_PROBE_FEED, 3, fp.data(), uint32_t(fp.size()), 0x3),
                                 stg(N60_STAGE_MIMO, 2, mp.data(), uint32_t(mp.size()), 0x3)};
        CHECK(tryBuild(rate, 2, two, 3, &g) == N60_STATUS_BAD_ARGUMENT, "second feed in one graph");
    }
    struct Case { const char *name; std::vector<float> p; };
    std::vector<Case> cases;
    { auto p = fp; p[0] = 1; cases.push_back({"non-sweep type", p}); }
    { auto p = fp; p[8] = 0; cases.push_back({"mute others 0", p}); }
    { auto p = fp; p.pop_back(); cases.push_back({"too few group words", p}); }
    { auto p = fp; p.push_back(0); cases.push_back({"too many group words", p}); }
    { auto p = fp; p.resize(13); cases.push_back({"13 values only", p}); }
    { auto p = fp; p[13] = 9; cases.push_back({"group above 8", p}); }
    { auto p = fp; p[13] = 1; p[14] = 3; cases.push_back({"group with a hole", p}); }
    { auto p = fp; p[13] = 0; p[14] = 0; cases.push_back({"no group in use", p}); }
    { auto p = fp; p[13] = 2; p[14] = 1; cases.push_back({"unrouted groups not in lane order", p}); }
    { auto p = fp; p[13] = 1; p[14] = 1; cases.push_back({"unrouted G != S", p}); }
    { auto p = fp; p[14] = 1.5f; cases.push_back({"non-integer group", p}); }
    { auto p = fp; p[SOLO] = 3; cases.push_back({"solo above G", p}); }
    { auto p = fp; p[CUE] = -1; cases.push_back({"negative cue", p}); }
    for (const Case &c : cases) {
        n60_stage_desc st[2] = {stg(N60_STAGE_PROBE_FEED, 1, c.p.data(), uint32_t(c.p.size()), 0x3), stg(N60_STAGE_MIMO, 2, mp.data(), uint32_t(mp.size()), 0x3)};
        CHECK(tryBuild(rate, 2, st, 2, &g) == N60_STATUS_BAD_ARGUMENT, "refusal: %s", c.name);
    }
    // Routed: the groups must be exactly the injection lanes of each source.
    const std::vector<float> rp = routedParams(rate, 2, 1, 0, {{0}, {2, 3}}, {0, 2});
    const std::vector<float> good = feedParams(rate, {1, 0, 2, 2, 0, 0});
    {
        n60_stage_desc st[2] = {stg(N60_STAGE_PROBE_FEED, 1, good.data(), uint32_t(good.size()), maskOf(2, 6)),
                                stg(N60_STAGE_MIMO_ROUTED, 2, rp.data(), uint32_t(rp.size()), maskOf(2, 6))};
        CHECK(tryBuild(rate, 8, st, 2, &g) == N60_STATUS_OK, "routed baseline");
        n60_graph_retire(g);
    }
    const std::vector<std::vector<float>> badGroups = {{1, 1, 2, 2, 0, 0}, {1, 0, 2, 0, 0, 0}, {2, 0, 1, 1, 0, 0}, {1, 0, 2, 2, 2, 0}, {1, 2, 2, 2, 0, 0}};
    for (size_t k = 0; k < badGroups.size(); ++k) {
        const std::vector<float> bp = feedParams(rate, badGroups[k]);
        n60_stage_desc st[2] = {stg(N60_STAGE_PROBE_FEED, 1, bp.data(), uint32_t(bp.size()), maskOf(2, 6)),
                                stg(N60_STAGE_MIMO_ROUTED, 2, rp.data(), uint32_t(rp.size()), maskOf(2, 6))};
        CHECK(tryBuild(rate, 8, st, 2, &g) == N60_STATUS_BAD_ARGUMENT, "routed groups differ from the injection lanes (case %zu)", k);
    }
    // Live words: solo above G, cue out of range, a group word is topology.
    {
        n60_stage_desc st[2] = {stg(N60_STAGE_PROBE_FEED, 1, fp.data(), uint32_t(fp.size()), 0x3), stg(N60_STAGE_MIMO, 2, mp.data(), uint32_t(mp.size()), 0x3)};
        g = build(rate, 2, st, 2);
        CHECK(post(g, 1, SOLO, 3.0f) == N60_STATUS_BAD_ARGUMENT, "post: solo above G");
        CHECK(post(g, 1, SOLO, 2.0f) == N60_STATUS_OK, "post: solo = G");
        CHECK(post(g, 1, CUE, 16777218.0f) == N60_STATUS_BAD_ARGUMENT, "post: cue above range");
        CHECK(post(g, 1, 13, 0.0f) == N60_STATUS_UNSUPPORTED, "post: group word is topology");
        CHECK(post(g, 1, 9, 0.0f) == N60_STATUS_OK && post(g, 1, 1, -30.0f) == N60_STATUS_OK, "post: active and level are live");
        n60_graph_retire(g);
    }
}

// ---- inactive feed is invisible ------------------------------------------------------------------------------------

static void testInactiveIsBitIdentical(double rate) {
    const uint32_t S = 3, T = 4, tau = 50;
    const std::vector<float> mp = mimoParams(rate, S, T, tau, 0.0f);
    const std::vector<float> fp = feedParams(rate, {1, 2, 3}, 0, 0, 0);
    n60_stage_desc plain[1] = {stg(N60_STAGE_MIMO, 2, mp.data(), uint32_t(mp.size()), 0x7)};
    n60_stage_desc withFeed[2] = {stg(N60_STAGE_PROBE_FEED, 1, fp.data(), uint32_t(fp.size()), 0x7), stg(N60_STAGE_MIMO, 2, mp.data(), uint32_t(mp.size()), 0x7)};
    n60_graph *a = build(rate, 4, plain, 1);
    n60_graph *b = build(rate, 4, withFeed, 2);
    CHECK(n60_graph_latency_frames(a) == n60_graph_latency_frames(b), "the feed adds latency");
    Lanes x(4, std::vector<float>(8 * kBlock));
    uint32_t seed = 7;
    for (auto &ch : x)
        for (auto &v : ch) { seed = seed * 1664525u + 1013904223u; v = 0.3f * (float(seed >> 8) / 8388608.0f - 1.0f); }
    const Lanes oa = renderIn(a, x), ob = renderIn(b, x);
    CHECK(oa == ob, "inactive feed changed the output at %.0f", rate);
    n60_graph_retire(a);
    n60_graph_retire(b);
}

// ---- active with no cue is exact silence ---------------------------------------------------------------------------

static void testActiveSilent(double rate) {
    const std::vector<float> mp = mimoParams(rate, 2, 1, 0, 0.0f);
    const std::vector<float> fp = feedParams(rate, {1, 2});
    n60_stage_desc st[2] = {stg(N60_STAGE_PROBE_FEED, 1, fp.data(), uint32_t(fp.size()), 0x3), stg(N60_STAGE_MIMO, 2, mp.data(), uint32_t(mp.size()), 0x3)};
    n60_graph *g = build(rate, 4, st, 2);
    const float prog[4] = {0.3f, 0.3f, 0.3f, 0.3f};
    const uint32_t ramp = uint32_t(std::lround(0.1 * rate));
    const uint32_t warm = ((ramp + latencyOf(rate, 0)) / kBlock + 3) * kBlock;
    const Lanes o = render(g, 4, warm, prog);
    uint32_t bad = 0;
    for (uint32_t c = 0; c < 4; ++c)
        for (uint32_t i = warm - kBlock; i < warm; ++i) bad += o[c][i] != 0.0f;
    CHECK(bad == 0, "%.0f active feed without a cue is not exact silence on every lane (%u)", rate, bad);
    n60_graph_retire(g);
}

// ---- unrouted, bass management on ----------------------------------------------------------------------------------

static void testUnroutedSolo(double rate) {
    // Lanes 0 and 1 are mains, lanes 2 and 3 are subs fed by one bass sum; the MIMO stage sees all four as sources.
    const float bm[14] = {80, 0, 2, -1, 120, 0, 0, 0, 0, 1, 3, 0, 0, 0};
    const uint32_t tau = uint32_t(0.004 * rate);
    const std::vector<float> mp = mimoParams(rate, 4, 1, tau, 0.0f);
    const std::vector<float> fp = feedParams(rate, {1, 2, 3, 4});
    n60_stage_desc st[3] = {stg(N60_STAGE_BASS_MGMT, 5, bm, 14, 0x3), stg(N60_STAGE_PROBE_FEED, 1, fp.data(), uint32_t(fp.size()), 0xF),
                            stg(N60_STAGE_MIMO, 2, mp.data(), uint32_t(mp.size()), 0xF)};
    n60_graph *g = build(rate, 4, st, 3);
    const uint32_t L = latencyOf(rate, tau);
    CHECK(n60_graph_latency_frames(g) == L, "feed or BM changed the latency: %u vs %u", n60_graph_latency_frames(g), L);
    const Sweep sw(rate);
    const float prog[4] = {0.3f, 0.2f, 0.1f, 0.05f};
    const uint32_t warm = ((uint32_t(std::lround(0.1 * rate)) + L) / kBlock + 3) * kBlock;
    render(g, 4, warm, prog);
    const uint32_t soloOf[3] = {3, 1, 4};  // a sub, a main, the other sub
    uint32_t pos = 0;
    for (uint32_t k = 0; k < 3; ++k) {
        const uint32_t solo = soloOf[k];
        post(g, 1, SOLO, float(solo));
        post(g, 1, CUE, float(k + 1));
        const uint32_t total = ((sw.len + L) / kBlock + 3) * kBlock;
        const Lanes o = render(g, 4, total, prog);
        pos += total;
        uint32_t diff = 0, leak = 0;
        for (uint32_t c = 0; c < 4; ++c) {
            for (uint32_t i = 0; i < total; ++i) {
                const float want = (c == solo - 1 && i >= L && i - L < sw.len) ? sw.at(i - L) : 0.0f;
                (c == solo - 1 ? diff : leak) += o[c][i] != want;
            }
        }
        CHECK(diff == 0, "%.0f solo %u sweep is not the ESS delayed by L (%u samples differ)", rate, solo, diff);
        CHECK(leak == 0, "%.0f solo %u leaked onto another lane or BM redirected (%u)", rate, solo, leak);
    }
    (void)pos;
    n60_graph_retire(g);
}

// ---- routed ---------------------------------------------------------------------------------------------------------

static void testRoutedSolo(double rate) {
    // Mask lanes 2..7 (W = 6). Speaker A: woofer (position 0) and tweeter (1). Speaker B: woofers 2 and 3, tweeter 4.
    // Position 5 is a matrix-only output. Groups: A = 1 (position 0), B = 2 (positions 2, 3), everything else 0.
    const uint32_t tau = uint32_t(0.004 * rate);
    const std::vector<float> rp = routedParams(rate, 2, 1, tau, {{0}, {2, 3}}, {0, 2});
    const std::vector<float> fp = feedParams(rate, {1, 0, 2, 2, 0, 0});
    n60_stage_desc st[2] = {stg(N60_STAGE_PROBE_FEED, 1, fp.data(), uint32_t(fp.size()), maskOf(2, 6)),
                            stg(N60_STAGE_MIMO_ROUTED, 2, rp.data(), uint32_t(rp.size()), maskOf(2, 6))};
    n60_graph *g = build(rate, 8, st, 2);
    const uint32_t L = latencyOf(rate, tau);
    const Sweep sw(rate);
    const float prog[8] = {0.2f, 0.2f, 0.3f, 0.3f, 0.3f, 0.3f, 0.3f, 0.3f};
    const uint32_t warm = ((uint32_t(std::lround(0.1 * rate)) + L) / kBlock + 3) * kBlock;
    render(g, 8, warm, prog);
    for (uint32_t solo = 1; solo <= 2; ++solo) {
        post(g, 1, SOLO, float(solo));
        post(g, 1, CUE, float(solo));
        const uint32_t total = ((sw.len + L) / kBlock + 3) * kBlock;
        const Lanes o = render(g, 8, total, prog);
        uint32_t diff = 0, leak = 0;
        for (uint32_t c = 0; c < 8; ++c) {
            const uint32_t pos = c >= 2 ? c - 2 : 99;
            const bool plays = (solo == 1 && pos == 0) || (solo == 2 && (pos == 2 || pos == 3));
            for (uint32_t i = 0; i < total; ++i) {
                const float want = (plays && i >= L && i - L < sw.len) ? sw.at(i - L) : 0.0f;
                (plays ? diff : leak) += o[c][i] != want;
            }
        }
        CHECK(diff == 0, "%.0f routed solo %u: injection lanes differ from the ESS delayed by L (%u)", rate, solo, diff);
        CHECK(leak == 0, "%.0f routed solo %u: tweeter, other speaker or outside lanes not exact 0 (%u)", rate, solo, leak);
    }
    n60_graph_retire(g);
}

// ---- armed stage against the offline reference ----------------------------------------------------------------------

static void testArmedReference(double rate) {
    const uint32_t S = 3, T = 150, tau = uint32_t(0.015 * rate);
    std::vector<float> taps(size_t(S) * S * T);
    uint32_t seed = 5;
    for (size_t i = 0; i < taps.size(); ++i) {
        seed = seed * 1664525u + 1013904223u;
        taps[i] = 0.03f * (float(seed >> 8) / 8388608.0f - 1.0f) * float(std::exp(-double(i % T) / 40.0));
    }
    const std::vector<float> mp = mimoParams(rate, S, T, tau, 1.0f, taps);
    const std::vector<float> fp = feedParams(rate, {1, 2, 3});
    n60_stage_desc st[2] = {stg(N60_STAGE_PROBE_FEED, 1, fp.data(), uint32_t(fp.size()), 0x7), stg(N60_STAGE_MIMO, 2, mp.data(), uint32_t(mp.size()), 0x7)};
    n60_graph *g = build(rate, 3, st, 2);
    const uint32_t L = latencyOf(rate, tau);
    uint32_t D;
    double lr;
    n60_mimo_low_rate(rate, &D, &lr);
    const Sweep sw(rate);
    const uint32_t warm = (uint32_t(3.4 * rate) / kBlock + 1) * kBlock;  // the arm gain ramps over 3 s
    render(g, 3, warm);
    post(g, 1, SOLO, 2.0f);
    post(g, 1, CUE, 1.0f);
    const uint32_t N = ((sw.len + L + D * 40) / kBlock + 2) * kBlock;
    const Lanes o = render(g, 3, N);
    // Reference: the stage input is the sweep on source 1 (second lane) only; decimate, convolve, interpolate.
    std::vector<float> x(N, 0.0f);
    for (uint32_t i = 0; i < sw.len; ++i) x[i] = sw.at(i);
    const uint32_t M = (N + D - 1) / D;
    std::vector<float> low(M, 0.0f), zero(M, 0.0f);
    uint64_t cnt = 0;
    n60_mimo_decimate(rate, x.data(), N, low.data(), M, &cnt);
    for (uint32_t s = 0; s < S; ++s) {
        std::vector<float> y(M, 0.0f), up(size_t(M) * D);
        for (uint32_t m = 0; m < M; ++m) {
            double a = 0;
            for (uint32_t j = 0; j < T && j <= m; ++j) a += double(taps[(size_t(s) * S + 1) * T + j]) * low[m - j];
            y[m] = float(a);
        }
        n60_mimo_interpolate(rate, y.data(), M, up.data(), up.size(), &cnt);
        double e = 0, r = 0;
        for (uint32_t i = L; i < N; ++i) {
            const double direct = (s == 1 && i - L < sw.len) ? double(sw.at(i - L)) : 0.0;
            const double got = double(o[s][i]) - direct;
            const double want = double(up[i - 10 * D]);
            e += (got - want) * (got - want);
            r += want * want;
        }
        const double db = 10.0 * std::log10((e + 1e-30) / (r + 1e-30));
        CHECK(db < -80.0, "%.0f armed solo sweep source %u vs reference %.1f dB", rate, s, db);
    }
    n60_graph_retire(g);
}

// ---- cue rules through the feed ------------------------------------------------------------------------------------

static void testCueRules(double rate) {
    const uint32_t tau = 0;
    const std::vector<float> mp = mimoParams(rate, 2, 1, tau, 0.0f);
    const std::vector<float> fp = feedParams(rate, {1, 2});
    n60_stage_desc st[2] = {stg(N60_STAGE_PROBE_FEED, 1, fp.data(), uint32_t(fp.size()), 0x3), stg(N60_STAGE_MIMO, 2, mp.data(), uint32_t(mp.size()), 0x3)};
    n60_graph *g = build(rate, 2, st, 2);
    const uint32_t L = latencyOf(rate, tau);
    const Sweep sw(rate);
    const uint32_t warm = ((uint32_t(std::lround(0.1 * rate)) + L) / kBlock + 3) * kBlock;
    render(g, 2, warm);
    // A cue during a sweep is held to its end: the first sweep is whole, the second starts on a block boundary.
    post(g, 1, SOLO, 1.0f);
    post(g, 1, CUE, 1.0f);
    Lanes a = render(g, 2, kBlock);
    post(g, 1, CUE, 2.0f);
    const Lanes b = render(g, 2, sw.len + 6 * kBlock);
    std::vector<float> c0 = a[0];
    c0.insert(c0.end(), b[0].begin(), b[0].end());
    const uint32_t boundary = ((sw.len + kBlock - 1) / kBlock) * kBlock;
    uint32_t cut = 0, gap = 0, second = 0;
    for (uint32_t i = 0; i < sw.len; ++i) cut += c0[i + L] != sw.at(i);
    for (uint32_t i = sw.len + L; i < boundary + L; ++i) gap += c0[i] != 0.0f;
    for (uint32_t i = 0; i < 2 * kBlock; ++i) second += c0[boundary + L + i] != sw.at(i);
    CHECK(cut == 0, "%.0f first sweep cut by the held cue (%u)", rate, cut);
    CHECK(gap == 0, "%.0f gap before the held cue not silent (%u)", rate, gap);
    CHECK(second == 0, "%.0f held cue did not start at the block boundary (%u)", rate, second);
    render(g, 2, sw.len + 4 * kBlock);

    // A rebuild with the same cue word never replays it.
    const std::vector<float> same = feedParams(rate, {1, 2}, 1.0f, 2.0f);
    n60_stage_desc st2[2] = {stg(N60_STAGE_PROBE_FEED, 1, same.data(), uint32_t(same.size()), 0x3), stg(N60_STAGE_MIMO, 2, mp.data(), uint32_t(mp.size()), 0x3)};
    const n60_graph_desc d2 = descOf(rate, 2, st2, 2);
    CHECK(n60_graph_publish(g, &d2) == N60_STATUS_OK, "publish with the old cue");
    const Lanes after = render(g, 2, 8 * kBlock + uint32_t(rate));
    float peak = 0;
    for (const auto &ch : after) for (float v : ch) peak = std::max(peak, std::fabs(v));
    CHECK(peak == 0.0f, "%.0f a rebuild replayed its cue (peak %g)", rate, peak);
    n60_graph_collect(g);
    n60_graph_retire(g);
}

static void testNoAllocation(double rate) {
    const std::vector<float> mp = mimoParams(rate, 2, 1, 0, 0.0f);
    const std::vector<float> fp = feedParams(rate, {1, 2});
    n60_stage_desc st[2] = {stg(N60_STAGE_PROBE_FEED, 1, fp.data(), uint32_t(fp.size()), 0x3), stg(N60_STAGE_MIMO, 2, mp.data(), uint32_t(mp.size()), 0x3)};
    n60_graph *g = build(rate, 2, st, 2);
    post(g, 1, SOLO, 2.0f);
    post(g, 1, CUE, 1.0f);
    allocs = 0;
    render(g, 2, 16 * kBlock, nullptr, true);
    CHECK(allocs.load() == 0, "%.0f feed process allocated %ld", rate, allocs.load());
    n60_graph_retire(g);
}

int main() {
    CHECK(n60_graph_abi_version() == N60_GRAPH_ABI_VERSION, "graph ABI");
    testRefusals();
    for (double rate : kRates) {
        testInactiveIsBitIdentical(rate);
        testActiveSilent(rate);
        testUnroutedSolo(rate);
        testRoutedSolo(rate);
        testCueRules(rate);
        testNoAllocation(rate);
    }
    for (double rate : {44100.0, 48000.0, 96000.0, 192000.0, 384000.0}) testArmedReference(rate);
    if (failures == 0) std::printf("probe feed harness: all checks passed\n");
    return failures == 0 ? 0 : 1;
}
