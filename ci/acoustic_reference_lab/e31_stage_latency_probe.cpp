// E31 S1: reference-lab probe for n60_graph_describe_latency (graph ABI v57). For each latency-bearing stage kind at the
// eight standard rates it builds a one-stage graph, asks the core for the stage's reported frames and the graph latency, and
// measures the delay of an impulse through the built graph. It prints one line per case:
//   CASE <rate> <name> <a> <b> <c> <reported> <measured> <describedMax> <graphLatency>
// with the case's parameters a, b, c. The rules themselves live only in e31_stage_latency_reference.py.
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <vector>

#include "n60/graph.h"

namespace {
constexpr uint32_t kBlock = 512;
constexpr uint32_t kCh = 2;
constexpr uint32_t kPre = 8192;
constexpr float kAmp = 0.01f;

struct Ext {
    uint32_t frames = 0;
    std::vector<float> ring[kCh];
    uint32_t pos = 0;
};
int extFn(void *ctx, const float *const *in, float *const *out, uint32_t channels, uint32_t n) {
    auto &e = *static_cast<Ext *>(ctx);
    for (uint32_t i = 0; i < n; ++i) {
        for (uint32_t c = 0; c < channels && c < kCh; ++c) {
            const float x = in[c][i];
            out[c][i] = e.ring[c][e.pos];
            e.ring[c][e.pos] = x;
        }
        e.pos = (e.pos + 1) % e.frames;
    }
    return 1;
}

void runCase(double rate, const char *name, uint32_t a, uint32_t b, uint32_t c, uint32_t kind, const std::vector<float> &p,
             uint64_t mask, uint32_t laneA, uint32_t laneB, uint32_t capacity, bool onset, Ext *ext = nullptr) {
    n60_stage_desc s;
    std::memset(&s, 0, sizeof s);
    s.structSize = sizeof s;
    s.kind = kind;
    s.stageId = 1;
    s.laneA = laneA;
    s.laneB = laneB;
    s.laneMask = mask;
    s.params = p.data();
    s.paramCount = static_cast<uint32_t>(p.size());
    s.capacityFrames = capacity;
    n60_graph_desc d;
    std::memset(&d, 0, sizeof d);
    d.structSize = sizeof d;
    d.abiVersion = N60_GRAPH_ABI_VERSION;
    d.sampleRate = rate;
    d.maxBlockFrames = kBlock;
    d.inputChannels = d.outputChannels = kCh;
    d.stages = &s;
    d.stageCount = 1;
    n60_stage_latency st;
    n60_latency_report rep;
    std::memset(&rep, 0, sizeof rep);
    rep.structSize = sizeof rep;
    n60_graph *g = nullptr;
    if (n60_graph_describe_latency(&d, &st, 1, nullptr, &rep) != N60_STATUS_OK || n60_graph_build(&d, &g) != N60_STATUS_OK) {
        std::printf("ERROR %.0f %s %u %u %u\n", rate, name, a, b, c);
        return;
    }
    if (ext != nullptr) {
        for (auto &r : ext->ring) r.assign(ext->frames, 0.0f);
        ext->pos = 0;
        n60_graph_set_external_processor(g, extFn, ext, kCh);
    }
    const size_t total = kPre + st.frames + 8192u;
    std::vector<float> in[kCh], out[kCh];
    for (uint32_t ch = 0; ch < kCh; ++ch) {
        in[ch].assign(total, 0.0f);
        out[ch].assign(total, 0.0f);
        in[ch][kPre] = kAmp;
    }
    for (size_t off = 0; off < total; off += kBlock) {
        const uint32_t n = static_cast<uint32_t>(std::min<size_t>(kBlock, total - off));
        const float *ip[kCh] = {in[0].data() + off, in[1].data() + off};
        float *op[kCh] = {out[0].data() + off, out[1].data() + off};
        n60_graph_process(g, ip, op, n);
    }
    long measured = -1;
    const std::vector<float> &y = out[0];
    if (onset) {
        for (size_t i = kPre; i < total; ++i) {
            if (std::fabs(y[i]) > 1e-6f) { measured = static_cast<long>(i - kPre); break; }
        }
    } else {
        size_t best = kPre;
        for (size_t i = kPre; i < total; ++i) {
            if (std::fabs(y[i]) > std::fabs(y[best])) best = i;
        }
        if (std::fabs(y[best]) > 0.0f) measured = static_cast<long>(best - kPre);
    }
    std::printf("CASE %.0f %s %u %u %u %u %ld %u %u\n", rate, name, a, b, c, st.frames, measured, rep.maxFrames,
                n60_graph_latency_frames(g));
    if (ext != nullptr) n60_graph_set_external_processor(g, nullptr, nullptr, 0);
    n60_graph_retire(g);
}

std::vector<float> delta(uint32_t count, uint32_t at) {
    std::vector<float> t(count, 0.0f);
    t[at] = 1.0f;
    return t;
}
}  // namespace

int main() {
    const double rates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
    for (double rate : rates) {
        for (uint32_t cap : {0u, 63u, 500u}) runCase(rate, "fir", cap, 0, 0, N60_STAGE_FIR, delta(cap + 1, cap), 3, 0, 0, cap, false);
        for (uint32_t D : {1u, 2u, 4u, 8u}) {
            for (uint32_t cap : {0u, 100u}) {
                std::vector<float> p = {static_cast<float>(D), static_cast<float>(cap + 1), 8};
                const std::vector<float> full = delta(cap + 1, cap);
                p.insert(p.end(), full.begin(), full.end());
                p.insert(p.end(), 8, 0.0f);
                runCase(rate, "two_band", D, cap, 0, N60_STAGE_ROOM_FIR_TWO_BAND, p, 3, 0, 0, cap, false);
            }
        }
        for (uint32_t q : {0u, 1u, 2u}) {
            runCase(rate, "denoiser", q, 0, 0, N60_STAGE_DENOISER, {1, static_cast<float>(q), 0, -60, 0, 0, 0, 0, 0}, 3, 0, 0, 0, false);
        }
        for (uint32_t L : {0u, 17u, 256u}) {
            runCase(rate, "compressor", L, 0, 0, N60_STAGE_COMPRESSOR,
                    {-20, 1, 0, 10, 100, 0, 0, 0, 0, 0, 100, 0, 0, 10, static_cast<float>(L)}, 3, 0, 0, 0, false);
            runCase(rate, "expander", L, 0, 0, N60_STAGE_EXPANDER,
                    {-120, 1, -96, 1, 100, 0, 0, 0, 0, 10, 0, 0, 0, static_cast<float>(L)}, 3, 0, 0, 0, false);
            std::vector<float> mb = {1, 120, 3000, 0, 0, -40, -40, -40, 4, 4, 4, 5, 5, 5, 300, 300, 300, 6, 6, 6, 80, 0, 0, 1.5f, 0, -1.5f, 0, 0, 0};
            const float tail[] = {0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 100, static_cast<float>(L), 1};
            mb.insert(mb.end(), tail, tail + 15);
            runCase(rate, "multiband", L, 0, 0, N60_STAGE_MULTIBAND, mb, 0, 0, 1, 0, true);
        }
        for (uint32_t f : {0u, 1u, 999u}) {
            runCase(rate, "delay", f, 0, 0, N60_STAGE_DELAY, {static_cast<float>(f)}, 0, N60_LANE_ALL, 0, 1024, false);
            runCase(rate, "lane_delay", f, 0, 0, N60_STAGE_LANE_DELAY, {static_cast<float>(f)}, 0, 0, 0, 1024, false);
            runCase(rate, "frac_delay", f, 0, 0, N60_STAGE_FRAC_DELAY, {static_cast<float>(f), 0}, 3, 0, 0, 0, false);
        }
        for (uint32_t declared : {0u, 9u, 40u}) {
            const uint32_t taps = 64;
            std::vector<float> p = {0, 0, 0, static_cast<float>(taps), 1, 0, 0, 0, -1, static_cast<float>(declared), 0, 0};
            std::vector<float> resp(2 * 2 * taps, 0.0f);
            resp[declared] = 1.0f;         // source 0, left ear
            resp[taps + declared] = 1.0f;  // source 0, right ear
            p.insert(p.end(), resp.begin(), resp.end());
            runCase(rate, "binaural", declared, 0, 0, N60_STAGE_BINAURAL, p, 3, 0, 1, 0, false);
        }
        for (uint32_t declared : {1u, 37u, 480u}) {
            Ext ext;
            ext.frames = declared;
            runCase(rate, "external", declared, 0, 0, N60_STAGE_EXTERNAL, {1}, 3, 0, 0, declared, false, &ext);
        }
        // Protection: look-ahead in ms x 1000 (10 and 20 ms are whole frames at every standard rate; a fractional look-ahead
        // reports its latency rounded up, graph.h "Fractional alignment"), true-peak guard, oversampling factor.
        for (uint32_t la : {0u, 10000u, 20000u}) {
            runCase(rate, "protection", la, 0, 1, N60_STAGE_PROTECTION, {1, 0, 5, 50, la / 1000.0f, 0, 1}, 3, 0, 0, 0, false);
            runCase(rate, "protection", la, 0, 2, N60_STAGE_PROTECTION, {1, 0, 5, 50, la / 1000.0f, 0, 2}, 3, 0, 0, 0, false);
            runCase(rate, "protection", la, 1, 4, N60_STAGE_PROTECTION, {1, 0, 5, 50, la / 1000.0f, 1, 4}, 3, 0, 0, 0, false);
        }
        // Linear-phase EQ: the core's design of a +3 dB peak at 1 kHz with group delay L, run as a program FIR whose
        // capacity is L.
        for (uint32_t L : {256u, 2048u}) {
            double co[5];
            n60_eq_design_section(0, rate, 1000.0, 3.0, 1.0, co);
            const float sec[5] = {static_cast<float>(co[0]), static_cast<float>(co[1]), static_cast<float>(co[2]),
                                  static_cast<float>(co[3]), static_cast<float>(co[4])};
            std::vector<float> taps(2 * L + 1);
            if (n60_eq_linear_phase_design(rate, L, sec, 1, taps.data(), taps.size(), nullptr) != 1) {
                std::printf("ERROR %.0f lpeq %u 0 0\n", rate, L);
                continue;
            }
            runCase(rate, "lpeq", L, 0, 0, N60_STAGE_FIR, taps, 3, 0, 0, L, false);
        }
    }
    return 0;
}
