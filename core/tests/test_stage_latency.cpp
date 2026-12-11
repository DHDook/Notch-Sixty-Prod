// E31 S1: n60_graph_describe_latency (graph ABI v57), the one per-stage latency rule, at the eight standard rates.
// For every latency-bearing kind the frames the query reports for the stage equal the delay an impulse takes through a
// built graph (the peak for linear-phase and delta responses, the onset for the multiband's minimum-phase crossover), and
// the lane maximum equals n60_graph_latency_frames. A chain checks the per-lane path after each stage, the matrix
// collapse of a binaural stage and the argument contract.
#include <cmath>
#include <cstdio>
#include <cstring>
#include <vector>

#include "n60/graph.h"

namespace {
int failures = 0;
void check(bool ok, const char *what, double rate) {
    if (!ok) { std::fprintf(stderr, "FAIL %s at %.0f\n", what, rate); ++failures; }
}

constexpr uint32_t kBlock = 512;
constexpr uint32_t kChannels = 2;
constexpr float kAmp = 0.01f;  // -40 dBFS: below every threshold the cases use
const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};

struct Stage {
    uint32_t kind = 0;
    uint32_t id = 0;
    uint32_t laneA = 0;
    uint32_t laneB = 0;
    uint64_t mask = 0;
    uint32_t capacity = 0;
    std::vector<float> params;
};

struct Chain {
    std::vector<Stage> stages;
    std::vector<n60_stage_desc> descs;
    n60_graph_desc desc{};

    Stage &add(uint32_t kind, uint32_t id, std::vector<float> p, uint64_t mask, uint32_t capacity = 0, uint32_t laneA = 0,
               uint32_t laneB = 0) {
        Stage s;
        s.kind = kind;
        s.id = id;
        s.mask = mask;
        s.capacity = capacity;
        s.laneA = laneA;
        s.laneB = laneB;
        s.params = std::move(p);
        stages.push_back(std::move(s));
        return stages.back();
    }
    const n60_graph_desc &make(double rate) {
        descs.assign(stages.size(), n60_stage_desc{});
        for (size_t i = 0; i < stages.size(); ++i) {
            n60_stage_desc &d = descs[i];
            std::memset(&d, 0, sizeof d);
            d.structSize = sizeof d;
            d.kind = stages[i].kind;
            d.stageId = stages[i].id;
            d.laneA = stages[i].laneA;
            d.laneB = stages[i].laneB;
            d.laneMask = stages[i].mask;
            d.params = stages[i].params.data();
            d.paramCount = static_cast<uint32_t>(stages[i].params.size());
            d.capacityFrames = stages[i].capacity;
        }
        std::memset(&desc, 0, sizeof desc);
        desc.structSize = sizeof desc;
        desc.abiVersion = N60_GRAPH_ABI_VERSION;
        desc.sampleRate = rate;
        desc.maxBlockFrames = kBlock;
        desc.inputChannels = desc.outputChannels = kChannels;
        desc.stages = descs.data();
        desc.stageCount = static_cast<uint32_t>(descs.size());
        return desc;
    }
};

// The host processor for the EXTERNAL case: a pure delay of `frames` on each lane, in place, from a preallocated ring.
struct ExternalDelay {
    uint32_t frames = 0;
    std::vector<float> ring[kChannels];
    uint32_t pos = 0;
};
int externalDelay(void *ctx, const float *const *in, float *const *out, uint32_t channels, uint32_t n) {
    auto &e = *static_cast<ExternalDelay *>(ctx);
    if (e.frames == 0) return 1;
    uint32_t pos = e.pos;
    for (uint32_t i = 0; i < n; ++i) {
        for (uint32_t c = 0; c < channels && c < kChannels; ++c) {
            const float x = in[c][i];
            out[c][i] = e.ring[c][pos];
            e.ring[c][pos] = x;
        }
        pos = (pos + 1) % e.frames;
    }
    e.pos = pos;
    return 1;
}

using Lanes = std::vector<std::vector<float>>;

// The impulse enters this many frames in, past every stage's start-up (the denoiser's first window fades in).
constexpr uint32_t kPre = 8192;

// Runs a unit impulse (scaled to kAmp) at frame kPre on every input lane through the graph and returns the output lanes
// from frame kPre on, so index i is a delay of i frames.
Lanes impulseThrough(n60_graph *g, size_t total) {
    total += kPre;
    Lanes in(kChannels, std::vector<float>(total, 0.0f));
    Lanes out(kChannels, std::vector<float>(total, 0.0f));
    for (uint32_t c = 0; c < kChannels; ++c) in[c][kPre] = kAmp;
    for (size_t off = 0; off < total; off += kBlock) {
        const uint32_t n = static_cast<uint32_t>(std::min<size_t>(kBlock, total - off));
        const float *ip[kChannels];
        float *op[kChannels];
        for (uint32_t c = 0; c < kChannels; ++c) { ip[c] = in[c].data() + off; op[c] = out[c].data() + off; }
        n60_graph_process(g, ip, op, n);
    }
    for (auto &lane : out) lane.erase(lane.begin(), lane.begin() + kPre);
    return out;
}

enum class Measure { Peak, Onset };

uint32_t measuredDelay(const std::vector<float> &y, Measure m) {
    if (m == Measure::Onset) {
        for (size_t i = 0; i < y.size(); ++i) {
            if (std::fabs(y[i]) > 1e-6f) return static_cast<uint32_t>(i);
        }
        return UINT32_MAX;
    }
    size_t best = 0;
    for (size_t i = 1; i < y.size(); ++i) {
        if (std::fabs(y[i]) > std::fabs(y[best])) best = i;
    }
    return std::fabs(y[best]) > 0.0f ? static_cast<uint32_t>(best) : UINT32_MAX;
}

n60_latency_report emptyReport() {
    n60_latency_report r;
    std::memset(&r, 0, sizeof r);
    r.structSize = sizeof r;
    return r;
}

// One stage case: the query's frames for stage `which` equal the measured impulse delay on `lane`, and the report's
// maximum equals n60_graph_latency_frames of the built graph.
void oneCase(const char *name, double rate, Chain &chain, uint32_t lane, Measure m, ExternalDelay *ext = nullptr) {
    const n60_graph_desc &d = chain.make(rate);
    std::vector<n60_stage_latency> st(d.stageCount);
    n60_latency_report rep = emptyReport();
    const n60_status qs = n60_graph_describe_latency(&d, st.data(), d.stageCount, nullptr, &rep);
    char what[192];
    std::snprintf(what, sizeof what, "%s: describe ok (status %d)", name, static_cast<int>(qs));
    check(qs == N60_STATUS_OK, what, rate);
    if (qs != N60_STATUS_OK) return;
    n60_graph *g = nullptr;
    const n60_status bs = n60_graph_build(&d, &g);
    std::snprintf(what, sizeof what, "%s: build ok (status %d)", name, static_cast<int>(bs));
    check(bs == N60_STATUS_OK, what, rate);
    if (bs != N60_STATUS_OK) return;
    if (ext != nullptr) {
        for (auto &r : ext->ring) r.assign(ext->frames == 0 ? 1 : ext->frames, 0.0f);
        ext->pos = 0;
        check(n60_graph_set_external_processor(g, externalDelay, ext, kChannels) == N60_STATUS_OK, "external register", rate);
    }
    uint32_t expected = 0;
    for (uint32_t i = 0; i < d.stageCount; ++i) {
        if (st[i].laneMask & (uint64_t{1} << lane)) expected += st[i].frames;
    }
    const Lanes out = impulseThrough(g, expected + 8192u);
    const uint32_t got = measuredDelay(out[lane], m);
    std::snprintf(what, sizeof what, "%s: reported %u frames, impulse at %u", name, expected, got);
    check(got == expected, what, rate);
    std::snprintf(what, sizeof what, "%s: report max %u equals n60_graph_latency_frames %u", name, rep.maxFrames,
                  n60_graph_latency_frames(g));
    check(rep.maxFrames == n60_graph_latency_frames(g), what, rate);
    check(rep.stageCount == d.stageCount && rep.outputChannels == kChannels, "report counts", rate);
    for (uint32_t i = 0; i < d.stageCount; ++i) {
        check(st[i].stageId == d.stages[i].stageId && st[i].kind == d.stages[i].kind, "entry carries id and described kind", rate);
    }
    if (ext != nullptr) n60_graph_set_external_processor(g, nullptr, nullptr, 0);
    n60_graph_retire(g);
}

constexpr uint64_t kBoth = 0x3u;

std::vector<float> deltaTaps(uint32_t count, uint32_t at) {
    std::vector<float> t(count, 0.0f);
    t[at] = 1.0f;
    return t;
}

// Two-band FIR: D, N, M, the N full-rate taps (a delta at `at`), M zero low-band taps.
std::vector<float> twoBand(uint32_t D, uint32_t at) {
    const uint32_t N = at + 1, M = 8;
    std::vector<float> p = {static_cast<float>(D), static_cast<float>(N), static_cast<float>(M)};
    const std::vector<float> full = deltaTaps(N, at);
    p.insert(p.end(), full.begin(), full.end());
    p.insert(p.end(), M, 0.0f);
    return p;
}

std::vector<float> compressor(uint32_t lookahead) {
    // threshold -20, ratio 1 (unity), knee 0, attack 10, release 100, makeup 0, feed-forward, no PDR, no sidechain HPF,
    // unlinked, mix 100, link 0, peak, RMS 10 ms, lookahead.
    return {-20, 1, 0, 10, 100, 0, 0, 0, 0, 0, 100, 0, 0, 10, static_cast<float>(lookahead)};
}

std::vector<float> expander(uint32_t lookahead) {
    // threshold -120, ratio 1 (unity), range -96, attack 1, release 100, unlinked, hold 0, knee 0, peak, RMS 10, no HPF,
    // link 0, listen off, lookahead.
    return {-120, 1, -96, 1, 100, 0, 0, 0, 0, 10, 0, 0, 0, static_cast<float>(lookahead)};
}

std::vector<float> multiband(uint32_t lookahead) {
    std::vector<float> p = {1, 120, 3000, 0, 0, -40, -40, -40, 4, 4, 4, 5, 5, 5, 300, 300, 300, 6, 6, 6, 80, 0, 0, 1.5f, 0, -1.5f, 0, 0, 0};
    const float tail[] = {0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 100, static_cast<float>(lookahead), 1};
    p.insert(p.end(), tail, tail + 15);
    return p;
}

std::vector<float> protection(float lookaheadMs, bool guard, uint32_t factor) {
    // limiter on, ceiling 0 dB, attack 5 ms, release 50 ms, look-ahead, true-peak guard, oversampling.
    return {1, 0, 5, 50, lookaheadMs, guard ? 1.0f : 0.0f, static_cast<float>(factor)};
}

// Binaural, one orientation set, two sources on lanes 0 and 1, ears on lanes 0 and 1: source 0 reaches both ears through
// a delta at tap `declared` (the responses' declared latency), so the impulse leaves at 128 + declared.
std::vector<float> binaural(uint32_t taps, uint32_t declared) {
    std::vector<float> p = {0, 0, 0, static_cast<float>(taps), 1, 0, 0, 0, -1, static_cast<float>(declared), 0, 0};
    std::vector<float> resp(2 * 2 * taps, 0.0f);
    resp[(0 * 2 + 0) * taps + declared] = 1.0f;  // source 0, left ear
    resp[(0 * 2 + 1) * taps + declared] = 1.0f;  // source 0, right ear
    p.insert(p.end(), resp.begin(), resp.end());
    return p;
}

void kindsAt(double rate) {
    {
        Chain c;
        c.add(N60_STAGE_FIR, 1, deltaTaps(41, 40), kBoth, 40);
        oneCase("FIR", rate, c, 0, Measure::Peak);
    }
    const uint32_t firFamily[] = {N60_STAGE_ROOM_FIR, N60_STAGE_SPEAKER_IR, N60_STAGE_DRIVER_FIR};
    for (uint32_t k : firFamily) {
        Chain c;
        c.add(k, 1, deltaTaps(301, 300), kBoth, 300);
        oneCase("FIR family", rate, c, 1, Measure::Peak);
    }
    const uint32_t twoBandKinds[] = {N60_STAGE_ROOM_FIR_TWO_BAND, N60_STAGE_DRIVER_FIR_TWO_BAND};
    for (uint32_t k : twoBandKinds) {
        for (uint32_t D : {1u, 4u}) {
            Chain c;
            c.add(k, 1, twoBand(D, 100), kBoth, 100);
            oneCase(D == 1 ? "two-band FIR D=1" : "two-band FIR D=4", rate, c, 0, Measure::Peak);
        }
    }
    {
        // Linear-phase EQ: the core's design (a +3 dB peak at 1 kHz) is a FIR whose group delay is its capacity.
        double co[5];
        check(n60_eq_design_section(0, rate, 1000.0, 3.0, 1.0, co) == 1, "peaking section", rate);
        const float sec[5] = {static_cast<float>(co[0]), static_cast<float>(co[1]), static_cast<float>(co[2]),
                              static_cast<float>(co[3]), static_cast<float>(co[4])};
        const uint32_t L = 1024;
        std::vector<float> taps(2 * L + 1);
        check(n60_eq_linear_phase_design(rate, L, sec, 1, taps.data(), taps.size(), nullptr) == 1, "linear-phase design", rate);
        Chain c;
        c.add(N60_STAGE_FIR, 1, taps, kBoth, L);
        oneCase("linear-phase EQ", rate, c, 0, Measure::Peak);
    }
    {
        Chain c;
        c.add(N60_STAGE_DENOISER, 1, {1, 1, 0, -60, 0, 0, 0, 0, 0}, kBoth);
        oneCase("denoiser", rate, c, 0, Measure::Peak);
    }
    {
        Chain c;
        c.add(N60_STAGE_COMPRESSOR, 1, compressor(64), kBoth);
        oneCase("compressor look-ahead", rate, c, 0, Measure::Peak);
    }
    {
        Chain c;
        c.add(N60_STAGE_CORE_DYNAMICS, 1, compressor(32), kBoth);
        oneCase("core dynamics look-ahead", rate, c, 1, Measure::Peak);
    }
    {
        Chain c;
        c.add(N60_STAGE_EXPANDER, 1, expander(48), kBoth);
        oneCase("expander look-ahead", rate, c, 0, Measure::Peak);
    }
    {
        Chain c;
        c.add(N60_STAGE_MULTIBAND, 1, multiband(128), 0, 0, 0, 1);
        oneCase("multiband look-ahead", rate, c, 0, Measure::Onset);
    }
    {
        Chain c;
        c.add(N60_STAGE_DELAY, 1, {77}, 0, 200, N60_LANE_ALL);
        oneCase("DELAY", rate, c, 0, Measure::Peak);
    }
    {
        Chain c;
        c.add(N60_STAGE_LANE_DELAY, 1, {55}, 0, 200, 1);
        oneCase("LANE_DELAY", rate, c, 1, Measure::Peak);
        oneCase("LANE_DELAY other lane", rate, c, 0, Measure::Peak);
    }
    {
        Chain c;
        c.add(N60_STAGE_FRAC_DELAY, 1, {33, 0}, kBoth);
        oneCase("FRAC_DELAY", rate, c, 0, Measure::Peak);
    }
    {
        Chain c;
        c.add(N60_STAGE_BINAURAL, 1, binaural(64, 9), kBoth, 0, 0, 1);
        oneCase("BINAURAL", rate, c, 0, Measure::Peak);
    }
    {
        ExternalDelay ext;
        ext.frames = 37;
        Chain c;
        c.add(N60_STAGE_EXTERNAL, 1, {1}, kBoth, 37);
        oneCase("EXTERNAL declared", rate, c, 0, Measure::Peak, &ext);
    }
    // Protection: look-ahead 10 ms is a whole number of frames at every standard rate; oversampling 1, 2 and 4 (4 is the
    // limiter with the true-peak guard).
    {
        Chain c;
        c.add(N60_STAGE_PROTECTION, 1, protection(10, false, 1), kBoth);
        oneCase("protection 1x look-ahead", rate, c, 0, Measure::Peak);
    }
    {
        Chain c;
        c.add(N60_STAGE_PROTECTION, 1, protection(10, false, 2), kBoth);
        oneCase("protection 2x look-ahead", rate, c, 0, Measure::Peak);
    }
    {
        Chain c;
        c.add(N60_STAGE_PROTECTION, 1, protection(10, true, 4), kBoth);
        oneCase("protection 4x guard look-ahead", rate, c, 1, Measure::Peak);
    }
}

// A chain: FIR on lane 0, compressor look-ahead on both, DELAY on lane 1, protection 2x on both. Every lane's path after
// every stage is the running sum of the stages that cover it; the last row is the report's lane totals; the lanes measure
// as reported.
void chainAt(double rate) {
    Chain c;
    c.add(N60_STAGE_FIR, 1, deltaTaps(11, 10), 0x1u, 10);
    c.add(N60_STAGE_COMPRESSOR, 2, compressor(64), kBoth);
    c.add(N60_STAGE_DELAY, 3, {100}, 0, 200, 1);
    c.add(N60_STAGE_PROTECTION, 4, protection(10, false, 2), kBoth);
    const n60_graph_desc &d = c.make(rate);
    std::vector<n60_stage_latency> st(d.stageCount);
    std::vector<uint32_t> path(static_cast<size_t>(d.stageCount) * kChannels, 0xFFFFFFFFu);
    n60_latency_report rep = emptyReport();
    check(n60_graph_describe_latency(&d, st.data(), d.stageCount, path.data(), &rep) == N60_STATUS_OK, "chain describe", rate);
    uint32_t sum[kChannels] = {0, 0};
    for (uint32_t i = 0; i < d.stageCount; ++i) {
        for (uint32_t l = 0; l < kChannels; ++l) {
            if (st[i].laneMask & (uint64_t{1} << l)) sum[l] += st[i].frames;
            check(path[static_cast<size_t>(i) * kChannels + l] == sum[l], "chain path after each stage", rate);
        }
    }
    check(st[0].laneMask == 0x1u && st[2].laneMask == 0x2u && st[1].laneMask == kBoth, "chain lane masks", rate);
    check(st[0].frames == 256u + 10u && st[1].frames == 64u && st[2].frames == 100u, "chain per-stage frames", rate);
    check(rep.laneFrames[0] == sum[0] && rep.laneFrames[1] == sum[1], "chain lane totals", rate);
    check(rep.maxFrames == std::max(sum[0], sum[1]), "chain maximum", rate);
    for (uint32_t l = kChannels; l < N60_GRAPH_MAX_CHANNELS; ++l) check(rep.laneFrames[l] == 0, "lanes past the outputs read 0", rate);
    n60_graph *g = nullptr;
    check(n60_graph_build(&d, &g) == N60_STATUS_OK, "chain build", rate);
    if (g == nullptr) return;
    check(n60_graph_latency_frames(g) == rep.maxFrames, "chain maximum equals n60_graph_latency_frames", rate);
    const Lanes out = impulseThrough(g, rep.maxFrames + 4096u);
    check(measuredDelay(out[0], Measure::Peak) == sum[0], "chain lane 0 measured", rate);
    check(measuredDelay(out[1], Measure::Peak) == sum[1], "chain lane 1 measured", rate);
    n60_graph_retire(g);

    // Without the per-stage arrays the report is the same.
    n60_latency_report rep2 = emptyReport();
    check(n60_graph_describe_latency(&d, nullptr, 0, nullptr, &rep2) == N60_STATUS_OK && rep2.maxFrames == rep.maxFrames &&
              rep2.laneFrames[1] == rep.laneFrames[1],
          "report alone", rate);
}

// Binaural collapse: a LANE_DELAY on source 1 ahead of the binaural stage. The ears carry the worst source latency plus the
// stage's own; the impulse on source 0 leaves at the stage's own latency (the report is the worst case over sources).
void binauralCollapseAt(double rate) {
    Chain c;
    c.add(N60_STAGE_LANE_DELAY, 1, {30}, 0, 64, 1);
    c.add(N60_STAGE_BINAURAL, 2, binaural(64, 9), kBoth, 0, 0, 1);
    const n60_graph_desc &d = c.make(rate);
    std::vector<n60_stage_latency> st(d.stageCount);
    std::vector<uint32_t> path(static_cast<size_t>(d.stageCount) * kChannels, 0);
    n60_latency_report rep = emptyReport();
    check(n60_graph_describe_latency(&d, st.data(), d.stageCount, path.data(), &rep) == N60_STATUS_OK, "binaural describe", rate);
    check(st[1].frames == 128u + 9u && st[1].laneMask == kBoth, "binaural entry", rate);
    check(path[0] == 0 && path[1] == 30 && path[2] == 30u + 137u && path[3] == 30u + 137u, "binaural path collapse", rate);
    n60_graph *g = nullptr;
    check(n60_graph_build(&d, &g) == N60_STATUS_OK, "binaural build", rate);
    if (g == nullptr) return;
    check(n60_graph_latency_frames(g) == rep.maxFrames && rep.maxFrames == 167u, "binaural maximum", rate);
    n60_graph_retire(g);
}

void contract() {
    Chain c;
    c.add(N60_STAGE_DELAY, 1, {10}, 0, 20, N60_LANE_ALL);
    c.add(N60_STAGE_PROTECTION, 2, protection(1, false, 2), kBoth);
    const n60_graph_desc &d = c.make(48000);
    n60_stage_latency st[2];
    uint32_t path[4];
    n60_latency_report rep = emptyReport();
    check(n60_graph_describe_latency(nullptr, st, 2, path, &rep) == N60_STATUS_BAD_ARGUMENT, "null desc refused", 48000);
    check(n60_graph_describe_latency(&d, st, 2, path, nullptr) == N60_STATUS_BAD_ARGUMENT, "null report refused", 48000);
    check(n60_graph_describe_latency(&d, st, 1, nullptr, &rep) == N60_STATUS_BAD_ARGUMENT, "short stage array refused", 48000);
    check(n60_graph_describe_latency(&d, nullptr, 1, path, &rep) == N60_STATUS_BAD_ARGUMENT, "short path array refused", 48000);
    n60_latency_report small = emptyReport();
    small.structSize = sizeof(uint32_t);
    check(n60_graph_describe_latency(&d, st, 2, path, &small) == N60_STATUS_BAD_ARGUMENT, "short report refused", 48000);
    // A description the graph refuses is refused with the build's status.
    n60_graph_desc bad = d;
    bad.abiVersion = N60_GRAPH_ABI_VERSION + 1000u;
    check(n60_graph_describe_latency(&bad, st, 2, path, &rep) == N60_STATUS_ABI_MISMATCH, "old layout is an ABI mismatch", 48000);
    check(n60_graph_describe_latency(&d, st, 2, path, &rep) == N60_STATUS_OK, "valid description", 48000);
    check(st[0].rateDivisor == 1 && st[1].rateDivisor == 1, "full-rate stages divide by 1", 48000);
    // An empty chain: no latency anywhere.
    Chain e;
    const n60_graph_desc &ed = e.make(48000);
    n60_latency_report er = emptyReport();
    check(n60_graph_describe_latency(&ed, nullptr, 0, nullptr, &er) == N60_STATUS_OK && er.maxFrames == 0 && er.stageCount == 0,
          "empty chain", 48000);
    // The two-band stage reports its decimation factor.
    Chain t;
    t.add(N60_STAGE_ROOM_FIR_TWO_BAND, 1, twoBand(4, 10), kBoth, 10);
    const n60_graph_desc &td = t.make(48000);
    n60_stage_latency ts[1];
    n60_latency_report tr = emptyReport();
    check(n60_graph_describe_latency(&td, ts, 1, nullptr, &tr) == N60_STATUS_OK && ts[0].rateDivisor == 4 &&
              ts[0].frames == 72u * 3u + 256u * 4u + 10u,
          "two-band divisor and frames", 48000);
}

// E21 S15 part 3c (G101): n60_graph_impulse_extent_frames, the export's horizon. It is the described latency plus each
// FIR's ring extent (taps; two-band N + E + M x D), and every output sample of a real impulse past it is silent.
std::vector<float> twoBandDelayed(uint32_t D, uint32_t at, uint32_t E) {
    std::vector<float> p = twoBand(D, at);
    p.insert(p.begin() + 3, static_cast<float>(E));
    return p;
}

void impulseExtentAt(double rate) {
    Chain c;
    std::vector<float> taps(41);
    for (size_t i = 0; i < taps.size(); ++i) taps[i] = 0.5f / static_cast<float>(i + 1);  // non-zero to the last tap
    c.add(N60_STAGE_FIR, 1, taps, kBoth, 20);
    c.add(N60_STAGE_ROOM_FIR_TWO_BAND, 2, twoBand(4, 100), kBoth, 100);
    c.add(N60_STAGE_DRIVER_FIR_TWO_BAND, 3, twoBandDelayed(2, 30, 50), kBoth, 80);
    const n60_graph_desc &d = c.make(rate);
    n60_latency_report rep = emptyReport();
    check(n60_graph_describe_latency(&d, nullptr, 0, nullptr, &rep) == N60_STATUS_OK, "extent: describe", rate);
    uint64_t frames = 0;
    check(n60_graph_impulse_extent_frames(&d, &frames) == N60_STATUS_OK, "extent: ok", rate);
    const uint64_t expected = rep.maxFrames + 41u + (101u + 8u * 4u) + (31u + 50u + 8u * 2u);
    char what[160];
    std::snprintf(what, sizeof what, "extent %llu, expected %llu", static_cast<unsigned long long>(frames),
                  static_cast<unsigned long long>(expected));
    check(frames == expected, what, rate);
    n60_graph *g = nullptr;
    check(n60_graph_build(&d, &g) == N60_STATUS_OK, "extent: build", rate);
    if (g == nullptr) return;
    const Lanes out = impulseThrough(g, static_cast<size_t>(frames) + 4096u);
    for (uint32_t lane = 0; lane < kChannels; ++lane) {
        size_t last = 0;
        for (size_t i = 0; i < out[lane].size(); ++i)
            if (std::fabs(out[lane][i]) > 1e-9f) last = i;
        std::snprintf(what, sizeof what, "extent: lane %u last sample %zu within %llu", lane, last,
                      static_cast<unsigned long long>(frames));
        check(last > 0 && last <= frames, what, rate);
    }
    n60_graph_retire(g);
}

void impulseExtentContract() {
    const double rate = 48000;
    uint64_t frames = 7;
    check(n60_graph_impulse_extent_frames(nullptr, &frames) == N60_STATUS_BAD_ARGUMENT, "extent: null desc", rate);
    Chain e;
    const n60_graph_desc &ed = e.make(rate);
    check(n60_graph_impulse_extent_frames(&ed, nullptr) == N60_STATUS_BAD_ARGUMENT, "extent: null out", rate);
    check(n60_graph_impulse_extent_frames(&ed, &frames) == N60_STATUS_OK && frames == 0, "extent: empty chain", rate);
    // Header words the Swift rule used to trap on (Int(NaN), a huge factor) are refused before any build.
    const float nan = std::nanf("");
    const struct {
        const char *name;
        size_t word;
        float value;
    } bad[] = {
        {"NaN factor", 0, nan},       {"infinite factor", 0, INFINITY}, {"huge factor", 0, 1.0e30f},
        {"factor 64", 0, 64},         {"negative factor", 0, -1},       {"fractional N", 1, 100.5f},
        {"NaN N", 1, nan},            {"N past the taps", 1, 1.0e9f},   {"NaN M", 2, nan},
        {"negative M", 2, -8},        {"NaN delay word", 3, nan},       {"delay past the maximum", 3, 1.0e9f},
    };
    for (const auto &b : bad) {
        Chain c;
        std::vector<float> p = twoBandDelayed(4, 100, 10);
        p[b.word] = b.value;
        c.add(N60_STAGE_ROOM_FIR_TWO_BAND, 1, p, kBoth, 100);
        const n60_graph_desc &d = c.make(rate);
        frames = 7;
        char what[96];
        std::snprintf(what, sizeof what, "extent: %s refused", b.name);
        check(n60_graph_impulse_extent_frames(&d, &frames) == N60_STATUS_BAD_ARGUMENT && frames == 0, what, rate);
    }
    // NULL params with a count; a description the build refuses keeps the build's status.
    Chain n;
    n.add(N60_STAGE_FIR, 1, {1, 0, 0}, kBoth, 0);
    n60_graph_desc nd = n.make(rate);
    n.descs[0].params = nullptr;
    check(n60_graph_impulse_extent_frames(&nd, &frames) == N60_STATUS_BAD_ARGUMENT, "extent: null params", rate);
    n60_graph_desc old = ed;
    old.abiVersion = N60_GRAPH_ABI_VERSION + 1000u;
    check(n60_graph_impulse_extent_frames(&old, &frames) == N60_STATUS_ABI_MISMATCH, "extent: ABI mismatch", rate);
    // Large two-band stages (D 32, N 1, M 32768, no delay word: paramCount 3 + N + M) sum exactly in 64 bits.
    Chain big;
    for (uint32_t i = 0; i < 4; ++i) {
        std::vector<float> p = {32, 1, 32768, 1};
        p.insert(p.end(), 32768, 0.0f);
        big.add(N60_STAGE_ROOM_FIR_TWO_BAND, i + 1, p, kBoth, 0);
    }
    const n60_graph_desc &bd = big.make(rate);
    n60_latency_report br = emptyReport();
    check(n60_graph_describe_latency(&bd, nullptr, 0, nullptr, &br) == N60_STATUS_OK, "extent: large describe", rate);
    check(n60_graph_impulse_extent_frames(&bd, &frames) == N60_STATUS_OK &&
              frames == br.maxFrames + 4ull * (1ull + 32768ull * 32ull),
          "extent: large two-band sum", rate);
}

}  // namespace

int main() {
    for (double rate : kRates) {
        kindsAt(rate);
        chainAt(rate);
        binauralCollapseAt(rate);
        impulseExtentAt(rate);
    }
    contract();
    impulseExtentContract();
    if (failures != 0) {
        std::fprintf(stderr, "%d failure(s)\n", failures);
        return 1;
    }
    std::printf("stage latency: ok\n");
    return 0;
}
